import Foundation

/// Projection of the filtered table in DesktopClusterWorkbench. The filters
/// themselves stay local to the view. Only the active filter and row identities are mirrored.
struct DesktopClusterPage: Equatable {
    enum Tab: String, Identifiable {
        case overview, pods, labels, quota, fields, conditions, history, events, raw
        var id: Self { self }
    }
    enum Filter: Equatable { case reset, notReady, pool(String), quota, terminating, limited, missing }
    struct Request: Equatable {
        let id = UUID()
        let page: DesktopClusterPage
        let filter: Filter
    }
    let identity: UUID
    let kind: DesktopResourceKind
    let namespace: DesktopNamespace
    let revision: Int
    let ids: [DesktopResourceRow.ID]
    let status: String
    let eventWindow: Int
    let scope: String
    let filtered: Bool
    let allStatuses: Bool
    let poolSelected: Bool
}

extension DesktopHPADetails {
    var metricRatios: [(name: String, ratio: Double)] {
        metrics.compactMap { metric -> (name: String, ratio: Double)? in
            guard let goal = metric.goal.flatMap(DesktopCompute.quantity), goal.isFinite, goal > 0,
                  let current = metric.current.flatMap(DesktopCompute.quantity), current.isFinite, current >= 0,
                  (current / goal).isFinite else { return nil }
            return (metric.type + "/" + metric.name, current / goal)
        }.sorted { $0.ratio > $1.ratio }
    }

    var headroom: Int? {
        guard let current, let maximum, current >= 0, maximum > 0 else { return nil }
        return max(0, maximum - current)
    }

    var nearLimit: Bool {
        guard let headroom, let maximum, Double(headroom) / Double(maximum) <= 0.2 else { return false }
        return metricRatios.contains { $0.ratio > 1 }
    }

    var metricGuidance: [String] {
        var lines = [studioText("距上限可增加的副本") + " · " + (headroom.map(String.init) ?? "—")]
        let ratios = metricRatios
        lines += ratios.map { $0.name + " · " + $0.ratio.formatted(.percent.precision(.fractionLength(1))) }
        if ratios.count < metrics.count { lines.append(studioText("部分指标缺失或不可比较，不能确定主导指标。")) }
        if metrics.count > 1 { lines.append(studioText("按当前值与目标值的比例排列。实际副本还受稳定窗口、缺失样本和伸缩策略影响。")) }
        if metrics.contains(where: { $0.field == "averageUtilization" }) {
            lines.append(studioText("利用率以资源请求为基准，请核对目标容器的 requests。"))
        }
        if metrics.contains(where: { $0.type != "Resource" && $0.type != "ContainerResource" }) {
            lines.append(studioText("核对指标适配器、选择器及指标源的采样时间。"))
        }
        return lines
    }
}

extension DesktopResourceRow {
    var guidanceNodePool: String {
        labels["nodepool"] ?? labels["eks.amazonaws.com/nodegroup"] ?? labels["karpenter.sh/nodepool"]
            ?? labels["cloud.google.com/gke-nodepool"] ?? labels["agentpool"] ?? ""
    }

    func nodeComparison(in rows: [DesktopResourceRow]) -> [String] {
        guard let nodeStatus else { return [] }
        var lines = nodeStatus.transitions
        if !nodeStatus.taints.isEmpty {
            lines.append(studioText("污点键与效果") + " · " + nodeStatus.taints.joined(separator: ", "))
            lines.append(studioText("需对照目标 Pod 的容忍条件，存在污点不能证明调度失败。"))
        }
        let pool = guidanceNodePool
        guard !pool.isEmpty else { return lines }
        let peers = rows.filter { $0.reference != reference && $0.guidanceNodePool == pool &&
            $0.nodeStatus?.readiness == .ready && $0.nodeStatus?.conditions.isEmpty == true &&
            $0.nodeStatus?.schedulingDisabled == false }
        guard let first = peers.first else { return lines + [studioText("当前范围没有同池就绪对照节点。")] }
        let common = peers.dropFirst().reduce(Set(first.labels.keys)) { $0.intersection($1.labels.keys) }
        let missing = common.subtracting(labels.keys).sorted()
        lines.append(studioText("同池就绪节点") + " · " + pool + " · " + String(peers.count))
        if !missing.isEmpty {
            lines.append(studioText("对照节点均有、当前缺失的标签键") + " · " + missing.prefix(12).joined(separator: ", "))
        }
        return lines
    }

    static func ownerSummary(_ pods: [DesktopResourceRow]) -> String {
        let identities = pods.compactMap { $0.controllerOwner?.uid }.filter { !$0.isEmpty }
        return studioText("直接控制器 UID") + " · " + String(Set(identities).count)
            + " / " + studioText("无可核对控制器") + " · " + String(pods.count - identities.count)
    }

    /// Round surge up, unavailable down. Preserve an unknown or invalid budget.
    var rolloutCapacity: (extra: Int, unavailable: Int, minimum: Int, peak: Int)? {
        guard case .deployment(let policy) = workloadDetails, policy.strategy != "Recreate",
              let count = workloadProgress?.desired, count > 0 else { return nil }
        func budget(_ raw: String?, roundUp: Bool) -> Int? {
            guard let raw else { return nil }
            let percent = raw.hasSuffix("%")
            guard let value = Int(percent ? String(raw.dropLast()) : raw), value >= 0, value <= Int32.max,
                  count <= Int32.max else { return nil }
            return percent ? (count * value + (roundUp ? 99 : 0)) / 100 : value
        }
        guard let extra = budget(policy.maxSurge, roundUp: true),
              let unavailable = budget(policy.maxUnavailable, roundUp: false) else { return nil }
        let reduction = min(count, unavailable)
        return (extra, reduction, count - reduction, count + extra)
    }
}

extension DesktopWorkspace {
    func imageComparison(for row: DesktopResourceRow) -> [String]? {
        guard kind == .pods, hasVisibleInventory, listError == nil, !showingListSnapshot,
              !resourceListAccessDenied, let owner = row.controllerOwner, owner.uid?.isEmpty == false,
              row.pod != nil else { return nil }
        let revision = row.labels["controller-revision-hash"]
        guard owner.kind == .replicasets || revision?.isEmpty == false else { return nil }
        let siblings = visibleRows.filter {
            $0.controllerOwner == owner && $0.namespace == row.namespace &&
                $0.labels["controller-revision-hash"] == revision
        }
        guard siblings.count > 1, siblings.contains(where: { $0.reference == row.reference }) else { return nil }
        let lines = DesktopResourceRow.imageDifferences(siblings)
        return lines.isEmpty ? nil : lines
    }

    var currentClusterPage: DesktopClusterPage? {
        guard kind.hasClusterWorkbench, let page = aiFocus.clusterList, page.kind == kind,
              page.namespace == namespace, page.revision == revision, page.identity == inventoryAccess.identity else { return nil }
        return page
    }

    var guidanceRows: [DesktopResourceRow] {
        guard let page = currentClusterPage else { return visibleRows }
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return page.ids.compactMap { byID[$0] }
    }

    private func nearQuota(_ row: DesktopResourceRow) -> Bool {
        clusterData?.quotasByNamespace?[row.name]?.contains { ($0.utilization("pods") ?? 0) >= 0.75 } == true
    }

    /// Count only explicit references in a current, readable Pod inventory.
    /// Do not query a wider scope or mistake a missing list for zero consumers.
    private func podReferences(to visible: [DesktopResourceRow]) -> (DesktopResourceRow, [DesktopResourceRow])? {
        guard let connection, let snapshot = cachedResources(.pods, in: connection, namespace: namespace),
              snapshot.revision == revision else { return nil }
        var counts: [DesktopResourceReference: [DesktopResourceRow]] = [:]
        for pod in snapshot.value {
            for target in Set(pod.configurationReferences) where target.kind == kind && target.namespace == pod.namespace {
                counts[target, default: []].append(pod)
            }
        }
        return visible.compactMap { row -> (DesktopResourceRow, [DesktopResourceRow])? in
            let target = DesktopResourceReference(kind: kind, name: row.name, namespace: row.namespace, uid: nil)
            return counts[target].map { (row, $0) }
        }.max { $0.1.count < $1.1.count }
    }

    func extendedList(_ visible: [DesktopResourceRow], title: String) -> PageHint? {
        func locate(_ row: DesktopResourceRow, _ message: String, _ filter: DesktopClusterPage.Filter? = nil,
                    _ label: String? = nil) -> PageHint {
            if let filter, let label, currentClusterPage?.allStatuses == true {
                return .init(source: nil, title: title, message: message, action: .page(.clusterFilter(filter)), button: label)
            }
            return .init(source: nil, title: title, message: message, action: .select(row.reference),
                         button: studioText("定位 \(row.name)"))
        }
        switch kind {
        case .statefulsets, .daemonsets:
            let gaps = visible.compactMap { row -> (DesktopResourceRow, Int)? in
                guard let p = row.workloadProgress, p.currentGeneration != false, let desired = p.desired,
                      desired > 0, let actual = p.ready ?? p.current, actual < desired else { return nil }
                return (row, desired - actual)
            }
            if let (row, _) = gaps.max(by: { $0.1 < $1.1 }), let p = row.workloadProgress {
                let expected = p.desired.map(String.init) ?? "—"
                let actual = p.current.map(String.init) ?? "—"
                let ready = p.ready.map(String.init) ?? "—"
                let counts = kind == .daemonsets
                    ? studioText("期望覆盖 \(expected) · 已覆盖 \(actual) · 就绪 \(ready)")
                    : studioText("就绪 \(ready) / \(expected)，先核对未就绪实例和更新分区。")
                return locate(row, row.name + " · " + counts)
            }
        case .cronjobs, .jobs:
            if isBatchPage {
                for plan in batchOutline.plans {
                    if let job = plan.runs.first(where: { $0.batchStatus == .failed && $0.cronJobOwner == plan.row.reference }) {
                        return .init(source: nil, title: title,
                                     message: studioText("\(plan.row.name) 已触发，运行 \(job.name) 失败。先核对本次执行。"),
                                     action: .page(.batchRun(plan.row.reference, job.reference)), button: studioText("查看运行详情"))
                    }
                }
            }
            if let job = visible.first(where: { $0.batchStatus == .failed || $0.jobRun?.failureTarget == true }) {
                return locate(job, studioText("核对本次完成数、失败尝试与最终条件。一次 Pod 退出不能判定 Job 失败。"))
            }
            if let plan = visible.first(where: { $0.cronSuspended }) {
                return locate(plan, studioText("计划已暂停。核对调度设置和现有运行，暂停期间未触发不属于漏跑。"))
            }
            if batchJobHistoryIssue != nil { return .init(source: nil, title: title, message: studioText("运行历史读取不完整，无法判断计划是否触发。")) }
        case .configmaps:
            if let (row, pods) = podReferences(to: visible) {
                let count = pods.count
                return locate(row, studioText("已读取的 Pod 中有 \(count) 个引用此配置。清理前另查缩至零的工作负载和外部使用方。"))
            }
            if let row = visible.first(where: { $0.configurationKeyCount == 0 }) ?? visible.first {
                return locate(row, studioText("清理前逐项检查引用。没有可见使用方不能证明可以安全删除。"))
            }
        case .nodes:
            let offline = visible.filter { $0.nodeStatus?.readiness == .notReady }
            let cordoned = visible.filter { $0.nodeStatus?.schedulingDisabled == true }.count
            guard let row = offline.first ?? visible.first(where: { $0.nodeStatus?.conditions.isEmpty == false }) else { return nil }
            let note = studioText("未就绪 \(offline.count) · 禁止调度 \(cordoned)。两者可能重叠，禁止调度本身不代表故障。")
            let pool = row.guidanceNodePool
            if !pool.isEmpty, currentClusterPage?.poolSelected == false, offline.count > 1,
               offline.allSatisfy({ $0.guidanceNodePool == pool }) {
                return locate(row, note, .pool(pool), studioText("按节点池筛选"))
            }
            return locate(row, note, offline.count > 1 ? .notReady : nil, studioText("未就绪"))
        case .namespaces:
            let ending = visible.filter(\.namespaceTerminating)
            let quotas = visible.filter(nearQuota)
            let count = clusterData?.quotasByNamespace == nil ? "—" : String(quotas.count)
            let note = studioText("终止中 \(ending.count) · Pod 配额达到 75% 的命名空间 \(count)。提醒线不等于耗尽。")
            if let first = ending.first { return locate(first, note, .terminating, studioText("终止中")) }
            if let first = quotas.first { return locate(first, note, .quota, studioText("配额临界")) }
        case .horizontalpodautoscalers:
            let missing = visible.filter { $0.autoscaler?.metricsUnavailable == true }
            let limited = visible.filter { $0.autoscaler?.limited == true }
            let note = studioText("指标不可用 \(missing.count) · 副本受限 \(limited.count)。缺少指标不能按零负载处理。")
            if let first = missing.first { return locate(first, note, .missing, studioText("指标不可用")) }
            if let first = limited.first { return locate(first, note, .limited, studioText("副本受限")) }
            if let first = visible.first(where: { $0.autoscaler?.nearLimit == true }) {
                return locate(first, studioText("副本余量不超过上限的 20%，且有指标超过目标。请核对伸缩限制。"))
            }
        case .serviceaccounts:
            if let (row, pods) = podReferences(to: visible), pods.count > 1 {
                return locate(row, studioText("已读取的 Pod 中有 \(pods.count) 个使用此账号。先核对所属工作负载与授权路径。")
                              + " " + DesktopResourceRow.ownerSummary(pods))
            }
            if let first = visible.first { return locate(first, studioText("核对工作负载使用的身份和可见绑定。共享身份本身不能证明越权。")) }
        case .roles, .clusterroles:
            let sensitive = visible.filter { $0.access?.sensitiveRules.isEmpty == false }
            if let first = sensitive.first {
                return locate(first, studioText("含敏感资源或授权动词的角色") + " · " + String(sensitive.count))
            }
            if let first = visible.first(where: { $0.access?.aggregation == true }) {
                return locate(first, studioText("聚合角色的有效规则可能来自多个来源，请对照标签选择器和实际绑定。"))
            }
            let broad = visible.filter { ($0.access?.wildcardCount ?? 0) > 0 }
            if let first = broad.first {
                return locate(first, studioText("\(broad.count) 个角色含通配规则。先核对资源和动词，再追踪实际绑定。"))
            }
        case .rolebindings, .clusterrolebindings:
            if let invalid = visible.first(where: { $0.access?.role == nil }) {
                return locate(invalid, studioText("角色引用无法解析，需核对类型和 API 组。"))
            }
            let names = Dictionary(grouping: visible, by: \.name)
            if let first = visible.first(where: { (names[$0.name]?.count ?? 0) > 1 || ($0.access?.subjects.count ?? 0) > 1 ||
                $0.access?.role?.kind == .clusterroles }) {
                return locate(first, kind == .rolebindings
                              ? studioText("先看绑定所在的命名空间，再核对角色和主体的来源。")
                              : studioText("逐项核对集群级绑定引用的角色和主体类型，组成员仍需单独核实。"))
            }
        default: break
        }
        return nil
    }

    func extendedDetail(_ row: DesktopResourceRow, title: String, section: DesktopAIFocus.Section?) -> PageHint? {
        let ref = row.reference
        let selected = inspectorTab
        let raw = [.yaml, .describe].contains(selected) || (aiFocus.raw?.source == ref &&
            (aiFocus.raw?.format == .yaml || aiFocus.raw?.format == .describe))
        let facts = aiFocus.detail.flatMap { value -> DesktopPageDetail? in
            guard value.source == ref, value.version == row.resourceVersion, value.revision == revision,
                  value.relationsAccess?.isVisible(in: inventoryAccess) == true else { return nil }
            return value
        }
        func hint(_ message: String, _ action: DesktopAIGuidance.Action?, _ button: String?,
                  _ question: String? = nil, details: [String] = []) -> PageHint {
            .init(source: ref, title: title, message: message, action: action, button: button, question: question, details: details)
        }
        let related = DesktopAIGuidance.Action.page(.tab(.relations))
        let events = DesktopAIGuidance.Action.section(.events)
        let overview = DesktopAIGuidance.Action.page(.tab(.overview))
        if case .usagePreview = section, selected == .overview, aiFocus.raw?.source != ref {
            if ref.kind == .pods {
                return hint(studioText("先对照 P95 和峰值，再核对重启与延迟。提高申请量会减少可调度余量，降低 CPU 申请量会提高相同负载下的利用率。"),
                            .section(.conditions), studioText("查看 Pod 条件"))
            }
            if ref.kind == .horizontalpodautoscalers, aiFocus.clusterTab?.source == ref, aiFocus.clusterTab?.tab == .history {
                return hint(studioText("分别调整目标利用率和缩容窗口，比较最后一次估算。再核对控制器条件和实际伸缩记录。"),
                            .page(.clusterTab(.conditions)), studioText("查看伸缩条件"))
            }
        }
        switch ref.kind {
        case .pods where !raw && aiFocus.raw?.source != ref && section == nil:
            if let job = row.controllerOwner, job.kind == .jobs, job.uid?.isEmpty == false,
               ["Failed", "Succeeded"].contains(row.podPhase ?? ""), showsResource(.jobs) {
                return hint(studioText("任务型 Pod 已退出。先核对所属 Job 的完成条件和重试情况。"),
                            .related(job), studioText("查看所属 Job"), studioText("请区分单次尝试和 Job 的最终状态，列出尚需核验的运行记录。"))
            }
            if let time = row.deletionStarted {
                let date = time.formatted()
                let elapsed = max(0, Int(Date.now.timeIntervalSince(time)) / 60)
                return hint(studioText("删除时间 \(date)。核对宽限期、退出进度和清理事件。"),
                            events, studioText("查看终止事件"), studioText("请区分正常退出、卷卸载和控制器清理等待，指出缺少的证据。"),
                            details: [studioText("已等待约 \(elapsed) 分钟")])
            }
        case .statefulsets, .daemonsets:
            let stateful = ref.kind == .statefulsets
            let progress = row.workloadProgress
            if progress?.currentGeneration == false {
                return hint(studioText("等待控制器同步"), events, studioText("查看事件"))
            }
            let shortage = (progress?.ready ?? Int.max) < (progress?.desired ?? 0)
            let strategy = row.updateStrategy ?? "—"
            let partition = row.updatePartition.map(String.init) ?? "—"
            if selected == .relations, let target = facts?.pod {
                return hint(stateful ? studioText("核对此实例的序号、挂载和更新分区。") : studioText("检查失败实例所在节点的污点、标签与资源。"),
                            .related(target), studioText("查看异常 Pod"), studioText("比较异常实例与其他副本的调度、镜像和启动证据。"))
            }
            if selected == .events || raw {
                if stateful, let claim = facts?.dependency {
                    return hint(studioText("对照挂载事件、卷绑定与访问模式，先确认出错实例。"),
                                .related(claim), studioText("查看关联 PVC"), details: [facts?.pod?.name, claim.name].compactMap { $0 })
                }
                return hint(stateful ? studioText("从实例核对挂载失败的卷和 PVC，逐项确认绑定状态。")
                            : studioText("先定位失败节点上的新实例，核对镜像、挂载和启动事件。"),
                            related, studioText("查看关联 Pods"))
            }
            guard shortage || row.mixedRevisions || selected == .relations || row.warning else { return nil }
            let message = stateful ? studioText("策略 \(strategy) · 分区 \(partition)。旧修订可能按策略保留，先核对实例顺序。")
                : studioText("核对期望覆盖与实际就绪，再检查未覆盖节点的标签、污点和资源。")
            return hint(message, selected == .relations ? events : related,
                        selected == .relations ? studioText("查看事件") : studioText("查看关联 Pods"),
                        stateful ? studioText("根据更新策略、分区和实例序号检查阻塞原因，区分预期保留的修订。")
                            : studioText("按期望覆盖节点检查缺口，区分调度失败和启动未就绪。"))
        case .cronjobs where !raw:
            guard let timing = row.cronTiming else { return nil }
            if section == .events || section == .references {
                return hint(studioText("核对计划触发时间和历史保留数量。没有记录不能证明从未执行。"),
                            section == .events ? related : events, section == .events ? studioText("展开执行记录") : studioText("查看调度事件"),
                            studioText("请按时区、并发策略和历史保留设置核对执行记录。"),
                            details: row.batchWindow(at: nil, runs: nil))
            }
            if case .cronJob(let policy) = row.workloadDetails, let active = policy.active, active > 0, !timing.suspended {
                let concurrency = policy.concurrencyPolicy ?? "Allow"
                return hint(studioText("仍有 \(active) 个运行，策略 \(concurrency)。检查下一周期是否可能重叠。"),
                            related, studioText("展开执行记录"), studioText("对照活跃运行、调度间隔和并发策略，列出重叠或跳过的可能条件。"))
            }
            let note = timing.suspended ? studioText("计划已暂停。核对调度设置和现有运行，暂停期间未触发不属于漏跑。")
                : timing.timeZoneName == nil ? studioText("未显式设置时区。需先确认控制器时区，不能按本机时间推算。")
                : studioText("核对调度表达式、时区与最近实际运行。预计时间不保证执行。")
            return hint(note, section == .schedule ? related : .section(.schedule),
                        section == .schedule ? studioText("展开执行记录") : studioText("查看调度设置"),
                        details: [timing.expression, timing.timeZoneName ?? "—", timing.concurrencyPolicy])
        case .jobs where !raw:
            if let run = row.jobRun, let started = run.started, run.finished == nil, let seconds = run.activeDeadlineSeconds,
               seconds > 0, row.batchStatus == .running, run.failureTarget == false {
                let due = started.addingTimeInterval(TimeInterval(seconds)).formatted()
                return hint(studioText("按启动时间和 activeDeadlineSeconds 估算期限为 \(due)。请核对挂起与恢复记录，以及控制器条件。"),
                            section == .events ? related : events, section == .events ? studioText("查看关联 Pods") : studioText("查看事件"))
            }
            if section == .jobSource || section == nil, let comparison = jobComparison(for: row),
               comparison.noteworthy, !raw {
                let current = comparison.selected.seconds.formatted(.number.precision(.fractionLength(0...1)))
                let median = comparison.median.formatted(.number.precision(.fractionLength(0...1)))
                let message = studioText("本次成功耗时 \(current) 秒，之前 \(comparison.previous.count) 次成功运行的中位数为 \(median) 秒。先对照镜像、参数和资源申请。")
                return hint(message, section == nil ? .section(.jobSource) : nil,
                            section == nil ? studioText("对照历史运行") : nil,
                            details: [studioText("仅对比同一计划、触发方式和完成目标。耗时变化不能单独证明性能退化。")])
            }
            if let pod = facts?.pod {
                return hint(studioText("从最早可见的失败 Pod 起，对照同一 Job 的后续尝试。"),
                            .related(pod), studioText("查看失败 Pod"), studioText("请对照最早失败尝试、后续重试和最终完成条件。"))
            }
            guard let job = row.jobRun, row.batchStatus != .succeeded else { return nil }
            let failures = job.failed.map(String.init) ?? "—"
            return hint(studioText("完成 \(job.completion) · 失败尝试 \(failures)。以 Job 的最终条件判断结果。"),
                        section == .references ? events : related, section == .references ? studioText("查看事件") : studioText("查看关联 Pods"),
                        studioText("请区分执行失败、仍在重试和等待创建，指出需要核对的时间与条件。"))
        case .services where selected == .events || selected == .relations:
            return hint(studioText("对照端点与发布事件的时间。单次读取无法确认变化趋势。"),
                        selected == .events ? related : .section(.endpoints),
                        selected == .events ? studioText("关联资源") : studioText("查看后端端点"),
                        studioText("请列出发布和端点变动之间还需核实的时间证据。"))
        case .ingresses where raw || selected == .events:
            let warning = facts.flatMap { $0.eventsAccess?.isVisible(in: inventoryAccess) == true ? $0.latestWarning : nil }
            let controller = row.ingress?.className ?? "—"
            return hint(studioText("对照控制器事件、Host 和路径类型，确认规则是否被接收。"),
                        raw ? events : overview, raw ? studioText("查看事件") : studioText("查看路由规则"),
                        studioText("请按控制器事件核对路由和服务端口，列出尚未验证的条件。"),
                        details: ["IngressClass · " + controller, warning ?? studioText("未确认控制器是否已同步。")])
        case .configmaps where raw || selected == .metadata:
            return hint(row.immutableConfiguration ? studioText("配置不可变。先核对管理来源及所有使用方。")
                        : studioText("核对版本和变更来源。原始配置及注解仅在本机查看。"),
                        raw ? .page(.tab(.metadata)) : related, raw ? studioText("元数据") : studioText("查看使用方"))
        case .serviceaccounts where shows(.rbac) && !raw:
            return hint(studioText("区分当前凭据与工作负载身份。按命名空间、资源和动词核对具体权限。"),
                        .page(.identity), studioText("检查权限"))
        case .roles, .clusterroles:
            guard !raw, let access = row.access else { return nil }
            let summary = studioText("\(access.rules.count) 条规则，含通配符 \(access.wildcardCount) 条。分别核对命名空间绑定和集群级绑定。")
            var details = [studioText("核对 API 组、资源、子资源、动词和名称限制。规则存在不代表已授予主体。")]
            if access.aggregation {
                details.append(studioText("聚合角色的有效规则可能来自多个来源，请对照标签选择器和实际绑定。"))
            }
            details += access.sensitiveRules
            return hint(summary, selected == .relations ? overview : related,
                        selected == .relations ? studioText("授权规则") : studioText("追踪关联绑定"),
                        details: details)
        case .rolebindings, .clusterrolebindings:
            guard !raw, let access = row.access else { return nil }
            let note = ref.kind == .rolebindings ? studioText("授权范围是绑定所在的命名空间，即使引用 ClusterRole 也不会扩大范围。")
                : studioText("核对集群范围授权的主体类型和角色，不从组名推断成员。")
            let role = access.role.flatMap { showsResource($0.kind) ? $0 : nil }
            let counts = access.bindingSummary
            return hint(note, role.map { .related($0) } ?? related, role == nil ? studioText("关联资源") : studioText("查看被引用角色"),
                        details: counts)
        case .nodes, .namespaces, .horizontalpodautoscalers:
            guard !raw else { return nil }
            // Finder, relation and tree results use the generic inspector. Share object
            // facts but never issue a jump into a cluster tab that isn't mounted there.
            let primary = foundInspection == nil && relationInspection == nil && xrayRequest == nil &&
                !isShowingCustomResources && selectedRow?.reference == ref
            let tab = primary && aiFocus.clusterTab?.source == ref ? aiFocus.clusterTab?.tab : nil
            let fallback = selected == .events ? overview : events
            let fallbackLabel = selected == .events ? studioText("概览") : studioText("查看事件")
            if ref.kind == .nodes, let node = row.nodeStatus {
                if primary && (tab == .labels || selected == .events) {
                    return hint(studioText("对照节点池、区域标签和工作负载调度约束，确认故障是否集中。"),
                                selected == .events ? .page(.clusterTab(.labels)) : events,
                                selected == .events ? studioText("对照节点标签") : studioText("查看事件"),
                                details: row.nodeComparison(in: rows))
                }
                let affected = primary ? clusterData?.podsByNode?[ref.name]?.filter { [.failure, .unready, .waiting].contains(DesktopPodState($0)) } : nil
                if tab == .pods, let pods = affected, let first = pods.first(where: { $0.reference.uid?.isEmpty == false }) {
                    let groups = Dictionary(grouping: pods, by: \.status).map { $0.key + " · " + String($0.value.count) }.sorted()
                    let coverage = clusterNamespaceScope.title + " · " + DesktopResourceRow.ownerSummary(pods)
                    return hint(studioText("当前范围 \(pods.count) 个 Pod 待检查。共同节点只能说明关联，请对照条件变化时间。"),
                                .related(first.reference), studioText("查看异常 Pod"),
                                studioText("核对节点条件和 Pod 异常的时间关系，并说明命名空间覆盖范围。"), details: [coverage] + groups)
                }
                guard node.readiness != .ready || !node.conditions.isEmpty else { return nil }
                return hint(studioText("先确认节点 Ready 和压力条件的变化原因。缺少采样时不能推断负载过高。"),
                            primary ? (tab == .pods ? events : .page(.clusterTab(.pods))) : fallback,
                            primary ? (tab == .pods ? studioText("查看事件") : studioText("查看受影响 Pod")) : fallbackLabel,
                            studioText("核对节点条件、调度状态和压力事件，区分已证实结论与缺失采样。"), details: node.transitions)
            }
            if ref.kind == .namespaces {
                if tab == .labels {
                    let keys = ["team", "environment"].filter { row.labels[$0] != nil }
                    return hint(studioText("核对标签是否被网络策略或命名空间选择器引用。没有团队规范时，不判断必填项或归属。"),
                                .page(.clusterTab(.overview)), studioText("概览"),
                                details: keys.map { $0 + " · " + studioText("已设置") })
                }
                if tab == .quota, let quotas = visibleQuotas(for: ref) {
                    let available = quotas.filter { $0.hardLimits["pods"] != nil && !$0.id.isEmpty }
                    let selectedQuota = available.first { $0.id == aiFocus.quotaPreview?.id }
                    guard let quota = selectedQuota ?? available.max(by: {
                        ($0.utilization("pods") ?? -1) < ($1.utilization("pods") ?? -1)
                    }) else { return nil }
                    guard let estimate = quota.podHeadroom(adding: 0) else {
                        return hint(studioText("缺少已用量或上限，无法估算余量。"), nil, nil, details: [quota.metadata.name])
                    }
                    let note = studioText("\(quota.metadata.name) 已用 \(estimate.used) / \(estimate.limit)，还可新增 \(estimate.left) 个 Pod。")
                    if row.namespaceTerminating {
                        return hint(studioText("核对终止条件、残留对象和清理事件，确认哪些控制器尚未完成。"), events, studioText("查看事件"))
                    }
                    if selectedQuota != nil, let extra = aiFocus.quotaPreview?.extra, let result = quota.podHeadroom(adding: extra) {
                        let forecast = result.deficit > 0
                            ? studioText("按 \(quota.metadata.name) 估算，新增 \(extra) 个 Pod 还缺 \(result.deficit) 个名额。")
                            : studioText("按 \(quota.metadata.name) 估算，新增 \(extra) 个 Pod 后还剩 \(result.left - extra) 个名额。")
                        let comparisons = available.filter { $0.id != quota.id }.map { other -> String in
                            let title = [other.metadata.name, other.scopeDescription].filter { !$0.isEmpty }.joined(separator: " · ")
                            guard let limit = other.podHeadroom(adding: extra) else { return title + " · " + studioText("未知") }
                            return title + " · " + studioText("剩余") + " " + String(max(0, limit.left - extra))
                                + " · " + studioText("缺口") + " " + String(limit.deficit)
                        }
                        return hint(forecast, nil, nil, details: [note, studioText("按此配额单独估算。另查作用范围、发布额外副本和其他限制。")] + comparisons)
                    }
                    return hint(note, .page(.previewQuota(quota.id)), studioText("预演新增副本"),
                                details: [quota.scopeDescription].filter { !$0.isEmpty })
                }
                if row.namespaceTerminating {
                    return hint(studioText("核对终止条件、残留对象和清理事件，确认哪些控制器尚未完成。"),
                                fallback, fallbackLabel,
                                studioText("请列出命名空间终止时仍需核对的资源、权限与控制器状态。"))
                }
                if primary, tab != .quota, visibleQuotas(for: ref)?.contains(where: { ($0.utilization("pods") ?? 0) >= 0.75 }) == true {
                    return hint(studioText("Pod 配额已达到提醒线。核对作用范围和本次新增需求。"),
                                .page(.clusterTab(.quota)), studioText("配额"))
                }
            }
            if ref.kind == .horizontalpodautoscalers, tab == .history {
                guard let history = aiFocus.scaleHistory, history.source == ref, history.revision == revision,
                      history.access.isVisible(in: inventoryAccess), history.reversals > 0 else { return nil }
                return hint(studioText("已确认 \(history.reversals) 次方向变化。请对照负载与扩缩间隔，方向变化本身不能证明抖动。"),
                            events, studioText("查看事件"))
            }
            if let hpa = row.autoscaler, hpa.metricsUnavailable || hpa.limited || hpa.nearLimit || hpa.desired == hpa.maximum && hpa.maximum != nil {
                let note = hpa.metricsUnavailable ? studioText("先核对指标来源和 ScalingActive，再查看采集事件。")
                    : studioText("对照建议副本、上限和新副本就绪情况，单次读数不足以调整上限。")
                let policy = [hpa.current, hpa.desired, hpa.maximum].map { $0.map(String.init) ?? "—" }.joined(separator: " / ")
                let target = hpa.targetDisplay + " · " + studioText("当前 / 建议 / 上限") + " · " + policy
                return hint(note, primary ? (tab == .conditions ? events : .page(.clusterTab(.conditions))) : fallback,
                            primary ? (tab == .conditions ? studioText("查看事件") : studioText("查看伸缩条件")) : fallbackLabel,
                            details: [target] + hpa.metricGuidance + hpa.conditions.map { [$0.type, $0.status, $0.reason].filter { !$0.isEmpty }.joined(separator: " · ") })
            }
        default: break
        }
        return nil
    }
}
