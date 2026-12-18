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

private struct InvestigationAnswer<Content: View>: View {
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

struct DesktopAIAssistantPane: View {
    @ObservedObject var assistant: DesktopAIAssistant
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let openSettings: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale
    @FocusState private var questionFocused: Bool
    @State private var citation: Citation?
    @State private var sourceIssue = false
    @State private var sourceTask: Task<Void, Never>?
    @State private var showingAttachments = false
    @State private var request: Request?
    @State private var exporting = false
    @State private var report: AIDiagnosisReport?
    @State private var exportFailed = false
    @State private var selectionFailed = false
    @State private var suggestedDraft: String?

    private struct Citation: Identifiable {
        let id = UUID()
        let source: AIEvidence
        let unavailable: Bool
        var log: AILogEvidence? = nil
    }

    private struct Request: Identifiable {
        let id = UUID()
        let configuration: AIProviderConfiguration
        let preview: AIRequestPreview
        let historical: Bool
        let confirmation: Bool
    }

    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var configuration: AIProviderConfiguration? { workbench.preferences.aiProvider(for: workspace.connection) }
    private var latest: AIDiagnosisTurn? { assistant.turns.last }
    private var isPod: Bool { assistant.scope?.isPod == true }
    private var preview: AIRequestPreview? { configuration.flatMap { assistant.preview(for: $0) } }

    var body: some View {
        if let scope = assistant.scope {
            VStack(spacing: 0) {
                header(scope)
                Picker(studioText("AI 助手视图"), selection: $assistant.page) {
                    Label(studioText("诊断概览"), systemImage: "square.grid.2x2").tag(DesktopAIAssistant.Page.overview)
                    Label(studioText("对话"), systemImage: "bubble.left.and.bubble.right").tag(DesktopAIAssistant.Page.conversation)
                    Label(studioText("证据"), systemImage: "paperclip").tag(DesktopAIAssistant.Page.evidence)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, 12)
                .padding(.bottom, 5)
                Divider()
                content
                if !assistant.expired {
                    Divider()
                    composer
                }
            }
            .controlSize(.small)
            .accessibilityIdentifier("desktopAIAssistant")
            .popover(item: $citation, arrowEdge: .trailing) { citation in
                citationView(citation, scope: scope).onDisappear(perform: cancelSourceNavigation)
            }
            .sheet(item: $request) { requestView($0) }
            .onChange(of: configuration) { request = nil }
            .onChange(of: assistant.expired) { if assistant.expired { request = nil; showingAttachments = false } }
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
                Button(studioText("替换草稿")) { useSuggestion(value) }
            } message: { value in Text(verbatim: value) }
            .onChange(of: scope) {
                cancelSourceNavigation()
                citation = nil
                showingAttachments = false
                request = nil
                suggestedDraft = nil
                report = nil
                exporting = false
            }
            .onDisappear(perform: cancelSourceNavigation)
        } else {
            ContentUnavailableView {
                AIProviderLabel(title: configuration?.providerName ?? studioText("AI 助手"), brand: configuration?.brand)
            } description: {
                Text(studioText("选择支持诊断的资源，或附加已打开的容器日志。"))
            } actions: {
                if workspace.canAnalyzeInspectedPod {
                    Button(action: workspace.analyzeInspectedPod) {
                        AIProviderLabel(title: studioText("分析当前资源"), brand: configuration?.brand, fallback: "scope")
                    }
                }
                if configuration?.isReady != true {
                    Button(studioText("前往 AI 设置"), action: openSettings)
                }
            }
            .accessibilityIdentifier("desktopAIAssistant")
        }
    }

    private func header(_ scope: AIPodScope) -> some View {
        HStack(spacing: 8) {
            Image(systemName: scope.isPod ? "shippingbox" : "square.stack.3d.up")
                .font(.callout.weight(.medium))
                .foregroundStyle(palette.reference)
                .frame(width: 22, height: 22)
                .background(palette.reference.opacity(0.12), in: .rect(cornerRadius: 5))
                .accessibilityHidden(true)
            HStack(spacing: 6) {
                Text(verbatim: scope.resourceTitle + " " + scope.pod.name).font(.callout.weight(.semibold)).layoutPriority(1)
                let environment = [scope.connection.context.label, scope.pod.namespace, assistant.log?.container]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " / ")
                Text(verbatim: environment).font(.caption).foregroundStyle(.secondary)
            }
            .lineLimit(1).truncationMode(.middle)
            .help(scope.title)
            .accessibilityIdentifier("aiPodScope")
            Spacer(minLength: 0)
            if workspace.canAnalyzeInspectedPod {
                Button(action: workspace.analyzeInspectedPod) { AIProviderMark(brand: configuration?.brand, fallback: "scope") }
                    .help(studioText("分析当前资源")).accessibilityLabel(studioText("分析当前资源"))
                    .accessibilityIdentifier("aiAnalyzeInspectedPod")
            }
            if latest != nil {
                Button {
                    guard let text = assistant.report() else { return }
                    report = AIDiagnosisReport(text: text)
                    exporting = true
                } label: {
                    Label(studioText("仅导出最近一次诊断文本…"), systemImage: "square.and.arrow.up").labelStyle(.iconOnly)
                }
                .help(studioText("仅导出最近一次诊断文本…"))
                .accessibilityIdentifier("aiExportReport")
            }
            if !assistant.expired {
                Button(action: assistant.refresh) { Image(systemName: "arrow.clockwise") }
                    .disabled(assistant.phase != .idle)
                    .help(studioText("更新证据")).accessibilityLabel(studioText("更新证据"))
            }
            Button(action: openSettings) { Image(systemName: "gearshape") }
                .help(studioText("前往 AI 设置")).accessibilityLabel(studioText("前往 AI 设置"))
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12).padding(.vertical, 5)
    }

    private var content: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    notices
                    switch assistant.page {
                    case .overview: overview
                    case .conversation: conversation
                    case .evidence: evidencePage
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .id("aiContent")
            }
            .onChange(of: assistant.page, initial: true) {
                if assistant.page == .conversation, let latest, latest.failure?.status == "CrashLoopBackOff" {
                    scroll.scrollTo(latest.id, anchor: .top)
                } else if assistant.page == .conversation { scroll.scrollTo("aiConversationEnd", anchor: .bottom) }
                else { scroll.scrollTo("aiContent", anchor: .top) }
            }
            .onChange(of: latest?.id) {
                if assistant.page == .conversation, let id = latest?.id { scroll.scrollTo(id, anchor: .top) }
            }
            .onChange(of: assistant.issue) {
                if assistant.issue != nil { scroll.scrollTo("aiContent", anchor: .top) }
            }
            .onChange(of: assistant.phase) {
                if assistant.phase == .sending && assistant.page == .conversation {
                    scroll.scrollTo("aiConversationEnd", anchor: .bottom)
                } else if assistant.phase == .collecting || assistant.needsReview || assistant.issue != nil {
                    scroll.scrollTo("aiContent", anchor: .top)
                }
            }
        }
    }

    @ViewBuilder private var notices: some View {
        if assistant.expired {
            Label(studioText("工作台环境已切换。这份诊断只供查看。"), systemImage: "lock")
                .foregroundStyle(palette.warning)
        }
        if let issue = assistant.issue {
            Label(issue, systemImage: "exclamationmark.circle")
                .foregroundStyle(palette.warning)
                .accessibilityIdentifier("aiAssistantIssue")
        }
        if assistant.phase == .collecting || (assistant.phase == .sending && assistant.page != .conversation) {
            progress
        }
        if sourceIssue && citation == nil {
            Label(studioText("原资源当前不可用，仍可查看这份证据快照。"), systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(palette.warning)
        }
    }

    private var progress: some View {
        HStack {
            ProgressView().controlSize(.small)
            Text(assistant.progressText).font(.callout)
        }
        .accessibilityIdentifier("aiDiagnosisProgress")
    }

    private var overview: some View {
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
                if snapshot.warningCount == nil {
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
                    suggestions(snapshot)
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

    private func captureTime(_ snapshot: AIPodSnapshot) -> some View {
        TimelineView(.periodic(from: .now, by: 5)) { _ in
            let stale = assistant.isStale || assistant.needsReview
            Label(studioText("证据采集于 \(evidenceTime(snapshot.capturedAt))"), systemImage: stale ? "clock.badge.exclamationmark" : "clock")
                .font(.caption).monospacedDigit()
                .foregroundStyle(stale ? palette.warning : palette.muted)
                .help(stale ? studioText("建议刷新证据后再诊断。") : snapshot.capturedAt.formatted())
                .accessibilityIdentifier("aiEvidenceTime")
        }
    }

    private func localGuide(_ guide: DesktopPodTroubleshooting) -> some View {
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
    private func suggestedChecks(_ snapshot: AIPodSnapshot, turn: AIDiagnosisTurn?) -> [PodCheck] {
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

    private func canCheck(_ scope: AIPodScope, snapshot: AIPodSnapshot, turn: AIDiagnosisTurn?) -> Bool {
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

    @ViewBuilder private func podChecks(_ snapshot: AIPodSnapshot, turn: AIDiagnosisTurn? = nil) -> some View {
        if let scope = assistant.scope, scope.isPod {
            let checks = suggestedChecks(snapshot, turn: turn)
            TimelineView(.periodic(from: .now, by: 5)) { _ in
                if assistant.isStale && assistant.page == .conversation && !assistant.expired {
                    Button(studioText("更新证据"), action: assistant.refresh)
                        .disabled(assistant.phase != .idle)
                } else if !assistant.isStale, canCheck(scope, snapshot: snapshot, turn: turn) {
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
                    .disabled(sourceTask != nil || assistant.phase != .idle)
                    .accessibilityIdentifier("aiLocalCheck")
                }
            }
        }
    }

    private func runPodCheck(_ check: PodCheck?, scope: AIPodScope, snapshot: AIPodSnapshot, turn: AIDiagnosisTurn?) {
        guard sourceTask == nil, assistant.phase == .idle, !assistant.isStale,
              canCheck(scope, snapshot: snapshot, turn: turn) else { return }
        let session = workspace.crashLoop
        sourceIssue = false
        sourceTask = Task {
            defer { if !Task.isCancelled { sourceTask = nil } }
            let row = try? await DesktopResourceReader.row(scope.pod, in: scope.connection)
            guard !Task.isCancelled else { return }
            guard let row, let pod = row.pod, !snapshot.differs(from: row), !assistant.isStale,
                  assistant.phase == .idle, workspace.crashLoop === session,
                  canCheck(scope, snapshot: snapshot, turn: turn) else { sourceIssue = true; return }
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
        }
    }

    private func navigate(_ scope: AIPodScope, tab: DesktopInspectorTab) {
        guard sourceTask == nil else { return }
        sourceIssue = false
        sourceTask = Task {
            let opened = await workspace.revealAIPod(scope, tab: tab)
            guard !Task.isCancelled else { return }
            sourceTask = nil
            if opened { citation = nil } else { sourceIssue = true }
        }
    }

    private func metric(_ title: StudioMessage, value: String, icon: String, color: Color) -> some View {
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

    @ViewBuilder private var evidencePage: some View {
        if !assistant.expired {
            VStack(alignment: .leading, spacing: 6) {
                Label(studioText("当前集群的隐私设置"), systemImage: "lock.shield").font(.callout.weight(.semibold))
                if let connection = assistant.scope?.connection {
                    clusterProvider(connection)
                }
                Toggle(studioText("严格脱敏"), isOn: $assistant.strictPrivacy)
                    .accessibilityIdentifier("aiStrictPrivacy")
                Text(studioText("额外遮盖资源名称、IP 地址、域名和邮箱。发送前请核对请求内容。"))
                    .font(.caption).foregroundStyle(.secondary)
                Toggle(studioText("联网发送前确认"), isOn: $assistant.confirmExternal)
                    .accessibilityIdentifier("aiConfirmExternal")
                Toggle(studioText("仅允许离线 CLI"), isOn: $assistant.offlineOnly)
                    .accessibilityIdentifier("aiOfflineOnly")
            }
            .toggleStyle(.checkbox)
            .disabled(assistant.phase != .idle)
            Divider()
        }
        if let snapshot = assistant.snapshot {
            if !assistant.expired {
                attachmentOptions
                Divider()
            }
            evidenceTimeline(snapshot)
            if !assistant.expired && (latest != nil || !assistant.savedReports.isEmpty) {
                localHistory
            }
        } else if assistant.phase == .idle && !assistant.expired {
            Button(studioText("重新读取证据"), action: assistant.refresh)
        }
    }

    private var localHistory: some View {
        DisclosureGroup(studioText("本机诊断记录")) {
            VStack(alignment: .leading, spacing: 6) {
                Text(studioText("手动保留此资源最近 10 份脱敏报告。记录保存在本机偏好设置中，不会发送给模型。"))
                    .font(.caption).foregroundStyle(.secondary)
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

    @ViewBuilder private func clusterProvider(_ connection: DesktopConnection) -> some View {
        let id = workbench.preferences.aiClusterProviders?[AIPrivacyPolicy.key(connection)] ?? ""
        let choices = workbench.preferences.aiChoices
        Picker(studioText("本集群接入"), selection: Binding(get: { id }, set: { choice in
            selectionFailed = !workbench.selectAIProvider(choice, for: connection)
        })) {
            Text(studioText("跟随默认设置")).tag("")
            if !id.isEmpty && !choices.contains(where: { $0.selectionID == id }) {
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
        if selectionFailed {
            Text(AIModelError.saveFailed.localizedDescription).foregroundStyle(palette.warning)
        }
    }

    @ViewBuilder private var attachmentOptions: some View {
        Text(studioText("本轮附带证据")).font(.callout.weight(.semibold))
        ForEach(AIEvidence.Kind.allCases, id: \.self) { kind in
            attachment(kind)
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
                    .toggleStyle(.checkbox).disabled(assistant.phase != .idle)
                    .accessibilityIdentifier("aiIncludeHistory")
            }
            if let preview {
                if !assistant.turns.isEmpty {
                    Text(studioText("本轮会发送 \(preview.historyCount) 轮历史问答。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                requestNotices(preview)
                previewButton(configuration, preview: preview)
            }
        }
    }

    @ViewBuilder private func requestNotices(_ preview: AIRequestPreview) -> some View {
        if let issue = preview.issue {
            Label(issue, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(palette.warning)
        }
        ForEach(Array(preview.notices.enumerated()), id: \.offset) { notice in
            Text(verbatim: notice.element).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func findingLabel(_ provider: AIProviderConfiguration?) -> some View {
        AIProviderLabel(title: provider?.providerName ?? studioText("AI 诊断"), brand: provider?.brand)
            .font(.caption.weight(.semibold)).foregroundStyle(provider?.brand?.tint ?? palette.configuration)
    }

    private func evidenceTimeline(_ snapshot: AIPodSnapshot) -> some View {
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
                            Text(item.title).lineLimit(1).truncationMode(.middle)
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

    private func evidenceTime(_ value: Date) -> String {
        if Calendar.current.isDateInToday(value) {
            return value.formatted(.dateTime.hour().minute().second().locale(locale))
        }
        return value.formatted(.dateTime.month().day().hour().minute().locale(locale))
    }

    private var conversation: some View {
        VStack(alignment: .leading, spacing: 12) {
            if assistant.turns.isEmpty && assistant.phase != .sending {
                Label(studioText("从当前资源的状态、事件或日志开始提问。"), systemImage: "bubble.left.and.bubble.right")
                    .foregroundStyle(.secondary)
            }
            ForEach(assistant.turns) { turn in
                questionBubble(turn.input.question)
                answer(turn).id(turn.id)
            }
            if assistant.phase == .sending {
                questionBubble(preview?.input.question ?? assistant.questionPreview)
                progress
            } else if let snapshot = assistant.snapshot, !assistant.expired {
                suggestions(snapshot)
            }
            Color.clear.frame(height: 1).accessibilityHidden(true).id("aiConversationEnd")
        }
        .accessibilityIdentifier("aiConversation")
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.aiConversation))
        #endif
    }

    private func questionBubble(_ question: String) -> some View {
        Text(verbatim: question)
            .font(.callout)
            .textSelection(.enabled)
            .padding(8)
            .background(palette.reference.opacity(0.11), in: .rect(cornerRadius: 8))
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder private func answer(_ turn: AIDiagnosisTurn) -> some View {
        if let session = workspace.crashLoop, session.scope == assistant.scope, turn.input.capturedAt >= session.started {
            InvestigationAnswer(session: session, assistant: assistant, turn: turn) { check in
                answer(turn, check: check)
            }
        } else if turn.failure?.status == "CrashLoopBackOff" {
            EvidenceExpiryView(turn: turn) { now in
                answer(turn, check: assistant.crossCheck(turn, now: now))
            }
        } else {
            answer(turn, check: nil)
        }
    }

    private func answer(_ turn: AIDiagnosisTurn, check: CrashLoopCrossCheck?) -> some View {
        let diagnosis = turn.diagnosis
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                findingLabel(turn.configuration)
                Spacer()
                Text(evidenceTime(turn.input.capturedAt)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .help(turn.input.capturedAt.formatted())
            }
            if check == nil && (turn.historical || turn.input.capturedAt != assistant.snapshot?.capturedAt || assistant.isStale) {
                Label(studioText("结论来自较早的证据"), systemImage: "clock")
                    .font(.caption).foregroundStyle(palette.warning)
            }
            Text(verbatim: diagnosis.summary).font(.callout.weight(.semibold))
                .accessibilityIdentifier("aiDiagnosisSummary")
            if let item = check?.items.first(where: { $0.kind == .summary }) { verdict(item) }
            references(turn)
            findings("AI 观察", symbol: "eye", entries: diagnosis.observations, turn: turn, check: check, kind: .observation)
            findings("可能原因", symbol: "questionmark.circle", entries: diagnosis.hypotheses, turn: turn, check: check, kind: .hypothesis)
            if let missing = diagnosis.missingInformation, !missing.isEmpty {
                Label(missing, systemImage: "info.circle").foregroundStyle(palette.warning)
            }
            steps("下一步", symbol: "arrow.turn.down.right", values: diagnosis.nextSteps)
            if latest?.id == turn.id, let snapshot = assistant.snapshot,
               check?.items.contains(where: { $0.verdict == .conflict || $0.verdict == .stale }) != true {
                podChecks(snapshot, turn: turn)
            }
            steps("怎么确认恢复", symbol: "checkmark.circle", values: diagnosis.recoveryChecks ?? [])
        }
        .textSelection(.enabled)
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: .rect(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border) }
    }

    private func verdict(_ item: CrashLoopCrossCheck.Item) -> some View {
        let style: (String, Color) = switch item.verdict {
        case .supported: ("checkmark.circle", palette.reference)
        case .conflict: ("exclamationmark.triangle.fill", palette.critical)
        case .insufficient: ("questionmark.circle", palette.warning)
        case .stale: ("clock", palette.muted)
        }
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Label(item.verdict.label, systemImage: style.0)
                .fontWeight(.semibold).foregroundStyle(style.1).layoutPriority(1)
            Text(verbatim: item.reason).foregroundStyle(.secondary)
        }
        .font(.caption).fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("aiCheck.\(item.id)")
        #if DESKTOP_GUI_REGRESSION
        .background { DesktopGUIRegression.probe(.aiCheck(item.id), message: String(describing: item.verdict)) }
        #endif
    }

    @ViewBuilder private func findings(_ title: StudioMessage, symbol: String, entries: [AIDiagnosis.Finding]?,
                                        turn: AIDiagnosisTurn, check: CrashLoopCrossCheck?, kind: CrashLoopCrossCheck.Kind) -> some View {
        if let entries, !entries.isEmpty {
            Divider().accessibilityHidden(true)
            Label(studioText(title), systemImage: symbol)
                .font(.caption.weight(.semibold)).foregroundStyle(palette.reference)
            ForEach(Array(entries.enumerated()), id: \.offset) { finding in
                Text(verbatim: finding.element.text).font(.callout)
                if let item = check?.items.first(where: { $0.kind == kind && $0.index == finding.offset }) {
                    verdict(item)
                }
                references(turn, ids: finding.element.evidenceIDs)
            }
        }
    }

    @ViewBuilder private func steps(_ title: StudioMessage, symbol: String, values: [String]) -> some View {
        if !values.isEmpty {
            Divider().accessibilityHidden(true)
            Label(studioText(title), systemImage: symbol)
                .font(.caption.weight(.semibold)).foregroundStyle(palette.reference)
            ForEach(Array(values.enumerated()), id: \.offset) { step in
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if values.count > 1 { Text(verbatim: "\(step.offset + 1).").foregroundStyle(.secondary).monospacedDigit() }
                    Text(verbatim: step.element)
                }
                .font(.callout)
            }
        }
    }

    private func references(_ turn: AIDiagnosisTurn, ids: [String]? = nil) -> some View {
        let sources = (ids ?? turn.diagnosis.evidenceIDs).compactMap { id in turn.input.evidence.first { $0.id == id } }
        // Keep the small set of citations mounted when the conversation scrolls to a new answer.
        return WorkloadFilterLayout {
            ForEach(sources) { item in
                Button { openCitation(item, log: turn.log) } label: {
                    HStack(spacing: 4) {
                        sourceIcon(item.kind)
                        Text((item.id == "R1" && isPod ? studioText("修订") : (item.kind == .status && !isPod ? item.title : item.kind.title)) + " " + item.id)
                            .frame(maxWidth: 160, alignment: .leading)
                    }
                    .font(.caption).lineLimit(1).minimumScaleFactor(0.7)
                    .padding(.horizontal, 5).padding(.vertical, 4)
                    .background(sourceTint(item.kind).opacity(0.12), in: .rect(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .foregroundStyle(sourceTint(item.kind))
                .help(item.title)
                .accessibilityIdentifier("aiCitation.\(item.id)")
                #if DESKTOP_GUI_REGRESSION
                .background {
                    DesktopGUIRegression.probe(.aiCitation(turn.id, item.id)) { openCitation(item, log: turn.log) }
                }
                #endif
            }
        }
    }

    private func useSuggestion(_ question: String) {
        assistant.page = .conversation
        assistant.question = question
        questionFocused = true
    }

    private func suggestions(_ snapshot: AIPodSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(snapshot.suggestedQuestions, id: \.self) { question in
                Button {
                    if assistant.question.trimmed.isEmpty || assistant.question == question {
                        useSuggestion(question)
                    } else {
                        suggestedDraft = question
                    }
                } label: {
                    HStack {
                        Image(systemName: "bubble.left")
                        Text(verbatim: question).multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.right")
                    }
                    .padding(6)
                    .foregroundStyle(palette.reference)
                    .background(palette.reference.opacity(0.10), in: .rect(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(assistant.phase != .idle)
            }
        }
        .accessibilityIdentifier("aiSuggestedQuestions")
    }

    private func sourceTint(_ kind: AIEvidence.Kind) -> Color {
        switch kind {
        case .status: palette.reference
        case .event: palette.configuration
        case .log: palette.network
        }
    }

    private func sourceIcon(_ kind: AIEvidence.Kind) -> some View {
        let name = switch kind {
        case .status: "waveform.path"
        case .event: "exclamationmark.triangle"
        case .log: "doc.text"
        }
        return Image(systemName: name).foregroundStyle(sourceTint(kind)).accessibilityHidden(true)
    }

    private var composer: some View {
        let draft = preview
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                Button { showingAttachments.toggle() } label: {
                    Label(studioText("\(draft?.input.evidence.count ?? assistant.evidence.count) 项证据"), systemImage: "paperclip")
                }
                .buttonStyle(.borderless)
                .disabled(assistant.snapshot == nil)
                .popover(isPresented: $showingAttachments, arrowEdge: .top) { attachments }
                .fixedSize()
                if let configuration, let draft {
                    previewButton(configuration, preview: draft, compact: true)
                }
                Spacer(minLength: 2)
                destination
            }
            .font(.caption)
            HStack(alignment: .bottom, spacing: 6) {
                TextField(studioText("继续询问这个资源…"), text: $assistant.question, axis: .vertical)
                    .lineLimit(1...2)
                    .textFieldStyle(.roundedBorder)
                    .focused($questionFocused)
                    .disabled(assistant.phase == .sending)
                    .accessibilityIdentifier("aiQuestion")
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.aiComposer))
        #endif
                if assistant.phase != .idle {
                    Button(studioText("停止等待"), action: assistant.cancel)
                } else if let configuration, configuration.isReady, !(assistant.offlineOnly && configuration.mode != .cli) {
                    if assistant.needsReview {
                        Button(studioText("更新证据"), action: assistant.refresh)
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("aiReviewRefresh")
                    }
                    sendButton(configuration, draft: draft)
                } else {
                    Button(studioText("前往 AI 设置"), action: openSettings).buttonStyle(.borderedProminent)
                }
            }
            if let warning = composerWarning(draft) {
                Text(verbatim: warning).font(.caption).foregroundStyle(palette.warning)
                    .lineLimit(2).help(warning).accessibilityIdentifier("aiRequestWarning")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(palette.surface)
    }

    private func composerWarning(_ draft: AIRequestPreview?) -> String? {
        if assistant.questionTooLong { return studioText("问题太长，请缩短后再发送。") }
        if let issue = draft?.issue { return issue }
        if let draft, draft.input.evidence.isEmpty { return studioText("请至少选择一项证据。") }
        if let draft, draft.input.question != assistant.question.trimmed {
            return studioText("问题中的敏感内容已遮盖：\(draft.input.question)")
        }
        if let draft, draft.input.evidence.count < assistant.evidence.count {
            return studioText("已精简请求，请核对完整预览。")
        }
        if !assistant.excluded.contains(.log), let warning = assistant.snapshot?.logNotices.first { return warning }
        if let draft, let notice = draft.notices.last,
           (draft.input.logCapturedAt != nil || draft.historyCount < assistant.turns.count) {
            return notice
        }
        return nil
    }

    private func sendButton(_ configuration: AIProviderConfiguration, draft: AIRequestPreview?) -> some View {
        let historical = assistant.needsReview
        let title = historical ? studioText("分析原快照")
            : studioText(configuration.mode == .cli ? "运行本地诊断" : "发送给模型")
        return Button {
            guard let draft, draft.canSend else { return }
            if draft.requiresConfirmation {
                request = .init(configuration: configuration, preview: draft, historical: historical, confirmation: true)
            } else if historical {
                assistant.sendHistorical(configuration: configuration)
            } else {
                assistant.send(configuration: configuration)
            }
        } label: {
            AIProviderLabel(title: title, brand: configuration.brand, fallback: "arrow.up")
                .lineLimit(1).fixedSize()
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(historical ? nil : KeyboardShortcut(.return, modifiers: .command))
        .disabled(draft?.canSend != true || assistant.questionTooLong)
        .accessibilityIdentifier("aiSend")
    }

    private func previewButton(_ configuration: AIProviderConfiguration, preview: AIRequestPreview, compact: Bool = false) -> some View {
        let budget = String(format: "%.1f / %d KiB", Double(preview.byteCount) / 1024, AIModelLimits.request / 1024)
        return Button {
            showingAttachments = false
            request = .init(configuration: configuration, preview: preview, historical: assistant.needsReview, confirmation: false)
        } label: {
            Label(compact ? budget : studioText("预览完整请求"), systemImage: "eye")
                .lineLimit(1).monospacedDigit()
                .foregroundStyle(preview.fits ? palette.reference : palette.critical)
        }
        .buttonStyle(.borderless)
        .fixedSize()
        .help(studioText("预览完整请求") + " · " + budget)
        .accessibilityLabel(studioText("预览完整请求"))
        .accessibilityValue(budget)
        .accessibilityIdentifier("aiRequestPreview")
    }

    private func requestView(_ item: Request) -> some View {
        let draft = item.preview
        return VStack(alignment: .leading, spacing: 10) {
            Text(studioText(item.confirmation ? "确认发送内容" : "预览完整请求")).font(.headline)
            destinationDetails(item.configuration)
            HStack {
                Text(studioText("\(draft.input.evidence.count) 项证据"))
                Text(studioText("本轮会发送 \(draft.historyCount) 轮历史问答。"))
                Spacer()
                Text(verbatim: "\(draft.byteCount) / \(AIModelLimits.request) B").monospacedDigit()
                    .foregroundStyle(draft.fits ? palette.muted : palette.critical)
            }
            .font(.caption)
            if item.historical {
                Label(studioText("分析原快照"), systemImage: "clock.badge.exclamationmark").foregroundStyle(palette.warning)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    requestNotices(draft)
                    ForEach(Array(draft.messages.enumerated()), id: \.offset) { entry in
                        Text(verbatim: entry.element.role.uppercased()).font(.caption.weight(.semibold)).foregroundStyle(palette.reference)
                        Text(verbatim: entry.element.content).font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        Divider()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
            .background(palette.surface, in: .rect(cornerRadius: 7))
            HStack {
                Spacer()
                Button(studioText(item.confirmation ? "取消" : "完成")) { request = nil }
                    .keyboardShortcut(.cancelAction)
                if item.confirmation {
                    Button(studioText(item.configuration.mode == .cli ? "运行本地诊断" : "确认发送")) {
                        request = nil
                        guard configuration == item.configuration else { return }
                        assistant.sendConfirmed(configuration: item.configuration, historical: item.historical, preview: draft)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.canSend || assistant.phase != .idle || configuration != item.configuration)
                    .accessibilityIdentifier("aiConfirmSend")
                }
            }
        }
        .padding(16)
        .frame(width: 540, height: 420)
        .accessibilityIdentifier("aiCompleteRequest")
    }

    @ViewBuilder private var destination: some View {
        switch configuration {
        case .api(let api):
            AIProviderLabel(title: studioText("发送至 \(configuration?.providerName ?? api.endpoint.host ?? api.endpoint.absoluteString) · \(api.model)"),
                            brand: configuration?.brand, fallback: "network")
                .lineLimit(1).truncationMode(.middle)
                .help(api.endpoint.absoluteString + " · " + api.model).accessibilityIdentifier("aiDestination")
        case .cli(let cli):
            Label(studioText("离线 CLI"), systemImage: "terminal")
                .help(cli.executable.path).accessibilityIdentifier("aiDestination")
        case .agentCLI(let cli):
            AIProviderLabel(title: studioText("通过 \(cli.tool.title) 联网"), brand: cli.tool.brand)
                .help(cli.path).accessibilityIdentifier("aiDestination")
        case nil: EmptyView()
        }
    }

    @ViewBuilder private func destinationDetails(_ configuration: AIProviderConfiguration) -> some View {
        switch configuration {
        case .api(let api):
            AIProviderLabel(title: studioText("发送至 \(api.endpoint.absoluteString) · \(api.model)"),
                            brand: configuration.brand, fallback: "network").textSelection(.enabled)
        case .cli(let cli):
            Text(studioText("交给本地 CLI \(cli.executable.path)")).textSelection(.enabled)
            if let model = cli.modelFile {
                Text(studioText("本地模型 \(model.lastPathComponent)")).help(model.path)
            }
        case .agentCLI(let cli):
            AIProviderLabel(title: studioText("通过 \(cli.tool.title) 发送给模型服务"), brand: cli.tool.brand)
            Text(verbatim: cli.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    private var attachments: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let configuration { destinationDetails(configuration) }
                attachmentOptions
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .frame(width: 340)
        .frame(idealHeight: 235, maxHeight: 320)
    }

    @ViewBuilder private func attachment(_ kind: AIEvidence.Kind) -> some View {
        let active = !assistant.excluded.contains(kind)
        let evidence = active ? preview?.input.evidence ?? assistant.evidence : assistant.snapshot?.evidence ?? []
        let items = evidence.filter { $0.kind == kind }
        if !items.isEmpty {
            HStack {
                sourceIcon(kind)
                Toggle(isOn: Binding(get: { !assistant.excluded.contains(kind) }, set: {
                    if $0 { assistant.excluded.remove(kind) } else { assistant.excluded.insert(kind) }
                })) {
                    let label = kind == .event ? kind.title : items.map(\.title).joined(separator: " · ")
                    Text(label).lineLimit(2).help(label)
                }
                .toggleStyle(.checkbox)
                .disabled(assistant.phase != .idle)
                .accessibilityIdentifier("aiIncludeEvidence.\(kind.rawValue)")
                Spacer(minLength: 0)
                if kind == .event { Text(studioText("\(items.count) 条")).foregroundStyle(.secondary) }
                Menu(studioText("预览")) {
                    ForEach(items) { item in
                        Button("\(item.id) · \(item.title)") {
                            showingAttachments = false
                            citation = .init(source: item, unavailable: false, log: item.kind == .log ? assistant.log : nil)
                        }
                    }
                }
                .fixedSize()
                .accessibilityIdentifier("aiPreviewEvidence.\(kind.rawValue)")
            }
        }
    }



    private func openCitation(_ source: AIEvidence, log: AILogEvidence?) {
        if source.kind == .log, let scope = assistant.scope, let log, workspace.revealAILog(log, scope: scope) {
            citation = nil
        } else {
            citation = .init(source: source, unavailable: source.kind == .log && log?.exit == nil)
        }
    }

    private func citationView(_ citation: Citation, scope: AIPodScope) -> some View {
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
                } else if scope.isPod && source.kind != .log && source.id != "R1" && workspace.canRevealAIScope(scope) {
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

    private func cancelSourceNavigation() {
        sourceTask?.cancel()
        sourceTask = nil
        sourceIssue = false
    }
}
