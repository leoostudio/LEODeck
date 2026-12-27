import AppKit
import SwiftUI

struct ConfigurationEditorActivity: Equatable {
    var hasChanges = false
    var busy = false
    var protected: Bool { hasChanges || busy }

    static func edited(_ entries: [ConfigurationEntry], original: [ConfigurationEntry],
                       yaml: String, rendered: String?) -> Bool {
        if let rendered, !yaml.utf8.elementsEqual(rendered.utf8) { return true }
        return !entries.elementsEqual(original) {
            $0.section == $1.section && $0.format == $1.format &&
            $0.key.utf8.elementsEqual($1.key.utf8) && $0.value.utf8.elementsEqual($1.value.utf8)
        }
    }
}

/// Keep the prompt inside the nonactivating menu-bar panel. A separate alert
/// window would make the panel resign key, hiding the draft behind it.
struct ConfigurationDiscardPrompt: View {
    let cancel: () -> Void
    let discard: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.3)
            VStack(spacing: 14) {
                Text(studioText("放弃未保存的修改？")).font(.headline)
                HStack {
                    Button(studioText("放弃修改"), role: .destructive, action: discard)
                        .accessibilityIdentifier("configurationDiscard")
                    Button(studioText("继续编辑"), action: cancel)
                        .keyboardShortcut(.cancelAction)
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("configurationKeepEditing")
                }
            }
            .padding(18)
            .background(.regularMaterial, in: .rect(cornerRadius: 12))
        }
        .accessibilityAddTraits(.isModal)
    }
}

struct KubernetesConfigurationEditor: View {
    @ObservedObject var model: WorkbenchModel
    let resource: KubernetesResource
    let scope: KubernetesLookupScope
    var operation: ConfigurationOperation = .edit
    var imported: ConfigurationYAMLImport?
    var expectedUID: String?
    var startsInYAML = false
    var validateScope: (() -> Bool)?
    let back: () -> Void
    let onCompleted: () -> Void
    var activityChanged: (ConfigurationEditorActivity) -> Void = { _ in }

    @Environment(\.colorScheme) private var scheme
    @State private var document: KubernetesConfiguration?
    @State private var entries: [ConfigurationEntry] = []
    @State private var originalEntries: [ConfigurationEntry] = []
    @State private var importedDraft = false
    @State private var pendingDeparture: Departure?
    @State private var suspended = false
    @State private var checkingScope = false
    @State private var scopeIssue: String?
    @State private var review: ConfigurationReview?
    @State private var deletion: ConfigurationDeletion?
    @State private var impact: ResourceOperationImpact?
    @State private var riskInput = ""

    private var policy: ResourceOperationPolicy { model.operationPolicy(for: scope.connection) }
    private var riskTarget: DesktopResourceReference {
        .init(kind: isSecret ? .secrets : .configmaps, name: resource.name, namespace: scope.namespace, uid: nil)
    }
    private var requiresName: Bool { policy.requiresConfirmation(for: riskTarget, deleting: operation == .delete) }
    private var approved: Bool { !requiresName || riskInput == resource.name }
    private var deletionBlock: String? { policy.deletionBlock(for: riskTarget, impact: impact) }
    private var canDelete: Bool {
        approved && impact != nil && deletionBlock == nil && !saving && !loading && failure == nil && canWrite
    }
    @State private var secretType = "Opaque"
    @State private var revealed: Set<UUID> = []
    @State private var loading = true
    @State private var saving = false
    @State private var needsReload = false
    @State private var pendingMerge: ConfigurationDraftRecovery?
    @State private var choices = YAMLMergeChoices()
    @State private var mergeHistory = ConfigurationMergeHistory()
    @State private var overwriteConfirmed = false
    @State private var hasMerged = false
    @State private var yamlBaseline: String?
    @State private var yamlSession = YAMLEditorSession()
    @State private var failure: String?
    @State private var mode = Mode.form
    @State private var yaml = ""
    @State private var yamlFromForm: String?
    @State private var yamlIssue: YAMLDiagnostic?
    @State private var yamlVisible = false
    @State private var parsingYAML = false

    private enum Departure { case back, reload }

    private enum Mode: CaseIterable, Identifiable {
        case form, yaml

        var id: Self { self }
        var title: String { self == .form ? studioText("键值") : "YAML" }
    }

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }
    private var isSecret: Bool { resource.kind == .secret }
    private var readOnly: Bool { model.isReadOnly(scope.connection) }
    private var scopeMatches: Bool { validateScope?() ?? (scope == model.kubernetesLookupScope) }
    private var lockedScope: Bool { suspended || !scopeMatches }
    private var canWrite: Bool { !readOnly && !lockedScope }
    private var activity: ConfigurationEditorActivity {
        let changed = mergeHistory.firstDraft != nil || pendingMerge != nil || importedDraft || (operation == .create && secretType != "Opaque")
            || ConfigurationEditorActivity.edited(entries, original: originalEntries, yaml: yaml, rendered: yamlFromForm)
        return .init(hasChanges: changed, busy: saving || parsingYAML || checkingScope)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 10)
            Divider().overlay(palette.border)
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 11) {
                        if loading {
                            ProgressView(studioText("正在读取…")).controlSize(.small)
                        }
                        if readOnly {
                            Label(studioText("此 Context 已启用只读模式。"), systemImage: "lock")
                                .foregroundStyle(.secondary)
                        }
                        if let failure {
                            Label(failure, systemImage: "exclamationmark.triangle")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.warning)
                                .accessibilityAddTraits(.updatesFrequently)
                        }

                        if lockedScope {
                            suspendedDraft
                        } else if operation == .delete {
                            deletionContent
                        } else if let pendingMerge {
                            mergeContent(pendingMerge)
                        } else if let document, let review {
                            reviewContent(review, document: document)
                        } else if let document {
                            editContent(document)
                                .disabled(parsingYAML)
                        } else if !loading {
                            primaryAction(studioText("重新读取")) { Task { await load() } }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .id("configuration-content")
                }
                .onChange(of: review != nil) { scroll.scrollTo("configuration-content", anchor: .top) }
                .onChange(of: failure) { _, issue in
                    if issue != nil { scroll.scrollTo("configuration-content", anchor: .top) }
                }
            }
        }
        .onChange(of: review?.id) { riskInput = "" }
        .onChange(of: policy) { riskInput = "" }
        .interactiveDismissDisabled(activity.protected || review != nil)
        .disabled(pendingDeparture != nil)
        .overlay {
            if let pendingDeparture {
                ConfigurationDiscardPrompt(cancel: { self.pendingDeparture = nil }) {
                    self.pendingDeparture = nil
                    leave(pendingDeparture)
                }
            }
        }
        .onChange(of: activity, initial: true) { _, value in activityChanged(value) }
        .onChange(of: scopeMatches) { _, matches in
            guard !matches else { return }
            hideValues()
            pendingDeparture = nil
            suspended = true
            pendingMerge = nil
            scopeIssue = nil
            review = nil
        }
        .task {
            guard document == nil, !activity.hasChanges else { return }
            if let imported {
                document = imported.document
                originalEntries = imported.document.entries
                importedDraft = true
                entries = imported.draft.entries
                secretType = imported.draft.secretType
                review = imported.review
                loading = false
            } else {
                await load()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            hideValues()
        }
    }

    private var suspendedDraft: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(studioText("范围已改变，草稿已锁定。"), systemImage: "lock")
            Text(studioText("返回上方的 Context 和 Namespace，核对资源身份后继续编辑。"))
                .font(.callout).foregroundStyle(.secondary)
            if let scopeIssue { Text(scopeIssue).font(.caption).foregroundStyle(palette.warning) }
            if validateScope == nil || scopeMatches {
                Button(studioText(validateScope == nil ? "返回原范围并核对" : "核对原资源并恢复草稿")) {
                    Task { await resumeDraft() }
                }
                    .disabled(activity.busy || model.lookupScope(for: scope.context, namespace: scope.namespace) != scope)
                    .accessibilityIdentifier("configurationResumeDraft")
                if checkingScope { ProgressView().controlSize(.small) }
            }
        }
    }

    @MainActor private func resumeDraft() async {
        guard !activity.busy, let document,
              model.lookupScope(for: scope.context, namespace: scope.namespace) == scope else { return }
        checkingScope = true
        scopeIssue = nil
        defer { checkingScope = false }
        do {
            guard (validateScope != nil || model.selectDesktopScope(context: scope.context, namespace: scope.namespace)), scopeMatches else {
                throw ConfigurationFailure.environmentChanged
            }
            let fresh = try await model.readConfiguration(resource, in: scope, allowMissing: operation == .create, validate: validateScope)
            guard scopeMatches else { throw ConfigurationFailure.environmentChanged }
            if operation == .create {
                guard fresh == nil else { throw ConfigurationFailure.conflict }
            } else {
                guard let fresh, fresh.metadata.uid == document.metadata.uid else { throw ConfigurationFailure.conflict }
                if fresh.metadata.resourceVersion != document.metadata.resourceVersion {
                    needsReload = true
                    failure = ConfigurationFailure.conflict.errorDescription
                }
            }
            hideValues()
            review = nil
            suspended = false
        } catch {
            scopeIssue = (error as? ConfigurationFailure)?.errorDescription ?? ConfigurationFailure.read.errorDescription
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: navigateBack) {
                Label(review == nil ? (validateScope == nil ? studioText("配置管理") : studioText("取消")) : studioText("返回编辑"), systemImage: "chevron.left")
            }
            .buttonStyle(.plain)
            .disabled(activity.busy)
            .keyboardShortcut(validateScope != nil && pendingDeparture == nil ? .cancelAction : nil)

            Text(headerTitle)
                .font(.system(size: 17, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            targetLabel(studioText("资源名称"), resource.name)
            targetLabel("Context", scope.context.name)
            targetLabel("Namespace", scope.namespace)
            if scope.connection == model.connection(for: scope.context), let authentication = model.awsAuthentication(for: scope.context) {
                Text("AWS Profile · " + authentication.label)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var headerTitle: String {
        switch operation {
        case .create: (review == nil ? studioText("新建 ") : studioText("确认新建 ")) + resource.kind.title
        case .edit: review == nil ? studioText("编辑 ") + resource.kind.title : studioText("确认改动")
        case .delete: studioText("确认删除 ") + resource.kind.title
        }
    }

    private func targetLabel(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(label).font(.system(size: 11)).foregroundStyle(palette.muted)
            Text(verbatim: value)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var deletionContent: some View {
        if let deletion {
            PanelCard {
                VStack(alignment: .leading, spacing: 8) {
                    Label(studioText("删除会移除此资源及其所有键值。"), systemImage: "exclamationmark.triangle")
                        .font(.system(size: 12, weight: .medium))
                    if isSecret {
                        Text(studioText("删除确认只显示资源身份。"))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.muted)
                    }
                }
                .padding(11)
            }
            if let impact { DesktopImpactPreview(impact: impact) }
            if deletion.terminalCommand() != nil { DesktopTerminalRiskWarning() }
            if let deletionBlock { Text(deletionBlock).foregroundStyle(.red) }
            if requiresName, deletionBlock == nil {
                DesktopRiskConfirmation(expected: resource.name, input: $riskInput).disabled(saving || !canWrite)
            }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                if failure != nil || impact?.unknown == true {
                    Button(studioText("重新核对资源")) { Task { await load() } }
                        .buttonStyle(.plain)
                        .disabled(saving)
                }
                Spacer()
                if let command = deletion.terminalCommand() {
                    Button(studioText("复制删除命令")) { model.copy(command) }
                        .disabled(!canDelete || scope != model.kubernetesLookupScope)
                        .accessibilityIdentifier("configurationCopyDeletionCommand")
                }
                primaryAction(studioText("确认删除"), destructive: true) { Task { await delete(deletion) } }
                    .disabled(!canDelete)
#if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.menuApproval, message: canDelete ? "ready" : "blocked") }
#endif
            }
        } else if !loading {
            primaryAction(studioText("重新读取")) { Task { await load() } }
        }
    }

    @ViewBuilder
    private func editContent(_ document: KubernetesConfiguration) -> some View {
        let immutable = operation != .create && document.immutable == true
        let locked = immutable || !canWrite
        if hasMerged && !needsReload {
            let edited = ConfigurationEditorActivity.edited(entries, original: originalEntries, yaml: yaml, rendered: yamlFromForm)
            Label(edited ? studioText("已在最新版本上合并，请重新预览。") : studioText("与集群最新版本一致，无需保存。"),
                  systemImage: "arrow.triangle.merge").font(.caption).foregroundStyle(.secondary)
        }
        if let firstDraft = mergeHistory.firstDraft, !isSecret || (mode == .yaml && yamlVisible) {
            DisclosureGroup(studioText("首次草稿")) {
                YAMLCodeView(text: firstDraft).frame(height: 160)
            }.font(.caption)
            if let lastDraft = mergeHistory.lastDraft {
                DisclosureGroup(studioText("上次合并前的草稿")) {
                    YAMLCodeView(text: lastDraft).frame(height: 160)
                }.font(.caption)
            }
        }
        if immutable {
            Label(studioText("此资源设为 immutable，键值为只读。"), systemImage: "lock")
                .font(.system(size: 11))
                .foregroundStyle(palette.muted)
        }
        PanelTabs(items: Mode.allCases, active: mode, title: \.title, icon: nil, prominent: false) { selection in
            Task { await switchMode(to: selection, document: document) }
        }
        .disabled(parsingYAML)

        HStack {
            if mode == .form {
                addMenu.disabled(locked || parsingYAML)
            } else if isSecret {
                Button {
                    yamlVisible.toggle()
                } label: {
                    Label(yamlVisible ? studioText("隐藏 YAML") : studioText("显示 YAML"), systemImage: yamlVisible ? "eye.slash" : "eye")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.borderless)
                .disabled(parsingYAML)
            }
            Spacer()
            if parsingYAML { ProgressView().controlSize(.small) }
            primaryAction(studioText("预览改动")) { Task { await prepareReview(document) } }
                .disabled(locked || parsingYAML || needsReload)
        }

        if mode == .form {
            keyValueFields(locked: locked)
        } else {
            yamlFields(document, locked: locked)
        }
        if failure != nil || needsReload { reloadDraftButton }
    }

    @ViewBuilder private var reloadDraftButton: some View {
        if needsReload, operation == .edit {
            Button(studioText("重新读取并合并")) { Task { await reloadKeepingDraft() } }
                .disabled(activity.busy || !canWrite)
                .accessibilityIdentifier("configurationReloadKeepingDraft")
        }
        Button(studioText("放弃草稿并重新读取")) { requestDeparture(.reload) }
            .buttonStyle(.borderless)
            .disabled(saving || parsingYAML || loading)
    }

    @ViewBuilder
    private func keyValueFields(locked: Bool) -> some View {
        if operation == .create, isSecret {
            HStack(spacing: 8) {
                Text(studioText("Secret 类型")).font(.system(size: 12))
                TextField(studioText("Secret 类型"), text: $secretType, prompt: Text("Opaque"))
                    .font(.system(size: 11, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
            }
        }
        if entries.isEmpty {
            Text(studioText("没有数据键。")).font(.system(size: 12)).foregroundStyle(palette.muted)
        }
        ForEach($entries) { $entry in
            entryCard($entry, locked: locked)
        }
    }


    @ViewBuilder
    private func yamlFields(_ document: KubernetesConfiguration, locked: Bool) -> some View {
        if isSecret && !yamlVisible {
            PanelCard {
                Label(studioText("Secret YAML 已隐藏"), systemImage: "lock")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.muted)
                    .padding(12)
            }
            if yamlIssue != nil {
                Label(studioText("显示 YAML 以查看校验错误。"), systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(palette.warning)
            }
        } else {
            YAMLCodeEditor(text: Binding(get: { yaml }, set: { source in
                yaml = source
                yamlIssue = nil
            }), editable: canWrite && !locked && !parsingYAML, label: resource.kind.title + " YAML",
            submittedIssue: yamlIssue, baseline: yamlBaseline, session: isSecret ? nil : yamlSession, validate: canWrite && !locked ? { source in
                _ = try await document.parseYAML(source, operation: operation)
            } : nil)
                .padding(6)
                .containerRelativeFrame(.vertical) { height, _ in
                    validateScope == nil ? 190 : max(220, height - 140)
                }
                .background(palette.well, in: RoundedRectangle(cornerRadius: 8))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            Text(isSecret ? studioText("data 使用 Base64，也可在 stringData 中填写文本。") : studioText("支持 data 和 binaryData，资源身份保持与当前编辑目标一致。"))
                .font(.system(size: 11))
                .foregroundStyle(palette.muted)
        }
    }

    private var addMenu: some View {
        Menu {
            Button(studioText("文本值")) { addEntry(section: .data, format: .text) }
            Button(isSecret ? studioText("Base64 值") : studioText("二进制值（Base64）")) {
                addEntry(section: isSecret ? .data : .binaryData, format: .base64)
            }
        } label: {
            Text(studioText("添加键"))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private func entryCard(_ entry: Binding<ConfigurationEntry>, locked: Bool) -> some View {
        let item = entry.wrappedValue
        let visible = !isSecret || revealed.contains(item.id)
        return PanelCard {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
                    TextField(studioText("键名"), text: entry.key)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .disabled(locked)
                    Text(StudioTranslations.lookup(item.format.rawValue))
                        .font(.system(size: 10))
                        .foregroundStyle(palette.muted)
                    if isSecret {
                        configurationRevealButton(visible, key: item.key) { toggle(item.id, in: &revealed) }
                    }
                    if !locked {
                        Button {
                            entries.removeAll { $0.id == item.id }
                            revealed.remove(item.id)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(studioText("移除键 ") + item.key)
                        .help(studioText("把此键标为删除"))
                    }
                }
                if visible {
                    TextEditor(text: entry.value)
                        .font(.system(size: 11, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .autocorrectionDisabled()
                        .padding(4)
                        .frame(height: 62)
                        .background(palette.well, in: RoundedRectangle(cornerRadius: 7))
                        .accessibilityLabel(item.key + studioText(" 的值"))
                        .disabled(locked)
                } else {
                    configurationMask(palette.muted)
                }
            }
            .padding(9)
        }
    }

    private func reviewContent(_ review: ConfigurationReview, document: KubernetesConfiguration) -> some View {
        let needsConfirmation = mergeHistory.touchesRemote(review)
        let blocked = !approved || saving || needsReload || !canWrite || (needsConfirmation && !overwriteConfirmed)
        return VStack(alignment: .leading, spacing: 10) {
            ConfigurationDiffView(document: document, review: review, submitting: saving)
            if requiresName {
                DesktopRiskConfirmation(expected: resource.name, input: $riskInput).disabled(saving || !canWrite)
            }
            if needsConfirmation && !needsReload {
                Toggle(studioText("我已核对并确认覆盖集群改动"), isOn: $overwriteConfirmed)
                    .toggleStyle(.checkbox)
                    .disabled(saving)
                    .accessibilityIdentifier("configurationConfirmOverwrite")
            }
            if needsReload { reloadDraftButton }
            if review.terminalCommand(in: scope) != nil { DesktopTerminalRiskWarning() }
            HStack {
                Button(studioText("继续编辑"), action: navigateBack)
                    .disabled(saving || parsingYAML)
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                if let command = review.terminalCommand(in: scope) {
                    ConfigurationPatchCopyActions(command: command, patchTemplate: review.terminalPatchTemplate,
                                                  identifier: "configurationCopyPatchCommand", copy: model.copy)
                        .disabled(blocked || scope.connection != model.connection(for: scope.context))
                }
                primaryAction(operation == .create ? studioText("确认新建") : studioText("确认保存")) { Task { await save(review) } }
                    .disabled(blocked || failure != nil)
            }
        }
    }

    private func primaryAction(_ title: String, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.filledText)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(destructive ? palette.warning : palette.ink, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(PanelPressStyle())
    }

    private func toggle<Value: Hashable>(_ key: Value, in set: inout Set<Value>) {
        if set.remove(key) == nil { set.insert(key) }
    }

    private func hideValues() {
        revealed.removeAll()
        yamlVisible = false
    }

    private func navigateBack() {
        if review != nil {
            hideValues()
            review = nil
        } else {
            requestDeparture(.back)
        }
    }

    private func requestDeparture(_ departure: Departure) {
        guard !activity.busy else { return }
        if activity.hasChanges { pendingDeparture = departure }
        else { leave(departure) }
    }

    private func leave(_ departure: Departure) {
        hideValues()
        switch departure {
        case .back: back()
        case .reload: Task { await load() }
        }
    }

    private func addEntry(section: ConfigurationSection, format: ConfigurationFormat) {
        entries.insert(ConfigurationEntry(section: section, format: format, key: "", value: ""), at: 0)
    }

    @MainActor private func switchMode(to selection: Mode, document: KubernetesConfiguration) async {
        guard mode != selection, !parsingYAML else { return }
        let source = yaml
        parsingYAML = true
        defer { parsingYAML = false }
        do {
            if selection == .yaml {
                yamlBaseline = try document.yaml(originalEntries, operation: operation, secretType: secretType)
                let formatted = try document.yaml(entries, operation: operation, secretType: secretType)
                if !formatted.utf8.elementsEqual(yamlFromForm?.utf8 ?? "".utf8) {
                    yaml = formatted
                    yamlFromForm = formatted
                }
            } else {
                try await synchronizeYAML(document)
            }
            hideValues()
            failure = nil
            yamlIssue = nil
            mode = selection
        } catch let diagnostic as YAMLDiagnostic {
            if yaml.utf8.elementsEqual(source.utf8) { yamlIssue = diagnostic }
        } catch is CancellationError {
            return
        } catch {
            failure = (error as? LocalizedError)?.errorDescription ?? ConfigurationFailure.invalidYAML.errorDescription
        }
    }

    @MainActor private func synchronizeYAML(_ document: KubernetesConfiguration) async throws {
        let source = yaml
        let draft = try await document.parseYAML(source, operation: operation)
        guard yaml.utf8.elementsEqual(source.utf8) else { throw CancellationError() }
        yamlFromForm = try document.yaml(draft.entries, operation: operation, secretType: draft.secretType)
        entries = draft.entries
        secretType = draft.secretType
    }

    @MainActor private func prepareReview(_ document: KubernetesConfiguration) async {
        guard !parsingYAML, !needsReload, canWrite else { return }
        let source = yaml
        parsingYAML = mode == .yaml
        yamlIssue = nil
        defer { parsingYAML = false }
        do {
            if mode == .yaml { try await synchronizeYAML(document) }
            guard canWrite else { throw ConfigurationFailure.environmentChanged }
            let changes = try document.review(entries, operation: operation, secretType: secretType)
            hideValues()
            overwriteConfirmed = false
            failure = nil
            review = changes
        } catch let diagnostic as YAMLDiagnostic {
            if yaml.utf8.elementsEqual(source.utf8) { yamlIssue = diagnostic }
        } catch is CancellationError {
            return
        } catch {
            failure = (error as? ConfigurationFailure)?.errorDescription ?? ConfigurationFailure.write.errorDescription
        }
    }

    private func mergeContent(_ merge: ConfigurationDraftRecovery) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(studioText("合并配置改动"), systemImage: "arrow.triangle.merge").font(.headline)
            if isSecret {
                Label(studioText("值已隐藏"), systemImage: "lock").font(.caption)
            }
            YAMLMergeChoicesView(engine: merge.engine, choices: $choices, display: merge.display) {
                applyMerge(merge)
            }
            Button(studioText("返回编辑")) { pendingMerge = nil }
        }
    }

    @MainActor private func reloadKeepingDraft() async {
        guard operation == .edit, let document, needsReload, canWrite, !activity.busy else { return }
        parsingYAML = true
        defer { parsingYAML = false }
        hideValues()
        review = nil
        failure = nil
        yamlIssue = nil
        do {
            if mode == .yaml { try await synchronizeYAML(document) }
            guard canWrite else { throw ConfigurationFailure.environmentChanged }
            let draft = try document.yaml(entries, operation: .edit, secretType: secretType)
            let fresh = try await model.loadConfiguration(resource, in: scope, validate: validateScope)
            guard canWrite else { throw ConfigurationFailure.environmentChanged }
            let merge = try ConfigurationDraftRecovery(original: document, entries: entries, latest: fresh)
            mergeHistory.record(merge, draft: mode == .yaml ? yaml : draft)
            choices = YAMLMergeChoices()
            if merge.engine.conflicts.isEmpty { applyMerge(merge) }
            else { pendingMerge = merge }
        } catch let diagnostic as YAMLDiagnostic {
            yamlIssue = diagnostic
        } catch {
            failure = (error as? ConfigurationFailure ?? .read).errorDescription
        }
    }

    private func applyMerge(_ merge: ConfigurationDraftRecovery) {
        guard canWrite, needsReload else { return }
        do {
            let latest = merge.latest
            let merged = try merge.resolve(choices)
            let original = latest.entries
            let baseline = try latest.yaml(original, operation: .edit, secretType: secretType)
            let formatted = try latest.yaml(merged, operation: .edit, secretType: secretType)
            document = latest
            originalEntries = original
            entries = merged
            importedDraft = false
            yamlBaseline = baseline
            yaml = formatted
            yamlFromForm = formatted
            yamlSession = YAMLEditorSession()
            pendingMerge = nil
            needsReload = false
            failure = nil
            yamlIssue = nil
            hideValues()
            hasMerged = true
        } catch {
            failure = (error as? ConfigurationFailure ?? .invalidYAML).errorDescription
        }
    }

    @MainActor private func load() async {
        loading = true
        pendingMerge = nil
        mergeHistory = ConfigurationMergeHistory()
        hasMerged = false
        yamlBaseline = nil
        yamlSession = YAMLEditorSession()
        needsReload = false
        failure = nil
        document = nil
        deletion = nil
        impact = nil
        riskInput = ""
        entries = []
        originalEntries = []
        importedDraft = false
        review = nil
        mode = .form
        yaml = ""
        yamlFromForm = nil
        yamlIssue = nil
        secretType = "Opaque"
        hideValues()
        defer { loading = false }
        do {
            switch operation {
            case .create:
                document = .newDraft(for: resource, in: scope)
            case .edit:
                if validateScope != nil {
                    try await model.verifyConfigurationPatchPermission(resource, in: scope, validate: validateScope)
                }
                let fresh = try await model.loadConfiguration(resource, in: scope, validate: validateScope)
                if let expectedUID, fresh.metadata.uid != expectedUID { throw ConfigurationFailure.conflict }
                document = fresh
                entries = fresh.entries
                originalEntries = entries
                if startsInYAML { await switchMode(to: .yaml, document: fresh) }
            case .delete:
                guard canWrite else { throw ConfigurationFailure.readOnly }
                let target = MaintenanceTarget(connection: scope.connection, resource: riskTarget)
                guard try await WorkloadMaintenance.canAccess("delete", resource: resource.argument, target: target) else {
                    throw ConfigurationFailure.permission
                }
                let prepared = try await model.prepareConfigurationDeletion(resource, in: scope)
                impact = try await ResourceOperationImpact.analyze(target)
                guard canWrite else { throw ConfigurationFailure.environmentChanged }
                deletion = prepared
            }
        } catch is CancellationError {
            return
        } catch {
            failure = (error as? ConfigurationFailure)?.errorDescription ?? ConfigurationFailure.read.errorDescription
        }
    }

    @MainActor private func save(_ review: ConfigurationReview) async {
        guard approved, self.review?.id == review.id, !activity.busy, !needsReload, failure == nil, canWrite,
              !mergeHistory.touchesRemote(review) || overwriteConfirmed else { return }
        saving = true
        defer { saving = false }
        do {
            _ = try await model.saveConfiguration(review, resource: resource, in: scope, validate: validateScope)
            hideValues()
            onCompleted()
        } catch {
            let reason = (error as? ConfigurationFailure) ?? .uncertainWrite
            needsReload = operation == .edit && (reason == .conflict || reason == .uncertainWrite)
            failure = reason.errorDescription
            hideValues()
        }
    }

    @MainActor private func delete(_ deletion: ConfigurationDeletion) async {
        guard canDelete else { return }
        saving = true
        defer { saving = false }
        do {
            try await model.deleteConfiguration(deletion)
            onCompleted()
        } catch {
            failure = (error as? ConfigurationFailure)?.errorDescription ?? ConfigurationFailure.uncertainWrite.errorDescription
        }
    }
}

struct ConfigurationPatchCopyActions: View {
    let command: String
    let patchTemplate: String?
    let identifier: String
    let copy: (String) -> Void

    var body: some View {
        if let patchTemplate {
            Button(studioText("复制补丁 JSON")) { copy(patchTemplate) }
                .help(studioText("用 Base64 值替换 <BASE64>，将 JSON 保存为 secret-patch.json，再运行复制的 kubectl 命令。"))
        }
        Button(studioText("复制修改命令")) { copy(command) }
            .help(studioText(patchTemplate == nil ? "复制命令" : "从保存 secret-patch.json 的目录运行命令。"))
            .accessibilityIdentifier(identifier)
    }
}

struct ConfigurationDiffView: View {
    let document: KubernetesConfiguration
    let review: ConfigurationReview
    let submitting: Bool
    var masksAllSecretValues = false

    @Environment(\.colorScheme) private var scheme
    @State private var revealedChanges: Set<String> = []

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            DesktopLocalGuide(label: studioText("预览受影响键"), lines: [
                studioText("先核对目标和同名键的覆盖或删除。这里只列出字段名。")
            ] + review.changes.map(\.id))
            if let type = review.secretType {
                Text(studioText("Secret 类型 · ") + type)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.muted)
            }
            Text(review.changes.isEmpty ? studioText("将创建一个空资源。") : studioText("\(review.changes.count) 项改动"))
                .font(.system(size: 11))
                .foregroundStyle(palette.muted)
            ForEach(review.changes) { change in
                PanelCard {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack {
                            Text(change.key)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            Spacer()
                            Text(document.isSecret && masksAllSecretValues && change.operation == .update
                                 ? studioText("替换") : StudioTranslations.lookup(change.operation.rawValue))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(change.operation == .remove ? palette.warning
                                    : change.operation == .update ? palette.reference : palette.positive)
                            if document.isSecret && !masksAllSecretValues {
                                configurationRevealButton(revealedChanges.contains(change.id), key: change.key) {
                                    if revealedChanges.remove(change.id) == nil { revealedChanges.insert(change.id) }
                                }
                            }
                        }
                        if document.isSecret && masksAllSecretValues {
                            Label(studioText("值已隐藏"), systemImage: "lock")
                                .font(.caption).foregroundStyle(palette.configuration)
                        } else {
                            if let old = change.old { diffValue(studioText("原值"), value: old, change: change, document: document) }
                            if let new = change.new { diffValue(studioText("新值"), value: new, change: change, document: document) }
                        }
                    }
                    .padding(9)
                }
            }
        }
        .onChange(of: submitting) { revealedChanges.removeAll() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            revealedChanges.removeAll()
        }
        .disabled(submitting)
    }

    private func diffValue(_ label: String, value: String, change: ConfigurationChange,
                           document: KubernetesConfiguration) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: 10)).foregroundStyle(palette.muted)
            if !document.isSecret || revealedChanges.contains(change.id) {
                let display = document.display(value, section: change.section)
                Text(display.value.isEmpty ? studioText("（空值）") : display.value)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.well, in: RoundedRectangle(cornerRadius: 6))
                if display.format == .base64 {
                    Text("Base64").font(.system(size: 10)).foregroundStyle(palette.muted)
                }
            } else {
                configurationMask(palette.muted)
            }
        }
    }

}

private func configurationMask(_ color: Color) -> some View {
    Text("••••••••")
        .font(.system(size: 12, design: .monospaced))
        .foregroundStyle(color)
        .accessibilityLabel(studioText("值已隐藏"))
        .padding(.vertical, 3)
}

private func configurationRevealButton(_ visible: Bool, key: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Image(systemName: visible ? "eye.slash" : "eye")
    }
    .buttonStyle(.borderless)
    .accessibilityLabel((visible ? studioText("隐藏 ") : studioText("显示 ")) + key + studioText(" 的值"))
    .help(visible ? studioText("隐藏值") : studioText("显示值"))
}
