import Foundation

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
