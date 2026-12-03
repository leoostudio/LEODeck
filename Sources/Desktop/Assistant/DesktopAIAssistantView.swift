import SwiftUI
import UniformTypeIdentifiers

struct DesktopAIAssistantPane: View {
    @ObservedObject var assistant: DesktopAIAssistant
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let openSettings: () -> Void

    @State private var citation: AIEvidence?
    @State private var sourceIssue = false
    @State private var sourceLoading = false
    @State private var sourceTask: Task<Void, Never>?
    @State private var showingHistory = false

    private var configuration: AIProviderConfiguration? { workbench.preferences.aiProvider }

    var body: some View {
        if let scope = assistant.scope {
            VStack(alignment: .leading, spacing: 0) {
                header(scope)
                Divider()
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            if assistant.expired {
                                Label(studioText("工作台环境已切换。这份诊断只供查看。"), systemImage: "info.circle")
                                    .foregroundStyle(.secondary)
                            }
                            if let issue = assistant.issue {
                                Label(issue, systemImage: "exclamationmark.circle")
                                    .foregroundStyle(.orange)
                                    .accessibilityIdentifier("aiAssistantIssue")
                            }
                            if assistant.phase == .collecting {
                                ProgressView(studioText("正在读取 Pod 证据…")).controlSize(.small)
                            } else if !assistant.expired, let snapshot = assistant.snapshot {
                                evidencePreview(snapshot)
                            } else if !assistant.expired, assistant.phase == .idle {
                                Button(studioText("重新读取证据"), action: assistant.refresh)
                            }
                            ForEach(assistant.turns.reversed()) { turn in
                                diagnosis(turn).id(turn.id)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                    }
                    .onChange(of: assistant.turns.last?.id) { _, latest in
                        if let latest { scroll.scrollTo(latest, anchor: .top) }
                    }
                }
                if !assistant.expired {
                    Divider()
                    composer
                }
            }
            .controlSize(.small)
            .accessibilityIdentifier("desktopAIAssistant")
            .popover(item: $citation, arrowEdge: .top) { source in
                citationView(source, scope: scope)
                    .onDisappear { cancelSourceNavigation() }
            }
            .onChange(of: scope) { citation = nil; showingHistory = false }
            .onDisappear { cancelSourceNavigation() }
        } else {
            ContentUnavailableView {
                Label(studioText("AI 助手"), systemImage: "sparkles")
            } description: {
                Text(studioText("从 Pod 检查器或容器日志开始排查。"))
            } actions: {
                if configuration?.isReady != true {
                    Button(studioText("前往 AI 设置"), action: openSettings)
                }
            }
        }
    }

    private func header(_ scope: AIPodScope) -> some View {
        HStack(spacing: 8) {
            Label {
                Text(verbatim: scope.title).lineLimit(1).truncationMode(.middle)
            } icon: {
                Image(systemName: "shippingbox")
            }
            .font(.headline)
            .help(scope.title)
            .accessibilityIdentifier("aiPodScope")
            Spacer(minLength: 0)
            if !assistant.expired, assistant.snapshot != nil {
                Button {
                    assistant.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help(studioText("更新证据"))
                .accessibilityLabel(studioText("更新证据"))
                .disabled(assistant.phase != .idle)
            }
            Button(action: openSettings) {
                Image(systemName: "gearshape")
            }
            .help(studioText("前往 AI 设置"))
            .accessibilityLabel(studioText("前往 AI 设置"))
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
    }

    private func evidencePreview(_ snapshot: AIPodSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            destination
            let timestamp = snapshot.capturedAt.formatted(date: .omitted, time: .standard)
            Text(studioText("证据采集于 \(timestamp)")).foregroundStyle(.secondary)
            ForEach(snapshot.notices, id: \.self) { notice in
                Text(notice).foregroundStyle(.secondary)
            }
            ForEach(AIEvidence.Kind.allCases, id: \.self) { kind in
                let items = snapshot.evidence.filter { $0.kind == kind }
                if let first = items.first {
                    HStack(spacing: 8) {
                        Toggle(isOn: Binding(get: { !assistant.excluded.contains(kind) }, set: { included in
                            if included { assistant.excluded.remove(kind) } else { assistant.excluded.insert(kind) }
                        })) {
                            Text(kind == .log ? first.title : kind.title).lineLimit(1)
                        }
                        .toggleStyle(.checkbox)
                        .disabled(assistant.phase != .idle)
                        .accessibilityIdentifier("aiIncludeEvidence.\(kind.rawValue)")
                        Spacer(minLength: 0)
                        if kind == .event {
                            Text(studioText("\(items.count) 条")).foregroundStyle(.secondary)
                        }
                        if kind == .log, let time = assistant.log?.capturedAt {
                            Text(studioText("\(first.text.split(separator: "\n", omittingEmptySubsequences: false).count) 行"))
                                .foregroundStyle(.secondary)
                            Text(time.formatted(date: .omitted, time: .standard)).foregroundStyle(.secondary)
                        }
                        if items.contains(where: \.truncated) {
                            Text(studioText("已截取")).foregroundStyle(.secondary)
                        }
                        Menu(studioText("预览")) {
                            ForEach(items) { item in
                                Button("\(item.id) · \(item.title)") { citation = item }
                            }
                        }
                        .fixedSize()
                        .accessibilityIdentifier("aiPreviewEvidence.\(kind.rawValue)")
                    }
                }
            }
            if !assistant.questionTooLong, assistant.questionPreview != assistant.question.trimmed {
                Text(studioText("问题中的敏感内容已遮盖：\(assistant.questionPreview)"))
                    .textSelection(.enabled)
            }
            if let configuration {
                let history = assistant.history(for: configuration, honoringPreference: false)
                if !history.isEmpty {
                    Toggle(studioText("附带最近 \(history.count) 轮问答"), isOn: $assistant.includeHistory)
                        .toggleStyle(.checkbox)
                        .disabled(assistant.phase != .idle)
                    if assistant.includeHistory {
                        DisclosureGroup(studioText("预览附带问答"), isExpanded: $showingHistory) {
                            ForEach(history) { turn in
                                Text(verbatim: turn.input.question).fontWeight(.medium)
                                Text(verbatim: turn.diagnosis.summary)
                                if let missing = turn.diagnosis.missingInformation { Text(verbatim: missing) }
                                ForEach(Array(turn.diagnosis.nextSteps.enumerated()), id: \.offset) { step in
                                    Text(verbatim: step.element)
                                }
                            }
                        }
                    }
                }
            }
        }
        .font(.callout)
    }

    @ViewBuilder private var destination: some View {
        switch configuration {
        case .api(let api):
            Text(studioText("发送至 \(api.endpoint.absoluteString) · \(api.model)"))
                .textSelection(.enabled)
                .help(api.endpoint.absoluteString)
                .accessibilityIdentifier("aiDestination")
        case .cli(let cli):
            VStack(alignment: .leading, spacing: 2) {
                Text(studioText("交给本地 CLI \(cli.executable.path)"))
                    .textSelection(.enabled)
                    .accessibilityIdentifier("aiDestination")
                if let model = cli.modelFile {
                    Text(studioText("本地模型 \(model.lastPathComponent)"))
                        .foregroundStyle(.secondary)
                        .help(model.path)
                }
            }
        case nil: EmptyView()
        }
    }

    private var composer: some View {
        HStack(spacing: 10) {
            TextField(studioText("继续询问这个 Pod…"), text: $assistant.question, axis: .vertical)
                .lineLimit(1...3)
                .textFieldStyle(.roundedBorder)
                .disabled(assistant.phase == .sending)
                .accessibilityIdentifier("aiQuestion")
            if assistant.phase == .sending {
                ProgressView().controlSize(.small)
                    .accessibilityLabel(studioText("正在验证 Pod 并等待模型回复…"))
                Button(studioText("停止等待"), action: assistant.cancel)
            } else if let configuration, configuration.isReady {
                Button(studioText(configuration.mode == .cli ? "运行本地诊断" : "发送给模型")) {
                    assistant.send(configuration: configuration)
                }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(assistant.phase != .idle || assistant.snapshot == nil || assistant.evidence.isEmpty
                              || assistant.questionPreview.isEmpty || assistant.questionTooLong)
                    .accessibilityIdentifier("aiSend")
            } else {
                Button(studioText("前往 AI 设置"), action: openSettings).buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .overlay(alignment: .topLeading) {
            if assistant.questionTooLong {
                Text(studioText("问题太长，请缩短后再发送。"))
                    .font(.caption).foregroundStyle(.orange)
                    .padding(.horizontal, 12).offset(y: -16).allowsHitTesting(false)
            }
        }
    }

    private func diagnosis(_ turn: AIDiagnosisTurn) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: turn.input.question).font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: turn.diagnosis.summary).font(.headline)
                    .accessibilityIdentifier("aiDiagnosisSummary")
                if let missing = turn.diagnosis.missingInformation, !missing.isEmpty {
                    Text(verbatim: missing).foregroundStyle(.secondary)
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(Color.accentColor.opacity(0.09), in: .rect(cornerRadius: 7))

            let sources = turn.diagnosis.evidenceIDs.compactMap { id in turn.input.evidence.first { $0.id == id } }
            VStack(alignment: .leading, spacing: 4) {
                Text(studioText("证据")).fontWeight(.semibold)
                ForEach(sources) { source in
                    Button("[\(source.id)] \(source.title)") { citation = source }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("aiCitation.\(source.id)")
                }
            }
            if !turn.diagnosis.nextSteps.isEmpty {
                Text(studioText("下一步")).fontWeight(.semibold)
                ForEach(Array(turn.diagnosis.nextSteps.enumerated()), id: \.offset) { step in
                    Label {
                        Text(verbatim: step.element).textSelection(.enabled)
                    } icon: {
                        Image(systemName: "arrow.turn.down.right")
                    }
                }
            }
        }
        .font(.callout)
    }

    private func citationView(_ source: AIEvidence, scope: AIPodScope) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: "[\(source.id)] \(source.title)").font(.headline)
            if source.truncated { Text(studioText("已截取")).foregroundStyle(.secondary) }
            ScrollView {
                Text(verbatim: source.text).font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 65, idealHeight: 150, maxHeight: 240)
            if sourceIssue {
                Text(studioText("原资源当前不可用，仍可查看这份证据快照。")).foregroundStyle(.orange)
            }
            HStack {
                if workspace.canRevealAIScope(scope) {
                    if source.kind == .log {
                        if let log = assistant.log, workspace.canRevealAILog(log, scope: scope) {
                            Button(studioText("打开日志会话")) {
                                workspace.revealAILog(log, scope: scope)
                                citation = nil
                            }
                        }
                    } else {
                        Button(studioText(source.kind == .event ? "打开 Pod 事件" : "打开 Pod 概览")) {
                            openPodSource(source, scope: scope)
                        }
                        .disabled(sourceLoading)
                        if sourceLoading { ProgressView().controlSize(.small) }
                    }
                }
                Spacer()
                Button(studioText("完成")) { citation = nil }
            }
        }
        .padding(12)
        .frame(width: 400)
    }

    private func openPodSource(_ source: AIEvidence, scope: AIPodScope) {
        sourceLoading = true
        sourceIssue = false
        sourceTask = Task {
            let opened = await workspace.revealAIPod(scope, tab: source.kind == .event ? .events : .overview)
            guard !Task.isCancelled else { return }
            sourceLoading = false
            sourceTask = nil
            if opened { citation = nil } else { sourceIssue = true }
        }
    }

    private func cancelSourceNavigation() {
        sourceTask?.cancel()
        sourceTask = nil
        sourceLoading = false
        sourceIssue = false
    }
}

struct StudioAISettingsView: View {
    @ObservedObject var workbench: WorkbenchModel

    @State private var mode = AIConnectionMode.api
    @State private var address = ""
    @State private var model = ""
    @State private var key = ""
    @State private var executable = ""
    @State private var arguments = ""
    @State private var modelPath = ""
    @State private var choosingExecutable = false
    @State private var choosingModel = false
    @State private var status: String?
    @State private var failed = false
    @State private var testTask: Task<Void, Never>?

    private var saved: AIModelConfiguration? { workbench.preferences.aiModel }
    private var canReuseKey: Bool { saved?.endpoint.absoluteString == address.trimmed && saved?.credentialID != nil }

    private func setting(_ value: Binding<String>) -> Binding<String> {
        Binding(get: { value.wrappedValue }, set: { value.wrappedValue = $0; status = nil })
    }

    var body: some View {
        Form {
            Section {
                Picker(studioText("接入方式"), selection: $mode) {
                    ForEach(AIConnectionMode.allCases) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("aiConnectionMode")
            }
            .disabled(testTask != nil)
            Group {
                switch mode {
                case .api: apiFields
                case .cli: cliFields
                }
            }
            .disabled(testTask != nil)
            Section {
                HStack {
                    if testTask != nil {
                        ProgressView().controlSize(.small)
                        Button(studioText("停止测试"), action: stopTest)
                    } else {
                        Button(studioText(mode == .cli ? "测试 CLI" : "测试连接"), action: test)
                            .accessibilityIdentifier("aiTestConnection")
                        Button(studioText("保存"), action: save).buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("aiSaveConfiguration")
                    }
                    Spacer()
                    if mode == .api, saved?.credentialID != nil {
                        Button(studioText("移除 API Key"), role: .destructive, action: removeKey)
                            .disabled(testTask != nil)
                    }
                }
                if let status {
                    Label(status, systemImage: failed ? "exclamationmark.circle" : "checkmark.circle")
                        .foregroundStyle(failed ? .orange : .secondary)
                        .accessibilityIdentifier("aiSettingsStatus")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            mode = workbench.preferences.aiConnectionMode ?? .api
            address = saved?.endpoint.absoluteString ?? ""
            model = saved?.model ?? ""
            if let cli = workbench.preferences.aiLocalCLI {
                executable = cli.executable.path
                arguments = cli.arguments.joined(separator: "\n")
                modelPath = cli.modelFile?.path ?? ""
            }
        }
        .onChange(of: mode) { status = nil }
        .onDisappear { stopTest(); key = "" }
    }

    private var apiFields: some View {
        Section(studioText("模型 API")) {
            TextField(studioText("API 请求地址"), text: setting($address), prompt: Text("https://ai.example.com/v1/chat/completions"))
                .accessibilityIdentifier("aiEndpoint")
            TextField(studioText("模型名称"), text: setting($model))
                .accessibilityIdentifier("aiModel")
            SecureField("API Key", text: setting($key), prompt: Text(studioText(canReuseKey ? "已保存，可输入新密钥替换" : "输入 API Key")))
                .accessibilityIdentifier("aiAPIKey")
            Text(studioText("填写支持 Chat Completions 的完整 HTTPS 地址。API Key 保存在钥匙串中。"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var cliFields: some View {
        Section(studioText("本地 CLI")) {
            HStack {
                TextField(studioText("CLI 可执行文件"), text: setting($executable))
                    .accessibilityIdentifier("aiCLIExecutable")
                Button(studioText("选择可执行文件…")) { choosingExecutable = true }
                    .fileImporter(isPresented: $choosingExecutable, allowedContentTypes: [.item]) { result in
                        if case .success(let url) = result { setting($executable).wrappedValue = url.path }
                    }
            }
            HStack {
                TextField(studioText("GGUF 模型文件（可选）"), text: setting($modelPath))
                    .accessibilityIdentifier("aiCLIModel")
                Button(studioText("选择模型文件…")) { choosingModel = true }
                    .fileImporter(isPresented: $choosingModel, allowedContentTypes: [UTType(filenameExtension: "gguf") ?? .data]) { result in
                        if case .success(let url) = result { setting($modelPath).wrappedValue = url.path }
                    }
            }
            LabeledContent(studioText("CLI 参数（每行一个）")) {
                TextEditor(text: setting($arguments))
                    .font(.system(.callout, design: .monospaced))
                    .frame(minHeight: 72)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.quaternary))
                    .accessibilityIdentifier("aiCLIArguments")
            }
            Text(studioText("以独立参数填写 {model} 可传入所选模型路径。CLI 需从标准输入读取提示，并在标准输出返回诊断 JSON。"))
                .font(.caption).foregroundStyle(.secondary)
            Text(studioText("CLI 在离线隔离环境中运行，只能读取指定模型和运行所需文件。"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func apiDraft() throws -> (configuration: AIModelConfiguration, key: String?) {
        var configuration = try AIModelConfiguration(address: address, model: model)
        if !key.trimmed.isEmpty {
            try AIModelCredentials.validate(key.trimmed)
            return (configuration, key.trimmed)
        }
        if configuration.endpoint == saved?.endpoint {
            configuration.credentialID = saved?.credentialID
        }
        guard configuration.credentialID != nil else { throw AIModelError.missingKey }
        return (configuration, nil)
    }

    private func cliDraft() throws -> AILocalCLIConfiguration {
        let parameters = arguments.components(separatedBy: .newlines).map(\.trimmed).filter { !$0.isEmpty }
        let path = modelPath.trimmed
        return try AILocalCLIConfiguration(executablePath: executable, arguments: parameters,
                                          modelPath: path.isEmpty ? nil : path)
    }

    private func save() {
        do {
            switch mode {
            case .api: try saveAPI()
            case .cli:
                guard try workbench.saveAIProvider(.cli(cliDraft())) else { throw AIModelError.saveFailed }
            }
            self.key = ""
            report(studioText("AI 设置已保存。"))
        } catch {
            report(error.localizedDescription, failed: true)
        }
    }

    private func saveAPI() throws {
        var (configuration, key) = try apiDraft()
        let previous = saved
        if let key { configuration.credentialID = try AIModelCredentials.store(key, endpoint: configuration.endpoint) }
        guard workbench.saveAIProvider(.api(configuration)) else {
            if key != nil { try AIModelCredentials.remove(configuration) }
            throw AIModelError.saveFailed
        }
        if let previous, previous.credentialID != configuration.credentialID {
            try AIModelCredentials.remove(previous)
        }
    }

    private func removeKey() {
        guard let previous = saved else { return }
        do {
            var configuration = previous
            configuration.credentialID = nil
            guard workbench.saveAIProvider(.api(configuration), activate: false) else { throw AIModelError.saveFailed }
            key = ""
            try AIModelCredentials.remove(previous)
            report(studioText("API Key 已移除。"))
        } catch {
            report(error.localizedDescription, failed: true)
        }
    }

    private func test() {
        do {
            let client: any AIModelClient
            let mode = self.mode
            switch mode {
            case .api:
                let (configuration, suppliedKey) = try apiDraft()
                let key = try suppliedKey ?? AIModelCredentials.read(configuration)
                client = AIChatCompletionsClient(configuration: configuration, key: key)
            case .cli:
                client = try AIProviderConfiguration.cli(cliDraft()).makeClient()
            }
            status = nil
            testTask = Task {
                do {
                    if mode == .cli {
                        let response = try await client.complete([.init(role: "user", content: #"""
                            This is a connection test with synthetic evidence TEST1. Return exactly this JSON object:
                            {"summary":"OK","evidenceIDs":["TEST1"],"nextSteps":[],"missingInformation":null}
                            """#)])
                        _ = try AIDiagnosis.decode(response, allowedIDs: ["TEST1"])
                    } else {
                        _ = try await client.complete([.init(role: "user", content: "Reply with the single word OK.")])
                    }
                    guard !Task.isCancelled else { return }
                    report(studioText(mode == .cli ? "本地 CLI 测试通过。" : "模型连接成功。"))
                } catch {
                    guard !Task.isCancelled else { return }
                    report(error.localizedDescription, failed: true)
                }
                testTask = nil
            }
        } catch {
            report(error.localizedDescription, failed: true)
        }
    }

    private func stopTest() {
        testTask?.cancel()
        testTask = nil
    }

    private func report(_ message: String, failed: Bool = false) {
        status = message
        self.failed = failed
    }
}
