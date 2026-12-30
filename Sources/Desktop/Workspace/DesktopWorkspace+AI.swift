import Foundation

/// Local reference to the operator's selection. It contains no event body, raw
/// output, configuration values or permission to collect or send a source.
struct AIPageFocus: Equatable, Sendable {
    enum Source: Equatable, Sendable {
        case warning(uid: String, reason: String?)
        case log(DesktopAIFocus.Log)
        case attachment(Date)
        case container(String)
        case section(String)
        case choose, unavailable
    }

    let target: DesktopResourceReference
    let source: Source
    var generation: UUID?
    var version: String?

    var warningUID: String? {
        if case .warning(let uid, _) = source { return uid }
        return nil
    }

    var container: String? {
        switch source {
        case .log(let log): log.container.isEmpty ? nil : log.container
        case .container(let name): name
        default: nil
        }
    }

    var isLogSelection: Bool {
        if case .log(let log) = source { return log.selection != nil }
        return false
    }

    var label: String {
        switch source {
        case .warning(_, let reason):
            return [studioText("已选 1 条告警"), reason].compactMap { $0 }.joined(separator: " · ")
        case .log(let log):
            var parts = [container ?? studioText("所有容器"), log.previous ? studioText("上次日志") : studioText("当前日志")]
            if isLogSelection { parts.append(studioText("所选片段")) }
            return parts.joined(separator: " · ")
        case .attachment: return studioText("已附加日志")
        case .container(let name): return studioText("容器") + " " + name
        case .section(let title): return title
        case .choose: return studioText("请选择要解释的告警、日志或容器。")
        case .unavailable: return studioText("选区已变化，请重新选择。")
        }
    }

    func matches(_ attachment: AILogEvidence?) -> Bool {
        if case .attachment(let date) = source { return date == attachment?.capturedAt }
        guard case .log(let log) = source, let attachment,
              log.id == attachment.sessionID, log.container == attachment.container,
              log.previous == attachment.previous, log.output == attachment.anchor?.bufferID else { return false }
        guard let range = log.selection else { return true }
        guard let selected = log.selectedSource else { return false }
        return selected.range == range && selected == attachment.selection
    }
}

extension DesktopResourceReference {
    var aiDisplayTarget: String {
        [kind.aiResourceTitle ?? kind.configurationKind?.title ?? kind.title, namespace, name]
            .filter { !$0.isEmpty }.joined(separator: " / ")
    }
}

extension DesktopWorkspace {
    // With no cluster selected, keep a local policy namespace and use only the global provider.
    // No Kubernetes target, credentials, executable or namespace is available in this scope.
    static let standaloneAI = DesktopConnection(context: .init(name: "", context: .init(cluster: "", user: "")),
                                                executable: "", environment: [:])

    func matchesAIEnvironment(_ scope: AIPodScope) -> Bool {
        guard !changingContext, !closed, shows(.aiAssistant), namespace == scope.workspaceNamespace else { return false }
        if let connection { return scope.connection == connection }
        return scope.mode == .general && scope.connection == Self.standaloneAI
    }

    func resetAIInspection() {
        autoInspection.stop()
        if !closed, connection != nil, shows(.aiAssistant) { autoInspection.start(self) }
    }

    @discardableResult
    func postAIInspection(_ summary: AIClusterSummary, analysis: String) -> Bool {
        guard let connection, validAISummary(summary) else { return false }
        return aiAssistant.postInspection(.chat(.cluster, connection: connection, namespace: namespace),
                                          summary: summary, analysis: analysis)
    }

    func resumeAIConversation(_ item: AIConversationSession) {
        guard let scope = item.scope, matchesAIEnvironment(scope), !item.archived, !item.expired,
              aiAssistant.sessions.contains(where: { $0 === item }) else { return }
        aiAssistant.select(item)
        if !showsAIWorkbench && scope.mode == .resource && scope.pod != aiPageTarget {
            aiFocus.readingSession = item.id
        }
        aiAssistant.page = .conversation
        showAssistant()
    }

    // Reuse the existing presentation for scope changes and session switches.
    // Presentation alone must not select a different session or refresh a snapshot.
    func showAssistant() {
        guard shows(.aiAssistant), !closed else { return }
        if !isAssistantVisible { panes.assistantPresentation = .quick }
        if aiAssistant.scope == nil { analyzeInspectedPod() }
    }

    func openAIWorkbench() {
        guard shows(.aiAssistant), !closed, !changingContext else { return }
        panes.assistantPresentation = .workbench
        if aiAssistant.scope == nil { openGlobalAI() }
    }

    func showQuickAssistant() {
        guard shows(.aiAssistant), !closed else { return }
        panes.assistantPresentation = .quick
        if aiAssistant.scope == nil { openGlobalAI() }
    }

    func toggleAIFocus() {
        if showsAIWorkbench { showQuickAssistant() }
        else { openAIWorkbench() }
    }

    func hideAssistant() {
        if panes.assistantPresentation != .hidden { panes.assistantPresentation = .hidden }
    }

    // A user navigating to another page should never find it hidden behind AI.
    func leaveAIPage() {
        if assistantCoversWorkspace { hideAssistant() }
    }

    // Follow a citation with the same conversation alongside it when space permits.
    func revealAIOrigin() {
        guard assistantCoversWorkspace else { return }
        if panes.compactAssistantLayout { hideAssistant() }
        else { showQuickAssistant() }
    }

    func openGlobalAI() {
        guard !closed, shows(.aiAssistant), !changingContext else { return }
        if let scope = aiAssistant.scope, matchesAIEnvironment(scope), !aiAssistant.expired {
            aiAssistant.page = .conversation
            showAssistant()
        } else if !showsAIWorkbench, !isShowingPulse, aiAssistant.scope == nil,
                    pageSuggestion != nil || (hasResourceBrowser && connection != nil &&
                    (kind.supportsPageSummary || kind == .secrets)) {
            panes.assistantPresentation = .quick
        } else if let unread = aiAssistant.sessions.first(where: {
            !$0.archived && !$0.expired && $0.unread && $0.scope.map(matchesAIEnvironment) == true
        }) {
            resumeAIConversation(unread)
        } else if !isShowingPulse, inspectedResource != nil, aiAssistant.scope == nil {
            showAssistant()
            if aiAssistant.scope == nil { startAIChat(.general) }
        } else {
            startAIChat(connection == nil || inventoryAccess.authenticationIssue != nil ? .general : .cluster)
        }
    }

    func switchAIChat(_ mode: AIChatMode) {
        if mode == aiAssistant.current.mode && !aiAssistant.expired { return }
        if let last = aiAssistant.sessions.first(where: { $0.mode == mode && !$0.archived && !$0.expired && !$0.isInspection }) {
            resumeAIConversation(last)
        } else { startAIChat(mode) }
    }

    /// An explicit new question may reuse a pristine chat but must never replace a draft.
    @discardableResult
    func startAIChat(_ mode: AIChatMode, question: String = "") -> Bool {
        guard !closed, shows(.aiAssistant), !changingContext else { return false }
        if mode == .resource {
            guard let target = inspectedResource else { return false }
            return openAIResource(target)
        }
        guard mode == .general || pulseScope != nil else { return false }
        let scope = AIPodScope.chat(mode, connection: connection ?? Self.standaloneAI, namespace: namespace)
        if let empty = aiAssistant.sessions.first(where: {
            $0.scope == scope && !$0.archived && !$0.expired && !$0.isInspection && !$0.pinned && $0.title.isEmpty &&
                $0.restoredEntries.isEmpty && $0.turns.isEmpty && $0.failures.isEmpty && $0.question.isEmpty &&
                !$0.hasTask && $0.queue.isEmpty && $0.localAnswers.isEmpty && $0.phase == .idle
        }) {
            aiAssistant.select(empty)
        } else if !aiAssistant.create(scope) {
            if aiAssistant.scope == nil, let first = aiAssistant.sessions.first(where: { !$0.archived }) {
                aiAssistant.select(first)
            }
            showAssistant()
            return false
        }
        aiAssistant.page = .conversation
        aiAssistant.question = question
        if aiAssistant.snapshot == nil || aiAssistant.isStale { aiAssistant.refresh() }
        showAssistant()
        return true
    }

    @discardableResult
    func openAIResource(_ resource: DesktopResourceReference) -> Bool {
        guard let connection, let scope = aiScope(for: resource, connection: connection) else { return false }
        let result = aiAssistant.open(scope, resume: true)
        guard result.opened else {
            if result == .capacity { showAssistant() }
            return false
        }
        aiAssistant.page = .conversation
        showAssistant()
        return true
    }

    struct AIHandoff {
        let viewed: DesktopResourceReference?
        let destination: DesktopResourceReference?
        let previewsPage: Bool
    }

    // Viewing B, offering to diagnose B and sending from A are independent decisions.
    // A local-only object must never inherit the previous object's diagnosis capability.
    func aiHandoff(for scope: AIPodScope) -> AIHandoff? {
        guard !showsAIWorkbench, scope.mode == .resource, matchesAIEnvironment(scope),
              aiAssistant.scope == scope, !aiAssistant.expired, aiAssistant.failedTarget == nil,
              aiAssistant.page == .conversation else { return nil }
        let viewed = aiPageTarget
        guard viewed != scope.pod else { return nil }
        // An Event can explicitly open its verified target. Keep that conversation
        // usable only while this page still points to the same resource and UID.
        if viewed?.kind == .events, pageSuggestion?.item.action == .diagnose(scope.pod) { return nil }
        if viewed == nil {
            guard let item = pageSuggestion?.item, item.source != scope.pod,
                  item.action != .diagnose(scope.pod), isInspectorVisible || selection == nil ||
                    activeGroupPage != nil || batchMode else { return nil }
        }
        let destination = viewed.flatMap { aiScope(for: $0, connection: scope.connection)?.pod }
        let follow = !aiAssistant.keepsResourceTarget && aiFocus.readingSession != aiAssistant.current.id
        return AIHandoff(viewed: viewed, destination: destination, previewsPage: follow)
    }

    var currentAIHandoff: AIHandoff? {
        aiAssistant.scope.flatMap { aiHandoff(for: $0) }
    }

    func toggleAIPin() {
        aiFocus.readingSession = nil
        aiAssistant.current.targetPinned.toggle()
    }

    var aiResourceChoices: [DesktopResourceReference] {
        guard let connection, inventoryAccess.authenticationIssue == nil else { return [] }
        let summary = aiAssistant.current.clusterSummary
        let targets = summary.flatMap { validAISummary($0) ? $0.targets : nil } ?? []
        var seen = Set<DesktopResourceReference>()
        var options = [inspectedResource].compactMap { $0 } + targets
        options += aiAssistant.sessions.compactMap { $0.mode == .resource && !$0.archived && !$0.expired ? $0.scope?.pod : nil }
        if hasResourceBrowser { options += rows.prefix(40).map(\.reference) }
        if isShowingPulse, let scope = pulseScope {
            for kind in [DesktopResourceKind.pods, .jobs, .nodes] {
                guard let ns = scope.namespace(for: kind),
                      let cached = cachedResources(kind, in: connection, namespace: ns),
                      cached.revision == revision, cached.isRecent(within: .seconds(30)) else { continue }
                options += cached.value.prefix(8).map(\.reference)
            }
        }
        return options.filter { aiScope(for: $0, connection: connection) != nil && seen.insert($0).inserted }
    }
}

/// Only a recent, container-scoped kubelet manifest error can suggest a
/// revision check. Keep the classification local, never retain the event body.
enum AIGoalImageIssue: Equatable, Sendable {
    case credentials, network, certificate, architecture, throttled, manifest(eventUID: String), unknown

    static func detect(warnings: [DesktopResourceRow], snapshot: AIPodSnapshot) -> Self? {
        guard let exit = snapshot.failure, exit.kind == .image, let image = snapshot.failingImage,
              !image.isEmpty else { return nil }
        var candidates = Set<String>()
        var ambiguous = false
        for row in warnings {
            guard row.warning, let event = row.eventDetail, event.target == exit.pod,
                  let observed = event.lastObserved, (-15...600).contains(Date.now.timeIntervalSince(observed)),
                  ["Failed", "InspectFailed", "FailedToRetrieveImagePullSecret", "BackOff"].contains(row.name) else { continue }
            let field = event.containerField ?? ""
            guard field.isEmpty || field == "spec.containers{\(exit.container)}" ||
                    field == "spec.initContainers{\(exit.container)}" else { continue }
            let text = event.message.lowercased()
            if row.name == "FailedToRetrieveImagePullSecret" ||
                ["unauthorized", "authentication", "denied", "forbidden", "401", "403"].contains(where: text.contains) {
                return .credentials
            }
            if text.contains("no matching manifest") || text.contains("no match for platform") { return .architecture }
            if text.contains("x509") || text.contains("certificate") { return .certificate }
            if text.contains("429") || text.contains("too many requests") { return .throttled }
            if ["timeout", "deadline exceeded", "connection refused", "no such host", "dial tcp"].contains(where: text.contains) {
                return .network
            }
            if row.name == "BackOff" || text == "errimagepull" || text == "imagepullbackoff" ||
                text == "error: errimagepull" || text == "error: imagepullbackoff" { continue }
            guard event.source == "kubelet", row.name == "Failed", !field.isEmpty,
                  let uid = row.reference.uid, !uid.isEmpty,
                  event.message.hasPrefix("Failed to pull image \"\(image)\":"),
                  text.contains("manifest unknown") || text.contains("manifest not found") else {
                ambiguous = true
                continue
            }
            candidates.insert(uid)
        }
        guard !ambiguous, candidates.count == 1, let uid = candidates.first else { return .unknown }
        return .manifest(eventUID: uid)
    }

    var guidance: String {
        switch self {
        case .credentials: PodFindings.pullHint("unauthorized")
        case .network: studioText("从节点核对仓库域名解析、出口网络和代理。连接恢复后重新检查拉取事件。")
        case .certificate: PodFindings.pullHint("x509")
        case .architecture: PodFindings.pullHint("no matching manifest")
        case .throttled: PodFindings.pullHint("429")
        case .manifest: studioText("当前版本的镜像清单未找到。核对制品发布记录和摘要，再评估上一修订的镜像是否兼容。")
        case .unknown: studioText("缺少能定位到该容器的有效拉取错误。核对镜像名称、标签、仓库权限和节点网络。")
        }
    }
}

enum AIGoalRepairKind: Sendable {
    case reference, memory, image, probe

    var title: String {
        switch self {
        case .reference: studioText("恢复配置引用")
        case .memory: studioText("恢复上一修订的内存限制")
        case .image: studioText("恢复上一修订的镜像")
        case .probe: studioText("恢复上一修订的探针参数")
        }
    }
    var risk: String {
        switch self {
        case .reference: studioText("只补入这条引用，保留镜像和其他字段。发布期间可用容量可能下降，回退需重新确认。")
        case .memory: studioText("只恢复内存上限。较高上限可能增加节点压力或超出配额，无法解决持续的内存泄漏。")
        case .image: studioText("只恢复镜像版本。旧版可能与当前配置或数据结构不兼容，镜像标签也可能已被覆盖。")
        case .probe: studioText("只恢复一项探针参数。放宽阈值可能延迟发现故障，请先验证应用健康检查。")
        }
    }
    var acknowledgement: String {
        switch self {
        case .reference: studioText("已核对应用依赖、引用来源和键")
        case .memory: studioText("已核对内存峰值、节点容量和命名空间配额")
        case .image: studioText("已核对镜像来源、版本兼容性和回退风险")
        case .probe: studioText("已核对健康检查、启动耗时和失败阈值")
        }
    }
}

/// Only a local, instance-bound diagnostic can suggest checking revisions.
struct AIGoalRepairSignal: Equatable, Sendable {
    let exit: CrashExit
    let kind: AIGoalRepairKind
    private let variable: String?
    private let probe: AIGoalProbe?
    private let image: String?
    private let pullEvidence: AIGoalImageIssue?

    init?(snapshot: AIPodSnapshot, probe: AIGoalProbe?) {
        guard let exit = snapshot.failure, snapshot.observations[.podWarnings]?.isFresh(at: .now) == true else { return nil }
        switch exit.kind {
        case .memory:
            guard exit.reason == "OOMKilled" || exit.status == "OOMKilled" else { return nil }
            kind = .memory
        case .image:
            guard case .manifest = snapshot.goalImage, snapshot.failingImage != nil else { return nil }
            kind = .image
        case .crash:
            guard probe?.canPreview == true else { return nil }
            kind = .probe
        case .configuration: return nil
        }
        self.exit = exit
        self.probe = kind == .probe ? probe : nil
        pullEvidence = kind == .image ? snapshot.goalImage : nil
        image = snapshot.failingImage
        variable = nil
    }

    init?(exit: CrashExit?, log: AILogEvidence?) {
        guard let exit, exit.kind == .crash, exit.status == "CrashLoopBackOff",
              let code = exit.code, code != 0, code != 137, exit.reason != "OOMKilled",
              let previous = exit.previous, let log, log.previous, log.exit == previous,
              log.container == exit.container else { return nil }
        let analysis = CrashLoopEvidence.localLogAnalysis(in: log)
        guard !analysis.conflict, analysis.signals == [.configuration] else { return nil }
        let lines = log.evidence.text.split(separator: "\n").filter { !$0.allSatisfy(\.isWhitespace) }
        let names = Set(lines.enumerated().filter { !log.incompleteLines.contains($0.offset) }
            .flatMap { CrashLoopEvidence.missingVariables(in: String($0.element)) })
        guard names.count == 1, let name = names.first else { return nil }
        self.exit = exit
        kind = .reference
        pullEvidence = nil
        probe = nil
        image = nil
        variable = name
    }

    func reference(in comparison: CrashComparison) -> CrashTemplate.Reference? {
        guard let variable, comparison.exit == exit, comparison.pod == exit.pod, comparison.onCurrent,
              comparison.target.resource.kind == .deployments, comparison.target.resource.uid?.isEmpty == false,
              comparison.target.resource.namespace == exit.pod.namespace,
              comparison.current.container == exit.container, !comparison.current.hasImports,
              let previous = comparison.previous, previous.container == exit.container, !previous.hasImports,
              let prior = comparison.previousRevision, prior > 0, prior < comparison.revision,
              let ref = comparison.removed.first(where: { $0.variable == variable }), !ref.optional
        else { return nil }
        return ref
    }

    func proposal(_ comparison: CrashComparison, original: Data) throws -> (edited: Data, change: String)? {
        guard comparison.exit == exit, comparison.pod == exit.pod, comparison.onCurrent,
              comparison.target.resource.namespace == exit.pod.namespace,
              comparison.target.resource.kind == .deployments, comparison.target.resource.uid?.isEmpty == false,
              comparison.current.container == exit.container,
              image == nil || image == comparison.current.image,
              try CrashTemplate.digest(CrashTemplate.template(original)) == comparison.current.digest else { return nil }
        switch kind {
        case .reference:
            guard let ref = reference(in: comparison) else { return nil }
            return (try comparison.current.restoring(ref, in: original, container: exit.container), "+ " + ref.description)
        case .memory: return try AIGoalRevisionRepair.memory.proposal(comparison, original: original)
        case .image: return try AIGoalRevisionRepair.image.proposal(comparison, original: original)
        case .probe: return try probe?.proposal(comparison, original: original)
        }
    }
}

struct AIGoalRepairReceipt: Sendable {
    enum Status: Sendable {
        case rejected, conflict, failed, unknown, submitted

        var title: String {
            switch self {
            case .rejected: studioText("已拒绝变更，未提交。")
            case .conflict: studioText("目标或版本已变化，旧确认已失效。请只读核对新发布。")
            case .failed: studioText("变更未完成，请核对权限与配置源。不会自动重试。")
            case .unknown: studioText("回执未知，请只读核对预期模板。即使匹配也无法确认提交人。")
            case .submitted: studioText("已提交，等待验证")
            }
        }
    }
    let id: UUID
    let status: Status
    let target: MaintenanceTarget
    let expected: Data?
    let date = Date()
    var version: String?
    var revision: Int64?
    var confirmedAt: Date?
    var attempted = false
    var kind: AIGoalRepairKind = .reference
}

extension DesktopWorkspace {
    func goalRepairRestriction(_ run: AIInvestigation, workbench: WorkbenchModel) -> String? {
        let state = aiAssistant.current
        guard let scope = state.scope, matchesAIEnvironment(scope), matches(scope.connection, workbench: workbench),
              scope.isPod, scope.workspaceNamespace.contains(scope.pod.namespace),
              inventoryAccess.authenticationIssue == nil, !scope.connection.context.context.user.isEmpty,
              !scope.connection.context.context.cluster.isEmpty else {
            return studioText("无法核实集群身份，请核对连接与登录状态。")
        }
        if readOnly || workbench.isReadOnly(scope.connection) {
            return studioText("当前集群只读，请在配置源修复后验证恢复。")
        }
        guard aiPageTarget == scope.pod else { return studioText("当前页与目标不一致，请回到原目标再核对变更。") }
        guard aiAssistant.isEnabled, !state.archived, !state.expired, !state.hasTask, state.phase == .idle,
              state.generation == run.id, let active = state.investigation, active.id == run.id,
              active.goalRevision == run.goalRevision, active.guidedRepair, active.localLogOnly,
              active.phase == .completed, active.recovery?.busy != true, active.recovery?.stable != true,
              active.repairReceipt == nil, let signal = active.repairSignal, signal == run.repairSignal,
              scope.pod == signal.exit.pod, !state.excluded.contains(.status),
              signal.kind == .reference || !state.excluded.contains(.event),
              signal.kind == .memory || signal.kind == .image || !state.excluded.contains(.log),
              dialogs.resourceMutation == nil, dialogs.maintenanceRequest == nil, crashLoop == nil else {
            return studioText("目标、证据或操作状态已变化，请重新核对。")
        }
        return nil
    }

    func previewGoalRepair(_ run: AIInvestigation, workbench: WorkbenchModel) {
        guard dialogs.goalRepair == nil, goalRepairRestriction(run, workbench: workbench) == nil,
              let scope = aiAssistant.current.scope, let signal = run.repairSignal else { return }
        dialogs.goalRepair = AIGoalRepairPanel(state: aiAssistant.current, scope: scope, runID: run.id,
            revision: run.goalRevision, signal: signal, policy: workbench.operationPolicy(for: scope.connection))
    }
}

/// A live panel belongs to one session and plan revision. It never enters the
/// conversation archive, the tool registry or the editable YAML draft store.
@MainActor @Observable
final class AIGoalRepairPanel: Identifiable {
    struct Plan {
        let request: ResourceMutationRequest
        let preview: ResourceMutationPreview
        let review: ResourceYAMLReview
        let comparison: CrashComparison
        let change: String
        let expected: Data
        let checkedAt = Date()
    }

    let id = UUID()
    private let state: AIConversationSession
    let scope: AIPodScope
    let runID: UUID
    let revision: Int
    let signal: AIGoalRepairSignal
    let policy: ResourceOperationPolicy
    private let approval = ResourceMutationApproval()
    private var started = false
    private var closed = false
    private var confirmedAt: Date?
    private(set) var plan: Plan?
    private(set) var issue: String?
    private(set) var submitting = false

    init(state: AIConversationSession, scope: AIPodScope, runID: UUID, revision: Int,
         signal: AIGoalRepairSignal, policy: ResourceOperationPolicy) {
        self.state = state
        self.scope = scope
        self.runID = runID
        self.revision = revision
        self.signal = signal
        self.policy = policy
    }

    func current(_ workspace: DesktopWorkspace, _ workbench: WorkbenchModel) -> Bool {
        guard !closed, workspace.dialogs.goalRepair === self, workspace.aiAssistant.current === state,
              state.scope == scope, let run = state.investigation, run.id == runID,
              run.goalRevision == revision, run.repairSignal == signal,
              workbench.operationPolicy(for: scope.connection) == policy else { return false }
        return workspace.goalRepairRestriction(run, workbench: workbench) == nil
    }

    func cancel() {
        closed = true
        approval.cancel()
    }

    private func record(_ status: AIGoalRepairReceipt.Status, request: ResourceMutationRequest,
                        in workspace: DesktopWorkspace) {
        let expected = status == .submitted || status == .unknown ? plan?.expected : nil
        let receipt = AIGoalRepairReceipt(id: request.id, status: status, target: request.target, expected: expected,
            version: plan?.preview.identity.version, revision: plan?.comparison.revision,
            confirmedAt: confirmedAt, attempted: approval.attempted, kind: signal.kind)
        cancel()
        guard state.investigation?.id == runID, state.investigation?.goalRevision == revision,
              state.generation == runID, state.scope == scope, !state.archived, !state.expired,
              state.investigation?.repairReceipt == nil else { return }
        state.investigation?.repairReceipt = receipt
        state.investigation?.repairSignal = nil
        state.investigation?.record(status.title)
        workspace.aiAssistant.registerGoalReceipt(state, runID: runID)
    }

    func reject(in workspace: DesktopWorkspace) {
        guard !closed, !submitting, let plan else { return }
        record(.rejected, request: plan.request, in: workspace)
    }

    private func validate(_ workspace: DesktopWorkspace, _ workbench: WorkbenchModel) throws {
        try Task.checkCancellation()
        guard current(workspace, workbench) else { throw ResourceMutationFailure.changedScope }
    }

    private func owner(_ workspace: DesktopWorkspace, _ workbench: WorkbenchModel) async throws
        -> (DesktopResourceRow, MaintenanceTarget) {
        try validate(workspace, workbench)
        let row = try await DesktopResourceReader.row(scope.pod, in: scope.connection)
        try validate(workspace, workbench)
        guard CrashExit(row, container: signal.exit.container) == signal.exit else { throw ResourceMutationFailure.conflict }
        if signal.kind != .reference {
            let warnings = try await AIToolRegistry.warnings(for: scope)
            try validate(workspace, workbench)
            let live = try AIPodSnapshot.pod(row: row, warnings: nil).adding(warnings: warnings)
            guard AIGoalRepairSignal(snapshot: live, probe: AIGoalProbe.detect(live)) == signal else {
                throw ResourceMutationFailure.conflict
            }
        }
        let target = try await CrashReader.deployment(for: row, connection: scope.connection)
        try validate(workspace, workbench)
        if let bound = state.investigation?.recovery?.target, bound.kind == .deployments, bound != target.resource {
            throw ResourceMutationFailure.conflict
        }
        return (row, target)
    }

    func prepare(in workspace: DesktopWorkspace, workbench: WorkbenchModel) async {
        guard !started, !closed else { return }
        started = true
        var pending: ResourceMutationRequest?
        do {
            let (row, target) = try await owner(workspace, workbench)
            let request = ResourceMutationRequest(action: .editYAML, target: target,
                workspaceNamespace: scope.workspaceNamespace, singleUse: approval)
            pending = request
            let comparison = try await CrashReader.compare(target, pod: row, exit: signal.exit)
            try validate(workspace, workbench)
            let preview = try await ResourceMutations.prepare(request)
            try validate(workspace, workbench)
            guard let original = preview.original,
                  let object = try JSONSerialization.jsonObject(with: original) as? CrashTemplate.Object,
                  let metadata = object["metadata"] as? CrashTemplate.Object,
                  let annotations = metadata["annotations"] as? [String: String],
                  annotations["deployment.kubernetes.io/revision"] == String(comparison.revision)
            else { throw ResourceMutationFailure.conflict }
            guard let (restored, change) = try signal.proposal(comparison, original: original) else {
                issue = signal.kind == .reference
                    ? studioText("未找到唯一匹配的必需配置引用，请在配置源核对容器、导入项与键。")
                    : studioText("没有可安全恢复的单项修订差异。请按引导在配置源处理，再返回验证。")
                cancel()
                return
            }
            let expected = try CrashTemplate.digest(CrashTemplate.template(restored))
            let draft = try await ConfigurationYAMLParser.renderResource(restored)
            let review = try await ResourceMutations.review(draft, preview: preview)
            guard let edited = review.editedJSON,
                  try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: edited),
                                             options: [.sortedKeys]) == restored else { throw ResourceMutationFailure.conflict }
            let checked = try await ResourceMutations.validateOnServer(review, request: request, preview: preview) {
                try self.validate(workspace, workbench)
            }
            try validate(workspace, workbench)
            plan = .init(request: request, preview: preview, review: checked, comparison: comparison,
                         change: change, expected: expected)
        } catch {
            guard !closed, !Task.isCancelled else { return }
            let status = Self.failure(error)
            issue = status == .conflict ? status.title : studioText("预检未通过。请核对身份、读取与修改权限及服务端策略。")
            if let pending { record(status, request: pending, in: workspace) }
            else { cancel() }
        }
    }

    static func failure(_ error: Error) -> AIGoalRepairReceipt.Status {
        switch error {
        case ResourceMutationFailure.conflict, ResourceMutationFailure.targetChanged: .conflict
        case ResourceMutationFailure.manifestUnverified: .unknown
        default: .failed
        }
    }

    func submit(in workspace: DesktopWorkspace, workbench: WorkbenchModel, acknowledged: Bool, name: String) async {
        guard !submitting, current(workspace, workbench), let plan, acknowledged,
              name == plan.request.target.resource.name else { return }
        submitting = true
        confirmedAt = Date()
        defer { submitting = false }
        let request = plan.request
        let result: AIGoalRepairReceipt.Status
        do {
            let (row, target) = try await owner(workspace, workbench)
            guard target.resource == request.target.resource else { throw ResourceMutationFailure.conflict }
            let latest = try await CrashReader.compare(target, pod: row, exit: signal.exit)
            try validate(workspace, workbench)
            guard latest.revision == plan.comparison.revision, latest.previousRevision == plan.comparison.previousRevision,
                  let original = plan.preview.original, let proposed = try signal.proposal(latest, original: original),
                  proposed.change == plan.change,
                  try CrashTemplate.digest(CrashTemplate.template(proposed.edited)) == plan.expected else {
                throw ResourceMutationFailure.conflict
            }
            try approval.approve(plan.review)
            _ = try await ResourceMutations.execute(request, preview: plan.preview, review: plan.review) {
                try self.validate(workspace, workbench)
            }
            result = .submitted
        } catch { result = Self.failure(error) }
        record(result, request: request, in: workspace)
        workspace.maintenance.record(signal.kind.title, target: request.target, detail: result.title,
            outcome: result == .submitted ? .submitted : result == .unknown ? .attention : .failed)
        if result == .submitted || result == .unknown { workspace.maintenance.workloadChanged.send(request.target) }
    }
}
