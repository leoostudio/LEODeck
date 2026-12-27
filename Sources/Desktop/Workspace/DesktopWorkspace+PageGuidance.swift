import Foundation

extension DesktopResourceKind {
    var supportsPageSummary: Bool {
        [.pods, .deployments, .replicasets, .services, .ingresses, .persistentvolumeclaims, .events,
         .statefulsets, .daemonsets, .jobs, .cronjobs, .configmaps, .nodes, .namespaces, .horizontalpodautoscalers,
         .serviceaccounts, .roles, .rolebindings, .clusterroles, .clusterrolebindings].contains(self)
    }
}

/// Only structured facts already displayed by the inspector may cross into page guidance.
/// In particular there are no configuration keys, document bodies or terminal buffers here.
struct DesktopPageDetail: Equatable {
    enum KeyState { case empty, binary, present, missing, changed, hidden }
    let source: DesktopResourceReference
    let version: String?
    let revision: Int
    var key: KeyState?
    var consumers: Int?
    var usage: [String] = []
    var latestWarning: String?
    struct Warning: Equatable {
        let id: DesktopResourceRow.ID
        let reason: String?
        let time: String?
    }
    var selectedWarning: Warning?
    var repeatedWarnings = 0
    var firstFailure: Date?
    var failureEvent: DesktopResourceRow.ID?
    var mountFailed = false
    var pod: DesktopResourceReference?
    var dependency: DesktopResourceReference?
    var reclaim: String?
    var eventsAccess: DesktopInventoryAccess.Stamp?
    var relationsAccess: DesktopInventoryAccess.Stamp?
    var podsAccess: DesktopInventoryAccess.Stamp?
}

struct DesktopPulseGuidance: Equatable {
    let identity: UUID
    let namespace: DesktopNamespace
    let revision: Int
    let failures: [String]
    let coverage: [String]
    let targets: [DesktopResourceReference]
    let stamps: [DesktopInventoryAccess.Stamp]
}

struct DesktopGroupLogFocus: Equatable {
    let id: UUID
    let output: UUID
    let pod: String?
    let revision: String?
    let visible: Int
    let failed: Int
    let total: Int
    let truncated: Bool
    let errors: [DesktopResourceReference]
    let revisions: [String: Int]
    let lines: Int
    var patterns: [String: Int] = [:]
    var firstError: Date?
    var lastError: Date?
}

enum DesktopPageAction: Equatable {
    case tab(DesktopInspectorTab), tree, parent, inspectNode(DesktopResourceReference)
    case event(DesktopResourceRow.ID)
    case blocked, volumes(DesktopPVCFilter), group(DesktopResourceReference, Int)
    case singleLog(UUID, UUID, DesktopResourceReference)
    case pulse(DesktopResourceReference), resume(UUID)
    case clusterFilter(DesktopClusterPage.Filter), clusterTab(DesktopClusterPage.Tab)
    case previewQuota(String)
    case batchRun(DesktopResourceReference, DesktopResourceReference), identity
}

extension DesktopWorkspace {
    typealias PageHint = DesktopAIGuidance.Payload

    func visibleQuotas(for ref: DesktopResourceReference) -> [DesktopResourceQuota]? {
        guard ref.kind == .namespaces, ref == inspectedResource else { return nil }
        if let quotas = clusterData?.quotasByNamespace, clusterNamespaceScope.contains(ref.name) {
            return quotas[ref.name] ?? []
        }
        guard let local = scopedQuotas, local.source == ref, local.revision == revision,
              local.access.isVisible(in: inventoryAccess), canSelectNamespace(ref.name) else { return nil }
        return local.rows
    }

    func performPageAction(_ action: DesktopPageAction, source: DesktopResourceReference?) {
        switch action {
        case .clusterFilter(let filter):
            guard let page = currentClusterPage else { return }
            revealAIOrigin()
            aiFocus.filterRequest = .init(page: page, filter: filter)
        case .clusterTab(let tab):
            guard let source, source == inspectedResource else { return }
            showResourceInspector()
            inspectorTab = .overview
            aiFocus.clusterJump = (source, tab)
        case .previewQuota(let id):
            guard let source, source == inspectedResource, source.kind == .namespaces,
                  aiFocus.clusterTab?.source == source, aiFocus.clusterTab?.tab == .quota,
                  visibleQuotas(for: source)?.contains(where: { $0.id == id }) == true else { return }
            showResourceInspector()
            aiFocus.quotaPreview = .init(id: id)
        case .batchRun(let plan, let run):
            guard let group = batchOutline.plans.first(where: { $0.row.reference == plan }),
                  let job = group.runs.first(where: { $0.reference == run && $0.cronJobOwner == plan }) else { return }
            if !isBatchPlanExpanded(group.id) { toggleBatchPlan(group.id) }
            selection = job.id
            showResourceInspector()
        case .identity:
            guard let source, source == inspectedResource, source.kind == .serviceaccounts else { return }
            openRBACSubjects(.init(kind: .serviceAccount, name: source.name, namespace: source.namespace))
        case .event(let id):
            guard let source, source == inspectedResource, inspectorTab == .events else { return }
            showResourceInspector()
            aiFocus.eventJump = .init(source: source, event: id)
        case .tab(let tab):
            guard let source, inspectedResource == source else { return }
            showResourceInspector()
            inspectorTab = tab
            if tab == .overview, aiFocus.raw?.source == source {
                aiFocus.jump = .init(source: source, section: .summary)
            }
        case .tree:
            guard let row = inspectedRow, source == row.reference else { return }
            openXRay(row)
        case .parent:
            guard let source, source == inspectedResource else { return }
            revealAIOrigin()
            if relationBackTarget != nil { navigateBackInInspector() }
            else if foundInspection != nil { dismissFoundResource() }
        case .inspectNode(let node):
            guard let request = xrayRequest, xraySelection == node else { return }
            inspectXRay(node, request: request)
            showResourceInspector()
        case .blocked:
            revealAIOrigin()
            workloadStatusesByKind[kind] = [.failed]
            reconcileFilteredSelection()
        case .volumes(let filter):
            revealAIOrigin()
            if pvcFilter != filter { togglePVCFilter(filter) }
        case .group(let owner, _):
            openGroupLog(owner)
        case .singleLog(let id, let output, let target):
            guard let session = logs.first(where: { $0.id == id }), session.outputID == output,
                  session.groupSnapshot?.pods.contains(target) == true else { return }
            revealAIOrigin()
            openGroupLogPod(target.name, in: session)
        case .pulse(let target):
            guard let scope = pulseScope else { return }
            revealAIOrigin()
            openPulseResources(target.kind, in: scope, selecting: target)
        case .resume(let id):
            guard let state = aiAssistant.sessions.first(where: { $0.id == id }) else { return }
            resumeAIConversation(state)
        }
    }

    func inventorySuggestion(_ visible: [DesktopResourceRow], title: String) -> PageHint? {
        if let advice = extendedList(visible, title: title) { return advice }
        func locate(_ row: DesktopResourceRow, _ message: String, _ button: String? = nil) -> PageHint {
            .init(source: nil, title: title, message: message, action: .select(row.reference),
                  button: button ?? studioText("定位 \(row.name)"))
        }
        switch kind {
        case .deployments, .replicasets:
            let active = visible.filter {
                guard let p = $0.workloadProgress, let desired = p.desired, desired > 0, p.currentGeneration != false else { return false }
                return ($0.workloadStatus == .failed || (p.ready ?? desired) < desired || (p.available ?? desired) < desired)
            }
            let blocked = active.filter { $0.workloadStatus == .failed }
            if kind == .deployments, !blocked.isEmpty, workloadStatusFilters != [.failed] {
                return .init(source: nil, title: title, message: studioText("有 \(blocked.count) 个发布报告失败，先看不可用副本和进度时限。"),
                             action: .page(.blocked), button: studioText("筛选阻塞发布"),
                             details: blocked.sorted { Self.shortfall($0) > Self.shortfall($1) }.prefix(12).map { $0.namespace + "/" + $0.name + " · " + ($0.workloadHealth?.reason ?? $0.status) })
            }
            if let first = (blocked.isEmpty ? active : blocked).max(by: { Self.shortfall($0) < Self.shortfall($1) }) {
                return locate(first, kind == .replicasets ? studioText("优先检查仍有目标副本的未就绪修订，排除已缩至零的历史版本。")
                              : studioText("核对当前修订的就绪和可用副本，滚动更新期间的缺口可能是暂时的。"))
            }
            if let waiting = visible.first(where: { $0.workloadProgress?.currentGeneration == false }) {
                return locate(waiting, studioText("等待控制器确认新配置"))
            }
        case .services:
            let services = visible.filter { $0.service?.kind != .externalName }
            let counts = services.compactMap { row in serviceReadiness(for: row).map { (row, $0) } }
            let missing = services.count - counts.count
            let empty = counts.filter { $0.1.total == 0 }
            let unready = counts.filter { $0.1.ready == 0 && $0.1.total > 0 }
            let first = unready.first?.0 ?? empty.first?.0 ?? services.first { serviceReadiness(for: $0) == nil }
            if let first {
                var result = locate(first, studioText("无端点 \(empty.count) · 全部未就绪 \(unready.count) · 未确认 \(missing)"), studioText("查看后端端点"))
                result.details = (unready + empty).prefix(12).map { row, _ in
                    row.namespace + "/" + row.name + " · " + row.servicePorts.joined(separator: ", ")
                }
                return result
            }
            if let pending = services.first(where: { $0.service?.waitsForLoadBalancer == true }) {
                return locate(pending, studioText("外部地址待分配，请先查看负载均衡事件。"))
            }
        case .ingresses:
            struct Route: Hashable { let controller: String?; let host, path: String }
            var seen = [Route: DesktopResourceReference]()
            for row in visible {
                guard let ingress = row.ingress else { continue }
                for rule in ingress.rules {
                    let key = Route(controller: ingress.className, host: rule.host.lowercased(), path: rule.path)
                    if let other = seen[key], other != row.reference {
                        return locate(row, studioText("与 \(other.namespace)/\(other.name) 的入口路径可能重叠，核对控制器和路径类型。"), studioText("查看路由规则"))
                    }
                    seen[key] = row.reference
                }
            }
            if let waiting = visible.first(where: { $0.ingressAddresses.isEmpty }) {
                return locate(waiting, studioText("尚无入口地址。请核对控制器和路由规则，暂时无法判断可达性。"), studioText("查看路由规则"))
            }
        case .persistentvolumeclaims:
            let now = Date()
            let entries = visible.map { pvcEntry(for: $0, at: now) }
            let summary = DesktopPVCOverview(entries)
            let missing = summary.bound - summary.covered
            let message = studioText("需关注 \(summary.needsAttention) · 未绑定 \(visible.count - summary.bound) · 用量覆盖 \(summary.covered)/\(summary.bound)")
            if summary.needsAttention == 0, let pending = visible.first(where: { $0.status == "Pending" }) {
                return locate(pending, message)
            }
            guard summary.needsAttention > 0 || missing > 0 else { return nil }
            let filter: DesktopPVCFilter = summary.needsAttention > 0 ? .attention : .missingMetrics
            if pvcFilter != nil, let first = entries.first(where: { $0.needsAttention || $0.metric == nil }) {
                return locate(first.row, message)
            }
            return .init(source: nil, title: title, message: message, action: .page(.volumes(filter)), button: filter.title)
        case .events:
            let warnings = visible.filter(\.warning)
            guard !warnings.isEmpty else { return nil }
            struct EventKey: Hashable { let target: DesktopResourceReference; let reason: String; let field: String }
            var byTarget: [EventKey: [DesktopResourceRow]] = [:]
            for row in warnings {
                guard let detail = row.eventDetail, let target = detail.target, target.uid?.isEmpty == false,
                      let reason = detail.reason, let date = detail.lastObserved,
                      (0...3600).contains(Date.now.timeIntervalSince(date)) else { continue }
                let field = detail.containerField.flatMap { $0.hasPrefix("spec.containers{") || $0.hasPrefix("spec.initContainers{") ? $0 : nil }
                byTarget[EventKey(target: target, reason: reason, field: field ?? ""), default: []].append(row)
            }
            let ordered = byTarget.sorted { ($0.value.count, $0.key.target.aiDisplayTarget, $0.key.reason, $0.key.field) >
                ($1.value.count, $1.key.target.aiDisplayTarget, $1.key.reason, $1.key.field) }
            guard let first = warnings.min(by: {
                ($0.eventDetail?.firstObserved ?? $0.eventDetail?.lastObserved ?? .distantFuture)
                    < ($1.eventDetail?.firstObserved ?? $1.eventDetail?.lastObserved ?? .distantFuture)
            }) else { return nil }
            var result = locate(first, studioText("当前有 \(warnings.count) 条 Warning。仅按已确认对象和原因合并近一小时记录，累计次数不代表新增。"), studioText("定位首条异常"))
            if let earliest = first.eventDetail?.firstObserved ?? first.eventDetail?.lastObserved {
                result.details.append(studioText("筛选范围最早") + " · " + earliest.formatted())
            }
            if let recent = byTarget.values.flatMap({ $0 }).compactMap({ $0.eventDetail?.lastObserved }).min() {
                result.details.append(studioText("近一小时最早的末次记录") + " · " + recent.formatted())
            }
            result.details += ordered.prefix(10).map { key, rows in
                [key.target.aiDisplayTarget, key.reason, key.field].filter { !$0.isEmpty }.joined(separator: " · ")
                    + " × " + String(rows.count)
            }
            return result
        default: break
        }
        return nil
    }

    private static func shortfall(_ row: DesktopResourceRow) -> Int {
        guard let progress = row.workloadProgress, let desired = progress.desired else { return 0 }
        return max(0, desired - (progress.available ?? progress.ready ?? desired))
    }

    func markedPodSuggestion() -> PageHint? {
        guard kind == .pods, !batchMarks.isEmpty, hasVisibleInventory, listError == nil,
              !resourceListAccessDenied, !showingListSnapshot else { return nil }
        let marked = rows.filter { batchMarks.contains($0.id) && $0.reference.uid?.isEmpty == false }
        let hidden = batchMarks.subtracting(visibleRows.map(\.id)).count
        func breakdown(_ name: String, _ key: (DesktopResourceRow) -> String?) -> [String] {
            let groups = Dictionary(grouping: marked) { key($0) ?? studioText("未知") }
            return groups.keys.sorted().prefix(12).map { value in
                let group = groups[value] ?? []
                return name + " · " + value + " × " + String(group.count) + " · " + (group.first?.name ?? "")
            }
        }
        var details = breakdown(studioText("状态")) { $0.presentationStatus.title }
        details += breakdown(studioText("节点")) { $0.node }
        details += breakdown(studioText("修订")) { row in
            guard let parent = row.controllerOwner else { return nil }
            return parent.namespace + "/" + parent.name
        }
        return .init(source: nil, title: studioText("批量选择"), message: studioText("已标记 \(batchMarks.count) 个 Pod，隐藏 \(hidden) 个。仅比较身份可核对的 \(marked.count) 个。"),
                     details: details, detailsTitle: studioText("查看共同点"))
    }

    func podGroupSuggestion(_ visible: [DesktopResourceRow], title: String) -> PageHint? {
        guard groupPodsByWorkload else { return nil }
        var failed: [DesktopResourceReference: Int] = [:]
        var members: [DesktopResourceReference: Int] = [:]
        for row in visible {
            guard let replica = row.controllerOwner, replica.kind == .replicasets, replica.uid?.isEmpty == false else { continue }
            members[replica, default: 0] += 1
            if [.failure, .unready].contains(DesktopPodState(row)) { failed[replica, default: 0] += 1 }
        }
        guard let revision = failed.keys.filter({ failed[$0, default: 0] > 1 }).sorted(by: {
            (failed[$0] ?? 0, $0.name) > (failed[$1] ?? 0, $1.name)
        }).first else { return nil }
        let owner = podReplicaSets[revision]?.deployment ?? revision
        guard groupLogAccessAllowed(for: [owner]) else { return nil }
        let all = rows.filter { DesktopPodGroup.owner(for: $0, replicaSets: podReplicaSets) == owner }
        let included = visible.filter { DesktopPodGroup.owner(for: $0, replicaSets: podReplicaSets) == owner }
        let hidden = max(0, all.count - included.count)
        let affected = failed[revision] ?? 0
        let revisions = members.keys.filter { (podReplicaSets[$0]?.deployment ?? $0) == owner }
        let details: [String] = revisions.sorted { $0.name < $1.name }.map { replica in
            "\(replica.name) · \(failed[replica] ?? 0)/\(members[replica] ?? 0)"
        }
        return .init(source: nil, title: title, message: studioText("\(revision.name) 有 \(affected) 个异常副本。组日志按 \(owner.name) 采集，当前列表中另有 \(hidden) 个被筛选隐藏。"),
                     action: .page(.group(owner, all.count)), button: studioText("查看组日志"), details: details)
    }

    func relationSuggestion(_ row: DesktopResourceRow) -> PageHint? {
        if let root = xrayRequest?.root, row.reference != root {
            return treeSuggestion(root: root, selected: row.reference)
        }
        guard let source = relationBackTarget else { return nil }
        return .init(source: row.reference, title: row.name,
                     message: studioText("从 \(source.name) 进入当前对象。关联证据需单独确认。"),
                     action: .page(.parent), button: studioText("返回来源"))
    }

    func treeSuggestion(root: DesktopResourceReference, selected: DesktopResourceReference) -> PageHint {
        let detail = selected == root ? studioText("先展开有异常证据的分支，未读取的分支仍待核对。") :
            studioText("当前节点来自 \(root.name) 的依赖树。关联方向需按图中引用或所属关系核对。")
        let opened = isInspectorVisible && inspectedResource == selected
        return .init(source: selected, title: selected.kind.title + " · " + selected.name, message: detail,
                     action: opened ? nil : .page(.inspectNode(selected)), button: opened ? nil : studioText("查看节点详情"))
    }

    /// A historical event is not proof that a same-named object still exists.
    /// Reuse the authorized snapshot if present; never read a wider scope for a hint.
    func eventTargetIssue(_ row: DesktopResourceRow) -> String? {
        guard row.reference.kind == .events else { return nil }
        guard let event = row.eventDetail, let target = event.target, target.uid?.isEmpty == false,
              target.kind.clusterScoped || target.namespace == row.namespace else {
            return studioText("仅凭同名无法确认目标。")
        }
        guard let time = event.lastObserved else { return studioText("事件时间未知，请先核对目标的当前状态。") }
        if !(0...3600).contains(Date.now.timeIntervalSince(time)) {
            return studioText("末次时间不在最近一小时内，请先核对目标的当前状态。")
        }
        let scope = target.kind.clusterScoped ? DesktopNamespace.all : .named(target.namespace)
        guard inventoryAccess.allows(.list(target.kind, namespace: scope)) else { return studioText("权限不足") }
        guard let connection, let snapshot = cachedResources(target.kind, in: connection, namespace: scope),
              snapshot.revision == revision, snapshot.isRecent(within: .seconds(30)) else {
            return studioText("缺少近期目标清单，请打开关联对象核对 UID。")
        }
        guard snapshot.value.contains(where: { $0.reference == target }) else {
            return studioText("当前可见清单中没有匹配的目标 UID。")
        }
        return nil
    }

    func detailSuggestion(_ row: DesktopResourceRow, title: String, section: DesktopAIFocus.Section?) -> PageHint? {
        let ref = row.reference
        let detail = aiFocus.detail.flatMap {
            $0.source == ref && $0.version == row.resourceVersion && $0.revision == revision ? $0 : nil
        }
        let events = detail.flatMap { $0.eventsAccess?.isVisible(in: inventoryAccess) == false ? nil : $0 }
        let relations = detail.flatMap { $0.relationsAccess?.isVisible(in: inventoryAccess) == false ? nil : $0 }
        let raw = aiFocus.raw?.source == ref ? aiFocus.raw?.format : nil
        let format = raw ?? inspectorTab
        let targetIssue = eventTargetIssue(row)
        if ref.kind == .events && (format == .yaml || format == .describe ||
            (aiFocus.clusterTab?.source == ref && aiFocus.clusterTab?.tab == .fields) ||
            targetIssue != nil) {
            let uid = row.eventDetail?.target?.uid ?? "—"
            let when = row.eventDetail?.lastObserved?.formatted() ?? "—"
            let rawOutput = format == .yaml || format == .describe
            return .init(source: ref, title: row.eventDetail?.reason ?? row.name,
                         message: studioText("核对事件时间与目标 UID。仅凭同名无法确认当前对象，原始字段留在本机。"),
                         action: rawOutput ? .page(.tab(.overview)) : nil,
                         button: rawOutput ? studioText("对照结构化信息") : nil,
                         details: [targetIssue, "UID · " + uid, when].compactMap { $0 }, detailsTitle: studioText("核对 UID 与时间"))
        }
        if ref.kind == .configmaps || ref.kind == .secrets {
            let secret = ref.kind == .secrets
            if inspectorTab == .relations || inspectorTab == .metadata {
                let message = secret ? studioText("轮换前核对拉取、挂载或 TLS 使用方。未读取的依赖仍需确认。")
                    : studioText("环境变量需在新实例中验证。卷挂载需另查更新方式和应用重载行为。")
                let count = relations?.consumers.map { studioText("已读取的关联对象 \($0)") }
                return .init(source: ref, title: title, message: message,
                             action: .page(.tab(inspectorTab == .relations ? .data : .relations)),
                             button: inspectorTab == .relations ? studioText("核对键结构") : studioText("查看使用方"),
                             details: [count].compactMap { $0 } + (relations?.usage ?? []) + configurationChecks(ref))
            }
            let message: String
            switch detail?.key {
            case .missing: message = studioText("所选键已不在本次读取的结构中，请核对版本与引用。")
            case .empty: message = studioText("键存在但值为空，请检查使用方是否允许空值。")
            case .binary: message = studioText("该项为二进制数据，只核对引用和预期格式。")
            case .changed: message = studioText("本地内容已修改，先核对使用方和重新加载方式。")
            default:
                message = secret ? studioText("仅在本机核对类型与必需键。键名、密文和明文均不发送。")
                    : studioText("核对必需键是否存在，再区分空值、覆盖和删除。配置内容留在本机。")
            }
            return .init(source: ref, title: title, message: message,
                         action: .page(.tab(.relations)), button: studioText("查看使用方"))
        }
        if ref.kind == .pods {
            if section == .events, let count = events?.repeatedWarnings, count > 1,
               hasVisibleInventory, rows.contains(where: { $0.reference == ref }) {
                return .init(source: ref, title: title, message: studioText("同一容器有 \(count) 条 Warning，先核对首次异常和最近变化。"),
                             action: .page(.tree), button: studioText("展开依赖树"),
                             question: studioText("请按对象和时间核对重复告警，区分已确认的故障与相关现象。"))
            }
            if (section == nil && format != .yaml) || format == .describe {
                if let facts = aiFocus.podFacts, facts.resource == ref, facts.revision == revision, facts.version == row.resourceVersion,
                   facts.access?.isVisible(in: inventoryAccess) == true, let issue = facts.issue,
                   [.livenessProbe, .startupProbe, .readinessProbe].contains(issue) {
                    let probe = issue == .startupProbe ? "startupProbe" : issue == .livenessProbe ? "livenessProbe" : "readinessProbe"
                    return .init(source: ref, title: title + " · " + probe,
                                 message: studioText("对齐探针告警与退出时间，核对路径、端口和超时。就绪失败本身不证明重启。"),
                                 action: .section(.events), button: studioText("对照探针事件"))
                }
                if events?.mountFailed == true, row.node?.isEmpty == false {
                    return .init(source: ref, title: title, message: studioText("已分配节点并有挂载告警。先核对卷引用和挂载事件。"),
                                 action: .section(.events), button: studioText("查看事件"))
                }
                if let container = row.pendingInitContainer {
                    return .init(source: ref, title: title, message: studioText("先核对初始化容器 \(container.name) 的状态，再检查应用启动。"),
                                 action: .section(.resources), button: studioText("查看容器详情"),
                                 question: studioText("请区分初始化、卷挂载与主容器启动阶段，指出首先需要验证的条件。"))
                }
            }
        }
        if [.yaml, .describe].contains(format) {
            return .init(source: ref, title: title + " · " + format.title(),
                         message: studioText("spec 表示期望配置，status 来自控制器。对照结构化状态核对默认值，原文留在本机。"),
                         action: .page(.tab(.overview)), button: studioText("对照结构化信息"))
        }
        switch ref.kind {
        case .deployments:
            guard row.workloadHealth?.reason == "ProgressDeadlineExceeded",
                  row.workloadProgress?.currentGeneration != false, row.workloadProgress?.desired != 0 else { return nil }
            let target = relations.flatMap { $0.podsAccess?.isVisible(in: inventoryAccess) == true ? $0.pod : nil }
            return .init(source: ref, title: title, message: studioText("发布超过进度时限，先检查新修订的失败副本和发布事件。"),
                         action: target.map { .related($0) } ?? .section(.revisions),
                         button: target == nil ? studioText("检查当前 ReplicaSet") : studioText("查看异常 Pod"),
                         question: studioText("发布从哪个修订开始受阻？请分别核对控制器条件和失败副本。"))
        case .replicasets:
            guard row.workloadProgress?.desired != 0,
                  (row.workloadStatus == .failed || events?.firstFailure != nil) else { return nil }
            if inspectorTab == .events, let id = events?.failureEvent, let date = events?.firstFailure {
                return .init(source: ref, title: title, message: studioText("首次可见失败 \(date.formatted())"),
                             action: .page(.event(id)), button: studioText("定位首条异常"),
                             question: studioText("按所有者 UID 关联首次创建失败和副本缺口，区分配额、调度和启动原因。"))
            }
            return .init(source: ref, title: title, message: studioText("先区分副本创建被拒、调度受阻和容器启动失败。"),
                         action: .page(.tab(inspectorTab == .events ? .relations : .events)),
                         button: inspectorTab == .events ? studioText("查看关联 Pods") : studioText("查看事件"),
                         question: studioText("按所有者 UID 关联首次创建失败和副本缺口，区分配额、调度和启动原因。"),
                         details: events?.firstFailure.map { [studioText("首次可见失败 \($0.formatted())")] } ?? [])
        case .services:
            guard section == .ports, row.service?.kind != .externalName else { return nil }
            let ports = serviceChecks(row)
            return .init(source: ref, title: title, message: studioText("先对照服务端口、目标端口和协议。端点就绪不能证明应用正在监听。"),
                         action: .section(.endpoints), button: studioText("查看后端端点"),
                         question: studioText("请区分服务端口和目标端口，列出后端监听与连通性需要核对的证据。"), details: ports)
        case .ingresses:
            return ingressSuggestion(row, title: title)
        case .persistentvolumeclaims:
            let pending = row.status == "Pending"
            let warning = pvcEntry(for: row).needsAttention
            if inspectorTab == .relations {
                let policy = detail?.reclaim ?? studioText("未知")
                let count = relations?.consumers.map { studioText("已读取的关联对象 \($0)") }
                return .init(source: ref, title: title, message: studioText("回收策略 \(policy)。删除前核对消费者、业务迁移、备份和恢复条件。"),
                             action: .page(.tab(.overview)),
                             button: studioText("查看卷详情"),
                             details: [count].compactMap { $0 } + (relations?.usage ?? []))
            }
            guard pending || warning || events?.mountFailed == true else { return nil }
            let message = pending ? studioText("尚未绑定，先核对存储类和消费者调度。等待消费者不等于供应失败。")
                : events?.mountFailed == true ? studioText("有挂载告警，请对照消费者的 Pod 事件和访问模式。")
                : studioText("核对卷状态与最新容量采样，缺少采样时无法判断剩余空间。")
            let inEvents = inspectorTab == .events
            return .init(source: ref, title: title, message: message,
                         action: .page(.tab(inEvents ? .relations : .events)),
                         button: inEvents ? studioText("查看使用方") : studioText("查看事件"),
                         question: studioText("请分别检查绑定、挂载和容量证据，列出需要核实的消费者与存储条件。"))
        default: return nil
        }
    }

    private func ingressSuggestion(_ row: DesktopResourceRow, title: String) -> PageHint? {
        guard let ingress = row.ingress else { return nil }
        let ref = row.reference
        let missing = Set(ingress.rules.map(\.host).filter { !$0.isEmpty && ingress.bindings(for: $0).isEmpty })
        // Rule.ID is an array offset. Re-resolve a selection by its meaning after a watch refresh.
        var rule: IngressConfiguration.Rule?
        if let selected = aiFocus.route, selected.source == ref, inspectorTab == .overview {
            let previous = selected.rule
            let matches = ingress.rules.filter {
                $0.host == previous.host && $0.path == previous.path && $0.pathType == previous.pathType &&
                $0.backend == previous.backend
            }
            guard matches.count == 1 else {
                return .init(source: ref, title: title, message: studioText("路由已变化或无法唯一匹配，请重新选择。"))
            }
            rule = matches.first
        }
        if inspectorTab == .ingressSettings && missing.isEmpty { return nil }
        if !missing.isEmpty && (inspectorTab == .ingressSettings || (rule == nil && inspectorTab == .overview)) {
            return .init(source: ref, title: title,
                         message: studioText("有 \(missing.count) 个 Host 未显式绑定 TLS。核对控制器默认配置，无法据此判断证书有效性。"),
                         action: .page(.tab(inspectorTab == .ingressSettings ? .overview : .ingressSettings)),
                         button: inspectorTab == .ingressSettings ? studioText("查看路由规则") : studioText("核对 TLS 绑定"),
                         details: Array(missing.sorted().prefix(10)))
        }
        guard let route = rule, let name = route.backend?.serviceName, showsResource(.services) else { return nil }
        let service = DesktopResourceReference(kind: .services, name: name, namespace: row.namespace, uid: nil)
        let target = route.backend?.port
        var message = studioText("核对后端 Service 及服务端口，勿用容器 targetPort 代替。")
        if let connection, let snapshot = cachedResources(.services, in: connection, namespace: .named(ref.namespace)),
           snapshot.revision == revision, snapshot.isRecent(within: .seconds(30)),
           let ports = snapshot.value.first(where: { $0.name == name && $0.namespace == ref.namespace })?.service?.ports {
            let matches = ports.contains { port in
                switch target {
                case .number(let n): return port.number == n
                case .name(let n): return port.name == n
                case nil: return false
                }
            }
            if !matches { message = studioText("最近读取的 Service 未匹配此服务端口，请重新核对名称或端口号。") }
        }
        let routeTitle = route.address + " → " + name + ":" + (target?.text ?? "–")
        return .init(source: ref, title: routeTitle, message: message, action: .related(service),
                     button: studioText("定位后端 Service"),
                     question: studioText("请检查入口路径类型、默认后端和服务端口，指出尚未验证的路由条件。"))
    }

    var activeGroupPage: DesktopLogSession? {
        guard panes.sessionsVisible, sessionTab == .logs, let id = activeLog, id == aiFocus.log else { return nil }
        return logs.first { $0.id == id && $0.isGroup && $0.connection == connection }
    }

    var focusedGroup: DesktopGroupLogFocus? {
        guard let session = activeGroupPage, session.isInScope,
              let group = aiFocus.group, group.id == session.id, session.groupSnapshot != nil,
              session.outputID == group.output, session.groupPod == group.pod, session.groupRevision == group.revision,
              groupLogAccessAllowed(for: session.groupOwners) else { return nil }
        return group
    }

    func groupSuggestion(_ group: DesktopGroupLogFocus) -> PageHint {
        let hidden = max(0, group.total - group.visible)
        var lines = [studioText("采集失败 \(group.failed) 处，来源筛选隐藏 \(hidden) 个 Pod。")]
        if group.truncated { lines.append(studioText("仅统计保留的日志行，较早的内容已截断。")) }
        lines.append(studioText("文本筛选前，\(group.errors.count) 个 Pod 共记录 \(group.lines) 行错误。相同级别不能证明原因相同。"))
        var details = group.revisions.sorted { $0.key < $1.key }.map { $0.key + " · " + String($0.value) }
        if let first = group.firstError, let last = group.lastError {
            details.append(first.formatted() + " → " + last.formatted())
        }
        details += group.patterns.sorted { $0.key < $1.key }.map { $0.key + " · " + String($0.value) }
        let target = group.errors.first
        return .init(source: nil, title: group.pod ?? group.revision ?? studioText("组日志"),
                     message: lines.joined(separator: " "),
                     action: target.map { .page(.singleLog(group.id, group.output, $0)) },
                     button: target == nil ? nil : studioText("定位单个 Pod"),
                     details: details, detailsTitle: studioText("修订与错误特征"))
    }

    var pulseSuggestion: PageHint? {
        guard let data = aiFocus.pulse, data.identity == inventoryAccess.identity,
              data.namespace == namespace, data.revision == revision,
              data.stamps.allSatisfy({ $0.isVisible(in: inventoryAccess) }) else { return nil }
        let title = studioText("概览") + " · " + namespace.title
        let details = data.failures + data.coverage
        if let target = data.targets.first {
            let message = data.failures.isEmpty ? studioText("优先核对 \(target.name) 的状态和事件。")
                : studioText("部分数据不可用。已读取的异常中，先核对 \(target.name)。")
            return .init(source: nil, title: title, message: message, action: .page(.pulse(target)),
                         button: studioText("定位受影响资源"), details: details)
        }
        if !data.failures.isEmpty {
            return .init(source: nil, title: title, message: studioText("有 \(data.failures.count) 类数据未能刷新，无法确认是否恢复。"),
                         details: details, detailsTitle: studioText("查看失败范围"))
        }
        if let item = aiAssistant.sessions.first(where: {
            !$0.archived && !$0.expired && ($0.approval != nil || $0.unread) && $0.scope.map(matchesAIEnvironment) == true
        }) {
            return .init(source: nil, title: title, message: studioText("当前环境有待确认的材料或未读结果。"),
                         action: .page(.resume(item.id)), button: studioText("继续核验"), details: details)
        }
        guard !details.isEmpty else { return nil }
        return .init(source: nil, title: title, message: studioText("部分对象缺少近期采样，不能按零用量计算。"),
                     details: details, detailsTitle: studioText("查看数据缺口"))
    }
}
