import AppKit
import SwiftUI

extension DesktopInspector {
    func rawOutput(_ format: DesktopInspectorTab) -> some View {
        DesktopInspectorRawOutput(connection: connection, target: row.reference, format: format,
                                  revision: request.revision, inventoryIdentity: request.inventoryIdentity,
                                  isAuthorized: workspace.inventoryAccess.authenticationIssue == nil,
                                  guided: workspace.shows(.aiAssistant) && row.reference.kind.configurationKind == nil, copy: copy)
            .simultaneousGesture(TapGesture().onEnded {
                workspace.aiFocus.focusOutput(format, in: row.reference)
            })
    }
}

/// Keep the field path local to this view. No selection or
/// document is stored on the workspace, attached to a conversation or logged.
struct DesktopInspectorDocument: View {
    let text: String
    let format: DesktopInspectorTab
    let wraps: Bool
    let source: DesktopResourceReference
    @State private var advice: String?
    @State private var selectedLine: Int?
    @State private var field: String?
    @State private var documentVersion: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if format == .yaml {
                YAMLDocumentView(text: text, wraps: wraps, selectionChanged: selected)
            } else {
                ConsoleTextView(text: text, search: "", wraps: wraps, selectionChanged: { selected($0?.range) })
            }
            if let advice {
                let location = format == .yaml ? field ?? studioText("未定位唯一字段，请在本机核对原文。") : studioText("展示文本")
                DesktopLocalGuide(label: studioText("核对所选字段"),
                                  lines: [source.aiDisplayTarget, format.title(), documentVersion, location, advice].compactMap { $0 })
            }
        }
        .onChange(of: text) { selected(nil) }
        .onChange(of: format) { selected(nil) }
        .task(id: selectedLine) {
            guard let selectedLine, format == .yaml, text.utf8.count <= 1_048_576 else { return }
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled, let parsed = try? await ConfigurationYAMLParser.parseEditing(text, resource: true),
                  !Task.isCancelled else { return }
            guard let object = try? JSONSerialization.jsonObject(with: parsed.data) as? [String: Any],
                  let metadata = object["metadata"] as? [String: Any], metadata["name"] as? String == source.name,
                  (metadata["namespace"] as? String ?? "") == source.namespace,
                  let uid = source.uid, !uid.isEmpty, metadata["uid"] as? String == uid else { return }
            if let version = metadata["resourceVersion"] as? String { documentVersion = "resourceVersion · " + version }
            let matches = parsed.fields.filter { $0.value.line == selectedLine && !$0.key.isEmpty }
            guard let depth = matches.keys.map(\.count).max() else { return }
            let paths = matches.keys.filter { $0.count == depth }
            guard paths.count == 1, let path = paths.first else { return }
            field = path.map { $0.hasPrefix("@name=") ? "[" + $0.dropFirst() + "]" : $0 }.joined(separator: ".")
        }
    }

    private func selected(_ range: NSRange?) {
        let source = text as NSString
        guard let range, range.length > 0, NSMaxRange(range) <= source.length else {
            advice = nil
            selectedLine = nil
            field = nil
            documentVersion = nil
            return
        }
        let line = source.lineRange(for: NSRange(location: range.location, length: 0))
        if format == .yaml {
            let number = source.substring(to: line.location).utf8.count { $0 == 10 } + 1
            if number != selectedLine { selectedLine = number; field = nil; documentVersion = nil }
        }
        let prefix = source.substring(with: NSRange(location: line.location, length: min(100, line.length)))
        let key = prefix.split(separator: ":", maxSplits: 1).first.map {
            String($0).trimmingCharacters(in: CharacterSet(charactersIn: "- \t\"'")).lowercased()
        }
        switch key {
        case "metadata", "uid", "resourceversion", "generation", "name", "namespace":
            advice = studioText("对照对象 UID、命名空间和资源版本，区分更新与同名重建。")
        case "status", "conditions", "ready", "reason", "events", "lasttransitiontime":
            advice = studioText("这是状态或事件线索。核对最近变化时间、控制器条件和同一对象的事件。")
        case "initcontainers", "initcontainerstatuses", "containers", "image", "imageid":
            advice = studioText("先区分初始化容器和业务容器，再对照实际镜像标识、上次退出原因和启动顺序。")
        case "volumes", "volumemounts", "persistentvolumeclaim", "claimname", "mountpath":
            advice = studioText("按卷名对照挂载路径、声明和绑定事件。配置卷与持久卷需分别核对。")
        case "resources", "limits", "requests", "cpu", "memory":
            advice = studioText("对照申请量、限制和实际采样。申请量影响调度，单次用量不能证明触发了限制。")
        case "ports", "port", "targetport", "containerport", "protocol":
            advice = studioText("先对照服务端口、目标端口和协议。端点就绪不能证明应用正在监听。")
        case "livenessprobe", "readinessprobe", "startupprobe", "liveness", "readiness", "startup":
            advice = studioText("对齐探针告警与退出时间，核对路径、端口和超时。就绪失败本身不证明重启。")
        default:
            advice = studioText("spec 表示期望配置，status 来自控制器。对照结构化状态核对默认值，原文留在本机。")
        }
    }
}

private struct DesktopInspectorRawOutput: View {
    let connection: DesktopConnection
    let target: DesktopResourceReference
    let format: DesktopInspectorTab
    let revision: Int
    let inventoryIdentity: UUID
    let isAuthorized: Bool
    let guided: Bool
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
        if guided { DesktopInspectorDocument(text: text, format: format, wraps: wraps, source: target).id(target) }
        else if format == .yaml { YAMLDocumentView(text: text, wraps: wraps) }
        else { ConsoleTextView(text: text, search: "", wraps: wraps) }
    }

    private func load(_ request: Request) async {
        var value = Output(request: request)
        let namespace = request.target.kind.clusterScoped ? [] : DesktopNamespace.named(request.target.namespace).listArguments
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
