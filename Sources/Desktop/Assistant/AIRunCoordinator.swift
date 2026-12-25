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
    var logLabel: String?
    var purpose: String?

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
