import Combine
import SwiftUI

extension DesktopWorkspace {
    var clusterData: DesktopClusterSupplement? {
        guard var result = clusterSupplement, result.request == request, result.namespaceScope == clusterNamespaceScope,
              hasResourceBrowser else { return nil }
        if result.metricsAccess?.isVisible(in: inventoryAccess) != true { result.metrics.removeAll() }
        if result.inventoryAccess?.isVisible(in: inventoryAccess) != true {
            result.podsByNode = nil
            result.quotasByNamespace = nil
        }
        return result
    }

    func reconcileClusterSelection(_ visible: [DesktopResourceRow.ID]) {
        guard hasResourceBrowser, kind.hasClusterWorkbench, !batchMode else { return }
        if clusterListHasMatches != !visible.isEmpty { clusterListHasMatches = !visible.isEmpty }
        guard hasVisibleInventory, pendingSelection == nil, relationInspection == nil, foundInspection == nil else { return }
        if let selection, !visible.contains(selection) { self.selection = nil }
    }

    func loadClusterSupplement(_ request: DesktopListRequest, scope: DesktopNamespace, revision: Int) async {
        func isCurrent() -> Bool {
            !Task.isCancelled && !closed && hasResourceBrowser && request == self.request
                && scope == clusterNamespaceScope && revision == self.revision
        }
        guard isCurrent(), request.kind == .nodes || request.kind == .namespaces else { return }
        var loaded = DesktopClusterSupplement(request: request, namespaceScope: scope)
        if request.kind == .nodes {
            let metricsScope = DesktopInventoryAccess.Scope(resource: .nodeMetrics, namespace: .all)
            let podScope = DesktopInventoryAccess.Scope.list(.pods, namespace: scope)
            let podStamp = inventoryAccess.stamp(for: podScope)
            async let latestMetrics = readClusterData(in: request.connection, scope: metricsScope, revision: revision) {
                try await DesktopNodeMetric.list(in: request.connection)
            }
            do {
                let pods = try await sharedResources(.pods, in: request.connection, namespace: scope, revision: revision)
                loaded.podsByNode = Dictionary(grouping: pods.value.filter { $0.node != nil }, by: { $0.node ?? "" })
                loaded.inventoryAccess = podStamp
            } catch is CancellationError { return }
            catch { loaded.inventoryIssue = error.localizedDescription }
            do {
                let (metrics, stamp) = try await latestMetrics
                loaded.metrics = Dictionary(metrics.map { ($0.metadata.name, $0) },
                                            uniquingKeysWith: { a, b in a.timestamp >= b.timestamp ? a : b })
                loaded.metricsAccess = stamp
            } catch is CancellationError { return }
            catch { loaded.metricsIssue = error.localizedDescription }
        } else {
            do {
                let (quotas, stamp) = try await readClusterData(in: request.connection,
                    scope: .list(.resourceQuota, namespace: scope), revision: revision) {
                    try await DesktopResourceQuota.list(in: request.connection, namespace: scope)
                }
                loaded.quotasByNamespace = Dictionary(grouping: quotas, by: { $0.metadata.namespace })
                loaded.inventoryAccess = stamp
            } catch is CancellationError { return }
            catch { loaded.inventoryIssue = error.localizedDescription }
        }
        guard isCurrent() else { return }
        clusterSupplement = loaded
    }

    private func readClusterData<Value: Sendable>(in connection: DesktopConnection,
                                                 scope: DesktopInventoryAccess.Scope, revision: Int,
                                                 read: @Sendable () async throws -> Value)
        async throws -> (Value, DesktopInventoryAccess.Stamp) {
        guard !Task.isCancelled, !closed, self.connection == connection, self.revision == revision else {
            throw CancellationError()
        }
        let stamp = inventoryAccess.stamp(for: scope)
        do {
            let result = try await read()
            guard !Task.isCancelled, !closed, self.connection == connection, self.revision == revision,
                  inventoryAccess.ticket(for: scope) == stamp.ticket else { throw CancellationError() }
            confirmInventoryAccess(scope)
            return (result, stamp)
        } catch {
            if !Task.isCancelled, self.revision == revision {
                recordInventoryError(error, scope: scope, ticket: stamp.ticket, in: connection)
            }
            throw error
        }
    }

    func readClusterQuotas(in namespace: String, connection: DesktopConnection, revision: Int)
        async throws -> (rows: [DesktopResourceQuota], access: DesktopInventoryAccess.Stamp) {
        guard self.connection == connection, canSelectNamespace(namespace) else { throw CancellationError() }
        return try await readClusterData(in: connection, scope: .list(.resourceQuota, namespace: .named(namespace)), revision: revision) {
            try await DesktopResourceQuota.list(in: connection, namespace: .named(namespace))
        }
    }

    func listDependencies(for request: DesktopListRequest) -> [DesktopInventoryAccess.Scope] {
        var scopes: [DesktopInventoryAccess.Scope] = [.list(request.kind, namespace: request.namespace)]
        if request.includesBatchResources { scopes.append(.list(.jobs, namespace: request.namespace)) }
        if request.owner?.kind == .deployments { scopes.append(.list(.replicasets, namespace: request.namespace)) }
        return scopes
    }

    func load(_ request: DesktopListRequest, revision: Int) async {
        let scope = listScopeGeneration
        guard current(request, revision: revision, scope: scope) else { return }
        restoreListSnapshot(request)
        watchVersion = nil
        stopWatch()
        loading = true
        defer { if current(request, revision: revision, scope: scope) { loading = false } }
        if request.includesBatchResources {
            await loadBatchResources(request, revision: revision, scope: scope)
            return
        }
        let dependencies = listDependencies(for: request).map(inventoryAccess.stamp)
        do {
            if request.owner == nil {
                _ = try await readInventory(resourceQuery(request), revision: revision)
            } else {
                let result = try await fetch(request, revision: revision)
                guard current(request, revision: revision, scope: scope),
                      dependencies.allSatisfy({ $0.isVisible(in: inventoryAccess) }) else { return }
                apply(result, request: request)
            }
            guard current(request, revision: revision, scope: scope) else { return }
            watchFailureSince = nil
            watchIssue = nil
        } catch {
            guard current(request, revision: revision, scope: scope) else { return }
            listError = error.localizedDescription
        }
    }

    private func loadBatchResources(_ request: DesktopListRequest, revision: Int, scope: UUID) async {
        let kinds: [DesktopResourceKind] = [.cronjobs, .jobs]
        let identity = inventoryAccess.identity
        let firstLoad = filledRequest != request
        var confirmed: Set<DesktopResourceKind> = []
        var issues: [DesktopResourceKind: String] = [:]
        let reads = kinds.map { ($0, false) } + (request.selector.isEmpty ? [] : [(.jobs, true)])
        await withTaskGroup(of: (DesktopResourceKind, Bool, DesktopInventoryAccess.Stamp, Result<[DesktopResourceRow], Error>).self) { group in
            for (kind, historyOnly) in reads {
                let stamp = inventoryAccess.stamp(for: .list(kind, namespace: request.namespace))
                group.addTask { @MainActor in
                    do {
                        let rows = try await self.readResourceRows(kind, in: request.connection, namespace: request.namespace,
                                                                   selector: historyOnly ? "" : request.selector, revision: revision)
                        return (kind, historyOnly, stamp, .success(rows))
                    } catch {
                        return (kind, historyOnly, stamp, .failure(error))
                    }
                }
            }
            for await (kind, historyOnly, stamp, result) in group {
                guard current(request, revision: revision, scope: scope), inventoryAccess.identity == identity else {
                    group.cancelAll()
                    return
                }
                switch result {
                case .success(let updated) where stamp.isVisible(in: inventoryAccess):
                    if kind == .jobs && (historyOnly || request.selector.isEmpty) {
                        batchJobHistoryIssue = nil
                        let runs = updated.reduce(into: [DesktopResourceReference: [DesktopResourceRow]]()) { inventory, job in
                            if let owner = job.cronJobOwner, owner.uid?.isEmpty == false, owner.namespace == job.namespace {
                                inventory[owner, default: []].append(job.sharedSummary)
                            }
                        }
                        batchRunInventory = runs.mapValues(DesktopResourceRelations.CronJobRunHistory.init(runs:))
                    }
                    if historyOnly { continue }
                    if kind == .cronjobs {
                        confirmCronSchedules(updated)
                    }
                    confirmed.insert(kind)
                    loadedBatchKinds.insert(kind)
                    batchValidatedAt[kind] = inventoryNow()
                    let combined = rows.filter { $0.reference.kind != kind } + updated
                    let issue = kinds.compactMap { issues[$0] }.joined(separator: "\n")
                    let resolvingNavigation = pendingSelection != nil
                    apply(combined, request: request, issue: issue.isEmpty ? nil : issue, confirmedBatchKinds: confirmed)
                    if firstLoad, batchExpandedPlans.isEmpty,
                       let plan = batchOutline.plans.first(where: { !$0.runs.isEmpty }) {
                        batchExpandedPlans.insert(plan.id)
                    }
                    if !batchMode, pendingSelection == nil, pendingBatchPosition == nil,
                       (resolvingNavigation && selection == nil) || selectedRow.map(filterHidesBatchRow) == true {
                        selectBatchRow(firstBatchMatch?.id)
                    }
                case .failure(let error) where !(error is CancellationError):
                    if kind == .jobs && (historyOnly || request.selector.isEmpty) {
                        batchJobHistoryIssue = error.localizedDescription
                        batchRunInventory = nil
                    }
                    if historyOnly { continue }
                    issues[kind] = kind.title + " · " + error.localizedDescription
                    listError = kinds.compactMap { issues[$0] }.joined(separator: "\n")
                    listSnapshots[request]?.issue = listError
                default: break
                }
            }
        }
    }

    func readResourceRows(_ kind: DesktopResourceKind, in connection: DesktopConnection, namespace: DesktopNamespace,
                          selector: String = "", revision: Int? = nil) async throws -> [DesktopResourceRow] {
        let query = resourceQuery(kind, in: connection, namespace: namespace, selector: selector)
        return try await readInventory(query, revision: revision ?? self.revision).value.rows
    }

    func cachedResources(_ kind: DesktopResourceKind, in connection: DesktopConnection, namespace: DesktopNamespace)
        -> DesktopInventorySnapshot<[DesktopResourceRow]>? {
        guard !closed, self.connection == connection, inventoryAccess.allows(.list(kind, namespace: namespace)) else { return nil }
        return sharedLists[resourceQuery(kind, in: connection, namespace: namespace)]
    }

    func sharedResources(_ kind: DesktopResourceKind, in connection: DesktopConnection, namespace: DesktopNamespace,
                         revision: Int, freshFor: Duration = .seconds(5), observeInspectorCache: Bool = false)
        async throws -> DesktopInventorySnapshot<[DesktopResourceRow]> {
        guard !closed, self.connection == connection, self.revision == revision else { throw CancellationError() }
        guard kind.supportsSharedSnapshot else { throw DesktopReadError(studioText("读取失败")) }
        let query = resourceQuery(kind, in: connection, namespace: namespace)
        let access = DesktopInventoryAccess.Scope.list(kind, namespace: namespace)
        let ticket = inventoryAccess.ticket(for: access)
        let maxAge = kind == .events ? min(.seconds(3), freshFor) : freshFor
        let cached = cachedResources(kind, in: connection, namespace: namespace)
        // A live recheck may report a denial. An inspector must join it rather than
        // return an older success from the normal five-second reuse window.
        if let cached, cached.revision == revision, cached.isRecent(within: maxAge),
           !observeInspectorCache || !listReads.isReading(query, revision: revision, ticket: ticket) {
            return cached
        }

        // Only a complete query from this exact connection may satisfy a supplementary read.
        // Never seed an inspector, a manually invalidated list or a Watch cursor from a summary.
        if !observeInspectorCache, inventoryAccess.allows(access),
           let latest = healthFeed?.latest(for: query, freshFor: maxAge), latest.receivedAt >= healthCacheCutoff,
           cached.map({ $0.receivedAt < latest.receivedAt }) ?? true {
            return .init(value: latest.value.map(\.sharedSummary), revision: revision,
                         receivedAt: latest.receivedAt, updatedAt: latest.updatedAt)
        }
        let recordObservation: (() -> Void)?
        if observeInspectorCache && kind != .events && freshFor == .seconds(5) {
            let startedAt = inventoryNow()
            let candidateAge = inspectorCacheObservation.candidateAge(for: query, ticket: ticket, at: startedAt)
            let candidateHit = cached?.revision == revision && cached?.isRecent(within: candidateAge) == true
            recordObservation = { [weak self] in
                guard let self else { return }
                inspectorCacheObservation.record(query, ticket: ticket, startedAt: startedAt, completedAt: inventoryNow(),
                                                 candidateHit: candidateHit)
            }
        } else {
            recordObservation = nil
        }
        let response = try await readInventory(query, revision: revision, onSuccessfulRead: recordObservation)
        guard connection == self.connection, revision == self.revision, inventoryAccess.ticket(for: access) == ticket else { throw CancellationError() }
        if let current = sharedLists[query], current.revision == revision, current.receivedAt >= response.receivedAt { return current }
        return response.map { $0.rows.map(\.sharedSummary) }
    }

    func resourceQuery(_ kind: DesktopResourceKind, in connection: DesktopConnection, namespace: DesktopNamespace,
                               selector: String = "") -> DesktopListRequest {
        .init(connection: connection, namespace: kind.inventoryNamespace(namespace), kind: kind, selector: selector, owner: nil)
    }

    func resourceQuery(_ request: DesktopListRequest) -> DesktopListRequest {
        resourceQuery(request.kind, in: request.connection, namespace: request.namespace, selector: request.selector)
    }

    func readInventory(_ query: DesktopListRequest, revision: Int, watchSource: DesktopWatchSource? = nil,
                               onSuccessfulRead: (() -> Void)? = nil)
        async throws -> DesktopInventorySnapshot<DesktopResourceList> {
        guard !closed, connection == query.connection, self.revision == revision else { throw CancellationError() }
        let scope = DesktopInventoryAccess.Scope.list(query.kind, namespace: query.namespace)
        let ticket = inventoryAccess.ticket(for: scope)
        func isCurrentRead() -> Bool {
            !closed && !Task.isCancelled && connection == query.connection && self.revision == revision
                && inventoryAccess.ticket(for: scope) == ticket
        }
        func read() async throws -> DesktopInventorySnapshot<DesktopResourceList> {
            try await listReads.read(query, revision: revision, ticket: ticket, publish: { [weak self] snapshot in
                guard let self, isCurrentRead() else { return }
                onSuccessfulRead?()
                confirmInventoryAccess(scope)
                publishInventory(snapshot, for: query)
            }) { [weak self] in
                guard let self else { throw CancellationError() }
                try await prepareInventoryRead(query, revision: revision, scope: scope, ticket: ticket)
                if let joined = try await joinMonitoringRead(query, scope: scope, source: watchSource) {
                    return joined
                }
                if let watchSource {
                    let snapshot = try await watchSource.snapshot()
                    return .init(rows: snapshot.rows, version: snapshot.version)
                }
                return try await DesktopResourceReader.listSnapshot(query.kind, in: query.connection, namespace: query.namespace,
                                                                    selector: query.selector)
            }
        }
        do {
            var snapshot = try await read()
            guard isCurrentRead() else { throw CancellationError() }
            // A normal kubectl LIST may have joined first and returned a synthesized list without a cursor.
            if watchSource != nil && snapshot.value.version == nil { snapshot = try await read() }
            guard isCurrentRead() else { throw CancellationError() }
            return snapshot
        } catch {
            if self.revision == revision {
                recordInventoryError(error, scope: scope, ticket: ticket, in: query.connection)
            }
            throw error
        }
    }

    private func joinMonitoringRead(_ query: DesktopListRequest, scope: DesktopInventoryAccess.Scope,
                                    source: DesktopWatchSource?) async throws -> DesktopResourceList? {
        guard inventoryAccess.allows(scope), let healthFeed else { return nil }
        return try await healthFeed.sharedRead(query, since: healthCacheCutoff, source: source)
    }

    private func prepareInventoryRead(_ query: DesktopListRequest, revision: Int, scope: DesktopInventoryAccess.Scope,
                                      ticket: DesktopInventoryAccess.Ticket) throws {
        guard !closed, !Task.isCancelled, connection == query.connection, self.revision == revision,
              inventoryAccess.ticket(for: scope) == ticket else { throw CancellationError() }
        guard let active = request, active.owner == nil, !active.includesBatchResources,
              resourceQuery(active) == query, watchVersion != nil || watchSubscription != nil else { return }
        // Fence the stream before starting the new LIST. Delivery time cannot order Watch replay against a LIST response.
        invalidateWatchBaseline(for: active)
    }

    private func publishInventory(_ snapshot: DesktopInventorySnapshot<DesktopResourceList>, for query: DesktopListRequest) {
        func matches(_ page: DesktopListRequest) -> Bool {
            page.owner == nil && !page.includesBatchResources && resourceQuery(page) == query
        }
        let result = snapshot.map(\.rows)
        let shared: DesktopInventorySnapshot<[DesktopResourceRow]>?
        if result.value.count <= sharedLists.maxCost {
            shared = shareInventory(result, for: query)
        } else {
            sharedLists.remove(query)
            shared = nil
        }
        if let active = request, matches(active) {
            apply(result.value, request: active)
            if autoRefresh, watchAttempt != nil, let version = snapshot.value.version {
                watchSummaryTime = shared?.receivedAt
                confirmWatch(version, request: active)
            }
        }
        for page in Array(listSnapshots.keys) where page != displayedRequest && matches(page) {
            rememberList(result.value, for: page, updatedAt: snapshot.updatedAt, complete: true)
        }
    }

    func recordInventoryError(_ error: Error, scope: DesktopInventoryAccess.Scope, ticket: DesktopInventoryAccess.Ticket,
                              in connection: DesktopConnection, includeForbidden: Bool = true) {
        guard !closed, self.connection == connection, let failure = error as? DesktopReadError,
              let denial = failure.accessDenial, includeForbidden || denial == .unauthorized else { return }
        let members = scope.namespaceMembers
        if let namespace = failure.forbiddenNamespace,
           let index = members.firstIndex(where: { $0.namespace.name == namespace }) {
            let member = members[index]
            let current = inventoryAccess.ticket(for: member)
            // A change in another member invalidates an aggregate result but does not supersede this member's denial.
            guard current.identity == ticket.identity, current.scope == ticket.memberVersions[index] else { return }
            rejectInventory(member, denial: denial, issue: failure.localizedDescription)
        } else {
            guard inventoryAccess.ticket(for: scope) == ticket else { return }
            rejectInventory(scope, denial: denial, issue: failure.localizedDescription)
        }
    }

    func shareInventory(_ response: DesktopInventorySnapshot<[DesktopResourceRow]>, for query: DesktopListRequest)
        -> DesktopInventorySnapshot<[DesktopResourceRow]>? {
        guard query.kind.supportsSharedSnapshot else { return nil }
        let snapshot = response.map { $0.map(\.sharedSummary) }
        sharedLists.store(snapshot, for: query, cost: snapshot.value.count)
        return snapshot
    }

    func cachedPodMetrics(in connection: DesktopConnection, namespace: DesktopNamespace)
        -> DesktopInventorySnapshot<[String: DesktopPodMetric]>? {
        guard !closed, self.connection == connection, inventoryAccess.allows(.init(resource: .podMetrics, namespace: namespace)) else { return nil }
        return sharedMetrics[.init(connection: connection, namespace: namespace)]
    }

    func sharedPodMetrics(in connection: DesktopConnection, namespace: DesktopNamespace, revision: Int)
        async throws -> DesktopInventorySnapshot<[String: DesktopPodMetric]> {
        guard !closed, self.connection == connection, self.revision == revision else { throw CancellationError() }
        let scope = MetricScope(connection: connection, namespace: namespace)
        let accessScope = DesktopInventoryAccess.Scope(resource: .podMetrics, namespace: namespace)
        let ticket = inventoryAccess.ticket(for: accessScope)
        if let cached = cachedPodMetrics(in: connection, namespace: namespace), cached.revision == revision,
           cached.isRecent(within: .seconds(5)) { return cached }
        do {
            let snapshot = try await metricReads.read(scope, revision: revision, ticket: ticket, publish: { [weak self] snapshot in
                guard let self, !closed, self.connection == connection, self.revision == revision,
                      inventoryAccess.ticket(for: accessScope) == ticket else { return }
                confirmInventoryAccess(accessScope)
                sharedMetrics.store(snapshot, for: scope, cost: snapshot.value.count)
            }) {
                try await DesktopPodMetric.list(in: connection, namespace: namespace)
            }
            guard !closed, self.connection == connection, self.revision == revision,
                  inventoryAccess.ticket(for: accessScope) == ticket else { throw CancellationError() }
            if let current = sharedMetrics[scope], current.revision == revision, current.receivedAt >= snapshot.receivedAt { return current }
            return snapshot
        } catch {
            if self.revision == revision { recordInventoryError(error, scope: accessScope, ticket: ticket, in: connection) }
            throw error
        }
    }

    func loadMetrics(_ request: DesktopListRequest, revision: Int) async {
        guard current(request, revision: revision), request.kind == .pods else { return }
        let access = DesktopInventoryAccess.Scope(resource: .podMetrics, namespace: request.namespace)
        let ticket = inventoryAccess.ticket(for: access)
        do {
            let values = try await sharedPodMetrics(in: request.connection, namespace: request.namespace, revision: revision).value
            guard current(request, revision: revision), inventoryAccess.ticket(for: access) == ticket else { return }
            podMetrics = values
            metricsIssue = nil
        } catch {
            guard current(request, revision: revision) else { return }
            if (error as? DesktopReadError)?.isAccessDenied == true { podMetrics = [:] }
            metricsIssue = error.localizedDescription
        }
    }

    func loadPVCInventory(_ request: DesktopListRequest, revision: Int) async {
        let scope = listScopeGeneration
        guard current(request, revision: revision, scope: scope), displayedRequest == request, usesPVCWorkbench else { return }
        let claims = rows
        let namespaces = Set(claims.map(\.namespace))
        // In configured aggregate scopes, a denied namespace must not hide data for the other namespaces.
        let podScopes: [DesktopNamespace] = request.namespace.configuredNames == nil
            ? [request.namespace] : namespaces.sorted().map(DesktopNamespace.named)
        var pods: [DesktopResourceRow] = []
        var podReads: [String: PVCPodRead] = [:]
        for namespace in podScopes where !claims.isEmpty {
            guard current(request, revision: revision, scope: scope) else { return }
            let access = DesktopInventoryAccess.Scope.list(.pods, namespace: namespace)
            let read: PVCPodRead
            do {
                let inventory = try await readResourceRows(.pods, in: request.connection, namespace: namespace, revision: revision)
                read = .available(inventoryAccess.stamp(for: access))
                pods += inventory.filter { namespaces.contains($0.namespace) }
            } catch is CancellationError { return }
            catch {
                read = .failed((error as? DesktopReadError)?.accessDenial == .forbidden ? .podAccessDenied : .podReadFailed)
            }
            for name in namespaces where namespace.contains(name) { podReads[name] = read }
        }
        guard current(request, revision: revision, scope: scope) else { return }
        let inventory = await DesktopPVCInventory.read(claims: claims, pods: pods, in: request.connection)
        guard current(request, revision: revision, scope: scope), displayedRequest == request, usesPVCWorkbench else { return }
        pvcInventory = .init(inventory: inventory, podReads: podReads)
        reconcileFilteredSelection()
    }

    func readPVCInspection(for row: DesktopResourceRow, in connection: DesktopConnection, revision: Int)
        async throws -> PVCInspection {
        let reference = row.reference
        func isCurrent() -> Bool {
            !closed && !Task.isCancelled && self.connection == connection && self.revision == revision
                && inspectedResource == reference
        }
        guard reference.kind == .persistentvolumeclaims, isCurrent() else { throw CancellationError() }
        let namespace = DesktopNamespace.named(reference.namespace)
        let access = DesktopInventoryAccess.Scope.list(.pods, namespace: namespace)
        let stamp = inventoryAccess.stamp(for: access)
        let pods: [DesktopResourceRow]
        do {
            pods = try await sharedResources(.pods, in: connection, namespace: namespace, revision: revision).value
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard isCurrent() else { throw CancellationError() }
            let issue: DesktopPVCMetricIssue = (error as? DesktopReadError)?.accessDenial == .forbidden
                ? .podAccessDenied : .podReadFailed
            return .init(reference: reference, claim: nil, podRead: .failed(issue))
        }
        guard isCurrent(), stamp.isVisible(in: inventoryAccess) else { throw CancellationError() }
        let inventory = await DesktopPVCInventory.read(claims: [row], pods: pods, in: connection)
        guard isCurrent() else { throw CancellationError() }
        return .init(reference: reference, claim: inventory.claims[reference], podRead: .available(stamp))
    }

    func loadServiceEndpoints(_ request: DesktopListRequest, revision: Int) async {
        let generation = listScopeGeneration
        guard request.kind == .services, current(request, revision: revision, scope: generation),
              displayedRequest == request else { return }
        let groups = Dictionary(grouping: rows.filter { $0.service?.kind != .externalName && !$0.namespace.isEmpty },
                                by: \.namespace)
        let scopes = request.namespace.configuredNames == nil ? [request.namespace]
            : groups.keys.sorted().map(DesktopNamespace.named)
        let kind = DesktopResourceRelations.endpointSlice
        var counts: [DesktopResourceReference: ServiceEndpointCount] = [:]
        for namespace in scopes {
            let members = groups.keys.filter(namespace.contains).sorted()
            guard !members.isEmpty else { continue }
            let access = DesktopInventoryAccess.Scope.list(kind, namespace: namespace)
            let stamp = inventoryAccess.stamp(for: access)
            let memberStamps = members.map { inventoryAccess.stamp(for: .list(kind, namespace: .named($0))) }
            do {
                let inventory = try await DesktopResourceRelations.readServiceEndpointInventory(in: request.connection,
                                                                                                  namespace: namespace)
                guard current(request, revision: revision, scope: generation) else { return }
                confirmInventoryAccess(access, ticket: stamp.ticket, in: request.connection)
                for (name, member) in zip(members, memberStamps) where member.isVisible(in: inventoryAccess) {
                    for row in groups[name] ?? [] {
                        counts[row.reference] = .init(readiness: inventory.readiness(for: row.reference),
                                                      scope: stamp, namespace: member)
                    }
                }
            } catch {
                guard current(request, revision: revision, scope: generation) else { return }
                recordInventoryError(error, scope: access, ticket: stamp.ticket, in: request.connection)
                if inventoryAccess.authenticationIssue != nil { break }
            }
        }
        guard current(request, revision: revision, scope: generation) else { return }
        serviceEndpointReadiness = counts
        if warningsOnly { reconcileFilteredSelection() }
    }

    func loadPodReplicaSets(_ request: DesktopListRequest, revision: Int) async {
        guard current(request, revision: revision), request.kind == .pods else { return }
        // Listing can be denied independently of Pods. Direct controller references still support grouping.
        let access = inventoryAccess.stamp(for: .list(.replicasets, namespace: request.namespace))
        guard let replicas = try? await readResourceRows(.replicasets, in: request.connection, namespace: request.namespace, revision: revision),
              current(request, revision: revision), access.isVisible(in: inventoryAccess) else { return }
        let info = DesktopPodGroup.replicaSetInfo(replicas)
        if podReplicaSets != info { podReplicaSets = info }
    }

    func loadWorkloadRelations(_ request: DesktopListRequest, revision: Int) async {
        guard current(request, revision: revision), request.kind.hasReplicaWorkbench else { return }
        let counterpart: DesktopResourceKind = request.kind == .deployments ? .replicasets : .deployments
        let access = inventoryAccess.stamp(for: .list(counterpart, namespace: request.namespace))
        do {
            let inventory = try await readResourceRows(counterpart, in: request.connection, namespace: request.namespace, revision: revision)
            guard current(request, revision: revision), access.isVisible(in: inventoryAccess) else { return }
            if request.kind == .deployments {
                var grouped: [DesktopResourceReference: [DesktopResourceRow]] = [:]
                for replica in inventory {
                    guard let owner = replica.deploymentController, owner.uid?.isEmpty == false,
                          owner.namespace == replica.namespace else { continue }
                    grouped[owner, default: []].append(replica)
                }
                replicasByDeployment = grouped
            } else {
                visibleDeploymentReferences = Set(inventory.map(\.reference).filter { $0.uid?.isEmpty == false })
                hasCheckedReplicaOwnership = true
                reconcileFilteredSelection()
            }
            workloadRelationsIssue = nil
        } catch {
            guard current(request, revision: revision) else { return }
            if request.kind == .replicasets, (error as? DesktopReadError)?.isAccessDenied == true {
                visibleDeploymentReferences.removeAll()
                hasCheckedReplicaOwnership = true
                reconcileFilteredSelection()
            }
            workloadRelationsIssue = error.localizedDescription
        }
    }

    func metrics(for row: DesktopResourceRow) -> DesktopPodMetric? {
        guard let metric = podMetrics[row.namespace + "/" + row.reference.name], metric.applies(to: row) else { return nil }
        return metric
    }

    private func fetch(_ request: DesktopListRequest, revision: Int) async throws -> [DesktopResourceRow] {
        async let all = readResourceRows(request.kind, in: request.connection, namespace: request.namespace,
                                         selector: request.selector, revision: revision)
        guard let owner = request.owner, let ownerUID = owner.uid else { return try await all }
        if owner.kind == .deployments {
            let replicas = try await readResourceRows(.replicasets, in: request.connection,
                                                      namespace: request.namespace, revision: revision)
            return try await DesktopResourceRelations.deploymentPods(of: owner, replicas: replicas, pods: all)
        }
        if owner.kind == .replicasets { return try await DesktopResourceRelations.workloadChildren(of: owner, among: all) }
        return try await all.filter { $0.owner?.uid == ownerUID }
    }
}
