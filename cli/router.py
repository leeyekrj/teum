#!/usr/bin/env python3
"""Quota-aware multi-CLI router for Teum.

독립 모듈(제거 시 이 파일과 teum_cli.py의 route 연결만 빼면 원복됩니다).
- Teum이 감지한 계정(settings.json / readings.json)에서 실행 가능한 CLI 스트림을 동적 구성합니다.
- 리셋 시차 보정 일일 페이스(daily_pace = (주간 잔여 − 예비분) / max(0.25, 리셋까지 일수))에
  5시간 단기 한도 보호(short_guard)와 가중치(plan-capacity.json 추정 토큰량 기반 자동 가중치
  또는 사용자 수동 배수)를 곱해 최적 계정 선택 및 병렬 --count N 슬롯 배분을 계산합니다.
- 실제 병렬 배분 실행 시 route-history.json에 이력을 남겨 Teum 앱 패널과 노치 알림에서
  배분 현황을 바로 확인할 수 있게 합니다.
"""
from __future__ import annotations

import copy
import datetime as dt
import json
import math
import os
from pathlib import Path
import shlex
import sys
import time
from typing import Any
import uuid

# 공개판 기본 호스트 메타데이터 (개인 프로필·버전 숫자 하드코딩 없음)
HOST_DEFAULTS: dict[str, dict[str, Any]] = {
    "claude": {
        "default_model": "opus",
        "fast_model": "sonnet",
        "high_model": "opus",
        "yolo_extra": ["--dangerously-skip-permissions"],
    },
    "agy": {
        "default_model": None,
        "fast_model": None,
        "high_model": None,
        "yolo_extra": ["--dangerously-skip-permissions"],
    },
    "codex": {
        "default_model": None,
        "fast_model": None,
        "high_model": None,
        "yolo_extra": [],
    },
    "kiro": {
        "default_model": None,
        "fast_model": None,
        "high_model": None,
        "yolo_extra": ["--trust-all-tools", "--trust-workspace"],
    },
}

VALID_TIERS = frozenset({"low", "mid", "high"})

# 자동 풀에서 기본적으로 제외할 스트림(명시적으로 streams.<id>.enabled=true 또는 역할 후보에 넣으면 사용)
DEFAULT_AUTO_POOL_EXCLUDED = frozenset({"grok", "agy-claude"})

# 수동 명시 전용 역할 — 페이스 균형을 절대 적용하지 않습니다.
MANUAL_ONLY_ROLES = frozenset({"fable", "codex_manual"})

DEFAULT_ROUTER_POLICY: dict[str, Any] = {
    "schema_version": 2,
    "enabled": False,
    "hook_hint_enabled": True,
    "notch_notice_enabled": True,
    "permission_mode": "default",  # "default" (안전 기본) | "yolo" (명시 선택 시)
    "thresholds": {
        "short_min_remaining": 10.0,   # 5시간 등 1일 미만 윈도 우회 임계치 (%)
        "weekly_min_remaining": 5.0,   # 주간/월간 윈도 우회 임계치 (%)
        "auto_refresh_on_reset": True, # 1순위 리셋 시각이 지났으면 자동 refresh 후 복귀 판정
    },
    # 리셋 시차 보정 페이스 (teum-cli plan과 같은 식: (잔여 − 예비분) / max(0.25, 리셋까지 일수))
    "pacing": {
        "enabled": True,
        "weight_mode": "auto_capacity", # "auto_capacity" (추정 토큰량 기반 자동, 수동 배수 우선) | "manual_only"
        "auto_weight_min": 0.25,        # 자동 가중치 하한
        "auto_weight_max": 3.0,         # 자동 가중치 상한
        "reserve_percent": 10.0,        # plan의 reservePercent와 동일한 예비분 (%)
        "min_days_left": 0.25,          # 리셋 직전 페이스 폭주 방지 (최소 6시간)
        "short_guard_remaining": 25.0,  # 5시간 윈도가 이 값 미만이면 임박 보호 구간 → 페이스 감점
        "short_guard_floor": 0.25,      # 보호 구간 최저 감점 배율
        "affinity_bonus": 1.5,          # 역할 1순위(풀 안) 선호 보너스 (%p/일) — 비슷할 때만 적성 유지
        "pool_streams": [],             # 비어 있으면 Teum에 연결된 CLI 계정을 자동 풀로 사용
        "max_share": 0.5,               # --count 배분 시 한 스트림 최대 비중 (5시간 윈도 과집중 방지)
        "hint_ratio": 1.25,             # 훅 분산 힌트: 타 풀 페이스 ≥ 현재 × 1.25
        "hint_delta": 2.5,              # 또는 ≥ 현재 + 2.5%p/일
        "hint_min_pace": 1.0,           # 이보다 낮은 페이스는 힌트에서 제외
    },
    # 스트림별 사용자 설정: enabled(풀 참여), weight(수동 배수, null이면 자동), default_model, fast_model, max_share
    "streams": {},
    # 역할별 후보 목록 (빈 리스트면 자동 풀 순서 사용)
    "roles": {
        "subagent": [],
        "general":  [],
        "coding":   [],
        "review":   [],
        "writing":  [],
        "design":   [],
        "fast":     [],
    },
    "role_options": {
        "subagent": {"pacing_balance": True},
        "general":  {"pacing_balance": True},
        "coding":   {"pacing_balance": True},
        "review":   {"pacing_balance": True},
        "writing":  {"pacing_balance": True},
        "design":   {"pacing_balance": True},
        "fast":     {"pacing_balance": True},
    },
}

ROUTE_HISTORY_MAX = 20
ROUTE_HISTORY_TTL_SECONDS = 86400


def policy_path(teum_mod) -> Path:
    return teum_mod.DATA / "router-policy.json"


def history_path(teum_mod) -> Path:
    return teum_mod.DATA / "route-history.json"


def _infer_host_profile(stream_id: str, settings_entry: dict[str, Any] | None = None) -> tuple[str | None, str]:
    """스트림 ID 또는 Teum settings.json 항목에서 (host, profile)을 추론합니다."""
    if isinstance(settings_entry, dict):
        src = (settings_entry.get("source") or "").strip().lower()
        prof = (settings_entry.get("profile") or "").strip()
        if src in HOST_DEFAULTS:
            return src, (prof or "default")
    sid = (stream_id or "").strip()
    if sid == "claude":
        return "claude", "default"
    if sid.startswith("claude-"):
        return "claude", sid[len("claude-"):]
    if sid == "codex":
        return "codex", "default"
    if sid.startswith("codex-"):
        return "codex", sid[len("codex-"):]
    if sid.startswith("agy-"):
        return "agy", "default"
    if sid == "kiro":
        return "kiro", "default"
    return None, "default"


def _build_stream_spec(
    stream_id: str,
    settings_entry: dict[str, Any] | None,
    stream_cfg: dict[str, Any] | None,
) -> dict[str, Any] | None:
    host, profile = _infer_host_profile(stream_id, settings_entry)
    if host is None or host not in HOST_DEFAULTS:
        return None
    base = HOST_DEFAULTS[host]
    cfg = stream_cfg if isinstance(stream_cfg, dict) else {}

    env: dict[str, str] = {}
    if host == "claude" and profile != "default":
        env["CLAUDE_CONFIG_DIR"] = str(Path.home() / f".claude-{profile}")
    elif host == "codex" and profile != "default":
        env["CODEX_HOME"] = str(Path.home() / f".codex-{profile}")
    if isinstance(cfg.get("env"), dict):
        for k, v in cfg["env"].items():
            if isinstance(k, str) and isinstance(v, str):
                env[k] = v.replace("$HOME", str(Path.home())).replace("~", str(Path.home()))

    default_model = cfg.get("default_model") if "default_model" in cfg else base["default_model"]
    if isinstance(default_model, str) and not default_model.strip():
        default_model = None
    if "low_model" in cfg:
        fast_model = cfg.get("low_model")
    elif "fast_model" in cfg:
        fast_model = cfg.get("fast_model")
    else:
        fast_model = base["fast_model"]
    if isinstance(fast_model, str) and not fast_model.strip():
        fast_model = None
    high_model = cfg.get("high_model") if "high_model" in cfg else base["high_model"]
    if isinstance(high_model, str) and not high_model.strip():
        high_model = None

    manual_weight = cfg.get("weight")
    if isinstance(manual_weight, (int, float)) and not isinstance(manual_weight, bool) and math.isfinite(manual_weight) and manual_weight > 0:
        manual_weight = round(max(0.1, min(10.0, float(manual_weight))), 3)
    else:
        manual_weight = None

    max_share = cfg.get("max_share")
    if isinstance(max_share, (int, float)) and not isinstance(max_share, bool) and math.isfinite(max_share) and 0 < max_share <= 1.0:
        max_share = float(max_share)
    else:
        max_share = None

    enabled = cfg.get("enabled")
    if not isinstance(enabled, bool):
        enabled = None

    return {
        "stream": stream_id,
        "host": host,
        "profile": profile,
        "default_model": default_model,
        "fast_model": fast_model,
        "high_model": high_model,
        "env": env,
        "yolo_extra": list(cfg.get("yolo_extra")) if isinstance(cfg.get("yolo_extra"), list) else list(base["yolo_extra"]),
        "orca_agent": cfg.get("orca_agent"),
        "orca_model": cfg.get("orca_model"),
        "orca_effort": cfg.get("orca_effort"),
        "orca_account": cfg.get("orca_account"),
        "manual_weight": manual_weight,
        "max_share": max_share,
        "enabled": enabled,
    }


def load_settings_stream_map(teum_mod) -> dict[str, dict[str, Any]]:
    settings = teum_mod.read_json(teum_mod.DATA / "settings.json", {})
    if not isinstance(settings, dict):
        return {}
    out: dict[str, dict[str, Any]] = {}
    for s in settings.get("streams") or []:
        if isinstance(s, dict) and isinstance(s.get("id"), str):
            out[s["id"]] = s
    return out


def resolve_stream_specs(
    teum_mod,
    rp: dict[str, Any],
    report: dict[str, Any] | None = None,
) -> dict[str, dict[str, Any]]:
    """Teum settings.json · readings report · router-policy.json에서 스트림 스펙을 동적 조합합니다."""
    settings_map = load_settings_stream_map(teum_mod)
    streams_cfg = rp.get("streams") if isinstance(rp.get("streams"), dict) else {}

    seen_ids: list[str] = []
    def add(sid: str) -> None:
        if isinstance(sid, str) and sid and sid not in seen_ids:
            seen_ids.append(sid)

    for sid in settings_map:
        add(sid)
    if isinstance(report, dict):
        for s in report.get("streams") or []:
            if isinstance(s, dict):
                add(s.get("id"))
    for sid in streams_cfg:
        add(sid)
    for sid in (rp.get("pacing") or {}).get("pool_streams") or []:
        add(sid)
    for cands in (rp.get("roles") or {}).values():
        if isinstance(cands, list):
            for sid in cands:
                add(sid)

    specs: dict[str, dict[str, Any]] = {}
    for sid in seen_ids:
        spec = _build_stream_spec(sid, settings_map.get(sid), streams_cfg.get(sid))
        if spec is not None:
            specs[sid] = spec
    return specs


def load_capacity_estimates(teum_mod) -> dict[str, float]:
    """plan-capacity.json에서 계정별 1%p당 추정 환산 토큰량을 읽습니다."""
    book = teum_mod.read_json(teum_mod.DATA / "plan-capacity.json", {})
    if not isinstance(book, dict):
        return {}
    estimates = book.get("estimates")
    if not isinstance(estimates, dict):
        return {}
    out: dict[str, float] = {}
    for sid, entry in estimates.items():
        if not isinstance(entry, dict):
            continue
        tpp = entry.get("tokensPerPoint")
        if isinstance(tpp, (int, float)) and not isinstance(tpp, bool) and math.isfinite(tpp) and tpp > 0:
            out[sid] = float(tpp)
    return out


def compute_stream_weights(
    stream_ids: list[str],
    specs: dict[str, dict[str, Any]],
    capacity: dict[str, float],
    pacing: dict[str, Any],
) -> dict[str, dict[str, Any]]:
    """계정별 가중치를 계산합니다.

    1) 사용자가 수동 배수(streams.<id>.weight)를 설정했으면 그 값을 우선합니다.
    2) 수동 배수가 없고 weight_mode == 'auto_capacity'이면 plan-capacity.json의
       1%p당 추정 환산 토큰량을 비교합니다. 비교 가능한 측정 스트림이 2개 이상이면
       기하평균을 기준(1.0)으로 [auto_weight_min, auto_weight_max] 범위 내 상대 가중치를 계산합니다.
    3) 추정 토큰 기록이 없거나 비교 가능한 스트림이 1개 이하이면 중립(1.0)을 반환합니다.
    """
    mode = pacing.get("weight_mode", "auto_capacity")
    w_min = float(pacing.get("auto_weight_min", 0.25))
    w_max = float(pacing.get("auto_weight_max", 3.0))

    measured = [capacity[sid] for sid in stream_ids if sid in capacity and capacity[sid] > 0]
    baseline: float | None = None
    if mode == "auto_capacity" and len(measured) >= 2:
        baseline = math.exp(sum(math.log(v) for v in measured) / len(measured))

    out: dict[str, dict[str, Any]] = {}
    for sid in stream_ids:
        spec = specs.get(sid) or {}
        manual = spec.get("manual_weight")
        tpp = capacity.get(sid)
        if manual is not None:
            out[sid] = {
                "weight": round(float(manual), 2),
                "weight_source": "manual",
                "tokens_per_point": round(tpp, 1) if tpp is not None else None,
            }
        elif baseline is not None and tpp is not None and tpp > 0:
            ratio = max(w_min, min(w_max, tpp / baseline))
            out[sid] = {
                "weight": round(ratio, 2),
                "weight_source": "auto_capacity",
                "tokens_per_point": round(tpp, 1),
            }
        else:
            out[sid] = {
                "weight": 1.0,
                "weight_source": "neutral",
                "tokens_per_point": round(tpp, 1) if tpp is not None else None,
            }
    return out


def load_router_policy(teum_mod) -> dict[str, Any]:
    base = copy.deepcopy(DEFAULT_ROUTER_POLICY)
    stored = teum_mod.read_json(policy_path(teum_mod), {})
    if isinstance(stored, dict):
        for key in ("enabled", "hook_hint_enabled", "notch_notice_enabled"):
            if isinstance(stored.get(key), bool):
                base[key] = stored[key]
        if stored.get("permission_mode") in ("default", "yolo"):
            base["permission_mode"] = stored["permission_mode"]
        if isinstance(stored.get("thresholds"), dict):
            base["thresholds"].update(stored["thresholds"])
        if isinstance(stored.get("pacing"), dict):
            base["pacing"].update(stored["pacing"])
        if isinstance(stored.get("streams"), dict):
            for sid, cfg in stored["streams"].items():
                if isinstance(cfg, dict):
                    base["streams"][sid] = copy.deepcopy(cfg)
        if isinstance(stored.get("role_options"), dict):
            for name, opts in stored["role_options"].items():
                if isinstance(opts, dict):
                    base["role_options"].setdefault(name, {}).update(opts)
        if isinstance(stored.get("roles"), dict):
            for name, value in stored["roles"].items():
                # {"candidates": [...], "pacing_balance": true, "model_overrides": {...}, "affinity_bonus": 1.5} 형태 허용
                if isinstance(value, dict):
                    cands = value.get("candidates")
                    if isinstance(cands, list):
                        base["roles"][name] = list(cands)
                    opts = base["role_options"].setdefault(name, {})
                    if "pacing_balance" in value:
                        opts["pacing_balance"] = bool(value["pacing_balance"])
                    if isinstance(value.get("model_overrides"), dict):
                        opts["model_overrides"] = dict(value["model_overrides"])
                    if isinstance(value.get("affinity_bonus"), (int, float)) and not isinstance(value["affinity_bonus"], bool):
                        opts["affinity_bonus"] = float(value["affinity_bonus"])
                    if isinstance(value.get("manual_only"), bool):
                        opts["manual_only"] = value["manual_only"]
                elif isinstance(value, list):
                    base["roles"][name] = list(value)
    return base


def role_paces(rp: dict[str, Any], role: str) -> bool:
    """역할에 리셋 시차 보정 페이스 균형을 적용할지 판단합니다 (수동 전용 역할은 항상 제외)."""
    if role in MANUAL_ONLY_ROLES:
        return False
    opts = rp.get("role_options", {}).get(role, {})
    if opts.get("manual_only"):
        return False
    if not rp.get("pacing", {}).get("enabled", True):
        return False
    return bool(opts.get("pacing_balance", False))


def resolve_auto_pool(
    rp: dict[str, Any],
    specs: dict[str, dict[str, Any]],
    report: dict[str, Any],
    settings_map: dict[str, dict[str, Any]],
) -> list[str]:
    """자동 페이스 풀에 참여할 스트림 ID 목록을 결정합니다."""
    configured = (rp.get("pacing") or {}).get("pool_streams")
    if isinstance(configured, list) and configured:
        out = []
        for sid in configured:
            spec = specs.get(sid)
            if spec and spec.get("enabled") is False:
                continue
            out.append(sid)
        return out

    # 공개판 동적 기본값: 연결·표시된 CLI 계정(grok·agy-claude 제외; 명시 enabled=true는 포함)
    present = {s.get("id") for s in (report.get("streams") or []) if isinstance(s, dict)}
    ordered: list[str] = []
    for sid, spec in specs.items():
        if sid not in present:
            continue
        if spec.get("enabled") is False:
            continue
        s_meta = settings_map.get(sid)
        if s_meta is not None and (s_meta.get("connected") is False or s_meta.get("visible") is False):
            if spec.get("enabled") is not True:
                continue
        if sid in DEFAULT_AUTO_POOL_EXCLUDED and spec.get("enabled") is not True:
            continue
        ordered.append(sid)
    return ordered


def _fmt_iso(ts: float | None) -> str | None:
    if ts is None:
        return None
    return dt.datetime.fromtimestamp(ts).astimezone().isoformat(timespec="minutes")


def _fmt_eta(seconds: float | None) -> str | None:
    if seconds is None:
        return None
    s = max(0, int(round(seconds)))
    days, rem = divmod(s, 86400)
    hours, rem = divmod(rem, 3600)
    mins = rem // 60
    parts = []
    if days:
        parts.append(f"{days}일")
    if hours:
        parts.append(f"{hours}시간")
    if mins or not parts:
        parts.append(f"{mins}분")
    return " ".join(parts) + " 후"


def _effective_windows(stream: dict[str, Any], stream_id: str, model: str | None, teum_mod) -> list[dict[str, Any]]:
    family = teum_mod.model_family(model)
    return [
        w for w in stream.get("windows", [])
        if not w.get("extra")
        and (
            not w.get("scope")
            or stream_id.startswith("agy-")
            or stream_id == "grok"
            or (family and family in (w.get("scope") or "").lower())
        )
    ]


def compute_pace(
    stream: dict[str, Any],
    stream_id: str,
    model: str | None,
    thresholds: dict[str, Any],
    pacing: dict[str, Any],
    teum_mod,
) -> dict[str, Any]:
    """리셋 시차 보정 일일 페이스를 계산합니다 (캐시 값만 사용, 네트워크 호출 없음).

    teum-cli plan과 같은 식입니다.
      spendable_percent = max(0, 주간 잔여 − reserve_percent)
      days_left         = max(min_days_left, reset_in_seconds / 86400)
      daily_pace        = spendable_percent / days_left
    1일 이상 윈도가 여럿이면 가장 빡빡한(페이스가 낮은) 윈도를 기준으로 합니다.
    5시간(1일 미만) 윈도가 임박 보호 구간이면 effective_pace에 감점 배율을 곱합니다.
    """
    windows = _effective_windows(stream, stream_id, model, teum_mod)
    known = [w for w in windows if w.get("remaining_percent") is not None]
    reserve = float(pacing.get("reserve_percent", 10.0))
    min_days = float(pacing.get("min_days_left", 0.25))
    out: dict[str, Any] = {
        "daily_pace": None,
        "effective_pace": None,
        "days_left": None,
        "spendable_percent": None,
        "pace_window": None,
        "short_remaining_percent": None,
        "short_guard_factor": 1.0,
    }
    if not known:
        return out

    long_ws = [w for w in known if w.get("seconds") is None or float(w["seconds"]) >= 86400]
    short_ws = [w for w in known if w.get("seconds") is not None and float(w["seconds"]) < 86400]
    basis = long_ws or known

    best = None
    for w in basis:
        if w.get("expired"):
            # 리셋 시각이 지났는데 스냅샷이 그 이전 값이면 페이스를 추정하지 않습니다 (refresh 대상).
            return out
        rem = float(w["remaining_percent"])
        spendable = max(0.0, rem - reserve)
        ris = w.get("reset_in_seconds")
        if ris is None:
            ris = float(w.get("seconds") or 7 * 86400)
        days = max(min_days, float(ris) / 86400.0)
        pace = spendable / days
        if best is None or pace < best[0]:
            best = (pace, days, spendable, w)
    pace, days, spendable, w = best

    factor = 1.0
    short_rem = min((float(x["remaining_percent"]) for x in short_ws), default=None)
    if short_rem is not None:
        guard = float(pacing.get("short_guard_remaining", 25.0))
        short_min = float(thresholds.get("short_min_remaining", 10.0))
        floor = float(pacing.get("short_guard_floor", 0.25))
        if short_rem <= short_min:
            factor = 0.0
        elif short_rem < guard:
            span = max(1e-9, guard - short_min)
            factor = max(floor, min(1.0, (short_rem - short_min) / span))

    out.update(
        daily_pace=round(pace, 2),
        effective_pace=round(pace * factor, 2),
        days_left=round(days, 3),
        spendable_percent=round(spendable, 1),
        pace_window=w.get("title"),
        short_remaining_percent=None if short_rem is None else round(short_rem, 1),
        short_guard_factor=round(factor, 3),
    )
    return out


def _effective_tier(role: str, tier: str | None) -> str:
    if tier is not None:
        t = tier.strip().lower()
        if t not in VALID_TIERS:
            raise ValueError(f"알 수 없는 --tier: {tier} (가능: low, mid, high)")
        return t
    return "low" if role == "fast" else "mid"


def _resolve_model(spec: dict[str, Any], role: str, rp: dict[str, Any] | None = None, tier: str | None = None) -> str | None:
    if role == "fable":
        return "fable"
    if tier is None and isinstance(rp, dict):
        overrides = (rp.get("role_options") or {}).get(role, {}).get("model_overrides")
        if isinstance(overrides, dict) and spec["stream"] in overrides:
            val = overrides[spec["stream"]]
            if isinstance(val, str):
                return val.strip() or None
            if val is None:
                return None
    eff_tier = _effective_tier(role, tier)
    if eff_tier == "low":
        return spec.get("fast_model") or spec.get("default_model")
    if eff_tier == "high":
        return spec.get("high_model") or spec.get("default_model")
    return spec.get("default_model")


def _build_interactive_cmd(
    host: str,
    stream_id: str,
    model: str | None,
    teum_mod,
    permission_mode: str = "default",
) -> list[str]:
    try:
        bin_path = teum_mod.binary(host)
    except RuntimeError:
        bin_path = host
    yolo = permission_mode == "yolo"
    if host == "claude":
        cmd = [bin_path] + (["--dangerously-skip-permissions"] if yolo else [])
        if model:
            cmd += ["--model", model]
        return cmd
    if host == "codex":
        cmd = [bin_path] + (["-s", "danger-full-access", "-c", 'approval_policy="never"'] if yolo else [])
        if model:
            cmd += ["--model", model]
        return cmd
    if host == "agy":
        cmd = [bin_path] + (["--dangerously-skip-permissions"] if yolo else [])
        if model:
            cmd += ["--model", model]
        return cmd
    if host == "kiro":
        cmd = [bin_path, "chat"] + (["--trust-all-tools", "--trust-workspace"] if yolo else [])
        if model:
            cmd += ["--model", model]
        return cmd
    return [bin_path]


def evaluate_candidate(
    report: dict[str, Any],
    stream_id: str,
    role: str,
    thresholds: dict[str, Any],
    teum_mod,
    now: float,
    pacing: dict[str, Any] | None = None,
    specs: dict[str, dict[str, Any]] | None = None,
    rp: dict[str, Any] | None = None,
    tier: str | None = None,
) -> dict[str, Any]:
    pacing = pacing if pacing is not None else DEFAULT_ROUTER_POLICY["pacing"]
    if rp is None:
        rp = load_router_policy(teum_mod)
    if specs is None:
        specs = resolve_stream_specs(teum_mod, rp, report)
    spec = specs.get(stream_id)
    if not spec:
        return {"stream": stream_id, "eligible": False, "reason": "미등록 스트림"}

    stream = next((s for s in report.get("streams", []) if s["id"] == stream_id), None)
    if not stream:
        return {"stream": stream_id, "eligible": False, "reason": "Teum 스트림 없음"}

    eff_tier = _effective_tier(role, tier)
    model = _resolve_model(spec, role, rp, tier=tier)
    windows = _effective_windows(stream, stream_id, model, teum_mod)
    known = [w for w in windows if w.get("remaining_percent") is not None]

    # 리셋 시각이 이미 지났는데 스냅샷이 리셋 이전이면 refresh 필요 신호
    needs_reset_refresh = any(
        w.get("expired") or (w.get("reset_at") is not None and w["reset_at"] <= now and (stream.get("fetched_at") or 0) < w["reset_at"])
        for w in windows
    )

    if stream.get("error"):
        return {
            "stream": stream_id,
            "name": stream.get("name", stream_id),
            "eligible": False,
            "needs_refresh": not stream.get("fresh"),
            "reason": f"오류: {stream['error']}",
        }

    if not stream.get("fresh") or not known:
        return {
            "stream": stream_id,
            "name": stream.get("name", stream_id),
            "eligible": False,
            "needs_refresh": True,
            "reason": "최신 사용량 미확인(stale/unknown)",
        }

    short_min = float(thresholds.get("short_min_remaining", 10.0))
    weekly_min = float(thresholds.get("weekly_min_remaining", 5.0))

    blocked_windows = []
    for w in known:
        secs = w.get("seconds")
        rem = float(w["remaining_percent"])
        limit = short_min if (secs is not None and secs < 86400) else weekly_min
        if rem <= limit:
            blocked_windows.append((w, limit))

    limiting = min(known, key=lambda w: float(w["remaining_percent"]))
    if blocked_windows:
        worst_w, worst_limit = min(blocked_windows, key=lambda x: float(x[0]["remaining_percent"]))
        reset_at = worst_w.get("reset_at")
        eta = _fmt_eta(worst_w.get("reset_in_seconds"))
        return {
            "stream": stream_id,
            "name": stream.get("name", stream_id),
            "eligible": False,
            "needs_refresh": needs_reset_refresh,
            "reason": f"{worst_w['title']} {worst_w['remaining_percent']:.1f}% ≤ {worst_limit:.0f}%" + (f" ({eta} 리셋)" if eta else ""),
            "limiting_window": worst_w["title"],
            "remaining_percent": round(float(worst_w["remaining_percent"]), 1),
            "reset_at": reset_at,
            "reset_at_iso": _fmt_iso(reset_at),
            "reset_eta": eta,
            **compute_pace(stream, stream_id, model, thresholds, pacing, teum_mod),
        }

    host = spec["host"]
    profile = spec["profile"]
    env = dict(spec["env"])
    permission_mode = rp.get("permission_mode", "default")
    teum_run_parts = ["teum-cli", "run", "--host", host]
    if profile and profile != "default":
        teum_run_parts += ["--profile", profile]
    if model:
        teum_run_parts += ["--model", model]

    orca_agent = spec.get("orca_agent")
    orca_model = spec.get("orca_model")
    orca_effort = spec.get("orca_effort")
    orca_worker_cmd = None
    orca_chat_cmd = None
    if orca_agent:
        parts = [
            "orca", "orchestration", "worker-start",
            "--environment", "local",
            "--worktree", "current",
            "--surface", "chat",
            "--agent", orca_agent,
        ]
        if orca_model:
            parts += ["--model", orca_model]
            if orca_effort:
                parts += ["--effort", orca_effort]
        orca_worker_cmd = " ".join(shlex.quote(x) for x in parts)

        chat_parts = [
            "orca", "agent", "launch",
            "--agent", orca_agent,
            "--surface", "chat",
        ]
        if orca_model:
            chat_parts += ["--model", orca_model]
            if orca_effort:
                chat_parts += ["--effort", orca_effort]
        orca_chat_cmd = " ".join(shlex.quote(x) for x in chat_parts)

    interactive_cmd = _build_interactive_cmd(host, stream_id, model, teum_mod, permission_mode=permission_mode)

    return {
        "stream": stream_id,
        "name": stream.get("name", stream_id),
        "eligible": True,
        "host": host,
        "profile": profile,
        "tier": eff_tier,
        "model": model,
        "low_model": spec.get("fast_model"),
        "mid_model": spec.get("default_model"),
        "high_model": spec.get("high_model"),
        "fast_model": spec.get("fast_model"),
        "remaining_percent": round(float(limiting["remaining_percent"]), 1),
        "limiting_window": limiting["title"],
        "reset_at": limiting.get("reset_at"),
        "reset_at_iso": _fmt_iso(limiting.get("reset_at")),
        "reset_eta": _fmt_eta(limiting.get("reset_in_seconds")),
        "env": env,
        "yolo_extra": list(spec.get("yolo_extra") or []),
        "max_share": spec.get("max_share"),
        "orca_agent": orca_agent,
        "orca_model": orca_model,
        "orca_effort": orca_effort,
        "orca_account": spec.get("orca_account"),
        "orca_worker_cmd": orca_worker_cmd,
        "orca_chat_cmd": orca_chat_cmd,
        "teum_run_prefix": " ".join(shlex.quote(x) for x in teum_run_parts),
        "interactive_cmd": interactive_cmd,
        **compute_pace(stream, stream_id, model, thresholds, pacing, teum_mod),
    }


def _pace_sort_key(ev: dict[str, Any]):
    return -(ev.get("pacing_score") if ev.get("pacing_score") is not None else -1e9)


def _route_core(
    teum_mod,
    role: str = "general",
    exclude: set[str] | None = None,
    orca_only: bool = False,
    allow_refresh: bool = True,
    report: dict[str, Any] | None = None,
    tier: str | None = None,
) -> tuple[dict[str, Any], dict[str, dict[str, Any]], dict[str, Any]]:
    eff_tier = _effective_tier(role, tier)
    rp = load_router_policy(teum_mod)
    roles = rp["roles"]
    if role not in roles:
        raise ValueError(f"알 수 없는 역할: {role} (가능: {', '.join(roles.keys())})")

    thresholds = rp["thresholds"]
    pacing = rp["pacing"]
    paces = role_paces(rp, role)
    excluded = set(exclude or ())

    now = time.time()
    rep = report if report is not None else teum_mod.status(now)
    settings_map = load_settings_stream_map(teum_mod)
    specs = resolve_stream_specs(teum_mod, rp, rep)
    auto_pool = resolve_auto_pool(rp, specs, rep, settings_map)

    raw_chain = list(roles[role]) if roles[role] else list(auto_pool)
    chain = [s for s in raw_chain if s not in excluded]
    if orca_only:
        chain = [s for s in chain if specs.get(s, {}).get("orca_agent")]

    if not chain:
        raise ValueError("조건에 맞는 후보 스트림이 없습니다.")

    pool_set = set(auto_pool) if paces else set()
    pool_ids = [s for s in chain if s in pool_set]

    def evaluate_all() -> dict[str, dict[str, Any]]:
        return {sid: evaluate_candidate(rep, sid, role, thresholds, teum_mod, now, pacing, specs=specs, rp=rp, tier=tier) for sid in chain}

    evals = evaluate_all()

    # 1순위(또는 페이스 풀 구성원)가 리셋 시각 도래/만료 상태면 1회 자동 refresh로 복귀 가능성 확인
    primary_id = chain[0]
    watch_ids = [primary_id] + [s for s in pool_ids if s != primary_id]
    refreshed = False
    if allow_refresh and thresholds.get("auto_refresh_on_reset", True) and any(evals[s].get("needs_refresh") for s in watch_ids):
        try:
            teum_mod.refresh(force=False)
            now = time.time()
            rep = teum_mod.status(now)
            refreshed = True
            specs = resolve_stream_specs(teum_mod, rp, rep)
            evals = evaluate_all()
        except Exception:
            pass

    # 추정 토큰량(plan-capacity.json) 기반 자동 가중치 + 수동 배수 우선
    capacity = load_capacity_estimates(teum_mod)
    weight_basis_ids = [s for s in (pool_ids or chain) if evals[s].get("eligible")]
    weights = compute_stream_weights(weight_basis_ids or chain, specs, capacity, pacing)
    for sid in chain:
        w_info = weights.get(sid) or compute_stream_weights([sid], specs, capacity, pacing)[sid]
        ev = evals[sid]
        ev["weight"] = w_info["weight"]
        ev["weight_source"] = w_info["weight_source"]
        ev["tokens_per_point"] = w_info["tokens_per_point"]
        eff = ev.get("effective_pace")
        ev["weighted_pace"] = round(eff * w_info["weight"], 2) if eff is not None else None

    # 리셋 시차 보정 페이스 정렬: 풀 구성원이 차지하던 자리만 페이스 점수 순으로 다시 채웁니다.
    # (agy-claude·kiro 같은 비풀 후보의 상대 위치는 그대로 보존)
    paced_chain = list(chain)
    pacing_rows: list[dict[str, Any]] = []
    if pool_ids:
        role_opts = (rp.get("role_options") or {}).get(role, {})
        affinity = float(role_opts.get("affinity_bonus", pacing.get("affinity_bonus", 1.5)))
        first_pool = pool_ids[0]
        for sid in pool_ids:
            ev = evals[sid]
            eff = ev.get("effective_pace")
            wp = ev.get("weighted_pace")
            bonus = affinity if sid == first_pool else 0.0
            ev["affinity_bonus"] = bonus
            ev["pacing_score"] = round(wp + bonus, 2) if (ev.get("eligible") and wp is not None) else None
            pacing_rows.append({
                "stream": sid,
                "eligible": bool(ev.get("eligible")),
                "daily_pace": ev.get("daily_pace"),
                "effective_pace": eff,
                "weight": ev.get("weight", 1.0),
                "weight_source": ev.get("weight_source", "neutral"),
                "tokens_per_point": ev.get("tokens_per_point"),
                "weighted_pace": wp,
                "days_left": ev.get("days_left"),
                "spendable_percent": ev.get("spendable_percent"),
                "short_remaining_percent": ev.get("short_remaining_percent"),
                "short_guard_factor": ev.get("short_guard_factor"),
                "affinity_bonus": bonus,
                "pacing_score": ev.get("pacing_score"),
                "reason": None if ev.get("eligible") else ev.get("reason"),
            })
        scored = sorted([s for s in pool_ids if evals[s].get("pacing_score") is not None], key=lambda s: _pace_sort_key(evals[s]))
        unscored = [s for s in pool_ids if evals[s].get("eligible") and evals[s].get("pacing_score") is None]
        blocked = [s for s in pool_ids if not evals[s].get("eligible")]
        ordered = scored + unscored + blocked
        positions = [i for i, s in enumerate(chain) if s in pool_set]
        for pos, sid in zip(positions, ordered):
            paced_chain[pos] = sid
        pacing_rows.sort(key=lambda r: (r["pacing_score"] is None, -(r["pacing_score"] or 0)))

    skipped = []
    selected = None
    for sid in paced_chain:
        ev = evals[sid]
        if ev["eligible"]:
            selected = ev
            break
        skipped.append(ev)

    static_selected = next((s for s in chain if evals[s]["eligible"]), None)
    primary_eval = evals[primary_id]
    rerouted = bool(selected and selected["stream"] != primary_id and not primary_eval.get("eligible"))
    pacing_changed = bool(selected and static_selected and selected["stream"] != static_selected)

    pacing_reason = None
    if pool_ids and pacing_rows:
        parts = []
        for r in pacing_rows:
            if r["pacing_score"] is None:
                continue
            bonus = f"+{r['affinity_bonus']:.1f}" if r["affinity_bonus"] else ""
            guard = f"×{r['short_guard_factor']:.2f}" if r["short_guard_factor"] not in (None, 1.0) else ""
            w_tag = f"×w{r['weight']:.2f}" if r.get("weight") not in (None, 1.0) else ""
            parts.append(f"{r['stream']} {r['effective_pace']:.1f}{guard}{w_tag}{bonus}")
        if parts:
            pacing_reason = " > ".join(parts) + " %p/일 (리셋 시차 보정 페이스)"

    result = {
        "schema_version": 2,
        "router_enabled": bool(rp.get("enabled", False)),
        "role": role,
        "tier": eff_tier,
        "generated_at": now,
        "refreshed": refreshed,
        "primary_stream": primary_id,
        "paced_primary_stream": paced_chain[0],
        "rerouted": rerouted,
        "return_to_primary_at": primary_eval.get("reset_at_iso") if rerouted else None,
        "return_to_primary_eta": primary_eval.get("reset_eta") if rerouted else None,
        "reroute_reason": primary_eval.get("reason") if rerouted else None,
        "pacing_balance": bool(pool_ids),
        "pacing_changed": pacing_changed,
        "pacing_reason": pacing_reason,
        "pacing": pacing_rows,
        "selected": selected,
        "skipped": skipped,
        "thresholds": thresholds,
    }
    return result, evals, rp


def route_role(
    teum_mod,
    role: str = "general",
    exclude: set[str] | None = None,
    orca_only: bool = False,
    allow_refresh: bool = True,
    report: dict[str, Any] | None = None,
    tier: str | None = None,
) -> dict[str, Any]:
    result, _, _ = _route_core(teum_mod, role=role, exclude=exclude, orca_only=orca_only, allow_refresh=allow_refresh, report=report, tier=tier)
    return result


def _allocate_shares(rows: list[tuple[str, float, float]]) -> dict[str, float]:
    """(stream, score, cap_share) 목록을 상한(cap_share)이 반영된 합계 100% 유효 배분 비율로 계산합니다."""
    if not rows:
        return {}
    remaining = {sid: max(0.0, float(score)) for sid, score, _ in rows}
    caps = {sid: max(0.0, min(1.0, float(cap))) for sid, _, cap in rows}
    if sum(remaining.values()) <= 0:
        return {}
    if sum(caps.values()) < 1.0 - 1e-9:
        # 활성 계정이 적어 상한 합이 100% 미만이면 상한을 풀어 순수 점수 비율로 배분합니다.
        total = sum(remaining.values())
        return {sid: round(100.0 * val / total, 1) for sid, val in remaining.items() if val > 0}

    fixed: dict[str, float] = {}
    left_share = 1.0
    while remaining:
        total = sum(remaining.values())
        if total <= 0:
            break
        over = [sid for sid, val in remaining.items() if left_share * val / total > caps[sid] + 1e-9]
        if not over:
            for sid, val in remaining.items():
                fixed[sid] = left_share * val / total
            break
        for sid in over:
            fixed[sid] = caps[sid]
            left_share = max(0.0, left_share - caps[sid])
            remaining.pop(sid, None)
    return {sid: round(100.0 * v, 1) for sid, v in fixed.items() if v > 0}


def _allocate_slots(rows: list[tuple[str, float, int]], count: int) -> dict[str, int]:
    """(stream, weight, cap) 목록을 count개 슬롯으로 비례 배분합니다 (최대 잉여 방식 + 스트림별 상한)."""
    total = sum(w for _, w, _ in rows)
    if total <= 0:
        return {}
    quota = {sid: count * w / total for sid, w, _ in rows}
    caps = {sid: cap for sid, _, cap in rows}
    weight = {sid: w for sid, w, _ in rows}
    alloc = {sid: min(caps[sid], int(math.floor(quota[sid]))) for sid, _, _ in rows}
    remaining = count - sum(alloc.values())
    while remaining > 0:
        under = [sid for sid in alloc if alloc[sid] < caps[sid]]
        if not under:
            under = list(alloc)
        pick = max(under, key=lambda sid: (quota[sid] - alloc[sid], weight[sid]))
        alloc[pick] += 1
        remaining -= 1
    return {sid: n for sid, n in alloc.items() if n > 0}


def build_assignment(ev: dict[str, Any], slot: int, teum_mod, permission_mode: str = "default") -> dict[str, Any]:
    """한 슬롯의 실행 권고(비대화 명령·teum-cli run 명령·네이티브 권고)를 만듭니다."""
    host = ev["host"]
    stream_id = ev["stream"]
    model = ev.get("model")
    env = dict(ev.get("env") or {})
    unset_env: list[str] = []
    yolo = permission_mode == "yolo"
    try:
        bin_path = teum_mod.binary(host)
    except Exception:
        bin_path = host

    argv: list[str] = [bin_path]
    native_hint = None
    if host == "claude":
        if yolo:
            argv += ["--dangerously-skip-permissions"]
        if model:
            argv += ["--model", model]
        argv += ["-p", "<PROMPT>"]
        if stream_id == "claude":
            unset_env = ["CLAUDE_CONFIG_DIR"]
        launch = "Claude 세션: 네이티브 하위 에이전트 · 그 외: 백그라운드 CLI"
    elif host == "agy":
        if yolo:
            argv += ["--dangerously-skip-permissions"]
        if model:
            argv += ["--model", model]
        argv += ["-p", "<PROMPT>"]
        native_hint = "AGY 세션이면 invoke_subagent(네이티브)"
        launch = "AGY 세션: invoke_subagent · 그 외: agy -p"
    elif host == "codex":
        argv += ["exec"]
        if model:
            argv += ["--model", model]
        argv += ["<PROMPT>"]
        if stream_id == "codex":
            unset_env = ["CODEX_HOME"]
        launch = "Codex 세션: 네이티브 하위 에이전트 · 그 외: codex exec"
    elif host == "kiro":
        argv += ["chat", "--no-interactive"] + (["--trust-all-tools"] if yolo else [])
        if model:
            argv += ["--model", model]
        argv += ["<PROMPT>"]
        launch = "백그라운드 CLI"
    else:
        argv += ["-p", "<PROMPT>"]
        launch = "백그라운드 CLI"

    prefix = ""
    if unset_env:
        prefix = "env " + " ".join(f"-u {k}" for k in unset_env) + " "
    if env:
        prefix += " ".join(f'{k}="{v.replace(str(Path.home()), "$HOME")}"' for k, v in env.items()) + " "
    shown = []
    for x in argv:
        shown.append('"<PROMPT>"' if x == "<PROMPT>" else shlex.quote(x))
    noninteractive_cmd = prefix + " ".join(shown)

    teum_parts = ["teum-cli", "run", "--host", host]
    if ev.get("profile") and ev["profile"] != "default":
        teum_parts += ["--profile", ev["profile"]]
    if model and not (host == "agy" and stream_id == "agy-general"):
        teum_parts += ["--model", model]
    elif host == "agy" and stream_id == "agy-general":
        teum_parts += ["--stream", "agy-general"]
    teum_run_cmd = " ".join(shlex.quote(x) for x in teum_parts) + ' --prompt "<PROMPT>"'
    if yolo and host in ("claude", "agy"):
        teum_run_cmd += " -- --dangerously-skip-permissions"

    return {
        "slot": slot,
        "stream": stream_id,
        "name": ev.get("name", stream_id),
        "host": host,
        "profile": ev.get("profile"),
        "tier": ev.get("tier", "mid"),
        "model": model,
        "low_model": ev.get("low_model"),
        "mid_model": ev.get("mid_model"),
        "high_model": ev.get("high_model"),
        "fast_model": ev.get("fast_model"),
        "env": env,
        "unset_env": unset_env,
        "daily_pace": ev.get("daily_pace"),
        "effective_pace": ev.get("effective_pace"),
        "weight": ev.get("weight", 1.0),
        "weight_source": ev.get("weight_source", "neutral"),
        "weighted_pace": ev.get("weighted_pace"),
        "days_left": ev.get("days_left"),
        "spendable_percent": ev.get("spendable_percent"),
        "remaining_percent": ev.get("remaining_percent"),
        "noninteractive_argv": argv,
        "noninteractive_cmd": noninteractive_cmd,
        "teum_run_cmd": teum_run_cmd,
        "native_hint": native_hint,
        "launch": launch,
    }


def allocate_role(
    teum_mod,
    role: str = "subagent",
    count: int = 1,
    exclude: set[str] | None = None,
    orca_only: bool = False,
    allow_refresh: bool = True,
    report: dict[str, Any] | None = None,
    tier: str | None = None,
) -> dict[str, Any]:
    """병렬 N개 서브에이전트를 리셋 시차 보정 페이스 × 가중치 비율로 배분합니다."""
    if not isinstance(count, int) or count < 1 or count > 64:
        raise ValueError("--count는 1~64 사이 정수여야 합니다.")
    res, evals, rp = _route_core(teum_mod, role=role, exclude=exclude, orca_only=orca_only, allow_refresh=allow_refresh, report=report, tier=tier)
    pacing = rp["pacing"]
    default_max_share = float(pacing.get("max_share", 0.5))
    permission_mode = rp.get("permission_mode", "default")

    rows = []
    share_rows = []
    for r in res.get("pacing") or []:
        score = r.get("pacing_score")
        if not r["eligible"] or score is None or (r.get("weighted_pace") or 0) <= 0:
            continue
        factor = float(r.get("short_guard_factor") or 1.0)
        ev = evals[r["stream"]]
        stream_share = float(ev.get("max_share") if ev.get("max_share") is not None else default_max_share)
        cap = max(1, int(math.ceil(count * stream_share * factor))) if count > 1 else 1
        rows.append((r["stream"], float(score), cap))
        share_rows.append((r["stream"], float(score), stream_share * factor))

    allocation: dict[str, int] = {}
    shares: dict[str, float] = {}
    basis = "pacing"
    if rows:
        allocation = _allocate_slots(rows, count)
        shares = _allocate_shares(share_rows)
    elif res.get("selected"):
        basis = "fallback"
        sid = res["selected"]["stream"]
        allocation = {sid: count}
        shares = {sid: 100.0}
    else:
        basis = "none"

    order = sorted(allocation, key=lambda sid: _pace_sort_key(evals[sid]) if evals[sid].get("pacing_score") is not None else 0)
    assignments = []
    slot = 1
    for sid in order:
        for _ in range(allocation[sid]):
            assignments.append(build_assignment(evals[sid], slot, teum_mod, permission_mode=permission_mode))
            slot += 1

    return {
        "schema_version": 2,
        "router_enabled": bool(rp.get("enabled", False)),
        "role": role,
        "tier": res.get("tier", "mid"),
        "count": count,
        "generated_at": res["generated_at"],
        "refreshed": res["refreshed"],
        "basis": basis,
        "shares": shares,
        "allocation": allocation,
        "assignments": assignments,
        "pacing": res.get("pacing"),
        "pacing_reason": res.get("pacing_reason"),
        "selected": res.get("selected"),
        "skipped": res.get("skipped"),
        "note": "자체 호스트 슬롯은 네이티브 서브에이전트를, 타 호스트 슬롯은 noninteractive_cmd(또는 teum_run_cmd)를 TEUM_SUBAGENT_DEPTH=1로 실행하세요.",
    }


def _detect_caller(explicit: str | None = None) -> str:
    if explicit and explicit.strip():
        return explicit.strip()
    if os.environ.get("CLAUDECODE") or os.environ.get("CLAUDE_SESSION_ID"):
        return "claude-team" if os.environ.get("CLAUDE_CONFIG_DIR", "").endswith(".claude-team") else "claude"
    if os.environ.get("CODEX_THREAD_ID"):
        return "codex"
    if os.environ.get("KIRO_SESSION_ID"):
        return "kiro"
    if any(k.startswith("ANTIGRAVITY") or k.startswith("AGY_") for k in os.environ):
        return "agy"
    return "cli"


def record_route_event(teum_mod, alloc: dict[str, Any], caller: str | None = None) -> dict[str, Any] | None:
    """실제 병렬 배분 결과를 route-history.json에 저장합니다 (Teum 앱 패널 · 노치 토스트 연동)."""
    allocation = alloc.get("allocation") or {}
    if not allocation:
        return None
    now = float(alloc.get("generated_at") or time.time())
    names = {a["stream"]: a.get("name", a["stream"]) for a in (alloc.get("assignments") or [])}
    role_label = alloc.get("role", "subagent")
    tier_val = alloc.get("tier")
    if tier_val and tier_val != "mid" and role_label != "fast":
        role_label = f"{role_label}({tier_val})"
    event = {
        "id": str(uuid.uuid4()),
        "at": now,
        "role": role_label,
        "tier": tier_val or "mid",
        "count": int(alloc.get("count") or sum(allocation.values())),
        "caller": _detect_caller(caller),
        "basis": alloc.get("basis", "pacing"),
        "allocation": dict(allocation),
        "names": names,
        "pacing_reason": alloc.get("pacing_reason"),
    }
    try:
        path = history_path(teum_mod)
        existing = teum_mod.read_json(path, {})
        events = existing.get("events") if isinstance(existing, dict) and isinstance(existing.get("events"), list) else []
        cutoff = now - ROUTE_HISTORY_TTL_SECONDS
        kept = [e for e in events if isinstance(e, dict) and float(e.get("at") or 0) >= cutoff]
        kept.append(event)
        kept = kept[-ROUTE_HISTORY_MAX:]
        teum_mod.atomic_json(path, {"schema_version": 1, "events": kept})
    except Exception:
        return None
    return event


def distribution_hint(teum_mod, report: dict[str, Any], stream_id: str, model: str | None, now: float | None = None) -> str:
    """훅 끝에 붙일 분산 힌트 한 구절. 캐시 report만 읽고 refresh하지 않습니다."""
    now = time.time() if now is None else now
    rp = load_router_policy(teum_mod)
    if not rp.get("enabled", False) or not rp.get("hook_hint_enabled", True):
        return ""
    pacing = rp["pacing"]
    if not pacing.get("enabled", True):
        return ""
    thresholds = rp["thresholds"]
    stream = next((x for x in report.get("streams", []) if x.get("id") == stream_id), None)
    if not stream or not stream.get("fresh") or stream.get("error"):
        return ""

    settings_map = load_settings_stream_map(teum_mod)
    specs = resolve_stream_specs(teum_mod, rp, report)
    pool = resolve_auto_pool(rp, specs, report, settings_map)
    if stream_id not in pool:
        return ""
    capacity = load_capacity_estimates(teum_mod)
    weights = compute_stream_weights(list(dict.fromkeys([stream_id] + pool)), specs, capacity, pacing)

    cur_eff = compute_pace(stream, stream_id, model, thresholds, pacing, teum_mod).get("effective_pace")
    if cur_eff is None:
        return ""
    cur = round(cur_eff * weights[stream_id]["weight"], 2)

    host = (specs.get(stream_id) or {}).get("host") or stream_id.split("-", 1)[0]
    ratio = float(pacing.get("hint_ratio", 1.25))
    delta = float(pacing.get("hint_delta", 2.5))
    min_pace = float(pacing.get("hint_min_pace", 1.0))
    picks = []
    for sid in pool:
        if sid == stream_id:
            continue
        other_host = (specs.get(sid) or {}).get("host")
        if host == "agy" and other_host == "agy":
            continue
        ev = evaluate_candidate(report, sid, "subagent", thresholds, teum_mod, now, pacing, specs=specs, rp=rp) if sid in specs else None
        if not ev or not ev.get("eligible"):
            continue
        eff = ev.get("effective_pace")
        if eff is None:
            continue
        weighted = round(eff * weights.get(sid, {"weight": 1.0})["weight"], 2)
        if weighted < min_pace:
            continue
        if weighted >= cur * ratio or weighted >= cur + delta:
            picks.append((sid, weighted))
    if not picks:
        return ""
    picks.sort(key=lambda x: -x[1])
    return "· 분산 권고: " + "·".join(f"{sid}({p:.1f}%p/일)" for sid, p in picks) + f" 여유(현재 {cur:.1f}%p/일) → 병렬 워커 우선 배정"


def _pace_text(sel: dict[str, Any]) -> str:
    if sel.get("effective_pace") is None:
        return ""
    w = sel.get("weight")
    if w is not None and abs(float(w) - 1.0) >= 0.01:
        return f" · 페이스 {sel['effective_pace']:.1f}×{w:.2f}={sel['weighted_pace']:.1f}%p/일"
    return f" · 페이스 {sel['effective_pace']:.1f}%p/일"


def format_route_text(res: dict[str, Any]) -> str:
    sel = res.get("selected")
    if not sel:
        reasons = "; ".join(f"{x['stream']}({x['reason']})" for x in res.get("skipped", []))
        return f"[{res['role']}] 사용 가능한 스트림 없음 — {reasons}"
    model_str = sel["model"] or "default"
    line = (
        f"[{res['role']}] 선택: {sel['name']} ({sel['stream']} · model={model_str} · "
        f"잔여 {sel['remaining_percent']:.1f}% [{sel['limiting_window']}]{_pace_text(sel)})"
    )
    if res.get("pacing_changed") and res.get("pacing_reason"):
        line += f"\n  ↳ 페이스 균형: {res['pacing_reason']}"
    if res["rerouted"]:
        ret = f" · {res['return_to_primary_at']}({res['return_to_primary_eta']}) 리셋 후 {res['primary_stream']} 자동 복귀" if res.get("return_to_primary_at") else ""
        line += f"\n  ↳ 우회 사유: {res['primary_stream']} {res['reroute_reason']}{ret}"
    return line


def format_allocation_text(res: dict[str, Any]) -> str:
    if not res.get("assignments"):
        reasons = "; ".join(f"{x['stream']}({x['reason']})" for x in res.get("skipped") or [])
        return f"[{res['role']} ×{res['count']}] 배정 가능한 스트림 없음 — {reasons}"
    summary_parts = [f"{sid} {n}" for sid, n in res["allocation"].items()]
    label = "리셋 시차 보정 페이스 배분" if res["basis"] == "pacing" else "역할 체인 대체 배분"
    lines = [f"[{res['role']} ×{res['count']}] {label}: " + " · ".join(summary_parts)]
    if res.get("pacing_reason"):
        lines.append(f"  기준: {res['pacing_reason']}")
    for a in res["assignments"]:
        pace = f"{a['effective_pace']:.1f}%p/일" if a.get("effective_pace") is not None else "페이스 미확인"
        w_note = f" ×w{a['weight']:.2f}" if a.get("weight") not in (None, 1.0) else ""
        model_str = a["model"] or "default"
        lines.append(f"  #{a['slot']} {a['stream']} ({model_str} · {pace}{w_note}) → {a['noninteractive_cmd']}")
    return "\n".join(lines)


def handle_route(args, teum_mod) -> int:
    if args.init_policy:
        p = policy_path(teum_mod)
        if not p.exists() or args.force:
            teum_mod.atomic_json(p, DEFAULT_ROUTER_POLICY)
            print(f"라우터 정책 생성: {p}")
        else:
            print(f"이미 존재합니다: {p} (덮어쓰려면 --force)")
        return 0

    if args.show_policy:
        print(json.dumps(load_router_policy(teum_mod), ensure_ascii=False, indent=2))
        return 0

    if args.refresh:
        teum_mod.refresh(force=True)

    exclude = set(args.exclude or [])
    count = getattr(args, "count", None)
    tier = getattr(args, "tier", None)

    if args.matrix:
        if count:
            raise ValueError("--matrix와 --count는 함께 쓸 수 없습니다.")
        rp = load_router_policy(teum_mod)
        rep = teum_mod.status()
        out = {}
        for role in rp["roles"].keys():
            try:
                out[role] = route_role(
                    teum_mod, role=role, exclude=exclude,
                    orca_only=args.orca_only, allow_refresh=False, report=rep, tier=tier,
                )
            except ValueError as err:
                out[role] = {"role": role, "selected": None, "skipped": [], "error": str(err)}
        if args.json:
            print(json.dumps(out, ensure_ascii=False, indent=2))
        else:
            for role, res in out.items():
                print(format_route_text(res))
        return 0

    if count is not None:
        if args.exec_run:
            raise ValueError("--count는 배분 권고 전용입니다. --exec와 함께 쓸 수 없습니다.")
        alloc = allocate_role(
            teum_mod,
            role=args.role,
            count=count,
            exclude=exclude,
            orca_only=args.orca_only,
            allow_refresh=not args.no_refresh,
            tier=tier,
        )
        if not getattr(args, "no_record", False) and not args.dry_run and alloc.get("assignments"):
            record_route_event(teum_mod, alloc, caller=getattr(args, "caller", None))
        if args.json:
            print(json.dumps(alloc, ensure_ascii=False, indent=2))
        else:
            print(format_allocation_text(alloc))
        return 0 if alloc.get("assignments") else 75

    res = route_role(
        teum_mod,
        role=args.role,
        exclude=exclude,
        orca_only=args.orca_only,
        allow_refresh=not args.no_refresh,
        tier=tier,
    )

    if args.exec_run:
        sel = res.get("selected")
        if not sel:
            print(format_route_text(res), file=sys.stderr)
            return 75
        if not args.prompt:
            raise ValueError("--exec 사용 시 --prompt가 필요합니다.")
        class _RunArgs:
            pass
        ra = _RunArgs()
        ra.host = sel["host"]
        ra.profile = None if sel["profile"] == "default" else sel["profile"]
        ra.stream = sel["stream"]
        ra.model = sel["model"]
        ra.prompt = args.prompt
        ra.dry_run = args.dry_run
        ra.refresh = False
        ra.no_refresh = True
        ra.extra = args.extra[1:] if args.extra[:1] == ["--"] else list(args.extra)
        if not args.dry_run:
            print(format_route_text(res), file=sys.stderr)
        return teum_mod.run(ra)

    if args.json:
        print(json.dumps(res, ensure_ascii=False, indent=2))
    else:
        print(format_route_text(res))
    return 0 if res.get("selected") else 75


def register_subparser(commands) -> None:
    s = commands.add_parser("route", help="역할·잔여 한도·리셋 시차 보정 페이스 기준 최적 CLI/모델 자동 선택")
    s.add_argument("--role", default="general", help="작업 역할 (subagent|general|coding|review|writing|design|fast 또는 커스텀 역할)")
    s.add_argument("--tier", choices=["low", "mid", "high"], help="모델 등급 (low=경량, mid=기본, high=상위). 각 계정의 설정 모델로 자동 번역")
    s.add_argument("--count", type=int, help="병렬 서브에이전트 N개를 페이스 × 가중치 비율로 스트림별 배분 (assignments 반환)")
    s.add_argument("--exclude", action="append", default=[], help="제외할 스트림 ID (반복 가능)")
    s.add_argument("--orca-only", action="store_true", help="Orca 네이티브 지원 에이전트만 후보로 사용")
    s.add_argument("--matrix", action="store_true", help="모든 역할별 현재 선택·우회·복귀 시각 표 출력")
    s.add_argument("--json", action="store_true", help="JSON 출력")
    s.add_argument("--refresh", action="store_true", help="판정 전 최신 사용량 강제 새로고침")
    s.add_argument("--no-refresh", action="store_true", help="만료 시 자동 새로고침 끄기")
    s.add_argument("--no-record", action="store_true", help="route-history.json 기록 및 노치 알림 트리거 건너뛰기")
    s.add_argument("--caller", help="호출자 태그(예: agy, claude, codex, cli)")
    s.add_argument("--exec", dest="exec_run", action="store_true", help="선택된 CLI/모델로 즉시 단발 실행(teum-cli run 위임)")
    s.add_argument("--prompt", help="--exec에 전달할 프롬프트")
    s.add_argument("--dry-run", action="store_true", help="--exec 계획만 출력")
    s.add_argument("--show-policy", action="store_true", help="현재 라우터 정책 JSON 출력")
    s.add_argument("--init-policy", action="store_true", help="커스텀 정책 파일(router-policy.json) 초기화")
    s.add_argument("--force", action="store_true", help="--init-policy 덮어쓰기")
    s.add_argument("extra", nargs="*", help="--exec 시 하위 CLI에 넘길 추가 인자")
