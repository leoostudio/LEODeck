import Combine
import Foundation

@MainActor
final class CrashLoopCase: ObservableObject {
    enum Step: Int { case diagnose, compare, plan, submitted, verifying, recovered, report }
    enum Business { case unknown, failed, passed }

    // A structured, operator-confirmed cause avoids copying arbitrary log text into reports.
    enum Cause: CaseIterable {
        case unknown, application, configuration, dependency, probe, memory, image, registry, network
        var label: String {
            switch self {
            case .unknown: studioText("尚未确认")
            case .application: studioText("应用启动错误")
            case .configuration: studioText("配置引用错误")
            case .dependency: studioText("外部依赖异常")
            case .probe: studioText("探针配置错误")
            case .memory: studioText("内存预算不足")
            case .image: studioText("镜像版本或平台错误")
            case .registry: studioText("镜像仓库权限")
            case .network: studioText("网络或证书异常")
            }
        }
    }

    @Published var confirmedCause = Cause.unknown {
        didSet {
            guard oldValue != confirmedCause else { return }
            if confirmedCause == .unknown {
                timeline.record(.withdrawn, studioText("原因确认已撤销。"))
            } else {
                confirmedHypothesis = nil
                timeline.record(.confirmed, studioText("用户确认的原因 · \(confirmedCause.label)"))
            }
        }
    }
    @Published private(set) var timeline: CrashLoopTimeline
    private var checkedTurns: [UUID] = []
    @Published private(set) var confirmedHypothesis: CrashLoopEvidence.Hypothesis?
    @Published private(set) var evidence: CrashLoopEvidence
    private var eventSummaries: [DesktopResourceRow]?

    // An operator decision is local to the evidence snapshot. It never grants write access.
    func confirmCause(_ hypothesis: CrashLoopEvidence.Hypothesis?) {
        guard !busy, hypothesis.map(evidence.hypotheses.contains) ?? true,
              hypothesis != confirmedHypothesis || confirmedCause != .unknown else { return }
        confirmedCause = .unknown
        if let hypothesis {
            timeline.record(.confirmed, studioText("用户确认的原因 · \(hypothesis.report)"))
        } else if confirmedHypothesis != nil {
            timeline.record(.withdrawn, studioText("原因确认已撤销。"))
        }
        confirmedHypothesis = hypothesis
    }

    func recordCrossCheck(_ check: CrashLoopCrossCheck, turn: AIDiagnosisTurn) {
        guard !checkedTurns.contains(turn.id) else { return }
        checkedTurns.append(turn.id)
        if checkedTurns.count > CrashLoopTimeline.limit { checkedTurns.removeFirst() }
        timeline.record(.crossCheck, "AI · " + check.report)
    }

    private func updateEvidence() {
        if confirmedHypothesis != nil { timeline.record(.withdrawn, studioText("证据已更新，请重新确认原因。")) }
        confirmedHypothesis = nil
        evidence = CrashLoopEvidence(exit: exit, comparison: comparison, log: log, events: eventSummaries)
    }
    @Published private(set) var endpointSummary: [String] = []
    @Published private(set) var verificationStartedAt: Date?
    @Published private(set) var lastSampleAt: Date?
    @Published private(set) var resetReason: String?
    let scope: AIPodScope
    let started = Date()
    @Published private(set) var findings: PodFindings?
    let previousRounds: [String]
    @Published private(set) var submittedAt: Date?
    @Published private(set) var external = false
    @Published private(set) var previouslyRead: AILogEvidence?
    private let metric: DesktopPodMetric?
    var supportedReferences: [CrashTemplate.Reference] { evidence.correlated }

    var failures: [CrashExit] {
        let items = observation.last?.members.compactMap(\.failure) ?? []
        return items.filter { $0.kind != exit.kind } + items.filter { $0.kind == exit.kind }
    }

    var nextCheck: PodCheck? {
        if exit.previous != nil && log == nil && exit.kind == .crash { return .previousLog }
        return comparison != nil ? .compare : nil
    }
    @Published private(set) var exit: CrashExit
    @Published private(set) var comparison: CrashComparison?
    @Published private(set) var target: MaintenanceTarget?
    @Published private(set) var log: AILogEvidence?
    @Published private(set) var busy = false
    @Published private(set) var issue: String?
    @Published private(set) var contextNotice: String?
    @Published private(set) var observation = CrashObservation()
    @Published private(set) var operation: String?
    @Published private(set) var unverified = false
    @Published private(set) var recoveredAt: Date?
    @Published private(set) var endpoints: [String] = []
    @Published private(set) var business = Business.unknown
    @Published var step = Step.diagnose
    private var expected: Data?
    private var task: Task<Void, Never>?
    private var requestID: UUID?
    private var restore: CrashTemplate.Reference?

    init(scope: AIPodScope, exit: CrashExit, metric: DesktopPodMetric? = nil, previousRounds: [String] = [],
         history: CrashLoopTimeline? = nil) {
        self.metric = metric
        self.previousRounds = Array(previousRounds.suffix(8))
        self.scope = scope
        self.exit = exit
        evidence = CrashLoopEvidence(exit: exit, comparison: nil, log: nil)
        var events = history ?? CrashLoopTimeline()
        events.begin(exit, at: started)
        timeline = events
    }

    func cancel() {
        task?.cancel()
        task = nil
        busy = false
        if step == .verifying {
            timeline.record(.interrupted, studioText("已停止观察，持续恢复尚未确认。"))
            observation = .init()
            step = .submitted
        }
    }

    private func run(verifying: Bool = false, _ body: @escaping @MainActor () async throws -> Void) {
        cancel()
        busy = true
        issue = nil
        if verifying {
            let requested = Date()
            verificationStartedAt = requested
            timeline.record(.verifying, external ? studioText("已从外部处理路径开始验证。") : studioText("开始验证恢复"), at: requested)
            step = .verifying
        }
        task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await body()
            } catch {
                guard let self, !Task.isCancelled else { return }
                if (error as? DesktopReadError)?.accessDenial == .forbidden {
                    issue = studioText("读取权限不足，无法确认状态。请检查当前身份的访问权限。")
                } else if error is ResourceMutationFailure {
                    issue = studioText("目标、退出记录或模板已变化。请重新核对，不能据此确认恢复。")
                } else {
                    issue = studioText("读取失败或超时。请核对连接、权限和目标后重试。")
                }
                if step == .verifying {
                    if let issue { timeline.record(.interrupted, issue) }
                    observation = .init()
                    step = .submitted
                }
            }
            if !Task.isCancelled { self?.busy = false; self?.task = nil }
        }
    }

    func refresh(container: String? = nil, check: PodCheck? = nil) {
        guard operation == nil, !busy else { return }
        let selected = container ?? exit.container
        requestID = nil
        restore = nil
        comparison = nil
        findings = nil
        eventSummaries = nil
        if let log { previouslyRead = log }
        log = nil
        confirmedCause = .unknown
        updateEvidence()
        contextNotice = nil
        step = .diagnose
        run { [self] in
            let row = try await DesktopResourceReader.row(scope.pod, in: scope.connection)
            try Task.checkCancellation()
            guard let current = CrashExit(row, container: selected) else { throw ResourceMutationFailure.conflict }
            if current.container != exit.container {
                timeline.record(.containerChanged, studioText("已切换排查容器。"))
            }
            if current != exit { timeline.detect(current) }
            exit = current
            if let bound = current.previous, previouslyRead?.exit == bound {
                log = previouslyRead
                previouslyRead = nil
            }
            updateEvidence()
            let warnings = try? await DesktopResourceReader.events(for: scope.pod, in: scope.connection)
            try Task.checkCancellation()
            eventSummaries = warnings?.lazy.filter { $0.warning && $0.eventDetail?.target == current.pod }
                .prefix(100).map(\.sharedSummary)
            if let eventSummaries { timeline.warnings(eventSummaries, exit: current) }
            updateEvidence()
            findings = PodFindings(row: row, exit: current, warnings: warnings, metric: metric)
            guard row.controllerOwner?.kind == .replicasets else {
                target = nil
                contextNotice = studioText("没有可核对的 Deployment。仅验证原 Pod，不跟随同名替代实例。")
                return
            }
            do {
                let deployment = try await CrashReader.deployment(for: row, connection: scope.connection)
                try Task.checkCancellation()
                guard target == nil || target?.resource == deployment.resource else { throw ResourceMutationFailure.targetChanged }
                target = deployment
                let result = try await CrashReader.compare(deployment, pod: row, exit: current)
                try Task.checkCancellation()
                comparison = result
                timeline.snapshot(result)
                updateEvidence()
                if check == .compare { step = .compare }
            } catch {
                try Task.checkCancellation()
                contextNotice = studioText("无法核对修订。请检查工作负载权限或刷新状态。仍可排查容器，变更入口已关闭。")
            }
        }
    }

    func showEvents(in workspace: DesktopWorkspace) {
        run { [self, weak workspace] in
            let row = try await DesktopResourceReader.row(scope.pod, in: scope.connection)
            try Task.checkCancellation()
            guard let workspace, workspace.crashLoop === self,
                  workspace.inspectFoundResource(row, in: scope.connection, workspaceNamespace: scope.workspaceNamespace)
            else { throw ResourceMutationFailure.changedScope }
            workspace.inspectorTab = .events
            workspace.showingCrashLoop = false
        }
    }

    func collectLog(strict: Bool) {
        guard !busy, step == .diagnose, exit.previous != nil, operation == nil else { return }
        if let log { previouslyRead = log }
        log = nil
        updateEvidence()
        run { [self] in
            let value = try await CrashReader.previousLog(scope, exit: exit, strict: strict)
            try Task.checkCancellation()
            log = value
            timeline.record(.log, studioText("已读取并核对上次退出日志。"), at: value.capturedAt)
            updateEvidence()
            if previouslyRead?.exit == value.exit { previouslyRead = nil }
        }
    }

    func matches(_ id: UUID) -> Bool { requestID == id }

    private func checkTarget(_ comparison: CrashComparison) async throws {
        let current = try await DesktopResourceReader.row(scope.pod, in: scope.connection)
        guard CrashExit(current, container: exit.container) == exit,
              try await CrashReader.deployment(for: current, connection: scope.connection).resource == comparison.target.resource
        else { throw ResourceMutationFailure.conflict }
        let state = try await CrashReader.read(comparison.target, container: exit.container)
        try Task.checkCancellation()
        guard state.revision == comparison.revision, state.template.digest == comparison.current.digest
        else { throw ResourceMutationFailure.conflict }
    }

    func revalidate(_ id: UUID, rollback: MaintenancePreview? = nil, revision: Int64? = nil) async throws {
        guard matches(id), let comparison, step == .plan else { throw ResourceMutationFailure.changedScope }
        try await checkTarget(comparison)
        guard matches(id), step == .plan, restore.map({ supportedReferences.contains($0) }) ?? true else {
            throw ResourceMutationFailure.changedScope
        }
        if let rollback {
            guard rollback.requestID == id, rollback.currentRevision == comparison.revision,
                  let revision, revision == comparison.previousRevision, let previous = comparison.previous,
                  let selected = rollback.revisions.first(where: { $0.id == revision }),
                  try CrashTemplate.digest(CrashTemplate.template(selected.template)) == previous.digest
            else { throw ResourceMutationFailure.conflict }
        }
    }

    func draft(_ preview: ResourceMutationPreview) async throws -> String? {
        guard matches(preview.requestID), let comparison, let original = preview.original,
              try CrashTemplate.digest(CrashTemplate.template(original)) == comparison.current.digest else {
            throw ResourceMutationFailure.conflict
        }
        guard let restore else { return nil }
        guard supportedReferences.contains(restore) else { throw ResourceMutationFailure.conflict }
        let data = try comparison.current.restoring(restore, in: original, container: exit.container)
        return try await ConfigurationYAMLParser.renderResource(data)
    }

    func present(_ workspace: DesktopWorkspace, workbench: WorkbenchModel, rollback: Bool = false,
                 reference: CrashTemplate.Reference? = nil) {
        guard let comparison, comparison.onCurrent, !busy, step == .plan, operation == nil,
              reference.map({ supportedReferences.contains($0) }) ?? true else { return }
        run { [self, weak workspace, weak workbench] in
            try await checkTarget(comparison)
            let workload = comparison.target
            guard let workspace, let workbench, workspace.crashLoop === self,
                  workspace.matches(scope.connection, workbench: workbench), !workspace.changingContext,
                  !workspace.readOnly, !workbench.isReadOnly(scope.connection), workspace.namespace == scope.workspaceNamespace,
                  workspace.inventoryAccess.authenticationIssue == nil, workspace.dialogs.maintenanceRequest == nil,
                  workspace.dialogs.resourceMutation == nil else { throw ResourceMutationFailure.changedScope }
            restore = reference
            if rollback {
                guard comparison.previous != nil, let revision = comparison.previousRevision else { throw ResourceMutationFailure.conflict }
                let request = MaintenanceRequest(fromCrashLoop: true, action: .rollback, target: workload, input: .value(String(revision)),
                                                 workspaceNamespace: scope.workspaceNamespace)
                requestID = request.id
                workspace.dialogs.maintenanceRequest = request
            } else {
                let request = ResourceMutationRequest(fromCrashLoop: true, action: .editYAML, target: workload, workspaceNamespace: scope.workspaceNamespace)
                requestID = request.id
                workspace.dialogs.resourceMutation = request
            }
        }
    }

    func submitted(id: UUID, action: String, manifest: Data?, uncertain: Bool) {
        guard matches(id) else { return }
        requestID = nil
        restore = nil
        expected = manifest.flatMap { try? CrashTemplate.digest(CrashTemplate.template($0)) }
        let receipt = Date()
        submittedAt = receipt
        operation = action
        unverified = uncertain || expected == nil
        if unverified {
            timeline.record(.uncertain, studioText("变更回执不确定，请单独核对。"), at: receipt)
        } else {
            timeline.record(.submitted, studioText("变更已提交，恢复状态待验证。"), at: receipt)
        }
        step = .submitted
    }

    func verify() {
        guard !busy else { return }
        if operation != nil && expected == nil {
            issue = studioText("目标、退出记录或模板已变化。请重新核对，不能据此确认恢复。")
            return
        }
        requestID = nil
        restore = nil
        external = operation == nil
        lastSampleAt = nil
        resetReason = nil
        observation = .init()
        recoveredAt = nil
        business = .unknown
        endpoints = []
        endpointSummary = []
        run(verifying: true) { [self] in
            let start = ContinuousClock.now
            while !Task.isCancelled {
                let sample = try await CrashSample.read(scope: scope, container: exit.container, target: target, expected: expected)
                try Task.checkCancellation()
                if ContinuousClock.now - start >= .seconds(900) {
                    step = .submitted
                    issue = studioText("15 分钟内未确认持续恢复。请核对最新异常和发布状态。")
                    if let issue { timeline.record(.interrupted, issue) }
                    return
                }
                if observe(sample, at: .now) { return }
                try await Task.sleep(for: .seconds(15))
            }
        }
    }

    func observe(_ sample: CrashSample, at time: ContinuousClock.Instant) -> Bool {
        guard step == .verifying else { return false }
        let prior = observation.last
        let observed = Date()
        lastSampleAt = observed
        let stable = observation.record(sample, at: time)
        if let prior, prior.healthy, observation.didReset {
            if prior.revision != sample.revision || prior.generation != sample.generation || prior.desired != sample.desired {
                resetReason = studioText("发布版本或副本目标发生变化，重新计时。")
            } else if prior.members.map(\.pod) != sample.members.map(\.pod) {
                resetReason = studioText("副本已替换，重新计时。")
            } else if prior.members.map(\.restarts) != sample.members.map(\.restarts) {
                resetReason = studioText("重启计数发生变化，重新计时。")
            } else {
                resetReason = studioText("就绪状态或采样中断，重新计时。")
            }
            if let resetReason { timeline.record(.reset, resetReason, at: observed) }
        }
        if failures.contains(where: { $0.kind != exit.kind }) {
            step = .submitted
            issue = studioText("发现不同的故障，已暂停观察。请核对新证据。")
            if let issue { timeline.record(.interrupted, issue, at: observed) }
            return true
        }
        if sample.healthy, prior?.healthy != true || observation.didReset {
            timeline.record(.ready, studioText("就绪 \(sample.readyCount)/\(sample.desired)"), at: observed)
        }
        guard stable else { return false }
        recoveredAt = observed
        timeline.record(.stable, studioText("就绪 \(sample.readyCount)/\(sample.desired) · 连续观察 \(observation.seconds) 秒，无新增重启。"), at: observed)
        step = .recovered
        return true
    }

    // A replacement Pod gets its own diagnosis. Never attach the original logs or pending write.
    func investigate(_ failure: CrashExit, in workspace: DesktopWorkspace) {
        guard observation.last?.members.contains(where: { $0.failure == failure }) == true else { return }
        cancel()
        step = .submitted
        run { [self, weak workspace] in
            let row = try await DesktopResourceReader.row(failure.pod, in: scope.connection)
            guard CrashExit(row, container: failure.container) == failure else { throw ResourceMutationFailure.conflict }
            if let target {
                guard try await CrashReader.deployment(for: row, connection: scope.connection).resource == target.resource
                else { throw ResourceMutationFailure.targetChanged }
            } else if row.reference != scope.pod { throw ResourceMutationFailure.targetChanged }
            try Task.checkCancellation()
            guard let workspace, workspace.crashLoop === self, !workspace.changingContext,
                  workspace.inventoryAccess.authenticationIssue == nil,
                  workspace.connection == scope.connection, workspace.namespace == scope.workspaceNamespace else {
                throw ResourceMutationFailure.changedScope
            }
            let nextScope = AIPodScope(connection: scope.connection, workspaceNamespace: scope.workspaceNamespace, pod: row.reference)
            let next = CrashLoopCase(scope: nextScope, exit: failure, metric: workspace.aiAssistant.metricForScope?(nextScope),
                                     previousRounds: previousRounds + [roundReport], history: timeline)
            workspace.crashLoop = next
            workspace.showingCrashLoop = true
            next.refresh()
        }
    }

    private func recheck(_ baseline: CrashSample) async throws -> CrashSample {
        let current = try await CrashSample.read(scope: scope, container: exit.container, target: target, expected: expected)
        try Task.checkCancellation()
        guard current == baseline, current.healthy else {
            recoveredAt = nil
            business = .unknown
            endpoints = []
            endpointSummary = []
            timeline.record(.interrupted, studioText("复核时目标状态已变化，请重新验证恢复。"))
            step = .submitted
            throw ResourceMutationFailure.conflict
        }
        return current
    }

    func inspectEndpoints() {
        guard let baseline = observation.last, recoveredAt != nil else { return }
        endpoints = []
        endpointSummary = []
        run { [self] in
            let current = try await recheck(baseline)
            guard let pod = current.members.first?.pod else { throw ResourceMutationFailure.conflict }
            let row = try await DesktopResourceReader.row(pod, in: scope.connection)
            let services = try await DesktopResourceReader.list(.services, in: scope.connection, namespace: .named(pod.namespace))
            let matches = DesktopResourceRelations.matchingServices(for: row, among: services)
            let members = Set(current.members.map(\.pod))
            var lines: [String] = []
            var coverage: [String] = []
            for service in matches.prefix(5) where service.uid?.isEmpty == false {
                try Task.checkCancellation()
                let items = try await DesktopResourceRelations.readyEndpointPods(for: service, in: scope.connection)
                let ready = items.intersection(members)
                coverage.append(studioText("就绪端点覆盖 \(ready.count)/\(members.count) 个目标 Pod"))
                lines.append(studioText("\(service.name) · 就绪端点覆盖 \(ready.count)/\(members.count) 个目标 Pod"))
            }
            try Task.checkCancellation()
            if matches.count > 5 { lines.append(studioText("仅检查前 5 个匹配的 Service。")) }
            endpointSummary = coverage
            endpoints = lines.isEmpty ? [studioText("未找到可核对的 Service。")] : lines
            timeline.record(.endpoints, coverage.isEmpty ? studioText("未找到可核对的 Service。") : coverage.joined(separator: " · "))
        }
    }

    func recordBusiness(_ result: Business) {
        guard !busy, recoveredAt != nil, let baseline = observation.last else { return }
        if result == .passed {
            run { [self] in
                _ = try await recheck(baseline)
                if business != .passed { timeline.record(.businessPassed, studioText("用户已确认业务恢复")) }
                business = .passed
                step = .report
            }
        } else {
            if business != result || (step != .report && result == .unknown) {
                if result == .failed {
                    timeline.record(.businessFailed, studioText("业务仍异常"))
                } else {
                    timeline.record(.businessUnknown, studioText("业务未验证"))
                }
            }
            business = result
            step = result == .failed ? .recovered : .report
        }
    }

    var report: String {
        (previousRounds + [roundReport]).joined(separator: "\n\n---\n\n")
    }

    private var roundReport: String {
        let result = switch business {
        case .passed: studioText("用户已确认业务恢复")
        case .failed: studioText("业务仍异常")
        case .unknown: studioText("业务未验证")
        }
        var lines = ["## \(exit.title) · \(started.ISO8601Format())"]
        if exit.kind == .crash || exit.kind == .memory {
            lines.append(studioText("故障快照 · 重启 \(exit.restarts) 次 · 退出码 \(exit.code.map(String.init) ?? "—")"))
            if let time = exit.finished, DesktopCronJobTiming.timestamp(time) != nil { lines.append(time) }
        }
        if exit.status == "CrashLoopBackOff" { lines.append(evidence.report) }
        if let comparison { lines.append(comparison.summary) }
        if log?.exit != nil { lines.append(studioText("已读取并核对上次退出日志。")) }
        if !supportedReferences.isEmpty {
            lines.append(studioText("日志与修订差异均指向缺失的配置引用，仍需验证。"))
        }
        if let hint = findings?.hint { lines.append(hint) }
        if let last = observation.last, recoveredAt == nil {
            lines.append(studioText("就绪 \(last.readyCount)/\(last.desired)"))
            if let next = failures.first { lines.append(next.title) }
        }
        if exit.kind == .memory, let findings { lines.append(findings.resources) }
        if let confirmedHypothesis {
            lines.append(studioText("用户确认的原因 · \(confirmedHypothesis.report)"))
        } else {
            lines.append(confirmedCause == .unknown ? studioText("根因尚未独立确认。") : studioText("用户确认的原因 · \(confirmedCause.label)"))
        }
        if let submittedAt { lines.append(submittedAt.ISO8601Format()) }
        lines.append(operation ?? (external ? studioText("已从外部处理路径开始验证。") : studioText("未通过此任务提交变更")))
        if unverified { lines.append(studioText("变更回执不确定，请单独核对。")) }
        if let verificationStartedAt { lines.append(studioText("开始验证 · \(verificationStartedAt.ISO8601Format())")) }
        if let resetReason { lines.append(resetReason) }
        if let last = observation.last, let recoveredAt {
            if let revision = last.revision { lines.append(studioText("修订 \(revision)")) }
            lines.append(recoveredAt.ISO8601Format())
            lines.append(studioText("就绪 \(last.readyCount)/\(last.desired) · 连续观察 \(observation.seconds) 秒，无新增重启。"))
        }
        if recoveredAt == nil { lines.append(studioText("尚未确认持续恢复。")) }
        lines += endpointSummary
        lines.append(result)
        lines.append(exit.kind.prevention)
        lines.append("\n" + timeline.roundReport)
        return lines.joined(separator: "  \n")
    }
}

extension DesktopWorkspace {
    func startCrashLoop(_ row: DesktopResourceRow, in connection: DesktopConnection, check: PodCheck? = nil) {
        guard !closed, !changingContext, self.connection == connection, namespace.contains(row.namespace),
              inventoryAccess.authenticationIssue == nil, let exit = CrashExit(row) else { return }
        let scope = AIPodScope(connection: connection, workspaceNamespace: namespace, pod: row.reference)
        guard crashLoop == nil || crashLoop?.scope == scope else { return }
        if crashLoop == nil {
            let session = CrashLoopCase(scope: scope, exit: exit, metric: aiAssistant.metricForScope?(scope))
            crashLoop = session
            session.refresh(check: check)
        } else if let session = crashLoop, check == .compare, !session.busy,
                  session.step == .diagnose, session.exit == exit {
            session.refresh(check: check)
        }
        showingCrashLoop = true
        showResourceInspector()
    }

    func canSubmitCrashLoop(_ id: UUID) -> Bool {
        guard let session = crashLoop else { return false }
        return session.matches(id) && !closed && !changingContext && !readOnly &&
            connection == session.scope.connection && namespace == session.scope.workspaceNamespace &&
            inventoryAccess.authenticationIssue == nil
    }

    func endCrashLoop() {
        crashLoop?.cancel()
        crashLoop = nil
        showingCrashLoop = false
    }
}
