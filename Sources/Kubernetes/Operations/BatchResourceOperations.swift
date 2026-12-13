import Foundation

enum BatchAction: String, CaseIterable, Identifiable, Sendable {
    case delete, restart, trigger, suspend, resume

    var id: Self { self }

    var title: String {
        switch self {
        case .delete: studioText("批量删除")
        case .restart: studioText("批量滚动重启")
        case .trigger: studioText("批量触发 CronJob")
        case .suspend: studioText("批量暂停 CronJob")
        case .resume: studioText("批量恢复 CronJob")
        }
    }

    func supports(_ kind: DesktopResourceKind) -> Bool {
        switch self {
        case .delete: ResourceMutation.delete.supports(kind)
        case .restart: MaintenanceAction.restart.supports(kind)
        case .trigger, .suspend, .resume: kind == .cronjobs
        }
    }

    var acceptedOutcome: MaintenanceRecord.Outcome {
        switch self {
        case .delete, .restart: .submitted
        case .trigger, .suspend, .resume: .succeeded
        }
    }

    static func failureOutcome(_ error: Error) -> MaintenanceRecord.Outcome {
        if (error as? ConfigurationFailure) == .readOnly || (error as? ResourceMutationFailure) == .changedScope {
            return .skipped
        }
        if error is WorkloadMaintenance.WriteUnverified { return .attention }
        return (error as? ResourceMutationFailure)?.maintenanceOutcome ?? .failed
    }

    func confirmationTitle(for targets: [DesktopResourceReference]) -> String {
        guard let first = targets.first else { return title }
        let count = targets.count.formatted()
        guard targets.allSatisfy({ $0.kind == first.kind }) else {
            return studioText("删除 \(count) 项资源")
        }
        let type = targets.count > 1 && StudioLanguage.preference.resolved() == .english
            ? first.kind.title : first.kind.objectKind
        switch self {
        case .delete: return studioText("删除 \(count) 个 \(type)")
        case .restart: return studioText("重启 \(count) 个 \(type)")
        case .trigger: return studioText("触发 \(count) 个 \(type)")
        case .suspend: return studioText("暂停 \(count) 个 \(type)")
        case .resume: return studioText("恢复 \(count) 个 \(type)")
        }
    }
}

struct BatchResourceSelection {
    private let marks: Set<DesktopResourceRow.ID>
    private let visibleMarks: Set<DesktopResourceRow.ID>
    private let contextualParents: Set<DesktopResourceRow.ID>
    let selectableIDs: Set<DesktopResourceRow.ID>

    init(marks: Set<DesktopResourceRow.ID>, visibleRows: [DesktopResourceRow],
         matchingIDs: Set<DesktopResourceRow.ID>? = nil) {
        self.marks = marks
        let visibleIDs = Set(visibleRows.lazy.filter { $0.reference.uid?.isEmpty == false }.map(\.id))
        selectableIDs = matchingIDs.map { visibleIDs.intersection($0) } ?? visibleIDs
        // The batch outline renders a CronJob above matching Jobs, even when the plan
        // itself does not match. A grouping row must never be an implicit target.
        contextualParents = visibleIDs.subtracting(selectableIDs)
        visibleMarks = marks.intersection(selectableIDs)
    }

    var visibleCount: Int { visibleMarks.count }
    var hiddenCount: Int { marks.count - visibleCount }
    var excludedParentCount: Int { contextualParents.count }
    var hiddenCandidateCount: Int { hiddenCount - marks.intersection(contextualParents).count }

    func targets(for action: BatchAction, in rows: [DesktopResourceRow],
                 includingHidden: Bool = false) -> [DesktopResourceReference] {
        let eligibleMarks = includingHidden ? marks.subtracting(contextualParents) : visibleMarks
        return rows.lazy.filter {
            eligibleMarks.contains($0.id) && $0.reference.uid?.isEmpty == false && action.supports($0.reference.kind)
        }.map(\.reference).sorted { ($0.namespace, $0.name) < ($1.namespace, $1.name) }
    }
}

struct BatchResourceRequest: Identifiable, Sendable {
    let id = UUID()
    let action: BatchAction
    let connection: DesktopConnection
    let namespace: DesktopNamespace
    let resources: [DesktopResourceReference]
    var hiddenResources: Set<DesktopResourceReference> = []
    var excludedParentCount = 0
}

enum BatchPreparedItem: Sendable {
    case resource(ResourceMutationRequest, ResourceMutationPreview)
    case restart(MaintenanceRequest, MaintenancePreview)
}

enum BatchResourceOperations {
    static func prepare(_ reference: DesktopResourceReference, request: BatchResourceRequest) async throws -> BatchPreparedItem {
        guard request.resources.contains(reference), request.action.supports(reference.kind),
              reference.kind.clusterScoped || request.namespace.contains(reference.namespace) else {
            throw ResourceMutationFailure.targetChanged
        }
        let target = MaintenanceTarget(connection: request.connection, resource: reference)
        switch request.action {
        case .delete, .trigger, .suspend, .resume:
            let action: ResourceMutation = switch request.action {
            case .delete: .delete
            case .suspend: .suspendCronJob
            case .resume: .resumeCronJob
            default: .triggerCronJob
            }
            let operation = ResourceMutationRequest(action: action,
                                                     target: target, workspaceNamespace: request.namespace)
            return .resource(operation, try await ResourceMutations.prepare(operation))
        case .restart:
            let operation = MaintenanceRequest(action: .restart, target: target)
            return .restart(operation, try await WorkloadMaintenance.prepare(operation))
        }
    }

    @MainActor
    static func execute(_ item: BatchPreparedItem, onCreatedJob: (DesktopResourceRow, MaintenanceTarget) -> Void = { _, _ in },
                        validate: () throws -> Void) async throws -> String {
        try validate()
        switch item {
        case .resource(let request, let preview):
            return try await ResourceMutations.execute(request, preview: preview, review: nil, onCreatedJob: onCreatedJob, validate: validate)
        case .restart(let request, let preview):
            try await WorkloadMaintenance.execute(request, preview: preview, value: "")
            return studioText("已提交滚动重启")
        }
    }
}
