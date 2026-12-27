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

struct MenuBarHealthView: View {
    @ObservedObject var health: HealthMonitor
    let scope: KubernetesLookupScope
    let page: WorkbenchPage
    let select: (WorkbenchPage) -> Void
    let openSettings: () -> Void
    let openResource: ((MenuBarResourceRoute, KubernetesLookupScope) -> Void)?
    let clusterEnabled: Bool
    let openLog: ((MenuDesktopLogSelection) -> Void)?
    let scroll: ScrollViewProxy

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

    private struct AlertSelection: Equatable {
        let id: String
        let since: Date
        let restored: Bool
        var episodeID: String?
    }

    @State private var filter = Filter.active
    @State private var hours = 1
    @State private var trend: DesktopResourceKind?
    @State private var incidentSpan: ClosedRange<Date>?
    @State private var showingRelations = false
    @State private var issue: AlertSelection?
    @State private var expanded: AlertSelection?
    @State private var member: DesktopResourceReference?
    @State private var handoffIssue = false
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
                if let alert = selectedIssue(issue) {
                    alertDetails(alert)
                } else {
                    back(studioText("告警详情")) { self.issue = nil }
                    note("arrow.clockwise", studioText("资源状态已变化，请返回列表查看。"))
                }
            } else if showingRelations {
                back(studioText("节点关联分析")) { showingRelations = false }
                if health.correlatedNodes.isEmpty {
                    note("arrow.clockwise", studioText("资源状态已变化，请返回列表查看。"))
                } else {
                    HealthNodeRelations(nodes: health.correlatedNodes, issues: health.issues) { alert, target in
                        guard let current = health.issues.first(where: { $0.id == alert.id && $0.since == alert.since }),
                              current.members.contains(target) else { return }
                        inspect(current, selecting: target)
                    }
                }
            } else if let trend {
                if let incidentSpan {
                    incidents(in: incidentSpan, kind: trend)
                } else {
                    trendDetails(trend)
                }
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

    private func inspect(_ alert: HealthAlert, selecting target: DesktopResourceReference) {
        guard health.scope == scope else { return }
        member = target
        issue = .init(id: alert.id, since: alert.since, restored: alert.recoveredAt != nil, episodeID: alert.episodeID)
    }

    private func selectedIssue(_ selection: AlertSelection) -> HealthAlert? {
        let entries = selection.restored ? health.recovered : health.issues
        if let current = entries.first(where: { $0.id == selection.id && $0.since == selection.since }) { return current }
        // Follow an open incident into recovery without following a replacement or recurrence.
        guard !selection.restored, let episode = selection.episodeID else { return nil }
        return health.recovered.first { $0.archivedEpisodeID == episode && $0.since == selection.since }
    }

    private func samples(_ kind: DesktopResourceKind) -> [HealthSample] {
        kind == .pods ? health.podHistory : health.nodeHistory
    }

    private var dashboard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 4) {
                MenuBarHealthHeadline(pods: pods, nodes: nodes, active: health.alerts.count,
                                      critical: health.alerts.first?.severity == .failure,
                                      watching: health.observing.count, muted: health.muted.count)
                if let first = health.alerts.first ?? health.observing.first {
                    let sample = first.resource.kind == .nodes ? nodes : pods
                    let canRoute = openResource != nil && sample.available && currentAlert(for: first.resource, in: first) != nil
                    DesktopLocalGuide(label: studioText("查看优先异常"), lines: [
                        first.resource.name + " · " + first.reason,
                        studioText("最近采样") + " · " + ((sample.lastSuccessAt ?? sample.updatedAt)?.formatted() ?? "—")
                    ] + (canRoute ? [] : [studioText("请核对当前环境、资源 UID 和工作台模块是否可用。")]),
                    actionTitle: canRoute ? studioText("在工作台查看") : nil, action: {
                        guard let openResource, currentAlert(for: first.resource, in: first) != nil,
                              summary(first.resource.kind).available else { handoffIssue = true; return }
                        handoffIssue = false
                        openResource(.init(kind: first.resource.kind, selecting: first.resource), scope)
                    }, compact: true)
                }
                Spacer(minLength: 0)
                if pods.available || nodes.available { rangeControl }
            }
            .frame(minHeight: 23)
            if handoffIssue {
                Button(studioText("资源状态已变化，请返回列表查看。")) { handoffIssue = false }
                    .buttonStyle(.link).font(.caption)
            }
            if let podError = pods.error, let nodeError = nodes.error {
                PanelCard {
                    VStack(spacing: 10) {
                        if podError == nodeError {
                            note("exclamationmark.circle", podError)
                        } else {
                            fact("Pods", podError)
                            fact(studioText("集群节点"), nodeError)
                        }
                        if let date = pods.lastSuccessAt { updateTime("Pods", at: date) }
                        if let date = nodes.lastSuccessAt { updateTime(studioText("集群节点"), at: date) }
                        Button(studioText("重试")) { health.refresh() }.buttonStyle(.bordered)
                    }
                    .padding(12)
                }
                #if DESKTOP_GUI_REGRESSION
                .background { DesktopGUIRegression.probe(.dashboardUnavailable) }
                #endif
            } else {
                MenuBarHealthMetrics(health: health, hours: period) {
                    expanded = nil
                    trend = $0
                }
                if !health.issues.isEmpty {
                    dashboardList(health.issues, title: studioText("异常明细"))
                } else if !health.recovered.isEmpty {
                    dashboardList(health.recovered, title: studioText("最近恢复"))
                } else if pods.available || nodes.available {
                    activity
                }
            }
        }
    }

    private var activity: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(studioText("运行概况")).fontWeight(.semibold)
            PanelCard {
                if pods.available {
                    fact(studioText("已完成 · 不计入就绪率"), pods.completed.formatted())
                    fact(studioText("终止中"), pods.terminating.formatted())
                }
                if let updated = pods.updatedAt { updateTime("Pods", at: updated) }
                if let updated = nodes.updatedAt { updateTime(studioText("集群节点"), at: updated) }
            }
        }
    }

    private func updateTime(_ name: String, at date: Date) -> some View {
        HStack {
            Text(studioText("\(name) 更新于")).foregroundStyle(palette.muted)
            Spacer()
            Text(date, style: .time).monospacedDigit()
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    private func dashboardList(_ entries: [HealthAlert], title: String) -> some View {
        let visible = entries.prefix(4)
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(title).font(.system(size: 12, weight: .semibold)).accessibilityAddTraits(.isHeader)
                if entries.count > visible.count {
                    Text(studioText("共 \(entries.count) 组")).foregroundStyle(palette.muted)
                }
                Spacer()
                if !health.correlatedNodes.isEmpty {
                    Button {
                        expanded = nil
                        showingRelations = true
                    } label: {
                        Label(studioText("节点关联"), systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    .buttonStyle(.link)
                    .help(studioText("查看与异常节点相关的异常 Pod"))
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.healthRelations) }
                    #endif
                }
                Button(studioText("告警中心")) { select(.alerts) }.buttonStyle(.link)
            }
            .lineLimit(1).minimumScaleFactor(0.84)
            PanelCard {
                ForEach(Array(visible.enumerated()), id: \.element.id) { index, alert in
                    if index > 0 { Divider().padding(.leading, 43) }
                    dashboardRow(alert, index: index)
                }
            }
        }
    }

    private func dashboardRow(_ alert: HealthAlert, index: Int) -> some View {
        let selection = AlertSelection(id: alert.id, since: alert.since, restored: alert.recoveredAt != nil)
        let open = expanded == selection
        return VStack(spacing: 0) {
            Button {
                if selection.restored {
                    inspect(alert, selecting: alert.resource)
                }
                else {
                    expanded = open ? nil : selection
                    member = open ? nil : alert.resource
                }
            } label: {
                MenuBarHealthRow(alert: alert, expanded: open, podsAvailable: pods.available)
            }
            .buttonStyle(PanelPressStyle())
            .accessibilityIdentifier("menuIssue-" + alert.resource.name)
            .accessibilityAddTraits(open ? .isSelected : [])
            .help(alert.displayName + " · " + alert.reason)
            #if DESKTOP_GUI_REGRESSION
            .background {
                DesktopGUIRegression.probe(.dashboardRow(index), message: alert.displayName)
                    .id(index)
                if index == 0 && selection.restored { DesktopGUIRegression.probe(.dashboardRecovery) }
            }
            #endif
            if open {
                inlineActions(alert)
                    .padding(.horizontal, 11).padding(.bottom, 10)
                    .onAppear { scroll.scrollTo(selection.id) }
            }
        }
        .background(open ? palette.reference.opacity(0.08) : .clear, in: .rect(cornerRadius: 9))
        .id(selection.id)
    }

    private func inlineActions(_ alert: HealthAlert) -> some View {
        let selected = member ?? alert.resource
        let valid = alert.members.contains(selected)
        return VStack(alignment: .leading, spacing: 7) {
            if alert.members.count > 1 || !valid {
                memberPicker(alert, resource: valid ? selected : nil)
            }
            HStack(spacing: 9) {
                if valid {
                    resourceActions(selected, in: alert, compact: true)
                } else {
                    Text(studioText("资源已变化")).foregroundStyle(palette.muted)
                }
                Button(alert.relatedPods.isEmpty ? studioText("详情") : studioText("关联 Pod")) {
                    inspect(alert, selecting: selected)
                }
                    .buttonStyle(.link)
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.dashboardDetails) }
                    #endif
                Spacer(minLength: 1)
                Button(alert.mutedUntil == nil ? studioText("静音 30 分钟") : studioText("取消静音")) {
                    guard health.scope == scope else { return }
                    expanded = nil
                    member = nil
                    if alert.mutedUntil == nil { health.mute(alert, until: Date.now.addingTimeInterval(1800)) }
                    else { health.unmute(alert) }
                }
                .buttonStyle(.borderless)
                #if DESKTOP_GUI_REGRESSION
                .background { DesktopGUIRegression.probe(.dashboardMute) }
                #endif
            }
        }
        #if DESKTOP_GUI_REGRESSION
        .background { DesktopGUIRegression.probe(.dashboardActions, message: valid ? selected.name : nil) }
        #endif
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

    private func unavailable(_ kind: DesktopResourceKind) -> some View {
        let summary = summary(kind)
        return HStack(spacing: 9) {
            if let error = summary.error {
                DesktopResourceIdentityIcon(symbol: "exclamationmark.triangle", tint: palette.warning)
                VStack(alignment: .leading, spacing: 3) {
                    Text(kind == .pods ? "Pods" : studioText("集群节点")).fontWeight(.medium)
                    Text(error).font(.caption).foregroundStyle(palette.muted).lineLimit(3)
                        .textSelection(.enabled).help(error)
                        if let date = summary.lastSuccessAt { HealthLastSample(date: date) }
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

    private func inspectIncident(_ marker: TrendIncidentMarkers.Marker) {
        let alert = marker.alert
        guard health.scope == scope, trend == alert.resource.kind,
              health.incidents(for: alert.resource.kind).contains(where: {
                  $0.id == alert.id && $0.since == alert.since && $0.resource == alert.resource
              }) else { return }
        if marker.count > 1 {
            incidentSpan = marker.span
            return
        }
        inspect(alert, selecting: alert.resource)
    }

    private func incidents(in span: ClosedRange<Date>, kind: DesktopResourceKind) -> some View {
        let entries = health.incidents(for: kind).filter { span.contains($0.since) }
        return VStack(alignment: .leading, spacing: 9) {
            back(studioText("同一时段的异常")) { incidentSpan = nil }
            if entries.isEmpty {
                note("arrow.clockwise", studioText("资源状态已变化，请返回列表查看。"))
            } else {
                alertList(entries)
            }
        }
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
                            if let date = value.updatedAt { HealthLastSample(date: date) }
                        }
                        if health.settings.history {
                            HealthTrendChart(samples: samples(kind), hours: period,
                                             tint: isPod ? palette.network : palette.reference, gap: gap,
                                             incidents: health.incidents(for: kind), onSelect: inspectIncident)
                                #if DESKTOP_GUI_REGRESSION
                                .background { DesktopGUIRegression.probe(.dashboardChart) }
                                #endif
                            HealthCoverageLine(samples: samples(kind), hours: period, gap: gap, isPod: isPod)
                            DesktopLocalGuide(label: studioText("核对趋势覆盖"), lines: [
                                studioText("仅比较连续采样区间。中断时段状态未知，同节点的异常需要对照各自发生时间。")
                            ])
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
            #if DESKTOP_GUI_REGRESSION
            .background { DesktopGUIRegression.probe(.healthBack, message: title) }
            #endif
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
        case .muted: health.muted
        }
    }

    private var alertCenter: some View {
        let rows = entries(filter)
        let pending = filter == .active ? health.observing : []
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
                    #if DESKTOP_GUI_REGRESSION
                    .background {
                        if incidentSpan != nil && entry.id == entries.first?.id {
                            DesktopGUIRegression.probe(.trendGroupFirst, message: entry.id)
                        }
                    }
                    #endif
            }
        }
        .background(palette.surface, in: .rect(cornerRadius: 11))
        .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(palette.border).allowsHitTesting(false) }
    }

    private func alertRow(_ alert: HealthAlert) -> some View {
        let recovered = alert.recoveredAt != nil
        let muted = alert.mutedUntil != nil
        let color = recovered ? palette.positive : muted ? palette.muted : palette.color(for: alert.severity)
        let icon = if recovered { "checkmark.circle" }
            else if muted { "bell.slash" }
            else if alert.severity == .failure { "exclamationmark.octagon" }
            else { "exclamationmark.triangle" }
        return HStack(spacing: 4) {
            Button {
                inspect(alert, selecting: alert.resource)
            } label: {
                HStack(spacing: 8) {
                    DesktopResourceIdentityIcon(symbol: icon, tint: color)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            Text(alert.displayName).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            if alert.members.count > 1 { Text("×\(alert.members.count)").font(.caption).foregroundStyle(palette.muted) }
                        }
                        HStack(spacing: 5) {
                            Text(alert.reason).foregroundStyle(color).lineLimit(1)
                            Text("·")
                            Text(alert.resource.kind == .pods ? "Pod" : studioText("节点"))
                        }
                        .font(.caption).foregroundStyle(palette.muted)
                        if incidentSpan != nil {
                            HStack(spacing: 5) {
                                Text(studioText("首次发现"))
                                Text(alert.since, format: .dateTime.hour().minute().second()).monospacedDigit()
                                if recovered { Text(studioText("已恢复")) }
                                else if muted { Text(studioText("已静音")) }
                                else if !alert.firing { Text(studioText("观察中")) }
                            }
                            .font(.caption).foregroundStyle(palette.muted)
                        } else {
                            timeLabel(alert)
                        }
                    }
                    Spacer(minLength: 3)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(palette.muted)
                }
                .padding(.leading, 11).padding(.trailing, recovered ? 10 : 5)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(PanelPressStyle())
            .help(alert.resource.name + " · " + alert.reason)
            .accessibilityIdentifier("menuIssue-" + alert.resource.name)
            if !recovered {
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
                ForEach([15, 30, 60, 240], id: \.self) { minutes in
                    Button(minutes < 60 ? studioText("\(minutes) 分钟") : studioText("\(minutes / 60) 小时")) {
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
        let resource = member ?? alert.resource
        let valid = alert.members.contains(resource)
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
                            #if DESKTOP_GUI_REGRESSION
                            .background { DesktopGUIRegression.probe(.healthTarget, message: resource.uid) }
                            #endif
                        Text(scope.context.name + " · " + (node ? studioText("全集群") : scope.namespace))
                            .font(.caption).foregroundStyle(palette.muted).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                }
                .padding(12)
                Divider()
                fact(studioText("原因"), alert.reason)
                #if DESKTOP_GUI_REGRESSION
                .background { DesktopGUIRegression.probe(.incidentDetail, message: alert.id) }
                #endif
                if !recovered {
                    if resource == alert.resource {
                        if let node = alert.node { fact(studioText("所在节点"), node) }
                        if !node { fact(studioText("重启次数"), alert.restarts.formatted()) }
                    }
                    timeLabel(alert).padding(.horizontal, 12).padding(.vertical, 8)
                }
            }
            if !recovered {
                if alert.members.count > 1 || !valid { memberPicker(alert, resource: valid ? resource : nil) }
                if valid {
                    if let hint = firstCheck(alert, member: resource) {
                        Label(hint, systemImage: "lightbulb")
                            .font(.callout).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
                    }
                    resourceActions(resource, in: alert, compact: false)
                }
            }
            HealthAlertTimeline(alert: alert)
            if node && !recovered && pods.available {
                HealthNodePods(alert: alert, canOpen: openResource != nil, issues: health.issues,
                               observedUntil: min(pods.updatedAt ?? alert.since, nodes.updatedAt ?? alert.since)) {
                    show($0, in: alert)
                }
                    .id(alert.id)
            }
        }
    }

    private func memberPicker(_ alert: HealthAlert, resource: DesktopResourceReference?) -> some View {
        Picker(studioText("同组资源"), selection: Binding(get: { resource }, set: { member = $0 })) {
            if resource == nil {
                Text(studioText("资源已变化，请重新选择")).tag(nil as DesktopResourceReference?)
            }
            ForEach(alert.members, id: \.self) { Text($0.name).lineLimit(1).truncationMode(.middle).tag(Optional($0)) }
        }
        .pickerStyle(.menu)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func firstCheck(_ alert: HealthAlert, member: DesktopResourceReference) -> String? {
        if alert.isMemoryFailure(for: member) {
            return studioText("OOMKilled · 检查容器内存限制和上次退出记录。")
        }
        switch alert.triage {
        case .image: return studioText("查看拉取事件，核对镜像地址、标签和仓库权限。")
        case .scheduling: return studioText("查看 FailedScheduling 事件，检查资源余量、污点和亲和性。")
        case .crash, .restarts:
            if let name = alert.logContainer(for: member, previous: true),
               MenuHealthCheck.checks(for: alert, member: member).first == .previousLog {
                return studioText("先查看 \(name) 的上次日志，定位退出前的错误。")
            }
            return studioText("查看启动事件，检查容器配置和退出原因。")
        case .readiness: return studioText("结合容器日志和事件检查就绪探针与依赖服务。")
        case .network: return studioText("查看节点网络事件，检查网络插件和路由状态。")
        case .pressure: return studioText("检查节点压力条件和关联 Pod，确认受限的资源。")
        case .node: return studioText("检查节点就绪事件和当前命名空间内受影响的 Pod。")
        case nil: return nil
        }
    }

    @ViewBuilder private func resourceActions(_ resource: DesktopResourceReference, in alert: HealthAlert, compact: Bool) -> some View {
        if resource.kind == .nodes && !clusterEnabled {
            if !compact {
                Text(studioText("在 Beta 功能中开启「集群」即可进入节点工作台。"))
                    .font(.caption).foregroundStyle(palette.muted)
            }
        } else {
            let checks = MenuHealthCheck.checks(for: alert, member: resource).filter {
                switch $0 {
                case .events, .resource: openResource != nil
                case .currentLog, .previousLog: openLog != nil
                }
            }
            HStack(spacing: 6) {
                ForEach(checks.prefix(compact ? 2 : checks.count), id: \.self) { check in
                    let button = checkButton(check, resource: resource, alert: alert, compact: compact)
                    if check == checks.first { button.buttonStyle(.borderedProminent) }
                    else { button.buttonStyle(.bordered) }
                }
            }
            .lineLimit(1)
        }
    }

    private func checkButton(_ check: MenuHealthCheck, resource: DesktopResourceReference,
                             alert: HealthAlert, compact: Bool) -> some View {
        let previous = check == .previousLog
        let container = alert.logContainer(for: resource, previous: previous)
        let isLog = previous || check == .currentLog
        let help = isLog ? check.title + " · " + (container ?? resource.name) : check.title + " · " + resource.name
        return Button(check.title) {
            guard let current = currentAlert(for: resource, in: alert),
                  MenuHealthCheck.checks(for: current, member: resource).contains(check) else { return }
            if isLog {
                guard current.logContainer(for: resource, previous: previous) == container else { return }
                openLog?(.init(scope: scope, target: .init(kind: .pod, name: resource.name),
                               container: container ?? "", previous: previous, uid: resource.uid))
            } else {
                openResource?(.init(kind: resource.kind, selecting: resource, showEvents: check == .events), scope)
            }
        }
        .help(help).accessibilityHint(help)
        .accessibilityIdentifier("menuHealthCheck-" + check.rawValue)
        #if DESKTOP_GUI_REGRESSION
        .background {
            if compact && check != .resource {
                DesktopGUIRegression.probe(isLog ? .dashboardLogs : .dashboardEvents, message: check.rawValue)
            }
        }
        #endif
    }

    private func currentAlert(for resource: DesktopResourceReference, in alert: HealthAlert) -> HealthAlert? {
        guard scope == health.scope, resource.uid?.isEmpty == false,
              resource.kind == .nodes ? clusterEnabled : resource.namespace == scope.namespace,
              let current = health.issues.first(where: { $0.id == alert.id && $0.since == alert.since }),
              current.members.contains(resource) || current.relatedPods.contains(resource) else { return nil }
        return current
    }

    private func show(_ resource: DesktopResourceReference, in alert: HealthAlert) {
        guard currentAlert(for: resource, in: alert) != nil else { return }
        openResource?(.init(kind: resource.kind, selecting: resource), scope)
    }
}
