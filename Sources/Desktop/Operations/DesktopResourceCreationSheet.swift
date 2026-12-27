import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DesktopResourceCreationSheet: View {
    let request: DesktopResourceCreation
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    @Environment(\.dismiss) private var dismiss
    @State private var source = ""
    @State private var session = YAMLEditorSession()
    @State private var diagnostic: YAMLDiagnostic?
    @State private var form = KubernetesResourceTemplate()
    @State private var showingForm = false
    @FocusState private var templateField: KubernetesResourceTemplate.Field?
    @State private var generated: String?
    @State private var copyName = ""
    @State private var copyBaseline: String?
    @State private var copyComparison: [String] = []
    @State private var consent = false
    @State private var importing = false
    @State private var discard = false
    @State private var mode = ResourceApply.Mode.create
    @State private var namespace = ""
    @State private var items: [ResourceApply.Item] = []
    @State private var selectedID: Int?
    @State private var excluded: Set<Int> = []
    @State private var interrupted: Set<Int> = []
    @State private var allowPartial = false
    @State private var policy: ResourceOperationPolicy?
    @State private var confirmation = ""
    @State private var outcomes: [Int: ResourceApply.Outcome] = [:]
    @State private var working = false
    @State private var writing = false
    @State private var stop = false
    @State private var problem: String?

    private var duplicate: DesktopResourceReference? {
        if case .duplicate(let reference) = request.source { return reference }
        return nil
    }
    private var current: Bool { workspace.creationIsCurrent(request, workbench: workbench) }
    private var composing: Bool { (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true }
    private var context: String { request.connection.context.name }
    private var scope: DesktopNamespace { namespace.isEmpty ? request.namespace : .named(namespace) }
    private var pending: [ResourceApply.Item] { items.filter { outcomes[$0.id] == nil } }
    private var selected: [ResourceApply.Item] { pending.filter { $0.ready && !excluded.contains($0.id) } }
    private var blocked: Bool { pending.contains { $0.action == .blocked } }
    private var finished: Bool { !items.isEmpty && pending.isEmpty }
    private var protectsDraft: Bool {
        working || (!finished && (!source.isEmpty || showingForm || !copyName.isEmpty))
    }
    private var requiredName: String? {
        let targets = selected
        guard let policy, let first = targets.first?.reference else { return nil }
        let batch = targets.count > 1
        let risk = targets.contains { item in
            guard let reference = item.reference else { return true }
            return policy.requiresConfirmation(for: reference, scalingToZero: item.scalingToZero, batch: batch)
        }
        return risk ? (batch ? context : first.name) : nil
    }
    private var canWrite: Bool {
        current && !working && !selected.isEmpty && (!blocked || allowPartial)
            && policy == workbench.operationPolicy(for: request.connection)
            && (requiredName.map { confirmation == $0 } ?? true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            Divider()
            if !current {
                Label(ResourceMutationFailure.changedScope.localizedDescription, systemImage: "lock.fill")
                    .foregroundStyle(.orange)
            } else if let problem {
                Text(verbatim: problem).foregroundStyle(.red).textSelection(.enabled)
            }
            if !items.isEmpty { review }
            else if let duplicate, source.isEmpty { copyForm(duplicate) }
            else if showingForm {
                DesktopResourceTemplateForm(draft: $form, kinds: KubernetesResourceTemplate.kinds.filter { workspace.showsResource($0) },
                                            focusedField: $templateField)
                    .disabled(!current || working)
            } else { editor }
            Divider()
            footer.padding(.trailing, 14)
        }
        .padding(16)
        .modifier(YAMLSheetLayout())
        .task(id: source) {
            copyComparison = []
            guard workspace.shows(.aiAssistant), let copyBaseline, duplicate?.kind != .secrets,
                  current, !source.isEmpty, items.isEmpty else { return }
            let draft = source
            do {
                try await Task.sleep(for: .milliseconds(450))
                let details = try await DesktopChangeChecklist.compareCopy(copyBaseline, draft)
                guard !Task.isCancelled, current, source == draft else { return }
                copyComparison = details
            } catch {
                if !Task.isCancelled && source == draft {
                    copyComparison = [studioText("暂时无法比较，请核对单份清单的语法和类型。")]
                }
            }
        }
        .interactiveDismissDisabled(protectsDraft || !items.isEmpty)
        .onChange(of: protectsDraft, initial: true) { _, active in
            guard workspace.dialogs.resourceCreation?.id == request.id else { return }
            workspace.dialogs.editorSession.protect(request.id, active: active)
        }
        .alert(studioText("放弃未保存的修改？"), isPresented: $discard) {
            Button(studioText("继续编辑"), role: .cancel) {}
            Button(studioText("放弃修改"), role: .destructive) { dismiss() }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.yaml, .json, .plainText]) { result in
            do {
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                guard current, source.isEmpty else { return }
                source = try ConfigurationYAMLFile.read(url)
                problem = nil
            } catch { problem = error.localizedDescription }
        }
        .task {
            switch request.source {
            case .blank: break
            case .template(let kind): form.kind = kind; showingForm = true
            case .file: importing = true
            case .clipboard: paste()
            case .duplicate(let reference): copyName = reference.name + "-copy"
            }
        }
    }

    @ViewBuilder private var localCheck: some View {
        if !items.isEmpty {
            let uncertain = items.filter { if case .unverified = outcomes[$0.id] { return true }; return false }
            let flagged = pending.filter { $0.action == .blocked || !$0.warnings.isEmpty }
            let focus = uncertain.first ?? flagged.first ?? items.first(where: { interrupted.contains($0.id) })
            let scopeCount = Set(items.compactMap { $0.reference?.namespace }.filter { !$0.isEmpty }).count
            let global = items.count { $0.reference?.kind.clusterScoped == true }
            let counts = studioText("\(items.count) 个目标 · \(scopeCount) 个命名空间 · 集群级 \(global) 个")
            let note = outcomes.isEmpty
                ? studioText("待核对的预检结果 \(flagged.count) 项。确认差异和警告，修改清单或范围后重新预检。")
                : studioText("待核实 \(uncertain.count) 项，已中断 \(interrupted.count) 项。先查实际状态，停止不会撤销已提交项。")
            let rows = items.map { item in
                let name = item.reference.map { [$0.kind.title, $0.namespace, $0.name].filter { !$0.isEmpty }.joined(separator: "/") }
                return "#\(item.id) · L\(item.line) · " + (name ?? "—") + " · " + (outcomes[item.id]?.title ?? item.action.title)
            }
            DesktopLocalGuide(label: outcomes.isEmpty ? studioText("查看目标清单") : studioText("核实提交结果"),
                              lines: [counts, note] + rows, actionTitle: focus == nil ? nil : studioText("定位待核对项"),
                              action: { selectedID = focus?.id })
        } else if let duplicate {
            DesktopLocalGuide(label: studioText("对照源对象"), lines: [
                duplicate.kind.title + " · " + duplicate.namespace + "/" + duplicate.name,
                duplicate.kind == .secrets ? studioText("复制前单独授权，核对新名称和使用方。")
                    : studioText("核对选择器与标签、域名、后端服务及卷引用，避免新对象误用原依赖。")
            ] + (current && duplicate.kind != .secrets ? copyComparison : []))
        } else if showingForm {
            let fields = form.exampleFields
            let paths = fields.map { $0 == .service && form.kind == .services ? "selector.app" : $0.rawValue }.joined(separator: " · ")
            let examples = fields.isEmpty ? [] : [studioText("仍与示例相同的字段有 \(paths)")]
            DesktopLocalGuide(label: studioText("核对模板"), lines: examples + [
                studioText("模板仅供示例。请按实际依赖核对镜像、端口、选择器和资源需求。")
            ], actionTitle: fields.isEmpty || working || !current ? nil : studioText("定位待核对项"), action: {
                templateField = form.exampleFields.first
            })
        } else {
            DesktopLocalGuide(label: studioText("核对清单"), lines: [
                scope.title + " · " + (mode == .create ? studioText("仅创建") : "Apply"),
                diagnostic == nil ? studioText("逐份核对命名空间和集群级资源。预检后可按文档行号查看目标和差异。")
                    : studioText("先处理编辑器标注的问题，再重新预检。")
            ])
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label(duplicate == nil ? studioText("新建或应用资源") : studioText("复制为新资源"),
                      systemImage: "plus.square.on.square").font(.headline)
                Spacer()
                if workspace.shows(.aiAssistant) { localCheck }
                Picker(studioText("模式"), selection: $mode) {
                    Text(studioText("仅创建")).tag(ResourceApply.Mode.create)
                    Text("Apply").tag(ResourceApply.Mode.apply)
                }
                .pickerStyle(.segmented).fixedSize()
                .disabled(working || duplicate != nil || !items.isEmpty || !current)
                .accessibilityIdentifier("creationMode")
            }
            HStack(spacing: 16) {
                Text(verbatim: "Context · " + context).help(context)
                if request.namespace.isAggregate && duplicate == nil {
                    if let names = request.namespace.configuredNames {
                        Picker("Namespace", selection: $namespace) {
                            Text(studioText("按清单指定")).tag("")
                            ForEach(names, id: \.self) { Text(verbatim: $0) }
                        }
                    } else {
                        TextField("Namespace", text: $namespace, prompt: Text(studioText("按清单指定")))
                            .textFieldStyle(.roundedBorder).frame(maxWidth: 250)
                    }
                } else {
                    let name = duplicate?.namespace ?? request.namespace.title
                    Text(verbatim: "Namespace · " + (name.isEmpty ? studioText("集群级") : name))
                }
            }
            .lineLimit(1).controlSize(.small)
            .disabled(working || !items.isEmpty || !current)
            .accessibilityIdentifier("creationScope")
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 6) {
            if source.isEmpty && duplicate == nil {
                HStack {
                    Button(studioText("导入 YAML 文件…")) { importing = true }
                    Button(studioText("粘贴并预览…")) { paste() }
                    Button(studioText("从模板创建…")) { showingForm = true }
                }
                .disabled(working || !current).controlSize(.small)
            } else if let generated {
                let intact = source.utf8.elementsEqual(generated.utf8)
                HStack {
                    Button(studioText("返回表单")) { showingForm = true }.disabled(working || !current || !intact)
#if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.templateReturn, message: intact ? "intact" : "manual") }
#endif
                    if !intact { Text(studioText("已手动编辑 YAML，撤销修改后可返回表单。")).foregroundStyle(.secondary) }
                }.controlSize(.small)
            }
            Text(mode == .create ? studioText("仅创建新资源。同名资源已存在时不会覆盖。") :
                    studioText("Apply 会创建缺失的资源，并更新已有资源。请核对服务端预检差异。"))
                .font(.caption).foregroundStyle(.secondary)
            YAMLCodeEditor(text: Binding(get: { source }, set: { value in
                source = value
                diagnostic = nil
                problem = nil
            }), editable: current && !working, label: studioText("资源 YAML"),
            submittedIssue: diagnostic, session: session) { text in
                try await ResourceApply.validateSyntax(text)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .accessibilityIdentifier("creationYAML")
            .frame(minHeight: 190, maxHeight: .infinity)
        }
    }

    private func copyForm(_ reference: DesktopResourceReference) -> some View {
        Form {
            LabeledContent(studioText("原资源"), value: reference.kind.objectKind + "/" + reference.name)
            TextField(studioText("新名称"), text: $copyName)
                .accessibilityIdentifier("creationCopyName")
            Text(studioText("将清除状态、归属和注解。请检查选择器、依赖、域名及存储配置。"))
                .foregroundStyle(.secondary)
            if reference.kind == .secrets {
                Toggle(studioText("允许复制 Secret 数据，预览仅显示键名。"), isOn: $consent)
                    .accessibilityIdentifier("creationSecretConsent")
#if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.secretConsent, message: consent ? "visible" : "protected") }
#endif
            }
        }
        .formStyle(.grouped).disabled(!current || working)
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(studioText("资源") + " · " + String(items.count)).font(.headline)
                if writing || finished {
                    Text(studioText("已处理") + " · " + String(outcomes.count) + "/" + String(items.count))
                } else {
                    Text(studioText("已选") + " · " + String(selected.count))
                    if blocked && pending.contains(where: \.ready) {
                        Toggle(studioText("仅提交预检通过的资源"), isOn: $allowPartial)
                            .disabled(working).accessibilityIdentifier("creationPartial")
#if DESKTOP_GUI_REGRESSION
                            .background { DesktopGUIRegression.probe(.creationPartial) }
#endif
                    }
                }
            }
            if items.count > 1 {
                Text(studioText("按依赖顺序逐项提交。停止只影响尚未开始的资源，成功项不会自动回滚。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HSplitView {
                List(items, selection: $selectedID) { item in
                    row(item).tag(item.id)
                }
                .frame(minWidth: 190, idealWidth: 295)
                .accessibilityIdentifier("creationPreviewList")
                if let item = items.first(where: { $0.id == selectedID }) ?? items.first {
                    DesktopResourceCreationDetail(item: item, outcome: outcomes[item.id])
                        .id(item.id).frame(minWidth: 250, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(.leading, 8)
                }
            }
            .frame(minHeight: 110, maxHeight: .infinity)
            if !working && !finished, policy != workbench.operationPolicy(for: request.connection) {
                Text(studioText("操作保护已变更，请重新预检。")).foregroundStyle(.orange)
            } else if !working, let requiredName {
                DesktopRiskConfirmation(expected: requiredName, input: $confirmation)
            }
        }
    }

    private func row(_ item: ResourceApply.Item) -> some View {
        HStack {
            if item.ready && outcomes[item.id] == nil && !writing {
                Toggle(studioText("提交"), isOn: Binding(get: { !excluded.contains(item.id) }, set: { value in
                    if value { excluded.remove(item.id) } else { excluded.insert(item.id) }
                    confirmation = ""
                })).labelsHidden().disabled(working)
            }
            VStack(alignment: .leading, spacing: 2) {
                if let reference = item.reference {
                    Text(verbatim: reference.kind.objectKind + "/" + reference.name).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: reference.namespace.isEmpty ? studioText("集群级") : reference.namespace)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(verbatim: "#\(item.id) · L\(item.line) · " + (outcomes[item.id]?.title ?? item.action.title))
                    .font(.caption.weight(.medium))
            }
        }
        .padding(.vertical, 3)
    }

    private var footer: some View {
        HStack {
            if writing {
                Button(studioText("停止后续提交")) { stop = true }.disabled(stop)
                    .accessibilityIdentifier("creationStop")
#if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.creationStop) }
#endif
            } else {
                Button(finished ? studioText("关闭") : studioText("取消")) {
                    if protectsDraft { discard = true } else { dismiss() }
                }
                .keyboardShortcut(items.isEmpty || !outcomes.isEmpty ? .cancelAction : nil).disabled(working)
            }
            if working { ProgressView().controlSize(.small) }
            Spacer()
            if items.isEmpty {
                editorButtons
            } else if !writing {
                if outcomes.isEmpty {
                    Button(studioText("返回编辑")) { returnToEditor() }.keyboardShortcut(.cancelAction).disabled(working)
                }
                if finished {
                    if !retryIDs.isEmpty {
                        Button(studioText("重新预检失败项")) { preview(retrying: retryIDs) }
                            .disabled(working || !current).accessibilityIdentifier("creationRetry")
#if DESKTOP_GUI_REGRESSION
                            .background { DesktopGUIRegression.probe(.creationRetry) }
#endif
                    }
                    if let id = selectedID, case .verified(let ref) = outcomes[id] {
                        Button(studioText("定位资源")) {
                            workspace.openCreated(ref, request: request, workbench: workbench,
                                                  created: items.first(where: { $0.id == id })?.action == .create)
                        }
                        .disabled(working || !current || !workspace.showsResource(ref.kind) || !workspace.canNavigate(toNamespace: ref.namespace))
#if DESKTOP_GUI_REGRESSION
                        .background { DesktopGUIRegression.probe(.creationLocate, message: ref.uid) }
#endif
                    }
                } else {
                    if !outcomes.isEmpty || policy != workbench.operationPolicy(for: request.connection) {
                        Button(studioText("重新预检")) { preview(retrying: Set(pending.map(\.id))) }.disabled(working || !current)
                    }
                    Button(studioText("确认提交") + " (\(selected.count))") { submit() }
                        .buttonStyle(.borderedProminent).disabled(!canWrite)
                        .accessibilityIdentifier("creationSubmit")
#if DESKTOP_GUI_REGRESSION
                        .background { DesktopGUIRegression.probe(.creationSubmit, message: canWrite ? "ready" : "blocked") }
#endif
                }
            }
        }
    }

    @ViewBuilder private var editorButtons: some View {
        if let duplicate, source.isEmpty {
            Button(duplicate.kind == .secrets ? studioText("预览") : studioText("生成 YAML")) { generate(from: duplicate) }
                .disabled(working || !current || copyName.isEmpty || copyName == duplicate.name || (duplicate.kind == .secrets && !consent))
                .accessibilityIdentifier("creationGenerate")
        } else if showingForm {
            Button(studioText("生成 YAML")) { generate(from: nil) }
                .disabled(working || !current).accessibilityIdentifier("creationGenerate")
#if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.templateGenerate, message: form.name) }
#endif
        } else {
            Button(studioText("服务端预检")) { preview() }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(working || !current || source.isEmpty)
                .accessibilityIdentifier("creationPreview")
#if DESKTOP_GUI_REGRESSION
                .background { DesktopGUIRegression.probe(.creationPreview) }
#endif
        }
    }
}

private extension DesktopResourceCreationSheet {
    func paste() {
        guard current, !working, source.isEmpty else { return }
        guard let value = NSPasteboard.general.string(forType: .string), !value.isEmpty else {
            problem = studioText("剪贴板没有 YAML 或 JSON 文本。")
            return
        }
        guard value.utf8.count <= ConfigurationYAMLFile.maximumBytes else {
            problem = ConfigurationFailure.yamlTooLarge.localizedDescription
            return
        }
        source = value
        preview()
    }

    func validate() throws {
        guard current, !stop else { throw ResourceMutationFailure.changedScope }
    }

    func generate(from reference: DesktopResourceReference?) {
        guard current, !working else { return }
        working = true
        problem = nil
        Task {
            defer { working = false }
            do {
                if let reference {
                    let secret = reference.kind == .secrets
                    guard !secret || consent else { return }
                    let value = try await ResourceDuplication.yaml(reference, connection: request.connection, name: copyName)
                    try validate()
                    // Never place a copied Secret in a native text view or its undo manager.
                    if secret { try await prepare(value, retrying: nil) }
                    else { copyBaseline = value; source = value }
                } else {
                    let value = try await form.yaml(namespace: scope.name)
                    try validate()
                    generated = value
                    source = value
                    showingForm = false
                }
            } catch { problem = error.localizedDescription }
        }
    }

    func preview(retrying ids: Set<Int>? = nil) {
        guard current, !working, !composing else { return }
        if let ids, ids.isEmpty { return }
        working = true
        stop = false
        problem = nil
        diagnostic = nil
        Task {
            defer { working = false }
            do {
                if let duplicate, duplicate.kind == .secrets {
                    guard consent else { return }
                    let value = try await ResourceDuplication.yaml(duplicate, connection: request.connection, name: copyName)
                    try validate()
                    try await prepare(value, retrying: ids)
                } else {
                    try await prepare(source, retrying: ids)
                }
            } catch {
                diagnostic = error as? YAMLDiagnostic
                problem = error.localizedDescription
            }
        }
    }

    func prepare(_ text: String, retrying ids: Set<Int>?) async throws {
        let proposed = try await ResourceApply.prepare(text, mode: mode, connection: request.connection,
                                                       namespace: scope, retryIDs: ids, validate: validate)
        try validate()
        if let ids {
            guard Set(proposed.map(\.id)) == ids else { throw ResourceMutationFailure.targetChanged }
            // Keep previous successes, uncertain results and skipped rows visible.
            items = items.filter { !ids.contains($0.id) } + proposed
            outcomes = outcomes.filter { !ids.contains($0.key) }
            interrupted.subtract(ids)
        } else {
            items = proposed
        }
        policy = workbench.operationPolicy(for: request.connection)
        selectedID = proposed.first(where: { !$0.ready && $0.issue != nil })?.id ?? proposed.first?.id
        excluded = []
        confirmation = ""
        allowPartial = false
    }

    func returnToEditor() {
        guard !working, outcomes.isEmpty else { return }
        if let item = items.first(where: { $0.id == selectedID }), let issue = item.issue {
            diagnostic = YAMLDiagnostic(message: issue, position: YAMLPosition(line: item.line, column: 1))
        }
        items = []
        policy = nil
        confirmation = ""
        problem = nil
    }

    var retryIDs: Set<Int> {
        Set(items.compactMap { item in
            if case .failed = outcomes[item.id] { return item.id }
            if interrupted.contains(item.id) { return item.id }
            return nil
        })
    }

    func submit() {
        guard canWrite, !composing, let policy else { return }
        let targets = Set(selected.map(\.id))
        let plan = pending
        working = true
        writing = true
        stop = false
        problem = nil
        Task {
            var refresh: MaintenanceTarget?
            for item in plan {
                let result: ResourceApply.Outcome
                if item.action == .blocked {
                    result = .failed(item.issue ?? studioText("预检失败"))
                } else if !targets.contains(item.id) {
                    result = .skipped(item.action == .unchanged ? studioText("无变化") : studioText("已排除"))
                } else if stop {
                    result = .skipped(studioText("已停止"))
                } else {
                    selectedID = item.id
                    do {
                        result = try await ResourceApply.execute(item, in: request.connection) {
                            // A user stop takes effect *between* writes. Allow an in-flight write to finish verification.
                            guard current, policy == workbench.operationPolicy(for: request.connection) else {
                                throw ResourceMutationFailure.changedScope
                            }
                        }
                    } catch {
                        stop = true
                        result = .skipped(error.localizedDescription)
                    }
                }
                switch result {
                case .failed, .unverified:
                    if targets.contains(item.id) { stop = true }
                case .skipped:
                    if targets.contains(item.id) { interrupted.insert(item.id) }
                case .verified: break
                }
                outcomes[item.id] = result
                if let reference = item.reference {
                    let target = MaintenanceTarget(connection: request.connection, resource: reference)
                    if targets.contains(item.id) { refresh = target }
                    workspace.maintenance.record(mode == .create ? studioText("新建资源") : "Apply", target: target,
                                                 detail: result.title, outcome: result.status)
                }
            }
            writing = false
            working = false
            stop = false
            if let refresh { workspace.maintenance.workloadChanged.send(refresh) }
            if items.count == 1, let item = items.first, case .verified(let reference) = outcomes[item.id] {
                workspace.openCreated(reference, request: request, workbench: workbench, created: item.action == .create)
            }
        }
    }
}

private extension ResourceApply.Action {
    var title: String {
        switch self {
        case .create: studioText("新建")
        case .update: studioText("更新")
        case .unchanged: studioText("无变化")
        case .blocked: studioText("预检失败")
        }
    }
}

private extension ResourceApply.Outcome {
    var status: MaintenanceRecord.Outcome {
        switch self {
        case .verified: .succeeded
        case .unverified: .attention
        case .failed: .failed
        case .skipped: .skipped
        }
    }

    var title: String {
        switch self {
        case .verified: studioText("已核实")
        case .unverified: studioText("待核实")
        case .failed, .skipped: status.title
        }
    }

    var message: String? {
        switch self {
        case .verified: nil
        case .failed(let value), .unverified(let value), .skipped(let value): value
        }
    }
}

private struct DesktopResourceCreationDetail: View {
    let item: ResourceApply.Item
    let outcome: ResourceApply.Outcome?
    @State private var section = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let message = outcome?.message ?? item.issue {
                Text(verbatim: message).foregroundStyle(.orange).textSelection(.enabled)
            } else {
                Label(outcome?.title ?? studioText("权限检查与服务端预检通过"), systemImage: "checkmark.circle")
                    .foregroundStyle(.green)
            }
            ForEach(item.warnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
            if !item.after.isEmpty {
                Picker(studioText("预览"), selection: $section) {
                    if item.action == .update {
                        Text(studioText("字段差异")).tag(0)
                        Text(studioText("当前 YAML")).tag(1)
                    }
                    Text(studioText("服务端结果")).tag(2)
                }
                .pickerStyle(.segmented)
                if section == 0 && item.action == .update {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(item.changes) { change in
                                Text(verbatim: change.path).fontWeight(.medium)
                                if let before = change.base { Text(verbatim: "− " + before).foregroundStyle(.red) }
                                if let after = change.local { Text(verbatim: "+ " + after).foregroundStyle(.green) }
                                Divider()
                            }
                        }
                        .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    }
                } else {
                    YAMLCodeView(text: section == 1 ? item.before : item.after)
                }
            }
        }
        .onAppear { section = item.action == .update ? 0 : 2 }
    }
}
