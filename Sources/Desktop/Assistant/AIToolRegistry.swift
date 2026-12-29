import Foundation

/// Local provenance, independent of the per-request citation alias.
enum AIEvidenceSource: String, Codable, Sendable {
    case primary, related, revision, aggregate
}

enum AIToolOutcome: String, Sendable {
    case successWithData, successEmpty, forbidden, timeout, unavailable, changed

    static func failure(_ error: Error) -> Self {
        guard let read = error as? DesktopReadError else { return .unavailable }
        if read.isAccessDenied { return .forbidden }
        let first = read.errorDescription?.components(separatedBy: "\n").first
        return first == studioText("连接超时") ? .timeout : .unavailable
    }
}

struct AIToolResult: Sendable {
    let snapshot: AIPodSnapshot
    let log: AILogEvidence?
    let outcome: AIToolOutcome
    let reads: Int
}

/// Snapshots are immutable values for the run. Event aliases can be reassigned when
/// equal-time events arrive in a different order. Compare facts as a multiset.
enum AIEvidenceStore {
    private struct Event: Hashable {
        let title: String
        let text: String
        let truncated: Bool
        let observed: Date?
    }

    static func eventsChanged(from old: AIPodSnapshot, to new: AIPodSnapshot) -> Bool {
        if old.warningCount != new.warningCount || old.collectedEvents != new.collectedEvents { return true }
        if old.warningCount == 0 { return false }
        func events(_ snapshot: AIPodSnapshot) -> [Event: Int] {
            var result = [Event: Int]()
            for item in snapshot.evidence where item.kind == .event {
                let event = Event(title: item.title, text: item.text, truncated: item.truncated,
                                  observed: snapshot.eventTimes[item.id])
                result[event, default: 0] += 1
            }
            return result
        }
        return events(old) != events(new)
    }

    static func changed(from old: AIPodSnapshot, to new: AIPodSnapshot) -> Bool {
        old.identity != new.identity || old.failure != new.failure ||
            old.collectedRelations != new.collectedRelations ||
            old.notices.sorted() != new.notices.sorted() || old.logNotices.sorted() != new.logNotices.sorted() ||
            eventsChanged(from: old, to: new) ||
            old.evidence.filter { $0.kind != .event } != new.evidence.filter { $0.kind != .event }
    }
}

/// Only local, typed actions reach these readers. No model-supplied resource name,
/// selector, command, URL, or log argument is accepted.
enum AIToolRegistry {
    static func available(scope: AIPodScope, snapshot: AIPodSnapshot, excluded: Set<AIEvidence.Kind>,
                          includeCurrentLog: Bool = false) -> [AIDecisionAction] {
        let target = scope.pod
        guard scope.mode == .resource, snapshot.identity == target,
              target.uid?.isEmpty == false, target.kind.aiResourceTitle != nil, !target.kind.clusterScoped,
              KubernetesResourceKind.validName(target.name), KubernetesResourceKind.validNamespace(target.namespace),
              scope.workspaceNamespace.contains(target.namespace) else { return [] }
        var actions: [AIDecisionAction] = []
        if !snapshot.collectedEvents, !excluded.contains(.event) { actions.append(.podWarnings) }
        if scope.isPod, !excluded.contains(.log) {
            if snapshot.previousLogTarget?.pod == target, !snapshot.hasMatchingLog(.previousLog) {
                actions.append(.previousLog)
            }
            if includeCurrentLog, snapshot.currentLogTarget?.pod == target, !snapshot.hasMatchingLog(.currentLog) {
                actions.append(.currentLog)
            }
        }
        if !scope.isPod, !excluded.contains(.status), !snapshot.collectedRelations {
            actions.append(.relatedSummary)
        }
        return actions
    }

    /// A single namespace only. One read between two identity checks, except
    /// Deployment -> ReplicaSets -> Pods, which requires both lists.
    static func cost(_ action: AIDecisionAction, scope: AIPodScope) -> Int {
        action == .relatedSummary && scope.pod.kind == .deployments ? 4 : 3
    }

    /// The caller freezes the scope, exclusions and permission for a single action.
    /// A changed target or exit must invalidate the step even when the reader failed.
    static func execute(_ action: AIDecisionAction, scope: AIPodScope, snapshot: AIPodSnapshot,
                        strict: Bool, includeCurrentLog: Bool = false) async throws -> AIToolResult {
        try Task.checkCancellation()
        guard available(scope: scope, snapshot: snapshot, excluded: [],
                        includeCurrentLog: includeCurrentLog).contains(action) else {
            throw ResourceMutationFailure.targetChanged
        }
        let budget = DesktopResourceReader.ReadBudget(maximum: cost(action, scope: scope))
        return try await DesktopResourceReader.$readBudget.withValue(budget) {
            func result(_ updated: AIPodSnapshot, _ outcome: AIToolOutcome, log: AILogEvidence? = nil) -> AIToolResult {
                .init(snapshot: updated, log: log, outcome: outcome, reads: budget.count)
            }
            if action == .previousLog {
                guard let exit = snapshot.failure, let previous = exit.previous else { throw ResourceMutationFailure.conflict }
                // CrashReader checks both the UID and exit fingerprint on each side of logs --previous.
                do {
                    let log = try await CrashReader.previousLog(scope, exit: exit, strict: strict)
                    try Task.checkCancellation()
                    guard log.exit == previous else { throw ResourceMutationFailure.conflict }
                    return result(snapshot.adding(log: log), .successWithData, log: log)
                } catch is CrashReader.EmptyPodLog {
                    return result(snapshot, .successEmpty)
                } catch let error as ResourceMutationFailure {
                    throw error
                } catch {
                    try Task.checkCancellation()
                    // A failed identity read cannot be treated as merely missing logs.
                    guard budget.count == 2 else { throw error }
                    let row = try await DesktopResourceReader.row(scope.pod, in: scope.connection)
                    guard CrashExit(row, container: exit.container) == exit else { throw ResourceMutationFailure.conflict }
                    return result(snapshot, .failure(error))
                }
            }
            if action == .currentLog {
                guard let target = snapshot.currentLogTarget else { throw ResourceMutationFailure.conflict }
                do {
                    let log = try await CrashReader.currentLog(scope, target: target, strict: strict)
                    try Task.checkCancellation()
                    return result(snapshot.adding(log: log), .successWithData, log: log)
                } catch is CrashReader.EmptyPodLog {
                    return result(snapshot, .successEmpty)
                } catch let error as ResourceMutationFailure {
                    throw error
                } catch {
                    try Task.checkCancellation()
                    guard budget.count == 2 else { throw error }
                    let row = try await DesktopResourceReader.row(scope.pod, in: scope.connection)
                    guard target.matches(row) else { throw ResourceMutationFailure.conflict }
                    return result(snapshot, .failure(error))
                }
            }

            let row = try await DesktopResourceReader.row(scope.pod, in: scope.connection)
            guard !snapshot.differs(from: row) else { throw ResourceMutationFailure.conflict }
            var updated = snapshot
            let outcome: AIToolOutcome
            do {
                if action == .podWarnings {
                    let rows = try await DesktopResourceReader.events(for: scope.pod, in: scope.connection)
                    let warnings = rows.filter(\.warning)
                    guard warnings.allSatisfy({ $0.namespace == scope.pod.namespace && $0.eventDetail?.target == scope.pod })
                    else { throw DesktopReadError(studioText("资源的命名空间与请求不一致。")) }
                    updated = snapshot.adding(warnings: warnings)
                    outcome = warnings.isEmpty ? .successEmpty : .successWithData
                } else if let summary = try await AIResourceDiagnosis.readRelated(row, scope: scope) {
                    updated = snapshot.adding(relation: summary.evidence)
                    outcome = summary.empty ? .successEmpty : .successWithData
                } else {
                    outcome = .unavailable
                }
            } catch let error as ResourceMutationFailure {
                throw error
            } catch {
                try Task.checkCancellation()
                outcome = .failure(error)
            }
            try Task.checkCancellation()
            let confirmed = try await DesktopResourceReader.row(scope.pod, in: scope.connection)
            try Task.checkCancellation()
            guard !snapshot.differs(from: confirmed) else { throw ResourceMutationFailure.conflict }
            return result(updated, outcome)
        }
    }
}
