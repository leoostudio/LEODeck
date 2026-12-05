import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DesktopPodLogSelection: Equatable {
    var container: String? = nil
    var previous = false
}

struct DesktopPodInspectorLogs: View {
    @Binding var selection: DesktopPodLogSelection
    @StateObject private var session: DesktopLogSession
    @State private var showingDiagnostics = false
    private let preferredContainer: String
    private let openSession: (String, Bool) -> Void

    init(connection: DesktopConnection, target: DesktopResourceReference, containers: [String],
         preferredContainer: String, selection: Binding<DesktopPodLogSelection>, openSession: @escaping (String, Bool) -> Void) {
        _selection = selection
        let initial = selection.wrappedValue
        _session = StateObject(wrappedValue: DesktopLogSession(connection: connection, target: target, containers: containers,
            container: initial.container.flatMap { containers.contains($0) ? $0 : nil } ?? preferredContainer,
            previous: initial.previous))
        self.preferredContainer = preferredContainer
        self.openSession = openSession
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { containerPicker; instancePicker; sessionControls }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 8) {
                    containerPicker
                    HStack(spacing: 8) { instancePicker; sessionControls }
                }
            }
            HStack(spacing: 8) {
                StudioStatusLabel(session.presentationStatus)
                if let diagnostic = session.diagnostics {
                    Button(studioText("诊断信息")) { showingDiagnostics.toggle() }
                        .buttonStyle(.link)
                        .popover(isPresented: $showingDiagnostics) {
                            ScrollView { Text(diagnostic).textSelection(.enabled).padding() }
                                .frame(idealWidth: 420, maxHeight: 240)
                        }
                }
            }
            .font(.caption)
            if session.truncated {
                Text(studioText("较早输出已从缓冲区移除")).font(.caption).foregroundStyle(.secondary)
            }
            ConsoleTextView(text: session.output.isEmpty ? session.status : session.displayedOutput, search: "",
                            wraps: true, followsTail: !session.previous, scrollIdentifier: "desktopPodInspectorLogConsole")
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .clipShape(.rect(cornerRadius: 6))
                .accessibilityIdentifier("desktopPodInspectorLogOutput")
        }
        .controlSize(.small)
        .padding(12)
        .onAppear { start() }
        .onDisappear { session.stop() }
        .onChange(of: selection) { _, request in
            let container = request.container.flatMap { session.containers.contains($0) ? $0 : nil } ?? preferredContainer
            showingDiagnostics = false
            CommandHistory.$source.withValue(.inspector) {
                session.change(container: container, previous: request.previous)
            }
        }
    }

    private var containerPicker: some View {
        Picker(studioText("日志容器"), selection: Binding(get: { session.container }, set: {
            selection.container = $0
        })) {
            ForEach(session.containers, id: \.self) { Text($0).tag($0) }
        }
        .labelsHidden().accessibilityLabel(studioText("日志容器"))
        .frame(maxWidth: 164)
        .accessibilityIdentifier("desktopPodInspectorLogContainer")
    }

    private var instancePicker: some View {
        Picker(studioText("容器实例"), selection: Binding(get: { session.previous }, set: { selection.previous = $0 })) {
            Text(studioText("当前")).tag(false)
            Text(studioText("上次")).tag(true)
        }
        .pickerStyle(.segmented).labelsHidden().accessibilityLabel(studioText("容器实例"))
        .fixedSize()
        .accessibilityIdentifier("desktopPodInspectorLogInstance")
    }

    private var sessionControls: some View {
        let action = session.running ? studioText("停止") : session.previous ? studioText("重新读取") : studioText("重新连接")
        let open = studioText("在会话窗格中打开")
        return HStack(spacing: 5) {
            Button {
                if session.running { session.stop() }
                else { start(keepingOutput: true) }
            } label: {
                Image(systemName: session.running ? "stop.fill" : "arrow.clockwise")
            }
            .help(action).accessibilityLabel(action)
            Button {
                session.stop()
                openSession(session.container, session.previous)
            } label: {
                Image(systemName: "rectangle.bottomthird.inset.filled")
            }
            .help(open).accessibilityLabel(open)
        }
    }

    private func start(keepingOutput: Bool = false) {
        CommandHistory.$source.withValue(.inspector) { session.start(keepingOutput: keepingOutput) }
    }
}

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

struct DesktopLogConnectionMark: View {
    @ObservedObject var session: DesktopLogSession
    var compact = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let (symbol, tint) = appearance(in: palette)
        let title = session.status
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
        switch session.state {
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

struct DesktopLogView: View {
    @ObservedObject var session: DesktopLogSession
    @Binding var colorMode: PodLogColorMode
    let findRequest: Int
    let searchFocusChanged: (Bool) -> Void
    let attachLog: ((String, [Int]?) -> Void)?
    let aiBrand: AIProviderBrand?
    var issueToReveal: DesktopLogSession.Issue?
    var dismissIssue: (() -> Void)?
    @Environment(\.colorScheme) private var scheme
    @FocusState private var searchFocused: Bool
    @State private var nextMatch = 0
    @State private var jump = 0
    @State private var exporting = false
    @State private var exportFile: DesktopLogFile?
    @State private var selection: ConsoleTextView.Selection?

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    var body: some View {
        let output = session.displayedOutput
        let term = session.search.trimmed
        let pattern = session.searchPattern
        let expression = pattern.flatMap { try? $0.get() }
        let invalid = session.regularExpression && !term.isEmpty && expression == nil
        let matches = term.isEmpty || invalid ? [] : output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .enumerated().filter { _, line in
            guard !line.isEmpty else { return false }
            let match = expression.map { $0.firstMatch(in: String(line), range: NSRange(location: 0, length: line.utf16.count)) != nil }
                ?? line.localizedStandardContains(term)
            return session.invertMatches ? !match : match
        }
        let filtering = !term.isEmpty && !invalid && (session.matchingLinesOnly || session.regularExpression || session.invertMatches)
        let showingCitation = session.citation != nil
        let shown = showingCitation ? session.output : filtering ? matches.map(\.element).joined(separator: "\n") : output
        let selectedLog = selection.flatMap { selection in
            Range(selection.range, in: shown).flatMap { shown[$0] == selection.text ? selection : nil }
        }
        let attachTitle = selectedLog == nil ? studioText("附加最近日志到诊断") : studioText("附加选中日志到诊断")
        let citationRanges = session.citationRanges
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Label(session.scopeTitle, systemImage: "server.rack")
                    .font(.caption.monospaced()).foregroundStyle(palette.reference)
                    .lineLimit(1).truncationMode(.head)
                    .help(session.scopeTitle).accessibilityIdentifier("desktopLogScope")
                Spacer(minLength: 0)
                DesktopLogConnectionMark(session: session).accessibilityIdentifier("desktopLogStatus")
                if session.truncated {
                    DesktopSessionStatusNotice(title: studioText("较早输出已从缓冲区移除"), symbol: "exclamationmark.triangle",
                                               tint: palette.warning)
                }
                if let exportError = session.exportError {
                    DesktopSessionStatusNotice(title: studioText("保存失败"), symbol: "exclamationmark.octagon",
                                               tint: palette.critical, detail: exportError)
                }
            }
            if let issueToReveal, let issue = session.issue(issueToReveal) {
                DesktopSessionIssueDetails(title: issue.status.title, detail: issue.detail,
                                           tint: palette.color(for: issue.status.severity), dismiss: dismissIssue)
                    .padding(7)
                    .background(palette.color(for: issue.status.severity).opacity(0.08), in: .rect(cornerRadius: 5))
            }
            HStack {
                ViewThatFits(in: .horizontal) {
                    HStack { logTargetControls(compact: false) }.labelsHidden()
                        .fixedSize(horizontal: true, vertical: false)
                    Menu {
                        logTargetControls(compact: true)
                    } label: {
                        Label(studioText("日志来源"), systemImage: "slider.horizontal.3")
                    }
                }
                .disabled(!session.isInScope)
                Spacer(minLength: 0)
                Button(session.running ? studioText("停止") : session.previous ? studioText("重新读取") : studioText("重新连接")) {
                    if session.running { session.stop() } else { session.start(keepingOutput: true) }
                }
                .disabled(!session.isInScope)
                if let attachLog {
                    Button {
                        if let selectedLog, let lines = sourceLines(for: selectedLog, in: shown,
                                                                    filtered: filtering && !showingCitation ? matches.map(\.offset) : nil) {
                            attachLog(selectedLog.text, lines)
                        } else {
                            attachLog(session.output, nil)
                        }
                    } label: {
                        AIProviderMark(brand: aiBrand, fallback: "paperclip")
                    }
                    .disabled(!session.isInScope || session.target.uid?.isEmpty != false || session.output.isEmpty)
                    .help(attachTitle)
                    .accessibilityLabel(attachTitle)
                    .accessibilityIdentifier("desktopAttachLogsToAssistant")
                }
            }
            HStack {
                TextField(studioText("查找日志"), text: $session.search)
                    .textFieldStyle(.roundedBorder)
                    .focused($searchFocused)
                    .onSubmit { nextMatch += 1 }
                    .accessibilityIdentifier("desktopLogSearch")
                if case .failure(let issue)? = pattern {
                    DesktopSessionStatusNotice(title: studioText("无效的正则表达式"), symbol: "exclamationmark.triangle",
                                               tint: palette.warning, detail: issue.localizedDescription)
                } else if !term.isEmpty {
                    DesktopSessionStatusMark(title: studioText("\(matches.count) 行匹配"), tint: palette.reference,
                                             count: matches.count, compact: true)
                }
                Button {
                    session.clearCitation()
                    session.followTail.toggle()
                    if session.followTail { jump += 1 }
                } label: {
                    Image(systemName: session.followTail ? "pause.fill" : "play.fill")
                }
                .help(session.followTail ? studioText("暂停滚动") : studioText("继续滚动"))
                .accessibilityLabel(session.followTail ? studioText("暂停滚动") : studioText("继续滚动"))
                Button {
                    session.clearCitation()
                    jump += 1
                } label: { Image(systemName: "arrow.down.to.line") }
                    .help(studioText("跳至末尾")).accessibilityLabel(studioText("跳至末尾"))
                Menu {
                    Picker(studioText("Pod 日志级别颜色"), selection: $colorMode) {
                        ForEach(PodLogColorMode.allCases) { Text($0.title).tag($0) }
                    }
                    Divider()
                    Toggle(studioText("自动换行"), isOn: $session.wrap)
                    Toggle(studioText("显示时间戳"), isOn: $session.showTimestamps)
                    Toggle(studioText("仅显示匹配行"), isOn: $session.matchingLinesOnly).disabled(term.isEmpty)
                    Toggle(studioText("正则表达式"), isOn: $session.regularExpression)
                    Toggle(studioText("反向筛选"), isOn: $session.invertMatches)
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
                    Button(studioText("保存日志…")) {
                        export(session.displayedOutput)
                    }
                    .disabled(session.output.isEmpty)
                    if filtering && !showingCitation {
                        Button(studioText("保存筛选结果…")) { export(shown) }.disabled(shown.isEmpty)
                    }
                    Button(studioText("保存所选日志…")) { if let selectedLog { export(selectedLog.text) } }
                        .disabled(selectedLog == nil)
                } label: {
                    Label(studioText("日志选项"), systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
            }
            if showingCitation {
                HStack(spacing: 6) {
                    Label(citationRanges == nil ? studioText("引用日志已离开缓冲区") : studioText("已定位到引用日志"),
                          systemImage: citationRanges == nil ? "exclamationmark.circle" : "location.circle")
                        .foregroundStyle(palette.warning)
                        .accessibilityIdentifier("desktopLogCitationStatus")
                    Spacer(minLength: 0)
                    Button(studioText("退出定位"), action: session.clearCitation).buttonStyle(.link)
                }
                .font(.caption)
            }
            let display = shown.isEmpty && filtering && !showingCitation ? studioText("没有匹配的日志") : shown
            ConsoleTextView(text: display,
                            search: showingCitation || session.regularExpression || session.invertMatches ? "" : session.search,
                            wraps: session.wrap, followsTail: session.followTail,
                            jump: jump, nextMatch: nextMatch, colorMode: shown.isEmpty ? .plain : colorMode, scrollIdentifier: "desktopLogConsole",
                            selectionChanged: { selection = $0 }, citationID: session.citation?.id,
                            citationRanges: citationRanges ?? []) {
                session.followTail = false
            }
                .accessibilityIdentifier("desktopLogOutput")
                .overlay(alignment: .topLeading) {
                    if display.isEmpty {
                        Text(studioText("暂无日志输出")).font(.caption).foregroundStyle(palette.muted)
                            .padding(8).allowsHitTesting(false)
                    }
                }
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .clipShape(.rect(cornerRadius: 6))
        }
        .controlSize(.small)
        .onChange(of: session.search) {
            session.clearCitation()
            if !session.search.isEmpty { session.followTail = false }
        }
        .onChange(of: session.container) { selection = nil }
        .onChange(of: session.previous) { selection = nil }
        .onChange(of: session.range) { selection = nil }
        .onChange(of: session.showTimestamps) { session.clearCitation(); selection = nil }
        .onChange(of: session.regularExpression) { session.clearCitation(); selection = nil }
        .onChange(of: session.matchingLinesOnly) { session.clearCitation(); selection = nil }
        .onChange(of: session.invertMatches) { session.clearCitation(); selection = nil }
        .onChange(of: findRequest) { searchFocused = true }
        .onChange(of: searchFocused) { searchFocusChanged(searchFocused) }
        .onDisappear { searchFocusChanged(false) }
        .fileExporter(isPresented: $exporting, document: exportFile, contentType: .plainText,
                      defaultFilename: session.target.name + ".log") { result in
            exportFile = nil
            if case .failure(let error) = result { session.exportError = error.localizedDescription }
            else { session.exportError = nil }
        }
    }

    private func logTargetControls(compact: Bool) -> some View {
        Group {
            Picker(studioText("容器"), selection: Binding(get: { session.container }, set: {
                session.change(container: $0, previous: session.previous)
            })) {
                if !session.previous { Text(studioText("所有容器")).tag("") }
                ForEach(session.containers, id: \.self) { Text($0).tag($0) }
            }
            .accessibilityLabel(studioText("日志容器"))
            if compact { instancePicker }
            else { instancePicker.pickerStyle(.segmented) }
            Picker(studioText("时间范围"), selection: Binding(get: { session.range }, set: { session.change(range: $0) })) {
                ForEach(PodLogRange.allCases) { Text($0.title).tag($0) }
            }
        }
    }

    private var instancePicker: some View {
        Picker(studioText("实例"), selection: Binding(get: { session.previous }, set: {
            session.change(container: session.container, previous: $0)
        })) {
            Text(studioText("当前")).tag(false)
            Text(studioText("上次")).tag(true)
        }
        .accessibilityLabel(studioText("容器实例"))
    }

    private func sourceLines(for selection: ConsoleTextView.Selection, in text: String, filtered: [Int]?) -> [Int]? {
        guard !selection.text.trimmed.isEmpty, let range = Range(selection.range, in: text) else { return nil }
        let start = text[..<range.lowerBound].lazy.filter(\.isNewline).count
        let lineCount = selection.text.lazy.filter(\.isNewline).count + 1
        let indices = start..<(start + lineCount)
        return filtered.map { lines in indices.compactMap { lines.indices.contains($0) ? lines[$0] : nil } } ?? Array(indices)
    }

    private func export(_ text: String) {
        exportFile = DesktopLogFile(text: text)
        exporting = true
    }
}
