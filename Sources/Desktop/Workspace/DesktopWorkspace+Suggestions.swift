import Combine
import Foundation
import Observation

/// Window-local view state. Never cache message bodies, raw log text or configuration values here.
@MainActor @Observable
final class DesktopAIFocus {
    enum Section: Hashable {
        case resources, conditions, events, references, revisions, addresses, endpoints, selectors, ports, summary, schedule, jobSource
        case usagePreview(UUID)
        case metadataField(key: String, label: Bool)
        case warning(DesktopResourceRow.ID)
    }
    var readingSession: UUID?
    var clusterList: DesktopClusterPage?
    var filterRequest: DesktopClusterPage.Request?
    var clusterTab: (source: DesktopResourceReference, tab: DesktopClusterPage.Tab)?
    struct ScaleHistory {
        let source: DesktopResourceReference
        let revision: Int
        let access: DesktopInventoryAccess.Stamp
        let reversals: Int
    }
    var scaleHistory: ScaleHistory?
    struct QuotaPreview {
        let id: String
        var extra = 1
    }
    var quotaPreview: QuotaPreview?
    var clusterJump: (source: DesktopResourceReference, tab: DesktopClusterPage.Tab)?
    struct Jump: Equatable {
        let id = UUID()
        let source: DesktopResourceReference
        let section: Section
    }
    struct Endpoints: Equatable {
        let resource: DesktopResourceReference
        let revision: Int
        var version: String?
        let access: DesktopInventoryAccess.Stamp?
        let failed: Bool
        let counts: DesktopResourceRelations.EndpointReadiness?
        let backend: DesktopResourceReference?
    }
    struct PodFacts: Equatable {
        let resource: DesktopResourceReference
        let version: String?
        let revision: Int
        let access: DesktopInventoryAccess.Stamp?
        let issue: DesktopPodTroubleshooting.Issue?
        let hasSample: Bool
    }
    struct Replica: Equatable {
        let deployment: DesktopResourceReference
        let version: String?
        let revision: Int
        let access: DesktopInventoryAccess.Stamp
        let current: DesktopResourceReference
    }
    struct Log: Equatable, Sendable {
        let id: UUID
        let output: UUID
        let container: String
        let previous: Bool
        let selection: NSRange?
        let state: PodLogConnectionState
        let empty: Bool
        let truncated: Bool
        var selectedSource: AILogEvidence.Selection?
    }
    var section: (source: DesktopResourceReference, value: Section)?
    var jump: Jump?
    struct EventJump: Equatable {
        let id = UUID()
        let source: DesktopResourceReference
        let event: DesktopResourceRow.ID
    }
    var eventJump: EventJump?
    var endpoints: Endpoints?
    var podFacts: PodFacts?
    var replica: Replica?
    var log: UUID? {
        didSet { if log != oldValue { readingSession = nil } }
    }
    var reportPreview: CrashExit?
    var visibleLog: Log?
    var group: DesktopGroupLogFocus?
    var pulse: DesktopPulseGuidance?
    var detail: DesktopPageDetail?
    var route: (source: DesktopResourceReference, rule: IngressConfiguration.Rule)?
    var raw: (source: DesktopResourceReference, format: DesktopInspectorTab)?
    let explainLog = PassthroughSubject<Log, Never>()
    let attachSelection = PassthroughSubject<Log, Never>()
    var dismissed: DesktopAIGuidance.Payload?

    func focus(_ value: Section, in source: DesktopResourceReference, expanded: Bool = true) {
        log = nil
        if expanded {
            raw = nil
            section = (source, value)
        } else if section?.source == source && section?.value == value {
            section = nil
        }
    }

    func focusRoute(_ rule: IngressConfiguration.Rule, in source: DesktopResourceReference) {
        log = nil
        raw = nil
        section = nil
        route = (source, rule)
    }

    func focusOutput(_ format: DesktopInspectorTab?, in source: DesktopResourceReference) {
        if let format {
            log = nil
            section = format == .rollout ? (source, .revisions) : nil
            raw = (source, format)
        } else if raw?.source == source {
            if raw?.format == .rollout && section?.source == source { section = nil }
            raw = nil
        }
    }

    func leaveDetail() {
        readingSession = nil
        clusterTab = nil
        scaleHistory = nil
        quotaPreview = nil
        clusterJump = nil
        section = nil
        detail = nil
        route = nil
        raw = nil
        jump = nil
        eventJump = nil
        endpoints = nil
        podFacts = nil
        replica = nil
        log = nil
        reportPreview = nil
        // Preserve the last resource dismissal across navigation. A changed UID
        // or changed visible evidence already produces a different payload.
        if dismissed?.source == nil { dismissed = nil }
    }

    func reset() {
        leaveDetail()
        dismissed = nil
        clusterList = nil
        filterRequest = nil
        visibleLog = nil
        group = nil
        pulse = nil
    }
}

/// Re-resolve the visible page at activation time. Neither a name nor a row index identifies an instance.
struct DesktopAIGuidance: Equatable {
    enum Action: Equatable {
        case retry, clearFilters, select(DesktopResourceReference), section(DesktopAIFocus.Section)
        case previous(CrashExit), related(DesktopResourceReference), diagnose(DesktopResourceReference)
        case explain(DesktopAIFocus.Log), changeInstance(DesktopAIFocus.Log)
        case investigation(CrashExit, CrashStep)
        case page(DesktopPageAction)
    }
    enum CrashStep: Equatable { case previousLog, compare, plan, verify, endpoints, review }
    struct Payload: Equatable {
        let source: DesktopResourceReference?
        let title: String
        var message: String
        var action: Action?
        var button: String?
        var question: String?
        var details: [String] = []
        var detailsTitle: String?
    }

    let identity: UUID
    let namespace: DesktopNamespace
    let filters: DesktopWorkspace.ListFilters?
    let clusterPage: DesktopClusterPage?
    let revision: Int
    let version: String?
    let item: Payload
}

extension DesktopWorkspace {
    var visiblePageSuggestion: DesktopAIGuidance? {
        guard let suggestion = pageSuggestion, suggestion.item != aiFocus.dismissed else { return nil }
        return suggestion
    }

    var pageSuggestion: DesktopAIGuidance? {
        guard !closed, !changingContext, shows(.aiAssistant), !showsAIWorkbench, connection != nil,
              !showingCommandHistory, !isShowingBatchArchive else { return nil }
        let item: DesktopAIGuidance.Payload?
        var version: String?
        if inventoryAccess.authenticationIssue != nil {
            guard hasResourceBrowser || isShowingPulse else { return nil }
            item = .init(source: nil, title: namespace.title, message: studioText("身份验证失败，请先核对当前环境。"))
        } else if let session = activeGroupPage {
            if let group = focusedGroup {
                item = groupSuggestion(group)
            } else {
                item = .init(source: nil, title: studioText("组日志"), message:
                    session.isInScope && groupLogAccessAllowed(for: session.groupOwners)
                    ? studioText("正在读取…") : studioText("权限不足"))
            }
        } else if let log = focusedLog {
            item = logSuggestion(log)
        } else if batchMode && hasResourceBrowser {
            item = markedPodSuggestion()
        } else if isInspectorVisible, hasResourceBrowser, showingCrashLoop, let crashLoop {
            guard matchesAIEnvironment(crashLoop.scope) else { return nil }
            item = crashSuggestion(crashLoop)
        } else if isInspectorVisible && hasInspectorContent {
            if let inspection = relationInspection ?? foundInspection {
                guard inspection.connection == connection, inspection.loadedRevision == revision,
                      inspection.issue == nil else { return nil }
            }
            guard let row = inspectedRow else { return nil }
            if foundInspection == nil, relationInspection == nil, xrayRequest == nil,
               listError != nil || !hasVisibleInventory || showingListSnapshot || resourceListAccessDenied {
                item = listSuggestion()
            } else {
                version = row.resourceVersion
                item = resourceSuggestion(row) ?? relationSuggestion(row)
            }
        } else if isShowingPulse {
            item = pulseSuggestion
        } else if let request = xrayRequest, let selected = xraySelection, xrayIssue == nil {
            item = treeSuggestion(root: request.root, selected: selected)
        } else {
            guard hasResourceBrowser, !panes.sessionPaneExpanded else { return nil }
            item = listSuggestion()
        }
        guard let item else { return nil }
        return .init(identity: inventoryAccess.identity, namespace: namespace,
                     filters: item.source == nil ? listFilters : nil,
                     clusterPage: item.source == nil ? currentClusterPage : nil,
                     revision: revision, version: version, item: item)
    }

    var aiPageTarget: DesktopResourceReference? {
        if !showsAIWorkbench {
            if activeGroupPage != nil || (batchMode && hasResourceBrowser) { return nil }
            if let log = focusedLog { return logs.first(where: { $0.id == log.id })?.target }
            if isInspectorVisible, showingCrashLoop, let crashLoop { return crashLoop.scope.pod }
        }
        return inspectedResource
    }

    private func selectedWarning(_ row: DesktopResourceRow) -> DesktopPageDetail.Warning? {
        guard aiFocus.section?.source == row.reference, case .warning(let id) = aiFocus.section?.value,
              !id.isEmpty, !id.contains("/"), let detail = aiFocus.detail, detail.source == row.reference,
              detail.version == row.resourceVersion, detail.revision == revision,
              detail.eventsAccess?.isVisible(in: inventoryAccess) == true,
              let selected = detail.selectedWarning, selected.id == id else { return nil }
        return selected
    }

    /// Resolve through the same visibility and access checks as the page guide.
    /// A hidden inspector or a background log can never select material for another session.
    func aiPageFocus(for scope: AIPodScope) -> AIPageFocus? {
        guard !showsAIWorkbench, !showingCommandHistory, !isShowingBatchArchive, activeGroupPage == nil,
              scope.mode == .resource, matchesAIEnvironment(scope),
              aiScope(for: scope.pod, connection: scope.connection) == scope else { return nil }
        func focus(_ source: AIPageFocus.Source, version: String? = nil) -> AIPageFocus {
            .init(target: scope.pod, source: source, generation: connectionGeneration, version: version)
        }
        if panes.sessionsVisible, sessionTab == .logs, let id = aiFocus.log {
            guard let session = logs.first(where: { $0.id == id }), session.target == scope.pod else { return nil }
            guard let log = focusedLog, log.container.isEmpty || session.containers.contains(log.container),
                  log.selectedSource.map({ $0.offset == session.aiSource.offset }) != false else { return focus(.unavailable) }
            return focus(.log(log))
        }
        guard isInspectorVisible, !batchMode else { return nil }
        if showingCrashLoop, let crashLoop, crashLoop.scope == scope { return focus(.container(crashLoop.exit.container)) }
        guard let row = inspectedRow, aiFocus.raw?.source != row.reference else { return nil }
        if let inspection = relationInspection ?? foundInspection {
            guard inspection.connection == scope.connection, inspection.loadedRevision == revision,
                  inspection.issue == nil else { return nil }
        } else if xrayRequest == nil {
            guard listError == nil, hasVisibleInventory, !showingListSnapshot, !resourceListAccessDenied else { return nil }
        }
        if row.reference.kind == .events {
            guard row.warning, row.eventDetail?.target == scope.pod,
                  pageSuggestion?.item.action == .diagnose(scope.pod) else { return nil }
            guard let uid = row.reference.uid, !uid.isEmpty else { return focus(.unavailable) }
            return focus(.warning(uid: uid, reason: row.eventDetail?.reason), version: row.resourceVersion)
        }
        guard row.reference == scope.pod else { return nil }
        let section = aiFocus.section?.source == scope.pod ? aiFocus.section?.value : nil
        if case .warning = section {
            guard let warning = selectedWarning(row) else { return focus(.unavailable) }
            return focus(.warning(uid: warning.id, reason: warning.reason), version: row.resourceVersion)
        }
        let title: String? = switch section {
        case .conditions: studioText("Pod 条件")
        case .resources: studioText("资源用量")
        case .events: studioText("事件")
        case .revisions: studioText("发布修订")
        case .endpoints: studioText("后端端点")
        case .ports: studioText("端口映射")
        default: [.events, .relations, .rollout].contains(inspectorTab) ? inspectorTab.title() : nil
        }
        return title.map { focus(.section($0), version: row.resourceVersion) }
    }

    func attachAISelection(_ focus: AIPageFocus) {
        guard case .log(let log) = focus.source, log.selection != nil,
              let scope = aiAssistant.scope, aiPageFocus(for: scope) == focus,
              !aiAssistant.excluded.contains(.log), !AITaskPlan.exclusions(in: aiAssistant.question).contains(.log),
              aiAssistant.phase == .idle, !aiAssistant.current.hasTask else { return }
        aiFocus.attachSelection.send(log)
    }

    private func listSuggestion() -> DesktopAIGuidance.Payload? {
        guard kind.supportsPageSummary else { return nil }
        let title = kind.title + " · " + namespace.title
        if loading || showingListSnapshot && listError == nil {
            return .init(source: nil, title: title, message: studioText("正在读取资源，暂不判断状态。"))
        }
        if listError != nil || resourceListAccessDenied {
            return .init(source: nil, title: title, message: studioText("列表读取失败，请核对错误详情和读取权限。"),
                         action: .retry, button: studioText("重试"))
        }
        guard hasVisibleInventory else { return nil }
        let visible = guidanceRows
        if visible.isEmpty {
            if kind.hasClusterWorkbench, !rows.isEmpty, let page = currentClusterPage, page.filtered {
                return .init(source: nil, title: title, message: studioText("当前筛选匹配 0 / \(rows.count) 个资源。"),
                             action: .page(.clusterFilter(.reset)), button: studioText("清除筛选"))
            }
            if !rows.isEmpty && hasActiveListFilters {
                return .init(source: nil, title: title, message: studioText("当前筛选匹配 0 / \(rows.count) 个资源。"),
                             action: .clearFilters, button: studioText("清除筛选"))
            }
            return .init(source: nil, title: title, message: studioText("当前范围没有资源，请核对命名空间。"),
                         action: .retry, button: studioText("刷新"))
        }
        if kind != .pods { return inventorySuggestion(visible, title: title) }
        var first: DesktopResourceRow?
        var groups: [String] = []
        if kind == .pods {
            // Membership and counts depend on the same filters as the visible list. Avoid
            // scanning thousands of Pods on each keystroke in the assistant composer.
            if let cached = listPresentation?.podSuggestion, cached.title == title {
                if case .page(.group(let owner, _)) = cached.action {
                    if groupLogAccessAllowed(for: [owner]) { return cached }
                } else { return cached }
            }
            let states: [DesktopPodState] = [.failure, .unready, .waiting, .completed, .terminating, .unknown]
            let counts = podStatusCounts
            for state in states where podStatusFilters.isEmpty || podStatusFilters.contains(state) {
                if let count = counts[state], count > 0 { groups.append(state.title + " " + count.formatted()) }
            }
            guard !groups.isEmpty else { return nil }
            if var grouped = podGroupSuggestion(visible, title: title) {
                grouped.details += DesktopResourceRow.stageCounts(visible)
                listPresentation?.podSuggestion = grouped
                return grouped
            }
            first = visible.first { $0.restarts > 0 && [.unready, .failure].contains(DesktopPodState($0)) }
                ?? visible.first { [.failure, .unready, .waiting].contains(DesktopPodState($0)) }
            if let first, let owner = DesktopPodGroup.owner(for: first, replicaSets: podReplicaSets) {
                var matched = 0, affected = 0
                for row in visible where DesktopPodGroup.owner(for: row, replicaSets: podReplicaSets) == owner {
                    matched += 1
                    if [.failure, .unready, .waiting].contains(DesktopPodState(row)) { affected += 1 }
                }
                groups.append(studioText("\(owner.name) 匹配的副本中有 \(affected) / \(matched) 个待检查"))
            }
        }
        guard first != nil || !groups.isEmpty else { return nil }
        let count = studioText("显示 \(visible.count) / \(rows.count) 个资源")
        let message = ([count] + groups).joined(separator: " · ")
        let result = DesktopAIGuidance.Payload(source: nil, title: title, message: message,
                                               action: first.map { .select($0.reference) },
                                               button: first.map { studioText("定位 \($0.name)") },
                                               details: DesktopResourceRow.stageCounts(visible))
        if kind == .pods { listPresentation?.podSuggestion = result }
        return result
    }

    func resourceSuggestion(_ row: DesktopResourceRow) -> DesktopAIGuidance.Payload? {
        let ref = row.reference
        let title = ref.aiDisplayTarget
        let section = aiFocus.section?.source == ref ? aiFocus.section?.value : nil
        if case .metadataField(let key, let label) = section, ref.kind.configurationKind == nil,
           (label ? row.labels : row.annotations)[key] != nil {
            let links = label && ref.kind == .pods ? recentRows(.services, namespace: ref.namespace)?.filter { service in
                service.serviceSelector[key] != nil && service.serviceSelector.allSatisfy { row.labels[$0.key] == $0.value }
            } : nil
            let services = links?.map { "Service/" + $0.name }.sorted()
            let message = services.map { studioText("当前清单中有 \($0.count) 个 Service 使用此键且选择器匹配。端点仍需核实。") }
                ?? (label ? studioText("标签可能影响选择器、服务匹配或调度。先核对哪些对象引用了这个键。")
                    : studioText("注解由具体控制器解释。核对写入方和相关事件，字段值留在本机。"))
            let target = links?.count == 1 ? links?.first?.reference : nil
            return .init(source: ref, title: title + " · " + (label ? "Labels" : "Annotations"), message: message,
                         action: target.map { .related($0) }, button: target.map { "Service/" + $0.name },
                         details: [key] + (services ?? []))
        }
        if let info = selectedWarning(row) {
            return .init(source: ref, title: title + " · Warning",
                         message: studioText("先核对对象标识与事件来源，再比较最后发生时间和当前状态。历史事件可能已经恢复。"),
                         question: studioText("这条告警是什么意思？"),
                         details: [info.reason, info.time, ref.uid].compactMap { $0 })
        }
        if let targeted = extendedDetail(row, title: title, section: section) { return targeted }
        if let focused = detailSuggestion(row, title: title, section: section) { return focused }
        switch ref.kind {
        case .pods:
            guard let pod = row.pod else { return nil }
            let facts = aiFocus.podFacts.flatMap {
                $0.resource == ref && $0.version == row.resourceVersion && $0.revision == revision ? $0 : nil
            }
            let sampled = facts?.hasSample == true || metrics(for: row) != nil
            if section == .events {
                return .init(source: ref, title: title + " · " + studioText("事件"),
                             message: studioText("对照事件原因、次数和最近发生时间，区分持续故障与历史记录。"),
                             action: .section(.conditions), button: studioText("查看 Pod 条件"),
                             question: studioText("哪些事件仍在影响这个 Pod？请按时间说明依据。"))
            }
            if section == .references { return configurationSuggestion(ref, title: title, focused: true) }
            if section == .conditions { return conditionsSuggestion(row, title: title, focused: true) }
            let guide = DesktopPodTroubleshooting(pod: pod, nodeAssigned: row.node?.isEmpty == false, recentWarning: nil)
            let issue = facts.flatMap { $0.access?.isVisible(in: inventoryAccess) == true ? $0.issue : nil } ?? guide?.issue
            if section == .resources && issue != .memory {
                return budgetSuggestion(row, title: title, sampled: sampled)
            }
            switch issue {
            case .memory:
                return .init(source: ref, title: title, message: studioText("已记录 OOMKilled。核对内存限制、退出前用量和节点压力。"),
                             action: .section(.resources), button: studioText("查看内存配置"),
                             question: studioText("有哪些内存限制或节点压力证据？还缺哪些峰值数据？"))
            case .restartLoop:
                if let exit = CrashExit(row), exit.previous != nil, canOpenLog(row) {
                    let code = exit.code.map { studioText("退出码 \($0)") } ?? studioText("退出码未知")
                    return .init(source: ref, title: title,
                                 message: studioText("\(exit.container) 已重启 \(exit.restarts) 次，\(code)。先核对退出前的错误。"),
                                 action: .previous(exit), button: studioText("查看上次日志"),
                                 question: studioText("请区分本次退出事实和推测，说明如何与健康副本对比。"))
                }
            case .imagePull:
                return .init(source: ref, title: title, message: studioText("镜像拉取失败。先区分镜像不存在、权限不足和网络错误。"),
                             action: .section(.events), button: studioText("定位拉取事件"),
                             question: studioText("哪些事件能区分镜像地址、仓库权限和网络问题？"))
            case .containerConfiguration:
                return configurationSuggestion(ref, title: title)
            case .scheduling:
                return .init(source: ref, title: title, message: studioText("调度受阻。先检查调度器排除节点的原因。"),
                             action: .section(.events), button: studioText("查看调度事件"),
                             question: studioText("请按容量、调度约束、污点和存储归纳排除原因。"))
            case .notReady, .readinessProbe:
                return conditionsSuggestion(row, title: title, focused: false)
            case nil:
                if row.podPhase == "Running", pod.conditions.contains(where: { $0.type == "Ready" && $0.status == "False" }) {
                    return conditionsSuggestion(row, title: title, focused: false)
                }
                // A healthy instantaneous sample is not an optimization opportunity.
                // The explicit resources section above still offers the local budget check.
                return nil
            default: break
            }
            return .init(source: ref, title: title, message: guide?.instructions.meaning ?? studioText("先核对最近事件。"),
                         action: .section(.events), button: studioText("查看事件"), question: guide?.instructions.firstCheck)
        case .deployments, .replicasets:
            return replicaSuggestion(row, title: title, revisions: section == .revisions || inspectorTab == .rollout)
        case .services:
            return serviceSuggestion(row, title: title, section: section)
        case .events:
            guard let detail = row.eventDetail else { return nil }
            let reason = detail.reason ?? row.name
            let event = reason + (detail.count.map { " × \($0)" } ?? "")
            let explanation: String = switch reason {
            case "FailedScheduling": studioText("调度器未能分配节点，请查看排除原因。")
            case "Unhealthy": studioText("检查未通过，先区分就绪、存活与启动探针。")
            case "BackOff": studioText("重试正在退避，请核对是镜像拉取还是容器重启。")
            default: studioText("事件记录了一次状态变化，请结合对象当前状态核实影响。")
            }
            guard let target = detail.target, target.kind.clusterScoped || target.namespace == ref.namespace,
                  let connection, aiScope(for: target, connection: connection) != nil else {
                return .init(source: ref, title: event, message: explanation)
            }
            return .init(source: ref, title: event, message: explanation, action: .diagnose(target),
                         button: studioText("诊断 \(target.name)"))
        default: return nil
        }
    }

    private func configurationSuggestion(_ ref: DesktopResourceReference, title: String, focused: Bool = false) -> DesktopAIGuidance.Payload {
        .init(source: ref, title: title, message: studioText("核对事件提到的配置对象与必需键，只检查存在性。"),
              action: .section(focused ? .events : .references),
              button: focused ? studioText("查看事件") : studioText("定位配置引用"),
              question: studioText("请区分必需与可选引用，列出要核对的对象和键，不展示值。"))
    }

    private func conditionsSuggestion(_ row: DesktopResourceRow, title: String, focused: Bool) -> DesktopAIGuidance.Payload {
        let condition = row.blockingCondition
        let reason = condition.flatMap { row.readinessGates.contains($0) ? studioText("就绪门控未满足或尚未上报。先核对设置该条件的控制器。") : nil }
        return .init(source: row.reference, title: [title, condition].compactMap { $0 }.joined(separator: " · "),
              message: reason ?? (focused ? studioText("核对 Ready、容器就绪与就绪门控，再检查探针事件。") : studioText("Pod 尚未就绪。先定位未通过的条件。")),
              action: .section(focused ? .events : .conditions), button: focused ? studioText("查看事件") : studioText("定位未就绪项"),
              question: studioText("请核对就绪条件、探针和端点状态，说明还缺什么证据。"))
    }

    private func budgetSuggestion(_ row: DesktopResourceRow, title: String, sampled: Bool) -> DesktopAIGuidance.Payload {
        let message = !sampled ? studioText("缺少当前用量，先核对各容器的请求与限制。")
            : studioText("单次用量无法代表峰值，暂时不能估算合适的申请量。")
        return .init(source: row.reference, title: title, message: message, action: .section(.resources),
                     button: studioText("核对请求与限制"), question: studioText("哪些容器缺少请求或限制？请说明采样时间和覆盖范围。"))
    }

    private func replicaSuggestion(_ row: DesktopResourceRow, title: String, revisions: Bool) -> DesktopAIGuidance.Payload? {
        guard let progress = row.workloadProgress, let desired = progress.desired, desired > 0 else { return nil }
        let ref = row.reference
        let deployment = ref.kind == .deployments
        if progress.currentGeneration == false {
            return .init(source: ref, title: title, message: studioText("等待控制器确认新配置"))
        }
        if deployment && revisions {
            return .init(source: ref, title: title, message: studioText("对照当前与历史 ReplicaSet，确认异常是否集中在新修订。"),
                         action: .section(.revisions), button: studioText("查看修订"),
                         question: studioText("请对比修订的镜像、探针、请求和配置引用，缺少模板时注明。"))
        }
        let stages = [(studioText("已创建"), progress.current), (studioText("已更新"), deployment ? progress.updated : nil),
                      (studioText("就绪"), progress.ready), (studioText("可用"), progress.available)]
        guard let (stage, number) = stages.first(where: { ($0.1 ?? desired) < desired }), let number else { return nil }
        let next = deployment ? studioText("核对当前 ReplicaSet 和控制器条件。") :
            (row.deploymentController == nil ? studioText("核对关联 Pod 和上级控制器是否可见。") : studioText("核对关联 Pod 和所属 Deployment。"))
        var action = DesktopAIGuidance.Action.section(deployment ? .revisions : .references)
        if deployment, let replica = aiFocus.replica, replica.deployment == ref,
           replica.version == row.resourceVersion, replica.revision == revision,
           replica.access.isVisible(in: inventoryAccess), showsResource(.replicasets) {
            action = .related(replica.current)
        }
        return .init(source: ref, title: title, message: "\(stage) \(number)/\(desired) · \(next)",
                     action: action,
                     button: deployment ? studioText("检查当前 ReplicaSet") : studioText("查看关联 Pods"),
                     question: studioText("副本缺口发生在哪个阶段？请区分创建、更新、就绪和可用。"))
    }

    private func serviceSuggestion(_ row: DesktopResourceRow, title: String,
                                   section: DesktopAIFocus.Section?) -> DesktopAIGuidance.Payload? {
        let ref = row.reference
        if section == .addresses, row.service?.kind != .externalName {
            let pending = row.service?.waitsForLoadBalancer == true
            return .init(source: ref, title: title,
                         message: pending ? studioText("外部地址待分配，请先查看负载均衡事件。")
                            : studioText("先核对访问地址和端口，再检查后端就绪状态。"),
                         action: .section(pending ? .events : .ports),
                         button: pending ? studioText("查看事件") : studioText("端口映射"))
        }
        if row.service?.kind == .externalName {
            return .init(source: ref, title: title, message: studioText("ExternalName 通过 DNS 别名访问。"),
                         action: .section(.addresses), button: studioText("查看访问方式"),
                         question: studioText("请列出 DNS 别名、目标域名和访问端口的核对步骤。"))
        }
        let details = aiFocus.endpoints.flatMap {
            $0.resource == ref && $0.revision == revision && $0.version == row.resourceVersion ? $0 : nil
        }
        if details?.failed == true || details?.access?.isVisible(in: inventoryAccess) == false {
            return .init(source: ref, title: title, message: studioText("端点读取失败，无法判断后端数量。请核对读取权限。"),
                         action: .section(.endpoints), button: studioText("查看后端端点"))
        }
        let counts = details == nil ? serviceReadiness(for: row) : details?.counts
        if let counts, counts.total > 0, counts.ready == 0 {
            let backend = details?.backend.flatMap { target in
                target.kind == .pods && target.namespace == row.namespace && target.uid?.isEmpty == false &&
                    showsResource(.pods) ? target : nil
            }
            return .init(source: ref, title: title, message: studioText("已发现 \(counts.total) 个后端，0 个就绪。先核对就绪条件。"),
                         action: backend.map { .related($0) } ?? .section(.endpoints),
                         button: backend == nil ? studioText("查看后端端点") : studioText("查看未就绪后端"),
                         question: studioText("请核对未就绪后端关联的 Pod、工作负载和发布修订。"))
        }
        if counts?.total == 0 && !row.serviceSelector.isEmpty {
            return .init(source: ref, title: title, message: studioText("没有后端端点，先核对选择器与同命名空间的 Pod 标签。"),
                         action: .section(.selectors), button: studioText("检查选择器"),
                         question: studioText("哪些 Pod 标签应与选择器匹配？调整时如何避免误选其他应用？"))
        }
        if row.service?.waitsForLoadBalancer == true {
            return .init(source: ref, title: title, message: studioText("外部地址待分配，请先查看负载均衡事件。"),
                         action: .section(.events), button: studioText("查看事件"))
        }
        if row.serviceSelector.isEmpty {
            return .init(source: ref, title: title, message: studioText("未设置选择器，请核对端点来源和访问地址。"),
                         action: .section(.addresses), button: studioText("查看访问方式"))
        }
        if section == .selectors || section == .endpoints {
            return .init(source: ref, title: title, message: studioText("核对选择器与后端 Pod 标签、目标端口是否一致。"),
                         action: .section(.selectors), button: studioText("检查选择器"))
        }
        return nil
    }

    private var focusedLog: DesktopAIFocus.Log? {
        guard panes.sessionsVisible, sessionTab == .logs, let log = aiFocus.visibleLog,
              aiFocus.log == log.id, activeLog == log.id,
              let session = logs.first(where: { $0.id == log.id }), !session.isGroup,
              session.outputID == log.output, session.previous == log.previous, session.container == log.container,
              canStartLogDiagnosis(session) else { return nil }
        return log
    }

    private func logSuggestion(_ log: DesktopAIFocus.Log) -> DesktopAIGuidance.Payload? {
        guard let session = logs.first(where: { $0.id == log.id }) else { return nil }
        let ref = session.target
        let title = ref.name + " · " + session.containerTitle + " · " + (log.previous ? studioText("上次") : studioText("当前"))
        if log.selection != nil {
            return .init(source: ref, title: title, message: studioText("仅附加所选片段。先核对错误能证明什么，再决定是否补证。"),
                         action: .explain(log), button: studioText("解释所选日志"))
        }
        let message: String
        switch log.state {
        case .permissionDenied, .previousUnavailable, .readFailed, .interrupted, .scopeChanged:
            message = log.state.presentation.title
        case .waiting, .connecting, .readingPrevious:
            message = studioText("正在等待读取日志。")
        default:
            if log.empty { message = studioText("当前没有日志内容。") }
            else if log.truncated { message = studioText("日志已截断。请选择仍可见的错误行。") }
            else { message = studioText("选择要解释的错误行，其余日志不会加入请求。") }
        }
        guard !log.container.isEmpty, log.previous || log.state != .permissionDenied else {
            return .init(source: ref, title: title, message: message)
        }
        return .init(source: ref, title: title, message: message, action: .changeInstance(log),
                     button: log.previous ? studioText("查看当前日志") : studioText("查看上次日志"))
    }

    private func crashSuggestion(_ session: CrashLoopCase) -> DesktopAIGuidance.Payload {
        var result = DesktopAIGuidance.Payload(source: session.exit.pod, title: session.exit.pod.name + " · " + session.exit.container,
                                               message: studioText("区分退出事实与推测，核对同一次退出的日志和修订。"))
        func offer(_ step: DesktopAIGuidance.CrashStep, _ label: String) {
            guard !session.busy else { return }
            result.button = label
            result.action = .investigation(session.exit, step)
        }
        switch session.step {
        case .diagnose, .compare:
            if session.step == .diagnose && session.nextCheck == .previousLog {
                offer(.previousLog, PodCheck.previousLog.title)
            } else if session.step == .diagnose && session.comparison != nil {
                offer(.compare, PodCheck.compare.title)
            } else if session.confirmedHypothesis != nil || session.confirmedCause != .unknown {
                result.message = studioText("依据已确认的原因，对比最小修复与整版回退的影响。")
                offer(.plan, studioText("查看处理建议"))
            }
        case .plan:
            result.message = session.confirmedHypothesis != nil || session.confirmedCause != .unknown
                ? studioText("核对必须保留的配置，变更仍需在维护流程确认。") : studioText("原因尚未确认，先补充证据。")
        case .submitted, .verifying:
            result.message = studioText("观察新副本就绪和重启增量。业务可用性需单独核验。")
            if session.step == .submitted { offer(.verify, studioText("开始验证恢复")) }
        case .recovered:
            result.message = session.business == .failed ? studioText("业务仍异常，请继续核对端点和依赖。")
                : studioText("稳定性验证已通过，请单独核对端点与实际业务。")
            offer(.endpoints, studioText("核对 Service 就绪端点"))
        case .report:
            result.message = studioText("导出前核对影响、根因依据、处理动作与未解决事项。")
            offer(.review, studioText("预览复盘"))
        }
        return result
    }

    func performSuggestion(_ suggestion: DesktopAIGuidance) {
        guard let connection, pageSuggestion == suggestion, let action = suggestion.item.action else { return }
        switch action {
        case .retry:
            revealAIOrigin()
            refresh()
        case .page(let action):
            performPageAction(action, source: suggestion.item.source)
        case .clearFilters:
            revealAIOrigin()
            resetListFilters()
        case .select(let target):
            guard let row = guidanceRows.first(where: { $0.reference == target }) else { return }
            selection = row.id
            showResourceInspector()
        case .section(let section):
            guard let source = suggestion.item.source, source == inspectedResource else { return }
            showResourceInspector()
            aiFocus.focus(section, in: source)
            switch section {
            case .events: inspectorTab = .events
            case .references where source.kind != .pods: inspectorTab = .relations
            default:
                inspectorTab = .overview
                aiFocus.jump = .init(source: source, section: section)
            }
        case .previous(let exit):
            guard let row = inspectedRow, CrashExit(row) == exit, exit.previous != nil else { return }
            openLog(row, container: exit.container, previous: true, matching: exit.previous)
        case .related(let target):
            guard let source = suggestion.item.source, source.namespace == target.namespace ||
                    (target.kind == .clusterroles && inspectedRow?.access?.role == target) ||
                    (source.kind == .nodes && target.kind == .pods && clusterNamespaceScope.contains(target.namespace)) else { return }
            inspectRelation(target, from: source, in: connection)
        case .diagnose(let target):
            openAIResource(target)
        case .explain(let log):
            aiFocus.explainLog.send(log)
        case .changeInstance(let log):
            revealAIOrigin()
            logs.first { $0.id == log.id }?.change(container: log.container, previous: !log.previous)
        case .investigation(let exit, let next):
            guard let session = crashLoop, session.exit == exit, !session.busy else { return }
            showResourceInspector()
            switch next {
            case .previousLog: session.collectLog(strict: aiAssistant.strictPrivacy(for: connection))
            case .compare: session.step = .compare
            case .plan: session.step = .plan
            case .verify: session.verify()
            case .endpoints: session.inspectEndpoints()
            case .review: aiFocus.reportPreview = exit
            }
        }
    }

    func canReviewSuggestion(_ suggestion: DesktopAIGuidance) -> Bool {
        guard let connection, let ref = suggestion.item.source, suggestion.item.question != nil,
              aiScope(for: ref, connection: connection) != nil else { return false }
        return true
    }

    func reviewSuggestion(_ suggestion: DesktopAIGuidance) {
        guard pageSuggestion == suggestion, canReviewSuggestion(suggestion),
              let ref = suggestion.item.source, let question = suggestion.item.question,
              openAIResource(ref), aiAssistant.scope?.pod == ref else { return }
        guard aiAssistant.current.approval == nil, !aiAssistant.current.hasTask,
              aiAssistant.phase != .sending else { return }
        if !aiAssistant.hasResourceDraft && aiAssistant.log == nil { aiAssistant.question = question }
        aiAssistant.page = .evidence
    }
}
