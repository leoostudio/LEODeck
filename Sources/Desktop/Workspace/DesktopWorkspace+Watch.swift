import Combine
import SwiftUI

extension DesktopWorkspace {
    func watch(_ source: DesktopWatchSource, revision: Int) async -> Bool {
        let request = source.request
        let sharedQuery = resourceQuery(request.kind, in: request.connection, namespace: request.namespace, selector: request.selector)
        let access = DesktopInventoryAccess.Scope.list(request.kind, namespace: request.namespace)
        let ticket = inventoryAccess.ticket(for: access)
        let scope = listScopeGeneration
        guard current(request, revision: revision, scope: scope), autoRefresh,
              watchUnavailableUntil[access].map({ $0 <= inventoryNow() }) ?? true else { return false }
        restoreListSnapshot(request)
        stopWatch(keepingHealth: true)
        if watchConfirmedAt.map({ $0.duration(to: inventoryNow()) >= .seconds(60) }) == true
            || watchFailureSince.map({ $0.duration(to: inventoryNow()) >= .seconds(15) }) == true {
            invalidateWatchBaseline(for: request)
        }
        let attempt = UUID()
        watchAttempt = attempt
        func isCurrentAttempt() -> Bool {
            watchAttempt == attempt && autoRefresh && current(request, revision: revision, scope: scope)
                && inventoryAccess.ticket(for: access) == ticket
        }
        defer {
            if watchAttempt == attempt {
                loading = false
                stopWatch(keepingHealth: isCurrentAttempt())
            }
        }
        do {
            if watchVersion == nil || displayedRequest != request {
                loading = true
                _ = try await readInventory(sharedQuery, revision: revision, watchSource: source)
                guard isCurrentAttempt() else { return false }
            }
            guard let version = watchVersion else { return false }
            loading = false
            let subscription = try source.subscribe(version: version)
            watchSubscriptions += 1
            let subscribedAt = inventoryNow()
            let baseline = watchBaseline
            watchSubscription = subscription
            let recoveryDeadline = watchFailureSince.map { failure in
                Task {
                    let remaining = failure.advanced(by: .seconds(15))
                    do { try await Task.sleep(for: max(.zero, inventoryNow().duration(to: remaining))) }
                    catch { return }
                    guard !Task.isCancelled, isCurrentAttempt(), baseline == watchBaseline else { return }
                    invalidateWatchBaseline(for: request)
                }
            }
            defer { recoveryDeadline?.cancel() }
            var changes: [DesktopWatchSource.Event.Change] = []
            var pendingVersion: String?
            var publishDeadline: ContinuousClock.Instant?
            var publication: Task<Void, Never>?
            defer { publication?.cancel() }

            func publishPending() {
                publication?.cancel()
                publication = nil
                publishDeadline = nil
                guard isCurrentAttempt(), baseline == watchBaseline, !subscription.isStopped,
                      subscription.invalidatingFailure == nil, let version = pendingVersion else { return }
                pendingVersion = nil
                if changes.isEmpty {
                    watchSummaryTime = sharedLists.confirm(sharedQuery, receivedAt: watchSummaryTime)
                } else {
                    let result = Self.updatingInventory(rows, with: changes)
                    apply(result, request: request)
                    updateSharedWatchInventory(result, changes: changes, query: sharedQuery, revision: revision)
                    changes.removeAll(keepingCapacity: true)
                }
                if !watching { watching = true }
                // Only retain a cursor after the matching list and shared snapshot have been published.
                confirmWatch(version, request: request)
            }

            var receivedEvent = false
            do {
                try await withTaskCancellationHandler {
                    for try await event in subscription.events {
                        guard isCurrentAttempt(), baseline == watchBaseline else { return }
                        if let failure = subscription.invalidatingFailure { throw failure }
                        if !receivedEvent { recoveryDeadline?.cancel() }
                        receivedEvent = true
                        switch event.change {
                        case .bookmark: break
                        default: changes.append(event.change)
                        }
                        pendingVersion = event.version
                        if let deadline = publishDeadline {
                            // The timer also needs a chance to run when the stream already has buffered values.
                            if changes.count >= 128 || ContinuousClock.now >= deadline {
                                publishPending()
                                await Task.yield()
                            }
                        } else {
                            let deadline = ContinuousClock.now + .milliseconds(75)
                            publishDeadline = deadline
                            publication = Task {
                                do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                                guard !Task.isCancelled else { return }
                                publication = nil
                                publishPending()
                            }
                        }
                    }
                } onCancel: {
                    subscription.stop()
                }
            } catch {
                if baseline != watchBaseline { return isCurrentAttempt() }
                if let failure = subscription.invalidatingFailure { throw failure }
                switch error as? DesktopWatchFailure {
                case .accessDenied, .overflow: break
                default: publishPending()
                }
                throw error
            }
            guard isCurrentAttempt() else { return false }
            guard baseline == watchBaseline else { return true }
            if let failure = subscription.invalidatingFailure { throw failure }
            publishPending()
            if let version = watchVersion, subscribedAt.duration(to: inventoryNow()) >= .seconds(40) {
                watching = true
                confirmWatch(version, request: request)
            } else if !receivedEvent {
                markWatchInterrupted(studioText("Watch 连接已中断。"))
            }
            return true
        } catch {
            guard isCurrentAttempt() else { return false }
            let issue = error.localizedDescription
            switch error as? DesktopWatchFailure {
            case .expired:
                invalidateWatchBaseline(for: request)
                listSnapshots[request] = nil
                sharedLists.remove(sharedQuery)
                filledRequest = nil
                return true
            case .disconnected:
                markWatchInterrupted(issue)
                return true
            case .accessDenied(.unauthorized, let issue):
                rejectInventory(access, denial: .unauthorized, issue: issue)
                return false
            case .accessDenied(.forbidden, _):
                watchUnavailableUntil = watchUnavailableUntil.filter { $0.value > inventoryNow() }
                watchUnavailableUntil[access] = inventoryNow().advanced(by: .seconds(60))
                fallthrough
            default:
                invalidateWatchBaseline(for: request)
                watchIssue = issue
                return false
            }
        }
    }

    private func markWatchInterrupted(_ issue: String) {
        healthFeed?.withdraw(self)
        watching = false
        watchIssue = issue
        if watchFailureSince == nil { watchFailureSince = inventoryNow() }
    }

    func invalidateWatchBaseline(for request: DesktopListRequest) {
        healthFeed?.withdraw(self)
        watchBaseline = UUID()
        watchVersion = nil
        watchConfirmedAt = nil
        watchSummaryTime = nil
        watching = false
        watchSubscription?.stop()
        listSnapshots[request]?.watchVersion = nil
        listSnapshots[request]?.watchRevision = nil
    }

    func confirmWatch(_ version: String, request: DesktopListRequest) {
        watchVersion = version
        watchConfirmedAt = inventoryNow()
        if watchLastSuccess.map({ Date.now.timeIntervalSince($0) >= 1 }) ?? true { watchLastSuccess = .now }
        if filledRequest != request {
            filledRequest = request
            if pendingSelection != nil { selectPending(reportMissing: true) }
        }
        if watchIssue != nil { watchIssue = nil }
        if watchFailureSince != nil { watchFailureSince = nil }
        retainWatchCheckpoint(for: request)
        healthFeed?.observed(self, request: request)
    }

    private func retainWatchCheckpoint(for request: DesktopListRequest) {
        guard let version = watchVersion, let confirmedAt = watchConfirmedAt, request.connection == connection,
              inventoryAccess.allows(.list(request.kind, namespace: request.namespace)),
              var snapshot = listSnapshots[request] else { return }
        snapshot.storedAt = confirmedAt
        snapshot.watchVersion = version
        snapshot.watchRevision = revision
        listSnapshots[request] = snapshot
    }

    nonisolated static func updatingInventory(_ rows: [DesktopResourceRow], with changes: [DesktopWatchSource.Event.Change],
                                   sharing: Bool = false) -> [DesktopResourceRow] {
        var result = rows
        if changes.count == 1, let change = changes.first {
            switch change {
            case .upsert(let row):
                let updated = sharing ? row.sharedSummary : row
                // Event display names are reasons (e.g. BackOff), not Kubernetes object names.
                if let index = result.firstIndex(where: { $0.namespace == row.namespace && $0.reference.name == row.reference.name }) {
                    result[index] = updated
                } else { result.append(updated) }
            case .delete(let row): result.removeAll { $0.id == row.id }
            case .bookmark: break
            }
            return result
        }

        // Names identify a position in this resource list. A delete must also match the UID
        // so that a delayed delete for a replaced object cannot remove the new object.
        func key(_ row: DesktopResourceRow) -> String { row.namespace + "/" + row.reference.name }
        var indices = Dictionary(rows.enumerated().lazy.map { (key($0.element), $0.offset) }, uniquingKeysWith: { first, _ in first })
        var removed: Set<Int> = []
        for change in changes {
            switch change {
            case .upsert(let row):
                let name = key(row)
                let updated = sharing ? row.sharedSummary : row
                if let index = indices[name] {
                    result[index] = updated
                } else {
                    indices[name] = result.count
                    result.append(updated)
                }
            case .delete(let row):
                let name = key(row)
                if let index = indices[name], result[index].id == row.id {
                    indices.removeValue(forKey: name)
                    removed.insert(index)
                }
            case .bookmark: break
            }
        }
        return removed.isEmpty ? result : result.enumerated().compactMap { removed.contains($0.offset) ? nil : $0.element }
    }

    private func updateSharedWatchInventory(_ rows: [DesktopResourceRow], changes: [DesktopWatchSource.Event.Change],
                                            query: DesktopListRequest, revision: Int) {
        guard query.kind.supportsSharedSnapshot else { return }
        guard rows.count <= sharedLists.maxCost else {
            sharedLists.remove(query)
            watchSummaryTime = nil
            return
        }
        if let cached = sharedLists[query], cached.receivedAt == watchSummaryTime {
            let updated = Self.updatingInventory(cached.value, with: changes, sharing: true)
            let snapshot = DesktopInventorySnapshot(updated, revision: revision)
            sharedLists.store(snapshot, for: query, cost: updated.count)
            watchSummaryTime = snapshot.receivedAt
        } else {
            watchSummaryTime = shareInventory(.init(rows, revision: revision), for: query)?.receivedAt
        }
    }

    func stopWatch(keepingHealth: Bool = false) {
        if !keepingHealth { healthFeed?.withdraw(self) }
        watchAttempt = nil
        watchSubscription?.stop()
        watchSubscription = nil
        if !keepingHealth && watching { watching = false }
    }
}
