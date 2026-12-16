import AppKit
import SwiftUI

extension DesktopInspector {
    func rawOutput(_ format: DesktopInspectorTab) -> some View {
        DesktopInspectorRawOutput(connection: connection, target: row.reference, format: format,
                                  revision: request.revision, inventoryIdentity: request.inventoryIdentity,
                                  isAuthorized: workspace.inventoryAccess.authenticationIssue == nil, copy: copy)
    }
}

private struct DesktopInspectorRawOutput: View {
    let connection: DesktopConnection
    let target: DesktopResourceReference
    let format: DesktopInspectorTab
    let revision: Int
    let inventoryIdentity: UUID
    let isAuthorized: Bool
    let copy: (String) -> Void

    @State private var loaded: Output?
    @State private var showsStructured = true
    @State private var expanded = false
    @State private var wraps = true

    private struct Request: Equatable {
        let connection: DesktopConnection
        let target: DesktopResourceReference
        let format: DesktopInspectorTab
        let revision: Int
        let inventoryIdentity: UUID
        let isAuthorized: Bool
    }

    private struct Output {
        let request: Request
        var text = ""
        var describe: PodDescribe?
        var error: String?
    }

    private var request: Request {
        .init(connection: connection, target: target, format: format, revision: revision,
              inventoryIdentity: inventoryIdentity, isAuthorized: isAuthorized)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !isAuthorized {
                Text(studioText("权限不足")).font(.caption).foregroundStyle(.secondary)
            } else if let loaded, loaded.request == request {
                if let error = loaded.error {
                    Text(error).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                } else {
                    HStack {
                        Button(studioText("复制原始输出")) { copy(loaded.text) }
                        if loaded.describe != nil { Toggle(studioText("结构化"), isOn: $showsStructured).toggleStyle(.button) }
                        if target.kind == .deployments { Button(studioText("展开")) { expanded = true } }
                    }
                    .controlSize(.small)
                    Group {
                        if let describe = loaded.describe, showsStructured { DesktopPodDescribeView(describe: describe) }
                        else { rawText(loaded.text) }
                    }
                    .frame(height: 240)
                    .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 6))
                }
            } else {
                ProgressView(studioText("正在读取…")).controlSize(.small)
            }
        }
        .task(id: request) { [request = request] in
            guard request.isAuthorized else { return }
            await CommandHistory.$source.withValue(.inspector) { await load(request) }
        }
        .onChange(of: request) { expanded = false }
        .sheet(isPresented: $expanded) {
            VStack(alignment: .leading) {
                HStack {
                    Text(target.name).font(.headline).lineLimit(2).truncationMode(.middle)
                    Spacer()
                    Toggle(studioText("自动换行"), isOn: $wraps).toggleStyle(.button)
                    Button(studioText("完成")) { expanded = false }.keyboardShortcut(.cancelAction)
                }
                if let loaded, loaded.request == request, request.isAuthorized { rawText(loaded.text) }
            }
            .padding().frame(minWidth: 600, idealWidth: 820, minHeight: 420, idealHeight: 580)
        }
    }

    @ViewBuilder private func rawText(_ text: String) -> some View {
        if format == .yaml { YAMLDocumentView(text: text, wraps: wraps) }
        else { ConsoleTextView(text: text, search: "", wraps: wraps) }
    }

    private func load(_ request: Request) async {
        var value = Output(request: request)
        let namespace = DesktopNamespace.named(request.target.namespace).listArguments
        let argument = request.target.qualifiedName
        do {
            switch request.format {
            case .yaml:
                if request.target.kind == .pods {
                    value.text = try await DesktopResourceReader.podYAML(request.target, in: request.connection)
                } else {
                    value.text = try await DesktopResourceReader.text(["get", argument, "-o", "yaml"],
                                                                      in: request.connection, namespace: namespace)
                }
            case .describe:
                let raw = try await DesktopResourceReader.text(["describe", argument], in: request.connection, namespace: namespace)
                value.text = raw
                if request.target.kind == .pods {
                    value.describe = await Task.detached {
                        PodDescribe(raw, pod: request.target.name, namespace: request.target.namespace)
                    }.value
                }
            case .rollout:
                async let status = rollout(["rollout", "status", argument, "--watch=false"], request: request, namespace: namespace)
                async let history = rollout(["rollout", "history", argument], request: request, namespace: namespace)
                value.text = await [studioText("发布状态") + "\n" + status,
                                    studioText("发布历史") + "\n" + history].joined(separator: "\n\n")
            default:
                return
            }
        } catch {
            value.error = error.localizedDescription
        }
        if !Task.isCancelled { loaded = value }
    }

    private nonisolated func rollout(_ arguments: [String], request: Request, namespace: [String]) async -> String {
        do { return try await DesktopResourceReader.text(arguments, in: request.connection, namespace: namespace) }
        catch { return error.localizedDescription }
    }
}
