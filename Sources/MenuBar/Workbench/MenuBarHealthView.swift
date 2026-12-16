import SwiftUI

struct MenuBarHealthTabs: View {
    @ObservedObject var health: HealthMonitor
    let scope: KubernetesLookupScope?
    let page: WorkbenchPage
    let select: (WorkbenchPage) -> Void

    var body: some View {
        let count = health.scope == scope ? health.alerts.count : 0
        PanelTabs(items: [WorkbenchPage.health, .alerts, .commands], active: page, title: \.title,
                  icon: \.symbol, prominent: false, badge: { $0 == .alerts ? count : 0 }, select: select)
    }
}

struct MenuBarMonitoringStatus: View {
    @ObservedObject var health: HealthMonitor
    let scope: KubernetesLookupScope
    let settings: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if health.settings.showStatus, health.scope == scope {
            let denied = health.nodes.error != nil || health.pods.error != nil
            let complete = health.nodes.available && health.pods.available
            let updated = complete ? [health.nodes.updatedAt, health.pods.updatedAt].compactMap { $0 }.min() : nil
            let label = if denied { studioText("数据受限") }
                else if !health.settings.background { studioText("按需查看") }
                else if health.settings.economy { studioText("节能监控") }
                else { studioText("监控中") }
            Button(action: settings) {
                HStack(spacing: 5) {
                    Circle().fill(denied ? Color.orange : updated == nil ? .secondary : .green).frame(width: 7, height: 7)
                    Text(label)
                    if !denied, let updated {
                        Text(updated, style: .relative).monospacedDigit().lineLimit(1).truncationMode(.tail)
                    }
                }
                .foregroundStyle(WorkbenchPalette(scheme: scheme).muted)
                .font(.system(size: 11))
                .lineLimit(1)
            }
            .buttonStyle(.plain)
            .help(studioText("监控与通知"))
            .accessibilityIdentifier("menuHealthStatus")
        }
    }
}

struct MenuBarHealthView<Shortcuts: View>: View {
    @ObservedObject var health: HealthMonitor
    let scope: KubernetesLookupScope
    let page: WorkbenchPage
    let select: (WorkbenchPage) -> Void
    let openSettings: () -> Void
    let openResource: ((MenuBarResourceRoute, KubernetesLookupScope) -> Void)?
    let clusterEnabled: Bool
    let openLog: ((MenuDesktopLogSelection) -> Void)?
    @ViewBuilder let shortcuts: () -> Shortcuts

    private enum Filter: CaseIterable, Identifiable {
        case active, recovered, muted
        var id: Self { self }
        var title: String {
            switch self {
            case .active: studioText("进行中")
            case .recovered: studioText("已恢复")
            case .muted: studioText("已静音")
            }
        }
    }

    private struct AlertSelection {
        let id: String
        let since: Date
        let restored: Bool
    }

    @State private var filter = Filter.active
    @State private var hours = 1
    @State private var trend: DesktopResourceKind?
    @State private var issue: AlertSelection?
    @State private var member: DesktopResourceReference?
    @Environment(\.colorScheme) private var scheme
    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }
    private var pods: HealthSummary { health.pods }
    private var nodes: HealthSummary { health.nodes }
    private var period: Int { min(health.settings.retentionHours, hours) }
    private var gap: TimeInterval { health.settings.sampleGap }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if health.scope != scope {
                ProgressView().controlSize(.small)
            } else if let issue {
                if let alert = (issue.restored ? health.recovered : health.issues).first(where: { $0.id == issue.id && $0.since == issue.since }) {
                    alertDetails(alert)
                } else {
                    back(studioText("告警详情")) { self.issue = nil }
                    note("arrow.clockwise", studioText("资源状态已变化，请返回列表查看。"))
                }
            } else if let trend {
                trendDetails(trend)
            } else if page == .alerts {
                alertCenter
            } else {
                dashboard
            }
        }
        .font(.system(size: 12))
        .controlSize(.small)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(page == .alerts ? "menuAlertCenter" : "menuHealthDashboard")
    }

    private func summary(_ kind: DesktopResourceKind) -> HealthSummary { kind == .pods ? pods : nodes }

    private func samples(_ kind: DesktopResourceKind) -> [HealthSample] {
        kind == .pods ? health.podHistory : health.nodeHistory
    }

    private var dashboard: some View {
        let incomplete = !pods.available || !nodes.available || pods.unknown + nodes.unknown > 0
        let count = health.issues.count
        let podCount = health.issues.count { $0.resource.kind == .pods }
        let title = if count > 0 { studioText("\(count) 组异常") }
            else if incomplete { studioText("状态待确认") }
            else if pods.total == 0 { studioText("没有活跃 Pod") }
            else { studioText("Pod 与节点未发现异常") }
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: count > 0 ? "exclamationmark.triangle" : incomplete ? "questionmark.circle" : "checkmark.circle")
                    .foregroundStyle(count > 0 ? Color.orange : incomplete ? palette.muted : palette.positive)
                Text(title).font(.system(size: 13, weight: .semibold))
                if count > 0 {
                    Text(studioText("Pod \(podCount) · 节点 \(count - podCount)"))
                        .font(.caption).foregroundStyle(palette.muted)
                }
                Spacer(minLength: 2)
                rangeControl
            }
            .lineLimit(1)
            PanelCard {
                metric(.pods)
                Divider()
                metric(.nodes)
            }
            if count > 0 {
                HStack {
                    Text(studioText("优先关注")).fontWeight(.semibold)
                    Spacer()
                    Button(studioText("告警中心")) { select(.alerts) }.buttonStyle(.link)
                }
                PanelCard {
                    ForEach(health.issues.prefix(3)) { entry in
                        if entry.id != health.issues.first?.id { Divider() }
                        alertRow(entry, compact: true)
                    }
                }
            } else if pods.available || nodes.available {
                shortcuts()
            }
        }
    }

    @ViewBuilder private var rangeControl: some View {
        if health.settings.history, health.settings.retentionHours > 1 {
            Menu {
                ForEach([1, 24], id: \.self) { value in
                    Button(studioText("近 \(value) 小时")) { hours = value }
                }
            } label: {
                Text(studioText("近 \(period) 小时")).foregroundStyle(palette.muted)
            }
            .menuStyle(.borderlessButton).fixedSize()
            .accessibilityLabel(studioText("趋势时间范围"))
        }
    }

    @ViewBuilder private func metric(_ kind: DesktopResourceKind) -> some View {
        let value = summary(kind)
        if value.available {
            Button { trend = kind } label: {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Image(systemName: kind.symbol).foregroundStyle(palette.reference)
                                Text(kind == .pods ? "Pods" : studioText("集群节点")).fontWeight(.semibold)
                                Text(kind == .pods ? scope.namespace : studioText("全集群"))
                                    .font(.caption).foregroundStyle(palette.muted)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                            HStack(alignment: .firstTextBaseline, spacing: 5) {
                                Text(value.ready.formatted()).font(.system(size: 25, weight: .semibold))
                                Text("/ " + value.total.formatted()).font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(palette.muted)
                                Text(studioText("就绪")).font(.caption).foregroundStyle(palette.muted)
                            }
                            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                        }
                        Spacer(minLength: 3)
                        if health.settings.history {
                            HealthTrendChart(samples: samples(kind), hours: period, tint: kind == .pods ? .green : .blue,
                                             compact: true, gap: gap)
                                .frame(width: 112)
                        }
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(palette.muted)
                    }
                    HealthDistribution(summary: value, nodes: kind == .nodes, coverage: pods.available)
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(PanelPressStyle())
            .accessibilityIdentifier("menuTrend-" + kind.rawValue)
            #if DESKTOP_GUI_REGRESSION
            .background { DesktopGUIRegression.probe(kind == .pods ? .podMetric : .nodeMetric) }
            #endif
        } else {
            unavailable(kind)
        }
    }

    private func unavailable(_ kind: DesktopResourceKind) -> some View {
        let summary = summary(kind)
        return HStack(spacing: 9) {
            if let error = summary.error {
                DesktopResourceIdentityIcon(symbol: "exclamationmark.triangle", tint: palette.warning)
                VStack(alignment: .leading, spacing: 3) {
                    Text(kind == .pods ? "Pods" : studioText("集群节点")).fontWeight(.medium)
                    Text(error).font(.caption).foregroundStyle(palette.muted).lineLimit(3)
                        .textSelection(.enabled).help(error)
                }
                Spacer()
                Button(studioText("重试")) { health.refresh(kind) }
            } else {
                ProgressView().controlSize(.small)
                Text(studioText("正在读取 \(kind.title)…")).foregroundStyle(palette.muted)
                Spacer()
            }
        }
        .padding(12)
    }

    private func trendDetails(_ kind: DesktopResourceKind) -> some View {
        let value = summary(kind)
        let isPod = kind == .pods
        let issues = health.issues.filter { $0.resource.kind == kind }
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                back(isPod ? studioText("Pod 就绪趋势") : studioText("节点就绪趋势")) { trend = nil }
                rangeControl
            }
            if value.available {
                PanelCard {
                    VStack(alignment: .leading, spacing: 9) {
                        HStack {
                            Text(studioText("当前就绪")).fontWeight(.medium)
                            Text("\(value.ready) / \(value.total)").monospacedDigit()
                            Spacer()
                            if let date = value.updatedAt { Text(date, style: .time).font(.caption) }
                        }
                        if health.settings.history {
                            HealthTrendChart(samples: samples(kind), hours: period, tint: isPod ? .green : .blue, gap: gap)
                                #if DESKTOP_GUI_REGRESSION
                                .background { DesktopGUIRegression.probe(.dashboardChart) }
                                #endif
                        } else {
                            Button(studioText("启用健康趋势…"), action: openSettings).buttonStyle(.link)
                        }
                    }
                    .padding(12)
                    Divider()
                    if isPod {
                        fact(studioText("近 1 小时重启增量"), value.restarts.formatted())
                        fact(studioText("已完成 · 不计入就绪率"), value.completed.formatted())
                        fact(studioText("终止中"), value.terminating.formatted())
                    } else {
                        fact(studioText("禁止调度"), value.cordoned.formatted())
                        fact(studioText("节点压力"), value.pressure.formatted())
                    }
                    if value.unknown > 0 { fact(studioText("未知"), value.unknown.formatted()) }
                }
                if isPod || clusterEnabled, let openResource {
                    Button(studioText("在工作台中打开 \(kind.title)")) {
                        guard scope == health.scope else { return }
                        openResource(.init(kind: kind), scope)
                    }
                    .buttonStyle(.link)
                }
                if !issues.isEmpty { alertList(issues) }
            } else {
                unavailable(kind)
            }
        }
    }

    private func back(_ title: String, action: @escaping () -> Void) -> some View {
        HStack {
            Button(action: action) {
                Image(systemName: "chevron.left").frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(PanelPressStyle())
            .accessibilityLabel(studioText("返回"))
            Text(title).font(.system(size: 13, weight: .semibold))
            Spacer()
        }
    }

    private func fact(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(palette.muted)
            Spacer(minLength: 8)
            Text(value).monospacedDigit().lineLimit(2).truncationMode(.middle).textSelection(.enabled).help(value)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    private func note(_ symbol: String, _ text: String) -> some View {
        Label(text, systemImage: symbol)
            .foregroundStyle(palette.muted).frame(maxWidth: .infinity)
            .padding(.vertical, 16)
    }

    private func entries(_ filter: Filter) -> [HealthAlert] {
        switch filter {
        case .active: health.alerts
        case .recovered: health.recovered
        case .muted: health.issues.filter { $0.mutedUntil != nil }
        }
    }

    private var alertCenter: some View {
        let rows = entries(filter)
        let activeIDs = Set(health.alerts.map(\.id))
        let pending = filter == .active ? health.issues.filter { $0.mutedUntil == nil && !activeIDs.contains($0.id) } : []
        return VStack(alignment: .leading, spacing: 10) {
            PanelTabs(items: Filter.allCases, active: filter, title: {
                $0.title + " " + entries($0).count.formatted()
            }, icon: nil, prominent: false, select: { filter = $0 })
            if filter != .recovered {
                if !pods.available { unavailable(.pods) }
                if !nodes.available { unavailable(.nodes) }
            }
            if !rows.isEmpty {
                alertList(rows)
            } else if filter == .recovered {
                note("clock", studioText("暂无恢复记录"))
            } else if filter == .muted {
                note("bell.slash", studioText("暂无静音告警"))
            } else if pending.isEmpty && pods.available && nodes.available {
                note("bell", studioText("暂无达到触发条件的告警"))
            }
            if !pending.isEmpty {
                Text(studioText("观察中 · 未达到告警阈值"))
                    .font(.caption.weight(.semibold)).foregroundStyle(palette.muted)
                alertList(pending)
            }
            HStack {
                Text(health.settings.background && health.settings.notify
                     ? studioText("系统通知已开启") : studioText("系统通知未启用"))
                    .font(.caption).foregroundStyle(palette.muted)
                Spacer()
                Button(studioText("通知设置"), action: openSettings).buttonStyle(.link)
            }
            if filter == .active, let latest = health.recovered.first {
                HStack {
                    Text(studioText("最近恢复")).fontWeight(.semibold)
                    Spacer()
                    Button(studioText("全部记录")) { filter = .recovered }.buttonStyle(.link)
                }
                PanelCard { alertRow(latest) }
            }
        }
    }

    private func alertList(_ entries: [HealthAlert]) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(entries) { entry in
                if entry.id != entries.first?.id { Divider() }
                alertRow(entry)
            }
        }
        .background(palette.surface, in: .rect(cornerRadius: 11))
        .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(palette.border).allowsHitTesting(false) }
    }

    private func alertRow(_ alert: HealthAlert, compact: Bool = false) -> some View {
        let recovered = alert.recoveredAt != nil
        let muted = alert.mutedUntil != nil
        let color = recovered ? palette.positive : muted ? palette.muted : palette.color(for: alert.severity)
        let icon = if recovered { "checkmark.circle" }
            else if muted { "bell.slash" }
            else if alert.severity == .failure { "exclamationmark.octagon" }
            else { "exclamationmark.triangle" }
        return HStack(spacing: 4) {
            Button {
                member = nil
                issue = AlertSelection(id: alert.id, since: alert.since, restored: recovered)
            } label: {
                HStack(spacing: 8) {
                    if compact {
                        Image(systemName: icon).foregroundStyle(color)
                    } else {
                        DesktopResourceIdentityIcon(symbol: icon, tint: color)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            Text(alert.resource.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            if alert.members.count > 1 { Text("×\(alert.members.count)").font(.caption).foregroundStyle(palette.muted) }
                        }
                        if !compact {
                            HStack(spacing: 5) {
                                Text(alert.reason).foregroundStyle(color).lineLimit(1)
                                Text("·")
                                Text(alert.resource.kind == .pods ? "Pod" : studioText("节点"))
                            }
                            .font(.caption).foregroundStyle(palette.muted)
                            timeLabel(alert)
                        }
                    }
                    Spacer(minLength: 3)
                    if compact {
                        Text(alert.reason).font(.system(size: 11, weight: .medium))
                            .foregroundStyle(color).padding(.horizontal, 6).padding(.vertical, 2)
                            .background(color.opacity(0.09), in: .rect(cornerRadius: 5))
                            .lineLimit(1).frame(maxWidth: 150, alignment: .trailing)
                        Text(alert.since, style: .relative).font(.caption).foregroundStyle(palette.muted)
                            .frame(maxWidth: 60, alignment: .trailing).lineLimit(1)
                    }
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(palette.muted)
                }
                .padding(.leading, 11).padding(.trailing, compact || recovered ? 10 : 5)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(PanelPressStyle())
            .help(alert.resource.name + " · " + alert.reason)
            .accessibilityIdentifier("menuIssue-" + alert.resource.name)
            if !compact && !recovered {
                muteControl(alert, compact: true).padding(.trailing, 8)
            }
        }
    }

    private func timeLabel(_ alert: HealthAlert) -> some View {
        HStack(spacing: 4) {
            if let date = alert.recoveredAt {
                Text(studioText("已恢复"))
                Text(date, style: .relative)
            } else if let until = alert.mutedUntil {
                if until == .distantFuture { Text(studioText("静音至本次恢复")) }
                else {
                    Text(studioText("静音至"))
                    Text(until, style: .time)
                }
            } else {
                Text(studioText("持续"))
                Text(alert.since, style: .relative)
                if alert.members.count <= 1 && alert.restarts > 0 {
                    Text("·")
                    Text(studioText("重启 \(alert.restarts) 次"))
                } else if alert.resource.kind == .nodes && pods.available {
                    Text("·")
                    Text(studioText("关联 \(alert.relatedPods.count) 个 Pod"))
                }
            }
        }
        .font(.caption).foregroundStyle(palette.muted)
    }

    @ViewBuilder private func muteControl(_ alert: HealthAlert, compact: Bool) -> some View {
        if alert.mutedUntil != nil {
            Button {
                guard health.scope == scope else { return }
                health.unmute(alert)
            } label: {
                if compact { Image(systemName: "bell").frame(width: 23, height: 24) }
                else { Label(studioText("取消静音"), systemImage: "bell") }
            }
            .buttonStyle(.borderless)
            .help(studioText("取消静音")).accessibilityLabel(studioText("取消静音"))
        } else {
            Menu {
                ForEach([15, 60, 240], id: \.self) { minutes in
                    Button(minutes == 15 ? studioText("15 分钟") : studioText("\(minutes / 60) 小时")) {
                        guard health.scope == scope else { return }
                        health.mute(alert, until: Date.now.addingTimeInterval(Double(minutes) * 60))
                    }
                }
                Button(studioText("静音至本次恢复")) {
                    guard health.scope == scope else { return }
                    health.mute(alert, until: .distantFuture)
                }
            } label: {
                if compact { Image(systemName: "bell.slash").frame(width: 23, height: 24) }
                else { Label(studioText("静音"), systemImage: "bell.slash") }
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help(studioText("静音告警")).accessibilityLabel(studioText("静音告警"))
        }
    }

    private func alertDetails(_ alert: HealthAlert) -> some View {
        let node = alert.resource.kind == .nodes
        let recovered = alert.recoveredAt != nil
        let resource = member.flatMap { alert.members.contains($0) ? $0 : nil } ?? alert.resource
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                back(studioText("告警详情")) { issue = nil }
                if !recovered { muteControl(alert, compact: false) }
            }
            PanelCard {
                HStack {
                    DesktopResourceIdentityIcon(symbol: resource.kind.symbol, tint: palette.reference)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(resource.name).fontWeight(.semibold).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                        Text(scope.context.name + " · " + (node ? studioText("全集群") : scope.namespace))
                            .font(.caption).foregroundStyle(palette.muted).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                }
                .padding(12)
                Divider()
                fact(studioText("原因"), alert.reason)
                fact(studioText("首次发现"), alert.since.formatted(date: .abbreviated, time: .standard))
                if let date = alert.recoveredAt {
                    fact(studioText("已恢复"), date.formatted(date: .abbreviated, time: .standard))
                } else {
                    if resource == alert.resource {
                        if let node = alert.node { fact(studioText("所在节点"), node) }
                        if !node { fact(studioText("重启次数"), alert.restarts.formatted()) }
                    }
                    timeLabel(alert).padding(.horizontal, 12).padding(.vertical, 8)
                }
            }
            if !recovered {
                if alert.members.count > 1 {
                    Picker(studioText("同组资源"), selection: Binding(get: { resource }, set: { member = $0 })) {
                        ForEach(alert.members, id: \.self) { Text($0.name).tag($0) }
                    }
                }
                if resource.uid != nil && (!node || clusterEnabled) {
                    HStack {
                        if openResource != nil {
                            Button(studioText("查看资源")) { show(resource) }.buttonStyle(.borderedProminent)
                        }
                        if !node, let openLog {
                            ForEach([false, true], id: \.self) { previous in
                                Button(previous ? studioText("上次日志") : studioText("查看日志")) {
                                    guard health.scope == scope, resource.namespace == scope.namespace else { return }
                                    openLog(.init(scope: scope, target: .init(kind: .pod, name: resource.name),
                                                  container: "", previous: previous, uid: resource.uid))
                                }
                            }
                        }
                    }
                } else if node && !clusterEnabled {
                    Text(studioText("在 Beta 功能中开启「集群」即可进入节点工作台。"))
                        .font(.caption).foregroundStyle(palette.muted)
                }
                if node && pods.available {
                    Text(studioText("此节点上的 Pod") + " · " + alert.relatedPods.count.formatted()).fontWeight(.semibold)
                    LazyVStack(spacing: 2) {
                        ForEach(alert.relatedPods, id: \.self) { pod in
                            Button {
                                show(pod)
                            } label: {
                                HStack {
                                    Image(systemName: "cube")
                                    Text(pod.name).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                }
                                .padding(7).contentShape(Rectangle())
                            }
                            .buttonStyle(PanelPressStyle())
                            .disabled(pod.uid == nil || openResource == nil)
                        }
                    }
                }
            }
        }
    }

    private func show(_ resource: DesktopResourceReference) {
        guard scope == health.scope, resource.uid != nil,
              resource.kind == .nodes ? clusterEnabled : resource.namespace == scope.namespace else { return }
        openResource?(.init(kind: resource.kind, selecting: resource), scope)
    }
}

private struct HealthDistribution: View {
    let summary: HealthSummary
    let nodes: Bool
    let coverage: Bool
    @Environment(\.colorScheme) private var scheme

    private struct Part: Identifiable {
        let count: Int
        let color: Color
        let title: String
        var id: String { title }
    }

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let parts = [
            Part(count: summary.ready, color: .green, title: studioText("就绪")),
            Part(count: summary.waiting, color: .orange, title: studioText("等待")),
            Part(count: summary.failures, color: .red, title: nodes ? studioText("未就绪") : studioText("异常")),
            Part(count: summary.unknown, color: palette.muted, title: studioText("未知"))
        ].filter { $0.count > 0 }
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geometry in
                let segmented = nodes && summary.total <= 32
                let cells = segmented ? summary.total : parts.count
                let spacing: CGFloat = segmented ? 3 : 2
                let width = max(0, geometry.size.width - CGFloat(max(0, cells - 1)) * spacing)
                let unit = width / CGFloat(max(1, summary.total))
                if summary.total == 0 {
                    Capsule().fill(palette.well)
                } else {
                    HStack(spacing: spacing) {
                        ForEach(parts) { part in
                            if segmented {
                                ForEach(0..<part.count, id: \.self) { _ in
                                    RoundedRectangle(cornerRadius: 2).fill(part.color).frame(width: unit)
                                }
                            } else {
                                RoundedRectangle(cornerRadius: 2).fill(part.color).frame(width: unit * CGFloat(part.count))
                            }
                        }
                    }
                }
            }
            .frame(height: nodes ? 9 : 7).accessibilityHidden(true)
            HStack(spacing: 10) {
                ForEach(parts) { part in
                    HStack(spacing: 4) {
                        Circle().fill(part.color).frame(width: 7, height: 7)
                        Text(part.count.formatted() + " " + part.title).fixedSize()
                    }
                }
                Spacer(minLength: 0)
                if nodes {
                    if summary.affectedPods > 0 && coverage {
                        Text(studioText("关联 \(summary.affectedPods) 个 Pod"))
                    } else if summary.cordoned > 0 {
                        Text(studioText("\(summary.cordoned) 个禁止调度"))
                    } else if summary.total > 0 && summary.failures + summary.unknown == 0 {
                        Text(studioText("全部允许调度"))
                    }
                } else if summary.completed > 0 {
                    Text(studioText("已完成 \(summary.completed)"))
                }
            }
            .lineLimit(1).minimumScaleFactor(0.85)
            .font(.system(size: 11)).foregroundStyle(palette.muted)
        }
    }
}

extension HealthSettings {
    var sampleGap: TimeInterval { background && economy ? 180 : 100 }
}

/// Charts use real observation times. A gap is left blank rather than drawing a recovery or a continuous line.
struct HealthTrendChart: View {
    let samples: [HealthSample]
    let hours: Int
    let tint: Color
    var compact = false
    let gap: TimeInterval
    @State private var selected: HealthSample?

    var body: some View {
        let end = Date.now
        let start = end.addingTimeInterval(-Double(hours) * 3600)
        let points = samples.filter { $0.date >= start && $0.date <= end }
        if let latest = points.last {
            let minimum = points.lazy.map(\.ready).min() ?? 0
            let maximum = points.lazy.map(\.ready).max() ?? 0
            VStack(spacing: 4) {
                Canvas { context, size in
                    let width = max(1, size.width - 8)
                    let height = max(1, size.height - 8)
                    let minY = max(0, minimum - 1)
                    let delta = CGFloat(max(1, maximum - minY))
                    var line = Path()
                    var fill = Path()
                    var previous: CGPoint?
                    var lastTime: Date?
                    for sample in points {
                        let x = 4 + width * CGFloat(sample.date.timeIntervalSince(start) / end.timeIntervalSince(start))
                        let y = 4 + height * (1 - CGFloat(sample.ready - minY) / delta)
                        let point = CGPoint(x: x, y: y)
                        if let previous, let lastTime, sample.date.timeIntervalSince(lastTime) <= gap {
                            line.addLine(to: CGPoint(x: x, y: previous.y))
                            line.addLine(to: point)
                            fill.addRect(CGRect(x: previous.x, y: previous.y, width: x - previous.x, height: size.height - previous.y))
                        } else {
                            line.move(to: point)
                            context.fill(Path(ellipseIn: CGRect(x: x - 1.5, y: y - 1.5, width: 3, height: 3)), with: .color(tint))
                        }
                        if sample.date == (selected ?? latest).date {
                            context.fill(Path(ellipseIn: CGRect(x: x - 3, y: y - 3, width: 6, height: 6)), with: .color(tint))
                        }
                        previous = point
                        lastTime = sample.date
                    }
                    context.fill(fill, with: .linearGradient(Gradient(colors: [tint.opacity(0.23), tint.opacity(0.01)]),
                                                             startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
                    context.stroke(line, with: .color(tint), lineWidth: 1.7)
                }
                .frame(height: compact ? 34 : 110)
                .overlay {
                    if !compact {
                        GeometryReader { geometry in
                            Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
                                guard case let .active(location) = phase else { selected = nil; return }
                                let f = (location.x - 4) / max(1, geometry.size.width - 8)
                                let date = start.addingTimeInterval(Double(f) * end.timeIntervalSince(start))
                                let closest = points.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
                                selected = closest.flatMap { abs($0.date.timeIntervalSince(date)) <= gap ? $0 : nil }
                            }
                        }
                    }
                }
                .accessibilityLabel(studioText("就绪趋势，最低 \(minimum)，最高 \(maximum)"))
                if !compact {
                    HStack {
                        Text(start, style: .time)
                        Spacer()
                        if let selected, selected.date >= start {
                            Text(selected.date, style: .time)
                            Text(studioText("就绪 \(selected.ready) / \(selected.total)"))
                        } else {
                            Text(studioText("最低 \(minimum) · 最高 \(maximum)"))
                        }
                        Spacer()
                        Text(end, style: .time)
                    }
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
        } else {
            Text(studioText("暂无趋势")).font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: compact ? 34 : 110)
        }
    }
}
