import SwiftUI

/// 패널 4번 페이지: 실시간 멀티 에이전트 배분 비율(%) · 계정별 페이스/가중치 · 역할별 1순위 · 최근 분배 이력.
struct AgentDistributionView: View {
    @ObservedObject var store: QuotaStore
    @ObservedObject var router: RouterPolicyStore
    var openSettings: () -> Void = {}

    private var nameWidth: CGFloat { store.prefs.panelWidth < 580 ? 124 : 144 }

    var body: some View {
        let snap = AgentRouterEngine.snapshot(
            prefs: store.prefs,
            readings: store.readings,
            capacity: store.capacity.estimates,
            policy: router.policy,
            role: "subagent",
            count: 10
        )
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                topBar
                if !router.policy.enabled {
                    optInBanner
                }
                VStack(alignment: .leading, spacing: 12) {
                    shareCard(snap)
                    if !snap.rows.isEmpty {
                        streamTable(snap)
                    } else {
                        Text("연결된 CLI 계정이 없습니다. 설정 → 연결에서 계정을 연결하거나 사용량을 새로고침해 주세요.")
                            .font(.system(size: 12)).foregroundStyle(Ink.secondary)
                            .fixedSize(horizontal: false, vertical: true).padding(.vertical, 16)
                    }
                    if !snap.rolePicks.isEmpty {
                        roleStrip(snap.rolePicks)
                    }
                    if router.policy.enabled {
                        recentEventsSection
                    }
                }
                .opacity(router.policy.enabled ? 1.0 : 0.68)
            }
            .padding(.horizontal, 36).padding(.top, 4).padding(.bottom, 16)
        }
        .scrollIndicators(.hidden)
        .onAppear { router.syncFromDisk() }
    }

    // MARK: - 상단 바
    private var topBar: some View {
        HStack(spacing: 8) {
            Text(router.policy.enabled ? "병렬 에이전트 배분" : "병렬 에이전트 배분 · 꺼짐")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(router.policy.enabled ? Ink.text : Ink.secondary)
            Text(router.policy.pacing.weightMode == "auto_capacity" ? "추정 토큰 가중치 · 수동 우선" : "수동 가중치")
                .font(.system(size: 9)).foregroundStyle(Ink.secondary).lineLimit(1)
            Spacer(minLength: 4)
            Button(action: openSettings) {
                HStack(spacing: 5) {
                    Image(systemName: "slider.horizontal.3").font(.system(size: 10))
                    Text("분배 설정").font(.system(size: 10, weight: .medium))
                }
                .padding(.horizontal, 9).frame(height: 24)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            }.buttonStyle(TeumTogglePressStyle()).help("AI 실행 → 에이전트 분배 설정 열기")
        }.frame(height: 28)
    }

    // MARK: - 꺼짐 상태 온보딩 배너 (Opt-in)
    private var optInBanner: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("여러 AI 계정으로 서브에이전트를 나눠 쓸 수 있어요")
                    .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Ink.text)
                Text("남은 한도·리셋 일정·추정 토큰량에 맞춰 자동 배분합니다. 아래는 현재 계정 미리보기예요.")
                    .font(.system(size: 9.5)).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            Button {
                withAnimation(Motion.feedback) {
                    router.policy.enabled = true
                    router.save()
                }
            } label: {
                Text("지금 켜기")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 11).frame(height: 26)
                    .background(Color.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 7))
            }.buttonStyle(TeumTogglePressStyle())
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(Color.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.14), lineWidth: 0.7))
    }

    // MARK: - 실시간 배분 비율(%) 막대 카드
    private func shareCard(_ snap: AgentRouteSnapshot) -> some View {
        let capPct = Int((router.policy.pacing.maxShare * 100).rounded())
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                if let top = snap.selectedStream {
                    BrandMark(stream: top, size: 16)
                    Text("현재 배분 비율").font(.system(size: 11, weight: .semibold))
                } else {
                    Text("배분 가능한 계정 없음").font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.amber)
                }
                Spacer()
                if snap.rerouted, let reason = snap.rerouteReason {
                    Text("우회 · \(reason)").font(.system(size: 9)).foregroundStyle(Ink.amber).lineLimit(1)
                } else if !snap.shares.isEmpty {
                    Text(snap.shares.map { "\($0.stream.name) \(Int($0.percent.rounded()))%" }.joined(separator: " · "))
                        .font(.system(size: 10, weight: .medium)).foregroundStyle(Ink.secondary).lineLimit(1)
                }
            }

            if !snap.shares.isEmpty {
                GeometryReader { g in
                    let total = max(0.01, snap.shares.reduce(0.0) { $0 + $1.percent })
                    let gap: CGFloat = 3
                    let usable = max(0, g.size.width - gap * CGFloat(max(0, snap.shares.count - 1)))
                    HStack(spacing: gap) {
                        ForEach(snap.shares, id: \.stream.id) { item in
                            let ratio = CGFloat(item.percent / total)
                            let of10 = Int((item.percent / 10.0).rounded())
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(item.stream.tint)
                                .frame(width: max(10, usable * ratio), height: 10)
                                .help("\(item.stream.name) · \(String(format: "%.1f", item.percent))% (10개 기준 약 \(of10)개 · 최대 비중 상한 \(capPct)%)")
                        }
                    }
                }.frame(height: 10)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Ink.rule, lineWidth: 0.6))
    }

    // MARK: - 계정별 비율 · 페이스 · 가중치 리스트
    private func streamTable(_ snap: AgentRouteSnapshot) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("계정 · 모델").frame(width: nameWidth, alignment: .leading)
                Text("비율").frame(width: 44, alignment: .trailing)
                Text("페이스 · 가중치").frame(width: 96, alignment: .trailing)
                Text("상태").frame(maxWidth: .infinity, alignment: .trailing)
            }.font(.system(size: 10, weight: .medium)).foregroundStyle(Ink.secondary).frame(height: 18)

            ForEach(snap.rows) { row in
                streamRow(row, share: snap.shareByID[row.id])
            }
        }
    }

    private func streamRow(_ row: RoutedStreamStatus, share: Double?) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                BrandMark(stream: row.stream, size: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.stream.name).font(.system(size: 11, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    Text(row.modelLabel).font(.system(size: 9)).foregroundStyle(Ink.secondary).lineLimit(1)
                }
            }.frame(width: nameWidth, alignment: .leading)

            Group {
                if let share, share > 0 {
                    Text("\(Int(share.rounded()))%")
                        .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(row.stream.tint)
                } else {
                    Text("—").font(.system(size: 11)).foregroundStyle(Ink.secondary)
                }
            }.frame(width: 44, alignment: .trailing)

            VStack(alignment: .trailing, spacing: 2) {
                if let wp = row.weightedPace {
                    Text(String(format: "%.1f%%p/일", wp))
                        .font(.system(size: 10.5, weight: .medium)).monospacedDigit()
                        .foregroundStyle(row.inPool && row.eligible ? Ink.text : Ink.secondary)
                } else {
                    Text("—").font(.system(size: 10.5)).foregroundStyle(Ink.secondary)
                }
                Text(String(format: "%@ %.2f×", row.weightSource == .manual ? "수동" : (row.weightSource == .autoCapacity ? "토큰" : "자동"), row.weight))
                    .font(.system(size: 8.5)).monospacedDigit()
                    .foregroundStyle(row.weightSource == .manual ? Ink.text : Ink.secondary)
            }.frame(width: 96, alignment: .trailing)
                .help(row.tokensPerPoint.map { "1%p ≈ \(PlanText.tokens($0)) 환산 토큰 기준" } ?? "관측 토큰 비교 기준 없음 · 중립 1.0×")

            statusBadge(row).frame(maxWidth: .infinity, alignment: .trailing)
        }
        .frame(height: 36)
        .opacity(row.inPool ? 1 : 0.55)
        .overlay(alignment: .bottom) { Rectangle().fill(Ink.rule).frame(height: 0.5) }
    }

    @ViewBuilder
    private func statusBadge(_ row: RoutedStreamStatus) -> some View {
        if !row.inPool {
            Text("수동 전용").font(.system(size: 9.5)).foregroundStyle(Ink.secondary)
        } else if !row.eligible {
            Text(row.reason ?? "대기").font(.system(size: 9.5)).foregroundStyle(Ink.amber).lineLimit(1)
        } else if row.shortGuardFactor < 0.99 {
            Text("5h 보호 ×\(String(format: "%.2f", row.shortGuardFactor))")
                .font(.system(size: 9.5)).foregroundStyle(Ink.amber).monospacedDigit().lineLimit(1)
        } else if let rem = row.remainingPercent {
            Text("정상 · \(Int(rem.rounded()))%")
                .font(.system(size: 9.5)).foregroundStyle(Ink.secondary).monospacedDigit().lineLimit(1)
        } else {
            Text("정상").font(.system(size: 9.5)).foregroundStyle(Ink.secondary)
        }
    }

    // MARK: - 역할별 1순위 스트립
    private func roleStrip(_ picks: [RolePickSummary]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("역할별 1순위").font(.system(size: 10, weight: .medium)).foregroundStyle(Ink.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), alignment: .leading)], alignment: .leading, spacing: 6) {
                ForEach(picks) { pick in
                    HStack(spacing: 5) {
                        Text(pick.role).font(.system(size: 9.5, weight: .medium)).foregroundStyle(Ink.secondary)
                        Spacer(minLength: 2)
                        if let s = pick.selected {
                            Circle().fill(s.tint).frame(width: 5, height: 5)
                            Text(s.name).font(.system(size: 9.5, weight: .medium)).lineLimit(1)
                        } else {
                            Text("없음").font(.system(size: 9.5)).foregroundStyle(Ink.amber)
                        }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                    .help("\(pick.role) → \(pick.selected?.name ?? "없음") (\(pick.modelLabel))\(pick.rerouted ? " · 우회 중" : "")")
                }
            }
        }
    }

    // MARK: - 최근 오케스트레이션 배분 이력
    private var recentEventsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("최근 에이전트 배분").font(.system(size: 10, weight: .medium)).foregroundStyle(Ink.secondary)
                Spacer()
                if !router.events.isEmpty {
                    Text("최근 24시간").font(.system(size: 9)).foregroundStyle(Ink.secondary)
                }
            }
            if router.events.isEmpty {
                Text("아직 기록이 없어요 · teum-cli route --count N 실행 시 자동 표시됩니다.")
                    .font(.system(size: 10)).foregroundStyle(Ink.secondary)
            } else {
                ForEach(router.events.prefix(3)) { ev in
                    HStack(spacing: 8) {
                        Text(ev.date.formatted(.dateTime.hour().minute()))
                            .font(.system(size: 9.5)).monospacedDigit().foregroundStyle(Ink.secondary).frame(width: 34, alignment: .leading)
                        Text("\(ev.caller) · \(ev.role)×\(ev.count)")
                            .font(.system(size: 9.5, weight: .medium)).foregroundStyle(Ink.text).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(ev.summaryText(streams: store.prefs.streams))
                            .font(.system(size: 9.5)).foregroundStyle(Ink.secondary).lineLimit(1).truncationMode(.tail)
                    }.frame(height: 18)
                }
            }
        }
        .padding(.top, 2)
    }
}
