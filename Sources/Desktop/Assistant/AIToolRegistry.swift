import Foundation

/// Local provenance, independent of the per-request citation alias.
enum AIEvidenceSource: String, Codable, Sendable {
    case primary, related, revision, aggregate
}

/// Only the user's question may suggest a path. A suggestion does not grant access.
enum AIPodRelationPath: String, Sendable {
    case owner, services

    static let serviceLimit = 4
    var maximumReads: Int {
        switch self {
        case .owner: 5 // Pod twice, controller, optional Deployment, Pod list
        case .services: 3 + Self.serviceLimit // Pod twice, Service list, one EndpointSlice list per match
        }
    }

    static func suggested(for question: String) -> Self? {
        let intent = AITaskPlan.Intent.classify(question)
        guard intent != .knowledge, intent != .history, !AITaskPlan.existingOnly(question) else { return nil }
        func matches(_ pattern: String) -> Bool {
            question.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        let services = #"(?:服务(?!\s*(?:账号|帐号|账户|地址|商))|端点|(?<![a-z0-9_])(?:services?(?![\s_-]*accounts?)|svc|endpoint(?:s|slices?)?)(?![a-z0-9_]))"#
        let owners = #"(?:工作负载|控制器|所属|副本|发布|修订|(?<![a-z0-9_])(?:controllers?|owners?|deployments?|replicas?(?:sets?)?|statefulsets?|daemonsets?|revisions?|rollouts?|releases?)(?![a-z0-9_]))"#
        let skip = #"(?:不要|别|无需|不用|禁止|不再|不(?:读|查|看|发|附|采|使用)|跳过|排除|去掉|移除|\b(?:no|without|skip|exclude|remove|do not|don't|never)\b)[^，,。；;？?\n]{0,20}"#
        guard !matches(#"(?:只|仅)(?:看|查|核对|使用)(?:当前|已有)?状态|\b(?:status only|only (?:read|check) status)\b"#),
              !matches(skip + #"(?:关联|related)"#) else { return nil }
        if matches(services), !matches(skip + services) { return .services }
        if matches(owners), !matches(skip + owners) { return .owner }
        return nil
    }
}

enum AIToolOutcome: String, Sendable {
    case successWithData, successEmpty, forbidden, timeout, unavailable, changed

    var succeeded: Bool { self == .successWithData || self == .successEmpty }

    static func failure(_ error: Error) -> Self {
        if error is CrashReader.EmptyPodLog { return .successEmpty }
        guard let read = error as? DesktopReadError else { return .unavailable }
        if read.isAccessDenied { return .forbidden }
        let first = read.errorDescription?.components(separatedBy: "\n").first
        return first == studioText("连接超时") ? .timeout : .unavailable
    }
}

/// Local only. An absent record means the source has not been read.
struct AIToolObservation: Sendable {
    let outcome: AIToolOutcome
    let capturedAt: Date

    func isFresh(at date: Date, within interval: TimeInterval = 30) -> Bool {
        outcome.succeeded && (0..<interval).contains(date.timeIntervalSince(capturedAt))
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
        if old.warningCount != new.warningCount || old.eventOutcome != new.eventOutcome { return true }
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
            old.podRelation != new.podRelation || old.ownerDeployment != new.ownerDeployment || old.goalService != new.goalService ||
            old.currentLogTarget != new.currentLogTarget || old.previousLogTarget != new.previousLogTarget ||
            old.observations.mapValues(\.outcome) != new.observations.mapValues(\.outcome) ||
            old.notices.sorted() != new.notices.sorted() || old.logNotices.sorted() != new.logNotices.sorted() ||
            eventsChanged(from: old, to: new) ||
            old.evidence.filter { $0.kind != .event } != new.evidence.filter { $0.kind != .event }
    }
}

/// Only local, typed actions reach these readers. No model-supplied resource name,
/// selector, command, URL, or log argument is accepted.
enum AIToolRegistry {
    static func available(scope: AIPodScope, snapshot: AIPodSnapshot, excluded: Set<AIEvidence.Kind>,
                          includeCurrentLog: Bool = false, podRelation: AIPodRelationPath? = nil) -> [AIDecisionAction] {
        let target = scope.pod
        guard scope.mode == .resource, snapshot.identity == target,
              target.uid?.isEmpty == false, target.kind.aiResourceTitle != nil, !target.kind.clusterScoped,
              KubernetesResourceKind.validName(target.name), KubernetesResourceKind.validNamespace(target.namespace),
              scope.workspaceNamespace.contains(target.namespace) else { return [] }
        var actions: [AIDecisionAction] = []
        if !snapshot.collectedEvents, !excluded.contains(.event) { actions.append(.podWarnings) }
        if scope.isPod, !excluded.contains(.log) {
            if (snapshot.failure != nil || includeCurrentLog),
               snapshot.previousLogTarget?.pod == target, !snapshot.hasMatchingLog(.previousLog) {
                actions.append(.previousLog)
            }
            if includeCurrentLog, snapshot.currentLogTarget?.pod == target, !snapshot.hasMatchingLog(.currentLog) {
                actions.append(.currentLog)
            }
        }
        if (!scope.isPod || podRelation != nil), !excluded.contains(.status), snapshot.relationOutcome == nil {
            actions.append(.relatedSummary)
        }
        return actions
    }

    /// Reserve the entire path, including the final identity check, before dispatch.
    static func cost(_ action: AIDecisionAction, scope: AIPodScope, podRelation: AIPodRelationPath? = nil) -> Int {
        guard action == .relatedSummary else { return 3 }
        if scope.isPod, let podRelation { return podRelation.maximumReads }
        return scope.pod.kind == .deployments || scope.pod.kind == .services ? 4 : 3
    }

    /// A malformed response to a UID-scoped query cannot establish a zero count.
    static func warnings(for scope: AIPodScope) async throws -> [DesktopResourceRow] {
        let target = scope.pod
        let eventScope = target.kind == .namespaces ? DesktopNamespace.named(target.name) : scope.workspaceNamespace
        let response = try await DesktopResourceReader.eventOutput(for: target, in: scope.connection,
                                                                    crossNamespaceScope: eventScope)
        return try response.rows.filter { row in
            guard row.warning else { return false }
            guard let subject = row.eventDetail?.target, let uid = subject.uid, !uid.isEmpty,
                  target.kind.clusterScoped ? eventScope.contains(row.namespace) : row.namespace == target.namespace
            else { throw DesktopReadError(studioText("资源的命名空间与请求不一致。")) }
            // A workload query can include a warning about a child or a different
            // owner. Only the workload's own UID contributes to its count.
            if !scope.isPod && uid != target.uid { return false }
            guard subject == target else { throw ResourceMutationFailure.targetChanged }
            return true
        }
    }

    /// The caller freezes the scope, exclusions and permission for a single action.
    /// A changed target or exit must invalidate the step even when the reader failed.
    static func execute(_ action: AIDecisionAction, scope: AIPodScope, snapshot: AIPodSnapshot,
                        strict: Bool, includeCurrentLog: Bool = false, preferredUID: String? = nil,
                        podRelation: AIPodRelationPath? = nil, serviceBackends: Bool = false) async throws -> AIToolResult {
        try Task.checkCancellation()
        guard available(scope: scope, snapshot: snapshot, excluded: [],
                        includeCurrentLog: includeCurrentLog, podRelation: podRelation).contains(action) else {
            throw ResourceMutationFailure.targetChanged
        }
        let budget = DesktopResourceReader.ReadBudget(maximum: cost(action, scope: scope, podRelation: podRelation))
        return try await DesktopResourceReader.$readBudget.withValue(budget) {
            func result(_ updated: AIPodSnapshot, _ outcome: AIToolOutcome, log: AILogEvidence? = nil) -> AIToolResult {
                var recorded = updated
                if !outcome.succeeded || (outcome == .successEmpty && (action == .previousLog || action == .currentLog)) {
                    recorded.recordUnavailable(action, outcome: outcome)
                }
                return .init(snapshot: recorded, log: log, outcome: outcome, reads: budget.count)
            }
            if action == .previousLog {
                guard let previous = snapshot.previousLogTarget else { throw ResourceMutationFailure.conflict }
                // CrashReader checks both the UID and exit fingerprint on each side of logs --previous.
                do {
                    let log = try await CrashReader.comparisonLog(for: scope.pod, in: scope.connection,
                        container: previous.container, strict: strict, expected: snapshot.failure, expectedExit: previous)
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
                    guard previous.matches(row, failure: snapshot.failure) else { throw ResourceMutationFailure.conflict }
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
                    let warnings = try await Self.warnings(for: scope)
                    updated = snapshot.adding(warnings: warnings, preferredUID: preferredUID)
                    outcome = warnings.isEmpty ? .successEmpty : .successWithData
                } else if serviceBackends && scope.pod.kind == .services {
                    let service = try await AIGoalService.read(row, in: scope.connection)
                    let summary = AIResourceDiagnosis.RelationSummary(service.summary, empty: false)
                    updated = snapshot.adding(relation: summary.evidence, empty: false, goalService: service)
                    outcome = .successWithData
                } else if let summary = try await AIResourceDiagnosis.readRelated(row, scope: scope, podRelation: podRelation) {
                    outcome = summary.empty ? .successEmpty : .successWithData
                    updated = snapshot.adding(relation: summary.evidence, empty: summary.empty,
                                              podRelation: scope.isPod ? podRelation : nil,
                                              ownerDeployment: summary.ownerDeployment)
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
            guard !updated.differs(from: confirmed) else { throw ResourceMutationFailure.conflict }
            if action == .relatedSummary, scope.isPod, podRelation == .services, row.labels != confirmed.labels {
                throw ResourceMutationFailure.conflict
            }
            return result(updated, outcome)
        }
    }
}
