"""리셋 시차 보정 페이스 라우팅 · 자동/수동 가중치 · --count 배분 · route-history · 훅 분산 힌트 테스트."""
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

CLI = Path(__file__).resolve().parents[1]
if str(CLI) not in sys.path:
    sys.path.insert(0, str(CLI))

spec = importlib.util.spec_from_file_location('teum_cli_pacing', CLI / 'teum_cli.py')
t = importlib.util.module_from_spec(spec)
spec.loader.exec_module(t)
import router as r  # noqa: E402

H = 3600.0
D = 86400.0

# 다중 계정 커스텀 router-policy.json 예시 스냅샷
MULTI_ACCOUNT_POLICY = {
    'schema_version': 2,
    'enabled': True,
    'hook_hint_enabled': True,
    'notch_notice_enabled': True,
    'permission_mode': 'yolo',
    'pacing': {
        'enabled': True,
        'weight_mode': 'auto_capacity',
        'pool_streams': ['claude', 'claude-team', 'agy-general'],
    },
    'streams': {
        'claude': {'enabled': True, 'default_model': 'opus', 'fast_model': 'sonnet'},
        'claude-team': {'enabled': True, 'default_model': 'opus', 'fast_model': 'sonnet'},
        'agy-general': {'enabled': True, 'default_model': None, 'fast_model': None},
        'agy-claude': {'enabled': False, 'default_model': 'claude-opus-5-5', 'fast_model': 'claude-sonnet-5-5'},
        'codex-alt': {'enabled': False, 'default_model': None, 'fast_model': None},
        'kiro': {'enabled': False, 'default_model': None, 'fast_model': None},
    },
    'roles': {
        'subagent': {'candidates': ['claude-team', 'claude', 'agy-general', 'agy-claude', 'kiro'], 'pacing_balance': True},
        'orchestrator': {'candidates': ['agy-general', 'claude', 'claude-team'], 'pacing_balance': True},
        'general': {'candidates': ['agy-general', 'claude', 'claude-team'], 'pacing_balance': True},
        'ui_design': {'candidates': ['claude', 'claude-team', 'agy-general', 'agy-claude'], 'pacing_balance': True},
        'coding': {'candidates': ['claude', 'claude-team', 'agy-claude', 'agy-general', 'kiro'], 'pacing_balance': True},
        'review': {'candidates': ['claude', 'claude-team', 'agy-general', 'kiro'], 'pacing_balance': True},
        'creative': {'candidates': ['agy-general', 'claude', 'claude-team', 'agy-claude', 'kiro'], 'pacing_balance': True},
        'writing': {'candidates': ['agy-general', 'claude', 'claude-team', 'agy-claude', 'kiro'], 'pacing_balance': True},
        'design': {'candidates': ['agy-general', 'claude', 'claude-team', 'agy-claude', 'kiro'], 'pacing_balance': True},
        'fast': {'candidates': ['agy-general', 'claude-team', 'claude', 'kiro'], 'pacing_balance': True},
        'fable': {'candidates': ['claude', 'claude-team'], 'pacing_balance': False, 'manual_only': True},
        'codex_manual': {'candidates': ['codex-alt'], 'pacing_balance': False, 'manual_only': True},
    },
}


class RouterPacingTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.data = Path(self.tmp.name)
        for target, value in [('DATA', self.data), ('binary', lambda host: '/fake/' + host)]:
            p = patch.object(t, target, value)
            p.start()
            self.addCleanup(p.stop)
        self.refresh = patch.object(t, 'refresh')
        self.refresh_mock = self.refresh.start()
        self.addCleanup(self.refresh.stop)
        self.env = patch.dict(os.environ, {}, clear=True)
        self.env.start()
        self.addCleanup(self.env.stop)
        self.now = time.time()
        self.fixtures = {
            'agy-general': self.snap(self.w('5h-g', 2, 18000, 4.9 * H, 'Gemini'), self.w('wk-g', 26, 604800, 6.0 * D, 'Gemini')),
            'claude': self.snap(self.w('wk', 4, 604800, 6.4 * D), self.w('wk-fable', 0, 604800, 6.4 * D, 'Fable')),
            'claude-team': self.snap(self.w('5h', 2, 18000, 4.9 * H), self.w('wk', 74, 604800, 12.5 * H), self.w('wk-fable', 26, 604800, 12.5 * H, 'Fable')),
            'agy-claude': self.snap(self.w('5h-c', 0, 18000, 1 * H, 'Claude and GPT'), self.w('wk-c', 50, 604800, 4.75 * D, 'Claude and GPT')),
            'codex-alt': self.snap(self.w('5h', 0, 18000, 5 * H), self.w('wk', 6, 604800, 5.4 * D)),
            'kiro': self.snap(self.w('mo', 0.1, None, 29.8 * D)),
        }
        self.save()
        t.atomic_json(self.data / 'settings.json', {
            'streams': [
                {'id': 'codex-alt', 'name': '코덱스 보조', 'source': 'codex', 'profile': 'alt', 'visible': True, 'connected': True},
            ]
        })
        t.atomic_json(self.data / 'router-policy.json', MULTI_ACCOUNT_POLICY)

    # ---- fixtures -------------------------------------------------------
    def w(self, wid, used, seconds, reset_in, scope=None):
        return dict(id=wid, title=wid, usedPercent=used, windowSeconds=seconds, scope=scope, extra=False, resetsAt=self.now + reset_in)

    def snap(self, *windows):
        return {'fetchedAt': self.now, 'windows': list(windows)}

    def save(self):
        t.atomic_json(self.data / 'readings.json', self.fixtures)

    def set_used(self, stream, wid, used):
        next(x for x in self.fixtures[stream]['windows'] if x['id'] == wid)['usedPercent'] = used
        self.save()

    def route(self, role):
        return r.route_role(t, role=role, allow_refresh=False, report=t.status(self.now))

    def pace_of(self, res, stream):
        return next(x for x in res['pacing'] if x['stream'] == stream)

    # ---- 페이스 계산 ----------------------------------------------------
    def test_pace_formula_matches_plan(self):
        res = self.route('subagent')
        team = self.pace_of(res, 'claude-team')
        self.assertAlmostEqual(team['spendable_percent'], 16.0, places=1)
        self.assertAlmostEqual(team['days_left'], 12.5 / 24, places=2)
        self.assertAlmostEqual(team['daily_pace'], 16 / (12.5 / 24), delta=0.05)
        self.assertAlmostEqual(self.pace_of(res, 'claude')['daily_pace'], 86 / 6.4, delta=0.05)
        self.assertAlmostEqual(self.pace_of(res, 'agy-general')['daily_pace'], 64 / 6.0, delta=0.05)
        sel = res['selected']
        for key in ['daily_pace', 'days_left', 'spendable_percent', 'weight', 'weighted_pace']:
            self.assertIn(key, sel)

    def test_days_left_floor_quarter_day(self):
        self.fixtures['claude-team']['windows'][1]['resetsAt'] = self.now + 1 * H
        self.save()
        team = self.pace_of(self.route('subagent'), 'claude-team')
        self.assertEqual(team['days_left'], 0.25)
        self.assertAlmostEqual(team['daily_pace'], 16 / 0.25, delta=0.05)

    def test_spendable_never_negative(self):
        self.set_used('claude-team', 'wk', 93)
        team = self.pace_of(self.route('subagent'), 'claude-team')
        self.assertEqual(team['spendable_percent'], 0.0)
        self.assertEqual(team['daily_pace'], 0.0)

    def test_scoped_fable_window_not_used_for_opus_pace(self):
        self.set_used('claude', 'wk-fable', 95)
        self.assertAlmostEqual(self.pace_of(self.route('subagent'), 'claude')['daily_pace'], 86 / 6.4, delta=0.05)

    def test_expired_window_has_no_pace(self):
        self.fixtures['claude']['windows'][0]['resetsAt'] = self.now - 10
        self.fixtures['claude']['fetchedAt'] = self.now - 60
        self.save()
        ev = r.evaluate_candidate(t.status(self.now), 'claude', 'subagent', r.DEFAULT_ROUTER_POLICY['thresholds'], t, self.now)
        self.assertIsNone(ev['daily_pace'])

    # ---- 추정 토큰량 자동 가중치 + 수동 배수 우선 ------------------------
    def test_auto_capacity_weight_from_plan_capacity(self):
        # claude: 12M/pt, claude-team: 3M/pt → 기하평균 6M → claude 2.0x, claude-team 0.5x, agy-general(미측정) 1.0x
        t.atomic_json(self.data / 'plan-capacity.json', {
            'version': 1,
            'estimates': {
                'claude': {'tokensPerPoint': 12_000_000, 'points': 100, 'windows': 3, 'method': 'teum-ledger'},
                'claude-team': {'tokensPerPoint': 3_000_000, 'points': 50, 'windows': 2, 'method': 'teum-ledger'},
                'agy-general': {'tokensPerPoint': None, 'points': 0, 'windows': 0, 'method': 'none'},
            },
        })
        res = self.route('subagent')
        cl = self.pace_of(res, 'claude')
        tm = self.pace_of(res, 'claude-team')
        ag = self.pace_of(res, 'agy-general')
        self.assertEqual(cl['weight_source'], 'auto_capacity')
        self.assertEqual(tm['weight_source'], 'auto_capacity')
        self.assertEqual(ag['weight_source'], 'neutral')
        self.assertAlmostEqual(cl['weight'], 2.0, places=2)
        self.assertAlmostEqual(tm['weight'], 0.5, places=2)
        self.assertEqual(ag['weight'], 1.0)
        # claude 13.4 * 2.0 = 26.9 > claude-team 30.7 * 0.5 = 15.4 → claude 승!
        self.assertEqual(res['selected']['stream'], 'claude')

    def test_manual_weight_overrides_auto_capacity(self):
        t.atomic_json(self.data / 'plan-capacity.json', {
            'version': 1,
            'estimates': {
                'claude': {'tokensPerPoint': 12_000_000, 'points': 100},
                'claude-team': {'tokensPerPoint': 3_000_000, 'points': 50},
            },
        })
        pol = json.loads(json.dumps(MULTI_ACCOUNT_POLICY))
        pol['streams']['agy-general']['weight'] = 2.5
        pol['streams']['claude']['weight'] = 0.5
        t.atomic_json(self.data / 'router-policy.json', pol)
        res = self.route('subagent')
        self.assertEqual(self.pace_of(res, 'agy-general')['weight_source'], 'manual')
        self.assertEqual(self.pace_of(res, 'agy-general')['weight'], 2.5)
        self.assertEqual(self.pace_of(res, 'claude')['weight_source'], 'manual')
        self.assertEqual(self.pace_of(res, 'claude')['weight'], 0.5)
        # agy-general 10.7 * 2.5 = 26.75 > claude-team 30.7 * 0.5 = 15.4
        self.assertEqual(res['selected']['stream'], 'agy-general')

    def test_single_measured_stream_stays_neutral(self):
        # 1개만 측정되었으면 비교 대상이 없으므로 모두 1.0 중립
        t.atomic_json(self.data / 'plan-capacity.json', {
            'version': 1,
            'estimates': {'claude': {'tokensPerPoint': 12_000_000, 'points': 100}},
        })
        res = self.route('subagent')
        for row in res['pacing']:
            self.assertEqual(row['weight'], 1.0)
            self.assertEqual(row['weight_source'], 'neutral')

    # ---- 공개판 무설정(Zero-Config) 동적 스트림 & 안전 기본 권한 --------
    def test_public_zero_config_dynamic_streams_and_safe_default_permissions(self):
        (self.data / 'router-policy.json').unlink()
        t.atomic_json(self.data / 'settings.json', {
            'streams': [
                {'id': 'claude', 'name': '클로드', 'source': 'claude', 'profile': '', 'visible': True, 'connected': True},
                {'id': 'codex-work', 'name': '코덱스 회사', 'source': 'codex', 'profile': 'work', 'visible': True, 'connected': True},
            ]
        })
        t.atomic_json(self.data / 'readings.json', {
            'claude': self.snap(self.w('wk', 20, 604800, 5.0 * D)),
            'codex-work': self.snap(self.w('wk', 10, 604800, 3.0 * D)),
        })
        alloc = r.allocate_role(t, role='subagent', count=4, allow_refresh=False, report=t.status(self.now))
        self.assertFalse(alloc['router_enabled'])
        # 공개 기본값은 enabled=False → 훅 분산 힌트도 꺼짐
        self.assertEqual(t.pacing_hint(t.status(self.now), 'claude', 'opus', 'claude', self.now), '')
        self.assertEqual(set(alloc['allocation'].keys()), {'claude', 'codex-work'})
        self.assertEqual(sum(alloc['allocation'].values()), 4)
        for a in alloc['assignments']:
            # 공개판 기본은 permission_mode='default' → 위험 플래그 미포함
            self.assertNotIn('--dangerously-skip-permissions', a['noninteractive_cmd'])
            if a['stream'] == 'codex-work':
                self.assertIn('CODEX_HOME="$HOME/.codex-work"', a['noninteractive_cmd'])

    # ---- 균형 선택 ------------------------------------------------------
    def test_imminent_reset_claude_team_wins_every_paced_role(self):
        for role in ['subagent', 'general', 'fast', 'coding', 'review', 'ui_design', 'creative', 'orchestrator', 'writing', 'design']:
            res = self.route(role)
            self.assertEqual(res['selected']['stream'], 'claude-team', role)
            self.assertFalse(res['rerouted'], role)
        general = self.route('general')
        self.assertTrue(general['pacing_changed'])
        self.assertEqual(general['primary_stream'], 'agy-general')
        self.assertEqual(general['paced_primary_stream'], 'claude-team')
        self.assertIn('리셋 시차 보정', general['pacing_reason'])

    def test_affinity_keeps_role_preference_when_paces_are_close(self):
        self.set_used('claude-team', 'wk', 92)
        self.set_used('claude', 'wk', 21)
        res = self.route('general')
        self.assertEqual(res['selected']['stream'], 'agy-general')
        self.assertFalse(res['pacing_changed'])
        self.assertEqual(self.route('coding')['selected']['stream'], 'claude')

    def test_clearly_larger_pace_overrides_role_preference(self):
        self.set_used('claude-team', 'wk', 92)
        res = self.route('general')
        self.assertEqual(res['selected']['stream'], 'claude')
        self.assertTrue(res['pacing_changed'])
        self.set_used('claude', 'wk', 70)
        res = self.route('coding')
        self.assertEqual(res['selected']['stream'], 'agy-general')

    def test_non_pool_positions_preserved(self):
        for sid, wid in [('claude', 'wk'), ('claude-team', 'wk'), ('agy-general', 'wk-g')]:
            self.set_used(sid, wid, 97)
        res = self.route('coding')
        self.assertEqual(res['selected']['stream'], 'agy-claude')
        self.assertTrue(res['rerouted'])
        self.assertIsNotNone(res['return_to_primary_at'])

    def test_manual_roles_never_paced(self):
        fable = self.route('fable')
        self.assertEqual(fable['selected']['stream'], 'claude')
        self.assertEqual(fable['selected']['model'], 'fable')
        self.assertFalse(fable['pacing_balance'])
        self.assertEqual(fable['pacing'], [])
        self.assertEqual(self.route('codex_manual')['selected']['stream'], 'codex-alt')
        rp = r.load_router_policy(t)
        rp['role_options']['fable'] = {'pacing_balance': True}
        self.assertFalse(r.role_paces(rp, 'fable'))

    def test_short_window_guard_penalty_and_exclusion(self):
        self.set_used('claude-team', '5h', 85)
        res = self.route('subagent')
        team = self.pace_of(res, 'claude-team')
        self.assertAlmostEqual(team['short_guard_factor'], 1 / 3, places=2)
        self.assertLess(team['effective_pace'], team['daily_pace'])
        self.assertEqual(res['selected']['stream'], 'claude')
        self.set_used('claude-team', '5h', 92)
        res = self.route('subagent')
        self.assertFalse(self.pace_of(res, 'claude-team')['eligible'])
        self.assertNotIn('claude-team', [a['stream'] for a in r.allocate_role(t, 'subagent', 4, allow_refresh=False, report=t.status(self.now))['assignments']])

    def test_pacing_can_be_disabled(self):
        pol = json.loads(json.dumps(MULTI_ACCOUNT_POLICY))
        pol['pacing']['enabled'] = False
        t.atomic_json(self.data / 'router-policy.json', pol)
        self.assertEqual(self.route('general')['selected']['stream'], 'agy-general')

    def test_dict_role_form_and_model_overrides(self):
        pol = json.loads(json.dumps(MULTI_ACCOUNT_POLICY))
        pol['roles']['custom'] = {
            'candidates': ['agy-general', 'claude'],
            'pacing_balance': True,
            'model_overrides': {'claude': 'sonnet'},
        }
        t.atomic_json(self.data / 'router-policy.json', pol)
        res = self.route('custom')
        self.assertEqual(res['selected']['stream'], 'claude')
        self.assertEqual(res['selected']['model'], 'sonnet')

    # ---- --count N 배분 & route-history.json 기록 -----------------------
    def allocate(self, count, role='subagent'):
        return r.allocate_role(t, role=role, count=count, allow_refresh=False, report=t.status(self.now))

    def test_count_four_proportional_split(self):
        res = self.allocate(4)
        self.assertEqual(res['basis'], 'pacing')
        self.assertEqual(res['allocation'], {'claude-team': 2, 'claude': 1, 'agy-general': 1})
        self.assertEqual([a['slot'] for a in res['assignments']], [1, 2, 3, 4])
        by = {a['stream']: a for a in res['assignments']}
        self.assertEqual(by['claude-team']['env']['CLAUDE_CONFIG_DIR'], str(Path.home() / '.claude-team'))
        self.assertIn('CLAUDE_CONFIG_DIR="$HOME/.claude-team"', by['claude-team']['noninteractive_cmd'])
        self.assertIn('--dangerously-skip-permissions --model opus -p', by['claude-team']['noninteractive_cmd'])
        self.assertEqual(by['claude']['unset_env'], ['CLAUDE_CONFIG_DIR'])
        self.assertTrue(by['claude']['noninteractive_cmd'].startswith('env -u CLAUDE_CONFIG_DIR '))
        self.assertIn('invoke_subagent', by['agy-general']['native_hint'])

    def test_count_one_matches_single_route(self):
        self.assertEqual(self.allocate(1)['assignments'][0]['stream'], self.route('subagent')['selected']['stream'])

    def test_count_cap_prevents_overconcentration(self):
        self.fixtures['claude-team']['windows'][1]['resetsAt'] = self.now + 2 * H
        self.save()
        res = self.allocate(4)
        self.assertLessEqual(res['allocation']['claude-team'], 2)
        self.assertEqual(sum(res['allocation'].values()), 4)
        res = self.allocate(8)
        self.assertLessEqual(res['allocation']['claude-team'], 4)
        self.assertEqual(sum(res['allocation'].values()), 8)

    def test_count_relaxes_cap_when_only_one_stream_left(self):
        self.set_used('claude', 'wk', 97)
        self.set_used('agy-general', 'wk-g', 97)
        res = self.allocate(3)
        self.assertEqual(res['allocation'], {'claude-team': 3})

    def test_count_falls_back_to_chain_when_pool_exhausted(self):
        for sid, wid in [('claude', 'wk'), ('claude-team', 'wk'), ('agy-general', 'wk-g')]:
            self.set_used(sid, wid, 97)
        res = self.allocate(3)
        self.assertEqual(res['basis'], 'fallback')
        self.assertEqual(res['allocation'], {'agy-claude': 3})
        self.assertIn('--model claude-opus-5-5', res['assignments'][0]['noninteractive_cmd'])

    def test_count_cli_records_route_history_and_respects_no_record(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(t.main(['route', '--role', 'subagent', '--count', '4', '--json', '--no-refresh', '--caller', 'agy']), 0)
        payload = json.loads(out.getvalue())
        self.assertEqual(payload['count'], 4)
        hist = json.loads((self.data / 'route-history.json').read_text())
        self.assertEqual(len(hist['events']), 1)
        self.assertEqual(hist['events'][0]['caller'], 'agy')
        self.assertEqual(hist['events'][0]['allocation'], {'claude-team': 2, 'claude': 1, 'agy-general': 1})

        # --no-record 는 기록을 추가하지 않음
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(t.main(['route', '--role', 'subagent', '--count', '2', '--json', '--no-refresh', '--no-record']), 0)
        hist2 = json.loads((self.data / 'route-history.json').read_text())
        self.assertEqual(len(hist2['events']), 1)

    def test_count_cli_validation_and_matrix(self):
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(t.main(['route', '--role', 'subagent', '--count', '0', '--no-refresh']), 2)
            self.assertEqual(t.main(['route', '--matrix', '--count', '2']), 2)
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(t.main(['route', '--matrix', '--json']), 0)
        matrix = json.loads(out.getvalue())
        self.assertEqual(matrix['subagent']['selected']['stream'], 'claude-team')
        self.assertEqual(matrix['fable']['selected']['stream'], 'claude')

    def test_three_tier_model_translation_and_shares(self):
        pol = json.loads(json.dumps(MULTI_ACCOUNT_POLICY))
        pol['streams']['agy-general']['fast_model'] = 'gemini-4-hydrogen-low'
        pol['streams']['agy-general']['default_model'] = 'gemini-4-neon-medium'
        pol['streams']['agy-general']['high_model'] = 'gemini-4-neon-xhigh'
        pol['streams']['claude']['fast_model'] = 'haiku'
        pol['streams']['claude']['default_model'] = 'sonnet'
        pol['streams']['claude']['high_model'] = 'opus'
        t.atomic_json(self.data / 'router-policy.json', pol)

        low = r.allocate_role(t, role='subagent', count=4, tier='low', allow_refresh=False, report=t.status(self.now))
        high = r.allocate_role(t, role='subagent', count=4, tier='high', allow_refresh=False, report=t.status(self.now))
        self.assertEqual(low['tier'], 'low')
        self.assertEqual(high['tier'], 'high')
        self.assertAlmostEqual(sum(low['shares'].values()), 100.0, delta=0.3)
        by_low = {a['stream']: a for a in low['assignments']}
        by_high = {a['stream']: a for a in high['assignments']}
        self.assertEqual(by_low['agy-general']['model'], 'gemini-4-hydrogen-low')
        self.assertIn('--model gemini-4-hydrogen-low', by_low['agy-general']['noninteractive_cmd'])
        self.assertEqual(by_high['agy-general']['model'], 'gemini-4-neon-xhigh')
        self.assertEqual(by_low['claude']['model'], 'haiku')
        self.assertEqual(by_high['claude']['model'], 'opus')

    # ---- 훅 분산 힌트 ---------------------------------------------------
    def hook_text(self, host, payload, env=None):
        out = io.StringIO()
        with patch.dict(os.environ, env or {}), patch('sys.stdin', io.StringIO(json.dumps(payload))), contextlib.redirect_stdout(out):
            t.main(['hook', '--host', host, '--event', 'SessionStart'])
        data = json.loads(out.getvalue())
        if host == 'agy':
            return data['injectSteps'][0]['ephemeralMessage']
        return data['hookSpecificOutput']['additionalContext']

    def test_agy_hook_recommends_claude_pools(self):
        text = self.hook_text('agy', {'sessionId': 'a1', 'modelId': 'gemini-4-argon-medium'})
        self.assertIn('Teum [agy-general]', text)
        self.assertIn('분산 권고: claude-team(30.7%p/일)·claude(13.4%p/일)', text)
        self.assertTrue(text.rstrip().endswith('병렬 워커 우선 배정'))
        self.refresh_mock.assert_not_called()

    def test_claude_team_hook_stays_quiet_when_it_is_the_best(self):
        text = self.hook_text('claude', {'session_id': 'c1'}, {'CLAUDE_CONFIG_DIR': str(Path.home() / '.claude-team')})
        self.assertIn('Teum [claude-team]', text)
        self.assertNotIn('분산 권고', text)

    def test_claude_hook_recommends_agy_when_agy_clearly_ahead(self):
        self.set_used('claude-team', 'wk', 92)
        self.set_used('claude', 'wk', 75)
        text = self.hook_text('claude', {'session_id': 'c2'})
        self.assertIn('Teum [claude]', text)
        self.assertIn('분산 권고: agy-general(10.7%p/일)', text)

    def test_hint_silent_when_paces_similar(self):
        self.set_used('claude-team', 'wk', 92)
        self.set_used('claude', 'wk', 21)
        text = self.hook_text('agy', {'sessionId': 'a2', 'modelId': 'gemini-4-argon-medium'})
        self.assertNotIn('분산 권고', text)

    def test_hint_never_for_other_hosts_and_never_refreshes(self):
        rep = t.status(self.now)
        self.assertEqual(t.pacing_hint(rep, 'codex-alt', 'gpt-6.1-sol', 'codex', self.now), '')
        self.assertEqual(t.pacing_hint(rep, 'kiro', None, 'kiro', self.now), '')
        self.fixtures['agy-general']['fetchedAt'] = self.now - 900
        self.save()
        self.assertEqual(t.pacing_hint(t.status(self.now), 'agy-general', 'gemini-4-argon-medium', 'agy', self.now), '')
        self.refresh_mock.assert_not_called()


if __name__ == '__main__':
    unittest.main()
