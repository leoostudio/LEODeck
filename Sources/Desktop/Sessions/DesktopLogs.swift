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

struct DesktopLogView: View {
    @ObservedObject var session: DesktopLogSession
    @Binding var colorMode: PodLogColorMode
    let findRequest: Int
    let searchFocusChanged: (Bool) -> Void
    let analyzeLog: (String, Bool) -> Void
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
        let selectedLog = !selection.isEmpty && !shown.isEmpty && shown.contains(selection) ? selection : nil
        let analyzeTitle = selectedLog == nil ? studioText("分析最近日志…") : studioText("分析选中日志…")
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
                Button {
                    analyzeLog(selectedLog ?? session.output, selectedLog != nil)
                } label: {
                    Image(systemName: "sparkles")
                }
                .disabled(!session.isInScope || session.target.uid?.isEmpty != false || session.output.isEmpty)
                .help(analyzeTitle)
                .accessibilityLabel(analyzeTitle)
                .accessibilityIdentifier("desktopAnalyzeLogs")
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
        .onChange(of: session.container) { selection = "" }
        .onChange(of: session.previous) { selection = "" }
        .onChange(of: session.range) { selection = "" }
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
