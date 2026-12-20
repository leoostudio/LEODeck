import AppKit
import SwiftUI

struct DesktopSessionSheets: ViewModifier {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    var expanded = false

    func body(content: Content) -> some View {
        @Bindable var dialogs = workspace.dialogs
        content
            .sheet(item: presented($dialogs.maintenanceRequest)) { request in
                DesktopMaintenanceSheet(request: request, workspace: workspace, workbench: workbench)
            }
            .sheet(item: presented($dialogs.containerRequest)) { request in
                DesktopContainerSheet(request: request, workspace: workspace, workbench: workbench)
            }
    }

    private func presented<Request>(_ request: Binding<Request?>) -> Binding<Request?> {
        Binding(get: { workspace.panes.sessionPaneExpanded == expanded ? request.wrappedValue : nil },
                set: { value in
                    if workspace.panes.sessionPaneExpanded == expanded { request.wrappedValue = value }
                })
    }
}

private struct DesktopSessionTargetChoice: Identifiable {
    let id = UUID()
    let launch: DesktopSessionLaunch
    let connection: DesktopConnection
    let namespace: DesktopNamespace
}

private struct DesktopSessionTargetPicker: View {
    let choice: DesktopSessionTargetChoice
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let choose: (DesktopSessionLaunch, DesktopResourceRow) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var kind = DesktopResourceKind.pods
    @State private var rows: [DesktopResourceRow] = []
    @State private var search = ""
    @State private var loading = true
    @State private var attempt = 0
    @State private var error: String?
    @State private var logTarget: DesktopResourceRow?
    @State private var logContainer = ""
    @State private var previousLog = false

    private var choosesLog: Bool {
        if case .logs = choice.launch { return true }
        return false
    }

    private var scopeIssue: String? {
        if choice.launch.requiresWritableContext, workbench.isReadOnly(choice.connection) {
            return ConfigurationFailure.readOnly.localizedDescription
        }
        guard workspace.namespace == choice.namespace, workspace.matches(choice.connection, workbench: workbench) else {
            return ResourceMutationFailure.changedScope.localizedDescription
        }
        return nil
    }

    private var matchingRows: [DesktopResourceRow] {
        let query = search.trimmed
        return query.isEmpty ? rows : rows.filter { matchesFilter($0, query: query) }
    }

    private var visibleLogTarget: DesktopResourceRow? {
        guard let logTarget, matchesFilter(logTarget, query: search.trimmed) else { return nil }
        return logTarget
    }

    private func matchesFilter(_ row: DesktopResourceRow, query: String) -> Bool {
        query.isEmpty || row.name.localizedStandardContains(query) || row.namespace.localizedStandardContains(query)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(choice.launch.title).font(.headline)
            LabeledContent("Context", value: choice.connection.context.name)
            LabeledContent("Namespace", value: choice.namespace.title)
            if choice.launch.kinds.count > 1 {
                Picker(studioText("资源类型"), selection: $kind) {
                    ForEach(choice.launch.kinds) { item in Text(item.title).tag(item) }
                }
                .accessibilityIdentifier("desktopSessionTargetKind")
            }
            TextField(studioText("筛选名称"), text: $search)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("desktopSessionTargetSearch")
            Group {
                if let problem = scopeIssue ?? error {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(problem, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange).textSelection(.enabled)
                        if scopeIssue == nil {
                            Button(studioText("重试")) { attempt += 1 }
                        }
                    }
                } else if loading {
                    ProgressView().controlSize(.small)
                } else if matchingRows.isEmpty {
                    ContentUnavailableView(studioText("没有可选资源"), systemImage: "magnifyingglass")
                } else {
                    List(matchingRows) { row in
                        Button {
                            if choosesLog { selectLogTarget(row) }
                            else {
                                choose(choice.launch, row)
                                dismiss()
                            }
                        } label: {
                            HStack {
                                if choosesLog {
                                    Image(systemName: logTarget?.id == row.id ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(logTarget?.id == row.id ? Color.accentColor : .secondary)
                                        .accessibilityHidden(true)
                                }
                                Text(row.name)
                                Spacer()
                                Text(row.namespace).foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(logTarget?.id == row.id ? .isSelected : [])
                    }
                    .listStyle(.bordered)
                    .accessibilityIdentifier("desktopSessionTargets")
                }
            }
            .frame(maxWidth: .infinity, minHeight: 210)
            if choosesLog, let pod = visibleLogTarget?.pod {
                HStack {
                    Picker(studioText("容器"), selection: $logContainer) {
                        if !previousLog, pod.containers.count > 1 { Text(studioText("所有容器")).tag("") }
                        ForEach(pod.containers, id: \.name) { Text($0.name).tag($0.name) }
                    }
                    .accessibilityIdentifier("desktopLogTargetContainer")
                    Picker(studioText("实例"), selection: $previousLog) {
                        Text(studioText("当前")).tag(false)
                        Text(studioText("上次")).tag(true)
                    }
                    .accessibilityIdentifier("desktopLogTargetInstance")
                    .onChange(of: previousLog) {
                        if previousLog && logContainer.isEmpty { logContainer = pod.defaultContainer ?? pod.containers.first?.name ?? "" }
                    }
                }
                .disabled(scopeIssue != nil)
            }
            HStack {
                Spacer()
                Button(studioText("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                if choosesLog {
                    Button(studioText("打开日志会话")) {
                        guard let logTarget = visibleLogTarget, scopeIssue == nil else { return }
                        choose(.logs(container: logContainer, previous: previousLog), logTarget)
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(visibleLogTarget == nil || loading || error != nil || scopeIssue != nil)
                    .accessibilityIdentifier("desktopLogTargetConfirm")
                }
            }
        }
        .padding(20).frame(width: 500)
        .task(id: kind.rawValue + ":" + String(attempt)) { await load(kind) }
    }

    private func load(_ kind: DesktopResourceKind) async {
        loading = true
        error = nil
        rows = []
        logTarget = nil
        defer { if !Task.isCancelled { loading = false } }
        guard scopeIssue == nil else { return }
        do {
            let resources = try await DesktopResourceReader.list(kind, in: choice.connection, namespace: choice.namespace)
            try Task.checkCancellation()
            guard scopeIssue == nil else { return }
            rows = resources.filter(choice.launch.supports).sorted { ($0.namespace, $0.name) < ($1.namespace, $1.name) }
            if choosesLog, let preferred = workspace.selectedSessionTarget(for: choice.launch),
               let row = rows.first(where: { $0.reference == preferred.reference }) { selectLogTarget(row) }
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    private func selectLogTarget(_ row: DesktopResourceRow) {
        guard logTarget?.reference != row.reference, let pod = row.pod else { return }
        logTarget = row
        logContainer = pod.defaultContainer ?? pod.containers.first?.name ?? ""
        previousLog = false
    }
}

struct DesktopSessionPane: View {
    private enum TabTitles { case full, compact, selected }

    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    @ObservedObject var maintenance: MaintenanceSessions
    let openAISettings: () -> Void
    var expandedPane = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.pixelLength) private var pixelLength
    @State private var dividerOrigin: CGFloat?
    @State private var choosingTarget: DesktopSessionTargetChoice?
    @State private var pendingTarget: (DesktopSessionTargetChoice, DesktopSessionLaunch, DesktopResourceRow)?
    @State private var launchError: String?

    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var selectedTint: Color { workspace.environmentColor(in: workbench)?.foreground ?? palette.reference }
    private var showsAssistantTab: Bool { workspace.showsAssistantTab }
    private var selectedTabID: String {
        showsAssistantTab && workspace.panes.assistantTabSelected ? "aiAssistant" : workspace.sessionTab.rawValue
    }

    var body: some View {
        if workspace.panes.sessionPaneExpanded == expandedPane && !workspace.showsAssistantSidebar {
            if expandedPane {
                content.modifier(DesktopSessionSheets(workspace: workspace, workbench: workbench, expanded: true))
            } else {
                content
            }
        }
    }

    private var content: some View {
        GeometryReader { geometry in
            let width = max(0, geometry.size.width)
            let sideBySide = workspace.isAssistantOpen && !showsAssistantTab
            let sessionWidth = sideBySide ? workspace.panes.logPaneWidth(width) : width
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    sessionBar(sideBySide: sideBySide).frame(width: sessionWidth)
                    if sideBySide { assistantBar }
                }
                ZStack(alignment: .leading) {
                    // Keep the log view mounted when switching tabs so its selection and scroll position survive.
                    sessionContent
                        .frame(width: sessionWidth)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .opacity(workspace.isSessionContentVisible ? 1 : 0)
                        .disabled(!workspace.isSessionContentVisible)
                        .allowsHitTesting(workspace.isSessionContentVisible)
                        .accessibilityHidden(!workspace.isSessionContentVisible)
                    if workspace.isAssistantOpen && !workspace.showsAssistantSidebar {
                        DesktopAIAssistantPane(assistant: workspace.aiAssistant, workspace: workspace, workbench: workbench,
                                               openSettings: openAISettings)
                            .frame(width: sideBySide ? width - sessionWidth : width)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                            .opacity(workspace.isAssistantVisible ? 1 : 0)
                            .disabled(!workspace.isAssistantVisible)
                            .allowsHitTesting(workspace.isAssistantVisible)
                            .accessibilityHidden(!workspace.isAssistantVisible)
                    }
                }
            }
            .overlay(alignment: .leading) {
                if sideBySide {
                    Rectangle()
                        .fill(contrast == .increased ? palette.muted : palette.border)
                        .frame(width: pixelLength)
                        .frame(width: 10)
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                            .onChanged { value in
                                if dividerOrigin == nil { dividerOrigin = sessionWidth }
                                workspace.panes.resizeAssistant(width: width, logs: (dividerOrigin ?? sessionWidth) + value.translation.width)
                            }
                            .onEnded { _ in dividerOrigin = nil })
                        .onTapGesture(count: 2) { workspace.panes.assistantShare = 0.52 }
                        .accessibilityElement()
                        .accessibilityLabel(studioText("调整助手宽度"))
                        .accessibilityValue(Text(verbatim: "\(Int(width - sessionWidth)) pt"))
                        .accessibilityAdjustableAction { direction in
                            workspace.panes.resizeAssistant(width: width, logs: sessionWidth + (direction == .increment ? -24 : 24))
                        }
                        .offset(x: sessionWidth - 5)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: workspace.sessionTab) { launchError = nil }
        .onChange(of: workspace.connection) { launchError = nil }
        .onChange(of: workspace.namespace) { launchError = nil }
        .sheet(item: $choosingTarget, onDismiss: presentChosenTarget) { choice in
            DesktopSessionTargetPicker(choice: choice, workspace: workspace, workbench: workbench) { launch, row in
                pendingTarget = (choice, launch, row)
            }
        }
    }

    private var sessionContent: some View {
        VStack(spacing: 0) {
            switch workspace.sessionTab {
            case .terminal:
                DesktopContainerPane(workspace: workspace, launchError: launchError) { start(.container($0)) }
            case .localTerminal:
                DesktopLocalTerminalPane(workspace: workspace)
            case .logs:
                DesktopLogPane(workspace: workspace, assistant: workspace.aiAssistant,
                               colorMode: Binding(get: { workbench.podLogColor }, set: workbench.setPodLogColor),
                               launchIssue: workspace.sessionLaunchIssue(requiresWritableContext: false), launchError: launchError,
                               open: { start(.logs(), alwaysChooseTarget: true) })
            case .forwards:
                DesktopForwardToolbar(workspace: workspace, workbench: workbench, launchError: launchError) { start(.forward) }
                DesktopForwardSessionList(workspace: workspace, maintenance: maintenance)
            case .activity:
                MaintenanceActivity(maintenance: maintenance, findRequest: workspace.activityFindRequest,
                                    requestedDetail: workspace.activityDetailRequest,
                                    searchFocusChanged: { workspace.activitySearchFocused = $0 })
            }
        }
    }

    private var focusButton: some View {
        let title = workspace.panes.assistantFocused ? studioText("恢复并排") : studioText("专注对话")
        let toggle = {
            workspace.panes.assistantTabSelected = true
            workspace.panes.assistantFocused.toggle()
        }
        return Button(action: toggle) {
            Label {
                Text(title)
            } icon: {
                if workspace.panes.assistantFocused {
                    Image(systemName: "rectangle.split.2x1")
                } else {
                    Image(.consoleFocus)
                }
            }
            .labelStyle(.iconOnly)
        }
        .accessibilityIdentifier("desktopAssistantFocus")
        .help(title)
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.aiFocus, action: toggle))
        #endif
    }

    private var assistantBar: some View {
        HStack(spacing: 2) {
            Label(studioText("AI 助手"), systemImage: "sparkles").foregroundStyle(selectedTint)
                .font(.headline)
            Spacer(minLength: 0)
            focusButton
            Button(action: workspace.hideAssistant) {
                Label(studioText("收起 AI 助手"), systemImage: "xmark").labelStyle(.iconOnly)
            }
            .help(studioText("收起 AI 助手"))
            .accessibilityIdentifier("desktopAssistantCollapse")
        }
        .buttonStyle(DesktopSessionBarButtonStyle())
        .font(.body)
        .foregroundStyle(palette.muted)
        .padding(.leading, 12).padding(.trailing, 10)
        .frame(height: DesktopSessionBarButtonStyle.controlSize + 10)
        .background(palette.surface)
        .overlay(alignment: .bottom) { barSeparator }
    }

    private func sessionBar(sideBySide: Bool) -> some View {
        HStack(spacing: 8) {
            ViewThatFits(in: .horizontal) {
                sessionTabs(.full).fixedSize(horizontal: true, vertical: false)
                sessionTabs(.compact).fixedSize(horizontal: true, vertical: false)
                sessionTabs(.selected).fixedSize(horizontal: true, vertical: false)
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        sessionTabs(.selected).fixedSize(horizontal: true, vertical: false)
                    }
                    .frame(height: DesktopSessionBarButtonStyle.tabHeight)
                    .onChange(of: selectedTabID, initial: true) { _, tab in
                        proxy.scrollTo(tab)
                    }
                }
            }
            Spacer(minLength: 0)
            sessionBarActions
        }
        .padding(.horizontal, 10)
        .padding(.vertical, sideBySide ? 5 : 3)
        .background {
            ZStack {
                if reduceTransparency {
                    palette.surface
                } else {
                    Rectangle().fill(.regularMaterial)
                }
                LinearGradient(colors: [palette.well.opacity(0.68), palette.surface.opacity(0.28)],
                               startPoint: .top, endPoint: .bottom)
            }
            .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) { barSeparator }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopSessionBar")
    }

    private var barSeparator: some View {
        Rectangle()
            .fill(contrast == .increased ? palette.muted : palette.border)
            .frame(height: pixelLength)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var sessionBarActions: some View {
        HStack(spacing: 2) {
            if workspace.isAssistantOpen && workspace.panes.assistantFocused && !workspace.panes.compactSessionLayout
                && !workspace.logs.isEmpty { focusButton }
            let expandTitle = expandedPane ? studioText("还原控制台") : studioText("最大化控制台")
            Button {
                if !expandedPane && workspace.isSessionContentVisible {
                    // This button belongs to the log toolbar in the split layout.
                    workspace.panes.sessionsVisible = true
                    workspace.panes.assistantTabSelected = false
                }
                workspace.panes.sessionPaneExpanded.toggle()
            } label: {
                Label(expandTitle, systemImage: expandedPane ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .labelStyle(.iconOnly)
            }
            .help(expandTitle)
            .accessibilityIdentifier("desktopSessionExpand")
            #if DESKTOP_GUI_REGRESSION
            .background(DesktopGUIRegression.probe(.aiConsoleExpand))
            #endif
            Button(action: workspace.hideSessions) {
                Label(studioText("收起控制台"), systemImage: "chevron.down").labelStyle(.iconOnly)
            }
            .help(studioText("收起控制台"))
            .accessibilityIdentifier("desktopSessionCollapse")
        }
        .font(.body)
        .foregroundStyle(palette.muted)
        .buttonStyle(DesktopSessionBarButtonStyle())
        .fixedSize()
    }

    private func sessionTabs(_ titles: TabTitles) -> some View {
        let failedCount = maintenance.failedForwards.count
        let failedRecords = maintenance.records.count(where: \.failed)
        return HStack(spacing: 2) {
            ForEach(DesktopSessionTab.allCases) { tab in
                let selected = workspace.sessionTab == tab && !(showsAssistantTab && workspace.panes.assistantTabSelected)
                let showsTitle = titles != .selected || selected
                let hasFailureBadge = tab == .activity && failedRecords > 0
                HStack(spacing: 0) {
                    Button { workspace.showSessions(tab) } label: {
                        HStack(spacing: 4) {
                            Image(tab.icon).resizable().frame(width: 13, height: 13)
                                .accessibilityLabel(tab.title)
                                .accessibilityHidden(showsTitle)
                            if showsTitle {
                                Text(titles == .full ? tab.displayTitle : tab.compactTitle)
                                    .accessibilityLabel(tab.title)
                            }
                            if tab == .logs, let log = workspace.logs.first(where: { $0.id == workspace.activeLog }) {
                                DesktopLogConnectionMark(session: log, compact: true)
                            }
                            if tab == .terminal,
                               let terminal = workspace.containerSessions.first(where: { $0.id == workspace.activeContainerSession }) {
                                DesktopTerminalTabMark(session: terminal, status: { $0.presentationStatus })
                            }
                            if tab == .localTerminal, let terminal = workspace.localTerminal {
                                DesktopTerminalTabMark(session: terminal, status: { $0.scopeWarning ?? $0.presentationStatus })
                            }
                            if tab == .forwards {
                                if maintenance.activeCount > 0 {
                                    DesktopSessionStatusMark(title: studioText("活动转发（\(maintenance.activeCount)）"),
                                                             tint: palette.reference, count: maintenance.activeCount, compact: true)
                                }
                                if failedCount > 0 { DesktopForwardFailureMark(count: failedCount) }
                            }
                        }
                        .foregroundStyle(selected ? selectedTint : palette.muted)
                        .font(.system(size: 11, weight: selected ? .medium : .regular))
                        .lineLimit(1)
                        .padding(.horizontal, titles == .full ? 7 : 5)
                    }
                    .buttonStyle(DesktopSessionBarButtonStyle.tab(selected: selected))
                    .help(tab.title)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("desktopSessionTab.\(tab.identifierSuffix)")
                    if hasFailureBadge { activityFailureBadge(count: failedRecords) }
                }
                .background { if selected { tabSelection } }
                .id(tab.rawValue)
            }
            if showsAssistantTab {
                let selected = workspace.panes.assistantTabSelected
                Button(action: workspace.selectAssistantTab) {
                    HStack(spacing: 4) {
                        Image(systemName: "sparkles").font(.system(size: 13, weight: .regular))
                        if titles != .selected || selected {
                            Text(titles == .full ? studioText("AI 助手") : "AI")
                        }
                    }
                    .foregroundStyle(selected ? selectedTint : palette.muted)
                    .font(.system(size: 11, weight: selected ? .medium : .regular))
                    .lineLimit(1)
                    .padding(.horizontal, titles == .full ? 7 : 5)
                }
                .buttonStyle(DesktopSessionBarButtonStyle.tab(selected: selected))
                .background { if selected { tabSelection } }
                .accessibilityLabel(studioText("AI 助手"))
                .help(studioText("AI 助手"))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("desktopSessionTab.aiAssistant")
                .id("aiAssistant")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(studioText("控制台"))
    }

    // Include the independently clickable failure count inside the selected tab.
    private var tabSelection: some View {
        let shape = RoundedRectangle(cornerRadius: 7)
        return shape.fill(selectedTint.opacity(scheme == .dark ? 0.20 : 0.11))
            .overlay {
                if contrast == .increased { shape.strokeBorder(selectedTint) }
            }
            .allowsHitTesting(false)
    }

    private func activityFailureBadge(count: Int) -> some View {
        let title = studioText("定位最近一次失败")
        let countLabel = studioText("失败记录（\(count)）")
        return Button(action: workspace.showLatestActivityFailure) {
            DesktopSessionStatusMark(title: title, tint: palette.critical, symbol: "exclamationmark.octagon.fill",
                                     count: count, compact: true)
                .accessibilityHidden(true)
                .padding(.horizontal, 4)
        }
        .buttonStyle(DesktopSessionBarButtonStyle.tab(selected: false))
        .help(title)
        .accessibilityLabel(title)
        .accessibilityValue(countLabel)
        .accessibilityIdentifier("desktopActivityLatestFailure")
    }

    private func start(_ launch: DesktopSessionLaunch, alwaysChooseTarget: Bool = false) {
        launchError = nil
        guard workspace.sessionLaunchIssue(requiresWritableContext: launch.requiresWritableContext) == nil,
              let connection = workspace.connection else { return }
        let namespace = workspace.namespace
        if !alwaysChooseTarget, let row = workspace.selectedSessionTarget(for: launch),
           workspace.presentSession(launch, for: row, connection: connection, namespace: namespace) { return }
        choosingTarget = .init(launch: launch, connection: connection, namespace: namespace)
    }

    private func presentChosenTarget() {
        guard let (choice, launch, row) = pendingTarget else { return }
        pendingTarget = nil
        guard workspace.matches(choice.connection, workbench: workbench),
              workspace.presentSession(launch, for: row, connection: choice.connection, namespace: choice.namespace) else {
            launchError = ResourceMutationFailure.changedScope.localizedDescription
            return
        }
    }
}

private struct DesktopSessionBarButtonStyle: ButtonStyle {
    static let controlSize: CGFloat = 28
    static let tabHeight: CGFloat = 26
    var selected = false
    var minHeight = controlSize

    static func tab(selected: Bool) -> Self {
        Self(selected: selected, minHeight: tabHeight)
    }

    func makeBody(configuration: Configuration) -> some View {
        ButtonBody(configuration: configuration, selected: selected, minHeight: minHeight)
    }

    private struct ButtonBody: View {
        let configuration: Configuration
        let selected: Bool
        let minHeight: CGFloat
        @Environment(\.colorScheme) private var scheme
        @State private var hovered = false

        private var palette: WorkbenchPalette { .init(scheme: scheme) }

        private var fill: Color {
            if selected {
                return palette.ink.opacity(configuration.isPressed ? 0.10 : hovered ? 0.05 : 0)
            }
            return palette.ink.opacity(configuration.isPressed ? 0.13 : hovered ? 0.07 : 0)
        }

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 7)
            configuration.label
                .frame(minWidth: DesktopSessionBarButtonStyle.controlSize, minHeight: minHeight)
                .background(fill, in: shape)
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
        }
    }
}

private extension DesktopSessionTab {
    var title: String { self == .terminal ? studioText("容器终端") : StudioTranslations.lookup(rawValue) }

    var displayTitle: String { self == .logs ? studioText("日志") : title }

    var compactTitle: String {
        switch self {
        case .terminal: studioText("容器")
        case .localTerminal: studioText("本地")
        case .forwards: studioText("转发")
        case .activity: studioText("记录")
        case .logs: displayTitle
        }
    }

    var icon: ImageResource {
        switch self {
        case .logs: .consoleLogs
        case .terminal: .consoleContainer
        case .localTerminal: .consoleLocal
        case .forwards: .consoleForward
        case .activity: .consoleActivity
        }
    }

    // Keep existing accessibility identifiers stable when the artwork changes.
    var identifierSuffix: String {
        switch self {
        case .logs: "doc.text"
        case .terminal: "terminal"
        case .localTerminal: "macwindow"
        case .forwards: "arrow.left.arrow.right"
        case .activity: "clock.arrow.circlepath"
        }
    }
}

struct DesktopCollapsedSessionIssues: View {
    let workspace: DesktopWorkspace
    @Environment(\.colorScheme) private var scheme
    @FocusState private var focusedBadge: DesktopSessionTab?
    @State private var issues: [DesktopSessionIssue] = []
    @State private var showingTab: DesktopSessionTab?
    @State private var badgeToRestore: DesktopSessionTab?

    var body: some View {
        HStack(spacing: 4) {
            ForEach(DesktopSessionTab.allCases) { tab in
                let group = issues.filter { $0.target.tab == tab }
                if let first = group.first {
                    let title = studioText("查看\(tab.title)异常（\(group.count)）")
                    let palette = WorkbenchPalette(scheme: scheme)
                    let tint = palette.color(for: first.severity)
                    Button { open(tab) } label: {
                        HStack(spacing: 2) {
                            DesktopSessionStatusMark(title: title, tint: tint, icon: tab.icon, count: group.count, compact: true)
                            if group.count > 1 {
                                Image(systemName: "chevron.up").font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(tint).accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, 3)
                        .frame(height: 24)
                        .contentShape(Rectangle())
                        .overlay {
                            if focusedBadge == tab, showingTab == nil {
                                RoundedRectangle(cornerRadius: 5)
                                    .strokeBorder(palette.reference)
                                    .allowsHitTesting(false)
                            }
                        }
                    }
                    .buttonStyle(.borderless)
                    .focusable()
                    .focusEffectDisabled()
                    .focused($focusedBadge, equals: tab)
                    .onKeyPress(.return) {
                        open(tab)
                        return .handled
                    }
                    .help(title)
                    .accessibilityLabel(title)
                    .accessibilityHint(studioText(group.count > 1 ? "打开异常列表" : "定位并展开原因"))
                    .accessibilityIdentifier(tab == .forwards ? "desktopForwardFailure" : "desktopSessionIssues.\(tab.identifierSuffix)")
                    .popover(isPresented: listPresented(for: tab), arrowEdge: .top) {
                        DesktopSessionIssueList(tab: tab, issues: group, select: select) {
                            badgeToRestore = tab
                            showingTab = nil
                        }
                    }
                }
            }
        }
        .fixedSize()
        .onReceive(workspace.sessionIssueUpdates, perform: update)
    }

    private func listPresented(for tab: DesktopSessionTab) -> Binding<Bool> {
        Binding(get: { showingTab == tab }, set: { presented in
            guard !presented else { return }
            if showingTab == tab { showingTab = nil }
            restoreFocus(afterClosing: tab)
        })
    }

    private func open(_ tab: DesktopSessionTab) {
        if showingTab == tab {
            showingTab = nil
            return
        }
        let latest = workspace.sessionIssues
        update(latest)
        let group = latest.filter { $0.target.tab == tab }
        if group.count == 1, let issue = group.first { select(issue) }
        else if group.count > 1 {
            focusedBadge = tab
            showingTab = tab
        }
    }

    private func restoreFocus(afterClosing tab: DesktopSessionTab) {
        guard badgeToRestore == tab else { return }
        badgeToRestore = nil
        focusedBadge = nil
        // SwiftUI reports the native dismissal through the presentation binding.
        DispatchQueue.main.async {
            guard showingTab == nil, issues.contains(where: { $0.target.tab == tab }) else { return }
            focusedBadge = tab
        }
    }

    private func select(_ issue: DesktopSessionIssue) {
        if workspace.showSessionIssue(issue.target) { showingTab = nil }
        else { update(workspace.sessionIssues) }
    }

    private func update(_ latest: [DesktopSessionIssue]) {
        issues = latest
        if let showingTab, !latest.contains(where: { $0.target.tab == showingTab }) {
            self.showingTab = nil
        }
    }
}

private struct DesktopSessionIssueList: View {
    let tab: DesktopSessionTab
    let issues: [DesktopSessionIssue]
    let select: (DesktopSessionIssue) -> Void
    let dismiss: () -> Void
    @Environment(\.colorScheme) private var scheme
    @FocusState private var focusedIssue: DesktopSessionIssue.ID?
    @State private var hoveredIssue: DesktopSessionIssue.ID?

    private let rowHeight: CGFloat = 64

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let ordinals = DesktopSessionIssue.duplicateOrdinals(in: issues)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Label { Text(studioText("\(tab.title)异常")) } icon: { Image(tab.icon) }
                    .font(.callout.weight(.semibold))
                Spacer(minLength: 0)
                Text(issues.count, format: .number).monospacedDigit().foregroundStyle(palette.muted)
                    .accessibilityLabel(studioText("\(issues.count) 条异常"))
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            Divider()
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(issues) { issue in
                            issueButton(issue, ordinal: ordinals[issue.id], palette: palette).id(issue.id)
                        }
                    }
                    .padding(4)
                }
                .frame(height: min(CGFloat(issues.count), 4.25) * rowHeight + 8)
                .defaultScrollAnchor(.top)
                .onChange(of: focusedIssue) { _, id in
                    if let id { scroll.scrollTo(id) }
                }
                .onChange(of: issues.map(\.id), initial: true) { _, ids in
                    if let focusedIssue, ids.contains(focusedIssue) { return }
                    focusedIssue = ids.first
                }
            }
        }
        .frame(width: 360)
        .background(palette.surface)
        .onExitCommand(perform: dismiss)
        .accessibilityIdentifier("desktopSessionIssueList")
    }

    private func issueButton(_ issue: DesktopSessionIssue, ordinal: Int?, palette: WorkbenchPalette) -> some View {
        let tint = palette.color(for: issue.severity)
        let severityTitle = studioText(issue.severity == .failure ? "失败" : "需要关注")
        let date = issue.date.map { date in
            let time = Date.FormatStyle().hour().minute().second()
            return date.formatted(Calendar.current.isDateInToday(date) ? time : time.month().day())
        }
        let ordinalLabel = ordinal.map { studioText("同秒重复异常第 \($0) 条") }
        let label = [severityTitle, issue.title, issue.scope, issue.reason, date, ordinalLabel]
            .compactMap { $0 }.joined(separator: " · ")
        let emphasized = hoveredIssue == issue.id || focusedIssue == issue.id
        return Button { select(issue) } label: {
            HStack(spacing: 8) {
                Image(systemName: issue.severity == .failure ? "exclamationmark.octagon" : "exclamationmark.triangle")
                    .font(.callout.weight(.semibold)).foregroundStyle(tint)
                    .frame(width: 20).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(issue.title).font(.callout.weight(.medium)).truncationMode(.middle)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let date {
                            Text(date).font(.caption2.monospacedDigit()).lineLimit(1)
                                .foregroundStyle(palette.muted).fixedSize()
                        }
                        if let ordinal {
                            Text("#" + ordinal.formatted()).font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(palette.muted)
                                .padding(.horizontal, 4).padding(.vertical, 1)
                                .background(palette.well, in: .rect(cornerRadius: 3))
                                .fixedSize()
                        }
                    }
                    if let scope = issue.scope {
                        Text(scope).font(.caption).foregroundStyle(palette.muted).truncationMode(.middle).lineLimit(1)
                    }
                    Text(issue.reason).font(.caption).foregroundStyle(tint).lineLimit(2)
                }
            }
            .padding(.horizontal, 7)
            .frame(height: rowHeight)
            .background(emphasized ? palette.reference.opacity(0.12) : .clear, in: .rect(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(palette.reference.opacity(focusedIssue == issue.id ? 0.55 : 0))
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(palette.ink)
        .focusable()
        .focusEffectDisabled()
        .focused($focusedIssue, equals: issue.id)
        .onHover { hoveredIssue = $0 ? issue.id : (hoveredIssue == issue.id ? nil : hoveredIssue) }
        .onKeyPress(.upArrow) { moveFocus(from: issue.id, by: -1) }
        .onKeyPress(.downArrow) { moveFocus(from: issue.id, by: 1) }
        .onKeyPress(.return) {
            select(issue)
            return .handled
        }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
        .help(label)
        .accessibilityLabel(label)
    }

    private func moveFocus(from id: DesktopSessionIssue.ID, by offset: Int) -> KeyPress.Result {
        if let index = issues.firstIndex(where: { $0.id == id }) {
            let next = min(max(index + offset, 0), issues.count - 1)
            focusedIssue = issues[next].id
        }
        return .handled
    }
}

private struct DesktopForwardFailureMark: View {
    let count: Int
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        DesktopSessionStatusMark(title: studioText("转发失败（\(count)）"), tint: WorkbenchPalette(scheme: scheme).critical,
                                 symbol: "exclamationmark.octagon.fill", compact: true)
    }
}
