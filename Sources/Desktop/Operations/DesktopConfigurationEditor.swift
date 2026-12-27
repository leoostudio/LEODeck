import AppKit
import SwiftUI

struct DesktopConfigurationAppearance {
    let palette: WorkbenchPalette
    let namespace: DesktopScopeAppearance
    let isSecret: Bool

    var kindColor: Color { isSecret ? palette.configuration : palette.reference }
    var namespaceColor: Color { namespace.color?.foreground ?? kindColor }
    var headerFill: LinearGradient {
        LinearGradient(colors: [namespaceColor.opacity(0.14), kindColor.opacity(0.035)],
                       startPoint: .leading, endPoint: .trailing)
    }
}

struct DesktopConfigurationValuePreview: View {
    let entry: ConfigurationEntry
    var wraps = true

    var body: some View {
        Group {
            if entry.value.isEmpty {
                Text(studioText("空值")).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            } else if entry.format == .text && entry.configurationKey.syntax == .yaml {
                YAMLDocumentView(text: entry.value, wraps: wraps)
            } else {
                ConsoleTextView(text: entry.value, search: "", wraps: wraps)
            }
        }
        .id(entry.id)
        .background(Color(nsColor: .textBackgroundColor))
        .accessibilityIdentifier("desktopConfigurationKeyValue")
    }
}

struct DesktopConfigurationValueSheet: View {
    @ObservedObject var model: WorkbenchModel
    let edit: DesktopConfigurationEdit
    let entry: ConfigurationEntry
    let isCurrent: () -> Bool
    let onClose: () -> Void
    let onSaved: (DesktopResourceReference, ConfigurationKey) -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var editing = false

    private var appearance: DesktopConfigurationAppearance {
        .init(palette: .init(scheme: scheme),
              namespace: model.preferences.namespaceAppearance(for: edit.reference?.namespace, in: edit.connection.environmentScope),
              isSecret: false)
    }

    var body: some View {
        Group {
            if editing {
                DesktopConfigurationEditor(model: model, edit: edit, namespaceChoices: [], isCurrent: isCurrent,
                                           onCancel: { editing = false }, onSaved: { reference, key, _ in
                    if let key { onSaved(reference, key) }
                })
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(entry.key, systemImage: "doc.text")
                            .font(.system(.headline, design: .monospaced)).foregroundStyle(appearance.kindColor)
                            .textSelection(.enabled)
                        HStack(spacing: 8) {
                            Text(edit.connection.context.name)
                            if let reference = edit.reference {
                                DesktopScopeLabel(title: reference.namespace, appearance: appearance.namespace, defaultIcon: .folder)
                                Text(reference.name)
                            }
                            Text(entry.configurationKey.syntax.title)
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                    .background(appearance.headerFill)
                    Divider()
                    DesktopConfigurationValuePreview(entry: entry).padding(16)
                        .frame(maxHeight: .infinity, alignment: .topLeading)
                    Divider()
                    HStack {
                        Button(studioText("完成"), action: onClose).keyboardShortcut(.cancelAction)
                        Spacer()
                        Button(studioText("编辑")) { editing = true }
                            .buttonStyle(.borderedProminent)
                            .disabled(!isCurrent())
                            .accessibilityIdentifier("desktopConfigurationDocumentEdit")
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                }
            }
        }
        .tint(appearance.kindColor)
        .modifier(YAMLSheetLayout(minimum: .init(width: 560, height: 455), preferred: .init(width: 830, height: 640)))
        .accessibilityIdentifier("desktopConfigurationDocumentSheet")
    }
}

/// Each quick edit targets one existing key. Once its server value has
/// changed, every new review must obtain its own overwrite approval.
struct ConfigurationKeyOverwrite {
    private var lastValue: String?
    private(set) var changed = false
    var approved = false
    var blocked: Bool { changed && !approved }

    mutating func observe(_ value: String) {
        if let lastValue, !lastValue.utf8.elementsEqual(value.utf8) { changed = true }
        lastValue = value
        approved = false
    }
}

struct DesktopConfigurationEditor: View {
    @Environment(\.desktopGuidanceEnabled) private var guidance
    @ObservedObject var model: WorkbenchModel
    let edit: DesktopConfigurationEdit
    let namespaceChoices: [String]
    let isCurrent: () -> Bool
    var usage: [String] = []
    let onCancel: () -> Void
    let onSaved: (DesktopResourceReference, ConfigurationKey?, Bool) -> Void
    var draftChanged: (Bool) -> Void = { _ in }

    @Environment(\.colorScheme) private var scheme
    @State private var document: KubernetesConfiguration?
    @State private var staged: Staged?
    @State private var riskInput = ""
    private var policy: ResourceOperationPolicy { model.operationPolicy(for: edit.connection) }
    private var requiresName: Bool {
        guard let staged, let kind = edit.kind else { return false }
        return policy.requiresConfirmation(for: .init(kind: kind, name: staged.resource.name,
                                                       namespace: staged.scope.namespace, uid: nil))
    }
    private var approved: Bool { !requiresName || riskInput == staged?.resource.name }
    @State private var name = ""
    @State private var namespace = ""
    @State private var secretType = SecretType.opaque
    @State private var entries: [ConfigurationEntry] = [.init(section: .data, format: .text, key: "", value: "")]
    @State private var keyName = ""
    @State private var value = ""
    @State private var originalValue = ""
    @State private var confirmingDiscard = false
    @State private var format = ConfigurationFormat.text
    @State private var showValue = false
    @State private var writeEmpty = false
    @State private var certificate: Material?
    @State private var privateKey: Material?
    @State private var filePicker: NSOpenPanel?
    @State private var busy = false
    @State private var failure: ConfigurationFailure?
    @State private var failedWrite = false
    @State private var overwrite = ConfigurationKeyOverwrite()
    @State private var yamlSession = YAMLEditorSession()
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case key, value, name
        case creationKey(UUID)
    }
    private enum TLSField { case certificate, privateKey }
    private enum SecretType { case opaque, tls }
    private struct Material {
        let name: String
        let bytes: Data
    }

    private struct Staged {
        let document: KubernetesConfiguration
        let scope: KubernetesLookupScope
        let resource: KubernetesResource
        let review: ConfigurationReview
        let key: ConfigurationKey?
    }

    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var creating: Bool { edit.creationKind != nil }
    private var isSecret: Bool { edit.kind == .secrets }
    private var creatingTLS: Bool { creating && isSecret && secretType == .tls }
    private var appearance: DesktopConfigurationAppearance {
        let name = edit.reference?.namespace ?? namespace.trimmed
        return .init(palette: palette,
                     namespace: model.preferences.namespaceAppearance(for: name.isEmpty ? nil : name,
                                                                       in: edit.connection.environmentScope),
                     isSecret: isSecret)
    }
    private var existingKey: ConfigurationKey? {
        if case .changeKey(let key) = edit.action { return key }
        return nil
    }
    private var removedKey: ConfigurationKey? {
        if case .removeKey(let key) = edit.action { return key }
        return nil
    }
    private var hasDraft: Bool {
        if creating {
            return !name.isEmpty || secretType != .opaque || certificate != nil || privateKey != nil
                || entries.count != 1 || entries.contains { !$0.key.isEmpty || !$0.value.isEmpty }
        }
        return !keyName.isEmpty || writeEmpty || !value.utf8.elementsEqual(originalValue.utf8)
    }
    private var canWrite: Bool {
        isCurrent() && model.connection(for: edit.connection.context) == edit.connection && !model.isReadOnly(edit.connection)
    }
    private var canReview: Bool {
        guard !busy, canWrite else { return false }
        if creating {
            return KubernetesConfiguration.validObjectName(name.trimmed)
                && DesktopWorkspace.validNamespace(namespace.trimmed) && edit.workspaceNamespace.contains(namespace.trimmed)
                && (!creatingTLS || (certificate != nil && privateKey != nil))
        }
        return document != nil && document?.immutable != true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(16).background(appearance.headerFill)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !canWrite, hasDraft {
                        Label(studioText("范围已改变，草稿已锁定。"), systemImage: "lock")
                            .foregroundStyle(palette.warning)
                    }
                    if let failure {
                        Label(failure.localizedDescription, systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(palette.warning)
                            .accessibilityIdentifier("desktopConfigurationQuickError")
                    }
                    if let staged, staged.review.terminalCommand(in: staged.scope) != nil {
                        DesktopTerminalRiskWarning()
                    }
                    if let staged, requiresName {
                        DesktopRiskConfirmation(expected: staged.resource.name, input: $riskInput).disabled(busy || !canWrite)
                    }
                    if staged != nil, overwrite.changed, !failedWrite {
                        Label(studioText("此键的集群值已更改。"), systemImage: "exclamationmark.triangle")
                            .foregroundStyle(palette.warning)
                        Toggle(studioText("我已核对并确认覆盖集群改动"), isOn: $overwrite.approved)
                            .toggleStyle(.checkbox).disabled(busy || !canWrite)
                            .accessibilityIdentifier("desktopConfigurationConfirmOverwrite")
                    }
                    if let staged, let removedKey {
                        Label(studioText("将删除此键。"), systemImage: "exclamationmark.triangle")
                            .foregroundStyle(palette.warning)
                            .accessibilityIdentifier("desktopConfigurationRemoveKeyReview")
                        LabeledContent(studioText("键名"), value: removedKey.section.rawValue + " / " + removedKey.name)
                        LabeledContent(studioText("资源版本"), value: staged.document.metadata.resourceVersion)
                    } else if staged != nil, isSecret, let existingKey {
                        secretReplacementReview(existingKey)
                    } else if let staged {
                        ConfigurationDiffView(document: staged.document, review: staged.review,
                                              submitting: busy, masksAllSecretValues: true)
                    } else if creating {
                        creationFields
                    } else if let document {
                        if document.immutable == true {
                            Label(ConfigurationFailure.immutable.localizedDescription, systemImage: "lock")
                                .font(.callout).foregroundStyle(.secondary)
                        } else {
                            keyFields
                        }
                    } else if busy {
                        ProgressView(studioText("正在读取…")).controlSize(.small)
                    } else {
                        Button(studioText("重新读取")) { Task { await load(keepingInput: failedWrite) } }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            Divider()
            footer.padding(.horizontal, 16).padding(.vertical, 10)
        }
        .tint(appearance.kindColor)
        .task {
            if creating {
                namespace = edit.workspaceNamespace.name ?? ""
                focusedField = .name
            } else {
                await load()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in showValue = false }
        .interactiveDismissDisabled(busy || filePicker != nil || hasDraft)
        .onChange(of: staged?.review.id) { riskInput = "" }
        .onChange(of: policy) { riskInput = "" }
        .onChange(of: hasDraft, initial: true) { _, active in draftChanged(active) }
        .alert(studioText("放弃未保存的修改？"), isPresented: $confirmingDiscard) {
            Button(studioText("继续编辑"), role: .cancel) {}
            Button(studioText("放弃修改"), role: .destructive, action: onCancel)
        }
    }

    private var header: some View {
        let title = if let kind = edit.creationKind?.configurationKind {
                (staged == nil ? studioText("新建 ") : studioText("确认新建 "))
                    + (creatingTLS ? "TLS Secret" : kind.title)
            }
            else if removedKey != nil { studioText("删除键") }
            else if staged != nil { studioText("确认改动") }
            else if existingKey == nil { studioText("添加配置项") }
            else { studioText(isSecret ? "替换 Secret 值" : "修改配置项") }
        let scope = [edit.connection.context.name, edit.reference?.namespace ?? namespace.trimmed,
                     edit.reference?.name ?? name.trimmed].filter { !$0.isEmpty }.joined(separator: " / ")
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Label(title, systemImage: isSecret ? "lock.fill" : "list.bullet.rectangle")
                    .font(.headline).foregroundStyle(appearance.kindColor)
                Spacer()
                if guidance {
                    DesktopLocalGuide(label: studioText("核对引用变化"), lines: [
                        document?.immutable == true ? ConfigurationFailure.immutable.localizedDescription
                            : failure != nil ? studioText("核对当前版本及写入结果，保留草稿后再处理冲突。")
                            : removedKey != nil ? studioText("删除前检查环境变量、挂载与必需键，确认使用方已迁移。")
                            : writeEmpty ? studioText("键存在但值为空，请检查使用方是否允许空值。")
                            : studioText("核对必需键是否存在，再区分空值、覆盖和删除。配置内容留在本机。"),
                        isSecret ? studioText("仅在本机核对类型与必需键。键名、密文和明文均不发送。")
                            : studioText("环境变量需在新实例中验证。卷挂载需另查更新方式和应用重载行为。")
                    ] + (isCurrent() ? usage : []))
                }
            }
                .accessibilityAddTraits(.isHeader)
            Label(scope, systemImage: "square.stack.3d.up")
                .font(.caption).foregroundStyle(appearance.namespaceColor).textSelection(.enabled)
            if let existingKey { Text(existingKey.name).font(.system(.callout, design: .monospaced)).textSelection(.enabled) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var keyFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            if existingKey == nil {
                TextField(studioText("键名"), text: $keyName)
                    .textFieldStyle(.roundedBorder).focused($focusedField, equals: .key)
                    .accessibilityIdentifier("desktopConfigurationQuickKey")
            }
            if isSecret || existingKey == nil {
                Picker(studioText("输入格式"), selection: $format) {
                    Text(studioText(isSecret ? "文本" : "文本 · data")).tag(ConfigurationFormat.text)
                    Text(isSecret ? "Base64" : "Base64 · binaryData").tag(ConfigurationFormat.base64)
                }
                .accessibilityIdentifier("desktopConfigurationQuickFormat")
            }
            if isSecret { secretValueField }
            else if existingKey?.syntax == .yaml {
                YAMLCodeEditor(text: $value, editable: !busy && canWrite, label: studioText("新值"),
                               baseline: originalValue, session: yamlSession)
                    .containerRelativeFrame(.vertical) { height, _ in max(220, height - 32) }
                    .accessibilityIdentifier("desktopConfigurationQuickValue")
            } else {
                Text(studioText(existingKey == nil ? "值" : "新值")).font(.caption)
                TextEditor(text: $value)
                    .font(.system(.callout, design: .monospaced)).autocorrectionDisabled()
                    .frame(minHeight: 100).focused($focusedField, equals: .value)
                    .accessibilityLabel(studioText("值")).accessibilityIdentifier("desktopConfigurationQuickValue")
            }
        }
        .disabled(busy || !canWrite)
    }

    private var secretValueField: some View {
        VStack(alignment: .leading, spacing: 8) {
            if existingKey != nil {
                Label(studioText("当前值已隐藏。直接输入新值即可替换。"), systemImage: "lock")
                    .font(.caption).foregroundStyle(palette.configuration)
            }
            HStack {
                Group {
                    if showValue { TextField(studioText("新值"), text: $value).autocorrectionDisabled() }
                    else { SecureField(studioText("新值"), text: $value) }
                }
                .textFieldStyle(.roundedBorder).font(.system(.callout, design: .monospaced))
                .focused($focusedField, equals: .value)
                .accessibilityIdentifier("desktopConfigurationQuickValue")
                Button {
                    showValue.toggle()
                } label: {
                    Label(studioText(showValue ? "隐藏新值" : "查看新值"), systemImage: showValue ? "eye.slash" : "eye")
                }
                .accessibilityIdentifier("desktopConfigurationQuickReveal")
            }
            if value.isEmpty { Toggle(studioText("保存为空值"), isOn: $writeEmpty).font(.caption) }
        }
    }

    private func secretReplacementReview(_ key: ConfigurationKey) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(studioText("替换") + " " + key.name, systemImage: "lock.shield")
                .font(.callout.weight(.medium))
                .foregroundStyle(palette.warning)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(9)
                .background(palette.warning.opacity(0.11), in: .rect(cornerRadius: 7))
            HStack(spacing: 8) {
                maskedSecretValue(studioText("原值"))
                maskedSecretValue(studioText("新值"))
            }
        }
        .accessibilityIdentifier("desktopSecretReplacementReview")
    }

    private func maskedSecretValue(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Label(studioText("值已隐藏"), systemImage: "lock")
                .font(.caption.weight(.medium)).foregroundStyle(appearance.kindColor)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(9)
        .background(palette.well, in: .rect(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(palette.border))
    }

    private var creationFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isSecret {
                Picker(studioText("Secret 类型"), selection: $secretType) {
                    Text("Opaque").tag(SecretType.opaque)
                    Text("TLS").tag(SecretType.tls)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("desktopConfigurationCreateSecretType")
            }
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(studioText("资源名称")).font(.caption)
                    TextField(studioText("资源名称"), text: $name)
                        .textFieldStyle(.roundedBorder).focused($focusedField, equals: .name)
                        .accessibilityIdentifier(creatingTLS ? "desktopTLSSecretName" : "desktopConfigurationCreateName")
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(studioText("命名空间")).font(.caption)
                    if let fixed = edit.workspaceNamespace.name {
                        Text(fixed).font(.callout.monospaced()).padding(.vertical, 2)
                    } else {
                        Picker(studioText("命名空间"), selection: $namespace) {
                            Text(studioText("选择命名空间")).tag("")
                            ForEach(namespaceChoices, id: \.self) { item in Text(item).tag(item) }
                        }
                        .labelsHidden()
                        .accessibilityIdentifier(creatingTLS ? "desktopTLSSecretNamespace" : "desktopConfigurationCreateNamespace")
                    }
                }
                .frame(minWidth: 145, alignment: .leading)
            }
            if !name.trimmed.isEmpty && !KubernetesConfiguration.validObjectName(name.trimmed) {
                Text(ConfigurationFailure.invalidName.localizedDescription).font(.caption).foregroundStyle(palette.warning)
            }
            if creatingTLS {
                fileRow(.certificate, title: studioText("证书") + " · tls.crt", material: certificate, icon: "checkmark.seal")
                fileRow(.privateKey, title: studioText("私钥") + " · tls.key", material: privateKey, icon: "key")
                Text(studioText("选择 PEM 证书和对应的未加密私钥。")).font(.caption).foregroundStyle(.secondary)
            } else {
                creationEntryFields
            }
        }
        .disabled(busy || !canWrite)
    }

    private var creationEntryFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(studioText("配置项")).font(.subheadline.weight(.medium))
                Spacer()
                Button {
                    let entry = ConfigurationEntry(section: .data, format: .text, key: "", value: "")
                    entries.append(entry)
                    focusedField = .creationKey(entry.id)
                } label: { Label(studioText("添加键"), systemImage: "plus") }
                .accessibilityIdentifier("desktopConfigurationCreateAddKey")
            }
            ForEach($entries) { $entry in
                let id = entry.id
                HStack(alignment: .top, spacing: 8) {
                    TextField(studioText("键名"), text: $entry.key)
                        .textFieldStyle(.roundedBorder).frame(minWidth: 95, idealWidth: 145)
                        .focused($focusedField, equals: .creationKey(id))
                        .accessibilityIdentifier("desktopConfigurationCreateKey")
                    if isSecret {
                        SecureField(studioText("值"), text: $entry.value).textFieldStyle(.roundedBorder)
                            .accessibilityIdentifier("desktopConfigurationCreateValue")
                    } else {
                        TextEditor(text: $entry.value)
                            .font(.system(.callout, design: .monospaced)).autocorrectionDisabled()
                            .frame(minHeight: 52, maxHeight: 88)
                            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(palette.border))
                            .accessibilityLabel(studioText("值")).accessibilityIdentifier("desktopConfigurationCreateValue")
                    }
                    Button {
                        entries.removeAll { $0.id == id }
                    } label: { Image(systemName: "minus.circle") }
                    .help(studioText("移除配置项")).accessibilityLabel(studioText("移除配置项"))
                }
            }
        }
    }

    private func fileRow(_ field: TLSField, title: String, material: Material?, icon: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Label(title, systemImage: icon)
                if let material {
                    Text(material.name).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
            Button(studioText(material == nil ? "选择文件…" : "更换文件…")) {
                chooseFile(field)
            }
            .accessibilityIdentifier(field == .certificate ? "desktopTLSSecretCertificate" : "desktopTLSSecretPrivateKey")
        }
    }

    private var footer: some View {
        HStack {
            Button(studioText(staged == nil || removedKey != nil ? "取消" : "返回编辑")) {
                showValue = false
                if staged == nil || removedKey != nil {
                    if hasDraft { confirmingDiscard = true }
                    else { onCancel() }
                } else {
                    staged = nil
                    if failedWrite && !creating { document = nil }
                    else { failure = nil }
                }
            }
            .keyboardShortcut(.cancelAction)
            .disabled(busy)
            Spacer()
            if busy { ProgressView().controlSize(.small) }
            if let staged {
                if failedWrite && removedKey != nil {
                    Button(studioText("重新读取并核对")) { Task { await load() } }
                        .disabled(busy || !canWrite)
                } else if failedWrite && !creating {
                    Button(studioText("重新读取并保留输入")) { Task { await load(keepingInput: true) } }
                        .disabled(busy || !canWrite)
                }
                if let command = staged.review.terminalCommand(in: staged.scope) {
                    ConfigurationPatchCopyActions(command: command, patchTemplate: staged.review.terminalPatchTemplate,
                                                  identifier: "desktopConfigurationCopyPatchCommand", copy: model.copy)
                        .disabled(!approved || busy || !canWrite || failedWrite || overwrite.blocked)
                }
                Button(studioText(removedKey != nil ? "确认删除" : creating ? "确认新建" : "确认保存"),
                       role: removedKey == nil ? nil : .destructive) { Task { await save(staged) } }
                    .buttonStyle(.borderedProminent).disabled(!approved || busy || !canWrite || failedWrite || overwrite.blocked)
                    .accessibilityIdentifier("desktopConfigurationQuickSave")
            } else if removedKey == nil {
                Button(studioText(creating ? "预览创建" : "预览改动")) { Task { await prepareReview() } }
                    .buttonStyle(.borderedProminent).disabled(!canReview)
                    .accessibilityIdentifier("desktopConfigurationQuickPreview")
            }
        }
    }

    private func scope(for namespace: String) throws -> KubernetesLookupScope {
        guard canWrite, DesktopWorkspace.validNamespace(namespace), edit.workspaceNamespace.contains(namespace),
              let scope = model.lookupScope(for: edit.connection.context, namespace: namespace),
              scope.connection == edit.connection else { throw ConfigurationFailure.environmentChanged }
        return scope
    }

    private func load(keepingInput: Bool = false) async {
        guard let ref = edit.reference, let kind = ref.kind.configurationKind, !busy else { return }
        busy = true
        failure = nil
        if removedKey != nil { staged = nil }
        defer { busy = false }
        do {
            let scope = try scope(for: ref.namespace)
            let resource = KubernetesResource(kind: kind, name: ref.name)
            try await model.verifyConfigurationPatchPermission(resource, in: scope, validate: isCurrent)
            let fresh = try await model.loadConfiguration(resource, in: scope, validate: isCurrent)
            guard fresh.metadata.uid == ref.uid else { throw ConfigurationFailure.conflict }
            if let existingKey = existingKey ?? removedKey {
                let old = existingKey.section == .data ? fresh.data?[existingKey.name] : fresh.binaryData?[existingKey.name]
                guard let old else { throw ConfigurationFailure.conflict }
                overwrite.observe(old)
                if let removedKey {
                    let review = try fresh.reviewRemoving(removedKey)
                    staged = .init(document: fresh, scope: scope, resource: resource, review: review, key: nil)
                    failedWrite = false
                    return
                }
                if !isSecret { originalValue = old }
                if !keepingInput && !isSecret {
                    value = old
                    format = existingKey.section == .data ? .text : .base64
                }
            }
            document = fresh
            staged = nil
            failedWrite = false
            focusedField = existingKey == nil ? .key : .value
        } catch is CancellationError {
            return
        } catch {
            failure = (error as? ConfigurationFailure) ?? .read
        }
    }

    private func prepareReview() async {
        guard canReview else { return }
        busy = true
        showValue = false
        failure = nil
        overwrite.approved = false
        failedWrite = false
        defer { busy = false }
        do {
            if let kind = edit.creationKind?.configurationKind {
                let scope = try scope(for: namespace.trimmed)
                let resource = KubernetesResource(kind: kind, name: name.trimmed)
                let draftEntries: [ConfigurationEntry]
                if creatingTLS {
                    guard let certificate, let privateKey else { return }
                    try await ConfigurationTLSMaterial.validate(certificate: certificate.bytes, key: privateKey.bytes)
                    guard canWrite else { throw ConfigurationFailure.environmentChanged }
                    draftEntries = [(ConfigurationTLSMaterial.certificate, certificate), (ConfigurationTLSMaterial.privateKey, privateKey)]
                        .map { key, file in
                            ConfigurationEntry(section: key.section, format: .base64, key: key.name, value: file.bytes.base64EncodedString())
                        }
                } else {
                    draftEntries = entries.filter { !$0.key.isEmpty || !$0.value.isEmpty }
                }
                let draft = KubernetesConfiguration.newDraft(for: resource, in: scope)
                let review = try draft.review(draftEntries, operation: .create,
                                              secretType: creatingTLS ? ConfigurationTLSMaterial.type : "Opaque")
                staged = .init(document: draft, scope: scope, resource: resource,
                               review: isSecret ? review.hidingSecretValues() : review, key: draftEntries.first?.configurationKey)
            } else if let document, let ref = edit.reference, let kind = ref.kind.configurationKind {
                guard !isSecret || !value.isEmpty || writeEmpty else {
                    focusedField = .value
                    failure = .missingSecretValue
                    return
                }
                let scope = try scope(for: ref.namespace)
                let section = existingKey?.section ?? (isSecret || format == .text ? .data : .binaryData)
                let entry = ConfigurationEntry(section: section, format: format, key: existingKey?.name ?? keyName, value: value)
                let review = try document.reviewEntry(entry, replacing: existingKey)
                let resource = KubernetesResource(kind: kind, name: ref.name)
                staged = .init(document: document, scope: scope, resource: resource, review: review, key: entry.configurationKey)
            }
        } catch is CancellationError {
            return
        } catch {
            failure = (error as? ConfigurationFailure) ?? .read
        }
    }

    private func save(_ staged: Staged) async {
        guard approved, self.staged?.review.id == staged.review.id, !busy, !failedWrite, !overwrite.blocked,
              canWrite, let kind = edit.kind else { return }
        busy = true
        defer { busy = false }
        do {
            let saved = try await model.saveConfiguration(staged.review, resource: staged.resource, in: staged.scope, validate: isCurrent)
            let ref = DesktopResourceReference(kind: kind, name: saved.metadata.name,
                                               namespace: saved.metadata.namespace, uid: saved.metadata.uid)
            onSaved(ref, staged.key, creatingTLS)
        } catch {
            failedWrite = true
            failure = (error as? ConfigurationFailure) ?? .uncertainWrite
        }
    }

    private func chooseFile(_ field: TLSField) {
        guard filePicker == nil, !busy, canWrite else { return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.title = studioText(field == .certificate ? "选择证书" : "选择私钥")
        filePicker = picker
        let completion: (NSApplication.ModalResponse) -> Void = { [weak picker] response in
            let url = picker?.url
            filePicker = nil
            if response == .OK, let url { importFile(url, field: field) }
        }
        if let window = NSApp.keyWindow {
            picker.beginSheetModal(for: window, completionHandler: completion)
        } else {
            picker.begin(completionHandler: completion)
        }
    }

    private func importFile(_ url: URL, field: TLSField) {
        guard !busy, canWrite else { return }
        if field == .certificate { certificate = nil } else { privateKey = nil }
        busy = true
        failure = nil
        Task {
            defer { busy = false }
            do {
                let material = try await Task.detached {
                    let accessing = url.startAccessingSecurityScopedResource()
                    defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                    guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                        throw ConfigurationFailure.invalidTLSFile
                    }
                    let file = try FileHandle(forReadingFrom: url)
                    defer { try? file.close() }
                    let limit = ConfigurationTLSMaterial.maximumFileSize
                    guard let bytes = try file.read(upToCount: limit + 1), !bytes.isEmpty, bytes.count <= limit else {
                        throw ConfigurationFailure.invalidTLSFile
                    }
                    return Material(name: url.lastPathComponent, bytes: bytes)
                }.value
                guard canWrite else { return }
                if field == .certificate { certificate = material } else { privateKey = material }
            } catch {
                failure = .invalidTLSFile
            }
        }
    }
}
