import AppKit
import SwiftUI

struct DesktopConfigurationEditor: View {
    @ObservedObject var model: WorkbenchModel
    let edit: DesktopConfigurationEdit
    let namespaceChoices: [String]
    let isCurrent: () -> Bool
    let onCancel: () -> Void
    let onSaved: (DesktopResourceReference, ConfigurationKey) -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var document: KubernetesConfiguration?
    @State private var staged: Staged?
    @State private var name = ""
    @State private var namespace = ""
    @State private var keyName = ""
    @State private var value = ""
    @State private var format = ConfigurationFormat.text
    @State private var showValue = false
    @State private var writeEmpty = false
    @State private var certificate: Material?
    @State private var privateKey: Material?
    @State private var filePicker: NSOpenPanel?
    @State private var busy = false
    @State private var failure: ConfigurationFailure?
    @State private var failedWrite = false
    @FocusState private var focusedField: Field?

    private enum Field: Hashable { case key, value, name }
    private enum TLSField { case certificate, privateKey }
    private struct Material {
        let name: String
        let bytes: Data
    }

    private struct Staged {
        let document: KubernetesConfiguration
        let scope: KubernetesLookupScope
        let resource: KubernetesResource
        let review: ConfigurationReview
        let key: ConfigurationKey
    }

    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var creating: Bool { edit.reference == nil }
    private var isSecret: Bool { creating || edit.reference?.kind == .secrets }
    private var existingKey: ConfigurationKey? {
        if case .changeKey(let key) = edit.action { return key }
        return nil
    }
    private var canWrite: Bool { isCurrent() && !model.isReadOnly(edit.connection) }
    private var canReview: Bool {
        guard !busy, canWrite else { return false }
        if creating {
            return KubernetesConfiguration.validObjectName(name.trimmed)
                && DesktopWorkspace.validNamespace(namespace.trimmed) && certificate != nil && privateKey != nil
        }
        return document != nil && document?.immutable != true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let failure {
                        Label(failure.localizedDescription, systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(palette.warning)
                            .accessibilityIdentifier("desktopConfigurationQuickError")
                    }
                    if let staged {
                        ConfigurationDiffView(document: staged.document, review: staged.review,
                                              submitting: busy, masksAllSecretValues: true)
                    } else if creating {
                        tlsFields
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
        .task {
            if creating {
                if case .named(let current) = edit.workspaceNamespace { namespace = current }
                else { namespace = edit.connection.context.context.namespace ?? "" }
                focusedField = .name
            } else {
                await load()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in showValue = false }
        .interactiveDismissDisabled(busy || filePicker != nil)
    }

    private var header: some View {
        let title = if staged != nil { studioText("确认改动") }
            else if creating { studioText("新建 TLS Secret") }
            else if existingKey == nil { studioText("添加配置项") }
            else { studioText(isSecret ? "替换 Secret 值" : "修改配置项") }
        let scope = [edit.connection.context.name, edit.reference?.namespace ?? namespace.trimmed,
                     edit.reference?.name ?? name.trimmed].filter { !$0.isEmpty }.joined(separator: " / ")
        return VStack(alignment: .leading, spacing: 5) {
            Label(title, systemImage: isSecret ? "key.fill" : "list.bullet.rectangle")
                .font(.headline).foregroundStyle(isSecret ? palette.configuration : palette.reference)
                .accessibilityAddTraits(.isHeader)
            Text(scope).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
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
            else {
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

    private var tlsFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField(studioText("资源名称"), text: $name)
                .textFieldStyle(.roundedBorder).focused($focusedField, equals: .name)
                .accessibilityIdentifier("desktopTLSSecretName")
            if case .all = edit.workspaceNamespace {
                HStack {
                    TextField(studioText("命名空间"), text: $namespace).textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("desktopTLSSecretNamespace")
                    Menu {
                        ForEach(namespaceChoices, id: \.self) { item in Button(item) { namespace = item } }
                    } label: {
                        Image(systemName: "chevron.down").accessibilityLabel(studioText("选择命名空间"))
                    }
                    .fixedSize()
                }
            }
            Text(ConfigurationTLSMaterial.type).font(.system(.caption, design: .monospaced)).foregroundStyle(palette.configuration)
            fileRow(.certificate, title: studioText("证书") + " · tls.crt", material: certificate, icon: "checkmark.seal")
            fileRow(.privateKey, title: studioText("私钥") + " · tls.key", material: privateKey, icon: "key")
            Text(studioText("选择 PEM 证书和对应的未加密私钥。")).font(.caption).foregroundStyle(.secondary)
        }
        .disabled(busy || !canWrite)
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
            Button(studioText(staged == nil ? "取消" : "返回编辑")) {
                showValue = false
                if staged == nil { onCancel() }
                else {
                    staged = nil
                    if failedWrite && !creating { document = nil }
                    else { failure = nil }
                }
            }
            .disabled(busy)
            Spacer()
            if busy { ProgressView().controlSize(.small) }
            if let staged {
                if failedWrite && !creating {
                    Button(studioText("重新读取并保留输入")) { Task { await load(keepingInput: true) } }
                        .disabled(busy || !canWrite)
                }
                Button(studioText(creating ? "确认新建" : "确认保存")) { Task { await save(staged) } }
                    .buttonStyle(.borderedProminent).disabled(busy || !canWrite || failedWrite)
                    .accessibilityIdentifier("desktopConfigurationQuickSave")
            } else {
                Button(studioText("预览改动")) { Task { await prepareReview() } }
                    .buttonStyle(.borderedProminent).disabled(!canReview)
                    .accessibilityIdentifier("desktopConfigurationQuickPreview")
            }
        }
    }

    private func scope(for namespace: String) throws -> KubernetesLookupScope {
        guard canWrite, DesktopWorkspace.validNamespace(namespace),
              let scope = model.lookupScope(for: edit.connection.context, namespace: namespace),
              scope.connection == edit.connection else { throw ConfigurationFailure.environmentChanged }
        return scope
    }

    private func load(keepingInput: Bool = false) async {
        guard let ref = edit.reference, let kind = ref.kind.configurationKind, !busy else { return }
        busy = true
        failure = nil
        defer { busy = false }
        do {
            let scope = try scope(for: ref.namespace)
            let resource = KubernetesResource(kind: kind, name: ref.name)
            try await model.verifyConfigurationPatchPermission(resource, in: scope, validate: isCurrent)
            let fresh = try await model.loadConfiguration(resource, in: scope, validate: isCurrent)
            guard fresh.metadata.uid == ref.uid else { throw ConfigurationFailure.conflict }
            if let existingKey {
                let old = existingKey.section == .data ? fresh.data?[existingKey.name] : fresh.binaryData?[existingKey.name]
                guard let old else { throw ConfigurationFailure.conflict }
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
        failedWrite = false
        defer { busy = false }
        do {
            if creating {
                guard let certificate, let privateKey else { return }
                let scope = try scope(for: namespace.trimmed)
                let resource = KubernetesResource(kind: .secret, name: name.trimmed)
                try await ConfigurationTLSMaterial.validate(certificate: certificate.bytes, key: privateKey.bytes)
                guard canWrite else { throw ConfigurationFailure.environmentChanged }
                let draft = KubernetesConfiguration.newDraft(for: resource, in: scope)
                let entries = [(ConfigurationTLSMaterial.certificate, certificate), (ConfigurationTLSMaterial.privateKey, privateKey)]
                    .map { key, file in
                        ConfigurationEntry(section: key.section, format: .base64, key: key.name, value: file.bytes.base64EncodedString())
                    }
                let review = try draft.review(entries, operation: .create, secretType: ConfigurationTLSMaterial.type)
                staged = .init(document: draft, scope: scope, resource: resource, review: review.hidingSecretValues(),
                               key: ConfigurationTLSMaterial.certificate)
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
        guard !busy, !failedWrite, canWrite else { return }
        busy = true
        defer { busy = false }
        do {
            let saved = try await model.saveConfiguration(staged.review, resource: staged.resource, in: staged.scope, validate: isCurrent)
            let ref = DesktopResourceReference(kind: edit.reference?.kind ?? .secrets, name: saved.metadata.name,
                                               namespace: saved.metadata.namespace, uid: saved.metadata.uid)
            onSaved(ref, staged.key)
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
