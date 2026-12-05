import Foundation
import SwiftUI
import QuotaModel

/// `router-policy.json` 및 `route-history.json`을 읽고 저장하며,
/// `teum-cli route`와 같은 공식으로 실시간 에이전트 배분·가중치·역할별 추천을 계산합니다.
struct RouterStreamConfig: Codable, Equatable {
    var enabled: Bool?
    var weight: Double?
    var defaultModel: String?
    var fastModel: String?
    var highModel: String?
    var maxShare: Double?
    var orcaAgent: String?
    var orcaModel: String?
    var orcaEffort: String?
    var orcaAccount: String?
    var env: [String: String]?
    var yoloExtra: [String]?

    enum CodingKeys: String, CodingKey {
        case enabled, weight, env
        case defaultModel = "default_model"
        case fastModel = "fast_model"
        case highModel = "high_model"
        case maxShare = "max_share"
        case orcaAgent = "orca_agent"
        case orcaModel = "orca_model"
        case orcaEffort = "orca_effort"
        case orcaAccount = "orca_account"
        case yoloExtra = "yolo_extra"
    }
}

struct RouterRoleConfig: Equatable {
    var candidates: [String] = []
    var pacingBalance: Bool = true
    var affinityBonus: Double? = nil
    var modelOverrides: [String: String] = [:]
    var manualOnly: Bool = false
}

struct RouterThresholds: Codable, Equatable {
    var shortMinRemaining: Double = 10.0
    var weeklyMinRemaining: Double = 5.0
    var autoRefreshOnReset: Bool = true

    enum CodingKeys: String, CodingKey {
        case shortMinRemaining = "short_min_remaining"
        case weeklyMinRemaining = "weekly_min_remaining"
        case autoRefreshOnReset = "auto_refresh_on_reset"
    }
}

struct RouterPacingConfig: Codable, Equatable {
    var enabled: Bool = true
    var weightMode: String = "auto_capacity" // "auto_capacity" | "manual_only"
    var autoWeightMin: Double = 0.25
    var autoWeightMax: Double = 3.0
    var reservePercent: Double = 10.0
    var minDaysLeft: Double = 0.25
    var shortGuardRemaining: Double = 25.0
    var shortGuardFloor: Double = 0.25
    var affinityBonus: Double = 1.5
    var poolStreams: [String] = []
    var maxShare: Double = 0.5
    var hintRatio: Double = 1.25
    var hintDelta: Double = 2.5
    var hintMinPace: Double = 1.0

    enum CodingKeys: String, CodingKey {
        case enabled
        case weightMode = "weight_mode"
        case autoWeightMin = "auto_weight_min"
        case autoWeightMax = "auto_weight_max"
        case reservePercent = "reserve_percent"
        case minDaysLeft = "min_days_left"
        case shortGuardRemaining = "short_guard_remaining"
        case shortGuardFloor = "short_guard_floor"
        case affinityBonus = "affinity_bonus"
        case poolStreams = "pool_streams"
        case maxShare = "max_share"
        case hintRatio = "hint_ratio"
        case hintDelta = "hint_delta"
        case hintMinPace = "hint_min_pace"
    }
}

struct RouterPolicy: Equatable {
    static let manualOnlyRoleNames: Set<String> = ["fable", "codex_manual"]
    static let defaultRoleOrder = ["subagent", "general", "coding", "review", "writing", "design", "fast"]
    static let defaultAutoPoolExcluded: Set<String> = ["grok", "agy-claude"]

    var schemaVersion: Int = 2
    var enabled: Bool = false
    var hookHintEnabled: Bool = true
    var notchNoticeEnabled: Bool = true
    var permissionMode: String = "default" // "default" | "yolo"
    var thresholds = RouterThresholds()
    var pacing = RouterPacingConfig()
    var streams: [String: RouterStreamConfig] = [:]
    var roles: [String: RouterRoleConfig] = Self.defaultRoles()
    var roleOrder: [String] = Self.defaultRoleOrder

    static func defaultRoles() -> [String: RouterRoleConfig] {
        var out: [String: RouterRoleConfig] = [:]
        for name in defaultRoleOrder {
            out[name] = RouterRoleConfig(candidates: [], pacingBalance: true)
        }
        return out
    }

    var orderedRoleNames: [String] {
        var out: [String] = []
        for k in roleOrder where roles[k] != nil && !out.contains(k) { out.append(k) }
        for k in roles.keys.sorted() where !out.contains(k) { out.append(k) }
        return out
    }

    func rolePaces(_ role: String) -> Bool {
        if Self.manualOnlyRoleNames.contains(role) { return false }
        guard let r = roles[role], !r.manualOnly else { return false }
        return pacing.enabled && r.pacingBalance
    }

    func isStreamEnabled(_ stream: Stream) -> Bool {
        if let explicit = streams[stream.id]?.enabled { return explicit }
        if !pacing.poolStreams.isEmpty { return pacing.poolStreams.contains(stream.id) }
        if Self.defaultAutoPoolExcluded.contains(stream.id) { return false }
        return ["claude", "codex", "agy", "kiro"].contains(stream.source)
    }

    static func load(from data: Data) -> RouterPolicy {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return RouterPolicy()
        }
        var p = RouterPolicy()
        if let v = obj["schema_version"] as? Int { p.schemaVersion = v }
        if let v = obj["enabled"] as? Bool { p.enabled = v }
        if let v = obj["hook_hint_enabled"] as? Bool { p.hookHintEnabled = v }
        if let v = obj["notch_notice_enabled"] as? Bool { p.notchNoticeEnabled = v }
        if let v = obj["permission_mode"] as? String, v == "default" || v == "yolo" { p.permissionMode = v }

        if let th = obj["thresholds"] as? [String: Any] {
            if let v = th["short_min_remaining"] as? Double { p.thresholds.shortMinRemaining = v }
            if let v = th["weekly_min_remaining"] as? Double { p.thresholds.weeklyMinRemaining = v }
            if let v = th["auto_refresh_on_reset"] as? Bool { p.thresholds.autoRefreshOnReset = v }
        }
        if let pc = obj["pacing"] as? [String: Any] {
            if let v = pc["enabled"] as? Bool { p.pacing.enabled = v }
            if let v = pc["weight_mode"] as? String { p.pacing.weightMode = v }
            if let v = pc["auto_weight_min"] as? Double { p.pacing.autoWeightMin = v }
            if let v = pc["auto_weight_max"] as? Double { p.pacing.autoWeightMax = v }
            if let v = pc["reserve_percent"] as? Double { p.pacing.reservePercent = v }
            if let v = pc["min_days_left"] as? Double { p.pacing.minDaysLeft = v }
            if let v = pc["short_guard_remaining"] as? Double { p.pacing.shortGuardRemaining = v }
            if let v = pc["short_guard_floor"] as? Double { p.pacing.shortGuardFloor = v }
            if let v = pc["affinity_bonus"] as? Double { p.pacing.affinityBonus = v }
            if let v = pc["pool_streams"] as? [String] { p.pacing.poolStreams = v }
            if let v = pc["max_share"] as? Double { p.pacing.maxShare = v }
            if let v = pc["hint_ratio"] as? Double { p.pacing.hintRatio = v }
            if let v = pc["hint_delta"] as? Double { p.pacing.hintDelta = v }
            if let v = pc["hint_min_pace"] as? Double { p.pacing.hintMinPace = v }
        }
        if let st = obj["streams"] as? [String: Any] {
            let decoder = JSONDecoder()
            for (sid, raw) in st {
                if let sub = try? JSONSerialization.data(withJSONObject: raw),
                   let cfg = try? decoder.decode(RouterStreamConfig.self, from: sub) {
                    p.streams[sid] = cfg
                }
            }
        }
        let roleOpts = obj["role_options"] as? [String: [String: Any]] ?? [:]
        if let rawRoles = obj["roles"] as? [String: Any] {
            var parsed: [String: RouterRoleConfig] = p.roles
            var order = p.roleOrder
            for (name, val) in rawRoles {
                var rc = parsed[name] ?? RouterRoleConfig()
                if let list = val as? [String] {
                    rc.candidates = list
                } else if let dict = val as? [String: Any] {
                    if let cands = dict["candidates"] as? [String] { rc.candidates = cands }
                    if let pb = dict["pacing_balance"] as? Bool { rc.pacingBalance = pb }
                    if let ab = dict["affinity_bonus"] as? Double { rc.affinityBonus = ab }
                    if let mo = dict["model_overrides"] as? [String: String] { rc.modelOverrides = mo }
                    if let mo = dict["manual_only"] as? Bool { rc.manualOnly = mo }
                }
                if let opt = roleOpts[name] {
                    if let pb = opt["pacing_balance"] as? Bool { rc.pacingBalance = pb }
                    if let ab = opt["affinity_bonus"] as? Double { rc.affinityBonus = ab }
                    if let mo = opt["model_overrides"] as? [String: String] { rc.modelOverrides = mo }
                    if let mo = opt["manual_only"] as? Bool { rc.manualOnly = mo }
                }
                if Self.manualOnlyRoleNames.contains(name) { rc.pacingBalance = false; rc.manualOnly = true }
                parsed[name] = rc
                if !order.contains(name) { order.append(name) }
            }
            p.roles = parsed
            p.roleOrder = order
        }
        return p
    }

    func toJSONData() throws -> Data {
        var streamDict: [String: Any] = [:]
        let encoder = JSONEncoder()
        for (sid, cfg) in streams {
            if let d = try? encoder.encode(cfg),
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                streamDict[sid] = obj
            }
        }
        var rolesDict: [String: Any] = [:]
        for name in orderedRoleNames {
            guard let rc = roles[name] else { continue }
            var entry: [String: Any] = [
                "candidates": rc.candidates,
                "pacing_balance": rc.manualOnly ? false : rc.pacingBalance,
            ]
            if let ab = rc.affinityBonus { entry["affinity_bonus"] = ab }
            if !rc.modelOverrides.isEmpty { entry["model_overrides"] = rc.modelOverrides }
            if rc.manualOnly { entry["manual_only"] = true }
            rolesDict[name] = entry
        }
        let root: [String: Any] = [
            "schema_version": 2,
            "enabled": enabled,
            "hook_hint_enabled": hookHintEnabled,
            "notch_notice_enabled": notchNoticeEnabled,
            "permission_mode": permissionMode,
            "thresholds": [
                "short_min_remaining": thresholds.shortMinRemaining,
                "weekly_min_remaining": thresholds.weeklyMinRemaining,
                "auto_refresh_on_reset": thresholds.autoRefreshOnReset,
            ],
            "pacing": [
                "enabled": pacing.enabled,
                "weight_mode": pacing.weightMode,
                "auto_weight_min": pacing.autoWeightMin,
                "auto_weight_max": pacing.autoWeightMax,
                "reserve_percent": pacing.reservePercent,
                "min_days_left": pacing.minDaysLeft,
                "short_guard_remaining": pacing.shortGuardRemaining,
                "short_guard_floor": pacing.shortGuardFloor,
                "affinity_bonus": pacing.affinityBonus,
                "pool_streams": pacing.poolStreams,
                "max_share": pacing.maxShare,
                "hint_ratio": pacing.hintRatio,
                "hint_delta": pacing.hintDelta,
                "hint_min_pace": pacing.hintMinPace,
            ],
            "streams": streamDict,
            "roles": rolesDict,
        ]
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }
}

struct RouteHistoryEvent: Identifiable, Codable, Equatable {
    var id: String
    var at: Double
    var role: String
    var count: Int
    var caller: String
    var basis: String
    var allocation: [String: Int]
    var names: [String: String]?
    var pacingReason: String?

    enum CodingKeys: String, CodingKey {
        case id, at, role, count, caller, basis, allocation, names
        case pacingReason = "pacing_reason"
    }

    var date: Date { Date(timeIntervalSince1970: at) }

    func summaryText(streams: [Stream]) -> String {
        let sorted = allocation.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        return sorted.map { sid, n in
            let label = streams.first(where: { $0.id == sid })?.name ?? names?[sid] ?? sid
            return "\(label) \(n)"
        }.joined(separator: " · ")
    }
}

struct RouteHistoryFile: Codable, Equatable {
    var schemaVersion: Int = 1
    var events: [RouteHistoryEvent] = []

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case events
    }
}

// MARK: - Swift 실시간 에이전트 배분 계산기 (cli/router.py와 동일 공식)

enum WeightSource: String {
    case manual
    case autoCapacity = "auto_capacity"
    case neutral

    var label: String {
        switch self {
        case .manual: "수동"
        case .autoCapacity: "자동"
        case .neutral: "자동"
        }
    }
}

struct RoutedStreamStatus: Identifiable {
    var stream: Stream
    var inPool: Bool
    var eligible: Bool
    var reason: String?
    var modelLabel: String
    var remainingPercent: Double?
    var dailyPace: Double?
    var effectivePace: Double?
    var weight: Double
    var weightSource: WeightSource
    var tokensPerPoint: Double?
    var weightedPace: Double?
    var shortRemainingPercent: Double?
    var shortGuardFactor: Double
    var resetAt: Date?
    var pacingScore: Double?
    var id: String { stream.id }
}

struct RolePickSummary: Identifiable {
    var role: String
    var selected: Stream?
    var modelLabel: String
    var rerouted: Bool
    var reason: String?
    var id: String { role }
}

struct AgentRouteSnapshot {
    var role: String
    var count: Int
    var basis: String
    var rows: [RoutedStreamStatus]
    var shares: [(stream: Stream, percent: Double)]
    var shareByID: [String: Double]
    var allocation: [(stream: Stream, slots: Int)]
    var rolePicks: [RolePickSummary]
    var primaryStream: Stream?
    var selectedStream: Stream?
    var rerouted: Bool
    var rerouteReason: String?
}

enum AgentRouterEngine {
    static let supportedSources: Set<String> = ["claude", "codex", "agy", "kiro"]

    static func cliStreams(from prefs: Preferences) -> [Stream] {
        prefs.streams.filter { supportedSources.contains($0.source) && $0.visible && $0.connected != false }
    }

    static func defaultModel(for stream: Stream, role: String, policy: RouterPolicy, tier: String? = nil) -> String? {
        if role == "fable" { return "fable" }
        if tier == nil, let ov = policy.roles[role]?.modelOverrides[stream.id], !ov.trimmingCharacters(in: .whitespaces).isEmpty {
            return ov.trimmingCharacters(in: .whitespaces)
        }
        let effTier = tier ?? (role == "fast" ? "low" : "mid")
        let cfg = policy.streams[stream.id]
        if effTier == "low" {
            if let m = cfg?.fastModel, !m.isEmpty { return m }
            if let m = cfg?.defaultModel, !m.isEmpty { return m }
            return stream.source == "claude" ? "sonnet" : nil
        }
        if effTier == "high" {
            if let m = cfg?.highModel, !m.isEmpty { return m }
            if let m = cfg?.defaultModel, !m.isEmpty { return m }
            return stream.source == "claude" ? "opus" : nil
        }
        if let m = cfg?.defaultModel, !m.isEmpty { return m }
        return stream.source == "claude" ? "opus" : nil
    }

    static func autoPool(streams: [Stream], policy: RouterPolicy) -> [Stream] {
        if !policy.pacing.poolStreams.isEmpty {
            var out: [Stream] = []
            for sid in policy.pacing.poolStreams {
                guard let s = streams.first(where: { $0.id == sid }) else { continue }
                if policy.streams[sid]?.enabled == false { continue }
                out.append(s)
            }
            return out
        }
        return streams.filter { policy.isStreamEnabled($0) }
    }

    static func weights(
        for streamIDs: [String],
        policy: RouterPolicy,
        capacity: [String: CapacityEstimate]
    ) -> [String: (weight: Double, source: WeightSource, tpp: Double?)] {
        let mode = policy.pacing.weightMode
        let wMin = policy.pacing.autoWeightMin
        let wMax = policy.pacing.autoWeightMax
        let measured = streamIDs.compactMap { sid -> Double? in
            guard let tpp = capacity[sid]?.tokensPerPoint, tpp.isFinite, tpp > 0 else { return nil }
            return tpp
        }
        let baseline: Double? = (mode == "auto_capacity" && measured.count >= 2)
            ? exp(measured.reduce(0.0) { $0 + log($1) } / Double(measured.count))
            : nil

        var out: [String: (Double, WeightSource, Double?)] = [:]
        for sid in streamIDs {
            let tpp = capacity[sid]?.tokensPerPoint
            if let manual = policy.streams[sid]?.weight, manual.isFinite, manual > 0 {
                let clamped = (max(0.1, min(10.0, manual)) * 100).rounded() / 100
                out[sid] = (clamped, .manual, tpp)
            } else if let baseline, let tpp, tpp > 0 {
                let ratio = max(wMin, min(wMax, tpp / baseline))
                out[sid] = ((ratio * 100).rounded() / 100, .autoCapacity, tpp)
            } else {
                out[sid] = (1.0, .neutral, tpp)
            }
        }
        return out
    }

    private struct RawEval {
        var eligible: Bool
        var reason: String?
        var remaining: Double?
        var dailyPace: Double?
        var effectivePace: Double?
        var shortRemaining: Double?
        var shortGuardFactor: Double
        var resetAt: Date?
    }

    private static func evalStream(
        _ stream: Stream,
        reading: Reading?,
        policy: RouterPolicy,
        refreshMinutes: Double,
        now: Date
    ) -> RawEval {
        guard let reading, let snap = reading.snapshot else {
            return RawEval(eligible: false, reason: "사용량 미확인", remaining: nil, dailyPace: nil, effectivePace: nil, shortRemaining: nil, shortGuardFactor: 1.0, resetAt: nil)
        }
        if reading.stale(now: now, minutes: refreshMinutes) {
            return RawEval(eligible: false, reason: "오래된 값", remaining: nil, dailyPace: nil, effectivePace: nil, shortRemaining: nil, shortGuardFactor: 1.0, resetAt: nil)
        }
        let primary = WindowLogic.primary(snap.windows).filter { w in
            guard WindowLogic.remaining(w) != nil else { return false }
            if let scope = w.scope, !scope.isEmpty, stream.source != "agy" {
                return false
            }
            return true
        }
        guard !primary.isEmpty else {
            return RawEval(eligible: false, reason: "한도 정보 없음", remaining: nil, dailyPace: nil, effectivePace: nil, shortRemaining: nil, shortGuardFactor: 1.0, resetAt: nil)
        }

        let shortMin = policy.thresholds.shortMinRemaining
        let weeklyMin = policy.thresholds.weeklyMinRemaining
        let longWs = primary.filter { ($0.windowSeconds ?? 604800) >= 86400 }
        let shortWs = primary.filter { ($0.windowSeconds ?? 604800) < 86400 }

        var blocked: (UsageWindow, Double, Double)? = nil
        for w in primary {
            guard let rem = WindowLogic.remaining(w) else { continue }
            let isShort = (w.windowSeconds ?? 604800) < 86400
            let limit = isShort ? shortMin : weeklyMin
            if rem <= limit {
                if blocked == nil || rem < blocked!.1 { blocked = (w, rem, limit) }
            }
        }

        let basis = longWs.isEmpty ? primary : longWs
        var bestPace: (pace: Double, reset: Date?)? = nil
        for w in basis {
            if WindowLogic.expired(w, snapshot: snap) {
                bestPace = nil; break
            }
            guard let rem = WindowLogic.remaining(w) else { continue }
            let spendable = max(0.0, rem - policy.pacing.reservePercent)
            let secs: Double = w.resetsAt.map { max(0.0, $0.timeIntervalSince(now)) } ?? Double(w.windowSeconds ?? 7 * 86400)
            let days = max(policy.pacing.minDaysLeft, secs / 86400.0)
            let pace = spendable / days
            if bestPace == nil || pace < bestPace!.pace { bestPace = (pace, w.resetsAt) }
        }

        let shortRem = shortWs.compactMap(WindowLogic.remaining).min()
        var factor = 1.0
        if let sr = shortRem {
            let guardRem = policy.pacing.shortGuardRemaining
            if sr <= shortMin { factor = 0.0 }
            else if sr < guardRem {
                let span = max(1e-9, guardRem - shortMin)
                factor = max(policy.pacing.shortGuardFloor, min(1.0, (sr - shortMin) / span))
            }
        }

        let limitingRem = primary.compactMap(WindowLogic.remaining).min()
        let daily = bestPace.map { ($0.pace * 100).rounded() / 100 }
        let eff = daily.map { ($0 * factor * 100).rounded() / 100 }

        if let b = blocked {
            let label = WindowLogic.label(b.0)
            return RawEval(
                eligible: false,
                reason: "\(label) \(Int(b.1.rounded()))% ≤ \(Int(b.2.rounded()))%",
                remaining: b.1,
                dailyPace: daily,
                effectivePace: eff,
                shortRemaining: shortRem,
                shortGuardFactor: factor,
                resetAt: b.0.resetsAt
            )
        }
        return RawEval(
            eligible: true,
            reason: nil,
            remaining: limitingRem,
            dailyPace: daily,
            effectivePace: eff,
            shortRemaining: shortRem,
            shortGuardFactor: factor,
            resetAt: bestPace?.reset
        )
    }

    static func snapshot(
        prefs: Preferences,
        readings: [String: Reading],
        capacity: [String: CapacityEstimate],
        policy: RouterPolicy,
        role: String = "subagent",
        count: Int = 4,
        now: Date = .now
    ) -> AgentRouteSnapshot {
        let allStreams = cliStreams(from: prefs)
        let pool = autoPool(streams: allStreams, policy: policy)
        let poolSet = Set(pool.map(\.id))

        let rc = policy.roles[role] ?? RouterRoleConfig()
        let chainIDs = rc.candidates.isEmpty ? pool.map(\.id) : rc.candidates.filter { id in allStreams.contains(where: { $0.id == id }) }
        let evalMap = Dictionary(uniqueKeysWithValues: allStreams.map { s in
            (s.id, evalStream(s, reading: readings[s.id], policy: policy, refreshMinutes: prefs.refreshMinutes, now: now))
        })

        let paces = policy.rolePaces(role)
        let activePoolIDs = (paces ? chainIDs.filter { poolSet.contains($0) } : chainIDs).filter { evalMap[$0]?.eligible == true }
        let weightMap = weights(for: activePoolIDs.isEmpty ? allStreams.map(\.id) : activePoolIDs, policy: policy, capacity: capacity)

        let firstPoolID = chainIDs.first(where: { poolSet.contains($0) })
        let affinity = rc.affinityBonus ?? policy.pacing.affinityBonus

        var rows: [RoutedStreamStatus] = []
        for s in allStreams {
            let ev = evalMap[s.id]!
            let w = weightMap[s.id] ?? weights(for: [s.id], policy: policy, capacity: capacity)[s.id]!
            let wp = ev.effectivePace.map { ($0 * w.weight * 100).rounded() / 100 }
            let bonus = (paces && s.id == firstPoolID) ? affinity : 0.0
            let score = (ev.eligible && poolSet.contains(s.id) && wp != nil) ? ((wp! + bonus) * 100).rounded() / 100 : nil
            let model = defaultModel(for: s, role: role, policy: policy) ?? "기본 최신"
            rows.append(RoutedStreamStatus(
                stream: s,
                inPool: poolSet.contains(s.id),
                eligible: ev.eligible,
                reason: ev.reason,
                modelLabel: model,
                remainingPercent: ev.remaining,
                dailyPace: ev.dailyPace,
                effectivePace: ev.effectivePace,
                weight: w.weight,
                weightSource: w.source,
                tokensPerPoint: w.tpp,
                weightedPace: wp,
                shortRemainingPercent: ev.shortRemaining,
                shortGuardFactor: ev.shortGuardFactor,
                resetAt: ev.resetAt,
                pacingScore: score
            ))
        }

        // 풀 참여 & 점수 높은 순 정렬, 수동 전용은 아래로
        rows.sort { a, b in
            if a.inPool != b.inPool { return a.inPool }
            if a.eligible != b.eligible { return a.eligible }
            return (a.pacingScore ?? -1) > (b.pacingScore ?? -1)
        }

        let rowByID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })

        // 병렬 count개 슬롯 비례 배분 + 상한(max_share) 반영 100% 유효 비율 계산 (cli/router.py와 동일)
        var allocRows: [(id: String, score: Double, cap: Int, capShare: Double)] = []
        if paces {
            for sid in chainIDs where poolSet.contains(sid) {
                guard let row = rowByID[sid], row.eligible, let score = row.pacingScore, (row.weightedPace ?? 0) > 0 else { continue }
                let share = policy.streams[sid]?.maxShare ?? policy.pacing.maxShare
                let capShare = max(0.0, min(1.0, share * row.shortGuardFactor))
                let cap = count > 1 ? max(1, Int(ceil(Double(count) * capShare))) : 1
                allocRows.append((sid, score, cap, capShare))
            }
        }

        var allocDict: [String: Int] = [:]
        var shareDict: [String: Double] = [:]
        var basis = "pacing"
        if !allocRows.isEmpty {
            let total = allocRows.reduce(0.0) { $0 + $1.score }
            if total > 0 {
                // 1) 상한 반영 유효 배분 비율 (%)
                let capSum = allocRows.reduce(0.0) { $0 + $1.capShare }
                if capSum < 1.0 - 1e-9 {
                    for item in allocRows { shareDict[item.id] = (1000.0 * item.score / total).rounded() / 10.0 }
                } else {
                    var remMap = Dictionary(uniqueKeysWithValues: allocRows.map { ($0.id, $0.score) })
                    let capMap = Dictionary(uniqueKeysWithValues: allocRows.map { ($0.id, $0.capShare) })
                    var leftShare = 1.0
                    while !remMap.isEmpty {
                        let remTotal = remMap.values.reduce(0.0, +)
                        guard remTotal > 0 else { break }
                        let over = remMap.keys.filter { sid in leftShare * (remMap[sid] ?? 0) / remTotal > (capMap[sid] ?? 1.0) + 1e-9 }
                        if over.isEmpty {
                            for (sid, val) in remMap { shareDict[sid] = (1000.0 * leftShare * val / remTotal).rounded() / 10.0 }
                            break
                        }
                        for sid in over {
                            let c = capMap[sid] ?? 0
                            shareDict[sid] = (1000.0 * c).rounded() / 10.0
                            leftShare = max(0.0, leftShare - c)
                            remMap.removeValue(forKey: sid)
                        }
                    }
                }
                // 2) count 슬롯 배분
                var quota: [String: Double] = [:]
                var caps: [String: Int] = [:]
                var scores: [String: Double] = [:]
                for item in allocRows {
                    quota[item.id] = Double(count) * item.score / total
                    caps[item.id] = item.cap
                    scores[item.id] = item.score
                    allocDict[item.id] = min(item.cap, Int(floor(quota[item.id]!)))
                }
                var rem = count - allocDict.values.reduce(0, +)
                while rem > 0 {
                    var under = allocDict.keys.filter { (allocDict[$0] ?? 0) < (caps[$0] ?? count) }
                    if under.isEmpty { under = Array(allocDict.keys) }
                    guard let pick = under.max(by: { a, b in
                        let ra = (quota[a] ?? 0) - Double(allocDict[a] ?? 0)
                        let rb = (quota[b] ?? 0) - Double(allocDict[b] ?? 0)
                        if abs(ra - rb) > 1e-9 { return ra < rb }
                        return (scores[a] ?? 0) < (scores[b] ?? 0)
                    }) else { break }
                    allocDict[pick, default: 0] += 1
                    rem -= 1
                }
                allocDict = allocDict.filter { $0.value > 0 }
            }
        } else if let fallback = chainIDs.first(where: { rowByID[$0]?.eligible == true }) {
            basis = "fallback"
            allocDict = [fallback: count]
            shareDict = [fallback: 100.0]
        } else {
            basis = "none"
        }

        let shares: [(Stream, Double)] = shareDict.compactMap { sid, pct in
            guard pct > 0, let s = rowByID[sid]?.stream else { return nil }
            return (s, pct)
        }.sorted { a, b in
            if abs(a.1 - b.1) > 0.05 { return a.1 > b.1 }
            return (rowByID[a.0.id]?.pacingScore ?? 0) > (rowByID[b.0.id]?.pacingScore ?? 0)
        }

        let allocation: [(Stream, Int)] = allocDict.compactMap { sid, slots in
            guard let s = rowByID[sid]?.stream else { return nil }
            return (s, slots)
        }.sorted { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            return (rowByID[a.0.id]?.pacingScore ?? 0) > (rowByID[b.0.id]?.pacingScore ?? 0)
        }

        // 핵심 역할별 1순위 계산
        let summaryRoles = policy.orderedRoleNames.filter { $0 != "subagent" && !(policy.roles[$0]?.manualOnly ?? false) }.prefix(4)
        let rolePicks: [RolePickSummary] = summaryRoles.map { rName in
            let rCfg = policy.roles[rName] ?? RouterRoleConfig()
            let rChain = rCfg.candidates.isEmpty ? pool.map(\.id) : rCfg.candidates.filter { rowByID[$0] != nil }
            let rPaces = policy.rolePaces(rName)
            let rFirstPool = rChain.first(where: { poolSet.contains($0) })
            let rAffinity = rCfg.affinityBonus ?? policy.pacing.affinityBonus
            var ordered = rChain
            if rPaces {
                let poolMembers = rChain.filter { poolSet.contains($0) }
                let sortedPool = poolMembers.sorted { a, b in
                    let ea = rowByID[a]; let eb = rowByID[b]
                    let sa = (ea?.eligible == true ? (ea?.weightedPace ?? -1e9) + (a == rFirstPool ? rAffinity : 0) : -1e9)
                    let sb = (eb?.eligible == true ? (eb?.weightedPace ?? -1e9) + (b == rFirstPool ? rAffinity : 0) : -1e9)
                    return sa > sb
                }
                var idx = 0
                for i in ordered.indices where poolSet.contains(ordered[i]) {
                    ordered[i] = sortedPool[idx]; idx += 1
                }
            }
            let pickedID = ordered.first(where: { rowByID[$0]?.eligible == true })
            let pickedStream = pickedID.flatMap { rowByID[$0]?.stream }
            let primaryID = rChain.first
            let rerouted = pickedID != nil && primaryID != nil && pickedID != primaryID && rowByID[primaryID!]?.eligible == false
            let model = pickedStream.map { defaultModel(for: $0, role: rName, policy: policy) ?? "기본 최신" } ?? "-"
            return RolePickSummary(role: rName, selected: pickedStream, modelLabel: model, rerouted: rerouted, reason: rerouted ? primaryID.flatMap { rowByID[$0]?.reason } : nil)
        }

        let primaryStream = chainIDs.first.flatMap { rowByID[$0]?.stream }
        let selectedStream = shares.first?.0 ?? allocation.first?.0
        let rerouted = selectedStream != nil && primaryStream != nil && selectedStream?.id != primaryStream?.id && rowByID[primaryStream!.id]?.eligible == false

        return AgentRouteSnapshot(
            role: role,
            count: count,
            basis: basis,
            rows: rows,
            shares: shares,
            shareByID: shareDict,
            allocation: allocation,
            rolePicks: rolePicks,
            primaryStream: primaryStream,
            selectedStream: selectedStream,
            rerouted: rerouted,
            rerouteReason: rerouted ? primaryStream.flatMap { rowByID[$0.id]?.reason } : nil
        )
    }
}

// MARK: - 파일 저장소 & 실시간 분배 이력 감지

@MainActor final class RouterPolicyStore: ObservableObject {
    @Published var policy: RouterPolicy
    @Published var events: [RouteHistoryEvent] = []
    @Published var saveError: String?

    let directory: URL
    let ephemeral: Bool
    var onNewRouteEvent: ((RouteHistoryEvent) -> Void)?

    private var lastPolicyMTime: Date?
    private var lastHistoryMTime: Date?
    private var seenEventIDs = Set<String>()

    var policyURL: URL { directory.appendingPathComponent("router-policy.json") }
    var historyURL: URL { directory.appendingPathComponent("route-history.json") }

    init(directory: URL, ephemeral: Bool = false) {
        self.directory = directory
        self.ephemeral = ephemeral
        if !ephemeral, let data = try? Data(contentsOf: directory.appendingPathComponent("router-policy.json")) {
            self.policy = RouterPolicy.load(from: data)
            self.lastPolicyMTime = try? directory.appendingPathComponent("router-policy.json").resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        } else {
            self.policy = RouterPolicy()
        }
        if !ephemeral, let data = try? Data(contentsOf: directory.appendingPathComponent("route-history.json")),
           let file = try? JSONDecoder().decode(RouteHistoryFile.self, from: data) {
            self.events = file.events.sorted { $0.at > $1.at }
            self.seenEventIDs = Set(file.events.map(\.id))
            self.lastHistoryMTime = try? directory.appendingPathComponent("route-history.json").resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
    }

    func reloadPolicy() {
        guard !ephemeral else { return }
        if let data = try? Data(contentsOf: policyURL) {
            policy = RouterPolicy.load(from: data)
            lastPolicyMTime = try? policyURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
    }

    func save() {
        guard !ephemeral else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try policy.toJSONData()
            let tmp = directory.appendingPathComponent("router-policy.json.\(ProcessInfo.processInfo.processIdentifier).tmp")
            try data.write(to: tmp, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
            _ = try FileManager.default.replaceItemAt(policyURL, withItemAt: tmp)
            lastPolicyMTime = try? policyURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            saveError = nil
        } catch {
            saveError = "에이전트 분배 설정을 저장하지 못했어요."
        }
    }

    /// `Application Support/Teum` 디렉토리 변경 시 호출되어 정책·분배 이력을 동기화하고
    /// 새 실제 분배 이벤트가 있으면 노치 토스트 콜백을 호출합니다.
    func syncFromDisk() {
        guard !ephemeral else { return }
        if let mtime = try? policyURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           mtime != lastPolicyMTime {
            reloadPolicy()
        }
        if let mtime = try? historyURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           mtime != lastHistoryMTime {
            lastHistoryMTime = mtime
            if let data = try? Data(contentsOf: historyURL),
               let file = try? JSONDecoder().decode(RouteHistoryFile.self, from: data) {
                let sorted = file.events.sorted { $0.at > $1.at }
                let fresh = file.events.filter { !seenEventIDs.contains($0.id) }.sorted { $0.at < $1.at }
                for ev in fresh { seenEventIDs.insert(ev.id) }
                events = sorted
                if policy.enabled && policy.notchNoticeEnabled, let latest = fresh.last {
                    // 오래된 잔여 기록(2분 초과)은 알림 울리지 않음
                    if Date().timeIntervalSince1970 - latest.at <= 120 {
                        onNewRouteEvent?(latest)
                    }
                }
            }
        }
    }
}
