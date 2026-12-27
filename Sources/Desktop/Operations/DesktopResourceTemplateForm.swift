import SwiftUI

struct DesktopResourceCreationMenu: View {
    @ObservedObject var workspace: DesktopWorkspace
    let compact: Bool

    var body: some View {
        Menu {
            let kind = workspace.kind
            if KubernetesResourceTemplate.kinds.contains(kind) {
                Button(studioText("新建 ") + kind.objectKind + "…") { workspace.presentResourceCreation(.template(kind)) }
            }
            if workspace.isBatchPage {
                Button(studioText("新建 ") + "Job…") { workspace.presentResourceCreation(.template(.jobs)) }
            }
            Button(studioText("从模板创建…")) { workspace.presentResourceCreation(.template(.deployments)) }
            Divider()
            Button(studioText("从 YAML 创建…")) { workspace.presentResourceCreation(.blank) }
            Button(studioText("导入 YAML 文件…")) { workspace.presentResourceCreation(.file) }
            Button(studioText("粘贴并预览…")) { workspace.presentResourceCreation(.clipboard) }
        } label: {
            if compact { Image(systemName: "plus") }
            else { Label(studioText("新建"), systemImage: "plus") }
        }
        .controlSize(.small)
        .fixedSize()
        .disabled(!workspace.canPresentResourceCreation)
        .accessibilityIdentifier("desktopNewResource")
        .accessibilityLabel(studioText("新建 Kubernetes 资源…"))
        .help(workspace.configurationCreationBlock ?? studioText("新建 Kubernetes 资源…"))
    }
}

struct DesktopDuplicateAction: View {
    let workspace: DesktopWorkspace
    let row: DesktopResourceRow

    var body: some View {
        Button(studioText("复制为新资源…"), systemImage: "plus.square.on.square") {
            workspace.presentResourceCreation(.duplicate(row.reference))
        }
        .disabled(!workspace.canPresentResourceCreation || row.reference.uid == nil)
        .accessibilityIdentifier("desktopDuplicateResource")
    }
}

extension KubernetesResourceTemplate {
    enum Field: String {
        case name = "metadata.name", image, host, service, port, targetPort, cpu, memory
    }

    var exampleFields: [Field] {
        let defaults = KubernetesResourceTemplate()
        var fields: [Field] = []
        if name.trimmed == defaults.name { fields.append(.name) }
        let workload = [.deployments, .statefulsets, .daemonsets].contains(kind)
        if workload && image.trimmed == defaults.image { fields.append(.image) }
        if kind == .ingresses && host.trimmed == defaults.host { fields.append(.host) }
        if [.services, .ingresses].contains(kind) && service.trimmed == defaults.service { fields.append(.service) }
        if needsPort && port.trimmed == defaults.port { fields.append(.port) }
        if kind == .services && targetPort.trimmed == defaults.targetPort { fields.append(.targetPort) }
        if workload && cpu.trimmed == defaults.cpu { fields.append(.cpu) }
        if workload && memory.trimmed == defaults.memory { fields.append(.memory) }
        return fields
    }
}

struct DesktopResourceTemplateForm: View {
    @Binding var draft: KubernetesResourceTemplate
    let kinds: [DesktopResourceKind]
    @FocusState.Binding var focusedField: KubernetesResourceTemplate.Field?

    var body: some View {
        Form {
            Picker(studioText("资源类型"), selection: $draft.kind) {
                ForEach(kinds) { kind in Text(kind.objectKind).tag(kind) }
            }
            .accessibilityIdentifier("creationTemplateKind")
            TextField(studioText("名称"), text: $draft.name)
                .focused($focusedField, equals: .name)
                .accessibilityIdentifier("creationTemplateName")
#if DESKTOP_GUI_REGRESSION
                .background { DesktopGUIRegression.probe(.templateName) }
#endif
            if [.deployments, .statefulsets, .daemonsets].contains(draft.kind) {
                workload
            } else if draft.kind == .services {
                Picker(studioText("类型"), selection: $draft.type) {
                    ForEach(["ClusterIP", "NodePort", "LoadBalancer"], id: \.self) { Text($0) }
                }
                TextField("Selector · app", text: $draft.service).focused($focusedField, equals: .service)
                TextField("Port", text: $draft.port).focused($focusedField, equals: .port)
                TextField("TargetPort", text: $draft.targetPort).focused($focusedField, equals: .targetPort)
            } else if draft.kind == .ingresses {
                TextField("Host", text: $draft.host).focused($focusedField, equals: .host)
                TextField(studioText("路径"), text: $draft.path)
                TextField("Service", text: $draft.service).focused($focusedField, equals: .service)
                TextField(studioText("服务端口"), text: $draft.port).focused($focusedField, equals: .port)
                TextField("TLS Secret", text: $draft.tls)
            }
            Text(studioText("生成 YAML 后可继续编辑全部字段。请核对模板中的示例值。"))
                .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var workload: some View {
        TextField(studioText("容器镜像"), text: $draft.image)
            .focused($focusedField, equals: .image)
            .accessibilityIdentifier("creationTemplateImage")
        if draft.kind != .daemonsets {
            Stepper(studioText("副本数") + " · " + String(draft.replicas), value: $draft.replicas, in: 0...1000)
        }
        TextField(studioText("容器端口"), text: $draft.port).focused($focusedField, equals: .port)
        TextField("CPU · Limit", text: $draft.cpu).focused($focusedField, equals: .cpu)
        TextField(studioText("内存限制"), text: $draft.memory).focused($focusedField, equals: .memory)
        Toggle(studioText("启用 TCP 就绪探针"), isOn: $draft.probes)
        if draft.kind == .deployments {
            Toggle(studioText("同时创建 ClusterIP Service"), isOn: $draft.includeService)
                .accessibilityIdentifier("creationTemplateService")
        }
        if draft.kind == .statefulsets {
            Text(studioText("请确认已准备同名 Headless Service，并核对存储声明。"))
                .font(.caption).foregroundStyle(.orange)
        }
    }
}
