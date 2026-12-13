import SwiftUI
import UniformTypeIdentifiers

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
    @State private var showingHistory = false

    private struct Citation: Identifiable {
        let id = UUID()
        let source: AIEvidence
        let unavailable: Bool
        var log: AILogEvidence? = nil
    }

    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var configuration: AIProviderConfiguration? { workbench.preferences.aiProvider }
    private var latest: AIDiagnosisTurn? { assistant.turns.last }

    var body: some View {
        if let scope = assistant.scope {
            VStack(spacing: 0) {
                header(scope)
                Picker(studioText("AI 助手视图"), selection: $assistant.page) {
                    Label(studioText("诊断概览"), systemImage: "square.grid.2x2").tag(DesktopAIAssistant.Page.overview)
                    Label(studioText("对话"), systemImage: "bubble.left.and.bubble.right").tag(DesktopAIAssistant.Page.conversation)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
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
            .onChange(of: scope) { citation = nil; showingAttachments = false }
            .onDisappear(perform: cancelSourceNavigation)
        } else {
            ContentUnavailableView {
                AIProviderLabel(title: configuration?.providerName ?? studioText("AI 助手"), brand: configuration?.brand)
            } description: {
                Text(studioText("选择一个 Pod，或附加已打开的容器日志。"))
            } actions: {
                if workspace.canAnalyzeInspectedPod {
                    Button(action: workspace.analyzeInspectedPod) {
                        AIProviderLabel(title: studioText("分析当前 Pod"), brand: configuration?.brand, fallback: "scope")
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
            Image(systemName: "shippingbox")
                .font(.callout.weight(.medium))
                .foregroundStyle(palette.reference)
                .frame(width: 34, height: 34)
                .background(palette.reference.opacity(0.12), in: .rect(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: scope.pod.name).font(.headline)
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
                    .help(studioText("分析当前 Pod")).accessibilityLabel(studioText("分析当前 Pod"))
                    .accessibilityIdentifier("aiAnalyzeInspectedPod")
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
        .padding(.horizontal, 12).padding(.vertical, 9)
    }

    private var content: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    notices
                    if assistant.page == .overview { overview }
                    else { conversation }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .onChange(of: assistant.page, initial: true) {
                if assistant.page == .conversation { scroll.scrollTo("aiConversationEnd", anchor: .bottom) }
                else { scroll.scrollTo("aiOverview", anchor: .top) }
            }
            .onChange(of: latest?.id) {
                if assistant.page == .conversation { scroll.scrollTo("aiConversationEnd", anchor: .bottom) }
            }
            .onChange(of: assistant.phase) {
                if assistant.phase == .sending { scroll.scrollTo("aiConversationEnd", anchor: .bottom) }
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
        if assistant.phase == .collecting {
            ProgressView(studioText("正在读取 Pod 证据…")).controlSize(.small)
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let snapshot = assistant.snapshot {
                HStack(alignment: .top, spacing: 5) {
                    metric("就绪容器", value: snapshot.ready, icon: "heart.text.square",
                           color: palette.color(for: snapshot.status.severity))
                    metric("重启次数", value: snapshot.restarts.formatted(), icon: "arrow.counterclockwise",
                           color: snapshot.restarts > 0 ? palette.warning : palette.muted)
                    metric("告警事件", value: snapshot.warningCount?.formatted() ?? "—", icon: "exclamationmark.triangle",
                           color: snapshot.warningCount.map { $0 > 0 ? palette.configuration : palette.muted } ?? palette.muted)
                }
                .accessibilityIdentifier("aiPodMetrics")
                summaryCard(snapshot)
                evidenceTimeline(snapshot)
            } else if assistant.phase == .idle && !assistant.expired {
                Button(studioText("重新读取证据"), action: assistant.refresh)
            }
            if latest != nil { followUpButton }
        }
        .id("aiOverview")
    }

    private func metric(_ title: StudioMessage, value: String, icon: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(studioText(title), systemImage: icon)
                .font(.caption)
                .lineLimit(1)
                .minimumScaleFactor(0.72)
            Text(verbatim: value).font(.title3.weight(.semibold)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(7)
        .foregroundStyle(color)
        .background(color.opacity(0.10), in: .rect(cornerRadius: 7))
        .accessibilityElement(children: .combine)
    }

    private func summaryCard(_ snapshot: AIPodSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    findingLabel(latest?.configuration ?? configuration)
                    Spacer()
                    StudioStatusLabel(snapshot.status)
                }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 4) {
                    findingLabel(latest?.configuration ?? configuration)
                    StudioStatusLabel(snapshot.status)
                }
            }
            if let latest {
                Text(verbatim: latest.diagnosis.summary)
                    .font(.callout.weight(.semibold)).textSelection(.enabled)
                    .accessibilityIdentifier("aiDiagnosisSummary")
                if latest.input.capturedAt != snapshot.capturedAt {
                    Label(studioText("结论来自较早的证据"), systemImage: "clock")
                        .font(.caption).foregroundStyle(.secondary)
                }
                references(latest)
            } else {
                Text(studioText("证据已就绪。发送问题后查看诊断。")).foregroundStyle(.secondary)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: .rect(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border) }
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
                Text(studioText("证据采集于 \(evidenceTime(snapshot.capturedAt))"))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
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
                            Text(item.kind == .status ? snapshot.status.title : item.kind.title)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if let time = snapshot.eventTimes[item.id] {
                            Text(evidenceTime(time)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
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
        value.formatted(.dateTime.hour().minute().second().locale(locale))
    }

    private var conversation: some View {
        VStack(alignment: .leading, spacing: 12) {
            if assistant.turns.isEmpty && assistant.phase != .sending {
                Label(studioText("从当前 Pod 的状态、事件或日志开始提问。"), systemImage: "bubble.left.and.bubble.right")
                    .foregroundStyle(.secondary)
            }
            ForEach(assistant.turns) { turn in
                questionBubble(turn.input.question)
                answer(turn)
            }
            if assistant.phase == .sending {
                questionBubble(assistant.questionPreview)
                ProgressView(studioText("正在验证 Pod 并等待模型回复…")).controlSize(.small)
            } else if latest != nil && !assistant.expired {
                followUpButton
            }
            Color.clear.frame(height: 1).accessibilityHidden(true).id("aiConversationEnd")
        }
        .accessibilityIdentifier("aiConversation")
    }

    private func questionBubble(_ question: String) -> some View {
        Text(verbatim: question)
            .font(.callout)
            .textSelection(.enabled)
            .padding(8)
            .background(palette.reference.opacity(0.11), in: .rect(cornerRadius: 8))
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func answer(_ turn: AIDiagnosisTurn) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            findingLabel(turn.configuration)
            Text(verbatim: turn.diagnosis.summary).font(.callout.weight(.semibold))
                .accessibilityIdentifier("aiDiagnosisSummary")
            references(turn)
            if let missing = turn.diagnosis.missingInformation, !missing.isEmpty {
                Label(missing, systemImage: "info.circle").foregroundStyle(palette.warning)
            }
            if !turn.diagnosis.nextSteps.isEmpty {
                Divider().accessibilityHidden(true)
                Label(studioText("下一步"), systemImage: "arrow.turn.down.right")
                    .font(.caption.weight(.semibold)).foregroundStyle(palette.reference)
                ForEach(Array(turn.diagnosis.nextSteps.enumerated()), id: \.offset) { step in
                    Text(verbatim: step.element).font(.callout)
                }
            }
        }
        .textSelection(.enabled)
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: .rect(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border) }
    }

    private func references(_ turn: AIDiagnosisTurn) -> some View {
        let sources = turn.diagnosis.evidenceIDs.compactMap { id in turn.input.evidence.first { $0.id == id } }
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 5, alignment: .leading)], alignment: .leading, spacing: 5) {
            ForEach(sources) { item in
                Button { openCitation(item, log: turn.log) } label: {
                    HStack(spacing: 4) {
                        sourceIcon(item.kind)
                        Text(item.kind.title + " " + item.id)
                    }
                    .font(.caption).lineLimit(1).minimumScaleFactor(0.7)
                    .padding(.horizontal, 5).padding(.vertical, 4)
                    .background(sourceTint(item.kind).opacity(0.12), in: .rect(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .foregroundStyle(sourceTint(item.kind))
                .help(item.title)
                .accessibilityIdentifier("aiCitation.\(item.id)")
            }
        }
    }

    private var followUpButton: some View {
        Button {
            assistant.page = .conversation
            if assistant.question.trimmed.isEmpty { assistant.question = studioText("怎么确认问题已经解决？") }
            questionFocused = true
        } label: {
            HStack {
                Image(systemName: "checklist")
                Text(studioText("怎么确认问题已经解决？"))
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right")
            }
            .padding(7)
            .foregroundStyle(palette.reference)
            .background(palette.reference.opacity(0.10), in: .rect(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(assistant.expired || assistant.phase == .sending)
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
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button { showingAttachments.toggle() } label: {
                    Label(studioText("\(assistant.evidence.count) 项证据"), systemImage: "paperclip")
                }
                .buttonStyle(.borderless)
                .disabled(assistant.snapshot == nil)
                .popover(isPresented: $showingAttachments, arrowEdge: .top) { attachments }
                Spacer(minLength: 2)
                destination
            }
            .font(.caption)
            TextField(studioText("继续询问这个 Pod…"), text: $assistant.question, axis: .vertical)
                .lineLimit(1...3)
                .textFieldStyle(.roundedBorder)
                .focused($questionFocused)
                .disabled(assistant.phase == .sending)
                .accessibilityIdentifier("aiQuestion")
            if assistant.questionTooLong {
                Text(studioText("问题太长，请缩短后再发送。")).font(.caption).foregroundStyle(palette.warning)
            } else if assistant.questionPreview != assistant.question.trimmed {
                Text(studioText("问题中的敏感内容已遮盖：\(assistant.questionPreview)"))
                    .font(.caption).textSelection(.enabled)
            }
            HStack {
                Spacer(minLength: 0)
                if assistant.phase == .sending {
                    Button(studioText("停止等待"), action: assistant.cancel)
                } else if let configuration, configuration.isReady {
                    Button {
                        assistant.send(configuration: configuration)
                    } label: {
                        AIProviderLabel(title: studioText(configuration.mode == .cli ? "运行本地诊断" : "发送给模型"),
                                        brand: configuration.brand, fallback: "arrow.up")
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(assistant.phase != .idle || assistant.evidence.isEmpty
                              || assistant.questionPreview.isEmpty || assistant.questionTooLong)
                    .accessibilityIdentifier("aiSend")
                } else {
                    Button(studioText("前往 AI 设置"), action: openSettings).buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(palette.surface)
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

    private var attachments: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(studioText("本轮附带证据")).font(.headline)
                if let configuration {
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
                ForEach(AIEvidence.Kind.allCases, id: \.self) { kind in
                    attachment(kind)
                }
                if let configuration {
                    historyAttachment(assistant.history(for: configuration, honoringPreference: false))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .frame(width: 340)
        .frame(idealHeight: 210, maxHeight: 320)
    }

    @ViewBuilder private func attachment(_ kind: AIEvidence.Kind) -> some View {
        let items = assistant.snapshot?.evidence.filter { $0.kind == kind } ?? []
        if let first = items.first {
            HStack {
                sourceIcon(kind)
                Toggle(isOn: Binding(get: { !assistant.excluded.contains(kind) }, set: {
                    if $0 { assistant.excluded.remove(kind) } else { assistant.excluded.insert(kind) }
                })) {
                    Text(kind == .log ? first.title : kind.title).lineLimit(1)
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

    @ViewBuilder private func historyAttachment(_ history: [AIDiagnosisTurn]) -> some View {
        if !history.isEmpty {
            Toggle(studioText("附带最近 \(history.count) 轮问答"), isOn: $assistant.includeHistory)
                .toggleStyle(.checkbox).disabled(assistant.phase != .idle)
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

    private func openCitation(_ source: AIEvidence, log: AILogEvidence?) {
        if source.kind == .log, let scope = assistant.scope, let log, workspace.revealAILog(log, scope: scope) {
            citation = nil
        } else {
            citation = .init(source: source, unavailable: source.kind == .log)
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
                } else if source.kind != .log && workspace.canRevealAIScope(scope) {
                    Button(studioText(source.kind == .event ? "打开 Pod 事件" : "打开 Pod 概览")) {
                        sourceTask = Task {
                            let opened = await workspace.revealAIPod(scope, tab: source.kind == .event ? .events : .overview)
                            guard !Task.isCancelled else { return }
                            sourceTask = nil
                            if opened { self.citation = nil } else { sourceIssue = true }
                        }
                    }
                    .disabled(sourceTask != nil)
                    if sourceTask != nil { ProgressView().controlSize(.small) }
                }
                Spacer()
                Button(studioText("完成")) { self.citation = nil }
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

struct SavedAPIKeyRemoval: Identifiable, Equatable {
    let id: UUID
    let host: String
    private let configuration: AIModelConfiguration

    init?(saved: AIModelConfiguration?, address: String) {
        guard let saved, let id = saved.credentialID, let host = saved.endpoint.host,
              saved.endpoint.absoluteString == address.trimmed else { return nil }
        self.id = id
        self.host = host
        configuration = saved
    }

    func confirm(saved: AIModelConfiguration?, address: String,
                 persist: (AIModelConfiguration) -> Bool, remove: (AIModelConfiguration) throws -> Void) throws {
        guard self == Self(saved: saved, address: address) else { throw AIModelError.saveFailed }
        var updated = configuration
        updated.credentialID = nil
        guard persist(updated) else { throw AIModelError.saveFailed }
        do {
            try remove(configuration)
        } catch {
            // Keep the association usable when Keychain declined removal.
            guard persist(configuration) else { throw AIModelError.saveFailed }
            throw error
        }
    }
}

/// Only one API configuration is persisted. A new key replaces the old
/// Keychain item after the user approves the exact endpoints and saved ID.
struct APIKeyReplacement: Equatable {
    let previous: AIModelConfiguration
    let destination: AIModelConfiguration

    init?(saved: AIModelConfiguration?, destination: AIModelConfiguration) {
        guard let saved, saved.credentialID != nil, destination.credentialID == nil else { return nil }
        previous = saved
        self.destination = destination
    }

    struct Cleanup: Equatable {
        let unused: AIModelConfiguration
        let savedNewConfiguration: Bool

        // A delayed retry must never touch the active configuration, even if
        // the user has changed settings since the failure was shown.
        static func retry(_ item: AIModelConfiguration, in pending: [AIModelConfiguration],
                          saved: AIModelConfiguration?, remove: (AIModelConfiguration) throws -> Void) throws -> [AIModelConfiguration] {
            guard let id = item.credentialID, id != saved?.credentialID, pending.contains(item) else {
                throw AIModelError.saveFailed
            }
            try remove(item)
            return pending.filter { $0.credentialID != id }
        }
    }

    static func save(_ draft: AIModelConfiguration, key: String?, saved: AIModelConfiguration?,
                     approved: Self?, store: (String, URL) throws -> UUID,
                     persist: (AIModelConfiguration) -> Bool,
                     remove: (AIModelConfiguration) throws -> Void) throws -> Cleanup? {
        guard approved == Self(saved: saved, destination: draft) else { throw AIModelError.saveFailed }
        var next = draft
        if let key {
            guard draft.credentialID == nil else { throw AIModelError.saveFailed }
            next.credentialID = try store(key, draft.endpoint)
        } else {
            guard let id = draft.credentialID, saved?.credentialID == id, draft.endpoint == saved?.endpoint
            else { throw AIModelError.missingKey }
        }
        guard persist(next) else {
            if key != nil {
                do { try remove(next) }
                catch { return Cleanup(unused: next, savedNewConfiguration: false) }
            }
            throw AIModelError.saveFailed
        }
        if let approved {
            do { try remove(approved.previous) }
            catch { return Cleanup(unused: approved.previous, savedNewConfiguration: true) }
        }
        return nil
    }
}

struct StudioAISettingsView: View {
    @ObservedObject var workbench: WorkbenchModel
    @ObservedObject var betaPreferences: DesktopBetaPreferences

    @State private var mode = AIConnectionMode.agentCLI
    @State private var address = ""
    @State private var model = ""
    @State private var key = ""
    private enum KeyConfirmation: Identifiable {
        case remove(SavedAPIKeyRemoval)
        case replace(APIKeyReplacement)

        var id: String {
            switch self {
            case .remove(let target): "remove-" + target.id.uuidString
            case .replace(let target): "replace-" + target.destination.endpoint.absoluteString
            }
        }
    }
    @State private var keyConfirmation: KeyConfirmation?
    // Keep only configuration references for failed cleanup, never key material.
    @AppStorage("aiPendingCredentialCleanup") private var pendingCleanup = Data()
    @State private var executable = ""
    @State private var arguments = ""
    @State private var modelPath = ""
    @State private var choosingExecutable = false
    @State private var choosingModel = false
    @State private var choosingAgent = false
    @State private var manualTool = AIAgentCLI.codex
    @State private var installations: [AIAgentCLIInstallation] = []
    @State private var manualInstallation: AIAgentCLIInstallation?
    @State private var selectedAgent: AIAgentCLIInstallation?
    @State private var scanRevision = 0
    @State private var scanning = true
    @State private var status: String?
    @State private var failed = false
    @State private var testTask: Task<Void, Never>?

    private var saved: AIModelConfiguration? { workbench.preferences.aiModel }
    private var removableKey: SavedAPIKeyRemoval? { SavedAPIKeyRemoval(saved: saved, address: address) }
    private var canReuseKey: Bool { removableKey != nil }
    private var isEnabled: Bool { betaPreferences.enabled.contains(.aiAssistant) }
    private var apiPreset: AIAPIPreset? { AIAPIPreset.matching(address) }
    private var savedAgent: AIAgentCLIConfiguration? { workbench.preferences.aiAgentCLI }

    private func setting(_ value: Binding<String>) -> Binding<String> {
        Binding(get: { value.wrappedValue }, set: { value.wrappedValue = $0; status = nil })
    }

    var body: some View {
        Form {
            Section(studioText("Beta 功能")) {
                Toggle(studioText("AI 助手"), isOn: Binding(get: { isEnabled }, set: {
                    betaPreferences.setEnabled($0, for: .aiAssistant)
                }))
                .accessibilityIdentifier("aiSettingsEnabled")
            }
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
                case .agentCLI: agentFields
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
                    } else if mode == .agentCLI {
                        Button(action: test) {
                            AIProviderLabel(title: studioText("测试并启用"), brand: selectedAgent?.tool.brand, fallback: "play")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(scanning || selectedAgent?.canConnect != true)
                        .accessibilityIdentifier("aiTestAndEnableCLI")
                    } else {
                        Button(studioText(mode == .cli ? "测试 CLI" : "测试连接"), action: test)
                            .disabled(!isEnabled)
                            .accessibilityIdentifier("aiTestConnection")
                        Button(studioText("保存"), action: save).buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("aiSaveConfiguration")
                    }
                    Spacer()
                }
                if mode == .api, let target = removableKey {
                    Button(studioText("移除 \(target.host) 的本地密钥…"), role: .destructive) {
                        keyConfirmation = .remove(target)
                    }
                    .disabled(testTask != nil)
                    .accessibilityIdentifier("aiRemoveSavedKey")
                }
                if let status {
                    Label(status, systemImage: failed ? "exclamationmark.circle" : "checkmark.circle")
                        .foregroundStyle(failed ? .orange : .secondary)
                        .accessibilityIdentifier("aiSettingsStatus")
                }
                if mode == .api {
                    ForEach(unusedCredentials, id: \.credentialID) { item in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(studioText("\(item.endpoint.absoluteString) 的未使用密钥仍在本机钥匙串中。"))
                                .foregroundStyle(.secondary).textSelection(.enabled)
                            Button(studioText("重试清理未使用的密钥")) { retryCleanup(item) }
                                .disabled(testTask != nil)
                                .accessibilityHint(item.endpoint.absoluteString)
                                .accessibilityIdentifier("aiRetryKeyCleanup")
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .alert(item: $keyConfirmation) { confirmation in
            switch confirmation {
            case .remove(let target):
                Alert(title: Text(studioText("移除 \(target.host) 的本地 API Key？")),
                      message: Text(studioText("只会删除这台 Mac 钥匙串中的副本。若要再次使用，请重新输入密钥。")),
                      primaryButton: .destructive(Text(studioText("移除"))) { removeKey(target) },
                      secondaryButton: .cancel(Text(studioText("取消"))))
            case .replace(let target):
                Alert(title: Text(studioText("保存新配置并替换本地密钥？")),
                      message: Text(studioText("仅保留一个 API 配置。保存 \(target.destination.endpoint.absoluteString) 后，将移除 \(target.previous.endpoint.absoluteString) 的旧本地密钥。此操作不会吊销服务端密钥。")),
                      primaryButton: .destructive(Text(studioText("替换并保存"))) { save(approved: target) },
                      secondaryButton: .cancel(Text(studioText("取消"))))
            }
        }
        .onAppear {
            mode = workbench.preferences.aiConnectionMode ?? (saved == nil ? .agentCLI : .api)
            address = saved?.endpoint.absoluteString ?? ""
            model = saved?.model ?? ""
            if let cli = workbench.preferences.aiLocalCLI {
                executable = cli.executable.path
                arguments = cli.arguments.joined(separator: "\n")
                modelPath = cli.modelFile?.path ?? ""
            }
        }
        .task(id: scanRevision) {
            scanning = true
            let discovered = await Task.detached(priority: .utility) { AIAgentCLIInstallation.discover() }.value
            guard !Task.isCancelled else { return }
            installations = discovered
            if let known = manualInstallation {
                manualInstallation = AIAgentCLIInstallation(tool: known.tool, path: known.path)
            } else if let savedAgent, !discovered.contains(where: { $0.tool == savedAgent.tool && $0.path == savedAgent.path }) {
                manualInstallation = AIAgentCLIInstallation(tool: savedAgent.tool, path: savedAgent.path)
            }
            if let selectedAgent, !agentInstallations.contains(selectedAgent) { self.selectedAgent = nil }
            if selectedAgent == nil, let savedAgent {
                selectedAgent = agentInstallations.first { $0.tool == savedAgent.tool && $0.path == savedAgent.path }
            }
            scanning = false
        }
        .fileImporter(isPresented: $choosingAgent, allowedContentTypes: [.item]) { result in
            guard case .success(let url) = result else { return }
            guard let installation = AIAgentCLIInstallation(tool: manualTool, path: url.path), installation.canConnect else {
                report(AIModelError.agentCLIUnsupported.localizedDescription, failed: true)
                return
            }
            manualInstallation = installation
            selectedAgent = installation
            status = nil
        }
        .onChange(of: mode) { status = nil }
        .onReceive(betaPreferences.$enabled) { enabled in
            if !enabled.contains(.aiAssistant) { stopTest(); status = nil }
        }
        .onDisappear { stopTest(); key = "" }
    }

    private var apiFields: some View {
        Section(studioText("模型 API")) {
            LabeledContent(studioText("服务预设")) {
                Menu {
                    ForEach(AIAPIPreset.allCases) { preset in
                        Button { apply(preset) } label: { AIProviderLabel(title: preset.title, brand: preset.brand) }
                    }
                    Divider()
                    Button(studioText("自定义")) { address = ""; model = ""; key = ""; status = nil }
                } label: {
                    AIProviderLabel(title: apiPreset?.title ?? studioText("自定义"), brand: apiPreset?.brand, fallback: "slider.horizontal.3")
                }
                .accessibilityIdentifier("aiAPIPreset")
            }
            TextField(studioText("API 请求地址"), text: Binding(get: { address }, set: { value in
                if value.trimmed != address.trimmed { key = "" }
                address = value
                status = nil
            }), prompt: Text("https://ai.example.com/v1/chat/completions"))
                .accessibilityIdentifier("aiEndpoint")
            TextField(studioText("模型名称"), text: setting($model))
                .accessibilityIdentifier("aiModel")
            SecureField("API Key", text: setting($key), prompt: Text(studioText(canReuseKey ? "已保存，可输入新密钥替换" : "输入 API Key")))
                .accessibilityIdentifier("aiAPIKey")
            Text(studioText("填写支持 Chat Completions 的完整 HTTPS 地址。API Key 保存在钥匙串中。"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func apply(_ preset: AIAPIPreset) {
        if address.trimmed != preset.endpoint { key = "" }
        address = preset.endpoint
        model = preset.model
        status = nil
    }

    private var agentInstallations: [AIAgentCLIInstallation] {
        guard let manualInstallation else { return installations }
        return [manualInstallation] + installations.filter { $0.id != manualInstallation.id }
    }

    private var agentFields: some View {
        Section(studioText("已安装的 AI CLI")) {
            if scanning {
                ProgressView(studioText("正在检测 CLI…")).controlSize(.small)
            } else if agentInstallations.isEmpty {
                Text(studioText("未找到支持识别的 AI CLI。可手动选择 Codex 或 Claude Code。"))
                    .foregroundStyle(.secondary)
            }
            ForEach(agentInstallations) { installation in
                if installation.canConnect {
                    Button {
                        selectedAgent = installation
                        status = nil
                    } label: {
                        agentRow(installation)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selectedAgent?.id == installation.id ? .isSelected : [])
                    .accessibilityIdentifier("aiDiscoveredCLI." + installation.tool.rawValue)
                } else {
                    agentRow(installation)
                        .accessibilityIdentifier("aiDiscoveredCLI." + installation.tool.rawValue)
                }
            }
            if let savedAgent, (try? savedAgent.validate()) == nil, !scanning {
                Label(AIModelError.agentCLIChanged.localizedDescription, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button(studioText("重新检测")) { scanRevision += 1; status = nil }
                    .disabled(scanning)
                    .accessibilityIdentifier("aiRescanCLI")
                Menu(studioText("手动选择 CLI…")) {
                    ForEach(AIAgentCLI.allCases.filter(\.supportsDiagnosis)) { tool in
                        Button(tool.title) { manualTool = tool; choosingAgent = true }
                    }
                }
                .fixedSize()
                Spacer()
            }
            Text(studioText("测试使用模拟诊断数据，并复用 CLI 登录。日常诊断会通过选定的服务发送已勾选的证据。"))
                .font(.caption).foregroundStyle(.secondary)
            if selectedAgent?.tool == .codex {
                Text(studioText("Codex 需要在 ~/.codex/auth.json 中保存的有效登录。请先在终端更新已过期的登录。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func agentRow(_ installation: AIAgentCLIInstallation) -> some View {
        let selected = selectedAgent?.id == installation.id
        let active = isEnabled && workbench.preferences.aiConnectionMode == .agentCLI
            && savedAgent?.tool == installation.tool && savedAgent?.executable == installation.executable
            && (try? savedAgent?.validate()) != nil
        return HStack(spacing: 9) {
            AIProviderMark(brand: installation.tool.brand, size: 21)
                .padding(6)
                .background(installation.tool.brand.tint.opacity(0.13), in: .rect(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 2) {
                Text(installation.tool.title).fontWeight(.medium)
                Text(verbatim: installation.path).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 6)
            if active {
                Text(studioText("当前使用")).font(.caption).foregroundStyle(installation.tool.brand.tint)
            } else if !installation.canConnect {
                if !installation.tool.supportsDiagnosis, let preset = installation.tool.relatedAPI {
                    Button(studioText("使用 \(preset.title) API")) { apply(preset); mode = .api }
                        .controlSize(.small)
                        .accessibilityIdentifier("aiDiscoveredPreset." + installation.tool.rawValue)
                } else {
                    Text(studioText(installation.tool.supportsDiagnosis ? "需要原生版本" : "仅检测到安装"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if installation.canConnect {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? installation.tool.brand.tint : .secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .help(installation.path)
    }

    private var cliFields: some View {
        Section(studioText("离线 CLI")) {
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

    private func save() { save(approved: nil) }

    private func save(approved: APIKeyReplacement?) {
        guard testTask == nil, approved == nil || mode == .api else { return }
        do {
            switch mode {
            case .agentCLI: return
            case .api:
                let draft = try apiDraft()
                if approved == nil, let target = APIKeyReplacement(saved: saved, destination: draft.configuration) {
                    keyConfirmation = .replace(target)
                    return
                }
                if let cleanup = try APIKeyReplacement.save(draft.configuration, key: draft.key, saved: saved, approved: approved,
                    store: AIModelCredentials.store, persist: { workbench.saveAIProvider(.api($0)) }, remove: AIModelCredentials.remove) {
                    rememberUnused(unusedCredentials + [cleanup.unused])
                    if cleanup.savedNewConfiguration {
                        self.key = ""
                        report(studioText("新配置已保存，旧密钥未能移除。"), failed: true)
                    } else {
                        report(studioText("新配置未保存，临时密钥未能移除。"), failed: true)
                    }
                    return
                }
            case .cli:
                guard try workbench.saveAIProvider(.cli(cliDraft())) else { throw AIModelError.saveFailed }
            }
            self.key = ""
            report(studioText("AI 设置已保存。"))
        } catch {
            report(error.localizedDescription, failed: true)
        }
    }

    private var unusedCredentials: [AIModelConfiguration] {
        let entries = (try? JSONDecoder().decode([AIModelConfiguration].self, from: pendingCleanup)) ?? []
        return entries.filter { $0.credentialID != nil && $0.credentialID != saved?.credentialID }
    }

    private func rememberUnused(_ entries: [AIModelConfiguration]) {
        if let data = try? JSONEncoder().encode(entries) { pendingCleanup = data }
    }

    private func retryCleanup(_ item: AIModelConfiguration) {
        guard testTask == nil, mode == .api else { return }
        do {
            let remaining = try APIKeyReplacement.Cleanup.retry(item, in: unusedCredentials, saved: saved,
                                                                remove: AIModelCredentials.remove)
            rememberUnused(remaining)
            report(studioText("已清理未使用的密钥。"))
        } catch {
            report(error.localizedDescription, failed: true)
        }
    }

    private func removeKey(_ target: SavedAPIKeyRemoval) {
        guard mode == .api, testTask == nil else { return }
        do {
            try target.confirm(saved: saved, address: address, persist: {
                workbench.saveAIProvider(.api($0), activate: false)
            }, remove: AIModelCredentials.remove)
            report(studioText("API Key 已移除。"))
        } catch {
            report(error.localizedDescription, failed: true)
        }
    }

    private func test() {
        guard (isEnabled || mode == .agentCLI), testTask == nil else { return }
        do {
            let client: any AIModelClient
            let agent: AIAgentCLIClient?
            let mode = self.mode
            switch mode {
            case .agentCLI:
                guard let selectedAgent else { return }
                let connected = try AIAgentCLIClient(configuration: .init(installation: selectedAgent))
                agent = connected
                client = connected
            case .api:
                agent = nil
                let (configuration, suppliedKey) = try apiDraft()
                let key = try suppliedKey ?? AIModelCredentials.read(configuration)
                client = AIChatCompletionsClient(configuration: configuration, key: key)
            case .cli:
                agent = nil
                client = try AIProviderConfiguration.cli(cliDraft()).makeClient()
            }
            status = nil
            testTask = Task {
                do {
                    try Task.checkCancellation()
                    try await agent?.verify()
                    if mode != .api {
                        let response = try await client.complete([.init(role: "user", content: #"""
                            This is a connection test with synthetic evidence TEST1. Return exactly this JSON object:
                            {"summary":"OK","evidenceIDs":["TEST1"],"nextSteps":[],"missingInformation":null}
                            """#)])
                        _ = try AIDiagnosis.decode(response, allowedIDs: ["TEST1"])
                    } else {
                        _ = try await client.complete([.init(role: "user", content: "Reply with the single word OK.")])
                    }
                    guard !Task.isCancelled else { return }
                    if let agent {
                        try agent.configuration.validate()
                        guard workbench.saveAIProvider(.agentCLI(agent.configuration)) else { throw AIModelError.saveFailed }
                        betaPreferences.setEnabled(true, for: .aiAssistant)
                        report(studioText("已启用 \(agent.configuration.tool.title)。"))
                    } else {
                        report(studioText(mode == .cli ? "本地 CLI 测试通过。" : "模型连接成功。"))
                    }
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
