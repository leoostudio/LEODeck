import AppKit
import SwiftUI
import UserNotifications

struct MonitoringSettingsView: View {
    @ObservedObject var health: HealthMonitor
    @State private var page = Page.background
    @State private var clearAction: HistoryAction?
    @State private var trendHours = 1

    private enum Page: String, CaseIterable {
        case background, history, notifications, rules

        var label: String {
            switch self {
            case .background: studioText("后台监控")
            case .history: studioText("健康趋势")
            case .notifications: studioText("系统通知")
            case .rules: studioText("告警规则")
            }
        }
    }

    private enum HistoryAction {
        case clear, disable
    }

    var body: some View {
        VStack(spacing: 8) {
            Picker(studioText("监控与通知"), selection: $page) {
                ForEach(Page.allCases, id: \.self) { page in
                    Text(page.label).tag(page)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .accessibilityIdentifier("monitoringPages")
            #if DESKTOP_GUI_REGRESSION
            .background { DesktopGUIRegression.probe(.monitoringPages, message: page.rawValue) }
            #endif

            Form {
                switch page {
                case .background: background
                case .history: history
                case .notifications: MonitoringNotificationSettings(health: health, notifications: health.notifications)
                case .rules: rules
                }
            }
            .formStyle(.grouped)
            .toggleStyle(.switch)
            .id(page)
            .task(id: page) {
                if page == .notifications { await health.notifications.refreshAuthorization() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                guard page == .notifications, !health.notifications.requesting else { return }
                Task { await health.notifications.refreshAuthorization() }
            }
        }
        .confirmationDialog(studioText("清除本地监控历史？"), isPresented: Binding(
            get: { clearAction != nil }, set: { if !$0 { clearAction = nil } }
        ), titleVisibility: .visible, presenting: clearAction) { action in
            Button(action == .disable ? studioText("关闭并清除记录") : studioText("清除记录"), role: .destructive) {
                if action == .disable { health.settings.history = false }
                else { health.clearHistory() }
            }
            Button(studioText("取消"), role: .cancel) {}
        } message: { _ in
            Text(studioText("将删除本地健康趋势和已恢复的告警记录。"))
        }
    }

    private var background: some View {
        Group {
            Section {
                Toggle(studioText("启用后台健康监控"), isOn: $health.settings.background)
                DesktopLocalGuide(label: studioText("查看监控状态"), lines: [
                    health.settings.background ? studioText("观察中 \(health.observing.count) · 静音 \(health.muted.count)")
                        : studioText("后台监控已关闭。按需查看无法保证连续采样。"),
                    "Pods · " + (health.pods.lastSuccessAt?.formatted() ?? "—"),
                    "Nodes · " + (health.nodes.lastSuccessAt?.formatted() ?? "—")
                ])
                    .accessibilityIdentifier("monitoringBackground")
                if let scope = health.scope {
                    LabeledContent(studioText("当前目标")) {
                        Text(verbatim: scope.context.name + " · " + scope.namespace)
                            .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    }
                } else {
                    LabeledContent(studioText("当前目标"), value: studioText("未连接"))
                }
                if health.settings.background {
                    Picker(studioText("监控模式"), selection: $health.settings.economy) {
                        Text(studioText("标准监控")).tag(false)
                        Text(studioText("节能监控")).tag(true)
                    }
                    .accessibilityIdentifier("monitoringMode")
                }
            } header: {
                Text(studioText("监控范围"))
            } footer: {
                Text(modeHint)
            }
            Section(studioText("菜单栏")) {
                Toggle(studioText("显示未静音的告警数量"), isOn: $health.settings.showBadge)
                    .disabled(!health.settings.background)
                Toggle(studioText("显示面板监控状态"), isOn: $health.settings.showStatus)
            }
            if health.scope != nil {
                Section {
                    status("Pods", summary: health.pods)
                    status(studioText("集群节点"), summary: health.nodes)
                } header: {
                    Text(studioText("监控状态"))
                } footer: {
                    Text(studioText("电脑休眠、网络中断或应用退出期间，监控可能出现空档。"))
                }
            }
        }
    }

    private var modeHint: String {
        if !health.settings.background {
            return studioText("仅在打开看板或告警中心时更新数据。关闭后台监控会暂停系统通知。")
        }
        if health.settings.economy {
            return studioText("每 2 分钟轮询一次当前目标，告警可能延迟。")
        }
        return studioText("使用 Watch 跟踪 Pod 和节点变化，无法监听时改为轮询。切换菜单栏环境后跟随新目标。")
    }

    private func status(_ title: String, summary: HealthSummary) -> some View {
        LabeledContent(title) {
            if let error = summary.error {
                Text(verbatim: error).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle).help(error)
            } else if let updated = summary.updatedAt, summary.available {
                VStack(alignment: .trailing) {
                    Text(studioText("\(summary.ready) / \(summary.total) 就绪")).monospacedDigit()
                    Text(updated, style: .time).font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text(health.settings.background ? studioText("等待更新") : studioText("按需查看"))
            }
        }
    }

    private var history: some View {
        Group {
            Section {
                Toggle(studioText("保存本地健康趋势"), isOn: Binding(
                    get: { health.settings.history },
                    set: { if $0 { health.settings.history = true } else { clearAction = .disable } }
                ))
                    .accessibilityIdentifier("monitoringHistory")
                if health.settings.history {
                    Picker(studioText("保留时间"), selection: $health.settings.retentionHours) {
                        Text(studioText("1 小时")).tag(1)
                        Text(studioText("24 小时")).tag(24)
                    }
                }
            } footer: {
                Text(studioText("趋势只记录汇总数据。恢复记录包含资源名称、UID、原因和时间，不保存日志或原始配置。"))
            }
            if health.settings.history {
                Section {
                    HealthTrendChart(samples: health.podHistory, hours: min(trendHours, health.settings.retentionHours),
                                     tint: .green, gap: health.settings.sampleGap, incidents: health.incidents(for: .pods))
                        .padding(.vertical, 6)
                    HealthCoverageLine(samples: health.podHistory, hours: min(trendHours, health.settings.retentionHours),
                                       gap: health.settings.sampleGap)
                } header: {
                    HStack {
                        Text(studioText("Pod 就绪数量"))
                        Spacer()
                        if health.settings.retentionHours == 24 {
                            Picker(studioText("趋势范围"), selection: $trendHours) {
                                Text(studioText("近 1 小时")).tag(1)
                                Text(studioText("近 24 小时")).tag(24)
                            }
                            .labelsHidden()
                            .controlSize(.small)
                        }
                    }
                }
            }
            Section {
                LabeledContent(studioText("本地历史")) {
                    Button(studioText("清除历史记录…")) { clearAction = .clear }
                        .accessibilityIdentifier("clearMonitoringHistory")
                }
            }
        }
    }

    private var rules: some View {
        Group {
            Section {
                threshold(studioText("Pod 反复崩溃"), \.crashSeconds)
                threshold(studioText("镜像拉取失败"), \.imageSeconds)
                threshold(studioText("Pod 无法调度"), \.schedulingSeconds)
                threshold(studioText("Pod 持续未就绪"), \.unreadySeconds)
                Picker(studioText("频繁重启"), selection: $health.settings.restartCount) {
                    ForEach([2, 3, 5, 10], id: \.self) { count in
                        Text(studioText("\(count) 次 / 10 分钟")).tag(count)
                    }
                }
                threshold(studioText("节点未就绪"), \.nodeSeconds)
                threshold(studioText("节点资源压力"), \.pressureSeconds)
            } header: {
                HStack {
                    Text(studioText("触发条件"))
                    Spacer()
                    Button(studioText("恢复默认值"), action: resetRules).buttonStyle(.link)
                        .accessibilityIdentifier("resetMonitoringRules")
                }
            } footer: {
                Text(studioText("发现异常时更新健康看板，达到阈值后才进入告警中心。"))
            }
        }
    }

    private func threshold(_ title: String, _ key: WritableKeyPath<HealthSettings, Int>) -> some View {
        Picker(title, selection: $health.settings[dynamicMember: key]) {
            ForEach([30, 60, 120, 180, 300, 600, 900], id: \.self) { seconds in
                Text(studioText("\(seconds) 秒")).tag(seconds)
            }
        }
    }

    private func resetRules() {
        var next = health.settings
        let defaults = HealthSettings()
        for key in [\HealthSettings.crashSeconds, \.imageSeconds, \.schedulingSeconds, \.unreadySeconds,
                    \.restartCount, \.nodeSeconds, \.pressureSeconds] {
            next[keyPath: key] = defaults[keyPath: key]
        }
        health.settings = next
    }
}

private struct MonitoringNotificationSettings: View {
    @ObservedObject var health: HealthMonitor
    @ObservedObject var notifications: HealthNotifications

    var body: some View {
        Group {
            Section {
                Toggle(studioText("发送 macOS 通知"), isOn: Binding(get: { health.settings.notify }, set: setEnabled))
                    .disabled(notifications.requesting)
                    .accessibilityIdentifier("monitoringNotifications")
                if !health.settings.background {
                    Text(studioText("后台监控已关闭，告警通知已暂停。")).foregroundStyle(.secondary)
                }
                if notifications.authorization == .denied {
                    DesktopLocalGuide(label: studioText("查看监控状态"), lines: [
                        studioText("系统通知未授权。另查后台监控、触发阈值、静音和应用内通知开关。")
                    ])
                    Label(studioText("通知权限已关闭。请在「系统设置 → 通知 → LEO Deck」中允许通知。"),
                          systemImage: "exclamationmark.triangle")
                }
                if let issue = notifications.issue {
                    Text(verbatim: issue).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            Section(studioText("通知类型")) {
                Toggle(studioText("严重故障"), isOn: $health.settings.critical)
                Toggle(studioText("一般警告"), isOn: $health.settings.warning)
                Toggle(studioText("故障恢复"), isOn: $health.settings.recovery)
                Toggle(studioText("监控连接中断"), isOn: $health.settings.disconnected)
            }
            .disabled(!health.settings.notify)
            Section {
                Picker(studioText("重复提醒"), selection: $health.settings.repeatMinutes) {
                    Text(studioText("不重复")).tag(0)
                    Text(studioText("每 30 分钟")).tag(30)
                    Text(studioText("每 1 小时")).tag(60)
                }
                Picker(studioText("通知预览"), selection: $health.settings.hideDetails) {
                    Text(studioText("隐藏详情")).tag(true)
                    Text(studioText("显示资源名称")).tag(false)
                }
                HStack {
                    if notifications.testSent { Text(studioText("已提交测试通知")).foregroundStyle(.secondary) }
                    Spacer()
                    Button(studioText("发送测试通知")) {
                        Task { await notifications.sendTest(hideDetails: health.settings.hideDetails) }
                    }
                    .disabled(notifications.requesting)
                    .accessibilityIdentifier("testMonitoringNotification")
                }
            } header: {
                Text(studioText("通知偏好"))
            } footer: {
                Text(studioText("显示详情时，环境和资源名称可能出现在锁定屏幕上。测试通知仅使用示例数据。"))
            }
        }
    }

    private func setEnabled(_ enabled: Bool) {
        if enabled {
            Task { if await notifications.authorize() { health.settings.notify = true } }
        } else {
            health.settings.notify = false
        }
    }
}
