import SwiftUI
import UniformTypeIdentifiers

struct AIDiagnosisReport: FileDocument {
    static let contentType = UTType(filenameExtension: "md", conformingTo: .plainText) ?? .plainText
    static let readableContentTypes = [contentType]
    let text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        text = String(decoding: data, as: UTF8.self)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

struct EvidenceExpiryView<Content: View>: View {
    let turn: AIDiagnosisTurn
    @ViewBuilder let content: (Date) -> Content
    @State private var elapsedThrough = Date.distantPast

    var body: some View {
        content(max(Date(), elapsedThrough))
            .task(id: turn.id) {
                // R1 is time-stamped to the second and can expire before the Pod snapshot.
                var deadlines = [turn.input.capturedAt.addingTimeInterval(30)]
                if let revision = turn.revisionCapturedAt {
                    deadlines.append(Date(timeIntervalSince1970: floor(revision.timeIntervalSince1970) + 30))
                }
                for deadline in deadlines.sorted() where deadline > elapsedThrough {
                    let delay = deadline.timeIntervalSinceNow
                    if delay > 0 {
                        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    }
                    guard !Task.isCancelled else { return }
                    elapsedThrough = deadline
                }
            }
    }
}

struct InvestigationAnswer<Content: View>: View {
    @ObservedObject var session: CrashLoopCase
    @ObservedObject var assistant: DesktopAIAssistant
    let turn: AIDiagnosisTurn
    let content: (CrashLoopCrossCheck?) -> Content

    var body: some View {
        EvidenceExpiryView(turn: turn) { now in
            content(session.crossCheck(turn, assistant: assistant, now: now))
        }
    }
}

private struct CrashLoopPageGuide: View {
    @ObservedObject var session: CrashLoopCase
    let workspace: DesktopWorkspace
    let compact: Bool

    var body: some View {
        DesktopAIPageGuide(workspace: workspace, suggestion: workspace.visiblePageSuggestion, compact: compact)
    }
}

private struct DesktopAIPageGuide: View {
    let workspace: DesktopWorkspace
    let suggestion: DesktopAIGuidance?
    let compact: Bool
    @Environment(\.colorScheme) private var scheme
    @State private var toggled = false
    private var palette: WorkbenchPalette { .init(scheme: scheme) }

    var body: some View {
        Group {
            if let suggestion {
                let item = suggestion.item
                let open = compact ? toggled : !toggled
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 5) {
                        Button { toggled.toggle() } label: {
                            HStack(spacing: 5) {
                                Image(systemName: open ? "chevron.down" : "chevron.right")
                                Text(studioText("本页建议")).fixedSize()
                                if open, workspace.aiAssistant.scope == nil, let context = workspace.connection?.context.label {
                                    Text(verbatim: context + " ·").foregroundStyle(palette.muted)
                                        .lineLimit(1).truncationMode(.middle)
                                }
                                Text(verbatim: item.title).lineLimit(1).truncationMode(.middle)
                                if !open {
                                    Text(verbatim: item.message).foregroundStyle(palette.muted).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).help(item.title + "\n" + item.message)
                        .accessibilityIdentifier("aiPageSuggestion")
                        Button { workspace.aiFocus.dismissed = item } label: {
                            Label(studioText("暂不提示"), systemImage: "xmark").labelStyle(.iconOnly)
                                .frame(width: 18, height: 18).contentShape(Rectangle())
                        }.buttonStyle(.plain).foregroundStyle(palette.muted).help(studioText("暂不提示"))
                        .accessibilityIdentifier("aiDismissPageSuggestion")
                        #if DESKTOP_GUI_REGRESSION
                        .background(DesktopGUIRegression.probe(.aiDismissPageSuggestion, message: item.title + " · " + item.message) {
                            workspace.aiFocus.dismissed = item
                        })
                        #endif
                    }
                    .font(DesktopAIAssistantPane.Typography.scopeTitle).foregroundStyle(palette.reference)
                    if open {
                        Text(verbatim: item.message).foregroundStyle(palette.ink)
                            .font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        if item.button != nil || workspace.canReviewSuggestion(suggestion) || !item.details.isEmpty {
                            HStack(spacing: 10) {
                                if let button = item.button {
                                    Button(button) { workspace.performSuggestion(suggestion) }
                                        .buttonStyle(.bordered).lineLimit(1).truncationMode(.middle)
                                        .accessibilityIdentifier("aiPageAction")
                                        #if DESKTOP_GUI_REGRESSION
                                        .background(DesktopGUIRegression.probe(.aiPageAction, message: button) {
                                            workspace.performSuggestion(suggestion)
                                        })
                                        #endif
                                }
                                if workspace.canReviewSuggestion(suggestion) {
                                    Button(studioText("深入分析")) { workspace.reviewSuggestion(suggestion) }
                                        .buttonStyle(.link).fixedSize().accessibilityIdentifier("aiPageReview")
                                        .help(studioText("先核对证据和发送范围，不自动发送。"))
                                }
                                if !item.details.isEmpty {
                                    DesktopLocalGuide(label: item.detailsTitle ?? studioText("查看依据"), lines: item.details)
                                }
                            }.controlSize(.small)
                        }
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, open ? 8 : 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.reference.opacity(0.06))
            }
        }
        .onChange(of: suggestion?.item) { old, current in
            if old?.source != current?.source || old?.title != current?.title { toggled = false }
        }
        .onChange(of: compact) { toggled = false }
    }
}

struct DesktopAIAssistantPane: View {
    enum Typography {
        static let message = Font(NSFont.systemFont(ofSize: 14))
        private static let conversationSize: CGFloat = 13
        static let conversation = Font.system(size: conversationSize)
        static let inputFont = NSFont.systemFont(ofSize: conversationSize)
        static let chatTitle = Font.system(size: 12, weight: .medium)
        static let chatDetail = Font.system(size: 11)
        static let scopeTitle = Font.system(size: 11, weight: .medium)
        static let scopeDetail = Font.system(size: 10)
        static let control = Font.body
        static let detail = Font.callout
        static let lineSpacing: CGFloat = 3
    }

    @ObservedObject var assistant: DesktopAIAssistant
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let openSettings: () -> Void
    @Environment(\.colorScheme) var scheme
    @Environment(\.locale) var locale
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @FocusState var questionFocused: Bool
    @State var citation: Citation?
    @State var sourceIssue = false
    @State var sourceTask: Task<Void, Never>?
    @State var showingAttachments = false
    @State var showChanges = false
    @State var request: Request?
    @State var exporting = false
    @State var report: AIDiagnosisReport?
    @State var exportFailed = false
    @State var selectionFailed = false
    @State var suggestedDraft: String?
    @State var expandedEditor = false
    @State var copiedTurn: UUID?
    @State var quoting: AIDiagnosisTurn?
    @State var searchRequest = 0

    @State var staleCapture: Date?
    @State var columns = 1
    @State var shortPane = true
    @State var compactScope = false
    @State var tallPane = false
    @State var revealedDetail: UUID?
    @State var leftPanel = true
    @State var rightPanel = false
    @State var showingSessions = false
    @State var showingMemory = false
    @State var showingInvestigation = false
    @State var agentConnection: AIQuickConnection?
    @State var loginRequired: Set<AIAgentCLI> = []
    @State var removingTurn: UUID?
    @State var timelineFocus: UUID?
    // NSHostingView windows have an AppKit lifecycle independent of SwiftUI scenes.
    @State private var expandedProgress: UUID?
    @State private var appActive = NSApplication.shared.isActive
    @State var nearBottom = true
    @State var followSubmission = false
    @State var unreadBelow = false

    struct Citation: Identifiable {
        let id = UUID()
        let source: AIEvidence
        let unavailable: Bool
        var log: AILogEvidence? = nil
    }

    struct Request: Identifiable {
        let id = UUID()
        let configuration: AIProviderConfiguration
        let preview: AIRequestPreview
        let historical: Bool
        let confirmation: Bool
        var retryID: UUID? = nil
    }

    var palette: WorkbenchPalette { .init(scheme: scheme) }
    var configuration: AIProviderConfiguration? { assistant.provider(for: assistant.current) }
    var latest: AIDiagnosisTurn? { assistant.turns.last }
    var isPod: Bool { assistant.scope?.isPod == true }
    var preview: AIRequestPreview? {
        if let run = assistant.current.investigation, run.active {
            guard let draft = run.approval, draft.policy == assistant.policy else { return nil }
            return draft
        }
        return configuration.flatMap { assistant.preview(for: $0) }
    }

    static func columnCount(width: CGFloat) -> Int {
        width >= 1080 ? 3 : (width >= 720 ? 2 : 1)
    }

    // Keep the user's preference when a smaller pane temporarily hides the rail.
    private var sessionsVisible: Bool {
        columns > 1 && leftPanel && (columns == 3 || !rightPanel) && !assistant.expired
    }

    var activityVisible: Bool {
        appActive && workspace.isAssistantVisible && !workspace.windowMinimized
    }

    var dockProgress: Bool {
        !shortPane && assistant.page == .conversation && !assistant.expired && assistant.failedTarget == nil
            && assistant.current.investigation?.active != true && assistant.phase != .idle
    }

    var body: some View {
        if let scope = assistant.scope {
            conversation(scope)
                .onChange(of: assistant.current.id) {
                    showingInvestigation = false
                    agentConnection = nil
                    copiedTurn = nil
                    quoting = nil
                    expandedEditor = false
                    showingSessions = false
                    showChanges = false
                    showingMemory = false
                    timelineFocus = nil
                    removingTurn = nil
                    followSubmission = false
                    nearBottom = assistant.current.reading == nil
                    unreadBelow = false
                    sourceIssue = false
                    cancelSourceNavigation()
                    citation = nil
                    showingAttachments = false
                    request = nil
                    suggestedDraft = nil
                    report = nil
                    exporting = false
                }
                .onChange(of: workspace.isAssistantVisible, initial: true) { markConversationRead() }
                .onChange(of: workspace.windowMinimized) { markConversationRead() }
                .onAppear { appActive = NSApplication.shared.isActive }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in appActive = true }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in appActive = false }
                .onDisappear(perform: cancelSourceNavigation)
        } else {
            VStack(spacing: 0) {
                presentationToolbar
                Divider()
                localPage
            }
            .accessibilityIdentifier("desktopAIAssistant")
        }
    }

    private func conversationColumns(_ scope: AIPodScope) -> some View {
        HStack(spacing: 0) {
            if sessionsVisible {
                AIConversationManager(assistant: assistant, searchRequest: searchRequest,
                    rail: .init(close: { leftPanel = false }, manage: { showingSessions = true },
                                center: workspace.showAIConversationCenter, activityVisible: activityVisible))
                    .frame(width: 240)
                Divider()
            }
            ScrollViewReader { scroll in mainColumn(scope, scroll: scroll) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if columns > 1 && rightPanel && !assistant.expired {
                Divider()
                AIConversationMemoryPanel(assistant: assistant, configuration: configuration,
                                          closePanel: { rightPanel = false }).frame(width: 300)
            }
        }
        .onGeometryChange(for: Int.self) { proxy in
            proxy.size.height < 370 ? 1 : Self.columnCount(width: proxy.size.width)
        } action: { value in columns = value }
        .task(id: workspace.isAssistantVisible ? assistant.snapshot?.capturedAt : nil) {
            guard assistant.current.mode != .general, workspace.isAssistantVisible, let capture = assistant.snapshot?.capturedAt else { return }
            let delay = capture.addingTimeInterval(30).timeIntervalSinceNow
            if delay > 0 {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
            if !Task.isCancelled { staleCapture = capture }
        }
        .controlSize(.small)
        .accessibilityIdentifier("desktopAIAssistant")
        .popover(item: $citation, arrowEdge: .trailing) { citation in
            citationView(citation, scope: scope).onDisappear(perform: cancelSourceNavigation)
        }
        .onReceive(workspace.assistantKeys, perform: assistantKey)
    }

    private func conversationDialogs(_ scope: AIPodScope) -> some View {
        conversationColumns(scope)
            .sheet(isPresented: $showingSessions) {
                AIConversationManager(assistant: assistant, searchRequest: searchRequest,
                                      openSession: workspace.resumeAIConversation)
            }
            .sheet(isPresented: $expandedEditor) { draftEditor }
            .sheet(item: $quoting) { turn in
                if let answer = assistant.report(for: turn) {
                    AIQuoteSheet(answer: answer) { text in
                        quoting = nil
                        guard assistant.turns.contains(where: { $0.id == turn.id }), !assistant.expired,
                              assistant.report(for: turn) == answer, assistant.phase == .idle else { return }
                        assistant.question += (assistant.question.isEmpty ? "" : "\n") + "「" + text + "」\n"
                        questionFocused = true
                    }
                }
            }
            .sheet(isPresented: $showingMemory) { AIConversationMemoryPanel(assistant: assistant, configuration: configuration) }
            .alert(studioText("删除这轮及所有分支中依赖它的问答？"), isPresented: Binding(
                get: { removingTurn != nil }, set: { if !$0 { removingTurn = nil } }), presenting: removingTurn) { id in
                Button(studioText("删除"), role: .destructive) { assistant.excludeTurn(id, remove: true) }
                Button(studioText("取消"), role: .cancel) {}
            }
            .sheet(item: $request) { requestView($0) }
            .onChange(of: configuration) {
                request = nil
                showingInvestigation = false
            }
            .onChange(of: assistant.expired) {
                if assistant.expired {
                    request = nil
                    quoting = nil
                    expandedEditor = false
                    showingAttachments = false
                    showingMemory = false
                    showingInvestigation = false
                    showingSessions = false
                    removingTurn = nil
                    suggestedDraft = nil
                    citation = nil
                    cancelSourceNavigation()
                }
            }
    }

    private func conversation(_ scope: AIPodScope) -> some View {
        conversationDialogs(scope)
            .fileExporter(isPresented: $exporting, document: report, contentType: AIDiagnosisReport.contentType,
                          defaultFilename: "LEO-Deck-Diagnosis") { result in
                if case .failure = result { exportFailed = true }
                report = nil
            }
            .alert(studioText("保存失败"), isPresented: $exportFailed) { Button(studioText("完成")) {} }
            .alert(studioText("用建议问题替换当前草稿？"), isPresented: Binding(
                get: { suggestedDraft != nil }, set: { if !$0 { suggestedDraft = nil } }
            ), presenting: suggestedDraft) { value in
                Button(studioText("取消"), role: .cancel) {}
                Button(studioText("追加到草稿")) { useSuggestion(assistant.question + "\n" + value) }
                Button(studioText("替换草稿")) { useSuggestion(value) }
            } message: { value in Text(verbatim: value) }
    }

    private var localPage: some View {
        ScrollView {
            pageGuidance(compact: false)
            VStack(alignment: .leading, spacing: 12) {
                if workspace.pageSuggestion == nil && workspace.aiPageTarget == nil {
                    Text(studioText("选择支持诊断的资源，或附加已打开的容器日志。"))
                        .font(.callout).foregroundStyle(palette.muted)
                }
                if assistant.scope == nil, !workspace.batchMode, let target = workspace.aiPageTarget, let connection = workspace.connection,
                   workspace.aiScope(for: target, connection: connection) != nil {
                    Button {
                        guard workspace.aiPageTarget == target else { return }
                        workspace.openAIResource(target)
                    } label: {
                        Label(studioText("诊断 \(target.name)"), systemImage: "scope")
                    }
                }
                Button(studioText("新建通用对话")) { workspace.startAIChat(.general) }
                if workspace.pulseScope != nil {
                    Button(studioText("新建集群对话")) { workspace.startAIChat(.cluster) }
                }
                if workbench.preferences.aiProvider(for: workspace.connection)?.isReady != true {
                    Button(studioText("前往 AI 设置"), action: openSettings)
                }
            }
            .buttonStyle(.link).frame(maxWidth: .infinity, alignment: .leading).padding(14)
        }
    }

    private func markConversationRead() {
        guard assistant.conversationVisible?() == true, assistant.page == .conversation,
              assistant.current.unread, nearBottom else { return }
        assistant.current.unread = false
    }

    private func scopeMenu(_ scope: AIPodScope) -> some View {
        Menu {
            scopeChoices(scope)
        } label: {
            HStack(spacing: 4) {
                Label(scope.mode.title, systemImage: scope.mode.symbol)
                    .font(Typography.scopeTitle)
                Image(systemName: "chevron.down")
                    .font(Typography.chatTitle).imageScale(.small).accessibilityHidden(true)
            }
            .frame(minHeight: 22).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .fixedSize()
        .accessibilityIdentifier("aiScopeMenu")
    }

    @ViewBuilder
    private func scopeChoices(_ scope: AIPodScope) -> some View {
        ForEach([AIChatMode.general, .cluster]) { mode in
            Button { workspace.switchAIChat(mode) } label: {
                Label(mode.title, systemImage: scope.mode == mode ? "checkmark" : mode.symbol)
            }.disabled(mode == .cluster && workspace.pulseScope == nil)
        }
        Menu {
            let choices = workspace.aiResourceChoices
            if choices.isEmpty {
                Text(studioText("请先选择资源，或从概览的异常项开始诊断。"))
            }
            ForEach(choices, id: \.self) { resource in
                Button { workspace.openAIResource(resource) } label: {
                    Label([resource.kind.title, resource.namespace, resource.name].filter { !$0.isEmpty }.joined(separator: " / "),
                          systemImage: resource.kind.symbol)
                }
            }
        } label: { Label(AIChatMode.resource.title, systemImage: AIChatMode.resource.symbol) }
    }

    private func assistantKey(_ request: DesktopWorkspace.AssistantKey) {
        guard !request.handled, workspace.isAssistantVisible, !assistant.expired, !showingSessions, !showingMemory,
              !showChanges, !showingInvestigation, !exporting, removingTurn == nil, suggestedDraft == nil,
              !showingAttachments, !expandedEditor, quoting == nil, citation == nil, self.request == nil else { return }
        switch request.command {
        case .recall:
            guard questionFocused, assistant.page == .conversation, assistant.question.isEmpty,
                  assistant.phase == .idle, let previous = latest,
                  previous.allowedForMemory, !previous.relatedEvidence,
                  assistant.receipt(for: previous) != nil else { return }
            assistant.question = previous.input.question
        case .back:
            if assistant.page != .conversation { assistant.page = .conversation }
            else if rightPanel && columns > 1 { rightPanel = false }
            else if sessionsVisible { leftPanel = false }
            else if workspace.assistantCoversWorkspace { workspace.hideAssistant() }
            else { return }
        case .focus:
            workspace.toggleAIFocus()
        case .search:
            searchRequest += 1
            if columns == 1 { showingSessions = true }
            else { leftPanel = true; if columns == 2 { rightPanel = false } }
        case .evidence:
            assistant.page = assistant.page == .evidence ? .conversation : .evidence
        }
        request.handled = true
    }

    private func toggleSessionsPanel() {
        if columns == 1 { showingSessions = true }
        else if sessionsVisible { leftPanel = false }
        else {
            leftPanel = true
            if columns == 2 { rightPanel = false }
        }
    }

    @ViewBuilder private var toolbarActions: some View {
        if !assistant.expired {
            let hasUnread = assistant.sessions.contains(where: { $0.unread })
            Button(action: toggleSessionsPanel) {
                Label(studioText("会话"), systemImage: columns == 1 ? "bubble.left.and.bubble.right" : "sidebar.left")
                    .overlay(alignment: .topTrailing) {
                        if hasUnread { Circle().fill(palette.reference).frame(width: 6, height: 6).offset(x: 3, y: -2) }
                    }
                    .foregroundStyle(hasUnread || sessionsVisible ? palette.reference : palette.ink)
                    .frame(minWidth: 22, minHeight: 22).contentShape(Rectangle())
            }
            .help(studioText("管理会话") + " · " + assistant.current.displayTitle)
            .accessibilityLabel(studioText("管理会话"))
            .accessibilityValue(assistant.current.displayTitle + (hasUnread ? " · " + studioText("未读回复") : ""))
            .accessibilityIdentifier("aiSessions")
            #if DESKTOP_GUI_REGRESSION
            .background(DesktopGUIRegression.probe(.aiSessions, message: String(columns), action: toggleSessionsPanel)
                .id(assistant.current.id))
            #endif
        }
        Button { assistant.page = assistant.page == .timeline ? .conversation : .timeline } label: {
            Label(studioText("时间线"), systemImage: "clock.arrow.circlepath")
                .foregroundStyle(assistant.page == .timeline ? palette.reference : palette.ink)
                .frame(minWidth: 22, minHeight: 22).contentShape(Rectangle())
        }
        .help(studioText("时间线"))
        .accessibilityIdentifier("aiShowTimeline")
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.aiShowTimeline))
        #endif
    }

    private var presentationToolbar: some View {
        HStack(spacing: 12) {
            if workspace.showsAIWorkbench {
                Button(action: workspace.hideAssistant) {
                    Label(studioText("返回原页面"), systemImage: "chevron.left").labelStyle(.iconOnly)
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .help(studioText("返回原页面"))
                .accessibilityIdentifier("desktopAIWorkbenchBack")
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.aiWorkbenchBack))
                #endif
            }
            Label(workspace.showsAIWorkbench ? studioText("AI 工作台") : studioText("快捷助手"), systemImage: "sparkles")
                .font(.headline).foregroundStyle(palette.reference)
            Spacer(minLength: 2)
            if assistant.scope != nil { toolbarActions.labelStyle(.iconOnly) }
            if !workspace.showsAIWorkbench {
                Button(action: workspace.openAIWorkbench) {
                    Label(studioText("AI 工作台"), systemImage: "arrow.up.left.and.arrow.down.right").labelStyle(.iconOnly)
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }.help(studioText("AI 工作台")).accessibilityIdentifier("desktopAssistantFocus")
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.aiSidebarFocus))
                #endif
                Button(action: workspace.hideAssistant) {
                    Label(studioText("收起 AI 助手"), systemImage: "xmark").labelStyle(.iconOnly)
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }.help(studioText("收起 AI 助手")).accessibilityIdentifier("desktopAssistantCollapse")
            } else {
                Button(action: workspace.showQuickAssistant) {
                    Label(studioText("快捷助手"), systemImage: "sidebar.right").frame(minHeight: 24)
                }.help(studioText("快捷助手")).accessibilityIdentifier("desktopAIWorkbenchQuick")
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.aiWorkbenchQuick))
                #endif
            }
        }
        .lineLimit(1)
        .buttonStyle(.borderless)
        .padding(.horizontal, 12).frame(height: 38)
        .background(palette.background)
    }

    func mainColumn(_ scope: AIPodScope, scroll: ScrollViewProxy) -> some View {
        let handoff = workspace.aiHandoff(for: scope)
        let followsPage = handoff?.previewsPage == true
        return VStack(spacing: 0) {
            presentationToolbar
            Divider()
            header(scope)
            if assistant.page == .conversation, !assistant.expired, assistant.failedTarget == nil {
                if let handoff { scopeHandoff(scope, handoff) }
                if !followsPage, scope.mode != .general, !workspace.showsAIWorkbench,
                   handoff != nil || assistant.current.approval == nil {
                    pageGuidance(compact: shortPane || !assistant.turns.isEmpty || assistant.keepsResourceTarget)
                }
            }
            if let target = assistant.failedTarget { openFailure(target) }
            Divider()
            if followsPage {
                localPage
            } else {
                content(scroll).id(assistant.current.id)
            }
            if !followsPage && assistant.page == .conversation && !assistant.expired && assistant.failedTarget == nil {
                if dockProgress {
                    progress
                        .padding(.horizontal, 12)
                        .background(palette.background)
                }
                Divider()
                composer(scroll)
                    .frame(maxWidth: .infinity)
                    .background(palette.background)
            }
        }
        .background(palette.surface)
        .sheet(isPresented: $showingInvestigation) { investigationSheet(scope) }
        .onGeometryChange(for: Bool.self) { $0.size.height >= 500 } action: { tallPane = $0 }
        .onGeometryChange(for: Bool.self) { $0.size.height < 370 } action: { shortPane = $0 }
        .onGeometryChange(for: Bool.self) { $0.size.height < 370 && $0.size.width >= 560 } action: { compactScope = $0 }
    }

    @ViewBuilder private func pageGuidance(compact: Bool) -> some View {
        if let session = workspace.crashLoop, workspace.showingCrashLoop {
            CrashLoopPageGuide(session: session, workspace: workspace, compact: compact)
        } else {
            DesktopAIPageGuide(workspace: workspace, suggestion: workspace.visiblePageSuggestion, compact: compact)
        }
    }

    private func handoffStatus(_ scope: AIPodScope, _ handoff: DesktopWorkspace.AIHandoff) -> String {
        if let viewed = handoff.viewed, viewed.name == scope.pod.name, viewed.namespace == scope.pod.namespace,
           viewed.kind == scope.pod.kind, viewed.uid != nil {
            return studioText("同名资源已重建，当前为原对话")
        }
        let target = handoff.viewed?.name == scope.pod.name ? scope.resourceTitle + " " + scope.pod.name : scope.pod.name
        if assistant.current.approval != nil { return studioText("等待确认发送") + " · " + target }
        if assistant.current.taskPlan != nil { return studioText("等待确认读取") + " · " + target }
        if assistant.hasResourceDraft { return studioText("草稿保留在 \(target)") }
        if assistant.phase != .idle || assistant.current.hasTask { return studioText("仍在分析 \(target)") }
        if assistant.current.unread && latest != nil { return studioText("\(target) 有新回复") }
        if assistant.current.targetPinned { return studioText("已固定 \(target)") }
        return handoff.previewsPage ? studioText("跟随页面") : studioText("保留原会话")
    }

    private func scopeHandoff(_ scope: AIPodScope, _ handoff: DesktopWorkspace.AIHandoff) -> some View {
        let status = handoffStatus(scope, handoff)
        let viewed = handoff.viewed?.aiDisplayTarget
        let label = viewed.map { studioText("正在查看 · \($0)") }
        let preview = handoff.previewsPage
        return VStack(alignment: .leading, spacing: 4) {
            if let label {
                Text(verbatim: label).font(.callout.weight(.medium)).foregroundStyle(palette.ink)
                    .lineLimit(2).truncationMode(.middle).help(label)
                    .accessibilityIdentifier("aiViewingTarget")
            }
            HStack(spacing: 7) {
                Label(status, systemImage: preview ? "scope" : "pin")
                    .foregroundStyle(preview && !assistant.current.unread ? palette.reference : palette.warning)
                    .lineLimit(1).truncationMode(.middle).help(status)
                Spacer(minLength: 0)
                if let selected = handoff.destination {
                    Button { switchToSelected(selected, from: scope) } label: {
                        Text(studioText("诊断 \(selected.name)")).padding(.horizontal, 6).frame(minHeight: 24)
                            .background(palette.reference.opacity(0.10), in: .rect(cornerRadius: 5))
                    }
                    .lineLimit(1).truncationMode(.middle).help(selected.aiDisplayTarget)
                    .accessibilityLabel(studioText("诊断 \(selected.aiDisplayTarget)"))
                    .accessibilityIdentifier("aiSwitchSelected")
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.aiSwitchSelected, message: selected.name) {
                        switchToSelected(selected, from: scope)
                    })
                    #endif
                } else if viewed != nil {
                    Text(studioText("仅在本机核对")).foregroundStyle(palette.muted)
                }
                if preview && (!assistant.turns.isEmpty || !assistant.current.localAnswers.isEmpty) {
                    Button(studioText("查看原会话")) { workspace.resumeAIConversation(assistant.current) }
                        .accessibilityIdentifier("aiReadOriginal")
                } else if workspace.canRevealAIScope(scope) && !(handoff.viewed?.name == scope.pod.name &&
                    handoff.viewed?.kind == scope.pod.kind && handoff.viewed?.namespace == scope.pod.namespace) {
                    Button { locate(scope) } label: {
                        Label(studioText("定位"), systemImage: "scope").frame(minHeight: 24).contentShape(Rectangle())
                    }
                }
            }
            .font(.callout).buttonStyle(.plain).foregroundStyle(palette.reference)
        }
        .padding(.horizontal, 12).padding(.bottom, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("aiPageHandoff")
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.aiPageHandoff, message: [status, viewed ?? ""].joined(separator: " · ")))
        #endif
    }

    private func switchToSelected(_ target: DesktopResourceReference, from scope: AIPodScope) {
        guard workspace.aiHandoff(for: scope)?.destination == target else { return }
        workspace.openAIResource(target)
    }

    func locate(_ scope: AIPodScope) {
        guard workspace.canRevealAIScope(scope) else { return }
        if workspace.hasResourceBrowser, !workspace.batchMode, workspace.foundInspection == nil,
           workspace.relationInspection == nil, let row = workspace.visibleRows.first(where: { $0.reference == scope.pod }) {
            workspace.revealAIOrigin()
            workspace.panes.sessionPaneExpanded = false
            workspace.selection = row.id
        } else { navigate(scope, tab: .overview) }
    }

    func header(_ scope: AIPodScope) -> some View {
        HStack(spacing: 7) {
            if assistant.page == .conversation {
                scopeMenu(scope)
            } else {
                Button { assistant.page = .conversation } label: {
                    Label {
                        Text(studioText("返回对话"))
                            .font(assistant.page == .evidence || assistant.page == .timeline ? Typography.detail : Typography.control)
                    } icon: {
                        Image(systemName: "chevron.left")
                    }
                }
                .fixedSize().accessibilityIdentifier("aiReturnToChat")
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.aiReturnToChat))
                #endif
            }
            scopeIdentity(scope)
            Spacer(minLength: 0)
            if scope.mode == .resource, !workspace.showsAIWorkbench, assistant.page == .conversation, !assistant.expired {
                let pinned = assistant.current.targetPinned
                Button { workspace.toggleAIPin() } label: {
                    Label(pinned ? studioText("取消固定对象") : studioText("固定对象"), systemImage: pinned ? "pin.fill" : "pin")
                        .labelStyle(.iconOnly).foregroundStyle(pinned ? palette.reference : palette.muted)
                        .frame(width: 22, height: 24).contentShape(Rectangle())
                }
                .help(pinned ? studioText("取消固定对象") : studioText("固定对象"))
                .accessibilityIdentifier("aiPinResource")
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.aiPinResource, message: pinned ? "on" : "off") {
                    workspace.toggleAIPin()
                })
                #endif
            }
            if scope.mode != .general, let snapshot = assistant.snapshot, workspace.isAssistantVisible {
                freshness(snapshot).fixedSize()
            }
            moreActions(scope)
        }
        .buttonStyle(.borderless)
        .font(Typography.control)
        .padding(.horizontal, 12).padding(.vertical, shortPane ? 5 : 7)
    }

    private func scopeIdentity(_ scope: AIPodScope) -> some View {
        let detailFont: Font = switch assistant.page {
        case .conversation: Typography.scopeDetail
        case .evidence, .timeline: Typography.chatDetail
        case .overview: Typography.detail
        }
        let environment = [scope.connection.context.label, scope.mode == .cluster ? scope.workspaceNamespace.name : scope.pod.namespace, assistant.log?.container]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " / ")
        let layout = compactScope ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 1))
        return layout {
            if scope.mode == .resource {
                Button { locate(scope) } label: {
                    Label(scope.resourceTitle + " " + scope.pod.name, systemImage: "scope")
                        .font(Typography.control.weight(.medium)).foregroundStyle(palette.ink)
                }
                .accessibilityIdentifier("aiLocateTarget").help(studioText("定位诊断对象"))
                .disabled(!workspace.canRevealAIScope(scope))
            }
            HStack(spacing: 4) {
                if scope.mode != .general && workspace.environmentColor(in: workbench) == .red {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(palette.critical)
                        .accessibilityLabel(studioText("红色标记")).help(studioText("红色标记"))
                }
                Text(verbatim: scope.mode == .general ? studioText("不附加集群数据") : environment)
                    .foregroundStyle(palette.muted)
                    .font(detailFont)
            }.font(Typography.detail)
        }
        .lineLimit(1).truncationMode(.middle)
        .help(scope.title)
        .accessibilityIdentifier("aiPodScope")
    }

    private func moreActions(_ scope: AIPodScope) -> some View {
        Menu {
            if scope.supportsGoalMode && assistant.page == .conversation && !assistant.expired {
                Button { showingInvestigation = true } label: {
                    Label(studioText("目标模式…"), systemImage: "scope")
                }
                .disabled(assistant.phase != .idle || assistant.current.hasTask || assistant.failedTarget != nil
                          || assistant.current.investigation?.recovery?.busy == true)
            }
            if scope.mode != .general {
                Button { assistant.page = .overview } label: {
                    Label(studioText("概览"), systemImage: "list.clipboard")
                }
                if !assistant.expired {
                    Button(action: assistant.refresh) { Label(studioText("更新证据"), systemImage: "arrow.clockwise") }
                        .disabled(assistant.phase != .idle)
                }
            }
            Button { assistant.page = .evidence } label: { Label(studioText("证据与隐私"), systemImage: "lock.shield") }
            Button { expandedEditor = true } label: { Label(studioText("展开输入框"), systemImage: "text.justify.left") }
                .disabled(assistant.expired || assistant.page != .conversation)
            if assistant.page == .conversation, let previous = assistant.turns.dropLast().last {
                Button(studioText("返回上一轮诊断")) { assistant.current.anchor = previous.id }
            }
            if !assistant.expired && scope.mode == .resource && assistant.current.investigation?.recovery == nil {
                Button(assistant.current.recoveryConfirmed ? studioText("重新打开排障") : studioText("手动确认已恢复")) {
                    assistant.current.toggleRecovery()
                }.disabled(assistant.phase != .idle || assistant.snapshot == nil || assistant.needsReview || assistant.isStale)
            }
            if workspace.canAnalyzeInspectedPod {
                Button(action: workspace.analyzeInspectedPod) { Label(studioText("分析当前资源"), systemImage: "scope") }
                    .accessibilityIdentifier("aiAnalyzeInspectedPod")
            }
            Divider()
            Button { workspace.startAIChat(.general) } label: { Label(studioText("新建通用对话"), systemImage: "square.and.pencil") }
            Button { workspace.startAIChat(.cluster) } label: { Label(studioText("新建集群对话"), systemImage: "server.rack") }
                .disabled(workspace.pulseScope == nil)
            Button(action: workspace.showAIConversationCenter) {
                Label(studioText("AI 会话中心…"), systemImage: "macwindow.on.rectangle")
            }
            Button(action: openSettings) { Label(studioText("前往 AI 设置"), systemImage: "gearshape") }
        } label: { Image(systemName: "ellipsis.circle").frame(width: 22, height: 22) }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help(studioText("更多操作")).accessibilityLabel(studioText("更多操作"))
    }

    func content(_ scroll: ScrollViewProxy) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                notices
                switch assistant.page {
                case .overview: overview
                case .conversation: conversation
                case .evidence: evidencePage
                case .timeline:
                    if let run = assistant.current.investigation, run.active {
                        investigationTrace(run)
                    }
                    DesktopAITimelineView(timeline: assistant.timeline, canRetry: assistant.retry?.id,
                        focus: timelineFocus, visible: workspace.isAssistantVisible, locate: { turn in
                            assistant.current.anchor = turn
                            assistant.page = .conversation
                        }, retry: reviewRetry, scroll: scroll, presentation: assistant.current.tracePresentation)
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.aiTimeline))
                    #endif
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, shortPane ? 8 : 12)
            .frame(maxWidth: assistant.page == .conversation || assistant.page == .timeline ? .infinity : 920, alignment: .leading)
            .frame(maxWidth: .infinity)
            .id("aiContent")
        }
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.aiProgressViewport))
        #endif
        .onChange(of: revealedDetail) { _, id in
            guard let id else { return }
            revealedDetail = nil
            guard shortPane, assistant.page == .conversation else { return }
            // Only a deliberate disclosure should move the reader toward suggestions.
            scroll.scrollTo("aiDetails-\(id)", anchor: .center)
        }
        .onChange(of: expandedProgress) { _, id in
            guard !dockProgress, let id, id == assistant.pending?.id, assistant.page == .conversation else { return }
            scroll.scrollTo(id, anchor: .top)
        }
        .onScrollPhaseChange { _, phase in
            // Expanding an inline card changes the viewport, too. Only a user scroll
            // should interrupt following a submission through its review steps.
            if phase == .interacting { followSubmission = false }
        }
        .onScrollTargetVisibilityChange(idType: UUID.self, threshold: 0.05) { visible in
            guard assistant.page == .conversation, !visible.isEmpty else { return }
            assistant.current.reading = nearBottom ? nil : assistant.turns.first { visible.contains($0.id) }?.id
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentSize.height - geometry.visibleRect.maxY < 55
        } action: { _, bottom in
            guard assistant.page == .conversation else { return }
            nearBottom = bottom
            if bottom { unreadBelow = false; assistant.current.reading = nil; markConversationRead() }
        }
        .onChange(of: assistant.page, initial: true) {
            markConversationRead()
            if assistant.page != .timeline { timelineFocus = nil }
            if assistant.page == .conversation, let target = assistant.current.anchor ?? assistant.current.reading,
               assistant.turns.contains(where: { $0.id == target }) {
                assistant.current.expandedTurns.insert(target)
                assistant.current.collapsedTurns.remove(target)
                scroll.scrollTo(target, anchor: .top)
                assistant.current.anchor = nil
            } else if assistant.page == .conversation, assistant.turns.isEmpty,
                      let last = assistant.current.restoredEntries.last {
                scroll.scrollTo(last.id, anchor: .top)
            } else if assistant.page == .conversation, let latest, assistant.failures.isEmpty && assistant.phase == .idle && !assistant.current.hasTask && assistant.current.queue.isEmpty && assistant.current.localAnswers.last == nil {
                scroll.scrollTo(latest.id, anchor: .top)
            } else if assistant.page == .conversation && (assistant.phase == .sending || assistant.current.hasTask || !assistant.current.queue.isEmpty || !assistant.current.localAnswers.isEmpty || !assistant.failures.isEmpty) { scroll.scrollTo("aiConversationEnd", anchor: .bottom) }
            else if assistant.page == .timeline, let target = timelineFocus {
                scroll.scrollTo(target, anchor: .top)
            } else { scroll.scrollTo("aiContent", anchor: .top) }
        }
        .onChange(of: assistant.current.id) {
            if assistant.page == .conversation, assistant.turns.isEmpty, let last = assistant.current.restoredEntries.last {
                scroll.scrollTo(last.id, anchor: .top)
            }
        }
        .onChange(of: assistant.current.anchor) { _, target in
            guard let target, assistant.page == .conversation, assistant.turns.contains(where: { $0.id == target }) else { return }
            assistant.current.expandedTurns.insert(target)
            assistant.current.collapsedTurns.remove(target)
            scroll.scrollTo(target, anchor: .top)
            assistant.current.anchor = nil
        }
        .onChange(of: latest?.id) {
            if assistant.page == .conversation, let id = latest?.id {
                if nearBottom { scroll.scrollTo(id, anchor: .top) }
                else { unreadBelow = true }
            }
        }
        .onChange(of: assistant.failures.last?.id) {
            guard assistant.page == .conversation, !assistant.failures.isEmpty else { return }
            if nearBottom { scroll.scrollTo("aiConversationEnd", anchor: .bottom) }
            else { unreadBelow = true }
        }
        .onChange(of: assistant.current.taskPresentation) {
            guard assistant.page == .conversation else { return }
            // A finished submission also removes the task. Don't override the
            // answer anchor with a second scroll to the end of its actions.
            if !assistant.current.hasTask && assistant.current.queue.isEmpty,
               assistant.phase == .idle, let latest, assistant.current.conversationEntries.last?.id == latest.id {
                followSubmission = false
                return
            }
            if nearBottom || followSubmission {
                unreadBelow = false
                scroll.scrollTo("aiConversationEnd", anchor: .bottom)
            } else { unreadBelow = true }
            if !assistant.current.hasTask && assistant.current.queue.isEmpty {
                followSubmission = false
            }
        }
        .onChange(of: assistant.phase) {
            if assistant.page == .conversation && assistant.phase == .sending && nearBottom {
                scroll.scrollTo("aiConversationEnd", anchor: .bottom)
            }
        }
    }

    @ViewBuilder var notices: some View {
        if assistant.expired {
            Label(studioText("工作台环境已切换。这份诊断只供查看。"), systemImage: "lock")
                .foregroundStyle(palette.warning)
            if let scope = assistant.scope, assistant.expiredPendingCount > 0 {
                let origin = scope.connection.context.label + " / " + scope.workspaceNamespace.title
                Text(studioText("\(origin) 有 \(assistant.expiredPendingCount) 个未完成会话。请回到原环境重新核对，未发送内容不会自动转移。"))
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
        if !assistant.expired {
            if let log = assistant.detachedLog { logChoice(log) }
            if assistant.page != .conversation && !assistant.failures.isEmpty {
                Button(studioText("查看未完成的问题")) { assistant.page = .conversation }
            }
        }
        if let issue = assistant.issue, assistant.failedTarget == nil,
           assistant.page != .conversation || assistant.failures.last?.reason != issue {
            Label(issue, systemImage: "exclamationmark.circle")
                .foregroundStyle(palette.warning)
                .accessibilityIdentifier("aiAssistantIssue")
        }
        if assistant.current.investigation?.active == true && assistant.page != .conversation {
            Button(studioText("返回调查")) { assistant.page = .conversation }
        } else if assistant.phase != .idle && assistant.page != .conversation {
            progress
        }
        if sourceIssue && citation == nil {
            Label(studioText("原资源当前不可用，仍可查看这份证据快照。"), systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(palette.warning)
        }
    }

    @ViewBuilder var progress: some View {
        if !workspace.isAssistantVisible || workspace.windowMinimized {
            // Compact workspaces keep the inactive tab mounted at zero opacity.
            Text(verbatim: assistant.progressText).font(.callout)
        } else {
            let attempt = assistant.pending
            AIResponseProgress(attempt: attempt, trace: assistant.timeline.attempts.last,
                               started: attempt?.started ?? assistant.current.collectionStarted,
                               label: assistant.progressText, appActive: appActive, docked: dockProgress,
                               composerVisible: assistant.page == .conversation && !assistant.expired && assistant.failedTarget == nil,
                               expandedID: $expandedProgress, openTimeline: {
                timelineFocus = attempt?.id
                assistant.page = .timeline
            }, stop: { assistant.cancel() })
            .id(assistant.current.generation)
            #if DESKTOP_GUI_REGRESSION
            .background {
                if attempt != nil { DesktopGUIRegression.probe(.aiWaitingCard) }
            }
            #endif
        }
    }

    var overview: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let snapshot = assistant.snapshot {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        StudioStatusLabel(snapshot.status)
                        Spacer(minLength: 4)
                        captureTime(snapshot).fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        StudioStatusLabel(snapshot.status)
                        captureTime(snapshot)
                    }
                }
                if isPod {
                    HStack(alignment: .top, spacing: 5) {
                        metric("就绪容器", value: snapshot.ready, icon: "heart.text.square",
                               color: palette.color(for: snapshot.status.severity))
                        metric("重启次数", value: snapshot.restarts.formatted(), icon: "arrow.counterclockwise",
                               color: snapshot.restarts > 0 ? palette.warning : palette.muted)
                        metric("告警事件", value: snapshot.warningCount?.formatted() ?? "—", icon: "exclamationmark.triangle",
                               color: snapshot.warningCount.map { $0 > 0 ? palette.configuration : palette.muted } ?? palette.muted)
                    }
                    .accessibilityIdentifier("aiPodMetrics")
                } else {
                    ForEach(snapshot.evidence.filter { $0.kind == .status }) { item in
                        Text(item.title).font(.caption.weight(.semibold)).foregroundStyle(palette.reference)
                        Text(verbatim: item.text).font(.callout).textSelection(.enabled)
                    }
                    if let count = snapshot.warningCount {
                        Button(studioText("Warning 事件：\(count) 条")) { assistant.page = .evidence }
                            .buttonStyle(.link)
                    }
                }
                if snapshot.eventOutcome != nil && !snapshot.collectedEvents {
                    ForEach(snapshot.notices, id: \.self) { notice in
                        Label(notice, systemImage: "info.circle").foregroundStyle(palette.warning).font(.caption)
                    }
                }
                if !assistant.changes.isEmpty {
                    steps("与上次采集相比", symbol: "arrow.left.arrow.right", values: assistant.changes)
                        .accessibilityIdentifier("aiSnapshotChanges")
                }
                if let guide = snapshot.guide, isPod {
                    localGuide(guide)
                }
                if latest?.input.capturedAt != snapshot.capturedAt, snapshot.guide != nil {
                    podChecks(snapshot)
                }
                if !assistant.turns.isEmpty && !assistant.expired {
                    AICaseChecklist(assistant: assistant, locate: { id in
                        assistant.current.anchor = id
                        assistant.page = .conversation
                    })
                }
                if let latest, latest.input.capturedAt == snapshot.capturedAt {
                    answer(latest)
                } else if latest != nil {
                    Button { assistant.page = .conversation } label: {
                        Label(studioText("结论来自较早的证据"), systemImage: "clock")
                    }
                    .buttonStyle(.link)
                } else {
                    Text(studioText("证据已就绪。发送问题后查看诊断。")).font(.caption).foregroundStyle(.secondary)
                }
                if !assistant.expired {
                    Button {
                        assistant.refresh()
                    } label: {
                        Label(studioText("刷新并检查变化"), systemImage: "arrow.clockwise")
                    }
                    .disabled(assistant.phase != .idle)
                    .accessibilityIdentifier("aiRefreshForRecovery")
                    suggestions
                }
            } else if assistant.phase == .idle && !assistant.expired {
                Button(studioText("重新读取证据"), action: assistant.refresh)
            }
        }
        .id("aiOverview")
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.aiOverview))
        #endif
    }

    func captureTime(_ snapshot: AIPodSnapshot) -> some View {
        TimelineView(.periodic(from: .now, by: 5)) { _ in
            let stale = assistant.isStale || assistant.needsReview
            Label(studioText("证据采集于 \(evidenceTime(snapshot.capturedAt))"), systemImage: stale ? "clock.badge.exclamationmark" : "clock")
                .font(.caption).monospacedDigit()
                .foregroundStyle(stale ? palette.warning : palette.muted)
                .help(stale ? studioText("建议刷新证据后再诊断。") : snapshot.capturedAt.formatted())
                .accessibilityIdentifier("aiEvidenceTime")
        }
    }

    func localGuide(_ guide: DesktopPodTroubleshooting) -> some View {
        let instructions = guide.instructions
        return VStack(alignment: .leading, spacing: 6) {
            Label(studioText("本地排查"), systemImage: "checklist")
                .font(.caption.weight(.semibold)).foregroundStyle(palette.reference)
            Text(instructions.meaning).fontWeight(.medium)
            Text(instructions.firstCheck)
            steps("怎么确认恢复", symbol: "checkmark.circle", values: [instructions.recovery])
        }
        .font(.callout)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(palette.surface, in: .rect(cornerRadius: 7))
        .accessibilityIdentifier("aiLocalDiagnosis")
    }

    // The model may suggest check IDs only. The snapshot supplies the Pod, container and exit.
    func suggestedChecks(_ snapshot: AIPodSnapshot, turn: AIDiagnosisTurn?) -> [PodCheck] {
        var checks: [PodCheck] = []
        for name in turn?.diagnosis.checks ?? [] {
            guard let check = PodCheck(rawValue: name), !checks.contains(check) else { continue }
            if check == .previousLog && snapshot.failure?.previous == nil { continue }
            if check == .compare && (!workspace.hasResourceBrowser || !snapshot.supportsInvestigation) { continue }
            checks.append(check)
            if checks.count == 2 { break }
        }
        if !checks.isEmpty { return checks }
        switch snapshot.guide?.check {
        case .containers: return [.resources]
        case .previousLog: return snapshot.failure?.previous == nil ? [.events] : [.previousLog]
        case .events: return [.events]
        case nil: return []
        }
    }

    func canCheck(_ scope: AIPodScope, snapshot: AIPodSnapshot, turn: AIDiagnosisTurn?) -> Bool {
        guard scope.isPod, workspace.canRevealAIScope(scope), !workspace.changingContext, !workspace.batchMode,
              assistant.snapshot?.capturedAt == snapshot.capturedAt, !assistant.needsReview else { return false }
        if let turn {
            guard latest?.id == turn.id, !turn.historical, turn.input.capturedAt == snapshot.capturedAt else { return false }
            if let log = turn.log, log.previous {
                guard let exit = log.exit, exit == snapshot.failure?.previous else { return false }
            }
        }
        if let session = workspace.crashLoop {
            guard session.scope == scope, session.exit == snapshot.failure, session.step == .diagnose,
                  !session.busy, session.operation == nil else { return false }
        }
        return true
    }

    @ViewBuilder func podChecks(_ snapshot: AIPodSnapshot, turn: AIDiagnosisTurn? = nil) -> some View {
        if let scope = assistant.scope, scope.isPod {
            let checks = suggestedChecks(snapshot, turn: turn)
            TimelineView(.periodic(from: .now, by: 5)) { _ in
                if !assistant.isStale, canCheck(scope, snapshot: snapshot, turn: turn) {
                    VStack(alignment: .leading, spacing: 5) {
                        if snapshot.supportsInvestigation && workspace.hasResourceBrowser && !workspace.showingCrashLoop && !checks.contains(.compare) {
                            Button(workspace.crashLoop == nil ? studioText("开始排查") : studioText("继续排查 \(scope.pod.name)")) {
                                runPodCheck(nil, scope: scope, snapshot: snapshot, turn: turn)
                            }
                            .accessibilityIdentifier("aiCheck.investigate")
                        }
                        ForEach(checks, id: \.rawValue) { check in
                            let title = check == .previousLog ? studioText("查看 \(snapshot.failure?.container ?? "") 的上次日志") : check.title
                            Button(title) { runPodCheck(check, scope: scope, snapshot: snapshot, turn: turn) }
                                .buttonStyle(.link)
                                .accessibilityIdentifier("aiCheck.\(check.rawValue)")
                                #if DESKTOP_GUI_REGRESSION
                                .background {
                                    DesktopGUIRegression.probe(.aiCheck(check.rawValue)) {
                                        runPodCheck(check, scope: scope, snapshot: snapshot, turn: turn)
                                    }
                                }
                                #endif
                        }
                        if sourceTask != nil { ProgressView().controlSize(.small) }
                    }
                    .font(Typography.detail)
                    .disabled(sourceTask != nil || assistant.phase != .idle)
                    .accessibilityIdentifier("aiLocalCheck")
                }
            }
        }
    }

    func runPodCheck(_ check: PodCheck?, scope: AIPodScope, snapshot: AIPodSnapshot, turn: AIDiagnosisTurn?,
                             verification: AIVerificationLedger.Key? = nil) {
        let origin = assistant.current
        guard sourceTask == nil, assistant.phase == .idle, !assistant.isStale, assistant.failedTarget == nil,
              canCheck(scope, snapshot: snapshot, turn: turn) else { return }
        let session = workspace.crashLoop
        sourceIssue = false
        sourceTask = Task {
            defer { if !Task.isCancelled { sourceTask = nil } }
            let row = try? await DesktopResourceReader.row(scope.pod, in: scope.connection)
            guard !Task.isCancelled else { return }
            guard let row, let pod = row.pod, !snapshot.differs(from: row), !assistant.isStale,
                  assistant.phase == .idle, assistant.current === origin, assistant.failedTarget == nil, workspace.crashLoop === session,
                  canCheck(scope, snapshot: snapshot, turn: turn) else { sourceIssue = true; return }
            var summary = ""
            if verification != nil {
                if check == .events {
                    let warnings = try? await DesktopResourceReader.events(for: scope.pod, in: scope.connection)
                        .filter { $0.warning && $0.eventDetail?.target == scope.pod }
                    guard !Task.isCancelled, assistant.current === origin, !assistant.isStale, assistant.phase == .idle,
                          workspace.crashLoop === session, canCheck(scope, snapshot: snapshot, turn: turn) else { return }
                    summary = warnings.map { studioText("Warning 事件：\($0.count) 条") } ?? studioText("无法读取 Warning 事件。")
                } else {
                    let builder = AIRequestBuilder(scope: scope, snapshot: snapshot, policy: assistant.policy)
                    summary = builder.mask(AIPodSnapshot.checkedResources(row))
                }
            }
            switch check {
            case .previousLog:
                guard let bound = snapshot.failure?.previous, PreviousExit(row, container: bound.container) == bound else {
                    sourceIssue = true
                    return
                }
                workspace.startLog(connection: scope.connection, row: row, pod: pod, container: bound.container, previous: true, range: nil)
            case .compare, nil:
                guard workspace.hasResourceBrowser, let failure = snapshot.failure, CrashExit(row) == failure else {
                    sourceIssue = true
                    return
                }
                workspace.revealAIOrigin()
                workspace.startCrashLoop(row, in: scope.connection, check: check)
            case .resources, .events:
                guard workspace.inspectFoundResource(row, in: scope.connection, workspaceNamespace: scope.workspaceNamespace) else {
                    sourceIssue = true
                    return
                }
                workspace.inspectorTab = check == .events ? .events : .overview
                workspace.foundInspection?.focusPodResources = check == .resources
                workspace.showingCrashLoop = false
            }
            if let verification, let check, assistant.current === origin {
                origin.verification.opened(verification, check: check, revision: origin.revision, capturedAt: snapshot.capturedAt, summary: summary)
            }
        }
    }

    func navigate(_ scope: AIPodScope, tab: DesktopInspectorTab) {
        guard sourceTask == nil else { return }
        sourceIssue = false
        sourceTask = Task {
            let opened = await workspace.revealAIPod(scope, tab: tab)
            guard !Task.isCancelled else { return }
            sourceTask = nil
            if opened { citation = nil } else { sourceIssue = true }
        }
    }

    func metric(_ title: StudioMessage, value: String, icon: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(studioText(title), systemImage: icon)
                .font(.caption)
                .lineLimit(1)
                .minimumScaleFactor(0.72)
            Text(verbatim: value).font(.headline).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(5)
        .foregroundStyle(color)
        .background(color.opacity(0.10), in: .rect(cornerRadius: 7))
        .accessibilityElement(children: .combine)
    }

    struct EvidenceActionStyle: ButtonStyle {
        @Environment(\.isEnabled) private var enabled

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .font(Typography.chatDetail)
                .padding(.horizontal, 8)
                .frame(minHeight: 24)
                .background(.primary.opacity(configuration.isPressed ? 0.16 : 0.08), in: .rect(cornerRadius: 5))
                .contentShape(Rectangle())
                .opacity(enabled ? 1 : 0.5)
        }
    }

    @ViewBuilder var evidencePage: some View {
        Label(studioText("证据与隐私"), systemImage: "lock.shield").font(.headline)
        if !assistant.expired, let destination = preview?.configuration ?? configuration {
            if usesHTTP(destination) { StudioHTTPWarning() }
            destinationDetails(destination)
                .font(Typography.chatDetail).fixedSize(horizontal: false, vertical: true)
        }
        if !assistant.expired, let snapshot = assistant.snapshot {
            if assistant.current.mode != .general { captureTime(snapshot) }
            if assistant.current.mode == .cluster {
                DesktopLocalGuide(label: studioText("核对摘要"), lines: [
                    studioText("按当前范围核对节点、Pod、Job 和告警汇总。缺失的类别不代表正常。"),
                    studioText("摘要不自动附带对象名称或原始输出。需要单个对象的证据时，从概览定位后单独诊断。")
                ])
            } else if assistant.current.mode == .resource {
                DesktopLocalGuide(label: studioText("预览上下文"), lines: [
                    studioText("证据版本 \(assistant.current.revision)，本轮排除 \(assistant.excluded.count) 类材料。"),
                    studioText("已选 \(assistant.current.related.count) / 2 个同环境关联对象，发送前需逐次确认。"),
                    assistant.includeHistory ? studioText("已排除 \(assistant.omitted.count) 条历史记录。已推翻的判断和依赖它们的结论不再自动携带。")
                        : studioText("本轮未选择附带历史问答。")
                ])
            }
            grantPanel
            attachmentOptions(onEvidencePage: true)
            Divider()
        }
        if !assistant.expired {
            VStack(alignment: .leading, spacing: 6) {
                Button(action: openSettings) {
                    Label(studioText("前往 AI 设置"), systemImage: "gearshape")
                        .font(Typography.chatDetail).frame(minHeight: 24).contentShape(Rectangle())
                }.buttonStyle(.link)
                if assistant.current.providerOverride != nil {
                    Text(studioText("当前会话已单独选择 AI 服务。")).font(Typography.chatDetail).foregroundStyle(.secondary)
                    Button(studioText("跟随默认设置")) { assistant.switchProvider(to: nil) }
                        .buttonStyle(EvidenceActionStyle())
                        .disabled(!assistant.canFollowDefault)
                }
                if let connection = workspace.connection {
                    clusterProvider(connection)
                }
                if selectionFailed {
                    Text(AIModelError.saveFailed.localizedDescription).foregroundStyle(palette.warning)
                }
                Toggle(studioText("严格脱敏"), isOn: $assistant.strictPrivacy)
                    .accessibilityIdentifier("aiStrictPrivacy")
                Text(studioText("额外遮盖资源名称、IP 地址、域名和邮箱。发送前请核对请求内容。"))
                    .font(Typography.chatDetail).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 18)
                Toggle(studioText("联网发送前确认"), isOn: $assistant.confirmExternal)
                    .accessibilityIdentifier("aiConfirmExternal")
                Toggle(studioText("仅允许离线 CLI"), isOn: $assistant.offlineOnly)
                    .accessibilityIdentifier("aiOfflineOnly")
            }
            .font(Typography.detail)
            .toggleStyle(.checkbox)
            .disabled(assistant.phase != .idle)
            Divider()
        }
        if let snapshot = assistant.snapshot {
            if assistant.current.mode == .general {
                Label(studioText("不附加集群数据"), systemImage: "lock.shield")
            } else {
                evidenceTimeline(snapshot)
            }
            if assistant.current.mode == .resource && !assistant.expired && (latest != nil || !assistant.savedReports.isEmpty) {
                localHistory
            }
        } else if assistant.phase == .idle && !assistant.expired {
            Button(studioText("重新读取证据"), action: assistant.refresh)
                .buttonStyle(EvidenceActionStyle())
        }
    }

    var localHistory: some View {
        DisclosureGroup(studioText("本机诊断记录")) {
            VStack(alignment: .leading, spacing: 6) {
                Text(studioText("手动保留此资源最近 10 份脱敏报告。记录保存在本机偏好设置中，不会发送给模型。"))
                    .font(Typography.chatDetail).foregroundStyle(.secondary)
                if let latest, !assistant.savedReports.contains(where: { $0.id == latest.id }) {
                    Button(studioText("在本机保留最近一次诊断"), action: assistant.saveLatestReport)
                        .disabled(assistant.phase != .idle)
                }
                ForEach(assistant.savedReports) { report in
                    DisclosureGroup(report.capturedAt.formatted()) {
                        Text(verbatim: report.text).textSelection(.enabled)
                        Button(studioText("删除记录"), role: .destructive) { assistant.deleteReport(report.id) }
                    }
                }
            }
            .padding(.top, 4)
        }
        .accessibilityIdentifier("aiLocalReports")
    }

    @ViewBuilder func clusterProvider(_ connection: DesktopConnection) -> some View {
        let id = workbench.preferences.aiClusterProviders?[AIPrivacyPolicy.key(connection)] ?? ""
        let choices = workbench.preferences.aiChoices
        Picker(studioText("本集群接入"), selection: Binding(get: { id }, set: { choice in
            selectionFailed = !workbench.selectAIProvider(choice, for: connection)
        })) {
            Text(studioText("跟随默认设置")).tag("")
                .disabled(assistant.offlineOnly && workbench.preferences.aiProvider?.mode != .cli)
            let pinned = workbench.preferences.aiClusterOverrides?[AIPrivacyPolicy.key(connection)]
            if let pinned {
                Text(verbatim: pinned.selectionLabel).tag(Preferences.aiClusterOverrideID)
                    .disabled(assistant.offlineOnly && pinned.mode != .cli)
            }
            if !id.isEmpty && (id != Preferences.aiClusterOverrideID || pinned == nil) && !choices.contains(where: { $0.selectionID == id }) {
                Text(studioText("原配置已不可用")).tag(id)
            }
            ForEach(choices, id: \.selectionID) { choice in
                Text(verbatim: choice.selectionLabel).tag(choice.selectionID)
                    .disabled(assistant.offlineOnly && choice.mode != .cli)
            }
        }
        .accessibilityIdentifier("aiClusterProvider")
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.aiEvidence))
        #endif
    }

    @ViewBuilder func attachmentOptions(onEvidencePage: Bool) -> some View {
        if assistant.current.mode != .general {
            Text(studioText("本轮附带证据")).font(.callout.weight(.semibold))
        }
        ForEach(AIEvidence.Kind.allCases, id: \.self) { kind in
            attachment(kind, onEvidencePage: onEvidencePage)
        }
        if !assistant.excluded.contains(.log), let log = assistant.log {
            ForEach(assistant.snapshot?.logNotices ?? [], id: \.self) { notice in
                Label(notice, systemImage: "clock.badge.exclamationmark")
                    .font(.caption).foregroundStyle(palette.warning)
            }
            Label(studioText("日志采集于 \(evidenceTime(log.capturedAt))，刷新时保留原片段。"), systemImage: "clock")
                .font(.caption).foregroundStyle(.secondary).help(log.capturedAt.formatted())
        }
        if let configuration {
            let history = assistant.history(for: configuration, honoringPreference: false)
            if !history.isEmpty || !assistant.changes.isEmpty {
                Toggle(studioText("附带可用的历史问答和变化"), isOn: $assistant.includeHistory)
                    .font(onEvidencePage ? Typography.detail : nil)
                    .toggleStyle(.checkbox).disabled(assistant.phase != .idle)
                    .accessibilityIdentifier("aiIncludeHistory")
            }
            if let preview {
                if !assistant.turns.isEmpty {
                    Text(verbatim: preview.plan.label)
                        .font(onEvidencePage ? Typography.chatDetail : .caption).foregroundStyle(.secondary)
                }
                requestNotices(preview, font: onEvidencePage ? Typography.chatDetail : .caption)
                previewButton(configuration, preview: preview, presentation: onEvidencePage ? .evidence : .attachments)
            }
        }
    }

    @ViewBuilder func requestNotices(_ preview: AIRequestPreview, font: Font = .caption) -> some View {
        if let issue = preview.issue {
            Label(issue, systemImage: "exclamationmark.circle").font(font).foregroundStyle(palette.warning)
        }
        ForEach(Array(preview.notices.enumerated()), id: \.offset) { notice in
            Text(verbatim: notice.element).font(font).foregroundStyle(.secondary)
        }
    }

    func findingLabel(_ provider: AIProviderConfiguration?) -> some View {
        Label(provider?.shortTitle ?? studioText("AI 诊断"), systemImage: "sparkles")
            .font(Typography.detail.weight(.medium)).foregroundStyle(palette.configuration)
            .lineLimit(1).truncationMode(.middle).help(provider?.selectionLabel ?? "")
    }

    func evidenceTimeline(_ snapshot: AIPodSnapshot) -> some View {
        let sources = snapshot.evidence.sorted {
            (snapshot.eventTimes[$0.id] ?? .distantPast) > (snapshot.eventTimes[$1.id] ?? .distantPast)
        }
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(studioText("排查线索")).font(.callout.weight(.semibold))
                Spacer(minLength: 2)
                captureTime(snapshot)
            }
            ForEach(snapshot.notices, id: \.self) { notice in
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(sources) { item in
                Button { openCitation(item, log: assistant.log) } label: {
                    HStack(spacing: 7) {
                        sourceIcon(item.kind)
                            .frame(width: 24, height: 24)
                            .background(sourceTint(item.kind).opacity(0.10), in: .rect(cornerRadius: 5))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.title).font(Typography.detail).lineLimit(1).truncationMode(.middle)
                            Text([item.id, item.kind == .status ? snapshot.status.title : item.kind.title,
                                  item.truncated ? studioText("已截取") : nil].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if let time = item.kind == .log ? assistant.log?.capturedAt : snapshot.eventTimes[item.id] {
                            Text(evidenceTime(time)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                .help(time.formatted())
                        }
                        Image(systemName: item.kind == .log ? "arrow.down.left" : "chevron.right")
                            .font(.caption).foregroundStyle(sourceTint(item.kind))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider().accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("aiEvidenceTimeline")
    }

    func evidenceTime(_ value: Date) -> String {
        if Calendar.current.isDateInToday(value) {
            return value.formatted(.dateTime.hour().minute().second().locale(locale))
        }
        return value.formatted(.dateTime.month().day().hour().minute().locale(locale))
    }

    func useSuggestion(_ question: String) {
        assistant.page = .conversation
        assistant.question = question
        questionFocused = true
    }

    var suggestions: some View {
        let questions = contextualQuestions
        return ViewThatFits(in: .horizontal) {
            // Measure the actual labels, including the menu only when questions overflow.
            ForEach(questions.indices.reversed(), id: \.self) { last in
                suggestionRow(questions, inlineCount: last + 1)
                    .fixedSize(horizontal: last > 0, vertical: true)
            }
        }
        .disabled(assistant.phase != .idle)
        .accessibilityIdentifier("aiSuggestedQuestions")
    }

    private var contextualQuestions: [String] {
        let existing = assistant.current.suggestedQuestions
        guard !workspace.showsAIWorkbench, let scope = assistant.scope, scope.mode == .resource,
              let item = workspace.visiblePageSuggestion?.item, item.source == scope.pod, let question = item.question,
              assistant.log == nil else { return existing }
        return [question] + existing.filter { $0 != question }
    }

    private func suggestionRow(_ questions: [String], inlineCount: Int) -> some View {
        let style = SuggestionStyle(tint: palette.reference, compact: assistant.page == .conversation)
        return HStack(spacing: style.compact ? 6 : 7) {
            ForEach(questions.prefix(inlineCount), id: \.self) { question in
                Button { propose(question) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.turn.down.left").imageScale(.small).accessibilityHidden(true)
                        Text(verbatim: question).multilineTextAlignment(.leading)
                    }
                    .modifier(style)
                }
                .buttonStyle(.plain)
                .help(question)
                #if DESKTOP_GUI_REGRESSION
                .background {
                    if question == questions.first {
                        DesktopGUIRegression.probe(.aiSuggestion, message: String(inlineCount))
                    } else if question == questions.last {
                        DesktopGUIRegression.probe(.aiLastSuggestion)
                    }
                }
                #endif
            }
            if questions.count > inlineCount {
                Menu {
                    ForEach(questions.dropFirst(inlineCount), id: \.self) { question in
                        Button(question) { propose(question) }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(studioText("更多"))
                        Image(systemName: "chevron.down").imageScale(.small).accessibilityHidden(true)
                    }
                    .modifier(style)
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.aiMoreSuggestions))
                #endif
            }
        }
    }

    private struct SuggestionStyle: ViewModifier {
        let tint: Color
        let compact: Bool

        func body(content: Content) -> some View {
            content
                .font(compact ? Typography.chatDetail : Typography.control)
                .foregroundStyle(tint)
                .padding(.horizontal, compact ? 8 : 10).padding(.vertical, compact ? 4 : 5)
                .frame(minHeight: compact ? 24 : 28)
                .background(tint.opacity(0.08), in: .rect(cornerRadius: compact ? 5 : 6))
                .contentShape(Rectangle())
        }
    }

    func propose(_ question: String) {
        if assistant.question.trimmed.isEmpty || assistant.question == question {
            useSuggestion(question)
        } else {
            suggestedDraft = question
        }
    }

    func sourceTint(_ kind: AIEvidence.Kind) -> Color {
        switch kind {
        case .status: palette.reference
        case .event: palette.configuration
        case .log: palette.network
        }
    }

    func sourceIcon(_ kind: AIEvidence.Kind) -> some View {
        let name = switch kind {
        case .status: "waveform.path"
        case .event: "exclamationmark.triangle"
        case .log: "doc.text"
        }
        return Image(systemName: name).foregroundStyle(sourceTint(kind)).accessibilityHidden(true)
    }

    func openCitation(_ source: AIEvidence, log: AILogEvidence?) {
        if source.kind == .log, let scope = assistant.scope, let log, workspace.revealAILog(log, scope: scope) {
            citation = nil
        } else {
            citation = .init(source: source, unavailable: source.kind == .log)
        }
    }

    func citationView(_ citation: Citation, scope: AIPodScope) -> some View {
        let source = citation.source
        return VStack(alignment: .leading, spacing: 8) {
            Label("\(source.id) · \(source.title)", systemImage: "doc.text.magnifyingglass").font(.headline)
            if source.truncated { Text(studioText("已截取")).foregroundStyle(.secondary) }
            ScrollView {
                Text(verbatim: source.text).font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 65, idealHeight: 150, maxHeight: 240)
            if citation.unavailable || sourceIssue {
                Text(studioText("原始证据当前不可定位，仍可查看采集快照。")).foregroundStyle(palette.warning)
            }
            HStack {
                if let log = citation.log, workspace.canRevealAIScope(scope) {
                    Button(studioText("定位原日志")) {
                        if workspace.revealAILog(log, scope: scope) { self.citation = nil }
                        else { sourceIssue = true }
                    }
                } else if scope.isPod && source.kind != .log && source.id != "R1" && !source.id.hasPrefix("A") && workspace.canRevealAIScope(scope) {
                    Button(studioText(source.kind == .event ? "打开 Pod 事件" : "打开 Pod 概览")) {
                        navigate(scope, tab: source.kind == .event ? .events : .overview)
                    }
                    .disabled(sourceTask != nil)
                    if sourceTask != nil { ProgressView().controlSize(.small) }
                }
                Spacer()
                Button(studioText("完成")) { self.citation = nil }
                #if DESKTOP_GUI_REGRESSION
                .background { DesktopGUIRegression.probe(.aiCitationDetail, message: source.id) { self.citation = nil } }
                #endif
            }
        }
        .padding(12)
        .frame(width: 360)
    }

    func cancelSourceNavigation() {
        sourceTask?.cancel()
        sourceTask = nil
        sourceIssue = false
    }
}
