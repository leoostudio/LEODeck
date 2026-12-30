import Foundation

/// One scheduler per window. Both the old single request and a multi-step run
/// acquire from these same queues. A lease belongs to a task, never to a tab.
@MainActor
final class AIRunCoordinator {
    let models = Pool()
    let tools = Pool()
    var verified = Set<String>()

    @MainActor
    final class Pool {
        private var leases = Set<UUID>()
        private var queue: [(id: UUID, continuation: CheckedContinuation<UUID, Error>)] = []
        var hasCapacity: Bool { leases.count < 2 }

        func acquire() async throws -> UUID {
            try Task.checkCancellation()
            let id = UUID()
            if hasCapacity {
                leases.insert(id)
                return id
            }
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    queue.append((id, continuation))
                }
            } onCancel: {
                Task { @MainActor in self.withdraw(id) }
            }
        }

        func release(_ id: UUID) {
            guard leases.remove(id) != nil, !queue.isEmpty else { return }
            let waiting = queue.removeFirst()
            leases.insert(waiting.id)
            waiting.continuation.resume(returning: waiting.id)
        }

        private func withdraw(_ id: UUID) {
            guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
            queue.remove(at: index).continuation.resume(throwing: CancellationError())
        }
    }
}

struct AIDecisionContext {
    let options: [AIDecisionOption]
    let callsRemaining: Int
    let outcomes: [String]
}

/// A separate value keeps drafts, previews, tool output and model text out of retained traces.
struct AIInvestigationTrace: Sendable {
    let id: UUID
    let stage: String
    let calls: Int
    let reads: Int
    let steps: [AIInvestigationStep]
}

struct AIInvestigationStep: Identifiable, Sendable {
    let id = UUID()
    let title: String
    let detail: String
    let duration: TimeInterval?
}

/// The UI gets a value snapshot. No UI state or human-readable reason can
/// create an executable operation.
struct AIInvestigation: Identifiable {
    enum Phase {
        case preparing, queued, checking, awaitingApproval, invoking, validating, reading, observing, committing
        case completed, partial, cancelled, invalidated, failed
    }

    let id: UUID
    var question: String
    var goalRevision = 0
    var phase = Phase.preparing
    var active: Bool {
        switch phase {
        case .completed, .partial, .cancelled, .invalidated, .failed: false
        default: true
        }
    }
    var stage = studioText("正在核对证据…")
    var steps = [AIInvestigationStep]()
    var calls = 0
    var reads = 0
    var approval: AIRequestPreview?
    var requested: AIDecisionAction?
    var approvalID = UUID()
    var approvalDuration = AIGrantDuration.once
    var localLogOnly = false
    var guidedRepair = false
    var relationPath: AIPodRelationPath?
    var relationSummary: String?
    var repairGuidance: String?
    var repairSignal: AIGoalRepairSignal?
    var repairReceipt: AIGoalRepairReceipt?
    var recovery: AIGoalRecovery?
    var logLabel: String?
    var purpose: String?

    /// Build the local handoff from typed outcomes only. Questions, raw evidence,
    /// object names, model output and operator input must never enter this report.
    var goalHandoff: String {
        var lines = [guidedRepair ? studioText("引导修复") : studioText("仅定位原因"), stage,
                     studioText("补充读取 \(reads) 次，模型调用 \(calls) 次")]
        if phase == .partial { lines.append(studioText("证据不完整")) }
        if let receipt = repairReceipt {
            lines.append(receipt.kind.title + " · " + receipt.date.formatted())
            if let revision = receipt.revision { lines.append(studioText("Deployment 修订 \(revision)")) }
            lines.append(receipt.status == .submitted ? studioText("已提交") : receipt.status.title)
        }
        lines.append(studioText("提交尝试 \(repairReceipt?.attempted == true ? 1 : 0) 次"))
        if let recovery {
            lines.append((recovery.target.kind.aiResourceTitle ?? "") + " · " + recovery.stage)
            if let revision = recovery.observation.last?.revision {
                lines.append(studioText("Deployment 修订 \(revision)"))
            }
            lines.append(recovery.summary)
            if recovery.stable, let reset = recovery.reset { lines.append(reset) }
        }
        return lines.joined(separator: "\n")
    }

    var trace: AIInvestigationTrace {
        .init(id: id, stage: stage, calls: calls, reads: reads, steps: steps)
    }

    mutating func clearApproval() {
        approvalID = UUID()
        approval = nil
        requested = nil
        logLabel = nil
        purpose = nil
    }

    mutating func record(_ title: String, detail: String = "", since: ContinuousClock.Instant? = nil) {
        let duration = since.map { start -> TimeInterval in
            let span = start.duration(to: .now).components
            return Double(span.seconds) + Double(span.attoseconds) / 1e18
        }
        steps.append(.init(title: title, detail: detail, duration: duration))
    }
}
