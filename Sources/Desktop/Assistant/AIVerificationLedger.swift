import Foundation

/// Each branch gets a value copy. Records contain only trusted identifiers, dates and closed
/// choices. A navigation is never evidence of a positive or negative diagnosis.
struct AIVerificationLedger: Sendable {
    enum Kind: String, Sendable, CaseIterable {
        case hypothesis, nextStep, recovery, observation

        func values(_ diagnosis: AIDiagnosis) -> [String] {
            switch self {
            case .hypothesis: diagnosis.hypotheses?.map(\.text) ?? []
            case .nextStep: diagnosis.nextSteps
            case .recovery: diagnosis.recoveryChecks ?? []
            case .observation: diagnosis.observations?.map(\.text) ?? []
            }
        }

        var title: String {
            switch self {
            case .hypothesis: studioText("待核验假设")
            case .nextStep: studioText("建议")
            case .recovery: studioText("恢复检查")
            case .observation: studioText("AI 观察")
            }
        }
    }

    struct Key: Hashable, Sendable {
        let turnID: UUID
        let kind: Kind
        let index: Int

        func text(in turn: AIDiagnosisTurn) -> String? {
            guard turnID == turn.id else { return nil }
            let values = kind.values(turn.diagnosis)
            guard values.indices.contains(index) else { return nil }
            return values[index]
        }
    }

    enum Verdict: String, CaseIterable, Sendable {
        case supported, refuted, insufficient

        var title: String {
            switch self {
            case .supported: studioText("已支持")
            case .refuted: studioText("已推翻")
            case .insufficient: studioText("仍缺证据")
            }
        }

        var symbol: String {
            switch self {
            case .supported: "checkmark.circle"
            case .refuted: "xmark.circle"
            case .insufficient: "questionmark.circle"
            }
        }
    }

    /// Used only for suggesting one of two read-only destinations. Never execute or export
    /// model text, use it to authorize a navigation or make it a verified fact.
    enum Topic: Sendable {
        case probe, image, resources, scheduling, storage, termination, events, status

        init(_ text: String) {
            let value = text.lowercased()
            func has(_ words: String...) -> Bool { words.contains { value.contains($0) } }
            if has("探针", "probe", "readiness", "liveness", "unhealthy") { self = .probe }
            else if has("镜像", "image", "pull") { self = .image }
            else if has("oom", "memory", "cpu", "limit", "内存", "资源限制") { self = .resources }
            else if has("调度", "schedul", "node", "节点") { self = .scheduling }
            else if has("卷", "挂载", "mount", "pvc", "volume") { self = .storage }
            else if has("退出", "终止", "重启", "restart", "exit", "crash", "terminat") { self = .termination }
            else if has("事件", "告警", "event", "warning") { self = .events }
            else { self = .status }
        }

        var target: PodCheck {
            switch self {
            case .resources, .termination, .status: .resources
            case .probe, .image, .scheduling, .storage, .events: .events
            }
        }

        var title: String {
            switch self {
            case .probe: studioText("探针异常事件")
            case .image: studioText("镜像拉取事件")
            case .resources: studioText("容器资源与限制")
            case .scheduling: studioText("调度事件")
            case .storage: studioText("卷挂载事件")
            case .termination: studioText("容器退出与重启")
            case .events: studioText("Pod 警告事件")
            case .status: studioText("容器状态")
            }
        }
    }

    struct Record: Sendable, Equatable {
        let id = UUID()
        let check: PodCheck
        let revision: Int
        let capturedAt: Date
        let openedAt: Date
        let summary: String
        fileprivate(set) var verdict: Verdict?
        fileprivate(set) var checkedAt: Date?
    }

    private(set) var records: [Key: Record] = [:]

    mutating func opened(_ key: Key, check: PodCheck, revision: Int, capturedAt: Date, summary: String = "", at now: Date = Date()) {
        guard key.index >= 0, revision > 0, check == .events || check == .resources,
              (0..<30).contains(now.timeIntervalSince(capturedAt)) else { return }
        records[key] = Record(check: check, revision: revision, capturedAt: capturedAt, openedAt: now, summary: summary)
    }

    @discardableResult
    mutating func record(_ verdict: Verdict, for key: Key, opened id: UUID, at now: Date = Date()) -> Bool {
        guard var record = records[key], record.id == id, now >= record.openedAt,
              now >= (record.checkedAt ?? record.openedAt) else { return false }
        record.verdict = verdict
        record.checkedAt = now
        records[key] = record
        return true
    }

    mutating func retain(_ ids: Set<UUID>) {
        records = records.filter { ids.contains($0.key.turnID) }
    }

    struct Item: Identifiable {
        let id: Key
        let number: Int
        let revision: Int
        let capturedAt: Date
        let text: String
        let record: Record?
        var topic: Topic { Topic(text) }
        var unresolved: Bool { record?.verdict == nil || record?.verdict == .insufficient }
        var reference: String {
            "#\(number) · V\(revision) · " + id.kind.title + " \(id.index + 1)"
        }
    }

    /// No independent text cache. Every read re-applies source eligibility, including any
    /// transitive revocations, to just the current branch's actual turns.
    func checklist(turns: [AIDiagnosisTurn], omitted: Set<UUID>, policy: AIPrivacyPolicy,
                   customKeys: String, expired: Bool) -> [Item] {
        guard !expired else { return [] }
        return turns.reversed().flatMap { turn -> [Item] in
            guard turn.allowedForMemory, !turn.relatedEvidence, !omitted.contains(turn.id),
                  turn.sources.isDisjoint(with: omitted), turn.privacy == policy, turn.customKeys == customKeys else { return [] }
            var items = [Item]()
            for kind in Kind.allCases {
                for (index, text) in kind.values(turn.diagnosis).enumerated() {
                    let key = Key(turnID: turn.id, kind: kind, index: index)
                    guard kind != .observation || records[key] != nil else { continue }
                    items.append(Item(id: key, number: turn.number, revision: turn.revision,
                                      capturedAt: turn.input.capturedAt, text: text, record: records[key]))
                }
            }
            return items
        }
    }

    struct Facts: Equatable {
        let revision: Int
        let capturedAt: Date
        let restarts: Int?
        let warningCount: Int?
    }

    /// Separate from the technical trace. Emit only native counters, observations of
    /// operator checks, source indexes and suggested UI destinations. No free text.
    static func handoff(items: [Item], facts: Facts?) -> String {
        var confirmed = [String]()
        var pending = [String]()
        if let facts {
            let stamp = "V\(facts.revision) · " + facts.capturedAt.ISO8601Format()
            if let count = facts.restarts { confirmed.append(stamp + " · " + studioText("Pod 重启计数 \(count)")) }
            if let count = facts.warningCount { confirmed.append(stamp + " · " + studioText("警告事件 \(count) 条")) }
        }
        for item in items {
            if item.record?.verdict == .refuted { continue }
            let origin = item.reference + " · " + item.capturedAt.ISO8601Format()
            let topic = item.topic
            var row = origin + " · " + topic.title
            if let record = item.record, let checked = record.checkedAt, let verdict = record.verdict {
                row += " · " + studioText("人工核对") + " · " + verdict.title
                row += " · \(record.check.title) · V\(record.revision) · " + record.capturedAt.ISO8601Format()
                row += " · " + studioText("核对时间") + " " + checked.ISO8601Format()
            }
            if item.record?.verdict == .supported { confirmed.append(row) }
            else { pending.append(row + " → " + topic.target.title) }
        }
        func section(_ title: String, _ lines: [String]) -> String {
            let rows = lines.isEmpty ? [studioText("暂无记录")] : lines
            return "## " + title + "\n\n" + rows.map { "- " + $0 }.joined(separator: "\n")
        }
        return ["# " + studioText("Pod 排障交接"),
                studioText("仅记录采集时的事实和人工核对结果。请重新核对当前状态。"),
                section(studioText("已确认事实与人工核对记录"), confirmed),
                section(studioText("未核验项与只读下一步"), pending)]
            .joined(separator: "\n\n") + "\n"
    }
}

/// Verification is a separate operator-initiated read lease. No model, log,
/// or mutation permission is transferred to the replacement replicas.
struct AIGoalRecovery {
    enum Action { case observe, confirm, endpoints }
    let target: DesktopResourceReference
    var container: String?
    var expected: Data?
    var stage = studioText("等待只读验证")
    var token: UUID?
    var busy: Bool { token != nil }
    var observation = CrashObservation()
    var service: AIGoalService?
    var seconds: Int { observation.seconds }
    var stable = false
    var businessConfirmed = false
    var businessFailed = false
    var externalRepair = false
    var endpoints: [String] = []
    var reset: String?
    var targetLabel: String { target.aiDisplayTarget }
    var summary: String {
        var rows = [String]()
        if let service {
            rows.append(service.summary + " · \(seconds)/300 s")
            if !service.healthy { rows.append(service.guidance) }
        } else if let sample = observation.last {
            rows.append(studioText("就绪 \(sample.readyCount)/\(sample.desired)") + " · \(seconds)/300 s")
        }
        if externalRepair { rows.append(studioText("用户已在外部处理")) }
        if let reset, !stable { rows.append(reset) }
        if businessConfirmed { rows.append(studioText("用户已确认业务恢复")) }
        else if businessFailed { rows.append(studioText("业务仍异常")) }
        else { rows.append(studioText("业务未验证")) }
        return (rows + endpoints).joined(separator: "\n")
    }

    mutating func stop() {
        token = nil
        stable = false
        businessConfirmed = false
        businessFailed = false
        endpoints = []
        reset = nil
        observation = .init()
        service = nil
        stage = studioText("已停止观察")
    }

    mutating func sample(_ current: CrashSample, at now: ContinuousClock.Instant, elapsed: Duration) {
        guard elapsed < .seconds(900) else {
            stop()
            stage = studioText("15 分钟内未确认持续恢复。请核对最新异常和发布状态。")
            return
        }
        let prior = observation.last
        stable = observation.record(current, at: now)
        if let prior, prior.healthy, observation.didReset {
            if prior.members.map(\.pod) != current.members.map(\.pod) {
                reset = studioText("副本已替换，重新计时。")
            } else if prior.members.map(\.restarts) != current.members.map(\.restarts) {
                reset = studioText("重启计数发生变化，重新计时。")
            } else { reset = studioText("就绪状态或采样中断，重新计时。") }
            reset = Date.now.formatted(date: .omitted, time: .standard) + " · " + (reset ?? "")
        }
        if stable {
            token = nil
            stage = studioText("已连续稳定 5 分钟")
        }
    }

    mutating func recheck(_ current: CrashSample) -> Bool {
        guard stable, observation.last == current, current.healthy else {
            stop()
            stage = studioText("复核时目标状态已变化，请重新验证恢复。")
            return false
        }
        return true
    }

    /// Only retain the template digest and a container identifier, never the manifest.
    private static func baseline(_ target: MaintenanceTarget, container: String?) async throws -> (String, Data) {
        let object = try await WorkloadMaintenance.readObject(target)
        guard let template = (object["spec"] as? CrashTemplate.Object)?["template"] as? CrashTemplate.Object,
              let spec = template["spec"] as? CrashTemplate.Object,
              let containers = spec["containers"] as? [CrashTemplate.Object],
              let name = container ?? containers.first?["name"] as? String,
              KubernetesResourceKind.validName(name) else { throw ResourceMutationFailure.targetChanged }
        return (name, try CrashTemplate(template, container: name).digest)
    }

    /// Reuse the continuous health window, but invalidate even identical ready
    /// counts when routing, membership or restart evidence changes.
    mutating func serviceSample(_ latest: AIGoalService) throws -> CrashSample {
        if let service, service != latest {
            guard !stable else { throw ResourceMutationFailure.conflict }
            observation = .init()
            reset = Date.now.formatted(date: .omitted, time: .standard) + " · " +
                studioText("路由、就绪端点或后端状态变化，重新计时。")
        }
        service = latest
        let members = latest.readyPods.sorted { $0.name < $1.name }.map {
            CrashSample.Member(pod: $0, restarts: [:], ready: true)
        }
        return .init(generation: nil, revision: nil, desired: members.count, members: members, rolloutReady: latest.healthy)
    }

    mutating func read(_ scope: AIPodScope) async throws -> CrashSample {
        guard target.uid?.isEmpty == false, scope.workspaceNamespace.contains(target.namespace),
              target.namespace == scope.pod.namespace else { throw ResourceMutationFailure.changedScope }
        if target.kind == .services {
            guard scope.pod == target else { throw ResourceMutationFailure.targetChanged }
            let latest = try await AIGoalService.recheck(scope)
            return try serviceSample(latest)
        }
        var workload: MaintenanceTarget?
        if target.kind == .deployments {
            let deployment = MaintenanceTarget(connection: scope.connection, resource: target)
            if expected == nil || container == nil {
                let (name, digest) = try await Self.baseline(deployment, container: container)
                if let expected, digest != expected { throw ResourceMutationFailure.conflict }
                container = name
                expected = digest
            }
            workload = deployment
        } else if !scope.isPod || target != scope.pod {
            throw ResourceMutationFailure.targetChanged
        }
        try Task.checkCancellation()
        guard let container else { throw ResourceMutationFailure.targetChanged }
        let sample = try await CrashSample.read(scope: scope, container: container, target: workload, expected: expected)
        try Task.checkCancellation()
        if let workload {
            // A rollout can start between the Deployment read and the last list.
            let check = try await CrashReader.read(workload, container: container)
            guard check.template.digest == expected, check.generation == sample.generation,
                  check.revision == sample.revision, !sample.healthy || check.healthy else {
                throw ResourceMutationFailure.conflict
            }
        }
        return sample
    }

    static func endpointCoverage(_ sample: CrashSample, scope: AIPodScope) async throws -> [String] {
        guard sample.healthy, let pod = sample.members.first?.pod, pod.namespace == scope.pod.namespace else {
            throw ResourceMutationFailure.conflict
        }
        let row = try await DesktopResourceReader.row(pod, in: scope.connection)
        let services = try await DesktopResourceReader.list(.services, in: scope.connection, namespace: .named(pod.namespace))
        let matches = DesktopResourceRelations.matchingServices(for: row, among: services)
        let members = Set(sample.members.map(\.pod))
        var lines = [String]()
        for service in matches.prefix(5) {
            try Task.checkCancellation()
            guard service.namespace == pod.namespace, service.uid?.isEmpty == false else {
                throw ResourceMutationFailure.targetChanged
            }
            let ready = try await DesktopResourceRelations.readyEndpointPods(for: service, in: scope.connection)
                .intersection(members)
            lines.append(studioText("就绪端点覆盖 \(ready.count)/\(members.count) 个目标 Pod"))
        }
        if matches.count > 5 { lines.append(studioText("仅检查前 5 个匹配的 Service。")) }
        if lines.isEmpty { lines.append(studioText("未找到可核对的 Service。")) }
        lines.append(studioText("端点就绪不能确认业务恢复，请核对网关、依赖和错误率。"))
        return lines
    }
}

extension DesktopAIAssistant {
    func registerGoalReceipt(_ state: AIConversationSession, runID: UUID) {
        guard let run = state.investigation, run.id == runID, run.guidedRepair,
              let scope = state.scope, let receipt = run.repairReceipt,
              receipt.target.connection == scope.connection, receipt.target.resource.namespace == scope.pod.namespace,
              receipt.target.resource.kind == .deployments else { return }
        state.verificationTask?.cancel()
        state.verificationTask = nil
        state.investigation?.repairSignal = nil
        let expected: Data?
        switch receipt.status {
        case .submitted, .unknown:
            guard let digest = receipt.expected else { state.investigation?.recovery = nil; return }
            expected = digest
        default: expected = nil
        }
        state.investigation?.recovery = .init(target: receipt.target.resource, container: run.recovery?.container, expected: expected)
    }

    func startGoalVerification(_ id: UUID) { verifyGoal(id, action: .observe) }
    func checkGoalEndpoints(_ id: UUID) { verifyGoal(id, action: .endpoints) }

    func stopGoalVerification(_ id: UUID) {
        guard current.investigation?.id == id, current.verificationTask != nil else { return }
        current.verificationTask?.cancel()
        current.verificationTask = nil
        current.investigation?.recovery?.stop()
    }

    func confirmGoalRecovery(_ id: UUID, recovered: Bool) {
        guard current.investigation?.id == id, let recovery = current.investigation?.recovery,
              recovery.stable, !recovery.busy, !recovery.businessConfirmed, !expired else { return }
        if recovered { verifyGoal(id, action: .confirm) }
        else { current.investigation?.recovery?.businessFailed = true }
    }

    private func verifyGoal(_ id: UUID, action: AIGoalRecovery.Action) {
        let state = current
        guard isEnabled, !expired, state.phase == .idle, !state.hasTask, state.verificationTask == nil,
              let scope = state.scope, let run = state.investigation, run.id == id, !run.active,
              var recovery = run.recovery, !recovery.busy else { return }
        switch action {
        case .observe:
            recovery.stop()
            if run.repairReceipt == nil || run.repairReceipt?.status == .rejected || run.repairReceipt?.status == .failed {
                recovery.externalRepair = true
            }
            recovery.stage = studioText("正在观察恢复")
        case .confirm: guard recovery.stable, !recovery.businessConfirmed else { return }
        case .endpoints: guard recovery.stable, recovery.businessFailed, recovery.target.kind != .services else { return }
        }
        let token = UUID()
        recovery.token = token
        state.investigation?.recovery = recovery
        let pool = coordinator.tools
        state.verificationTask = Task { [weak self, weak state] in
            let start = ContinuousClock.now
            @MainActor func valid() -> Bool {
                !Task.isCancelled && self?.isEnabled == true && state?.expired == false && state?.scope == scope &&
                    state?.investigation?.id == id && state?.investigation?.recovery?.token == token
            }
            while valid() {
                do {
                    let lease = try await pool.acquire()
                    defer { pool.release(lease) }
                    guard valid() else { return }
                    if action == .observe && ContinuousClock.now - start >= .seconds(900) {
                        recovery.stop()
                        recovery.stage = studioText("15 分钟内未确认持续恢复。请核对最新异常和发布状态。")
                        state?.investigation?.recovery = recovery
                        state?.verificationTask = nil
                        return
                    }
                    let sample = try await recovery.read(scope)
                    guard valid() else { return }
                    switch action {
                    case .observe:
                        let now = ContinuousClock.now
                        recovery.sample(sample, at: now, elapsed: now - start)
                    case .confirm:
                        if recovery.recheck(sample) {
                            recovery.businessFailed = false
                            recovery.businessConfirmed = true
                            recovery.stage = studioText("用户已确认业务恢复")
                        }
                        recovery.token = nil
                    case .endpoints:
                        if recovery.recheck(sample) {
                            let lines = try await AIGoalRecovery.endpointCoverage(sample, scope: scope)
                            guard valid() else { return }
                            let latest = try await recovery.read(scope)
                            if recovery.recheck(latest) { recovery.endpoints = lines }
                        }
                        recovery.token = nil
                    }
                } catch {
                    recovery.stop()
                    recovery.stage = studioText("无法核实目标、模板或健康状态，请重新检查。")
                }
                guard valid(), let session = state else { return }
                session.investigation?.recovery = recovery
                if !recovery.busy {
                    session.verificationTask = nil
                    session.unread = self?.current !== session
                    return
                }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }
}
