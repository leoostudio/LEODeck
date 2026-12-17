import SwiftUI

/// These views project the already authorized snapshots. Only an explicit retry
/// asks the monitor to refresh, and only for the unavailable resource kind.
struct MenuBarHealthMetrics: View {
    @ObservedObject var health: HealthMonitor
    let hours: Int
    let showTrend: (DesktopResourceKind) -> Void
    @Environment(\.colorScheme) private var scheme
    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    var body: some View {
        PanelCard {
            HStack(alignment: .top, spacing: 0) {
                column(.pods, health.pods)
                column(.nodes, health.nodes)
            }
            .overlay { Rectangle().fill(palette.border).frame(width: 1).padding(.vertical, 12).allowsHitTesting(false) }
        }
    }

    private func column(_ kind: DesktopResourceKind, _ value: HealthSummary) -> some View {
        let pod = kind == .pods
        let color = pod ? palette.network : palette.reference
        return Button {
            if value.available { showTrend(kind) }
            else if value.error != nil { health.refresh(kind) }
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Image(systemName: kind.symbol).foregroundStyle(color)
                    Text(pod ? "Pods" : studioText("节点")).font(.system(size: 13, weight: .semibold))
                    Spacer(minLength: 0)
                    Text(pod ? studioText("命名空间") : studioText("全集群"))
                        .font(.system(size: 11)).foregroundStyle(palette.muted)
                }
                if value.available {
                    readiness(value)
                    if health.settings.history {
                        HealthTrendChart(samples: pod ? health.podHistory : health.nodeHistory,
                                         hours: hours, tint: color, compact: true, gap: health.settings.sampleGap,
                                         incidents: health.incidents(for: kind))
                    }
                    breakdown(value, pod: pod)
                } else {
                    unavailable(value, pod: pod)
                }
            }
            .lineLimit(1)
            .padding(.horizontal, 12).padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(PanelPressStyle())
        .disabled(!value.available && value.error == nil)
        .accessibilityIdentifier("menuTrend-" + kind.rawValue)
        .help(value.error ?? (pod ? studioText("Pod 就绪趋势") : studioText("节点就绪趋势")))
        #if DESKTOP_GUI_REGRESSION
        .background {
            DesktopGUIRegression.probe(pod ? .podMetric : .nodeMetric, message: value.error ?? (value.available ? "ready" : "loading"))
        }
        #endif
    }

    private func readiness(_ value: HealthSummary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(value.ready.formatted()).font(.system(size: 29, weight: .semibold))
            Text("/ " + value.total.formatted()).font(.system(size: 16, weight: .medium))
                .foregroundStyle(palette.muted)
            Text(studioText("就绪")).font(.system(size: 11)).foregroundStyle(palette.muted)
                .layoutPriority(-1)
        }
        .minimumScaleFactor(0.72).monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(studioText("\(value.ready) / \(value.total) 就绪"))
    }

    private func breakdown(_ value: HealthSummary, pod: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                if value.total == 0 {
                    Text(pod ? studioText("没有活跃 Pod") : studioText("没有节点")).foregroundStyle(palette.muted)
                } else if value.ready == value.total {
                    Text(studioText("全部就绪")).foregroundStyle(palette.positive)
                } else {
                    if value.failures > 0 {
                        Text(pod ? studioText("\(value.failures) 异常") : studioText("\(value.failures) 未就绪"))
                            .foregroundStyle(palette.critical)
                    }
                    if value.waiting > 0 { Text(studioText("\(value.waiting) 等待")).foregroundStyle(palette.warning) }
                    if value.unknown > 0 { Text(studioText("\(value.unknown) 未知")).foregroundStyle(palette.muted) }
                }
                Spacer(minLength: 0)
                if let date = value.updatedAt {
                    Text(date, style: .time).font(.system(size: 10.5)).foregroundStyle(palette.muted)
                        .accessibilityLabel(studioText("最近采样"))
                        .accessibilityValue(Text(date, style: .time))
                        .layoutPriority(-1)
                }
            }
            .font(.system(size: 12, weight: .medium))
            Group {
                if pod {
                    Text(studioText("近 1 小时重启 +\(value.restarts)"))
                        .help(studioText("仅统计监控期间观察到的重启增量。"))
                } else {
                    Text(studioText("资源压力 \(value.pressure) · 禁止调度 \(value.cordoned)"))
                }
            }
            .font(.system(size: 11.5)).foregroundStyle(palette.muted)
        }
        .minimumScaleFactor(0.8).monospacedDigit()
    }

    private func unavailable(_ value: HealthSummary, pod: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let error = value.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(palette.warning).lineLimit(3)
                if let last = value.lastSuccessAt { HealthLastSample(date: last) }
                Text(pod ? studioText("重试 Pod 读取") : studioText("重试节点读取")).foregroundStyle(palette.reference)
            } else {
                ProgressView().controlSize(.small)
                Text(studioText("等待更新")).foregroundStyle(palette.muted)
            }
        }
        .frame(minHeight: health.settings.history ? 126 : 78, alignment: .leading)
    }
}

struct MenuBarHealthHeadline: View {
    let pods: HealthSummary
    let nodes: HealthSummary
    let active: Int
    let critical: Bool
    let watching: Int
    let muted: Int
    @Environment(\.colorScheme) private var scheme
    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    private var status: (String, String, Color) {
        if active > 0 {
            return ("exclamationmark.triangle", studioText("\(active) 组待处理"), critical ? palette.critical : palette.warning)
        }
        if nodes.error != nil && pods.error != nil {
            return ("exclamationmark.circle", studioText("监控数据不可用"), palette.warning)
        }
        if nodes.error != nil { return ("questionmark.circle", studioText("节点状态未知"), palette.warning) }
        if pods.error != nil { return ("questionmark.circle", studioText("Pod 状态未知"), palette.warning) }
        if !pods.available || !nodes.available { return ("clock", studioText("等待更新"), palette.muted) }
        if watching + muted > 0 { return ("eye", studioText("暂无待处理告警"), palette.muted) }
        if pods.total == 0 { return ("cube", studioText("没有活跃 Pod"), palette.muted) }
        if pods.waiting > 0 { return ("clock", studioText("\(pods.waiting) 个 Pod 等待中"), palette.warning) }
        if nodes.total == 0 { return ("questionmark.circle", studioText("没有节点"), palette.muted) }
        return ("checkmark.circle", studioText("全部就绪"), palette.positive)
    }

    var body: some View {
        let (icon, title, color) = status
        HStack(spacing: 6) {
            Image(systemName: icon).foregroundStyle(color)
            Text(title).font(.system(size: 13, weight: .semibold)).layoutPriority(1)
            if watching + muted > 0 {
                Text(studioText("观察中 \(watching) · 静音 \(muted)"))
                    .font(.system(size: 11.5)).foregroundStyle(palette.muted)
            }
        }
        .lineLimit(1).minimumScaleFactor(0.82).monospacedDigit()
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

struct MenuBarHealthRow: View {
    let alert: HealthAlert
    let expanded: Bool
    let podsAvailable: Bool
    @Environment(\.colorScheme) private var scheme
    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    private var status: (String, String, Color) {
        switch alert.stage {
        case .recovered: ("checkmark.circle", studioText("已恢复"), palette.positive)
        case .muted: ("bell.slash", studioText("已静音"), palette.muted)
        case .observing: ("clock", studioText("观察中"), palette.warning)
        case .active where alert.severity == .failure: ("exclamationmark.octagon", studioText("严重"), palette.critical)
        case .active: ("exclamationmark.triangle", studioText("警告"), palette.warning)
        }
    }

    var body: some View {
        let (icon, label, tint) = status
        HStack(spacing: 8) {
            DesktopResourceIdentityIcon(symbol: icon, tint: tint)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(alert.displayName).font(.system(size: 12.5, weight: .medium)).truncationMode(.middle)
                    if alert.members.count > 1 {
                        Text("×\(alert.members.count)").font(.system(size: 11)).monospacedDigit()
                            .foregroundStyle(palette.muted).padding(.horizontal, 4)
                            .background(palette.well, in: .rect(cornerRadius: 4)).fixedSize()
                    }
                }
                HStack(spacing: 4) {
                    Text(alert.reason)
                    if alert.resource.kind == .nodes && podsAvailable && alert.recoveredAt == nil {
                        Text("·")
                        if alert.affectedPods.isEmpty {
                            Text(studioText("关联 \(alert.relatedPods.count) 个 Pod"))
                        } else {
                            Text(studioText("\(alert.affectedPods.count) 个异常 Pod")).foregroundStyle(palette.warning)
                        }
                    }
                }
                .font(.system(size: 11.5)).foregroundStyle(palette.muted)
            }
            Spacer(minLength: 0)
            Text(label).foregroundStyle(tint).fixedSize()
            Text(alert.recoveredAt ?? alert.since, format: .relative(presentation: .numeric, unitsStyle: .narrow))
                .monospacedDigit().minimumScaleFactor(0.85)
                .frame(width: 62, alignment: .trailing).foregroundStyle(palette.muted)
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 10, weight: .medium)).foregroundStyle(palette.muted)
        }
        .font(.system(size: 11.5)).lineLimit(1)
        .padding(.horizontal, 11).frame(minHeight: 46)
        .contentShape(Rectangle())
    }
}
