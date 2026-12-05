import SwiftUI

/// 설정 → AI 실행 → '에이전트 분배' 탭:
/// 계정별 참여(수동 전용)·3단 모델(경량 low / 기본 mid / 상위 high) 드롭다운·자동/수동 가중치,
/// 역할별 후보 순서·모델 오버라이드, 노치 배분 알림·권한 모드·임계값을 직접 편집하고 `router-policy.json`에 저장합니다.
struct AgentRoutingSettings: View {
    @ObservedObject var store: QuotaStore
    @ObservedObject var router: RouterPolicyStore
    @ObservedObject var catalog: LocalModelCatalog
    @State private var selectedRole: String = "subagent"
    @State private var newRoleName: String = ""
    @State private var showAdvanced = false

    init(store: QuotaStore, router: RouterPolicyStore) {
        self.store = store
        self.router = router
        self.catalog = store.modelCatalog
    }

    private var cliStreams: [Stream] {
        AgentRouterEngine.cliStreams(from: store.prefs)
    }

    var body: some View {
        let snap = AgentRouterEngine.snapshot(
            prefs: store.prefs,
            readings: store.readings,
            capacity: store.capacity.estimates,
            policy: router.policy,
            role: selectedRole,
            count: 10
        )
        let rowByID = Dictionary(uniqueKeysWithValues: snap.rows.map { ($0.id, $0) })

        VStack(alignment: .leading, spacing: 24) {
            generalSection
            Rectangle().fill(Ink.rule).frame(height: 1)
            streamsSection(rowByID: rowByID)
            Rectangle().fill(Ink.rule).frame(height: 1)
            rolesSection
            Rectangle().fill(Ink.rule).frame(height: 1)
            advancedSection
            if let error = router.saveError {
                Text(error).font(.system(size: 11)).foregroundStyle(Ink.red)
            }
            Text("설정은 ~/Library/Application Support/Teum/router-policy.json에 저장되어 teum-cli route(--tier low|mid|high)와 노치 패널에 즉시 반영됩니다.")
                .font(.system(size: 11)).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12))
        .onAppear {
            router.reloadPolicy()
            catalog.load(streams: cliStreams)
            if router.policy.roles[selectedRole] == nil {
                selectedRole = router.policy.orderedRoleNames.first ?? "subagent"
            }
        }
    }

    // MARK: - 1. 기본 동작
    private var generalSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle("에이전트 자동 분배(route) 사용", isOn: binding(\.enabled))
                .font(.system(size: 13, weight: .medium))
            if !router.policy.enabled {
                Text("기본은 꺼져 있습니다. 켜면 teum-cli route --tier low|mid|high --count N으로 병렬 워커를 계정별 페이스와 가중치에 맞춰 분배하고, 세션 훅 권고와 노치 배분 알림이 활성화됩니다.")
                    .font(.system(size: 11)).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            }
            Toggle("추정 토큰량(1%p) 기반 자동 가중치", isOn: Binding(
                get: { router.policy.pacing.weightMode == "auto_capacity" },
                set: { router.policy.pacing.weightMode = $0 ? "auto_capacity" : "manual_only"; router.save() }
            ))
            Text("각 계정의 실측 1%p당 환산 토큰량으로 비중을 자동 보정합니다. 아래 계정별 수동 배수를 지정하면 수동 배수가 우선합니다.")
                .font(.system(size: 11)).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)

            Toggle("노치에 에이전트 배분 알림 표시", isOn: binding(\.notchNoticeEnabled))
            Toggle("세션 훅에 타 계정 분산 권고 표시", isOn: binding(\.hookHintEnabled))
            Toggle("비대화 실행 명령에 권한 우회 플래그 포함", isOn: Binding(
                get: { router.policy.permissionMode == "yolo" },
                set: { router.policy.permissionMode = $0 ? "yolo" : "default"; router.save() }
            ))
            Text("기본은 꺼짐입니다. 켜면 teum-cli route가 생성하는 명령에 각 CLI의 자동 승인 플래그가 포함됩니다.")
                .font(.system(size: 11)).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 2. 계정별 3단 모델(경량 · 기본 · 상위)과 가중치
    private func streamsSection(rowByID: [String: RoutedStreamStatus]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("계정별 3단 모델과 가중치").font(.system(size: 14, weight: .semibold))
                    Text("오케스트레이터가 --tier low / mid / high로 요청하면 아래 각 계정의 모델로 자동 번역합니다.")
                        .font(.system(size: 10.5)).foregroundStyle(Ink.secondary)
                }
                Spacer()
                Button {
                    catalog.load(streams: cliStreams, force: true)
                } label: {
                    HStack(spacing: 5) {
                        if catalog.loading {
                            ProgressView().controlSize(.small).scaleEffect(0.65)
                        } else {
                            Image(systemName: "arrow.clockwise").font(.system(size: 10))
                        }
                        Text("모델 다시 찾기").font(.system(size: 10.5))
                    }
                }.buttonStyle(TeumActionStyle()).disabled(catalog.loading)
            }
            if cliStreams.isEmpty {
                Text("연결된 CLI 계정이 없습니다. 설정 → 연결에서 계정을 먼저 연결해 주세요.")
                    .font(.system(size: 11)).foregroundStyle(Ink.secondary)
            }
            ForEach(cliStreams) { stream in
                streamCard(stream, status: rowByID[stream.id])
            }
        }
    }

    private func streamCard(_ stream: Stream, status: RoutedStreamStatus?) -> some View {
        let enabled = router.policy.isStreamEnabled(stream)
        let manualWeight = router.policy.streams[stream.id]?.weight
        let effectiveWeight = status?.weight ?? manualWeight ?? 1.0
        let tpp = store.capacity.estimates[stream.id]?.tokensPerPoint
        let options = catalog.options(for: stream)

        return VStack(alignment: .leading, spacing: 14) {
            // 1행: 계정 정보 + 자동 풀 토글
            HStack(spacing: 10) {
                BrandMark(stream: stream, size: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(stream.name).font(.system(size: 12, weight: .semibold))
                    Text(tpp.map { "1%p ≈ \(PlanText.tokens($0)) 환산 토큰" } ?? "토큰 추정 없음 · 중립 1.0×")
                        .font(.system(size: 10)).foregroundStyle(Ink.secondary)
                }
                Spacer()
                Text(enabled ? "자동 풀" : "수동 전용")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(enabled ? stream.tint : Ink.secondary)
                Toggle("", isOn: Binding(
                    get: { enabled },
                    set: { setStreamEnabled(stream.id, enabled: $0) }
                )).labelsHidden()
            }

            // 2행: 3단 모델 선택 (경량 low / 기본 mid / 상위 high)
            HStack(spacing: 14) {
                tierColumn(
                    title: "경량 (low)",
                    subtitle: "탐색 · 요약",
                    value: modelBinding(stream.id, tier: "low"),
                    options: options,
                    placeholder: stream.source == "claude" ? "sonnet" : "기본 최신"
                )
                tierColumn(
                    title: "기본 (mid)",
                    subtitle: "표준 작업",
                    value: modelBinding(stream.id, tier: "mid"),
                    options: options,
                    placeholder: stream.source == "claude" ? "opus" : "기본 최신"
                )
                tierColumn(
                    title: "상위 (high)",
                    subtitle: "난제 · 리뷰",
                    value: modelBinding(stream.id, tier: "high"),
                    options: options,
                    placeholder: stream.source == "claude" ? "opus" : "기본과 동일"
                )
            }
            .opacity(enabled ? 1 : 0.55)

            // 3행: 가중치 제어
            HStack(spacing: 8) {
                Text("가중치").font(.system(size: 10.5)).foregroundStyle(Ink.secondary)
                Spacer()
                if let mw = manualWeight {
                    GlyphButton(symbol: "minus", help: "가중치 0.25 줄이기", size: 22) {
                        setStreamWeight(stream.id, weight: max(0.25, ((mw - 0.25) * 100).rounded() / 100))
                    }.disabled(mw <= 0.25)
                    Text(String(format: "수동 %.2f×", mw))
                        .font(.system(size: 11, weight: .semibold)).monospacedDigit().frame(minWidth: 64)
                    GlyphButton(symbol: "plus", help: "가중치 0.25 늘리기", size: 22) {
                        setStreamWeight(stream.id, weight: min(5.0, ((mw + 0.25) * 100).rounded() / 100))
                    }.disabled(mw >= 5.0)
                    Button("자동으로") { setStreamWeight(stream.id, weight: nil) }.buttonStyle(TeumActionStyle())
                } else {
                    Text(String(format: "자동 %.2f×", effectiveWeight))
                        .font(.system(size: 11)).foregroundStyle(Ink.secondary).monospacedDigit()
                    Button("수동 배수") { setStreamWeight(stream.id, weight: effectiveWeight) }.buttonStyle(TeumActionStyle())
                }
            }
            .opacity(enabled ? 1 : 0.55)
        }
        .padding(14)
        .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Ink.rule, lineWidth: 0.7))
    }

    private func tierColumn(
        title: String,
        subtitle: String,
        value: Binding<String>,
        options: [ModelOption],
        placeholder: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Text(title).font(.system(size: 10.5, weight: .medium)).foregroundStyle(Ink.text)
                Text(subtitle).font(.system(size: 9.5)).foregroundStyle(Ink.secondary).lineLimit(1)
            }
            ModelPickerField(value: value, options: options, placeholder: placeholder)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 3. 역할별 후보 순서 · 모델 오버라이드
    private var rolesSection: some View {
        let roleNames = router.policy.orderedRoleNames
        let rc = router.policy.roles[selectedRole] ?? RouterRoleConfig()
        let isManualOnly = RouterPolicy.manualOnlyRoleNames.contains(selectedRole) || rc.manualOnly
        let candidates = rc.candidates

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("역할별 우선순위와 모델").font(.system(size: 14, weight: .semibold))
                Spacer()
                if !candidates.isEmpty {
                    Button("자동 풀 따르기") {
                        var updated = rc
                        updated.candidates = []
                        router.policy.roles[selectedRole] = updated
                        router.save()
                    }.buttonStyle(TeumActionStyle())
                }
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), alignment: .leading)], alignment: .leading, spacing: 6) {
                ForEach(roleNames, id: \.self) { name in
                    Button { withAnimation(Motion.feedback) { selectedRole = name } } label: {
                        Text(name)
                            .font(.system(size: 11, weight: selectedRole == name ? .semibold : .regular))
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .frame(maxWidth: .infinity)
                            .background(selectedRole == name ? Color.white.opacity(0.14) : Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                    }.buttonStyle(TeumTogglePressStyle())
                }
            }

            HStack(spacing: 8) {
                TextField("새 역할 이름 (예: research)", text: $newRoleName)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11))
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                Button("역할 추가") {
                    let clean = newRoleName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: " ", with: "_")
                    guard !clean.isEmpty, router.policy.roles[clean] == nil else { return }
                    router.policy.roles[clean] = RouterRoleConfig(candidates: [], pacingBalance: true)
                    router.policy.roleOrder.append(clean)
                    selectedRole = clean
                    newRoleName = ""
                    router.save()
                }.buttonStyle(TeumActionStyle()).disabled(newRoleName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if !RouterPolicy.defaultRoleOrder.contains(selectedRole) && !RouterPolicy.manualOnlyRoleNames.contains(selectedRole) {
                    Button("역할 삭제") {
                        router.policy.roles.removeValue(forKey: selectedRole)
                        router.policy.roleOrder.removeAll { $0 == selectedRole }
                        selectedRole = router.policy.orderedRoleNames.first ?? "subagent"
                        router.save()
                    }.buttonStyle(TeumActionStyle())
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Toggle("리셋 시차 보정 페이스 균형 적용", isOn: Binding(
                    get: { !isManualOnly && rc.pacingBalance },
                    set: { val in
                        var updated = rc
                        updated.pacingBalance = val
                        router.policy.roles[selectedRole] = updated
                        router.save()
                    }
                )).disabled(isManualOnly)

                Text(candidates.isEmpty
                    ? "후보 순서가 비어 있어 자동 풀 순서대로 페이스 × 가중치 기준 배분합니다. 아래 계정을 추가하면 이 역할만의 선호 순서를 지정할 수 있습니다."
                    : "1순위 계정에는 역할 선호 보너스(+\(String(format: "%.1f", rc.affinityBonus ?? router.policy.pacing.affinityBonus))%p/일)가 더해집니다.")
                    .font(.system(size: 11)).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)

                ForEach(Array(candidates.enumerated()), id: \.element) { idx, sid in
                    let s = cliStreams.first(where: { $0.id == sid })
                    let opts = s.map { catalog.options(for: $0) } ?? []
                    HStack(spacing: 8) {
                        Text("\(idx + 1)").font(.system(size: 11)).foregroundStyle(Ink.secondary).frame(width: 16)
                        if let s { BrandMark(stream: s, size: 16) }
                        Text(s?.name ?? sid).font(.system(size: 12)).lineLimit(1)
                        Spacer()
                        ModelPickerField(
                            value: roleModelBinding(role: selectedRole, streamID: sid),
                            options: opts,
                            placeholder: "계정 기본"
                        ).frame(width: 150)
                        GlyphButton(symbol: "chevron.up", help: "위로", size: 22) { moveCandidate(selectedRole, at: idx, by: -1) }.disabled(idx == 0)
                        GlyphButton(symbol: "chevron.down", help: "아래로", size: 22) { moveCandidate(selectedRole, at: idx, by: 1) }.disabled(idx == candidates.count - 1)
                        GlyphButton(symbol: "xmark", help: "제외", size: 22) {
                            var updated = rc
                            updated.candidates.remove(at: idx)
                            router.policy.roles[selectedRole] = updated
                            router.save()
                        }
                    }.frame(height: 32)
                }

                let addable = cliStreams.filter { !candidates.contains($0.id) }
                if !addable.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), alignment: .leading)], alignment: .leading, spacing: 6) {
                        ForEach(addable) { s in
                            Button {
                                var updated = rc
                                updated.candidates.append(s.id)
                                router.policy.roles[selectedRole] = updated
                                router.save()
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "plus").font(.system(size: 9))
                                    Text(s.name).font(.system(size: 11)).lineLimit(1)
                                    Spacer()
                                }.padding(.horizontal, 8).frame(height: 28)
                                    .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                            }.buttonStyle(TeumTogglePressStyle())
                        }
                    }
                }
            }
            .padding(12)
            .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Ink.rule, lineWidth: 0.7))
        }
    }

    // MARK: - 4. 고급 임계값
    private var advancedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { withAnimation(Motion.feedback) { showAdvanced.toggle() } } label: {
                HStack {
                    Text("고급 임계값").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Image(systemName: showAdvanced ? "chevron.up" : "chevron.down").font(.system(size: 10)).foregroundStyle(Ink.secondary)
                }.contentShape(Rectangle())
            }.buttonStyle(TeumTogglePressStyle())

            if showAdvanced {
                VStack(alignment: .leading, spacing: 10) {
                    stepperRow("주간 예비분", value: router.policy.pacing.reservePercent, step: 5, range: 0...40, suffix: "%") {
                        router.policy.pacing.reservePercent = $0; router.save()
                    }
                    stepperRow("5시간 보호 감점 시작", value: router.policy.pacing.shortGuardRemaining, step: 5, range: 10...50, suffix: "%") {
                        router.policy.pacing.shortGuardRemaining = $0; router.save()
                    }
                    stepperRow("5시간 차단 기준", value: router.policy.thresholds.shortMinRemaining, step: 2, range: 0...30, suffix: "%") {
                        router.policy.thresholds.shortMinRemaining = $0; router.save()
                    }
                    stepperRow("주간 차단 기준", value: router.policy.thresholds.weeklyMinRemaining, step: 1, range: 0...25, suffix: "%") {
                        router.policy.thresholds.weeklyMinRemaining = $0; router.save()
                    }
                    stepperRow("한 계정 최대 슬롯 비중", value: (router.policy.pacing.maxShare * 100).rounded(), step: 10, range: 20...100, suffix: "%") {
                        router.policy.pacing.maxShare = $0 / 100.0; router.save()
                    }
                }
                .padding(.top, 4)
            }
        }
    }

    private func stepperRow(_ title: String, value: Double, step: Double, range: ClosedRange<Double>, suffix: String, onChange: @escaping (Double) -> Void) -> some View {
        HStack {
            Text(title).font(.system(size: 11)).foregroundStyle(Ink.secondary)
            Spacer()
            GlyphButton(symbol: "minus", help: "\(title) 줄이기", size: 22) { onChange(max(range.lowerBound, value - step)) }.disabled(value <= range.lowerBound)
            Text("\(Int(value.rounded()))\(suffix)").font(.system(size: 11, weight: .medium)).monospacedDigit().frame(width: 44)
            GlyphButton(symbol: "plus", help: "\(title) 늘리기", size: 22) { onChange(min(range.upperBound, value + step)) }.disabled(value >= range.upperBound)
        }
    }

    // MARK: - Helpers
    private func binding(_ keyPath: WritableKeyPath<RouterPolicy, Bool>) -> Binding<Bool> {
        Binding(
            get: { router.policy[keyPath: keyPath] },
            set: { router.policy[keyPath: keyPath] = $0; router.save() }
        )
    }

    private func setStreamEnabled(_ id: String, enabled: Bool) {
        var cfg = router.policy.streams[id] ?? RouterStreamConfig()
        cfg.enabled = enabled
        router.policy.streams[id] = cfg
        if !router.policy.pacing.poolStreams.isEmpty {
            if enabled && !router.policy.pacing.poolStreams.contains(id) {
                router.policy.pacing.poolStreams.append(id)
            } else if !enabled {
                router.policy.pacing.poolStreams.removeAll { $0 == id }
            }
        }
        router.save()
    }

    private func setStreamWeight(_ id: String, weight: Double?) {
        var cfg = router.policy.streams[id] ?? RouterStreamConfig()
        cfg.weight = weight
        router.policy.streams[id] = cfg
        router.save()
    }

    private func modelBinding(_ id: String, tier: String) -> Binding<String> {
        Binding(
            get: {
                let cfg = router.policy.streams[id]
                switch tier {
                case "low": return cfg?.fastModel ?? ""
                case "high": return cfg?.highModel ?? ""
                default: return cfg?.defaultModel ?? ""
                }
            },
            set: { val in
                let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                var cfg = router.policy.streams[id] ?? RouterStreamConfig()
                let clean: String? = trimmed.isEmpty ? nil : trimmed
                switch tier {
                case "low": cfg.fastModel = clean
                case "high": cfg.highModel = clean
                default: cfg.defaultModel = clean
                }
                router.policy.streams[id] = cfg
                router.save()
            }
        )
    }

    private func roleModelBinding(role: String, streamID: String) -> Binding<String> {
        Binding(
            get: { router.policy.roles[role]?.modelOverrides[streamID] ?? "" },
            set: { val in
                let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                var rc = router.policy.roles[role] ?? RouterRoleConfig()
                if trimmed.isEmpty { rc.modelOverrides.removeValue(forKey: streamID) }
                else { rc.modelOverrides[streamID] = trimmed }
                router.policy.roles[role] = rc
                router.save()
            }
        )
    }

    private func moveCandidate(_ role: String, at idx: Int, by step: Int) {
        var rc = router.policy.roles[role] ?? RouterRoleConfig()
        let next = idx + step
        guard rc.candidates.indices.contains(idx), rc.candidates.indices.contains(next) else { return }
        rc.candidates.swapAt(idx, next)
        router.policy.roles[role] = rc
        router.save()
    }
}

/// 로컬 감지 모델 목록에서 원클릭 선택하고, 필요 시 직접 입력도 가능한 드롭다운 필드.
private struct ModelPickerField: View {
    @Binding var value: String
    let options: [ModelOption]
    let placeholder: String
    @State private var customEditing = false
    @State private var draft = ""

    private var displayLabel: String {
        if value.isEmpty { return placeholder }
        if let found = options.first(where: { $0.id == value }) { return found.label }
        return value
    }

    var body: some View {
        if customEditing {
            HStack(spacing: 4) {
                TextField(placeholder, text: $draft, onCommit: commitCustom)
                    .textFieldStyle(.plain)
                    .font(.system(size: 10.5))
                Button { commitCustom() } label: {
                    Image(systemName: "checkmark").font(.system(size: 9, weight: .semibold))
                }.buttonStyle(.plain).foregroundStyle(Ink.text)
            }
            .padding(.horizontal, 10).frame(height: 30)
            .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.white.opacity(0.28), lineWidth: 0.8))
        } else {
            Menu {
                Button {
                    value = ""
                } label: {
                    if value.isEmpty {
                        Label("\(placeholder) (자동)", systemImage: "checkmark")
                    } else {
                        Text("\(placeholder) (자동)")
                    }
                }
                if !options.isEmpty {
                    Divider()
                    ForEach(options) { opt in
                        Button {
                            value = opt.id
                        } label: {
                            if value == opt.id {
                                Label(opt.label, systemImage: "checkmark")
                            } else {
                                Text(opt.label)
                            }
                        }
                    }
                }
                Divider()
                Button("직접 입력…") {
                    draft = value
                    customEditing = true
                }
            } label: {
                HStack(spacing: 6) {
                    Text(displayLabel)
                        .font(.system(size: 11, weight: value.isEmpty ? .regular : .medium))
                        .foregroundStyle(value.isEmpty ? Ink.secondary : Ink.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundStyle(Ink.secondary)
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Ink.rule, lineWidth: 0.6))
            .contentShape(Rectangle())
        }
    }

    private func commitCustom() {
        value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        customEditing = false
    }
}
