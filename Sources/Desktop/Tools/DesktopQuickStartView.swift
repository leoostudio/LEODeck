import SwiftUI

struct DesktopQuickStartView: View {
    @Environment(\.projectWindows) private var projects
    @ObservedObject var workbench: WorkbenchModel
    @ObservedObject var workspace: DesktopWorkspace
    let openToolsSettings: (ConnectionFocus) -> Void
    let openAWSSettings: (String) -> Void
    let openAISettings: () -> Void
    let openTerminalSettings: () -> Void
    let openPods: (DesktopConnection, String) -> Bool
    let dismiss: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var connecting = false

    private var palette: WorkbenchPalette { .init(scheme: scheme) }

    var body: some View {
        VStack(spacing: 0) {
            if connecting {
                QuickStartConnection(workbench: workbench, guidance: workspace.shows(.aiAssistant), openToolsSettings: openToolsSettings,
                                     openAWSSettings: openAWSSettings, openPods: openPods)
            } else {
                welcome
            }
            Divider()
            HStack(spacing: 12) {
                if connecting { Button(studioText("返回")) { connecting = false } }
                if connecting && workspace.shows(.aiAssistant) && (workbench.tools.kubectl == nil || workbench.contexts.isEmpty) {
                    DesktopLocalGuide(label: studioText("核对连接"), lines: [
                        workbench.tools.kubectl == nil ? studioText("未检测到 kubectl，请在集群连接设置中核对路径并重新检测。")
                            : studioText("核对 kubeconfig 来源和所选 Context，仅信任已确认的配置。")
                    ], actionTitle: studioText("集群连接"),
                       action: { openToolsSettings(workbench.tools.kubectl == nil ? .kubectl : .addFile) })
                }
                Spacer()
                Button(studioText("暂时跳过"), action: dismiss)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("desktopQuickStartSkip")
                if !connecting {
                    Button(studioText("连接 Kubernetes")) { connecting = true }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("desktopQuickStartConnect")
                }
            }
            .controlSize(.large)
            .padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.background)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopQuickStart")
    }

    private var welcome: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 22) {
                    VStack(spacing: 9) {
                        Image(nsImage: NSApplication.shared.applicationIconImage)
                            .resizable().scaledToFit().frame(width: 72, height: 72)
                            .accessibilityHidden(true)
                        Text(studioText("欢迎使用 LEO Deck"))
                            .font(.largeTitle.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                    }
                    VStack(spacing: 8) {
                        feature(studioText("浏览资源"),
                                studioText("切换 Context 和 Namespace，查看 Pods、工作负载和自定义资源。"),
                                icon: "square.stack.3d.up", color: palette.reference)
                        feature(studioText("排查问题"),
                                studioText("查看 Pod 日志、事件和容器状态，按需打开容器终端或端口转发。"),
                                icon: "waveform.path.ecg", color: palette.configuration)
                        feature(studioText("快捷操作"),
                                studioText("按 ⌘K 查找资源，或从 macOS 菜单栏访问常用操作。"),
                                icon: "bolt", color: palette.network)
                    }
                    DisclosureGroup(studioText("更多功能")) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(studioText("Helm 可查看 Release、清单和 values。在设置的 Beta 功能中开启工具。"))
                                .foregroundStyle(palette.muted)
                            Button(studioText("AI 助手设置…"), action: openAISettings).buttonStyle(.link)
                            Button(studioText("终端集成设置…"), action: openTerminalSettings).buttonStyle(.link)
                            if let projects {
                                if workspace.shows(.projects) {
                                    Button(studioText("打开本地 YAML 项目…"), action: projects.choose).buttonStyle(.link)
                                } else {
                                    Button(studioText("在 Beta 功能中启用 YAML 项目…"), action: projects.betaSettings)
                                        .buttonStyle(.link)
                                }
                            }
                        }
                        .padding(.top, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.callout)
                }
                .frame(maxWidth: 560)
                .padding(20)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private func feature(_ title: String, _ detail: String, icon: String, color: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(color)
                .frame(width: 36, height: 36)
                .background(color.opacity(0.14), in: .rect(cornerRadius: 9))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.callout).foregroundStyle(palette.muted)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(palette.surface, in: .rect(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(palette.border).allowsHitTesting(false) }
        .accessibilityElement(children: .combine)
    }
}

private struct QuickStartConnection: View {
    @ObservedObject var workbench: WorkbenchModel
    let guidance: Bool
    let openToolsSettings: (ConnectionFocus) -> Void
    let openAWSSettings: (String) -> Void
    let openPods: (DesktopConnection, String) -> Bool

    @State private var selection: DesktopContextKey?
    @State private var namespace = ""
    @State private var namespaceRequest: DesktopConnection?
    @State private var namespaceOptions: [String] = []
    @State private var namespaceIssue: String?
    @State private var testing: Target?
    @State private var verified: Target?
    @State private var testIssue: String?
    @State private var podCount: Int?
    @State private var needsAuthentication = false

    private struct Target: Equatable {
        let connection: DesktopConnection
        let namespace: String
    }

    private var context: KubernetesContext? {
        workbench.contexts.first { workbench.contextScope(for: $0) == selection }
    }

    private var connection: DesktopConnection? {
        guard !workbench.refreshing, let context else { return nil }
        return workbench.connection(for: context)
    }

    private var configuredNamespaces: [String] {
        guard let selection else { return [] }
        return workbench.preferences.configuredNamespaces(in: selection).sorted()
    }

    private var target: Target? {
        let name = namespace.trimmed
        guard let connection, DesktopWorkspace.validNamespace(name),
              configuredNamespaces.isEmpty || configuredNamespaces.contains(name) else { return nil }
        return .init(connection: connection, namespace: name)
    }

    var body: some View {
        DesktopClusterSetup(workbench: workbench, currentContext: nil, offersPendingContexts: true,
                            openToolsSettings: openToolsSettings) { contexts in
            contextActions(contexts)
        }
        .onChange(of: connection) {
            namespaceRequest = nil
            namespaceOptions = []
            namespaceIssue = nil
        }
        .onChange(of: target) {
            testing = nil
            verified = nil
            testIssue = nil
            podCount = nil
            needsAuthentication = false
        }
        .task(id: namespaceRequest) { await loadNamespaces() }
        .task(id: testing) { await testConnection() }
    }

    private func contextActions(_ contexts: [KubernetesContext]) -> some View {
        VStack(spacing: 12) {
            DesktopSetupContextMenu(workbench: workbench, contexts: contexts, selectedContext: context?.name, select: chooseContext)
            if guidance, context == nil, !contexts.isEmpty {
                Text(studioText("未选择 Context")).font(.caption).foregroundStyle(.secondary)
            }
            Button(studioText("配置 kubeconfig…")) { openToolsSettings(.addFile) }
                .buttonStyle(.link)
            if let context, let selection {
                LabeledContent(studioText("配置来源")) {
                    Text(verbatim: selection.kubeconfig)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                if workbench.kubeconfigTrustRequest(for: context.name) != nil {
                    Label(studioText("请在集群连接中核对配置来源和凭据命令，再允许连接。"), systemImage: "lock.shield")
                        .font(.callout)
                    Button(studioText("检查 kubeconfig 信任…")) { openToolsSettings(.trust(context.name)) }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("desktopReviewKubeconfigTrust")
                } else if let connection {
                    namespaceField(connection)
                    if AWSIntegration.automaticallyDetected(workbench.config.credentialPlugin(for: context))
                        || workbench.awsAuthentication(for: context) != nil {
                        Button(studioText("配置 AWS 认证…")) { openAWSSettings(context.name) }
                            .buttonStyle(.link)
                    }
                    connectionActions
                }
            }
        }
        .onChange(of: contexts.map(workbench.contextScope), initial: true) { _, scopes in
            if let selection, scopes.contains(selection) { return }
            if contexts.count == 1, let context = contexts.first { chooseContext(context) }
            else { selection = nil; namespace = "" }
        }
    }

    private func chooseContext(_ context: KubernetesContext) {
        let scope = workbench.contextScope(for: context)
        guard selection != scope else { return }
        selection = scope
        namespace = workbench.preferences.workspaceNamespace(for: context, scope: scope, configuredNamespaces: configuredNamespaces).name
    }

    private func namespaceField(_ connection: DesktopConnection) -> some View {
        let options = configuredNamespaces.isEmpty ? namespaceOptions : configuredNamespaces
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("Namespace", text: $namespace, prompt: Text("default"))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("desktopQuickStartNamespace")
                if namespaceRequest != nil {
                    ProgressView().controlSize(.small).accessibilityLabel(studioText("正在读取 Namespace…"))
                } else if !options.isEmpty {
                    Menu(studioText("选择 Namespace…")) {
                        ForEach(options, id: \.self) { name in Button(name) { namespace = name } }
                    }
                    .fixedSize()
                } else {
                    Button(studioText("读取 Namespace…")) { namespaceRequest = connection }
                }
            }
            if let namespaceIssue {
                Text(namespaceIssue).font(.caption).foregroundStyle(.secondary)
            }
            if target == nil {
                Text(configuredNamespaces.isEmpty ? studioText("请输入有效的 Namespace。")
                     : studioText("请选择此 Context 已配置的 Namespace。"))
                    .font(.caption).foregroundStyle(.secondary)
            } else if guidance, testing == nil {
                let scope = connection.context.name + " / " + namespace.trimmed
                let note = verified == target
                    ? podCount.map { studioText("本次读取到 \($0) 个 Pod。") } ?? studioText("已验证 Pods 读取权限")
                    : testIssue ?? studioText("选择命名空间后测试 Pods 读取权限。未通过验证时无法判断是否有资源。")
                DesktopLocalGuide(label: studioText("核对连接"), lines: [scope, note],
                    actionTitle: needsAuthentication ? studioText("集群连接") : nil,
                    action: { openToolsSettings(.addFile) })
            }
        }
    }

    private var connectionActions: some View {
        VStack(spacing: 8) {
            if let testIssue {
                Label(testIssue, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .accessibilityIdentifier("desktopQuickStartConnectionIssue")
            }
            if let target, target == verified {
                Label(studioText("已验证 Pods 读取权限"), systemImage: "checkmark.circle")
                    .font(.callout)
                Button(studioText("打开 Pods")) {
                    if !openPods(target.connection, target.namespace) {
                        testIssue = workbench.storageIssue ?? studioText("无法打开 Pods。请重新测试连接。")
                        verified = nil
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("desktopQuickStartOpenPods")
            } else if testing != nil {
                HStack {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(studioText("正在测试连接…"))
                }
            } else {
                Button(testIssue == nil ? studioText("测试连接") : studioText("重试")) { testing = target }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(target == nil)
                    .accessibilityIdentifier("desktopQuickStartTestConnection")
            }
        }
    }

    private func loadNamespaces() async {
        guard let request = namespaceRequest else { return }
        namespaceIssue = nil
        do {
            let names = try await DesktopResourceReader.namespaces(in: request)
            guard !Task.isCancelled, request == connection else { return }
            namespaceOptions = Set(names).sorted()
            if names.isEmpty { namespaceIssue = studioText("没有列出 Namespace，可手动填写名称。") }
        } catch {
            guard !Task.isCancelled, request == connection else { return }
            namespaceIssue = studioText("无法列出 Namespace，可手动填写已知名称。")
        }
        namespaceRequest = nil
    }

    private func testConnection() async {
        guard let request = testing else { return }
        testIssue = nil
        needsAuthentication = false
        let result: (diagnosis: CommandHistory.Diagnosis, count: Int?)
        do {
            result = try await DesktopResourceReader.podAccessResult(in: request.connection, namespace: request.namespace)
        } catch {
            guard !Task.isCancelled else { return }
            result = (.launchFailed, nil)
        }
        guard !Task.isCancelled, request == target else { return }
        testing = nil
        podCount = result.count
        needsAuthentication = [.authentication, .credentialPlugin].contains(result.diagnosis)
        switch result.diagnosis {
        case .success, .truncated: verified = request
        case .permission: testIssue = studioText("当前身份无法读取此 Namespace 的 Pods。请选择其他 Namespace，或检查集群权限。")
        default: testIssue = result.diagnosis.title
        }
    }
}
