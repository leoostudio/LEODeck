import SwiftUI

struct HealthLastSample: View {
    let date: Date

    var body: some View {
        HStack(spacing: 4) {
            Text(studioText("最近采样"))
            Text(date, format: .dateTime.hour().minute().second())
        }
        .monospacedDigit().font(.caption).foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }
}

/// The dashboard stays compact. Only an open trend needs a coverage estimate.
struct HealthCoverageLine: View {
    let samples: [HealthSample]
    let hours: Int
    let gap: TimeInterval
    var isPod = false
    @State private var inspectGaps = false
    @Environment(\.locale) private var locale

    private func duration(_ seconds: TimeInterval) -> String {
        return Duration.seconds(Int(seconds / 60) * 60)
            .formatted(.units(allowed: [.hours, .minutes], width: .abbreviated).locale(locale))
    }

    var body: some View {
        let coverage = HealthCoverage(samples: samples, hours: hours, now: .now, fallbackGap: gap)
        HStack(spacing: 6) {
            Image(systemName: "clock.badge.checkmark")
            if coverage.covered >= 60 {
                Text(studioText("覆盖约 \(duration(coverage.covered))"))
            } else if coverage.covered > 0 {
                Text(studioText("覆盖不足 1 分钟"))
            } else {
                Text(studioText("连续样本不足"))
            }
            Spacer(minLength: 0)
            Text(studioText("\(coverage.count) 个样本"))
            Text("·")
            if coverage.gaps > 0 {
                Button(studioText("\(coverage.gaps) 处间断")) { inspectGaps.toggle() }
                    .buttonStyle(.link).foregroundStyle(.orange)
                    .accessibilityIdentifier("menuHealthGaps")
                    .popover(isPresented: $inspectGaps) { gapDetails }
            } else {
                Text(studioText("\(coverage.gaps) 处间断"))
            }
        }
        .font(.caption).monospacedDigit().lineLimit(1).minimumScaleFactor(0.84)
        .foregroundStyle(.secondary)
        .help(studioText("按所选时段内连续的分钟样本估算。首尾未采样的时间不计入覆盖，仅统计两次采样之间可确认的间断。"))
        .accessibilityElement(children: .contain)
        #if DESKTOP_GUI_REGRESSION
        .background { DesktopGUIRegression.probe(.healthCoverage, message: "\(coverage.count)") }
        #endif
    }
    private var gapDetails: some View {
        let now = Date.now
        let cutoff = now.addingTimeInterval(-Double(hours) * 3600)
        let boundaries = MenuBarObservations.gaps(samples, from: cutoff, to: now, fallback: gap)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                Text(studioText("中断期间没有连续采样，具体原因未记录。")).foregroundStyle(.secondary)
                ForEach(boundaries, id: \.self) { index in
                    let newer = samples[index], older = samples[index - 1]
                    Text(older.date.formatted() + " → " + newer.date.formatted()).fontWeight(.medium)
                    Text(newer.startsSegment == true ? studioText("新采样段") : studioText("历史样本间隔超过阈值"))
                    Text(studioText("就绪") + " · \(older.ready)/\(older.total) → \(newer.ready)/\(newer.total)")
                    if isPod {
                        Text(studioText("两端样本记录的重启增量") + " · \(older.restarts) / \(newer.restarts)")
                    }
                    Divider()
                }
            }
            .lineLimit(nil).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12).frame(width: 310, height: 220)
    }
}

struct HealthAlertTimeline: View {
    let alert: HealthAlert
    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var scheme
    private var palette: WorkbenchPalette { .init(scheme: scheme) }

    private func style(_ event: HealthAlert.LifecycleEvent) -> (String, String, Color) {
        switch event.kind {
        case .detected: (studioText("首次发现"), "eye", palette.reference)
        case .triggered: (studioText("达到告警条件"), "exclamationmark.triangle", palette.color(for: alert.severity))
        case .muted: (studioText("已静音"), "bell.slash", palette.muted)
        case .unmuted: (studioText("取消静音"), "bell", palette.muted)
        case .expired: (studioText("静音到期"), "clock", palette.muted)
        case .recovered: (studioText("已恢复"), "checkmark.circle", palette.positive)
        }
    }

    var body: some View {
        let events = alert.lifecycle
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(studioText("异常时间线")).fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                DesktopLocalGuide(label: studioText("核对触发条件"), lines: [
                    alert.reason,
                    studioText("首次发现") + " · " + alert.since.formatted(),
                    studioText("达到告警条件") + " · " + (alert.triggeredAt?.formatted() ?? "—"),
                    studioText("静音只影响提醒。观察中尚未达到阈值，采样中断不能确认恢复。")
                ], compact: true)
                Spacer()
                if let end = alert.recoveredAt {
                    let duration = Duration.seconds(max(0, end.timeIntervalSince(alert.since)))
                    Text(duration.formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2).locale(locale)))
                        .foregroundStyle(.secondary).monospacedDigit()
                } else if alert.stage == .observing {
                    Text(studioText("观察中")).foregroundStyle(.secondary)
                }
            }
            PanelCard {
                VStack(spacing: 0) {
                    ForEach(Array(events.enumerated()), id: \.offset) { index, event in
                        let (title, icon, color) = style(event)
                        HStack(spacing: 8) {
                            Image(systemName: icon).foregroundStyle(color).frame(width: 18, height: 27)
                                .background {
                                    VStack(spacing: 0) {
                                        (index > 0 ? palette.border : Color.clear).frame(width: 1, height: 5)
                                        Spacer()
                                        (index + 1 < events.count ? palette.border : Color.clear).frame(width: 1, height: 5)
                                    }
                                }
                            Text(title)
                            Spacer()
                            Text(event.date, format: .dateTime.month(.abbreviated).day().hour().minute().second())
                                .monospacedDigit().foregroundStyle(palette.muted)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(.horizontal, 11).padding(.vertical, 5)
            }
        }
        .help(studioText("达到告警条件不代表已发送通知。仅显示有记录的时间，最多保留最近 8 次静音状态变化。"))
        #if DESKTOP_GUI_REGRESSION
        .background { DesktopGUIRegression.probe(.healthTimeline, message: events.map { $0.kind.rawValue }.joined(separator: ",")) }
        #endif
    }
}

/// Index the current findings only when the user actually opens the association list.
/// The same controller may have replicas on different nodes or in different states.
struct HealthNodeRelations: View {
    let nodes: [HealthAlert]
    let issues: [HealthAlert]
    let inspect: (HealthAlert, DesktopResourceReference) -> Void
    @Environment(\.colorScheme) private var scheme
    private var palette: WorkbenchPalette { .init(scheme: scheme) }

    private var byPod: [DesktopResourceReference: HealthAlert] {
        var result: [DesktopResourceReference: HealthAlert] = [:]
        for alert in issues where alert.resource.kind == .pods {
            for pod in alert.members where result[pod] == nil { result[pod] = alert }
        }
        return result
    }

    var body: some View {
        let findings = byPod
        LazyVStack(alignment: .leading, spacing: 9) {
            Text(studioText("仅列出当前命名空间中位于异常节点的异常 Pod。同节点不代表存在因果关系。"))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(nodes) { node in
                Button { inspect(node, node.resource) } label: {
                    HStack {
                        Image(systemName: "server.rack").foregroundStyle(palette.reference)
                        Text(node.resource.name).fontWeight(.semibold).truncationMode(.middle)
                        Text(node.reason).foregroundStyle(palette.color(for: node.severity))
                        Spacer(minLength: 3)
                        Text(studioText("\(node.affectedPods.count) / \(node.relatedPods.count) 异常")).monospacedDigit()
                        Image(systemName: "chevron.right").font(.caption)
                    }
                    .lineLimit(1).padding(.vertical, 5).contentShape(Rectangle())
                }
                .buttonStyle(PanelPressStyle())
                ForEach(node.affectedPods, id: \.self) { pod in
                    if let alert = findings[pod] {
                        Button { inspect(alert, pod) } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "cube").foregroundStyle(palette.muted)
                                Text(pod.name).truncationMode(.middle)
                                Spacer(minLength: 2)
                                Text(alert.reason).foregroundStyle(palette.color(for: alert.severity))
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                            }
                            .lineLimit(1).padding(.horizontal, 10).frame(minHeight: 32)
                            .background(palette.surface, in: .rect(cornerRadius: 8)).contentShape(Rectangle())
                        }
                        .buttonStyle(PanelPressStyle())
                        .help(pod.name + " · " + alert.reason)
                        #if DESKTOP_GUI_REGRESSION
                        .background { DesktopGUIRegression.probe(.relatedIssue(pod.name), message: alert.id) }
                        #endif
                    }
                }
            }
        }
    }
}

struct HealthNodePods: View {
    let alert: HealthAlert
    let canOpen: Bool
    let issues: [HealthAlert]
    let observedUntil: Date
    let open: (DesktopResourceReference) -> Void
    @State private var showAll = false

    var body: some View {
        let filtered = !showAll && !alert.affectedPods.isEmpty
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(studioText("此节点上的 Pod")).fontWeight(.semibold)
                if alert.affectedPods.isEmpty {
                    Text(alert.relatedPods.count.formatted()).foregroundStyle(.secondary)
                } else {
                    Spacer()
                    Picker(studioText("此节点上的 Pod"), selection: $showAll) {
                        Text(studioText("\(alert.affectedPods.count) 异常")).tag(false)
                        Text(studioText("全部 \(alert.relatedPods.count)")).tag(true)
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                }
            }
            LazyVStack(spacing: 2) {
                ForEach(filtered ? alert.affectedPods : alert.relatedPods, id: \.self) { pod in
                    Button { open(pod) } label: {
                        HStack {
                            Image(systemName: "cube")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(pod.name).lineLimit(1).truncationMode(.middle)
                                if let issue = issues.first(where: { $0.members.contains(pod) && $0.recoveredAt == nil }),
                                   let window = MenuBarObservations.overlap(issue, node: alert, end: observedUntil) {
                                    Text(issue.reason).lineLimit(2)
                                    Text(studioText("共同观察时段") + " · " + window.lowerBound.formatted() +
                                         " – " + window.upperBound.formatted())
                                        .foregroundStyle(.secondary).lineLimit(2)
                                }
                            }.font(.callout)
                            Spacer()
                            Image(systemName: "chevron.right")
                        }
                        .padding(7).contentShape(Rectangle())
                    }
                    .buttonStyle(PanelPressStyle())
                    .disabled(pod.uid?.isEmpty != false || !canOpen)
                }
            }
        }
    }
}
