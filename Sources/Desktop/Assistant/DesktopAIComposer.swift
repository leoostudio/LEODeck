import SwiftUI

extension DesktopAIAssistantPane {
    var draftEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: assistant.current.displayTitle).font(.headline).lineLimit(1)
            TextEditor(text: $assistant.question).font(.body).frame(minHeight: 175)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(palette.border))
            HStack {
                Text(verbatim: "\(assistant.question.utf8.count) / 2048 B")
                    .font(.caption.monospacedDigit()).foregroundStyle(assistant.questionTooLong ? palette.warning : palette.muted)
                Spacer()
                Button(studioText("完成")) { expandedEditor = false; questionFocused = true }.keyboardShortcut(.cancelAction)
            }
        }.padding().frame(minWidth: 400, idealWidth: 520, idealHeight: 310)
    }

    func composer(_ scroll: ScrollViewProxy) -> some View {
        let draft = preview
        return VStack(alignment: .leading, spacing: 4) {
            if unreadBelow {
                Button(assistant.failures.isEmpty ? studioText("查看新回复 ↓") : studioText("查看新动态 ↓")) {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                        scroll.scrollTo("aiConversationEnd", anchor: .bottom)
                    }
                }
                .buttonStyle(.borderless).foregroundStyle(palette.reference)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityIdentifier("aiJumpToLatest")
            }
            if let plan = draft?.plan, plan.choices.count > 1 {
                Menu {
                    ForEach(plan.choices) { choice in
                        Button(choice.label + " · " + String(choice.text.prefix(72))) {
                            assistant.current.itemID = choice.id
                        }
                    }
                } label: {
                    Label(plan.item?.label ?? studioText("请选择要追问的具体内容。"), systemImage: "quote.bubble")
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("aiFollowUpTarget")
            }
            if assistant.reference != nil || !assistant.remember || !assistant.includeHistory || !assistant.related.isEmpty {
                WorkloadFilterLayout {
                    if let id = assistant.reference, let turn = assistant.turns.first(where: { $0.id == id }) {
                        Button { assistant.reference = nil } label: {
                            Label("#\(turn.number)", systemImage: "xmark.circle")
                        }
                        .accessibilityLabel(studioText("取消引用") + " #\(turn.number)")
                        .help(studioText("取消引用") + " · " + turn.input.question)
                    }
                    if !assistant.includeHistory { Text(studioText("不附带历史")) }
                    if !assistant.remember { Label(studioText("仅本轮可见"), systemImage: "eye.slash") }
                    if !assistant.related.isEmpty {
                        Label(studioText("关联资源") + " \(assistant.related.count)", systemImage: "link")
                    }
                }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if assistant.current.mode != .general && assistant.phase == .idle && (assistant.needsReview || assistant.historicalMode || assistant.isStale || (staleCapture != nil && assistant.snapshot?.capturedAt == staleCapture)) {
                WorkloadFilterLayout {
                    Label(assistant.needsReview ? studioText("资源状态有变化") :
                            (assistant.historicalMode ? studioText("分析原快照") : studioText("快照已超过 30 秒")),
                          systemImage: "clock.badge.exclamationmark")
                        .foregroundStyle(palette.warning)
                    Button(studioText("更新证据")) {
                        assistant.refresh()
                        questionFocused = true
                    }
                    .help(studioText("重新读取并保留草稿，不调用模型。"))
                    .accessibilityIdentifier("aiReviewRefresh")
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.aiRefreshStale, action: assistant.refresh))
                    #endif
                    if assistant.locked {
                        Button(studioText("解除快照锁定")) { assistant.locked = false }
                    } else {
                        Toggle(studioText("分析原快照一次"), isOn: $assistant.oneShot)
                    }
                }.font(.caption)
            }
            if let delta = assistant.current.refreshSummary, assistant.phase == .idle, !assistant.isStale {
                HStack(spacing: 6) {
                    Label(delta.first ?? studioText("已更新，未检测到状态变化"), systemImage: "arrow.triangle.2.circlepath")
                        .lineLimit(1).truncationMode(.middle)
                    if !delta.isEmpty {
                        Button(studioText("查看变化") + " (\(delta.count))") { showChanges = true }
                            .fixedSize().popover(isPresented: $showChanges) {
                                ScrollView {
                                    VStack(alignment: .leading, spacing: 8) {
                                        steps("与上次采集相比", symbol: "arrow.left.arrow.right", values: delta)
                                    }.padding()
                                }.frame(width: 310, height: min(280, 84 + CGFloat(delta.count) * 40))
                            }
                    }
                    Spacer(minLength: 0)
                    Button { assistant.current.refreshSummary = nil } label: {
                        Label(studioText("关闭"), systemImage: "xmark").labelStyle(.iconOnly).frame(width: 22,height: 22)
                    }
                }.font(.caption).foregroundStyle(palette.muted).buttonStyle(.borderless)
            }
            if let warning = composerWarning(draft) {
                Button { assistant.page = .evidence } label: {
                    Label(warning, systemImage: "exclamationmark.triangle").lineLimit(2)
                        .multilineTextAlignment(.leading).foregroundStyle(palette.warning)
                }
                .font(.caption).buttonStyle(.plain).help(warning)
                .accessibilityIdentifier("aiRequestWarning")
            }
            HStack(alignment: .bottom, spacing: 6) {
                TextField(assistant.phase == .sending ? studioText("先写下一问…") : questionPlaceholder, text: $assistant.question, axis: .vertical)
                    .lineLimit(1...(shortPane ? 2 : 5))
                    .font(.body).textFieldStyle(.plain)
                    .padding(.vertical, 3)
                    .focused($questionFocused)
                    .accessibilityIdentifier("aiQuestion")
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.aiComposer))
                    #endif
                if assistant.question.contains("\n") || assistant.question.count > 60 {
                    Button { expandedEditor = true } label: {
                        Label(studioText("展开输入框"), systemImage: "arrow.up.left.and.arrow.down.right")
                            .labelStyle(.iconOnly).frame(width: 24, height: 24).contentShape(Rectangle())
                    }.buttonStyle(.plain).help(studioText("展开输入框")).accessibilityIdentifier("aiExpandDraft")
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.aiExpandDraft))
                    #endif
                }
                if assistant.phase != .idle {
                    Button(studioText("停止等待"), action: assistant.cancel)
                } else if let configuration, configuration.isReady, !(assistant.offlineOnly && configuration.mode != .cli) {
                    sendButton(configuration, draft: draft)
                } else {
                    Button(studioText("前往 AI 设置"), action: openSettings).buttonStyle(.borderedProminent)
                }
            }
            .padding(.leading, 9).padding(.trailing, 5).padding(.vertical, shortPane ? 4 : 6)
            .background(palette.surface, in: .rect(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(questionFocused ? palette.reference : palette.border) }
            contextBar(draft)
        }
        .padding(.horizontal, 12).padding(.vertical, shortPane ? 4 : 8)
        .background(palette.background)
    }

    private func toggleContextPanel() {
        if columns == 1 { showingMemory = true }
        else if columns == 2 && leftPanel { leftPanel = false; rightPanel = true }
        else { rightPanel.toggle() }
    }

    private func contextBar(_ draft: AIRequestPreview?) -> some View {
        let count = draft?.input.evidence.count ?? assistant.evidence.count
        let pairs = draft?.plan.full.count ?? 0
        let summaries = draft?.plan.summarized.count ?? 0
        let revision = assistant.current.mode == .general ? "" : studioText("快照") + " V\(assistant.current.revision) · "
        let info = revision + "\(pairs) " + studioText("轮原文") + " · \(summaries) " + studioText("条摘要")
        return HStack(spacing: 8) {
            Button { assistant.page = .evidence } label: {
                if let provider = draft?.configuration ?? configuration {
                    HStack(spacing: 4) { destination(provider) }
                } else {
                    Label(studioText("尚未配置模型"), systemImage: "gearshape")
                }
            }
            .foregroundStyle(palette.ink)
            .help(studioText("证据与隐私") + " · " + (configuration?.selectionLabel ?? ""))
            .accessibilityIdentifier("aiOpenEvidence")
            #if DESKTOP_GUI_REGRESSION
            .background(DesktopGUIRegression.probe(.aiOpenEvidence))
            #endif
            Spacer(minLength: 0)
            if assistant.current.mode != .general {
                Button { showingAttachments.toggle() } label: {
                    Label(studioText("\(count) 项证据"), systemImage: "paperclip")
                }
                .disabled(assistant.snapshot == nil)
                .popover(isPresented: $showingAttachments, arrowEdge: .top) { attachments }
                .accessibilityIdentifier("aiAttachments")
                .fixedSize()
            }
            if draft?.input.logCapturedAt != nil || (draft == nil && assistant.log != nil && !assistant.excluded.contains(.log)) {
                Label(studioText("日志") + " ×1", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(palette.warning).fixedSize()
            }
            Button(action: toggleContextPanel) {
                Label(assistant.includeHistory ? studioText("历史 \(pairs + summaries) 轮") : studioText("不附带历史"), systemImage: assistant.locked ? "lock" : "brain")
                    .frame(minHeight: 20)
            }
            .fixedSize()
            .accessibilityLabel(studioText("本轮上下文"))
            .accessibilityValue(info)
            .accessibilityIdentifier("aiMemory")
            .help(studioText("本轮上下文") + " · " + info)
            #if DESKTOP_GUI_REGRESSION
            .background(DesktopGUIRegression.probe(.aiMemory, message: String(columns), action: toggleContextPanel))
            #endif
            if let configuration, let draft {
                previewButton(configuration, preview: draft, compact: true)
            }
        }
        .buttonStyle(.borderless).font(.caption).lineLimit(1)
        .foregroundStyle(palette.reference)
    }

    private var questionPlaceholder: String {
        switch assistant.current.mode {
        case .general: studioText("输入问题…")
        case .cluster: studioText("询问当前集群…")
        case .resource: if let name = assistant.scope?.pod.name { studioText("询问 \(name)…") } else { studioText("询问当前资源…") }
        }
    }

    func composerWarning(_ draft: AIRequestPreview?) -> String? {
        if assistant.offlineOnly && configuration?.mode != .cli { return studioText("仅允许离线 CLI") }
        if assistant.questionTooLong { return studioText("问题太长，请缩短后再发送。") }
        if let issue = draft?.issue { return issue }
        if assistant.current.mode != .general, let draft, draft.input.evidence.isEmpty { return studioText("请至少选择一项证据。") }
        if let draft, draft.input.question != assistant.question.trimmed {
            return studioText("问题中的敏感内容已遮盖：\(draft.input.question)")
        }
        if let draft, draft.input.evidence.count < assistant.evidence.count {
            return studioText("已精简请求，请核对完整预览。")
        }
        if !assistant.excluded.contains(.log), let warning = assistant.snapshot?.logNotices.first { return warning }
        if let draft, let notice = draft.notices.last(where: { $0 != studioText("包含上次快照与本次状态的对比。") }),
           (draft.input.logCapturedAt != nil || draft.historyCount < assistant.turns.count) {
            return notice
        }
        return nil
    }

    func sendButton(_ configuration: AIProviderConfiguration, draft: AIRequestPreview?) -> some View {
        let historical = assistant.historicalMode
        let title = historical ? studioText("分析原快照")
            : studioText(configuration.mode == .cli ? "本地运行" : "发送")
        return Button {
            if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.hasMarkedText() { return }
            guard let draft, draft.canSend, assistant.failedTarget == nil else { return }
            if draft.requiresConfirmation || assistant.current.refreshSummary?.isEmpty == false {
                request = .init(configuration: configuration, preview: draft, historical: historical, confirmation: true)
            } else {
                assistant.sendConfirmed(configuration: configuration, historical: historical, preview: draft)
            }
        } label: {
            AIProviderLabel(title: title, brand: configuration.brand, fallback: "arrow.up")
                .lineLimit(1).fixedSize()
        }
        .buttonStyle(.borderedProminent)
        .help(historical ? title : title + " · ⌘↩")
        .keyboardShortcut(historical ? nil : KeyboardShortcut(.return, modifiers: .command))
        .disabled(draft?.canSend != true || assistant.questionTooLong || ((assistant.needsReview || assistant.isStale) && !historical))
        .accessibilityIdentifier("aiSend")
    }

    func previewButton(_ configuration: AIProviderConfiguration, preview: AIRequestPreview, compact: Bool = false) -> some View {
        let budget = String(format: "%.1f / %d KiB", Double(preview.byteCount) / 1024, AIModelLimits.request / 1024)
        return Button {
            showingAttachments = false
            request = .init(configuration: configuration, preview: preview, historical: assistant.historicalMode, confirmation: false)
        } label: {
            Label(compact ? studioText("预览") : studioText("预览完整请求"), systemImage: "eye")
                .lineLimit(1).monospacedDigit()
                .foregroundStyle(preview.fits ? palette.reference : palette.critical)
        }
        .buttonStyle(.borderless)
        .fixedSize()
        .help(studioText("预览完整请求") + " · " + budget)
        .accessibilityLabel(studioText("预览完整请求"))
        .accessibilityValue(budget)
        .accessibilityIdentifier("aiRequestPreview")
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.aiPreview))
        #endif
    }

    func requestView(_ item: Request) -> some View {
        let draft = item.preview
        return VStack(alignment: .leading, spacing: 10) {
            Text(studioText(item.confirmation ? "确认发送内容" : "预览完整请求")).font(.headline)
            if usesHTTP(draft.configuration) { StudioHTTPWarning() }
            if item.confirmation && item.retryID == nil, let delta = assistant.current.refreshSummary, !delta.isEmpty {
                Label(delta.joined(separator: " · "), systemImage: "arrow.left.arrow.right")
                    .font(.caption).foregroundStyle(palette.warning).lineLimit(3)
            }
            HStack {
                Text(studioText("\(draft.input.evidence.count) 项证据"))
                Text(verbatim: draft.plan.label)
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
                    // A valid endpoint or CLI path can span more than the entire sheet.
                    destinationDetails(draft.configuration)
                    Divider()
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
                        if let id = item.retryID {
                            assistant.retryFailed(id, configuration: item.configuration)
                        } else {
                            assistant.sendConfirmed(configuration: item.configuration, historical: item.historical, preview: draft)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.canSend || assistant.phase != .idle || configuration != item.configuration
                              || (item.retryID != nil && item.retryID != assistant.retry?.id))
                    .accessibilityIdentifier("aiConfirmSend")
                }
            }
        }
        .padding(16)
        .frame(width: 540, height: 420)
        .accessibilityIdentifier("aiCompleteRequest")
    }

    func usesHTTP(_ configuration: AIProviderConfiguration?) -> Bool {
        switch configuration {
        case .api(let api): api.endpoint.scheme?.lowercased() == "http"
        case .agentCLI(let cli): cli.options.service?.address.hasPrefix("http://") == true
        default: false
        }
    }

    @ViewBuilder func destination(_ configuration: AIProviderConfiguration?) -> some View {
        if usesHTTP(configuration) {
            Label("HTTP", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                .help(AICodexIssue.httpNotice).fixedSize()
        }
        switch configuration {
        case .api(let api):
            let address = api.origin.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? api.origin
            AIProviderLabel(title: studioText("联网") + " · " + address,
                            brand: configuration?.brand, fallback: "network")
                .lineLimit(1).truncationMode(.middle)
                .help(configuration?.selectionLabel ?? api.model).accessibilityIdentifier("aiDestination")
        case .cli(let cli):
            Label(studioText("离线 CLI"), systemImage: "terminal")
                .help(cli.executable.path).accessibilityIdentifier("aiDestination")
        case .agentCLI(let cli):
            AIProviderLabel(title: cli.options.service == nil ? studioText("通过 \(cli.tool.title) 联网") :
                                AIProviderConfiguration.agentCLI(cli).selectionLabel, brand: cli.tool.brand)
                .help(configuration?.selectionLabel ?? cli.tool.title).accessibilityIdentifier("aiDestination")
        case nil: EmptyView()
        }
    }

    @ViewBuilder func destinationDetails(_ configuration: AIProviderConfiguration) -> some View {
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
            if let service = cli.options.service {
                Text(verbatim: service.address + " · " + cli.options.model).textSelection(.enabled)
            }
            Text(verbatim: cli.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    var attachments: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let destination = preview?.configuration ?? configuration {
                    if usesHTTP(destination) { StudioHTTPWarning() }
                    destinationDetails(destination)
                }
                Button {
                    showingAttachments = false
                    assistant.page = .evidence
                } label: { Label(studioText("证据与隐私"), systemImage: "lock.shield") }
                .buttonStyle(.link)
                attachmentOptions
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .frame(width: 340)
        .frame(idealHeight: 235, maxHeight: 320)
    }

    @ViewBuilder func attachment(_ kind: AIEvidence.Kind) -> some View {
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
}
