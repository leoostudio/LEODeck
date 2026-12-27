import AppKit
import SwiftUI

enum DesktopCatalogInspectorLayout {
    static let dockMinimum: CGFloat = 857
    static let browserMinimum: CGFloat = 548
    static let minimumWidth: CGFloat = 270
    static let dockMaximum: CGFloat = 560

    static func defaultDockWidth(in available: CGFloat) -> CGFloat {
        min(440, max(minimumWidth, floor(available * 0.32)))
    }

    static func drawerWidth(in available: CGFloat) -> CGFloat {
        min(available, min(320, max(minimumWidth, floor(available * 0.36))))
    }
}

struct DesktopWorkspaceRightPane: View {
    enum Presentation {
        case docked
        case legacyCompact(() -> Void)
        case catalogCompact
    }

    @ObservedObject var workspace: DesktopWorkspace
    let workbench: WorkbenchModel
    var presentation: Presentation = .docked
    @Environment(\.colorScheme) private var scheme
    @FocusState private var backFocused: Bool

    private var backToResources: (() -> Void)? {
        if case .legacyCompact(let back) = presentation { return back }
        return nil
    }

    private var isVisible: Bool {
        switch presentation {
        case .docked:
            let compact = workspace.isShowingCustomResources ? workspace.panes.catalogInspectorCompactLayout : workspace.panes.compactResourceLayout
            return workspace.isWorkspaceInspectorVisible && !compact
        case .legacyCompact:
            return workspace.isInspectorVisible && workspace.panes.compactResourceLayout
        case .catalogCompact:
            return workspace.isCatalogInspectorVisible && workspace.panes.catalogInspectorCompactLayout
        }
    }

    var body: some View {
        if isVisible {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    if let backToResources {
                        let source = workspace.relationBackTarget
                        let title = source != nil ? studioText("返回上一级")
                            : studioText(workspace.xrayRequest == nil ? "返回资源列表" : "返回依赖树")
                        // Keep one focusable back button mounted throughout a compact drill-down.
                        Button {
                            if source != nil { workspace.navigateBackInInspector() }
                            else { backToResources() }
                        } label: {
                            Label(title, systemImage: "chevron.left")
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .focusable()
                        .focused($backFocused)
                        .onChange(of: workspace.foundInspection?.id, initial: true) { backFocused = true }
                        .onChange(of: workspace.relationInspection?.id) { backFocused = true }
                        .keyboardShortcut(source == nil ? nil : KeyboardShortcut("[", modifiers: .command))
                        .accessibilityLabel(source.map { studioText("返回 \($0.name)") } ?? title)
                        .accessibilityIdentifier(source == nil ? "desktopBackToResources" : "desktopRelationDetailBack")
                        #if DESKTOP_GUI_REGRESSION
                        .background {
                            DesktopGUIRegression.probe(source == nil ? .compactBack : .relationBack,
                                                       message: backFocused ? "focused" : nil).id(source)
                        }
                        #endif
                        if source != nil {
                            let path = workspace.relationBreadcrumb
                            Text(path).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle).help(path)
                                .accessibilityIdentifier("desktopRelationDetailPath")
                        }
                    } else {
                        Text(studioText("检查器"))
                    }
                    Spacer(minLength: 0)
                    if workspace.relationBackTarget != nil && backToResources == nil {
                        Button(action: workspace.navigateBackInInspector) {
                            Label(studioText("返回来源"), systemImage: "arrow.uturn.backward")
                        }.buttonStyle(.link).lineLimit(1)
                    }
                    if workspace.shows(.aiAssistant), !workspace.isAssistantVisible,
                       workspace.inspectedResource != nil || workspace.showingCrashLoop {
                        Button(action: workspace.openGlobalAI) {
                            Label(studioText("快捷助手"), systemImage: "sparkles")
                                .labelStyle(.iconOnly).frame(width: 22, height: 20)
                        }
                        .buttonStyle(.plain)
                        .help(studioText("查看本页建议"))
                        .accessibilityIdentifier("desktopInspectorAssistant")
                    }
                    if workspace.isShowingCustomResources {
                        closeButton(title: studioText("关闭检查器"))
                            .keyboardShortcut(.cancelAction)
                    } else {
                        closeButton(title: studioText("收起右栏"))
                    }
                }
                .font(.callout.weight(.semibold))
                .foregroundStyle(WorkbenchPalette(scheme: scheme).ink)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider()
                if let session = workspace.crashLoop, workspace.hasResourceBrowser, !workspace.batchMode {
                    if workspace.showingCrashLoop {
                        DesktopCrashLoopPane(session: session, workspace: workspace, workbench: workbench,
                                             assistant: workspace.aiAssistant)
                            .id(ObjectIdentifier(session))
                    } else {
                        Button {
                            workspace.showingCrashLoop = true
                        } label: {
                            Label(studioText("继续排查 \(session.scope.pod.name)"), systemImage: "stethoscope")
                                .lineLimit(1).truncationMode(.middle)
                        }
                        .buttonStyle(.link).padding(8)
                        Divider()
                        DesktopInspectorPane(workspace: workspace, workbench: workbench, showsRelationBar: backToResources == nil)
                    }
                } else {
                    DesktopInspectorPane(workspace: workspace, workbench: workbench, showsRelationBar: backToResources == nil)
                }
            }
            .background(Color(nsColor: .windowBackgroundColor))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("desktopWorkspaceRightPane")
            .onKeyPress(.escape) {
                guard let backToResources else { return .ignored }
                if workspace.relationBackTarget != nil { workspace.navigateBackInInspector() }
                else { backToResources() }
                return .handled
            }
        }
    }

    private func closeButton(title: String) -> some View {
        Button(action: backToResources ?? workspace.closeRightPane) {
            Label(title, systemImage: "xmark").labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
        .help(title)
        .accessibilityIdentifier("desktopCloseRightPane")
    }
}

struct DesktopInspectorPane: View {
    @ObservedObject var workspace: DesktopWorkspace
    let workbench: WorkbenchModel
    let showsRelationBar: Bool

    var body: some View {
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 0) {
                if showsRelationBar, !workspace.isShowingBatchArchive, let source = workspace.relationBackTarget {
                    relationBackBar(source)
                }
                content(width: max(0, geometry.size.width))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(width: max(0, geometry.size.width), height: max(0, geometry.size.height), alignment: .topLeading)
            .clipped()
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func relationBackBar(_ source: DesktopResourceReference) -> some View {
        let path = workspace.relationBreadcrumb
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button(action: workspace.navigateBackInInspector) {
                    Label(studioText("返回上一级"), systemImage: "chevron.left")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .fixedSize()
                .help(studioText("返回 \(source.name)"))
                .keyboardShortcut("[", modifiers: .command)
                .accessibilityLabel(studioText("返回 \(source.name)"))
                .accessibilityIdentifier("desktopRelationDetailBack")
                Text(path)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(path)
                    .accessibilityIdentifier("desktopRelationDetailPath")
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            Divider()
        }
    }

    @ViewBuilder private func content(width: CGFloat) -> some View {
        if workspace.isShowingBatchArchive {
            DesktopBatchArchiveInspector(workspace: workspace, archive: workbench.batchLogArchive)
        } else if let inspection = workspace.relationInspection {
            inspectionContent(inspection, from: .relation, width: width)
        } else if let inspection = workspace.foundInspection {
            inspectionContent(inspection, from: .finder, width: width)
        } else if let request = workspace.xrayRequest {
            if let row = workspace.xrayRow {
                DesktopInspector(workspace: workspace, workbench: workbench, row: row,
                                 connection: request.connection, width: width, isListSelection: false)
                    .id(row.id)
            } else if let issue = workspace.xrayIssue {
                Text(issue).textSelection(.enabled).padding(12)
            } else {
                ProgressView().controlSize(.small)
            }
        } else if workspace.isShowingCustomResources {
            if let inspection = workspace.catalogInspection {
                catalogContent(inspection, width: width)
                    .id(inspection.id)
            } else {
                DesktopCatalogInspectorGuide(workspace: workspace)
            }
        } else if workspace.hasResourceBrowser, workspace.resourceGuideHasMatches,
                  let row = workspace.selectedRow, let connection = workspace.connection {
            if row.reference.kind.hasClusterWorkbench, !workspace.batchMode,
               [.overview, .yaml, .describe, .events].contains(workspace.inspectorTab) {
                DesktopClusterInspector(workspace: workspace, workbench: workbench, row: row, connection: connection,
                                        width: width)
                    .id(row.reference)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    if row.reference.kind.hasClusterWorkbench, !workspace.batchMode {
                        Button(studioText("返回资源详情"), systemImage: "chevron.left") {
                            workspace.inspectSelection(tab: .overview)
                        }
                        .buttonStyle(.link).padding(8)
                    }
                    DesktopInspector(workspace: workspace, workbench: workbench, row: row, connection: connection, width: width)
                        .id(row.id)
                }
            }
        } else if workspace.hasResourceBrowser {
            let state = workspace.resourceGuidanceState(hasMatches: workspace.resourceGuideHasMatches)
            guideCard(workspace.kind.inspectorGuidance, state: state,
                      detail: workspace.kind.inspectorGuidanceDetail(for: state))
        } else {
            ContentUnavailableView(studioText("选择资源"), systemImage: "sidebar.right",
                                   description: Text(studioText("在列表中选中一条资源查看详情。")))
        }
    }

    private func guideCard(_ guide: DesktopInspectorGuidance, state: DesktopInspectorGuidanceState,
                           detail: String? = nil) -> some View {
        DesktopInspectorGuidanceView(guide: guide, state: state, stateDetail: detail)
            .inspectorGuidancePlacement(for: state)
    }

    @ViewBuilder private func catalogContent(_ inspection: DesktopCatalogInspection, width: CGFloat) -> some View {
        if let row = inspection.specializedRow {
            DesktopInspector(workspace: workspace, workbench: workbench, row: row, connection: inspection.connection,
                             width: width, isListSelection: false)
        } else {
            DesktopCustomResourceInspector(target: inspection.target, connection: inspection.connection,
                                           eventNamespace: inspection.namespace, workbench: workbench,
                                           allowEditing: inspection.allowEditing, selectedTab: $workspace.inspectorTab,
                                           onEdit: { row, mode in workspace.presentCustomResourceMutation(for: row, mode: mode) })
        }
    }

    private func inspectionContent(_ inspection: DesktopResourceInspection, from source: DesktopInspectionSource, width: CGFloat) -> some View {
        let key = inspection.loadKey(revision: workspace.revision)
        return Group {
            if let row = inspection.row {
                DesktopInspector(workspace: workspace, workbench: workbench, row: row, connection: inspection.connection, width: width,
                                 isListSelection: false, inspectionRevision: inspection.loadedRevision)
                    .id(inspection.id)
            } else if let issue = inspection.issue {
                ContentUnavailableView {
                    Label(studioText(source == .relation ? "无法打开关联资源" : "读取失败"), systemImage: "exclamationmark.triangle")
                } description: {
                    Text(issue).textSelection(.enabled)
                } actions: {
                    Button(studioText("重试")) { workspace.retryInspection(from: source) }
                }
            } else {
                ProgressView(studioText("正在读取资源…"))
            }
        }
        .task(id: key) { await workspace.loadInspection(inspection, from: source, revision: key.revision) }
    }
}

extension DesktopWorkspace {
    fileprivate var resourceGuideHasMatches: Bool {
        if kind.hasClusterWorkbench, !batchMode, let clusterListHasMatches { return clusterListHasMatches }
        return !visibleRows.isEmpty
    }

    func resourceGuidanceState(hasMatches: Bool) -> DesktopInspectorGuidanceState {
        guard connection != nil else { return .noContext }
        if let issue = inventoryAccess.authenticationIssue { return .unavailable(issue) }
        if !hasMatches, resourceListAccessDenied {
            return .permissionDenied(listError ?? studioText("权限不足"))
        }
        if !hasMatches, let issue = listError {
            if DesktopAccessDenial(diagnostic: issue) == .forbidden { return .permissionDenied(issue) }
            return .unavailable(issue)
        }
        if hasMatches { return .ready }
        if shouldShowListLoadingPlaceholder || updatedAt == nil { return .loading }
        return rows.isEmpty && labelSelector.isEmpty ? .empty : .filtered
    }
}

extension DesktopResourceKind {
    func inspectorGuidanceDetail(for state: DesktopInspectorGuidanceState) -> String? {
        guard self == .events, state == .filtered else { return nil }
        return studioText("扩大时间范围，或调整筛选后再选择事件。")
    }

    var inspectorGuidance: DesktopInspectorGuidance {
        switch self {
        case .pods:
            guide("选择一个 Pod",
                  what: "Pod 是 Kubernetes 中运行一个或多个容器的基本单元。",
                  can: "查看容器状态、重启原因、事件和日志，定位启动或运行问题。",
                  start: "点选列表中的 Pod。")
        case .deployments:
            guide("选择一个 Deployment",
                  what: "Deployment 管理无状态应用的副本和发布。",
                  can: "检查就绪副本、发布进度和修订，追踪关联的 ReplicaSet 与 Pod。",
                  start: "点选应用，先查看概览和发布状态。")
        case .replicasets:
            guide("选择一个 ReplicaSet",
                  what: "ReplicaSet 维持一组 Pod 的目标副本数，通常由 Deployment 管理。",
                  can: "查看副本状态、控制器归属和关联 Pod。",
                  start: "点选一条 ReplicaSet，查看它管理的 Pod。")
        case .statefulsets:
            guide("选择一个 StatefulSet",
                  what: "StatefulSet 为有状态应用的 Pod 提供稳定的身份和有序更新。",
                  can: "查看副本状态、关联 Pod 和事件，定位实例或存储问题。",
                  start: "点选应用，先核对期望与实际副本数。")
        case .daemonsets:
            guide("选择一个 DaemonSet",
                  what: "DaemonSet 在符合条件的节点上各运行一个 Pod。",
                  can: "检查调度覆盖、就绪数量和相关事件。",
                  start: "点选一条 DaemonSet，从覆盖范围和就绪状态开始。")
        case .jobs, .cronjobs:
            guide("选择一个计划或 Job",
                  what: "CronJob 定义定期计划，Job 记录一次或一批任务的运行。",
                  can: "核对计划、调度时间和 Job 结果，打开关联 Pod 或本地归档排查失败。",
                  start: "点选 CronJob 查看计划，或展开计划后点选一次运行。")
        case .services:
            guide("选择一个 Service",
                  what: "Service 为一组后端提供稳定的网络访问入口。",
                  can: "核对端口、选择器和后端就绪情况，定位连接问题。",
                  start: "点选一个 Service，先核对端口和后端。")
        case .ingresses:
            guide("选择一个 Ingress",
                  what: "Ingress 按域名与路径把 HTTP 和 HTTPS 流量转发到 Service。",
                  can: "查看路由规则、TLS 引用和后端 Service。",
                  start: "点选一个 Ingress，从要检查的域名或路径开始。")
        case .persistentvolumeclaims:
            guide("选择一个 PVC",
                  what: "PVC 是应用向集群申请持久存储的请求。",
                  can: "查看绑定状态、容量、存储类和使用方。",
                  start: "点选一个 PVC，先确认绑定状态和卷名称。")
        case .configmaps:
            guide("选择一个 ConfigMap",
                  what: "ConfigMap 为应用提供非敏感配置。",
                  can: "查看配置键、数据和引用该配置的工作负载。",
                  start: "点选一个 ConfigMap，查看数据或引用。")
        case .secrets:
            guide("选择一个 Secret",
                  what: "Secret 保存应用需要的凭据、证书等敏感配置。",
                  can: "查看类型、键名和引用关系。",
                  start: "点选一个 Secret，先核对类型和键名。")
        case .nodes:
            guide("选择一个节点",
                  what: "节点是运行 Kubernetes 工作负载的机器。",
                  can: "查看就绪和调度状态、资源用量、Pod 和标签。",
                  start: "点选列表中的节点，先查看资源用量和调度状态。")
        case .namespaces:
            guide("选择一个命名空间",
                  what: "命名空间为一组 Kubernetes 资源划分逻辑范围。",
                  can: "检查命名空间状态、标签、配额用量与相关事件。",
                  start: "点选命名空间，进入「配额」查看限额和当前用量。")
        case .events:
            guide("选择一条事件",
                  what: "事件记录控制器、调度器等组件报告的变化和异常。",
                  can: "查看消息、发生时间、重复次数和关联对象。",
                  start: "点选时间线或表格中的事件，先看消息和关联对象。")
        case .horizontalpodautoscalers:
            guide("选择一个 HPA",
                  what: "HPA 按指标自动调整目标工作负载的副本数。",
                  can: "比较当前与目标指标，检查副本范围、控制器条件和伸缩记录。",
                  start: "点选一个 HPA，先核对指标与目标工作负载。")
        case .serviceaccounts:
            guide("选择一个 ServiceAccount",
                  what: "ServiceAccount 是命名空间中供工作负载使用的身份。",
                  can: "查看关联绑定和角色，追踪权限来源。",
                  start: "点选一个 ServiceAccount，查看关联的权限资源。")
        case .roles:
            guide("选择一个 Role",
                  what: "Role 定义命名空间内允许执行的操作。",
                  can: "查看规则包含的 API 组、资源和操作，追踪关联绑定。",
                  start: "点选一个 Role，先核对规则及生效范围。")
        case .rolebindings:
            guide("选择一个 RoleBinding",
                  what: "RoleBinding 将 Role 或 ClusterRole 授予某个命名空间内的主体。",
                  can: "查看绑定的主体和角色引用，核对授权来源。",
                  start: "点选一个 RoleBinding，核对主体与引用的角色。")
        case .clusterroles:
            guide("选择一个 ClusterRole",
                  what: "ClusterRole 定义可在集群范围使用或由命名空间绑定引用的权限规则。",
                  can: "查看规则与关联绑定，判断权限可能在哪些范围被授予。",
                  start: "点选一个 ClusterRole，从规则和关联绑定开始。")
        case .clusterrolebindings:
            guide("选择一个 ClusterRoleBinding",
                  what: "ClusterRoleBinding 将 ClusterRole 的权限授予集群范围内的主体。",
                  can: "查看绑定的主体和所引用的 ClusterRole。",
                  start: "点选一个 ClusterRoleBinding，核对授权的主体与角色。")
        case .discovered:
            guide("选择一个 API 资源实例",
                  what: "这里列出此 API 类型在当前范围内的 Kubernetes 资源。",
                  can: "查看实例的状态、元数据和原始 YAML。",
                  start: "点选列表中的一个实例。")
        }
    }

    private func guide(_ title: StudioMessage, what: StudioMessage, can: StudioMessage, start: StudioMessage) -> DesktopInspectorGuidance {
        .init(title: studioText(title), icon: symbol, what: studioText(what), can: studioText(can), start: studioText(start))
    }
}
