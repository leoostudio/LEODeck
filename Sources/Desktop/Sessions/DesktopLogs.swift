import AppKit
import SwiftUI
import UniformTypeIdentifiers

private struct DesktopLogFile: FileDocument {
    static let readableContentTypes: [UTType] = [.plainText]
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

private extension DesktopLogSession {
    var logModeTitle: String {
        if isGroup { return groupLive ? studioText("实时跟踪") : studioText("日志快照") }
        return previous ? studioText("上次日志") : studioText("当前日志")
    }

    var receiveActionTitle: String {
        if running { return studioText("停止接收") }
        if isGroup && !groupLive { return studioText("刷新快照") }
        return previous ? studioText("重新读取") : studioText("重新连接")
    }

    var exportName: String {
        guard isGroup else { return target.name + ".log" }
        let name = groupOwners.count == 1 ? target.name : "deployments"
        return String(("group-" + target.namespace + "-" + name).prefix(240)) + ".log"
    }
}

struct DesktopLogConnectionMark: View {
    @ObservedObject var session: DesktopLogSession
    var compact = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let (symbol, tint) = appearance(in: palette)
        let title = session.connectionIssue?.title ?? session.status
        if compact {
            if session.running || session.connectionIssue != nil {
                DesktopSessionStatusMark(title: title, tint: tint, symbol: symbol, compact: true)
            }
        } else if session.connectionIssue != nil {
            DesktopSessionStatusNotice(title: title, symbol: symbol, tint: tint, detail: session.diagnostics)
        } else {
            DesktopSessionStatusMark(title: title, tint: tint, symbol: symbol)
            if let diagnostic = session.diagnostics {
                DesktopSessionStatusNotice(title: studioText("诊断信息"), symbol: "info.circle", tint: palette.reference, detail: diagnostic)
            }
        }
    }

    private func appearance(in palette: WorkbenchPalette) -> (String, Color) {
        if session.isGroup {
            if let issue = session.connectionIssue {
                return (issue.severity == .failure ? "exclamationmark.octagon" : "exclamationmark.triangle",
                        palette.color(for: issue.severity))
            }
            if session.state == .finished { return ("checkmark.circle", palette.positive) }
        }
        return switch session.state {
        case .waiting: ("clock", palette.muted)
        case .connecting, .readingPrevious: ("circle.dotted", palette.reference)
        case .following: ("waveform", palette.positive)
        case .previousFinished: ("checkmark.circle", palette.positive)
        case .stopped, .finished: ("stop.circle", palette.muted)
        case .scopeChanged, .previousUnavailable: ("exclamationmark.triangle", palette.warning)
        case .readFailed, .permissionDenied, .interrupted: ("exclamationmark.octagon", palette.critical)
        }
    }
}

struct DesktopLogSessionTab: View {
    @ObservedObject var session: DesktopLogSession
    let selected: Bool
    let select: () -> Void
    let close: () -> Void
    @Environment(\.colorScheme) private var scheme

    private var groupDetail: String? {
        guard session.isGroup else { return nil }
        let kind = session.target.kind.title
        let owners = session.groupOwners
        guard owners.count > 1 else { return kind }
        let names = owners.prefix(4).map(\.name).joined(separator: ", ")
        return kind + " (\(owners.count)) · " + names + (owners.count > 4 ? "…" : "")
    }

    var body: some View {
        let count = session.groupSnapshot?.pods.count
        let detail = [session.isGroup ? studioText("组日志") : nil, session.scopeTitle,
                      groupDetail, count.map { studioText("\($0.formatted()) 个 Pod") }, session.logModeTitle, session.status]
            .compactMap { $0 }.joined(separator: " · ")
        HStack(spacing: 4) {
            Button(action: select) {
                HStack(spacing: 4) {
                    DesktopLogConnectionMark(session: session, compact: true)
                    if session.isGroup {
                        Label(count?.formatted() ?? "…", systemImage: "square.stack.3d.up")
                            .labelStyle(.titleAndIcon).monospacedDigit().fixedSize()
                            .foregroundStyle(WorkbenchPalette(scheme: scheme).reference)
                    }
                    Text(session.isGroup ? session.groupTitle : session.target.name)
                        .fontWeight(selected ? .semibold : .regular).truncationMode(.middle)
                    if session.previous { Text(studioText("上次")).foregroundStyle(.secondary).fixedSize() }
                }
                .lineLimit(1)
                .frame(maxWidth: 185, alignment: .leading)
                .padding(.vertical, 4)
            }
            .help(detail)
            .accessibilityLabel(detail)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier(session.isGroup ? "desktopGroupLogSessionTab" : "desktopLogSessionTab")

            Button(action: close) {
                Label(studioText("关闭日志会话"), systemImage: "xmark").labelStyle(.iconOnly).padding(3)
            }
            .foregroundStyle(.secondary)
            .help(studioText("关闭日志会话") + " · " + session.scopeTitle)
            .accessibilityLabel(studioText("关闭日志会话") + " · " + session.scopeTitle)
            .accessibilityIdentifier(session.isGroup ? "desktopGroupLogSessionClose" : "desktopLogSessionClose")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 5)
        .background(selected ? WorkbenchPalette(scheme: scheme).reference.opacity(0.14) : .clear,
                    in: .rect(cornerRadius: 5))
    }
}

private struct DesktopGroupLogSourceMenu: View {
    @ObservedObject var session: DesktopLogSession
    let open: (String) -> Void

    var body: some View {
        let all = studioText("全部 Pod")
        let current = session.groupPod ?? session.groupRevision
        let pods = session.groupSnapshot?.podNames ?? []
        let revisions = session.groupRevisions
        let missing = session.groupSnapshot != nil && (session.groupPod.map { !pods.contains($0) }
            ?? session.groupRevision.map { !revisions.contains($0) } ?? false)
        let title = (current ?? all) + (missing ? " · " + studioText("不可用") : "")
        Menu {
            Button { session.selectGroupPod(nil) } label: {
                sourceName(all, selected: current == nil)
            }
            if revisions.count > 1 || session.groupRevision != nil {
                Section(studioText("修订版本")) {
                    ForEach(revisions, id: \.self) { revision in
                        Button { session.selectGroupRevision(revision) } label: {
                            sourceName(revision, selected: session.groupRevision == revision)
                        }
                    }
                }
            }
            Section("Pods") {
                ForEach(pods, id: \.self) { name in
                    Button { session.selectGroupPod(name) } label: {
                        sourceName(name, selected: session.groupPod == name)
                    }
                }
            }
        } label: {
            Text(title).lineLimit(1).truncationMode(.middle)
        }
        .menuStyle(.borderlessButton)
        .frame(minWidth: 65, idealWidth: 112, maxWidth: 145)
        .disabled(pods.isEmpty && current == nil)
        .accessibilityLabel(studioText("日志来源"))
        .accessibilityValue(title)
        .accessibilityIdentifier("desktopGroupLogSource")
        .help(studioText("当前来源：\(title)"))
        if let pod = session.groupPod {
            Button { open(pod) } label: {
                Label(studioText("打开单 Pod 日志"), systemImage: "arrow.up.forward.square").labelStyle(.iconOnly)
            }
            .disabled(!session.isInScope || !pods.contains(pod))
            .help(studioText("打开单 Pod 日志") + " · " + pod)
            .accessibilityIdentifier("desktopGroupLogOpenPod")
        }
    }

    @ViewBuilder private func sourceName(_ name: String, selected: Bool) -> some View {
        if selected { Label(name, systemImage: "checkmark") }
        else { Text(name) }
    }
}

/// Only a blocked request needs to refresh when another window gains or releases streams.
private struct DesktopGroupCapacityNotice: View {
    @ObservedObject var session: DesktopLogSession
    @ObservedObject private var usage = DesktopGroupLogUsage.shared
    let expanded: Bool
    let dismiss: (() -> Void)?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let hint = session.liveCapacityHint(used: usage.used) {
            let palette = WorkbenchPalette(scheme: scheme)
            let tint = hint.shortfall > 0 ? palette.warning : palette.reference
            Group {
                if expanded {
                    DesktopSessionIssueDetails(title: hint.text, detail: session.diagnostics, tint: tint, dismiss: dismiss)
                } else {
                    let detail = session.groupLive ? session.groupSnapshot?.failures.first : studioText("仍显示上次快照")
                    let message = hint.text + (detail.map { " · " + $0 } ?? "")
                    Text(message).foregroundStyle(tint)
                        .lineLimit(3).textSelection(.enabled)
                        .help(message)
                        .accessibilityIdentifier("desktopLogConnectionIssue")
                }
            }
            #if DESKTOP_GUI_REGRESSION
            .background { DesktopGUIRegression.probe(.groupShortfall(session.id), message: hint.text) }
            #endif
        }
    }
}

enum LogAction: CaseIterable {
    case explain, attach, diagnose, compare, followUp

    var title: String {
        switch self {
        case .explain: studioText("用 AI 解释所选日志")
        case .attach: studioText("添加到当前诊断")
        case .diagnose: studioText("分析相关 Pod")
        case .compare: studioText("对比上次实例日志")
        case .followUp: studioText("根据错误继续追问")
        }
    }
}

struct DesktopLogView<SessionTabs: View>: View {
    @ObservedObject var session: DesktopLogSession
    @Binding var colorMode: PodLogColorMode
    let findRequest: Int
    let searchFocusChanged: (Bool) -> Void
    let attachLog: ((AILogEvidence) -> Void)?
    var logAction: ((AILogEvidence, LogAction) -> Void)? = nil
    let aiFocus: DesktopAIFocus
    @Environment(\.desktopGuidanceEnabled) private var guidance
    var canAppend = false
    @AppStorage(AIEvidenceText.customKeysDefaultsKey) private var logPrivacyKeys = ""
    @State private var comparison: LogComparison?
    private struct LogComparison: Identifiable {
        let id = UUID()
        let selection: AILogEvidence
        let previous: AILogEvidence
    }
    var strictPrivacy = false
    var issueToReveal: DesktopLogSession.Issue?
    var dismissIssue: (() -> Void)?
    let manageGroupUsage: () -> Void
    let openGroupPod: (String) -> Void
    @ViewBuilder let sessionTabs: () -> SessionTabs
    @Environment(\.colorScheme) private var scheme
    @FocusState private var searchFocused: Bool
    @State private var nextMatch = 0
    @State private var jump = 0
    @State private var exporting = false
    @State private var exportFile: DesktopLogFile?
    @State private var selection: ConsoleTextView.Selection?
    @State private var preparing: Task<Void, Never>?
    @State private var attachmentIssue: String?

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    var body: some View {
        let group = guidance ? session.groupSnapshot?.guidance(id: session.id, output: session.outputID,
                                                               pod: session.groupPod, revision: session.groupRevision) : nil
        return logContent
            .onChange(of: group, initial: true) { old, current in
                guard let current else {
                    if aiFocus.group?.id == session.id { aiFocus.group = nil }
                    return
                }
                aiFocus.group = current
                if old?.pod != current.pod || old?.revision != current.revision { aiFocus.log = session.id }
            }
            .onDisappear { if aiFocus.group?.id == session.id { aiFocus.group = nil } }
    }

    private var logContent: some View {
        logSelection
            .onChange(of: findRequest) { searchFocused = true }
            .onChange(of: searchFocused) { searchFocusChanged(searchFocused) }
            .onChange(of: session.outputID) { cancelAttachment(); selection = nil }
            .onChange(of: attachLog == nil) { cancelAttachment() }
            .onChange(of: strictPrivacy) { cancelAttachment() }
            .onChange(of: logPrivacyKeys) { cancelAttachment() }
            .onDisappear(perform: leaveLog)
            .fileExporter(isPresented: $exporting, document: exportFile, contentType: .plainText,
                          defaultFilename: session.exportName) { result in
                exportFile = nil
                if case .failure(let error) = result { session.exportError = error.localizedDescription }
                else { session.exportError = nil }
            }
    }

    private func leaveLog() {
        if aiFocus.visibleLog?.id == session.id { aiFocus.visibleLog = nil }
        searchFocusChanged(false)
        cancelAttachment()
    }

    private var logSelection: some View {
        logDisplay
            .onChange(of: session.container) { selection = nil }
            .onChange(of: session.previous) { selection = nil }
            .onChange(of: session.range) { selection = nil }
            .onChange(of: session.timestampMode) { cancelAttachment(); session.clearCitation(); selection = nil }
            .onChange(of: session.regularExpression) { cancelAttachment(); session.clearCitation(); selection = nil }
            .onChange(of: session.matchingLinesOnly) { cancelAttachment(); session.clearCitation(); selection = nil }
            .onChange(of: session.invertMatches) { cancelAttachment(); session.clearCitation(); selection = nil }
    }

    private var logDisplay: some View {
        let source = session.aiSource
        let presentation = session.presentation
        let term = session.search.trimmed
        let showingCitation = session.citation != nil
        let filtering = presentation.filteredText != nil && !showingCitation
        let shown = showingCitation ? session.output : presentation.filteredText ?? presentation.text
        let selectedLog = selection.flatMap { selection in
            Range(selection.range, in: shown).flatMap { shown[$0] == selection.text ? selection : nil }
        }
        let citationRanges = session.citationRanges
        let outputID = session.outputID
        let focus = DesktopAIFocus.Log(id: session.id, output: outputID, container: session.container,
                                       previous: session.previous, selection: selectedLog?.range,
                                       state: session.state, empty: session.output.isEmpty, truncated: session.truncated,
                                       selectedSource: selectedLog.map {
                                           .init(range: $0.range, fingerprint: $0.text.hashValue, offset: source.offset)
                                       })
        let citationID = session.citation?.id
        let active = presentation.index(for: session.matchAnchor)
        let display = shown.isEmpty && filtering ? studioText("没有匹配的日志") : shown
        let position = showingCitation || shown.isEmpty ? nil : filtering ? presentation.filteredPosition : presentation.position

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                sessionTabs()
                if preparing != nil {
                    ProgressView().controlSize(.small)
                    Button(studioText("取消"), action: cancelAttachment).buttonStyle(.link)
                } else if let selectedLog, let attachLog {
                    Button {
                        prepare(.init(source: source, portion: .selection, shown: shown,
                                      matchingLines: filtering ? presentation.matchingLines : nil,
                                      selection: (selectedLog.text, selectedLog.range), strict: strictPrivacy), attachLog)
                    } label: {
                        Label(studioText("附加选中日志到诊断"), systemImage: "paperclip")
                            .labelStyle(.iconOnly)
                    }
                    .help(studioText("附加选中日志到诊断"))
                    .accessibilityIdentifier("desktopAttachSelectionToAssistant")
                    .buttonStyle(.borderless)
                }
                logSettings(source: source, shown: shown, selectedLog: selectedLog, filtered: filtering,
                            sourceMatches: presentation.matchingLines)
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(palette.surface)
            Divider()

            VStack(alignment: .leading, spacing: 6) {
                searchBar(presentation, active: active, hasTerm: !term.isEmpty)
                if let attachmentIssue {
                    HStack {
                        Label(attachmentIssue, systemImage: "exclamationmark.circle").foregroundStyle(palette.warning)
                        Spacer()
                        Button(studioText("关闭")) { self.attachmentIssue = nil }.buttonStyle(.link)
                    }
                    .font(.caption)
                }
                if session.hasClusterAlreadyExists { clusterAlreadyExistsNotice }
                if showingCitation { citationNotice(found: citationRanges != nil) }
                ConsoleTextView(text: display, search: "",
                                wraps: session.wrap, followsTail: session.followTail,
                                jump: jump, nextMatch: nextMatch, colorMode: shown.isEmpty ? .plain : colorMode,
                                scrollIdentifier: "desktopLogConsole",
                                consolePressed: { if guidance { aiFocus.log = session.id } },
                                selectionChanged: { selection = $0 }, citationID: citationID,
                                citationRanges: citationRanges ?? [],
                                logSearchID: showingCitation || term.isEmpty ? nil : presentation.searchID,
                                logHits: showingCitation ? [] : presentation.hits,
                                focusedHit: showingCitation ? nil : active.map { presentation.hits[$0].range },
                                logPosition: position,
                                restoreScrollOrigin: session.consoleOrigin, saveScrollOrigin: { origin in
                    guard session.outputID == outputID, session.citation?.id == citationID else { return }
                    session.consoleOrigin = origin
                }, openLogPod: session.isGroup ? openGroupPod : nil,
                   selectionCommands: logCommands(source, shown: shown, lines: filtering ? presentation.matchingLines : nil)) {
                    session.followTail = false
                }
                .accessibilityIdentifier("desktopLogOutput")
                .overlay(alignment: .topLeading) {
                    if display.isEmpty {
                        Text(emptyLogTitle).font(.caption).foregroundStyle(palette.muted)
                            .padding(8).allowsHitTesting(false)
                    }
                }
                .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 6))
                .clipShape(.rect(cornerRadius: 6))
                footer
            }
            .padding(8)
        }
        .controlSize(.small)
        .sheet(item: $comparison) { pair in
            VStack(alignment: .leading, spacing: 10) {
                Text(studioText("对比上次实例日志")).font(.headline)
                Text(verbatim: pair.selection.container + " · " + (pair.previous.exit?.finished ?? ""))
                HStack {
                    logExcerpt(studioText("所选日志"), pair.selection)
                    logExcerpt(studioText("上次实例"), pair.previous)
                }
                HStack {
                    Text(studioText("只在本机对比，不发送给模型。")).foregroundStyle(.secondary)
                    Spacer()
                    Button(studioText("完成")) { comparison = nil }.keyboardShortcut(.cancelAction)
                }
            }.padding().frame(minWidth: 540, idealWidth: 720, minHeight: 310, idealHeight: 420)
        }
        .onChange(of: session.search) {
            cancelAttachment()
            session.clearCitation()
            if !session.search.isEmpty { session.followTail = false }
        }
        .onChange(of: focus, initial: true) { old, current in
            guard logAction != nil else { return }
            aiFocus.visibleLog = current
            if old.container != current.container || old.previous != current.previous ||
                (current.selection != nil && old.selection != current.selection) {
                aiFocus.log = current.id
            }
        }
        .onReceive(aiFocus.explainLog.map { ($0, LogAction.explain) }
            .merge(with: aiFocus.attachSelection.map { ($0, LogAction.attach) })) { request, action in
            guard let logAction, request == focus, let selectedLog, session.outputID == focus.output else { return }
            prepare(.init(source: source, portion: .selection, shown: shown,
                          matchingLines: filtering ? presentation.matchingLines : nil,
                          selection: (selectedLog.text, selectedLog.range), strict: strictPrivacy)) { log in
                guard aiFocus.log == request.id, aiFocus.visibleLog == request else { return }
                logAction(log, action)
            }
        }
    }

    private var emptyLogTitle: String {
        if session.isGroup {
            if session.running && session.groupSnapshot?.waitingForSnapshot == true {
                return studioText("其他组正在读取快照，稍后将自动开始。")
            }
            if session.state == .connecting { return studioText("正在读取…") }
            if session.connectionIssue == nil, session.groupSnapshot?.pods.isEmpty == true {
                return studioText("暂无关联 Pod")
            }
        }
        return studioText("暂无日志输出")
    }

    private var clusterAlreadyExistsNotice: some View {
        let topic = DesktopBatchTroubleshooting.clusterAlreadyExists
        let detail = [topic.resolution, topic.prevention].compactMap { $0 }.map { studioText($0) }.joined(separator: "\n\n")
        return DesktopSessionStatusNotice(title: studioText("先核对并复用已有集群"), symbol: "exclamationmark.triangle",
                                          tint: palette.warning, detail: studioText(topic.title) + "\n\n" + detail)
            .accessibilityIdentifier("desktopJobLogClusterAlreadyExists")
    }

    private func moveMatch(backwards: Bool) {
        session.navigateMatch(backwards: backwards)
        nextMatch &+= 1
    }

    private func searchBar(_ presentation: PodLogDisplayBuffer.Presentation, active: Int?, hasTerm: Bool) -> some View {
        HStack(spacing: 5) {
            if session.isGroup {
                DesktopGroupLogSourceMenu(session: session, open: openGroupPod)
            }
            TextField(studioText("查找日志"), text: $session.search)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 75)
                .focused($searchFocused)
                .onSubmit { moveMatch(backwards: NSEvent.modifierFlags.contains(.shift)) }
                .accessibilityIdentifier("desktopLogSearch")
            if hasTerm && presentation.hits.isEmpty {
                DesktopLocalGuide(label: studioText("检查筛选条件"), lines: [
                    session.regularExpression ? studioText("先核对正则语法和转义，再用普通文本对照。")
                        : studioText("先核对日志来源、时间范围和关键字。"),
                    session.invertMatches ? studioText("已启用反向筛选，匹配行会被排除。")
                        : studioText("再核对当前连接与快照时间。暂停滚动仍可接收日志。")
                ], compact: true)
            }
            if case .failure(let issue)? = presentation.pattern {
                DesktopSessionStatusNotice(title: studioText("无效的正则表达式"), symbol: "exclamationmark.triangle",
                                           tint: palette.warning, detail: issue.localizedDescription)
            } else if hasTerm {
                let count = presentation.hits.count
                let index = (active ?? -1) + 1
                Text("\(index)/\(count)").font(.caption.monospacedDigit()).fixedSize()
                    .accessibilityLabel(studioText("第 \(index) 处，共 \(count) 处"))
                    .accessibilityIdentifier("desktopLogMatchPosition")
                    .help(studioText("\(presentation.matchCount) 行匹配"))
                Button { moveMatch(backwards: true) } label: {
                    Label(studioText("上一处"), systemImage: "chevron.up").labelStyle(.iconOnly)
                }
                .disabled(active == nil).help(studioText("上一处") + " ⇧↩")
                .accessibilityIdentifier("desktopLogPreviousMatch")
                Button { moveMatch(backwards: false) } label: {
                    Label(studioText("下一处"), systemImage: "chevron.down").labelStyle(.iconOnly)
                }
                .disabled(active == nil).help(studioText("下一处") + " ↩")
                .accessibilityIdentifier("desktopLogNextMatch")
            }
            Menu {
                Toggle(studioText("仅显示匹配行"), isOn: $session.matchingLinesOnly)
                    .disabled(!hasTerm || session.invertMatches)
                Toggle(studioText("正则表达式"), isOn: $session.regularExpression)
                Toggle(studioText("反向筛选"), isOn: $session.invertMatches)
            } label: {
                Label(studioText("查找选项"), systemImage: session.invertMatches ? "line.3.horizontal.decrease.circle.fill"
                      : session.matchingLinesOnly ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease")
                    .labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(studioText("查找选项"))
            .accessibilityIdentifier("desktopLogFindOptions")

            scrollControls.fixedSize()
        }
    }

    private var scrollControls: some View {
        let action = session.followTail ? studioText("暂停滚动") : studioText("继续滚动")
        return HStack(spacing: 5) {
            Button {
                session.clearCitation()
                session.followTail.toggle()
                if session.followTail { jump += 1 }
            } label: {
                Label(action, systemImage: session.followTail ? "pause.fill" : "play.fill").labelStyle(.iconOnly)
            }
            .help(action)
            .accessibilityLabel(action)
            .accessibilityIdentifier("desktopLogFollow")
            Button {
                session.clearCitation()
                jump += 1
            } label: {
                Label(studioText("跳至末尾"), systemImage: "arrow.down.to.line").labelStyle(.iconOnly)
            }
            .help(studioText("跳至末尾"))
            .accessibilityLabel(studioText("跳至末尾"))
            .accessibilityIdentifier("desktopLogJump")
        }
    }

    private func logSettings(source: AILogSource, shown: String, selectedLog: ConsoleTextView.Selection?,
                             filtered: Bool, sourceMatches: [Int]) -> some View {
        let hasSelection = selection != nil
        let matching = filtered ? sourceMatches : nil
        return Menu {
            Section(studioText("日志来源")) {
                logTargetControls
            }
            Section {
                Picker(studioText("Pod 日志级别颜色"), selection: $colorMode) {
                    ForEach(PodLogColorMode.allCases) { Text($0.title).tag($0) }
                }
                Toggle(studioText("自动换行"), isOn: $session.wrap)
                Picker(studioText("时间戳显示"), selection: $session.timestampMode) {
                    ForEach(PodLogTimestampMode.allCases) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("desktopLogTimestampMode")
            }
            Section {
                Button(session.receiveActionTitle) {
                    if session.running { session.stop() } else { session.start(keepingOutput: true) }
                }
                .disabled(!session.isInScope)
                Button(studioText("复制日志")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(session.displayedOutput, forType: .string)
                }
                .disabled(session.output.isEmpty)
                Button(studioText("复制原始输出")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(session.output, forType: .string)
                }
                .disabled(session.output.isEmpty)
                Button(studioText("保存日志…")) { export(session.displayedOutput) }.disabled(session.output.isEmpty)
                if filtered {
                    Button(studioText("保存筛选结果…")) { export(shown) }.disabled(shown.isEmpty)
                }
                Button(studioText("保存所选日志…")) { if let selectedLog { export(selectedLog.text) } }
                    .disabled(selectedLog == nil)
            }
            if let attachLog {
                Section(studioText("AI 辅助诊断")) {
                    Button {
                        if hasSelection {
                            guard let selectedLog else {
                                attachmentIssue = studioText("无法定位所选日志，请重新选择。")
                                return
                            }
                            prepare(.init(source: source, portion: .selection, shown: shown, matchingLines: matching,
                                          selection: (selectedLog.text, selectedLog.range), strict: strictPrivacy), attachLog)
                        } else {
                            prepare(.init(source: source, portion: filtered ? .filtered : .original, shown: shown,
                                          matchingLines: matching, strict: strictPrivacy), attachLog)
                        }
                    } label: {
                        Label {
                            Text(hasSelection ? studioText("附加选中日志到诊断") : filtered
                                 ? studioText("附加当前筛选结果到诊断") : studioText("附加最近原始日志到诊断"))
                        } icon: {
                            Image(systemName: "paperclip")
                        }
                    }
                    .accessibilityIdentifier("desktopAttachLogsToAssistant")
                    if !hasSelection {
                        Button(filtered ? studioText("附加筛选结果中的警告与错误") : studioText("附加最近警告与错误")) {
                            prepare(.init(source: source, portion: .warnings, shown: shown,
                                          matchingLines: matching, strict: strictPrivacy), attachLog)
                        }
                        .accessibilityIdentifier("desktopAttachWarningsToAssistant")
                    }
                }
                .disabled(!session.isInScope || session.target.uid?.isEmpty != false || shown.isEmpty || preparing != nil)
            }
        } label: {
            Label(studioText("日志设置"), systemImage: "slider.horizontal.3")
        }
        .fixedSize()
        .help(studioText("日志设置"))
        .accessibilityIdentifier("desktopLogSettings")
    }

    private var logTargetControls: some View {
        Group {
            if session.isGroup {
                Picker(studioText("采集方式"), selection: Binding(get: { session.groupLive }, set: session.setGroupLive)) {
                    Text(studioText("日志快照")).tag(false)
                    Text(studioText("实时跟踪（所有组共 \(DesktopGroupLogCollector.liveLimit.formatted()) 路）"))
                        .tag(true).disabled(session.groupSnapshot?.supportsLive == false)
                }
                .accessibilityIdentifier("desktopGroupLogMode")
                Picker(studioText("容器"), selection: Binding(get: { session.groupAllContainers }, set: session.setGroupAllContainers)) {
                    Text(studioText("默认容器")).tag(false)
                    Text(studioText("全部常规容器")).tag(true)
                }
                .accessibilityIdentifier("desktopGroupLogContainers")
            } else {
                Picker(studioText("容器"), selection: Binding(get: { session.container }, set: {
                    session.change(container: $0, previous: session.previous)
                })) {
                    if !session.previous { Text(studioText("所有容器")).tag("") }
                    ForEach(session.containers, id: \.self) { Text($0).tag($0) }
                }
                .accessibilityLabel(studioText("日志容器"))
                Picker(studioText("实例"), selection: Binding(get: { session.previous }, set: {
                    session.change(container: session.container, previous: $0)
                })) {
                    Text(studioText("当前")).tag(false)
                    Text(studioText("上次")).tag(true)
                }
                .accessibilityLabel(studioText("容器实例"))
            }
            Picker(studioText("时间范围"), selection: Binding(get: { session.range }, set: { session.change(range: $0) })) {
                ForEach(PodLogRange.allCases) { Text($0.title).tag($0) }
            }
        }
        .disabled(!session.isInScope)
    }

    private func citationNotice(found: Bool) -> some View {
        HStack(spacing: 6) {
            Label(found ? studioText("已定位到引用日志") : studioText("引用日志已离开缓冲区"),
                  systemImage: found ? "location.circle" : "exclamationmark.circle")
                .foregroundStyle(palette.warning)
                .accessibilityIdentifier("desktopLogCitationStatus")
            Spacer(minLength: 0)
            Button(studioText("退出定位"), action: session.clearCitation).buttonStyle(.link)
        }
        .font(.caption)
    }

    private var footer: some View {
        let scope = session.scopeTitle + " · " + session.logModeTitle
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Text(scope)
                    .font(.caption.monospaced()).foregroundStyle(palette.muted)
                    .lineLimit(1).truncationMode(.middle)
                    .help(scope).accessibilityIdentifier("desktopLogScope")
                    .layoutPriority(1)
                Spacer(minLength: 0)
                if let snapshot = session.groupSnapshot, snapshot.total > 0 {
                    Text(studioText("成功 \(snapshot.succeeded.formatted())/\(snapshot.total.formatted()) 路"))
                        .monospacedDigit().fixedSize()
                        .foregroundStyle(snapshot.failures.isEmpty ? palette.muted : palette.warning)
                        .accessibilityIdentifier("desktopGroupLogProgress")
                }
                if session.connectionIssue == nil {
                    let status = session.state == .following && !session.followTail ? studioText("滚动已暂停") : session.status
                    Text(status).foregroundStyle(palette.color(for: session.presentationStatus.severity))
                        .lineLimit(1).help(status)
                }
                DesktopLogConnectionMark(session: session).accessibilityIdentifier("desktopLogStatus")
                if session.isGroup, session.isInScope, session.running || session.connectionIssue == nil {
                    Button {
                        if session.running { session.stop() } else { session.start() }
                    } label: {
                        Label(session.receiveActionTitle, systemImage: session.running ? "stop.fill" : "arrow.clockwise")
                            .labelStyle(.iconOnly)
                    }
                    .help(session.receiveActionTitle)
                    .accessibilityIdentifier("desktopGroupLogReceive")
                }
                if session.truncated {
                    DesktopSessionStatusNotice(title: studioText("较早输出已从缓冲区移除"), symbol: "exclamationmark.triangle",
                                               tint: palette.warning)
                }
                if let exportError = session.exportError {
                    DesktopSessionStatusNotice(title: studioText("保存失败"), symbol: "exclamationmark.octagon",
                                               tint: palette.critical, detail: exportError)
                }
            }

            if let connectionIssue = session.connectionIssue {
                let canManage = session.pendingLiveStreams != nil
                HStack(spacing: 6) {
                    if canManage {
                        DesktopGroupCapacityNotice(session: session, expanded: issueToReveal == .connection, dismiss: dismissIssue)
                    } else if issueToReveal == .connection {
                        DesktopSessionIssueDetails(title: connectionIssue.title, detail: session.diagnostics,
                                                   tint: palette.color(for: connectionIssue.severity), dismiss: dismissIssue)
                    } else if session.isGroup {
                        let reason = session.state == .scopeChanged ? nil : session.groupSnapshot?.failures.first
                        let message = connectionIssue.title + (reason.map { " · " + $0 } ?? "")
                        Text(message).foregroundStyle(palette.color(for: connectionIssue.severity))
                            .lineLimit(1)
                            .truncationMode(.middle).textSelection(.enabled)
                            .help(message)
                            .accessibilityIdentifier("desktopLogConnectionIssue")
                    } else {
                        Text(connectionIssue.title)
                            .foregroundStyle(palette.color(for: connectionIssue.severity))
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                            .accessibilityIdentifier("desktopLogConnectionIssue")
                    }
                    Spacer(minLength: 0)
                    if session.isInScope && !canManage { retryControl.fixedSize() }
                }
                if canManage {
                    HStack(spacing: 6) {
                        Button(studioText("管理实时用量"), action: manageGroupUsage)
                            .buttonStyle(.link)
                            .accessibilityIdentifier("desktopGroupLogManageUsage")
                            #if DESKTOP_GUI_REGRESSION
                            .background { DesktopGUIRegression.probe(.manageGroupUsage(session.id)) }
                            #endif
                        Spacer(minLength: 0)
                        retryControl.fixedSize()
                    }
                }
            }
            if let issueToReveal, issueToReveal != .connection, let issue = session.issue(issueToReveal) {
                DesktopSessionIssueDetails(title: issue.status.title, detail: issue.detail,
                                           tint: palette.color(for: issue.status.severity), dismiss: dismissIssue)
                    .padding(7)
                    .background(palette.color(for: issue.status.severity).opacity(0.08), in: .rect(cornerRadius: 5))
            }
        }
        .font(.caption)
    }

    @ViewBuilder private var retryControl: some View {
        if session.groupSnapshot?.liveCapacityExceeded == true, session.state != .stopped {
            Button(session.groupLive ? studioText("日志快照") : studioText("刷新快照")) {
                if session.groupLive { session.setGroupLive(false) } else { session.start() }
            }
            .accessibilityIdentifier("desktopGroupLogSwitchToSnapshot")
            Button(studioText("重试实时跟踪")) {
                if session.groupLive { session.start() } else { session.setGroupLive(true) }
            }
            .accessibilityIdentifier("desktopGroupLogRetryLive")
            #if DESKTOP_GUI_REGRESSION
            .background { DesktopGUIRegression.probe(.retryGroupLive(session.id)) }
            #endif
        } else if session.groupLive, session.groupSnapshot?.supportsLive == false {
            Button(studioText("日志快照")) { session.setGroupLive(false) }
                .accessibilityIdentifier("desktopGroupLogSwitchToSnapshot")
        } else if let snapshot = session.groupSnapshot, snapshot.issue == nil, !snapshot.failures.isEmpty,
           session.state != .scopeChanged, session.state != .stopped {
            Button(studioText("重试失败项"), action: session.retryFailed)
                .disabled(session.running && !session.groupLive)
                .accessibilityIdentifier("desktopGroupLogRetry")
        } else if !session.isGroup || !session.running {
            Button(studioText("重试")) { session.start(keepingOutput: true) }
                .accessibilityIdentifier("desktopLogRetry")
        }
    }

    private func logExcerpt(_ title: String, _ log: AILogEvidence) -> some View {
        VStack(alignment: .leading) {
            let summary = DesktopLogSummary(log.evidence.text)
            Text(title).font(.callout.bold())
            Text(summary.window).font(.caption).foregroundStyle(.secondary)
            Text(studioText("片段内错误行 \(summary.errors)")).font(.caption.monospacedDigit())
            ConsoleTextView(text: log.evidence.text, search: "", wraps: true)
        }.frame(maxWidth: .infinity)
    }

    private func logCommands(_ source: AILogSource, shown: String, lines: [Int]?) -> [ConsoleTextView.SelectionCommand] {
        guard let logAction, !session.isGroup, !shown.isEmpty else { return [] }
        return LogAction.allCases.compactMap { action in
            if (action == .attach || action == .followUp) && !canAppend { return nil }
            if action == .compare && (session.previous || session.container.isEmpty) { return nil }
            return .init(title: action.title) { selected in
                guard let range = Range(selected.range, in: shown), shown[range] == selected.text else { return }
                prepare(.init(source: source, portion: .selection, shown: shown, matchingLines: lines,
                              selection: (selected.text, selected.range), strict: strictPrivacy)) { log in
                    if action == .compare { comparePrevious(log) }
                    else { logAction(log, action) }
                }
            }
        }
    }

    private func comparePrevious(_ selection: AILogEvidence) {
        guard session.isInScope, !session.previous, selection.customKeysAtCapture == logPrivacyKeys else { return }
        let connection = session.connection, target = session.target, id = session.outputID
        preparing = Task {
            defer { if !Task.isCancelled { preparing = nil } }
            do {
                let previous = try await CrashReader.comparisonLog(for: target, in: connection,
                                                                   container: selection.container, strict: strictPrivacy)
                guard !Task.isCancelled, session.outputID == id, session.isInScope, session.container == selection.container,
                      selection.customKeysAtCapture == previous.customKeysAtCapture,
                      selection.customKeysAtCapture == (UserDefaults.standard.string(forKey: AIEvidenceText.customKeysDefaultsKey) ?? "")
                      else { return }
                comparison = .init(selection: selection, previous: previous)
            } catch {
                if !Task.isCancelled { attachmentIssue = studioText("上次实例不可用或身份已变化，请重新核对容器。") }
            }
        }
    }

    private func prepare(_ request: AILogRequest, _ attachLog: @escaping (AILogEvidence) -> Void) {
        cancelAttachment()
        preparing = Task {
            let evidence = await session.prepareAIEvidence(request)
            guard !Task.isCancelled else { return }
            preparing = nil
            if let evidence {
                attachLog(evidence)
            } else {
                attachmentIssue = request.portion == .warnings ? studioText("当前日志中没有可附加的警告或错误。")
                    : studioText("无法定位所选日志，请重新选择。")
            }
        }
    }

    private func cancelAttachment() {
        comparison = nil
        preparing?.cancel()
        preparing = nil
        attachmentIssue = nil
    }

    private func export(_ text: String) {
        exportFile = DesktopLogFile(text: text)
        exporting = true
    }
}
