import SwiftUI

private enum PulseSection: String, CaseIterable, Identifiable {
    case nodes, pods, deployments, statefulsets, daemonsets, jobs, events, metrics, podMetrics

    var id: Self { self }
    var resource: DesktopResourceKind? { self == .podMetrics ? .pods : DesktopResourceKind(rawValue: rawValue) }

    func inventoryScope(_ namespace: DesktopNamespace) -> DesktopInventoryAccess.Scope {
        switch self {
        case .metrics: .init(resource: .nodeMetrics, namespace: .all)
        case .podMetrics: .init(resource: .podMetrics, namespace: namespace)
        default: .list(resource ?? .nodes, namespace: namespace)
        }
    }

    var title: String {
        if self == .metrics { return studioText("节点 CPU／内存") }
        if self == .podMetrics { return studioText("Pod CPU／内存") }
        if self == .events { return studioText("告警事件") }
        return resource?.title ?? rawValue
    }

    @MainActor
    func cached(in workspace: DesktopWorkspace, connection: DesktopConnection, namespace: DesktopNamespace) -> PulseResult? {
        let ticket = workspace.inventoryAccess.ticket(for: inventoryScope(namespace))
        var value: PulseResult?
        if self == .podMetrics {
            value = workspace.cachedPodMetrics(in: connection, namespace: namespace).map(metricSummary)
        } else if let resource {
            value = workspace.cachedResources(resource, in: connection, namespace: namespace).map(summary)
        }
        value?.ticket = ticket
        return value
    }

    @MainActor
    func load(in workspace: DesktopWorkspace, connection: DesktopConnection, namespace: DesktopNamespace,
              revision: Int, freshFor: Duration) async -> PulseResult {
        let scope = inventoryScope(namespace)
        let ticket = workspace.inventoryAccess.ticket(for: scope)
        var value = await read(in: workspace, connection: connection, namespace: namespace, revision: revision,
                               freshFor: freshFor, scope: scope, ticket: ticket)
        value.ticket = value.accessDenied ? workspace.inventoryAccess.ticket(for: scope) : ticket
        return value
    }

    private func read(in workspace: DesktopWorkspace, connection: DesktopConnection, namespace: DesktopNamespace,
                      revision: Int, freshFor: Duration, scope: DesktopInventoryAccess.Scope,
                      ticket: DesktopInventoryAccess.Ticket) async -> PulseResult {
        do {
            if self == .metrics {
                let text = try await DesktopResourceReader.text(["top", "nodes", "--no-headers"], in: connection)
                await workspace.confirmInventoryAccess(scope, ticket: ticket, in: connection)
                let lines = text.split(whereSeparator: \.isNewline)
                let readings = lines.compactMap { line -> PulseReading? in
                    let values = line.split(whereSeparator: \.isWhitespace)
                    guard values.count == 5, KubernetesResourceKind.validName(String(values[0])) else { return nil }
                    let target = DesktopResourceReference(kind: .nodes, name: String(values[0]), namespace: "", uid: nil)
                    let usage = DesktopCompute(cpu: "\(values[1]) (\(values[2]))", memory: "\(values[3]) (\(values[4]))")
                    return .init(target: target, usage: usage)
                }
                return readings.count == lines.count ? .init(readings: Array(readings.prefix(4)), updatedAt: .now)
                    : .init(rawMetrics: text, updatedAt: .now)
            }
            if self == .podMetrics {
                return try await metricSummary(workspace.sharedPodMetrics(in: connection, namespace: namespace, revision: revision))
            }
            guard let resource else { return .init() }
            return try await summary(workspace.sharedResources(resource, in: connection, namespace: namespace, revision: revision,
                                                               freshFor: freshFor))
        } catch {
            if self == .metrics { await workspace.recordInventoryError(error, scope: scope, ticket: ticket, in: connection) }
            return .init(error: error.localizedDescription, accessDenied: (error as? DesktopReadError)?.isAccessDenied == true)
        }
    }

    private func summary(_ snapshot: DesktopInventorySnapshot<[DesktopResourceRow]>) -> PulseResult {
        let rows = snapshot.value
        let unhealthy = rows.filter { $0.presentationStatus.needsAttention }.sorted { lhs, rhs in
            let left = lhs.presentationStatus.severity.rawValue
            let right = rhs.presentationStatus.severity.rawValue
            if left != right { return left > right }
            if self == .events {
                let leftTime = lhs.eventDetail?.lastObserved ?? .distantPast
                let rightTime = rhs.eventDetail?.lastObserved ?? .distantPast
                if leftTime != rightTime { return leftTime > rightTime }
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        let recoveries = rows.filter { $0.presentationStatus.severity == .healthy && $0.restarts > 0 }.count
        return .init(count: self == .events ? unhealthy.count : rows.count,
                     unhealthy: self == .events ? nil : unhealthy.count,
                     recoveries: recoveries, anomalies: Array(unhealthy.prefix(4)), updatedAt: snapshot.updatedAt)
    }

    private func metricSummary(_ snapshot: DesktopInventorySnapshot<[String: DesktopPodMetric]>) -> PulseResult {
        let readings = snapshot.value.values.sorted { $0.key < $1.key }.prefix(4).map { metric in
            PulseReading(target: .init(kind: .pods, name: metric.metadata.name,
                                       namespace: metric.metadata.namespace, uid: nil), usage: metric.total)
        }
        return .init(count: snapshot.value.count, readings: readings, updatedAt: snapshot.updatedAt)
    }
}

private struct PulseResult: Sendable {
    var count: Int?
    var unhealthy: Int?
    var recoveries = 0
    var anomalies: [DesktopResourceRow] = []
    var readings: [PulseReading] = []
    var rawMetrics: String?
    var error: String?
    var updatedAt: Date?
    var accessDenied = false
    var ticket: DesktopInventoryAccess.Ticket?
}

private struct PulseReading: Identifiable, Sendable {
    let target: DesktopResourceReference
    let usage: DesktopCompute
    var id: DesktopResourceReference { target }
}

struct DesktopPulse: View {
    @ObservedObject var workspace: DesktopWorkspace
    @Environment(\.colorScheme) private var scheme
    @State private var snapshot: Snapshot?

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    private struct Scope: Equatable {
        let connection: DesktopConnection
        let namespace: DesktopNamespace
        let revision: Int
        let repeats: Bool
        let refreshSeconds: Int

        func hasSameScope(as other: Self) -> Bool { connection == other.connection && namespace == other.namespace }
    }

    private struct Snapshot {
        let scope: Scope
        var values: [PulseSection: PulseResult] = [:]
    }

    private var scope: Scope? {
        guard let connection = workspace.connection, connection.context.name == workspace.contextName else { return nil }
        return Scope(connection: connection, namespace: workspace.namespace, revision: workspace.revision,
                     repeats: workspace.autoRefresh, refreshSeconds: workspace.refreshIntervals[.pulse])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(studioText("Pulse 集群概览")).font(.title2.bold())
                Spacer()
                Button(action: workspace.refresh) { Image(systemName: "arrow.clockwise") }
                    .help(studioText("刷新资源（⌘R）"))
                    .accessibilityLabel(studioText("刷新资源"))
                    .accessibilityIdentifier("desktopPulseRefresh")
                Toggle(studioText("自动刷新"), isOn: $workspace.autoRefresh).toggleStyle(.checkbox)
            }
            if let scope {
                Label(scope.connection.context.name + " / " + scope.namespace.title, systemImage: "server.rack")
                    .font(.callout.monospaced()).foregroundStyle(palette.reference)
                    .accessibilityIdentifier("desktopPulseScope")
                if workspace.readOnly {
                    Label(studioText("只读模式"), systemImage: "lock").foregroundStyle(.secondary)
                }
                Text(studioText("节点与节点指标按集群统计，其余资源按所选命名空间统计。"))
                    .font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 190))], spacing: 10) {
                        ForEach(PulseSection.allCases) { section in card(section, scope: scope) }
                    }
                }
                if let issue = workspace.inventoryAccess.authenticationIssue {
                    Text(issue).font(.caption).foregroundStyle(.secondary)
                } else if let date = PulseSection.allCases.compactMap({ visibleValue($0, scope: scope)?.updatedAt }).min() {
                    Text(studioText("更新于 ") + date.formatted(date: .omitted, time: .standard))
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                ContentUnavailableView(studioText("未连接集群"), systemImage: "server.rack")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopPulse")
        .task(id: scope) { if let scope { await load(scope) } }
    }

    private func visibleValue(_ section: PulseSection, scope: Scope) -> PulseResult? {
        let accessScope = section.inventoryScope(scope.namespace)
        guard let snapshot, snapshot.scope.hasSameScope(as: scope), let value = snapshot.values[section],
              value.ticket == workspace.inventoryAccess.ticket(for: accessScope),
              value.accessDenied || workspace.inventoryAccess.allows(accessScope) else { return nil }
        return value
    }

    private func card(_ section: PulseSection, scope: Scope) -> some View {
        let value = visibleValue(section, scope: scope)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(section.title, systemImage: section.resource?.symbol ?? "chart.bar.xaxis").font(.headline)
                Spacer()
                if let kind = section.resource, workspace.showsResource(kind) {
                    Button { workspace.setKind(kind) } label: { Image(systemName: "arrow.right") }
                        .buttonStyle(.plain)
                        .accessibilityLabel(studioText("打开 \(section.title)"))
                }
            }
            if let value {
                if let error = value.error {
                    StudioStatusLabel(.init(title: value.updatedAt != nil ? studioText("刷新失败 · 显示上次结果")
                                             : section == .metrics || section == .podMetrics ? studioText("指标不可用") : studioText("读取失败"),
                                            severity: .attention))
                        .font(.caption.weight(.medium))
                    Text(error).font(.caption).foregroundStyle(.secondary).lineLimit(3).help(error)
                }
                if value.updatedAt != nil {
                    if let count = value.count {
                        Text(count.formatted()).font(.title.monospacedDigit())
                        if let issues = value.unhealthy {
                            StudioStatusLabel(.init(title: studioText("\(issues) 个资源异常"),
                                                    severity: issues > 0 ? .attention : .neutral)).font(.caption)
                        }
                    }
                    if value.recoveries > 0 {
                        Text(studioText("\(value.recoveries) 个正常 Pod 有历史重启"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(value.anomalies) { row in
                        Divider()
                        anomaly(row)
                    }
                    ForEach(value.readings) { reading in
                        Divider()
                        VStack(alignment: .leading, spacing: 3) {
                            targetLink(reading.target.name, target: reading.target)
                            if !reading.target.namespace.isEmpty { scopeText(reading.target.namespace) }
                            if !reading.usage.title.isEmpty {
                                Text(reading.usage.title).font(.caption.monospaced())
                                    .foregroundStyle(palette.network)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    if let rawMetrics = value.rawMetrics {
                        Text(rawMetrics).font(.caption.monospaced()).lineLimit(5).textSelection(.enabled)
                    }
                }
            } else if workspace.inventoryAccess.authenticationIssue == nil { ProgressView().controlSize(.small) }
        }
        .padding(12).frame(maxWidth: .infinity, minHeight: 95, alignment: .topLeading)
        .background(.quaternary.opacity(0.28), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pulseCard." + section.rawValue)
    }

    private func anomaly(_ row: DesktopResourceRow) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            targetLink(row.name, target: row.eventDetail?.target ?? row.reference)
            StudioStatusLabel(row.presentationStatus).font(.caption)
            if let detail = row.eventDetail, !detail.targetName.isEmpty {
                scopeText(detail.targetName)
            } else if !row.namespace.isEmpty {
                scopeText(row.namespace)
            }
        }
    }

    @ViewBuilder private func targetLink(_ title: String, target: DesktopResourceReference) -> some View {
        let name = Text(title).lineLimit(2).truncationMode(.middle)
            .multilineTextAlignment(.leading).help(title)
        if workspace.showsResource(target.kind) {
            Button { workspace.navigate(to: target) } label: { name }
                .buttonStyle(.link)
        } else {
            name.textSelection(.enabled)
        }
    }

    private func scopeText(_ title: String) -> some View {
        Text(title).font(.caption.monospaced()).foregroundStyle(palette.reference)
            .lineLimit(2).truncationMode(.middle).help(title)
    }

    private func load(_ scope: Scope) async {
        guard !Task.isCancelled, self.scope == scope else { return }
        let workspace = self.workspace
        var values = snapshot.flatMap { $0.scope.hasSameScope(as: scope) ? $0.values : nil } ?? [:]
        for section in PulseSection.allCases {
            if let cached = section.cached(in: workspace, connection: scope.connection, namespace: scope.namespace),
               cached.updatedAt ?? .distantPast >= values[section]?.updatedAt ?? .distantPast {
                values[section] = cached
            }
        }
        snapshot = .init(scope: scope, values: values)
        var source = CommandHistory.Source.pulse
        repeat {
            let activeSource = source
            source = .backgroundRefresh
            await withTaskGroup(of: (PulseSection, PulseResult).self) { group in
                for section in PulseSection.allCases {
                    group.addTask {
                        await CommandHistory.$source.withValue(activeSource) {
                            (section, await section.load(in: workspace, connection: scope.connection,
                                namespace: scope.namespace, revision: scope.revision, freshFor: .seconds(min(8, scope.refreshSeconds - 1))))
                        }
                    }
                }
                for await (key, result) in group {
                    if !Task.isCancelled, self.scope == scope {
                        if let error = result.error, !result.accessDenied, snapshot?.values[key]?.updatedAt != nil {
                            snapshot?.values[key]?.error = error
                        } else {
                            snapshot?.values[key] = result
                        }
                    }
                }
            }
            guard !Task.isCancelled, self.scope == scope else { return }
            guard scope.repeats else { return }
            do { try await Task.sleep(for: .seconds(scope.refreshSeconds)) } catch { return }
        } while !Task.isCancelled && self.scope == scope
    }
}
