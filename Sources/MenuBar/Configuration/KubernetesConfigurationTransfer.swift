import AppKit
import SwiftUI

struct ConfigurationYAMLImportView: View {
    @ObservedObject var model: WorkbenchModel
    let scope: KubernetesLookupScope
    let chooseFile: (@escaping (URL) -> Void) -> Void
    let back: () -> Void
    let onPrepared: (ConfigurationYAMLBatch) -> Void

    @State private var loading = false
    @State private var issue: String?

    var body: some View {
        ConfigurationTransferPanel(title: studioText("导入 YAML"), scope: scope, resource: nil, back: back) {
            Text(studioText("支持 ConfigMap 和 Secret，可使用 --- 分隔的文档或 Kubernetes List。预览会列出清单中省略的已有键。"))
                .font(.system(size: 12))
            Text(studioText("支持配置数据和新建 Secret 的类型。"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            HStack(spacing: 9) {
                Button {
                    chooseFile { url in Task { await importFile(url) } }
                } label: {
                    Label(studioText("选择文件"), systemImage: "folder")
                }
                Button {
                    Task { await importPasteboard() }
                } label: {
                    Label(studioText("粘贴 YAML"), systemImage: "clipboard")
                }
                .keyboardShortcut("v", modifiers: .command)
            }
            .buttonStyle(.bordered)
            .disabled(loading)
            if loading { ProgressView(studioText("正在准备差异…")).controlSize(.small) }
            if let issue { transferIssue(issue) }
        }
    }

    @MainActor private func importFile(_ url: URL) async {
        guard !loading else { return }
        loading = true
        issue = nil
        defer { loading = false }
        do {
            let source = try await Task.detached { try ConfigurationYAMLFile.read(url) }.value
            try await prepare(source)
        } catch let failure as LocalizedError {
            issue = failure.errorDescription ?? studioText("无法读取所选文件。")
        } catch {
            issue = studioText("无法读取所选文件。")
        }
    }

    @MainActor private func importPasteboard() async {
        guard !loading else { return }
        guard let source = NSPasteboard.general.string(forType: .string), !source.trimmed.isEmpty else {
            issue = studioText("剪贴板中没有 YAML 文本。")
            return
        }
        loading = true
        issue = nil
        defer { loading = false }
        do {
            try await prepare(source)
        } catch {
            issue = (error as? LocalizedError)?.errorDescription ?? ConfigurationFailure.invalidYAML.errorDescription
        }
    }

    @MainActor private func prepare(_ yaml: String) async throws {
        let prepared = try await model.prepareConfigurationBatch(yaml, in: scope)
        onPrepared(prepared)
    }
}

struct ConfigurationYAMLExportView: View {
    @ObservedObject var model: WorkbenchModel
    let resources: [KubernetesResource]
    let scope: KubernetesLookupScope
    let saveYAMLFile: (String, @escaping (URL?) -> Void) -> Void
    let back: () -> Void
    let onExported: () -> Void

    @State private var saving = false
    @State private var issue: String?

    var body: some View {
        let single = resources.count == 1 ? resources.first : nil
        let title = single.map { studioText("导出 ") + $0.kind.title + " YAML" } ?? studioText("批量导出 YAML")
        return ConfigurationTransferPanel(title: title, scope: scope, resource: single?.name, back: back) {
            if resources.count > 1 {
                Text(studioText("导出 \(resources.count) 个资源")).font(.system(size: 12, weight: .semibold))
                ForEach(resources, id: \.self) { resource in
                    Text(resource.kind.title + " · " + resource.name)
                        .font(.system(size: 11, design: .monospaced))
                }
            }
            if resources.contains(where: { $0.kind == .secret }) {
                Label(studioText("文件包含 Base64 编码的 Secret 值，可解码读取。"), systemImage: "lock.doc")
                    .font(.system(size: 12))
            }
            Button {
                selectDestination()
            } label: {
                Label(studioText("保存 YAML 文件"), systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.borderedProminent)
            .disabled(saving || scope != model.kubernetesLookupScope)
            if saving { ProgressView().controlSize(.small) }
            if let issue { transferIssue(issue) }
        }
    }

    @MainActor private func selectDestination() {
        guard !saving, scope == model.kubernetesLookupScope else { return }
        saving = true
        issue = nil
        let single = resources.count == 1 ? resources.first : nil
        let suggested = single.map { String($0.name.prefix(220)) + "." + $0.kind.rawValue + ".yaml" }
            ?? "configurations-" + scope.namespace + ".yaml"
        saveYAMLFile(suggested) { url in
            guard let url else {
                saving = false
                return
            }
            Task { await export(to: url) }
        }
    }

    @MainActor private func export(to url: URL) async {
        defer { saving = false }
        do {
            let yaml = try await model.configurationYAML(for: resources, in: scope)
            guard scope == model.kubernetesLookupScope else { throw ConfigurationFailure.environmentChanged }
            try await Task.detached { try ConfigurationYAMLFile.write(yaml, to: url) }.value
            onExported()
        } catch {
            issue = (error as? LocalizedError)?.errorDescription ?? studioText("无法保存 YAML 文件。请检查目标位置的写入权限。")
        }
    }
}

struct ConfigurationYAMLBatchReviewView: View {
    @ObservedObject var model: WorkbenchModel
    let batch: ConfigurationYAMLBatch
    let back: () -> Void
    let onCompleted: ([ConfigurationYAMLBatchResult]) -> Void

    @State private var submitting = false
    @State private var results: [ConfigurationYAMLBatchResult]?
    @State private var riskInput = ""
    private var policy: ResourceOperationPolicy { model.operationPolicy(for: batch.scope.connection) }
    private var requiresName: Bool {
        batch.items.contains {
            let ref = DesktopResourceReference(kind: $0.resource.kind == .secret ? .secrets : .configmaps,
                                               name: $0.resource.name, namespace: batch.scope.namespace, uid: nil)
            return policy.requiresConfirmation(for: ref, batch: true)
        }
    }
    private var approved: Bool { !requiresName || riskInput == batch.scope.context.name }

    var body: some View {
        ConfigurationTransferPanel(title: results == nil ? studioText("确认导入 YAML") : studioText("批量导入结果"), scope: batch.scope,
                                   resource: nil, back: back, backDisabled: submitting) {
            if let results {
                resultContent(results)
            } else {
                reviewContent
            }
        }
    }

    private var reviewContent: some View {
        Group {
            Text(studioText("\(batch.items.count) 个资源 · \(batch.changedCount) 个有改动"))
                .font(.system(size: 12, weight: .semibold))
            ForEach(batch.items, id: \.resource) { item in
                VStack(alignment: .leading, spacing: 7) {
                    switch item {
                    case .change(let change):
                        resourceTitle(item.resource, status: change.review.operation == .create ? studioText("新建") : studioText("更新"))
                        ConfigurationDiffView(document: change.document, review: change.review, submitting: submitting)
                    case .unchanged:
                        resourceTitle(item.resource, status: studioText("无改动"))
                    }
                }
            }
            if batch.changedCount > 0 {
                if requiresName {
                    DesktopRiskConfirmation(expected: batch.scope.context.name, input: $riskInput)
                        .disabled(submitting).onChange(of: policy) { riskInput = "" }
                }
                Text(studioText("资源会逐项提交，结果会分别显示。"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    if submitting { ProgressView(studioText("正在逐项提交…")).controlSize(.small) }
                    Button(studioText("确认提交 \(batch.changedCount) 个资源")) { Task { await submit() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(!approved || submitting || batch.scope != model.kubernetesLookupScope || model.isReadOnly(batch.scope.connection))
                }
            }
        }
    }

    private func resultContent(_ results: [ConfigurationYAMLBatchResult]) -> some View {
        ForEach(results, id: \.resource) { item in
            switch item.outcome {
            case .saved:
                resourceTitle(item.resource, status: studioText("已提交"))
            case .unchanged:
                resourceTitle(item.resource, status: studioText("无改动"))
            case .failed(let message):
                VStack(alignment: .leading, spacing: 5) {
                    resourceTitle(item.resource, status: studioText("请核对"))
                    transferIssue(message)
                }
            }
        }
    }

    private func resourceTitle(_ resource: KubernetesResource, status: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(resource.kind.title + " · " + resource.name)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .textSelection(.enabled)
            Text(status)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    @MainActor private func submit() async {
        guard approved, !submitting, results == nil, batch.changedCount > 0, batch.scope == model.kubernetesLookupScope else { return }
        submitting = true
        let completed = await model.applyConfigurationBatch(batch)
        results = completed
        submitting = false
        onCompleted(completed)
    }
}

private struct ConfigurationTransferPanel<Content: View>: View {
    let title: String
    let scope: KubernetesLookupScope
    let resource: String?
    let back: () -> Void
    var backDisabled = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Button(action: back) {
                    Label(studioText("配置管理"), systemImage: "chevron.left")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.plain)
                .disabled(backDisabled)
                Text(title)
                    .font(.system(size: 17, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                VStack(alignment: .leading, spacing: 4) {
                    if let resource { Text(studioText("资源名称 · \(resource)")) }
                    Text("Context · \(scope.context.name)")
                    Text("Namespace · \(scope.namespace)")
                    DesktopLocalGuide(label: studioText("核对传输范围"), lines: [
                        scope.context.name + " · " + scope.namespace,
                        studioText("核对 YAML 格式、对象名称和目标命名空间。提交前逐项确认同名键的变更。")
                    ])
                }
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 11, content: content)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
        }
    }
}

private func transferIssue(_ message: String) -> some View {
    Label(message, systemImage: "exclamationmark.triangle")
        .font(.system(size: 11))
        .foregroundStyle(.orange)
        .accessibilityAddTraits(.updatesFrequently)
}
