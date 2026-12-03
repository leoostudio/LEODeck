import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class DesktopLogSession: ObservableObject, Identifiable {
    let id = UUID()
    let connection: DesktopConnection
    let target: DesktopResourceReference
    let containers: [String]
    @Published private(set) var container: String
    @Published private(set) var previous: Bool
    @Published private(set) var range: PodLogRange
    @Published private(set) var output = ""
    @Published private var state = PodLogConnectionState.waiting
    @Published private(set) var diagnostics: String?
    @Published private(set) var truncated = false
    @Published var search = ""
    @Published var followTail = true
    @Published var wrap = false
    @Published var showTimestamps = true
    @Published var matchingLinesOnly = false
    @Published var regularExpression = false
    @Published var invertMatches = false
    @Published private(set) var isInScope = true

    private var task: Task<Void, Never>?
    private var process: CommandLogProcess?
    private var generation = UUID()

    init(connection: DesktopConnection, target: DesktopResourceReference, containers: [String],
         container: String?, previous: Bool, range: PodLogRange = .tail) {
        self.connection = connection
        self.target = target
        self.containers = containers
        self.container = container.flatMap { $0.isEmpty ? nil : $0 }
            ?? ((previous || containers.count == 1) ? containers.first ?? "" : "")
        self.previous = previous
        self.range = range
    }

    var running: Bool { state.running }
    var presentationStatus: StudioStatus { state.presentation }
    var status: String { presentationStatus.title }

    var scopeTitle: String {
        [connection.context.name, target.namespace, target.name, container.isEmpty ? studioText("所有容器") : container]
            .joined(separator: " / ")
    }

    var displayedOutput: String {
        guard !showTimestamps else { return output }
        return output.replacingOccurrences(
            of: #"(?m)^((?:\[[^\r\n]+?\] )?)\d{4}-\d{2}-\d{2}T\S+ "#,
            with: "$1", options: .regularExpression
        )
    }

    func change(container: String, previous: Bool, range: PodLogRange? = nil) {
        guard self.container != container || self.previous != previous || (range != nil && self.range != range) else { return }
        self.container = previous && container.isEmpty ? containers.first ?? "" : container
        self.previous = previous
        if let range { self.range = range }
        start()
    }

    func change(range: PodLogRange) {
        guard self.range != range else { return }
        self.range = range
        start()
    }

    func start(keepingOutput: Bool = false) {
        guard isInScope else { return }
        cancel()
        let identifier = UUID()
        generation = identifier
        let saved = keepingOutput ? output : ""
        let resumeTime = keepingOutput && !previous ? Self.lastTimestamp(in: saved) : nil
        let existing = resumeTime == nil ? "" : saved
        if !keepingOutput { output = ""; truncated = false }
        diagnostics = nil
        state = previous ? .readingPrevious : .connecting
        let capturedConnection = connection
        let capturedTarget = target
        let scope = DesktopNamespace.named(target.namespace).listArguments
        var arguments = ["logs", "pod/" + target.name, "--timestamps=true"]
        arguments.append(resumeTime.map { "--since-time=" + $0 } ?? range.argument)
        if container.isEmpty {
            arguments += ["--all-containers=true", "--prefix=true"]
            if !previous { arguments += ["--max-log-requests=\(max(5, containers.count))", "--ignore-errors=true"] }
        } else { arguments += ["--container", container] }
        arguments += previous ? ["--previous=true"] : ["--follow=true"]
        let command = connection.command(arguments, namespace: scope, requestTimeout: previous ? "12s" : "0")
        task = Task { [weak self] in
            do {
                if let uid = capturedTarget.uid, !uid.isEmpty {
                    let current = try await DesktopResourceReader.text(
                        ["get", "pod/" + capturedTarget.name, "-o", "jsonpath={.metadata.uid}"],
                        in: capturedConnection, namespace: scope
                    )
                    guard current == uid else { throw DesktopReadError(studioText("该 Pod 已被替换。请从资源表重新打开日志。")) }
                }
                guard !Task.isCancelled, self?.generation == identifier else { return }
                let stream = try CommandLogProcess(command)
                self?.process = stream
                defer { stream.stop() }
                var revision = -1
                while !Task.isCancelled, self?.generation == identifier {
                    if let (next, snapshot) = stream.snapshot(after: revision) {
                        revision = next
                        self?.receive(snapshot, previousOutput: existing)
                        if snapshot.status != nil { return }
                    }
                    try await Task.sleep(for: .milliseconds(160))
                }
            } catch {
                guard !Task.isCancelled, let self, self.generation == identifier else { return }
                self.state = .readFailed
                self.diagnostics = error.localizedDescription
            }
        }
    }

    func stop() {
        cancel()
        state = .stopped
    }

    func setInScope(_ value: Bool) {
        guard isInScope != value else { return }
        isInScope = value
        if !value {
            cancel()
            state = .scopeChanged
        }
    }

    private func cancel() {
        generation = UUID()
        task?.cancel()
        task = nil
        process?.stop()
        process = nil
    }

    private func receive(_ snapshot: CommandLogProcess.Snapshot, previousOutput: String) {
        if !snapshot.stdout.isEmpty {
            let data = previousOutput + snapshot.stdout
            if data.utf8.count > 512 * 1024 {
                let bytes = data.utf8.suffix(512 * 1024)
                let boundary = bytes.prefix(4096).firstIndex(of: 10).map { bytes.index(after: $0) } ?? bytes.startIndex
                output = String(decoding: bytes[boundary...], as: UTF8.self)
                truncated = true
            } else {
                output = data
            }
            if case .connecting = state { state = .following }
        }
        truncated = truncated || snapshot.truncated
        let diagnostic = snapshot.stderr.trimmed
        if !diagnostic.isEmpty { diagnostics = diagnostic }
        if let exitStatus = snapshot.status {
            process = nil
            state = .completion(exitStatus: exitStatus, previous: previous, hasOutput: !output.isEmpty, diagnostics: diagnostic)
        }
    }

    private static func lastTimestamp(in text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline).reversed() {
            let prefixEnd = line.first == "[" ? line.firstIndex(of: "]").map { line.index(after: $0) } : nil
            let timestamp = line[(prefixEnd ?? line.startIndex)...].split(separator: " ", maxSplits: 1).first
            if let timestamp, timestamp.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$"#,
                                               options: .regularExpression) != nil {
                return String(timestamp)
            }
        }
        return nil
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

struct DesktopLogView: View {
    @ObservedObject var session: DesktopLogSession
    @Binding var colorMode: PodLogColorMode
    let findRequest: Int
    let searchFocusChanged: (Bool) -> Void
    @Environment(\.colorScheme) private var scheme
    @FocusState private var searchFocused: Bool
    @State private var nextMatch = 0
    @State private var jump = 0
    @State private var exporting = false
    @State private var exportFile: DesktopLogFile?
    @State private var exportError: String?
    @State private var showingDiagnostics = false
    @State private var selection = ""

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    var body: some View {
        let output = session.displayedOutput
        let term = session.search.trimmed
        let expression = session.regularExpression && !term.isEmpty ? try? NSRegularExpression(pattern: term) : nil
        let invalid = session.regularExpression && !term.isEmpty && expression == nil
        let matches = term.isEmpty || invalid ? [] : output.split(whereSeparator: \.isNewline).filter { line in
            let match = expression.map { $0.firstMatch(in: String(line), range: NSRange(location: 0, length: line.utf16.count)) != nil }
                ?? line.localizedStandardContains(term)
            return session.invertMatches ? !match : match
        }
        let filtering = !term.isEmpty && !invalid && (session.matchingLinesOnly || session.regularExpression || session.invertMatches)
        let shown = filtering ? matches.joined(separator: "\n") : output
        return VStack(alignment: .leading, spacing: 8) {
            Label(session.scopeTitle, systemImage: "server.rack")
                .font(.caption.monospaced()).foregroundStyle(palette.reference)
                .lineLimit(1).truncationMode(.head)
                .help(session.scopeTitle).accessibilityIdentifier("desktopLogScope")
            HStack {
                Picker(studioText("容器"), selection: Binding(get: { session.container }, set: {
                    session.change(container: $0, previous: session.previous)
                })) {
                    if !session.previous { Text(studioText("所有容器")).tag("") }
                    ForEach(session.containers, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden().accessibilityLabel(studioText("日志容器")).fixedSize()
                .disabled(!session.isInScope)
                Picker(studioText("实例"), selection: Binding(get: { session.previous }, set: {
                    session.change(container: session.container, previous: $0)
                })) {
                    Text(studioText("当前")).tag(false)
                    Text(studioText("上次")).tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().accessibilityLabel(studioText("容器实例")).fixedSize()
                .disabled(!session.isInScope)
                Picker(studioText("时间范围"), selection: Binding(get: { session.range }, set: { session.change(range: $0) })) {
                    ForEach(PodLogRange.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden().accessibilityLabel(studioText("时间范围")).fixedSize()
                .disabled(!session.isInScope)
                Spacer()
                Button(session.running ? studioText("停止") : session.previous ? studioText("重新读取") : studioText("重新连接")) {
                    if session.running { session.stop() } else { session.start(keepingOutput: true) }
                }
                .disabled(!session.isInScope)
            }
            HStack {
                TextField(studioText("查找日志"), text: $session.search)
                    .textFieldStyle(.roundedBorder)
                    .focused($searchFocused)
                    .onSubmit { nextMatch += 1 }
                    .accessibilityIdentifier("desktopLogSearch")
                Button {
                    session.followTail.toggle()
                    if session.followTail { jump += 1 }
                } label: {
                    Image(systemName: session.followTail ? "pause.fill" : "play.fill")
                }
                .help(session.followTail ? studioText("暂停滚动") : studioText("继续滚动"))
                .accessibilityLabel(session.followTail ? studioText("暂停滚动") : studioText("继续滚动"))
                Button { jump += 1 } label: { Image(systemName: "arrow.down.to.line") }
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
                    if filtering {
                        Button(studioText("保存筛选结果…")) { export(shown) }.disabled(shown.isEmpty)
                    }
                    Button(studioText("保存所选日志…")) { export(selection) }
                        .disabled(selection.isEmpty || session.output.isEmpty)
                } label: {
                    Label(studioText("日志选项"), systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
            }
            HStack {
                StudioStatusLabel(session.presentationStatus).accessibilityIdentifier("desktopLogStatus")
                if invalid { StudioStatusLabel(StudioStatus(title: studioText("无效的正则表达式"), severity: .attention)) }
                else if !term.isEmpty { Text(studioText("\(matches.count) 行匹配")).monospacedDigit() }
                if session.truncated { Text(studioText("较早输出已从缓冲区移除")) }
                if let diagnostic = session.diagnostics {
                    Button(studioText("诊断信息")) { showingDiagnostics.toggle() }
                        .buttonStyle(.link)
                        .popover(isPresented: $showingDiagnostics) {
                            ScrollView { Text(diagnostic).textSelection(.enabled).padding() }
                                .frame(idealWidth: 460, maxHeight: 260)
                        }
                }
                if let exportError { StudioStatusLabel(StudioStatus(title: exportError, severity: .failure)) }
                Spacer()
            }
            .font(.caption).foregroundStyle(.secondary)
            let display = shown.isEmpty && filtering ? studioText("没有匹配的日志") : shown
            ConsoleTextView(text: display.isEmpty ? session.status : display,
                            search: session.regularExpression || session.invertMatches ? "" : session.search,
                            wraps: session.wrap, followsTail: session.followTail,
                            jump: jump, nextMatch: nextMatch, colorMode: shown.isEmpty ? .plain : colorMode, scrollIdentifier: "desktopLogConsole",
                            selectionChanged: { selection = $0 }) {
                session.followTail = false
            }
                .accessibilityIdentifier("desktopLogOutput")
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .clipShape(.rect(cornerRadius: 6))
        }
        .controlSize(.small)
        .onChange(of: session.search) { if !session.search.isEmpty { session.followTail = false } }
        .onChange(of: findRequest) { searchFocused = true }
        .onChange(of: searchFocused) { searchFocusChanged(searchFocused) }
        .onDisappear { searchFocusChanged(false) }
        .fileExporter(isPresented: $exporting, document: exportFile, contentType: .plainText,
                      defaultFilename: session.target.name + ".log") { result in
            exportFile = nil
            if case .failure(let error) = result { exportError = error.localizedDescription }
            else { exportError = nil }
        }
    }

    private func export(_ text: String) {
        exportFile = DesktopLogFile(text: text)
        exporting = true
    }
}
