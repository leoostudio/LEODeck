import AppKit
import SwiftUI

extension DesktopInspector {
    struct PodPresentation {
        var showsEvents = false
        var showsRelations = false
        var output: DesktopInspectorTab?
        var containers: [String: Bool] = [:]
        var troubleshooting = false
    }

    func podHeader(_ pod: PodResult) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            workloadHeading(symbol: "shippingbox", tint: palette.reference, scope: podScope) {
                Menu {
                    DesktopPodActions(workspace: workspace, row: row, pod: pod, connection: connection, copy: copy)
                } label: {
                    Label(studioText("Pod 操作"), systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help(studioText("Pod 操作"))
                .accessibilityLabel(studioText("Pod 操作"))
                .accessibilityIdentifier("desktopInspectorActions")
            }
            podSummary(pod)
            let issue = workspace.podTerminalLaunchIssue(for: row, in: connection)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { podHeaderActions(pod, issue: issue) }.fixedSize()
                VStack(alignment: .leading, spacing: 5) { podHeaderActions(pod, issue: issue) }
            }
            if let issue {
                Text(issue).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).help(issue)
            }
        }
        .controlSize(.small)
    }

    private func podSummary(_ pod: PodResult) -> some View {
        let readinessWidth: CGFloat = 96
        let restartsWidth: CGFloat = 72
        let spacing: CGFloat = 10
        let state = DesktopPodState(row)
        let readiness = pod.ready.isEmpty || state == .completed ? nil : pod.ready
        let status = podMetricValue(studioText("状态")) {
            DesktopPodStatusMark(state: state, detail: row.presentationStatus.title, showsLabel: true)
                .minimumScaleFactor(1)
                .accessibilityIdentifier("desktopOverviewResourceStatus")
        }
        let ready = podMetricValue(studioText("容器就绪")) {
            Text(readiness ?? "—").lineLimit(1)
                .accessibilityLabel(readiness ?? studioText("就绪不适用"))
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("desktopOverviewPodReadiness")
        let restarts = podMetricValue(studioText("重启次数")) {
            Text(pod.restartCount.formatted()).lineLimit(1)
                .foregroundStyle(pod.restartCount > 0 ? palette.warning : palette.ink)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("desktopOverviewPodRestarts")

        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .lastTextBaseline, spacing: spacing) {
                status.fixedSize(horizontal: true, vertical: false)
                ready.frame(width: readinessWidth, alignment: .leading)
                restarts.frame(width: restartsWidth, alignment: .leading)
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: spacing) {
                status
                HStack(alignment: .lastTextBaseline, spacing: spacing) {
                    ready
                    restarts
                }
                .frame(maxWidth: 2 * readinessWidth + spacing, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(palette.well.opacity(0.65), in: .rect(cornerRadius: 8))
    }

    private struct PodHeaderAction: View {
        let title: String
        let symbol: String
        let hint: String
        let enabled: Bool
        let action: () -> Void
        @FocusState private var focused: Bool

        var body: some View {
            Button(title, systemImage: symbol, action: action)
                .buttonStyle(Style(focused: focused))
                .focusable(enabled)
                .focused($focused)
                .focusEffectDisabled()
                .onKeyPress(keys: [.space, .return], phases: .down) { _ in
                    guard enabled, focused else { return .ignored }
                    action()
                    return .handled
                }
                .disabled(!enabled)
                .help(hint)
        }

        private struct Style: ButtonStyle {
            let focused: Bool
            @Environment(\.isEnabled) private var enabled
            @Environment(\.colorScheme) private var scheme
            @Environment(\.colorSchemeContrast) private var contrast
            @State private var hovered = false

            func makeBody(configuration: Configuration) -> some View {
                let palette = WorkbenchPalette(scheme: scheme)
                let shape = RoundedRectangle(cornerRadius: 7)
                let highlighted = enabled && focused
                let interactionOpacity = !enabled ? 0 : configuration.isPressed ? 0.13 : hovered ? 0.07 : 0
                return configuration.label
                    .font(.callout.weight(.medium))
                    .foregroundStyle(enabled ? palette.ink : palette.muted)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 28)
                    .background(enabled ? palette.well : palette.surface, in: shape)
                    .overlay {
                        shape.fill(palette.ink.opacity(interactionOpacity))
                            .allowsHitTesting(false)
                    }
                    .overlay {
                        let border = contrast == .increased ? palette.muted : palette.border
                        shape.strokeBorder(highlighted ? palette.reference : border, lineWidth: highlighted ? 2 : 1)
                            .allowsHitTesting(false)
                    }
                    .contentShape(shape)
                    .onHover { hovered = $0 }
            }
        }
    }

    private var hasGuidedDiagnosis: Bool {
        workspace.hasResourceBrowser && CrashExit(row) != nil &&
            (workspace.crashLoop == nil || workspace.crashLoop?.scope.pod == row.reference)
    }

    @ViewBuilder private func podHeaderActions(_ pod: PodResult, issue: String?) -> some View {
        let canOpenLog = workspace.canOpenLog(row)
        if request.overviewWarning {
            if hasGuidedDiagnosis && workspace.crashLoop == nil {
                Button {
                    workspace.startCrashLoop(row, in: connection)
                } label: {
                    Label(studioText("开始排查"), systemImage: "stethoscope")
                }
                .buttonStyle(.borderedProminent).controlSize(.small)
                .accessibilityIdentifier("desktopStartCrashLoop")
                #if DESKTOP_GUI_REGRESSION
                .background { DesktopGUIRegression.probe(.crashEntry) { workspace.startCrashLoop(row, in: connection) } }
                #endif
            } else if let previous = previousLogContainer(pod), canOpenLog {
                Button {
                    workspace.openLog(row, container: previous, previous: true)
                } label: {
                    Label(studioText("查看上次日志"), systemImage: "clock.arrow.circlepath")
                }
                .buttonStyle(.borderedProminent)
                .help(previous)
                .accessibilityIdentifier("desktopInspectorOpenPreviousPodLog")
            } else {
                Button { workspace.inspectorTab = .events } label: {
                    Label(studioText("查看事件"), systemImage: "list.bullet.rectangle")
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("desktopInspectorPrimaryEvents")
            }
        }
        PodHeaderAction(title: studioText("查看日志"), symbol: "doc.text",
                        hint: studioText(canOpenLog ? "查看日志" : "容器日志不可用"), enabled: canOpenLog) {
            workspace.openLog(row, container: pod.defaultContainer ?? pod.containers.first?.name)
        }
        .accessibilityIdentifier("desktopInspectorOpenPodLog")
        if !request.overviewWarning || issue == nil {
            PodHeaderAction(title: studioText("进入容器"), symbol: "terminal",
                            hint: issue ?? studioText("在底部容器终端打开 Shell"),
                            enabled: issue == nil && workspace.pendingPodTerminal == nil) {
                workspace.enterPod(row, in: connection)
            }
            .accessibilityIdentifier("desktopEnterPod")
        }
    }

    private func previousLogContainer(_ pod: PodResult) -> String? {
        if let failure = CrashExit(row) { return failure.previous?.container }
        return pod.containers.first { $0.name == pod.health?.blockingContainer && $0.restarts > 0 }?.name
    }

    private var podScope: String {
        ["Pod", row.namespace, connection.context.name].filter { !$0.isEmpty }.joined(separator: " / ")
    }

    private enum PodSection: Hashable { case resources, conditions, events, references, raw }

    private func podFacts(_ pod: PodResult) -> DesktopAIFocus.PodFacts {
        let content = matchesLoadedRequest ? activeContent : nil
        let warning = content.flatMap { $0.isPreview ? nil : $0.events.first(where: \.warning) }
        let issue = DesktopPodTroubleshooting(pod: pod, nodeAssigned: row.node?.isEmpty == false, recentWarning: warning)?.issue
        return .init(resource: row.reference, version: row.resourceVersion, revision: workspace.revision,
                     access: content?.eventsAccess, issue: issue, hasSample: content?.podMetric?.applies(to: row) == true)
    }

    func podOverview(_ pod: PodResult) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if request.overviewWarning { podAttention(pod, proxy: proxy) }
                    podBasics(pod)
                    podLocation(pod)
                    podPorts(pod)
                    podResources(pod).id(PodSection.resources)
                    podConditions(pod).id(PodSection.conditions)
                        .simultaneousGesture(TapGesture().onEnded { workspace.aiFocus.focus(.conditions, in: row.reference) })
                    podEventsSection.id(PodSection.events)
                    podRelationsSection.id(PodSection.references)
                    metadata("Labels", row.labels)
                    metadata("Annotations", row.annotations)
                    podRawSection.id(PodSection.raw)
                }
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("desktopPodInspectorDetails")
            .onChange(of: podDetail.showsEvents) { _, expanded in
                workspace.aiFocus.focus(.events, in: row.reference, expanded: expanded)
            }
            .onChange(of: podDetail.showsRelations) { _, expanded in
                workspace.aiFocus.focus(.references, in: row.reference, expanded: expanded)
            }
            .onChange(of: podFacts(pod), initial: true) { _, facts in
                workspace.aiFocus.podFacts = facts
            }
            .onChange(of: podDetail.output) { _, format in
                workspace.aiFocus.focusOutput(format, in: row.reference)
            }
            .onChange(of: workspace.aiFocus.jump, initial: true) { _, jump in
                guard let jump, jump.source == row.reference else { return }
                workspace.aiFocus.jump = nil
                switch jump.section {
                case .summary:
                    podDetail.output = nil
                    proxy.scrollTo(PodSection.conditions, anchor: .top)
                case .conditions:
                    if let key = row.blockingCondition, pod.conditions.contains(where: { $0.type == key }) {
                        proxy.scrollTo("condition-" + key, anchor: .top)
                    } else { proxy.scrollTo(PodSection.conditions, anchor: .top) }
                case .resources:
                    if let name = row.pendingInitContainer?.name ?? CrashExit(row)?.container ?? pod.health?.blockingContainer,
                       pod.containers.contains(where: { $0.name == name }) {
                        podDetail.containers[name] = true
                        proxy.scrollTo("container-" + name, anchor: .top)
                    } else { proxy.scrollTo(PodSection.resources, anchor: .top) }
                case .references:
                    podDetail.showsRelations = true
                    proxy.scrollTo(PodSection.references, anchor: .top)
                default: break
                }
            }
            .onChange(of: workspace.foundInspection?.focusPodResources, initial: true) { _, requested in
                guard requested == true, let target = workspace.foundInspection,
                      target.connection == connection, target.target == row.reference else { return }
                workspace.foundInspection?.focusPodResources = false
                if let container = CrashExit(row)?.container ?? pod.health?.blockingContainer {
                    podDetail.containers[container] = true
                }
                proxy.scrollTo(PodSection.resources, anchor: .top)
                #if DESKTOP_GUI_REGRESSION
                DesktopGUIRegression.didFocusPodResources(row.reference)
                #endif
            }
            .onChange(of: workspace.inspectorTab, initial: true) { _, target in
                switch target {
                case .events: revealPodEvents(proxy)
                case .yaml, .describe:
                    workspace.aiFocus.focusOutput(target, in: row.reference)
                    podDetail.output = target
                    proxy.scrollTo(PodSection.raw, anchor: .top)
                default: return
                }
                workspace.inspectorTab = .overview
            }
        }
    }

    private func podBasics(_ pod: PodResult) -> some View {
        let primary = pod.primaryApplicationContainer
        let image = primary?.declaredImage
        let created = DesktopCronJobTiming.timestamp(row.created)
        return detailSection(studioText("基本信息"), symbol: "info.circle") {
            if workspace.shows(.aiAssistant), let comparison = workspace.imageComparison(for: row) {
                DesktopLocalGuide(label: studioText("比较镜像标识"), lines: comparison)
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
                if pod.applicationContainers.count > 1, let primary {
                    podFact(studioText("主应用容器")) { Text(primary.name).textSelection(.enabled) }
                }
                podFact(studioText("镜像标签 / 摘要")) { Text(image?.compactVersion ?? "—").help(image?.digest ?? image?.tag ?? "") }
                podFact(studioText("镜像地址")) { Text(image?.fullName ?? "—").foregroundStyle(palette.configuration).textSelection(.enabled) }
                podFact(studioText("创建时间")) {
                    Text(created?.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute().second().locale(locale))
                         ?? (row.created.isEmpty ? "—" : row.created))
                        .textSelection(.enabled).help(row.created)
                }
                podFact(studioText("存续时间")) {
                    if let created {
                        TimelineView(.periodic(from: .now, by: 60)) { context in
                            let duration = (created..<max(created, context.date)).formatted(
                                .components(style: .abbreviated, fields: [.day, .hour, .minute]).locale(locale))
                            Text(duration)
                        }
                    } else { Text("—") }
                }
            }
        }
    }

    private var podWorkload: DesktopResourceReference? {
        let content = activeContent
        if content?.request.podRelations == true {
            let discovered = content?.relations.links.first { $0.label == "上级资源" && $0.target.kind == .deployments }?.target
            return discovered ?? row.controllerOwner
        }
        return content?.podDeployment ?? DesktopPodGroup.owner(for: row, replicaSets: isListSelection ? workspace.podReplicaSets : [:])
    }

    private func podLocation(_ pod: PodResult) -> some View {
        detailSection(studioText("运行位置"), symbol: "point.3.connected.trianglepath.dotted") {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
                podFact(studioText("节点")) {
                    if let node = row.node, !node.isEmpty {
                        resourceLinkValue(.init(kind: .nodes, name: node, namespace: "", uid: nil))
                    } else { Text(pod.phase == "Pending" ? studioText("待调度") : "—").foregroundStyle(.secondary) }
                }
                podFact("Pod IP") {
                    if pod.addresses.isEmpty {
                        Text(pod.phase == "Pending" ? studioText("待分配") : "—").foregroundStyle(.secondary)
                    } else {
                        Text(pod.addresses.joined(separator: "\n")).foregroundStyle(palette.network).textSelection(.enabled)
                    }
                }
                podFact(studioText("所属工作负载")) {
                    if let podWorkload { resourceLinkValue(podWorkload, qualified: true) }
                    else { Text("—").foregroundStyle(.secondary) }
                }
                podFact(studioText("上级控制器")) {
                    if let direct = row.controllerOwner { resourceLinkValue(direct, qualified: true) }
                    else { Text(pod.controllerDisplayName ?? "—").foregroundStyle(.secondary).textSelection(.enabled) }
                }
            }
        }
    }

    private func podResources(_ pod: PodResult) -> some View {
        detailSection(studioText("资源需求与容器"), symbol: "cpu") {
            if let budget = row.podResources, !budget.requests.title.isEmpty || !budget.limits.title.isEmpty {
                Text(studioText("Pod 级资源配置")).font(.callout.weight(.semibold))
                resourceBudget(budget.requests, limits: budget.limits)
            }
            if let metric = podMetric, !metric.total.title.isEmpty {
                detailCaption(studioText("当前用量"), metric.total.title)
            }
            if pod.containers.isEmpty { Text(studioText("暂无容器")).font(.caption).foregroundStyle(.secondary) }
            ForEach(pod.containers) { container in
                podContainerCard(container).id("container-" + container.name)
            }
        }
        .accessibilityIdentifier("desktopPodContainers")
    }

    private func podPorts(_ pod: PodResult) -> some View {
        let issue = workspace.podOperationIssue(for: row, in: connection)
        return detailSection(studioText("声明端口"), symbol: "network") {
            if workspace.shows(.aiAssistant), !pod.declaredPorts.isEmpty {
                DesktopLocalGuide(label: studioText("检查转发目标"), lines: [
                    studioText("先确认容器、协议与目标端口。声明不保证正在监听，未声明也不表示没有监听。")
                ] + pod.declaredPorts.map { "\($0.container) · \($0.number)/\($0.transport)" })
            }
            if pod.declaredPorts.isEmpty {
                Text(studioText("Pod 未声明端口。"))
                    .font(.caption).foregroundStyle(.secondary)
                Button(studioText("手动转发…")) { workspace.presentPodForward(row, in: connection) }
                    .buttonStyle(.link).disabled(issue != nil)
                    .help(issue ?? studioText("手动转发…"))
            }
            ForEach(pod.declaredPorts) { port in
                if port.canForward {
                    Button { workspace.presentPodForward(row, in: connection, port: port) } label: {
                        podPortLabel(port, action: studioText("转发…"))
                    }
                    .buttonStyle(.bordered).disabled(issue != nil)
                    .help(issue ?? studioText("预选此端口进行转发"))
                    .accessibilityIdentifier("desktopPodForward-\(port.container)-\(port.number)")
                } else {
                    podPortLabel(port, action: studioText("不可转发"))
                }
            }
        }
        .accessibilityIdentifier("desktopPodDeclaredPorts")
    }

    private func podPortLabel(_ port: PodResult.DeclaredPort, action: String) -> some View {
        HStack(spacing: 8) {
            Text("\(port.number)/\(port.transport)").font(.callout.monospaced().weight(.medium)).fixedSize()
            Text([port.name, port.container].compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            Spacer(minLength: 0)
            Text(action).font(.caption).foregroundStyle(port.canForward ? palette.reference : palette.muted).fixedSize()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func podConditions(_ pod: PodResult) -> some View {
        detailSection(studioText("Pod 条件"), symbol: "checklist") {
            if workspace.shows(.aiAssistant), let key = row.blockingCondition, row.readinessGates.contains(key) {
                DesktopLocalGuide(label: key, lines: [studioText("就绪门控未满足或尚未上报。先核对设置该条件的控制器。")])
            }
            if pod.conditions.isEmpty {
                Text(studioText("暂无 Pod 条件")).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(pod.conditions) { condition in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(condition.type).font(.caption.monospaced().weight(.medium))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        let color = condition.status == "True" ? palette.positive : condition.status == "False" ? palette.warning : palette.muted
                        Label(condition.status, systemImage: condition.status == "True" ? "checkmark.circle" : condition.status == "False" ? "exclamationmark.circle" : "questionmark.circle")
                            .font(.caption.monospaced()).foregroundStyle(color).fixedSize()
                    }
                    if let reason = condition.reason, !reason.isEmpty {
                        Text(reason).font(.caption.weight(.medium)).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    if let message = condition.message, !message.isEmpty {
                        Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                .id("condition-" + condition.type)
                .accessibilityElement(children: .contain)
            }
        }
    }

    private func podFact<Value: View>(_ title: String, @ViewBuilder value: () -> Value) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            value().font(.callout.monospaced()).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var podEventsSection: some View {
        DisclosureGroup(isExpanded: $podDetail.showsEvents) {
            inlineEventTimeline(warningsOnly: $warningsOnly, expandedEvents: $expandedEvents).padding(.top, 7)
                .simultaneousGesture(TapGesture().onEnded {
                    if case .warning(let id) = workspace.aiFocus.section?.value, expandedEvents.contains(id) {
                        workspace.aiFocus.log = nil
                    } else {
                        workspace.aiFocus.focus(.events, in: row.reference)
                    }
                })
        } label: {
            sectionTitle(studioText("事件"), symbol: "clock.arrow.circlepath")
        }
    }

    private var podRelationsSection: some View {
        DisclosureGroup(isExpanded: $podDetail.showsRelations) {
            VStack(alignment: .leading, spacing: 8) {
                if isListSelection {
                    Button { workspace.openXRay(row) } label: {
                        Label(studioText("展开依赖树"), systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    .accessibilityIdentifier("desktopOpenXRay")
                }
                if let content = activeContent, content.request.podRelations {
                    if let issue = content.relations.issue ?? content.podRelationsError ?? content.error { errorLabel(issue) }
                    let links = content.relations.links.filter {
                        $0.label != "运行节点" && !($0.label == "上级资源" && ($0.target == row.controllerOwner || $0.target == podWorkload))
                    }
                    if links.isEmpty && content.relations.issue == nil && content.podRelationsError == nil && content.error == nil {
                        emptyInventory("没有关联资源", preview: content.isPreview)
                    }
                    let groups = Dictionary(grouping: links, by: \.label)
                    ForEach(groups.keys.sorted(), id: \.self) { label in
                        sectionTitle(StudioTranslations.lookup(label))
                        ForEach(groups[label] ?? []) { link in
                            relationRow(link.target, color: DesktopRelationCategory(label: label).color(in: palette))
                        }
                    }
                } else {
                    ProgressView(studioText("正在读取…")).controlSize(.small)
                }
            }
            .padding(.top, 7)
        } label: {
            sectionTitle(studioText("关联资源"), symbol: "link")
        }
    }

    private var podRawSection: some View {
        DisclosureGroup(isExpanded: Binding(get: { podDetail.output != nil }, set: { podDetail.output = $0 ? .yaml : nil })) {
            if let format = podDetail.output {
                VStack(alignment: .leading, spacing: 8) {
                    Picker(studioText("输出格式"), selection: Binding(get: { format }, set: { podDetail.output = $0 })) {
                        Text("YAML").tag(DesktopInspectorTab.yaml)
                        Text(DesktopInspectorTab.describe.title()).tag(DesktopInspectorTab.describe)
                    }
                    .pickerStyle(.segmented).labelsHidden().controlSize(.small)
                    .accessibilityIdentifier("desktopInspectorOutputFormat")
                    rawOutput(format)
                }
                .padding(.top, 5)
            }
        } label: {
            sectionTitle(studioText("原始信息"), symbol: "doc.text")
        }
    }

    private func revealPodEvents(_ proxy: ScrollViewProxy) {
        workspace.aiFocus.focus(.events, in: row.reference)
        podDetail.showsEvents = true
        proxy.scrollTo(PodSection.events, anchor: .top)
    }

    private func podContainerState(_ container: PodResult.Container) -> some View {
        let state = DesktopPodState(container: container)
        let status = container.presentationStatus.title
        return HStack(spacing: 7) {
            DesktopPodStatusMark(state: state, detail: status == "Running" && state == .ready ? nil : status, showsLabel: true)
                .font(.caption.weight(.medium))
            if container.restarts > 0 {
                let count = container.restarts.formatted()
                Label(count, systemImage: "arrow.counterclockwise")
                    .font(.caption.monospacedDigit()).foregroundStyle(palette.warning).fixedSize()
                    .accessibilityLabel(studioText("重启 \(count)"))
            }
        }
    }

    private func podAttention(_ pod: PodResult, proxy: ScrollViewProxy) -> some View {
        let warning = activeContent?.events.first(where: \.warning)
        let container = pod.containers.first { $0.name == pod.health?.blockingContainer }
        let color = palette.color(for: row.presentationStatus.severity)
        return VStack(alignment: .leading, spacing: 6) {
            if let warning {
                Label(warning.name, systemImage: "exclamationmark.triangle").font(.callout.weight(.semibold)).foregroundStyle(color)
            } else if let guide = DesktopPodTroubleshooting(pod: pod, nodeAssigned: row.node?.isEmpty == false, recentWarning: nil) {
                Text(guide.instructions.meaning).font(.callout.weight(.medium)).foregroundStyle(color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let container {
                Label(container.name, systemImage: "shippingbox").font(.callout.weight(.medium)).textSelection(.enabled)
                if let termination = container.termination {
                    field(studioText("退出记录"), termination)
                }
            }
            if let message = warning.map({ $0.eventDetail?.message ?? $0.summary }), !message.isEmpty {
                Text(message).font(.callout).textSelection(.enabled)
            }
            if let observed = warning?.eventDetail?.lastObserved {
                Text(observed, style: .relative).font(.caption).foregroundStyle(.secondary)
            }
            if !hasGuidedDiagnosis, workspace.canDiagnose(row) {
                Button(studioText("AI 辅助诊断")) { workspace.diagnose(row, in: connection) }
                    .buttonStyle(.bordered).controlSize(.small)
                    .accessibilityIdentifier("desktopDiagnosePodIssue")
            }
            if hasGuidedDiagnosis && workspace.crashLoop == nil, let previous = CrashExit(row)?.previous, workspace.canOpenLog(row) {
                Button(studioText("查看上次日志")) { workspace.openLog(row, container: previous.container, previous: true) }
                    .buttonStyle(.link)
            }
            if hasGuidedDiagnosis || previousLogContainer(pod) != nil && workspace.canOpenLog(row) {
                Button { revealPodEvents(proxy) } label: {
                    Label(studioText("查看事件"), systemImage: "list.bullet.rectangle")
                }.buttonStyle(.bordered).controlSize(.small)
            }
            if !hasGuidedDiagnosis,
               let guide = DesktopPodTroubleshooting(pod: pod, nodeAssigned: row.node?.isEmpty == false, recentWarning: warning) {
                DisclosureGroup(isExpanded: $podDetail.troubleshooting) {
                    podTroubleshooting(guide, proxy: proxy)
                        .padding(.top, 8)
                } label: {
                    Text(studioText("查看排查步骤")).font(.callout.weight(.semibold))
                }
                .accessibilityIdentifier("desktopPodTroubleshootingToggle")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
        .accessibilityIdentifier("desktopPodRecentWarning")
    }

    private func podTroubleshooting(_ guide: DesktopPodTroubleshooting, proxy: ScrollViewProxy) -> some View {
        let instructions = guide.instructions
        return VStack(alignment: .leading, spacing: 12) {
            troubleshootingStep("这意味着什么", instructions.meaning)
            VStack(alignment: .leading, spacing: 4) {
                troubleshootingStep("先查哪里", instructions.firstCheck)
                switch guide.check {
                case .containers(let container):
                    Button(studioText("查看容器详情")) {
                        podDetail.containers[container] = true
                        proxy.scrollTo(PodSection.resources, anchor: .top)
                    }
                default:
                    Button(studioText("查看事件")) { revealPodEvents(proxy) }
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                troubleshootingStep("怎么确认恢复", instructions.recovery)
                Button(studioText("刷新 Pod 状态"), action: workspace.refresh)
            }
        }
        .buttonStyle(.link)
        .accessibilityIdentifier("desktopPodTroubleshootingSteps")
    }

    private func troubleshootingStep(_ title: StudioMessage, _ explanation: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(studioText(title)).font(.callout.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text(explanation).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func podContainerCard(_ container: PodResult.Container) -> some View {
        let resources = row.containerResources[container.name]
        return VStack(alignment: .leading, spacing: 7) {
            DisclosureGroup(isExpanded: Binding(get: {
                podDetail.containers[container.id] ?? (container.presentationStatus.severity == .failure)
            }, set: { expanded in
                podDetail.containers[container.id] = expanded
                workspace.aiFocus.focus(.resources, in: row.reference, expanded: expanded)
            })) {
                containerOverview(container).padding(.top, 6)
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        podContainerName(container)
                        Spacer(minLength: 0)
                        podContainerState(container)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 4) {
                        podContainerName(container)
                        podContainerState(container)
                    }
                }
            }
            let usage = podMetric?.containers.first { $0.name == container.name }?.usage
            resourceBudget(resources?.requests ?? .init(), limits: resources?.limits ?? .init(), usage: usage)
            if workspace.shows(.aiAssistant), let scope = DesktopUsageHistory.Scope(
                row: row, context: connection.context.name, container: container.name
            ) {
                DesktopUsageHistoryView(scope: scope, source: row.reference, focus: workspace.aiFocus,
                                        created: DesktopCronJobTiming.timestamp(row.created),
                                        requests: resources?.requests, limits: resources?.limits)
                    .id(scope).id(workspace.inventoryAccess.identity)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.well.opacity(0.55), in: .rect(cornerRadius: 7))
    }

    private func podContainerName(_ container: PodResult.Container) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(container.name).fontWeight(.semibold).lineLimit(2).truncationMode(.middle).help(container.name)
            Text(container.role).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func resourceBudget(_ requests: DesktopCompute, limits: DesktopCompute, usage: DesktopCompute? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            detailCaption(studioText("资源请求"), budgetDescription(requests, usage: usage))
            detailCaption(studioText("资源限制"), budgetDescription(limits, usage: usage))
        }
    }

    private func budgetDescription(_ budget: DesktopCompute, usage: DesktopCompute?) -> String {
        let title = budget.title
        guard !title.isEmpty else { return studioText("未配置") }
        let ratio = usage?.percentages(of: budget) ?? ""
        return ratio.isEmpty ? title : "\(title) (\(ratio))"
    }

    private func podMetricValue<Value: View>(_ title: String, @ViewBuilder value: () -> Value) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            value().font(.headline.monospacedDigit()).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var podMetric: DesktopPodMetric? { workspace.metrics(for: row) ?? activeContent?.podMetric }

    private func containerOverview(_ container: PodResult.Container) -> some View {
        let usage = podMetric?.containers.first { $0.name == container.name }?.usage
        return VStack(alignment: .leading, spacing: 6) {
            field(studioText("配置镜像"), container.image, color: palette.configuration)
            containerImageID(container.imageID)
            field(studioText("重启次数"), container.restarts.formatted())
            if let termination = container.termination { field(studioText("退出记录"), termination) }
            if let usage { Text(usage.title).monospacedDigit() }
            if workspace.canOpenLog(row) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { containerLogActions(container) }.fixedSize()
                    VStack(alignment: .leading, spacing: 5) { containerLogActions(container) }
                }
                .buttonStyle(.link)
            }
            if isListSelection && !workspace.readOnly { containerActions(container) }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func containerLogActions(_ container: PodResult.Container) -> some View {
        Button(studioText("查看日志")) { workspace.openLog(row, container: container.name) }
            .accessibilityIdentifier("desktopInspectorContainerLog-\(container.name)")
        if container.restarts > 0 {
            Button(studioText("查看上次日志")) { workspace.openLog(row, container: container.name, previous: true) }
                .accessibilityIdentifier("desktopInspectorContainerPreviousLog-\(container.name)")
        }
    }

    private func containerImageID(_ imageID: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(studioText("实际镜像 ID")).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            if let imageID {
                HStack(spacing: 6) {
                    Text(verbatim: imageID).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled).help(imageID)
                    Button { copy(imageID) } label: { Image(systemName: "document.on.document") }
                        .buttonStyle(.borderless)
                        .help(studioText("复制 imageID"))
                        .accessibilityLabel(studioText("复制 imageID"))
                        .accessibilityIdentifier("desktopPodContainerCopyImageID")
                }
            } else {
                Text(studioText("运行时尚未报告")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func containerActions(_ container: PodResult.Container) -> some View {
        Menu {
            ForEach(DesktopContainerOperation.allCases, id: \.self) { operation in
                Button(operation.title) { workspace.presentContainer(operation, for: row, container: container.name) }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .help(studioText("容器操作"))
        .accessibilityLabel(studioText("容器操作") + " · " + container.name)
    }
}
