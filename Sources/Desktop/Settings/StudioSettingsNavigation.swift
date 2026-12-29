import AppKit
import SwiftUI

enum StudioSettingsSection: String, CaseIterable, Identifiable {
    case general, workbench, tools, environment, monitoring, refresh, aws, terminal, aiAssistant, beta

    var id: Self { self }

    var title: String {
        switch self {
        case .general: studioText("通用")
        case .workbench: studioText("工作台")
        case .tools: studioText("集群连接")
        case .environment: studioText("环境")
        case .monitoring: studioText("监控与通知")
        case .refresh: studioText("刷新策略")
        case .aws: studioText("AWS 认证")
        case .aiAssistant: studioText("AI 助手")
        case .terminal: studioText("终端")
        case .beta: studioText("Beta 功能")
        }
    }

    var icon: String {
        switch self {
        case .general: "gearshape"
        case .workbench: "macwindow"
        case .tools: "point.3.connected.trianglepath.dotted"
        case .environment: "square.stack.3d.up"
        case .monitoring: "waveform.path.ecg"
        case .refresh: "arrow.clockwise"
        case .aws: "key"
        case .aiAssistant: "sparkles"
        case .terminal: "terminal"
        case .beta: "flask"
        }
    }

    var summary: String {
        switch self {
        case .general: studioText("管理界面语言、外观和应用更新。")
        case .workbench: studioText("设置菜单栏、固定操作、查找快捷键和 Pod 日志。")
        case .tools: studioText("指定 kubectl 和 kubeconfig，管理工作台的集群配置来源。")
        case .environment: studioText("按 Context 管理工作台的默认 Namespace、标识和操作权限。")
        case .monitoring: studioText("跟踪菜单栏所选环境的 Pod 和集群节点，管理趋势与告警。")
        case .refresh: studioText("控制后台请求的频率和 Watch 中断后的重连等待。")
        case .aws: studioText("管理 AWS CLI、默认 Profile 和各 Context 的凭据。")
        case .terminal: studioText("选择外部终端，并设置 zsh 自动加载 Kubernetes 环境。")
        case .aiAssistant: studioText("为辅助诊断选择已安装的 CLI 或模型 API。")
        case .beta: studioText("按需启用新增的工作台功能。")
        }
    }
}

enum StudioSettingsGroup: String, CaseIterable, Identifiable {
    case app, kubernetes, integrations, experiments

    var id: Self { self }

    var title: String {
        switch self {
        case .app: studioText("应用设置")
        case .kubernetes: "Kubernetes"
        case .integrations: studioText("集成")
        case .experiments: studioText("实验")
        }
    }

    var sections: [StudioSettingsSection] {
        switch self {
        case .app: [.general, .workbench]
        case .kubernetes: [.tools, .environment, .monitoring, .refresh]
        case .integrations: [.aws, .terminal, .aiAssistant]
        case .experiments: [.beta]
        }
    }
}

enum ConnectionFocus: Hashable {
    case kubectl, addFile, trust(String)
}

@MainActor
final class StudioSettingsNavigation: ObservableObject {
    struct GroupRoute: Equatable {
        let id = UUID()
        weak var workspace: DesktopWorkspace?
        var create: Bool

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    }

    enum Destination: Equatable {
        case section(StudioSettingsSection, focus: ConnectionFocus? = nil)
        case environment(DesktopContextKey?, groups: GroupRoute? = nil)
        case aws(String)
        case menuBarFields
        case close
    }

    @Published private(set) var section: StudioSettingsSection = .general
    @Published var connectionFocus: ConnectionFocus?
    @Published var menuBarFocusRequest: UUID?
    @Published private(set) var environmentSelection: DesktopContextKey?
    @Published var groupRoute: GroupRoute?
    var useNamespaceGroup: ((DesktopContextKey, UUID, DesktopWorkspace?) -> Void)?
    @Published var awsContextName: String?
    @Published var pendingDeparture: Destination?
    var closeWindow: () -> Void = {}
    private var editedSections: Set<StudioSettingsSection> = []

    func updateDraftStatus(_ changed: Bool, in section: StudioSettingsSection) {
        if changed { editedSections.insert(section) } else { editedSections.remove(section) }
    }

    func resolveEnvironmentSelection(_ scope: DesktopContextKey) {
        if environmentSelection != scope { environmentSelection = scope }
    }

    func request(_ destination: Destination) {
        switch destination {
        case .section(let target, _) where target == section:
            proceed(to: destination)
        case .environment(let scope, let route) where section == .environment && scope == environmentSelection:
            if let route { groupRoute = route }
        default:
            if editedSections.contains(section) { pendingDeparture = destination }
            else { proceed(to: destination) }
        }
    }

    func confirmDeparture(to destination: Destination) {
        pendingDeparture = nil
        updateDraftStatus(false, in: section)
        proceed(to: destination)
    }

    func canClose() -> Bool {
        guard editedSections.contains(section) else { return true }
        request(.close)
        return false
    }

    private func proceed(to destination: Destination) {
        switch destination {
        case .section(let target, let focus):
            section = target
            connectionFocus = focus
        case .environment(let scope, let route):
            groupRoute = route
            environmentSelection = scope
            section = .environment
        case .aws(let name):
            awsContextName = name
            section = .aws
        case .menuBarFields:
            section = .workbench
            menuBarFocusRequest = UUID()
        case .close:
            closeWindow()
        }
    }
}

@MainActor
final class StudioSettingsWindowController: NSWindowController, NSWindowDelegate {
    let navigation = StudioSettingsNavigation()

    init(model: WorkbenchModel, updates: StudioUpdateController, betaPreferences: DesktopBetaPreferences,
         projects: ProjectWindows? = nil,
         chooseFile: @escaping (@escaping (URL) -> Void) -> Void,
         chooseKubeconfigFiles: @escaping (@escaping ([URL]) -> Void) -> Void,
         editQuickActions: @escaping () -> Void) {
        let size = NSSize(width: 944, height: 790)
        let minimum = NSSize(width: 640, height: 470)
        let frameName = "LEOStudioGroupedSettingsWindow"
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        super.init(window: window)
        navigation.closeWindow = { [weak window] in window?.close() }
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.titlebarAppearsTransparent = true
        let host = NSHostingController(rootView: StudioSettingsView(
            model: model, navigation: navigation, updates: updates, betaPreferences: betaPreferences,
            projects: projects,
            chooseFile: chooseFile, chooseKubeconfigFiles: chooseKubeconfigFiles, editQuickActions: editQuickActions
        ).frame(minWidth: minimum.width, minHeight: minimum.height).studioLocalized())
        host.sizingOptions = [.minSize]
        window.contentViewController = host
        window.contentMinSize = minimum
        if !window.setFrameUsingName(frameName) {
            window.setContentSize(size)
            window.center()
        }
        window.setFrameAutosaveName(frameName)
        updateLocalizedLabels()
    }

    required init?(coder: NSCoder) { nil }

    func updateLocalizedLabels() { window?.title = studioText("设置") }

    func windowShouldClose(_ sender: NSWindow) -> Bool { navigation.canClose() }

    func windowWillClose(_ notification: Notification) {
        navigation.groupRoute = nil
        navigation.connectionFocus = nil
        navigation.menuBarFocusRequest = nil
    }
}
