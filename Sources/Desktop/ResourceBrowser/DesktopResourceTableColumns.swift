import Foundation

struct DesktopResourceColumn: Codable, Identifiable, Hashable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case namespace, status, ready, restarts, node, cpu, memory, summary, created, field
        var title: String {
            switch self {
            case .namespace: studioText("命名空间")
            case .status: studioText("状态")
            case .ready: studioText("就绪")
            case .restarts: studioText("重启")
            case .node: studioText("节点")
            case .cpu: "CPU"
            case .memory: studioText("内存")
            case .summary: studioText("摘要")
            case .created: studioText("创建时间")
            case .field: studioText("资源字段")
            }
        }
    }

    let kind: Kind
    var name: String? = nil
    var path: String? = nil
    var visible = true
    var id: String { kind == .field ? "field:" + (path ?? "") : kind.rawValue }
    var title: String { kind == .field ? name ?? kind.title : kind.title }

    var preferredWidth: CGFloat {
        switch kind {
        case .ready, .restarts: 52
        case .cpu, .memory: 56
        case .status: 168
        case .namespace: 92
        case .node, .created, .field: 110
        case .summary: 140
        }
    }

    func preferredWidth(for resource: DesktopResourceKind) -> CGFloat {
        if resource.hasReplicaWorkbench {
            switch kind {
            case .status: return 50
            case .ready, .summary: return 79
            case .created: return 65
            default: break
            }
        }
        return kind == .status && resource == .pods ? 58 : preferredWidth
    }
}

struct DesktopColumnLayout: Codable, Equatable, Sendable {
    var scope: DesktopContextKey
    let resource: String
    var columns: [DesktopResourceColumn]

    static func defaults(_ kind: DesktopResourceKind, status: Bool = true, details: Bool = true, age: Bool = true)
        -> [DesktopResourceColumn] {
        if kind.hasReplicaWorkbench {
            return [.init(kind: .status, visible: status), .init(kind: .ready, visible: details),
                    .init(kind: .created, visible: age), .init(kind: .namespace, visible: false)]
        }
        let resourceFields: [DesktopResourceColumn.Kind] = kind == .pods ? [.ready, .restarts, .node, .cpu, .memory] : [.summary]
        return ([.namespace, .status] + resourceFields + [.created]).map { kind in
            .init(kind: kind, visible: kind == .namespace || (kind == .status ? status : kind == .created ? age : details))
        }
    }

    static func resourceKey(_ kind: DesktopResourceKind) -> String {
        if case .discovered(let api) = kind { return api.groupVersion + "/" + api.name }
        return kind.apiGroup + "/" + kind.rawValue
    }

    static let minimumNameWidth: CGFloat = 142
    static let batchColumnWidth: CGFloat = 40
    // The native table adds space between cells and at the edges of the header.
    static let nativeColumnSpacing: CGFloat = 18
    static let nativeHorizontalInset: CGFloat = 12

    static func fitting(_ columns: [DesktopResourceColumn], width: CGFloat, batchMode: Bool,
                        resource: DesktopResourceKind? = nil)
        -> (columns: [DesktopResourceColumn], nameWidth: CGFloat) {
        let priorities: [DesktopResourceColumn.Kind] = resource?.hasReplicaWorkbench == true
            ? [.status, .ready, .summary, .created, .namespace] : [.namespace, .status, .ready, .restarts]
        let batchWidth = batchMode ? batchColumnWidth + nativeColumnSpacing : 0
        let nameAndDataWidth = width - nativeHorizontalInset - nativeColumnSpacing - batchWidth
        let reservedNameWidth = width < 420 ? minimumNameWidth : 180
        var remaining = nameAndDataWidth - reservedNameWidth
        var included: Set<DesktopResourceColumn.ID> = []
        let ordered = priorities.flatMap { kind in columns.filter { $0.kind == kind } }
            + columns.filter { !priorities.contains($0.kind) }
        for column in ordered {
            let cost = (resource.map { column.preferredWidth(for: $0) } ?? column.preferredWidth) + nativeColumnSpacing
            guard remaining >= cost else { continue }
            included.insert(column.id)
            remaining -= cost
        }
        return (columns.filter { included.contains($0.id) }, max(minimumNameWidth, reservedNameWidth + remaining))
    }
}

struct DesktopTableSort: SortComparator {
    var column: DesktopResourceColumn? = nil
    var order: SortOrder = .forward

    private typealias Usage = (cpu: Double?, memory: Double?)

    var usesMetrics: Bool { column?.kind == .cpu || column?.kind == .memory }

    func compare(_ lhs: DesktopResourceRow, _ rhs: DesktopResourceRow) -> ComparisonResult {
        compare(lhs, rhs, nil, nil)
    }

    // Sort indices so swaps don't move entire resource rows. Resolve metric timestamps,
    // container totals and units once per row, preserving the displayed precision.
    static func sorted(_ rows: [DesktopResourceRow], by order: [Self],
                       metrics: (DesktopResourceRow) -> DesktopCompute?) -> [DesktopResourceRow] {
        guard rows.count > 1, !order.isEmpty else { return rows }
        // The default sort only needs display names. Keep comparisons on a
        // compact buffer instead of traversing two full resource rows per pair.
        if order.count == 1, order[0].column == nil {
            let names = rows.map { $0.name }
            let before: ComparisonResult = order[0].order == .forward ? .orderedAscending : .orderedDescending
            let indices = names.indices.sorted { names[$0].localizedStandardCompare(names[$1]) == before }
            return indices.map { rows[$0] }
        }
        let needsCPU = order.contains { $0.column?.kind == .cpu }
        let needsMemory = order.contains { $0.column?.kind == .memory }
        let usage: [Usage] = needsCPU || needsMemory ? rows.map { row in
            let total = metrics(row)
            return (cpu: needsCPU ? total?.cpu.flatMap(DesktopCompute.quantity) : nil,
                    memory: needsMemory ? total?.memory.flatMap(DesktopCompute.quantity) : nil)
        } : []
        let indices = rows.indices.sorted { (i: Int, j: Int) in
            let lhs = usage.isEmpty ? nil : usage[i]
            let rhs = usage.isEmpty ? nil : usage[j]
            for sort in order {
                let result = sort.compare(rows[i], rows[j], lhs, rhs)
                if result != .orderedSame { return result == .orderedAscending }
            }
            return false
        }
        return indices.map { rows[$0] }
    }

    private func compare(_ lhs: DesktopResourceRow, _ rhs: DesktopResourceRow, _ lhsUsage: Usage?, _ rhsUsage: Usage?) -> ComparisonResult {
        let result: ComparisonResult
        switch column?.kind {
        case nil: result = lhs.name.localizedStandardCompare(rhs.name)
        case .namespace: result = lhs.namespace.localizedStandardCompare(rhs.namespace)
        case .status:
            let workload = lhs.reference.kind.hasReplicaWorkbench && rhs.reference.kind.hasReplicaWorkbench
            result = workload ? lhs.workloadStatus.title.localizedStandardCompare(rhs.workloadStatus.title)
                : lhs.presentationStatus.title.localizedStandardCompare(rhs.presentationStatus.title)
        case .ready:
            result = (lhs.workloadProgress?.readiness ?? lhs.ready).localizedStandardCompare(rhs.workloadProgress?.readiness ?? rhs.ready)
        case .restarts: result = lhs.restarts == rhs.restarts ? .orderedSame : lhs.restarts < rhs.restarts ? .orderedAscending : .orderedDescending
        case .node: result = (lhs.node ?? "").localizedStandardCompare(rhs.node ?? "")
        case .summary: result = lhs.summary.localizedStandardCompare(rhs.summary)
        case .created: result = lhs.created.localizedStandardCompare(rhs.created)
        case .field:
            let path = column?.path ?? ""
            result = (lhs.tableField(path) ?? "").localizedStandardCompare(rhs.tableField(path) ?? "")
        case .cpu, .memory:
            let left = column?.kind == .cpu ? lhsUsage?.cpu : lhsUsage?.memory
            let right = column?.kind == .cpu ? rhsUsage?.cpu : rhsUsage?.memory
            result = left == right ? .orderedSame : (left ?? -1) < (right ?? -1) ? .orderedAscending : .orderedDescending
        }
        guard order == .reverse, result != .orderedSame else { return result }
        return result == .orderedAscending ? .orderedDescending : .orderedAscending
    }
}
