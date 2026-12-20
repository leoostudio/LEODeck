import SwiftUI

struct DesktopClusterSetup<ContextActions: View>: View {
    @ObservedObject var workbench: WorkbenchModel
    let currentContext: String?
    var offersPendingContexts = false
    let openToolsSettings: (ConnectionFocus) -> Void
    @ViewBuilder let contextActions: ([KubernetesContext]) -> ContextActions

    @Environment(\.colorScheme) private var scheme

    private enum Step: String, CaseIterable, Identifiable {
        case kubectl, kubeconfig, context

        var id: Self { self }

        var title: String {
            switch self {
            case .kubectl: studioText("配置 kubectl")
            case .kubeconfig: studioText("添加 kubeconfig")
            case .context: studioText("选择 Context")
            }
        }

        var detail: String {
            switch self {
            case .kubectl: studioText("使用本机命令行工具访问 Kubernetes。")
            case .kubeconfig: studioText("导入集群提供的连接配置。")
            case .context: studioText("选择要查看的 Kubernetes 环境。")
            }
        }

        var symbol: String {
            switch self {
            case .kubectl: "terminal"
            case .kubeconfig: "doc.badge.plus"
            case .context: "square.stack.3d.up"
            }
        }

        func color(in palette: WorkbenchPalette) -> Color {
            switch self {
            case .kubectl: palette.reference
            case .kubeconfig: palette.configuration
            case .context: palette.network
            }
        }
    }

    private enum Phase {
        case detecting, missingKubectl, missingKubeconfig, reviewTrust, chooseContext

        var currentStep: Step? {
            switch self {
            case .detecting: nil
            case .missingKubectl: .kubectl
            case .missingKubeconfig, .reviewTrust: .kubeconfig
            case .chooseContext: .context
            }
        }
    }

    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var hasKubectl: Bool { workbench.tools.kubectl != nil }
    private var installationGuide: URL { URL(string: "https://kubernetes.io/docs/tasks/tools/install-kubectl-macos/")! }

    var body: some View {
        let contexts = workbench.contexts.filter {
            workbench.connection(for: $0) != nil || (offersPendingContexts && workbench.kubeconfigTrustRequest(for: $0.name) != nil)
        }
        let phase = phase(availableContexts: contexts)
        GeometryReader { geometry in
            let compact = geometry.size.width < 560
            let short = geometry.size.height < 440
            ScrollView {
                VStack(spacing: short ? 12 : 20) {
                    welcome(short: short)
                    let layout = compact
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                        : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
                    layout {
                        ForEach(Step.allCases) { step in
                            stepCard(step, phase: phase, compact: compact)
                        }
                    }
                    configurationActions(phase, contexts: contexts)
                }
                .frame(maxWidth: compact ? 420 : 672)
                .padding(.horizontal, 14)
                .padding(.vertical, short ? 12 : 20)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopClusterSetup")
    }

    private func welcome(short: Bool) -> some View {
        VStack(spacing: 10) {
            if !short {
                Image(systemName: "server.rack")
                    .font(.system(size: 29, weight: .medium))
                    .foregroundStyle(palette.reference)
                    .frame(width: 64, height: 64)
                    .background(
                        LinearGradient(colors: [palette.reference.opacity(0.19), palette.configuration.opacity(0.2),
                                                palette.network.opacity(0.13)], startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: .rect(cornerRadius: 19)
                    )
                    .accessibilityHidden(true)
            }
            Text(studioText("连接 Kubernetes 集群"))
                .font(short ? .title2.weight(.semibold) : .title.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text(studioText("连接后可在概览查看节点、Pods 和 Jobs 的状态。"))
                .font(.callout)
                .foregroundStyle(palette.muted)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func stepCard(_ step: Step, phase: Phase, compact: Bool) -> some View {
        let color = step.color(in: palette)
        let current = phase.currentStep == step
        let ready = (step == .kubectl && hasKubectl) || (step == .kubeconfig && phase == .chooseContext)
        let status = ready ? studioText("已就绪") : current ? studioText("当前步骤") : studioText("待完成")
        let icon = Image(systemName: step.symbol)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: 36, height: 36)
            .background(color.opacity(0.14), in: .rect(cornerRadius: 10))
            .accessibilityHidden(true)
        let badge = Label(status, systemImage: ready ? "checkmark.circle.fill" : current ? "arrow.right.circle.fill" : "circle")
            .font(.subheadline.weight(.medium))
            .foregroundStyle(ready ? palette.positive : current ? color : palette.muted)
        return Group {
            if compact {
                HStack(alignment: .top, spacing: 10) {
                    icon
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(step.title).font(.headline)
                            Spacer(minLength: 4)
                            badge
                        }
                        stepDescription(step)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        icon
                        Spacer(minLength: 4)
                        badge
                    }
                    Text(step.title).font(.headline)
                    stepDescription(step)
                }
                .frame(minHeight: 104, alignment: .topLeading)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(color.opacity(current ? 0.09 : 0.035), in: .rect(cornerRadius: 12))
        .background(palette.surface, in: .rect(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(current ? color.opacity(0.44) : palette.border)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .combine)
    }

    private func stepDescription(_ step: Step) -> some View {
        Text(step.detail)
            .font(.callout)
            .foregroundStyle(palette.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func phase(availableContexts: [KubernetesContext]) -> Phase {
        if workbench.refreshing { return .detecting }
        if !hasKubectl { return .missingKubectl }
        if workbench.kubeconfigTrustRequest(for: currentContext) != nil { return .reviewTrust }
        if !availableContexts.isEmpty { return .chooseContext }
        return workbench.pendingKubeconfigTrust.isEmpty ? .missingKubeconfig : .reviewTrust
    }

    @ViewBuilder private func configurationActions(_ phase: Phase, contexts: [KubernetesContext]) -> some View {
        if phase == .detecting {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text(studioText("正在检测 Kubernetes 配置…")).font(.callout)
            }
        } else {
            VStack(spacing: 10) {
                if phase == .chooseContext {
                    contextActions(contexts)
                } else {
                    let (title, symbol, message, identifier) = switch phase {
                    case .missingKubectl:
                        (studioText("配置 kubectl 路径…"), "terminal",
                         studioText("已安装 kubectl 时，可直接指定可执行文件。"), "desktopConfigureKubectl")
                    case .reviewTrust:
                        (studioText("检查 kubeconfig 信任…"), "lock.shield",
                         studioText("请在集群连接中核对配置来源和凭据命令，再允许连接。"), "desktopReviewKubeconfigTrust")
                    default:
                        (studioText("配置 kubeconfig…"), "folder.badge.plus",
                         workbench.kubeconfigIssue ?? studioText("在集群连接中添加 kubeconfig 文件并保存。"), "desktopConfigureKubeconfig")
                    }
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(palette.muted)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(title, systemImage: symbol) {
                        if phase == .missingKubectl { openToolsSettings(.kubectl) }
                        else if phase == .reviewTrust, let request = workbench.kubeconfigTrustRequest(for: currentContext)
                            ?? workbench.pendingKubeconfigTrust.first {
                            openToolsSettings(.trust(request.context))
                        } else { openToolsSettings(.addFile) }
                    }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .accessibilityIdentifier(identifier)
                    if phase == .reviewTrust, !contexts.isEmpty {
                        contextActions(contexts)
                    }
                }
                HStack(spacing: 14) {
                    if phase == .missingKubectl {
                        Link(destination: installationGuide) {
                            Label(studioText("kubectl 安装指南"), systemImage: "arrow.up.right")
                        }
                    }
                    Button(studioText("重新检测"), systemImage: "arrow.clockwise") {
                        Task { await workbench.refresh() }
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("desktopClusterSetupRescan")
                }
                .font(.callout)
            }
            .frame(maxWidth: 470)
        }
    }
}

struct DesktopSetupContextMenu: View {
    @ObservedObject var workbench: WorkbenchModel
    let contexts: [KubernetesContext]
    var selectedContext: String? = nil
    let select: (KubernetesContext) -> Void

    var body: some View {
        Menu {
            ForEach(contexts, id: \.name) { context in
                let title = workbench.contextAlias(for: context) ?? context.label
                let label = title == context.name ? title : title + " · " + context.name
                Button {
                    select(context)
                } label: {
                    if context.name == selectedContext { Label(label, systemImage: "checkmark") }
                    else if workbench.kubeconfigTrustRequest(for: context.name) != nil {
                        Label(label, systemImage: "lock.shield")
                    } else { Text(verbatim: label) }
                }
            }
        } label: {
            Label(selectedContext ?? studioText("选择 Context…"), systemImage: "square.stack.3d.up")
        }
        .controlSize(.large)
        .accessibilityIdentifier("desktopClusterSetupChooseContext")
    }
}
