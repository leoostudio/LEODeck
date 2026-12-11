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
}

struct BatchResourceSelection {
    private let marks: Set<DesktopResourceRow.ID>
    private let visibleMarks: Set<DesktopResourceRow.ID>

    init(marks: Set<DesktopResourceRow.ID>, visibleRows: [DesktopResourceRow]) {
        self.marks = marks
        visibleMarks = marks.intersection(visibleRows.lazy.filter { $0.reference.uid != nil }.map(\.id))
    }

    var visibleCount: Int { visibleMarks.count }
    var hiddenCount: Int { marks.count - visibleCount }

    func targets(for action: BatchAction, in rows: [DesktopResourceRow]) -> [DesktopResourceReference] {
        let eligibleMarks = action == .delete ? visibleMarks : marks
        return rows.lazy.filter {
            eligibleMarks.contains($0.id) && $0.reference.uid != nil && action.supports($0.reference.kind)
        }.map(\.reference).sorted { ($0.namespace, $0.name) < ($1.namespace, $1.name) }
    }
}

struct BatchResourceRequest: Identifiable, Sendable {
    let id = UUID()
    let action: BatchAction
    let connection: DesktopConnection
    let namespace: DesktopNamespace
    let resources: [DesktopResourceReference]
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
