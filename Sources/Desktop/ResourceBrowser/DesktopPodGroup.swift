import Foundation

enum DesktopPodState: String, CaseIterable, Hashable {
    case ready, waiting, unready, failure, completed, terminating, unknown

    init(_ row: DesktopResourceRow) {
        let phase = row.podPhase
        if phase == "Succeeded" { self = .completed; return }
        if phase == "Terminating" { self = .terminating; return }
        switch row.presentationStatus.severity {
        case .failure: self = .failure
        case .healthy: self = .ready
        case .attention: self = phase == "Pending" ? .waiting : .unready
        case .neutral: self = phase == "Pending" ? .waiting : .unknown
        }
    }

    init(container: PodResult.Container) {
        switch container.presentationStatus.severity {
        case .failure: self = .failure
        case .healthy: self = container.health?.state == "Terminated" ? .completed : .ready
        case .attention: self = container.health?.state == "Waiting" ? .waiting : .unready
        case .neutral: self = .unknown
        }
    }

    var title: String {
        switch self {
        case .ready: studioText("就绪")
        case .waiting: studioText("等待")
        case .unready: studioText("未就绪")
        case .failure: studioText("故障")
        case .completed: studioText("已完成")
        case .terminating: studioText("终止中")
        case .unknown: studioText("未知")
        }
    }
}

struct DesktopPodGroup: Identifiable {
    let owner: DesktopResourceReference
    let members: Members
    let revisions: [Revision]
    let deploymentOwnershipUnknown: Bool
    private let ownershipsByNamespace: [String: [String: Set<OwnershipRevision>]]

    var id: DesktopResourceReference { owner }

    var compactOwnerNames: [String] {
        let names = ownershipsByNamespace[owner.namespace] ?? [:]
        return Self.compactNames(for: owner.name, among: Set(names.keys))
    }

    private static func compactNames(for name: String, among names: Set<String>) -> [String] {
        let peers = names.subtracting([name])
        let indices = Array(name.indices) + [name.endIndex]
        let offsets = indices.indices.dropLast()
        let separators = "-."
        let startsWord: (Int) -> Bool = { $0 == 0 || separators.contains(name[indices[$0 - 1]]) }
        let starts = offsets.filter(startsWord) + offsets.filter { !startsWord($0) }

        // Try whole-word starts before searching within a word, such as for a numeric suffix.
        return stride(from: min(5, offsets.count), through: 3, by: -1).flatMap { length -> [String] in
            for start in starts where start + length <= offsets.count {
                let end = start + length
                let fragment = name[indices[start]..<indices[end]]
                guard let first = fragment.first, let last = fragment.last,
                      !separators.contains(first), !separators.contains(last) else { continue }
                if start == 0, !peers.contains(where: { $0.hasPrefix(fragment) }) {
                    return [String(fragment) + (end == offsets.count ? "" : "…")]
                }
                if end == offsets.count, !peers.contains(where: { $0.hasSuffix(fragment) }) {
                    return ["…" + fragment]
                }
                if start > 0, end < offsets.count, !peers.contains(where: { $0.contains(fragment) }) {
                    return ["…" + fragment + "…", "…" + fragment]
                }
            }
            return []
        }
    }

    enum OwnershipRevision: Hashable {
        case number(Int), replicaSet(String), none

        var number: Int? {
            if case .number(let number) = self { return number }
            return nil
        }
    }

    static func ownershipRevision(for pod: DesktopResourceRow, workload: DesktopResourceReference?,
                                  replicaSets: [DesktopResourceReference: ReplicaSetInfo]) -> OwnershipRevision {
        guard workload?.kind == .deployments, let replica = pod.controllerOwner,
              replica.kind == .replicasets else { return .none }
        if let info = replicaSets[replica], info.deployment == workload, let number = info.revision {
            return .number(number)
        }
        return .replicaSet(replica.name)
    }

    func compactOwnershipPaths(showsNamespace: Bool, revision: OwnershipRevision) -> (paths: [String], fallback: String) {
        let abbreviatedNames = compactOwnerNames
        let names = [owner.name] + abbreviatedNames
        let fallbackName = Self.fallbackName(owner.name, abbreviated: abbreviatedNames)
        let namespace = owner.namespace
        guard showsNamespace else { return (names, fallbackName) }
        let qualifiedNames = names.map { namespace + "/" + $0 }
        guard namespace.count > 4 else { return (qualifiedNames, namespace + "/" + fallbackName) }

        let ownNames = Set(names + [fallbackName])
        let longNamespaces = ownershipsByNamespace.keys.filter { $0.count > 4 }.sorted()
        var conflicts: [String: Set<String>] = [:]
        for otherNamespace in longNamespaces where otherNamespace != namespace && otherNamespace.first == namespace.first {
            let workloads = ownershipsByNamespace[otherNamespace] ?? [:]
            let peerNames = Set(workloads.keys)
            for (name, revisions) in workloads where revisions.contains(revision) {
                let abbreviated = Self.compactNames(for: name, among: peerNames)
                let matches = ownNames.intersection([name, Self.fallbackName(name, abbreviated: abbreviated)] + abbreviated)
                for match in matches { conflicts[match, default: []].insert(otherNamespace) }
            }
        }
        let fragments = conflicts.isEmpty ? [:] : Self.namespaceFragments(for: namespace, among: longNamespaces)
        func qualified(_ name: String, length: Int) -> String {
            let prefix = String(namespace.prefix(length))
            if conflicts[name]?.contains(where: { $0.hasPrefix(prefix) }) == true {
                return (fragments[length] ?? namespace) + "/" + name
            }
            return prefix + "…/" + name
        }
        let paths = qualifiedNames + [3, 2, 1].flatMap { length in names.map { qualified($0, length: length) } }
        return (paths, qualified(fallbackName, length: 1))
    }

    private static func fallbackName(_ name: String, abbreviated: [String]) -> String {
        abbreviated.last ?? String(name.prefix(3)) + (name.count > 3 ? "…" : "")
    }

    private static func namespaceFragments(for namespace: String, among namespaces: [String]) -> [Int: String] {
        // Prefer characters after the shared prefix, then try other real fragments for uniqueness.
        let sharedLengths = namespaces.indices.map { index in
            let name = namespaces[index]
            let previous = index > 0 ? name.commonPrefix(with: namespaces[index - 1]).count : 0
            let next = index + 1 < namespaces.count ? name.commonPrefix(with: namespaces[index + 1]).count : 0
            return max(previous, next)
        }
        return [1, 2, 3].reduce(into: [:]) { result, length in
            var used: Set<String> = []
            for (name, sharedLength) in zip(namespaces, sharedLengths) {
                let characters = Array(name)
                let last = characters.count - length
                let start = min(sharedLength, last)
                let offsets = Array(start...last) + Array(0..<start)
                for offset in offsets {
                    let fragment = characters[offset..<(offset + length)]
                    guard fragment.first != "-", fragment.last != "-", used.insert(String(fragment)).inserted else { continue }
                    if name == namespace { result[length] = "…" + String(fragment) }
                    break
                }
            }
        }
    }

    struct ReplicaSetInfo: Equatable {
        let deployment: DesktopResourceReference?
        let revision: Int?
        let deploymentOwnershipUnknown: Bool
    }

    struct Members {
        let pods: [DesktopResourceRow]
        let totalCount: Int
        let imageVersions: [ImageVersion]

        init(visible: [DesktopResourceRow], all: [DesktopResourceRow]) {
            pods = visible
            totalCount = all.count
            let imageCounts = all.reduce(into: [PodImageReference?: Int]()) { counts, pod in
                counts[pod.pod?.primaryApplicationContainer?.declaredImage, default: 0] += 1
            }
            imageVersions = ImageVersion.distribution(imageCounts)
        }

        var states: [DesktopPodState: Int] {
            pods.reduce(into: [:]) { $0[DesktopPodState($1), default: 0] += 1 }
        }

        var hasFailure: Bool {
            pods.contains { DesktopPodState($0) == .failure }
        }

        var prioritizedPods: [DesktopResourceRow] {
            pods.filter { DesktopPodState($0) == .failure } + pods.filter { DesktopPodState($0) != .failure }
        }
    }

    struct Revision: Identifiable {
        let id: DesktopResourceReference
        let number: Int?
        let members: Members

        var title: String { number.map { studioText("修订 #\($0.formatted())") } ?? id.name }
        var disclosure: Disclosure { .init(id: id, hasFailure: members.hasFailure) }
    }

    struct Disclosure {
        let id: DesktopResourceReference
        let hasFailure: Bool

        func isExpanded(whenFiltering: Bool, override: Bool?) -> Bool {
            override ?? (whenFiltering || hasFailure)
        }
    }

    var disclosure: Disclosure { .init(id: id, hasFailure: members.hasFailure) }

    func disclosurePath(to pod: DesktopResourceRow.ID) -> [Disclosure]? {
        guard members.pods.contains(where: { $0.id == pod }) else { return nil }
        if let revision = revisions.first(where: { $0.members.pods.contains { $0.id == pod } }) {
            return [disclosure, revision.disclosure]
        }
        return [disclosure]
    }

    var directPods: [DesktopResourceRow] {
        let pods = members.prioritizedPods
        guard !revisions.isEmpty else { return pods }
        return pods.filter { Self.controller(for: $0)?.kind != .replicasets }
    }

    struct ImageVersion {
        let image: PodImageReference?
        let label: String
        let count: Int

        static func distribution(_ counts: [PodImageReference?: Int]) -> [Self] {
            let sameRepository = Set(counts.keys.compactMap { $0?.repository }).count == 1
            let versions: [Self] = counts.map { image, count in
                let label = image.map { sameRepository ? $0.compactVersion : $0.compactName } ?? studioText("镜像未知")
                return .init(image: image, label: label, count: count)
            }
            let repeated = Dictionary(grouping: versions, by: \.label)
            return versions.map { version in
                guard let image = version.image, (repeated[version.label]?.count ?? 0) > 1 else { return version }
                return .init(image: image, label: image.fullName, count: version.count)
            }.sorted { lhs, rhs in
                if lhs.image == nil { return false }
                if rhs.image == nil { return true }
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                let order = lhs.label.localizedStandardCompare(rhs.label)
                return order == .orderedSame ? (lhs.image?.fullName ?? "") < (rhs.image?.fullName ?? "") : order == .orderedDescending
            }
        }
    }

    enum Item: Identifiable {
        case group(DesktopPodGroup), pod(DesktopResourceRow)

        enum ID: Hashable { case group(DesktopResourceReference), pod(DesktopResourceRow.ID) }

        var id: ID {
            switch self {
            case .group(let group): .group(group.id)
            case .pod(let pod): .pod(pod.id)
            }
        }
    }

    enum Category: CaseIterable {
        case deployments, statefulSets, daemonSets, jobs, replicaSets, otherControllers, independent

        init(_ kind: DesktopResourceKind?) {
            switch kind {
            case .deployments: self = .deployments
            case .statefulsets: self = .statefulSets
            case .daemonsets: self = .daemonSets
            case .jobs: self = .jobs
            case .replicasets: self = .replicaSets
            case nil: self = .independent
            default: self = .otherControllers
            }
        }

        var title: String {
            switch self {
            case .deployments: DesktopResourceKind.deployments.title
            case .statefulSets: DesktopResourceKind.statefulsets.title
            case .daemonSets: DesktopResourceKind.daemonsets.title
            case .jobs: DesktopResourceKind.jobs.title
            case .replicaSets: DesktopResourceKind.replicasets.title
            case .otherControllers: studioText("其他控制器")
            case .independent: studioText("独立 Pods")
            }
        }
    }

    struct Section: Identifiable {
        let id: Category
        let items: [Item]
    }

    static func replicaSetInfo(_ replicas: [DesktopResourceRow]) -> [DesktopResourceReference: ReplicaSetInfo] {
        replicas.reduce(into: [:]) { info, replica in
            guard replica.reference.kind == .replicasets, replica.reference.uid?.isEmpty == false else { return }
            let owner = controller(for: replica)
            let deployment = owner?.kind == .deployments ? owner : nil
            info[replica.reference] = .init(deployment: deployment, revision: replica.workloadRevision,
                deploymentOwnershipUnknown: replica.hasUnresolvedController || (replica.deploymentController != nil && deployment == nil))
        }
    }

    private static func controller(for row: DesktopResourceRow) -> DesktopResourceReference? {
        guard let owner = row.controllerOwner, owner.uid?.isEmpty == false, owner.namespace == row.namespace else { return nil }
        return owner
    }

    static func owner(for pod: DesktopResourceRow, replicaSets: [DesktopResourceReference: ReplicaSetInfo]) -> DesktopResourceReference? {
        guard let owner = controller(for: pod) else { return nil }
        return replicaSets[owner]?.deployment ?? owner
    }

    private static func revisions(visible: [DesktopResourceRow], all: [DesktopResourceRow],
                                  replicaSets: [DesktopResourceReference: ReplicaSetInfo]) -> [Revision] {
        let byReplica: (DesktopResourceRow) -> DesktopResourceReference? = { pod in
            guard let replica = controller(for: pod), replica.kind == .replicasets else { return nil }
            return replica
        }
        let allByReplica = Dictionary(grouping: all, by: byReplica)
        guard allByReplica.keys.compactMap({ $0 }).count > 1 else { return [] }
        return Dictionary(grouping: visible, by: byReplica).compactMap { key, pods -> Revision? in
            guard let replica = key, let allPods = allByReplica[replica] else { return nil }
            return .init(id: replica, number: replicaSets[replica]?.revision, members: .init(visible: pods, all: allPods))
        }.sorted {
            if $0.number != $1.number { return ($0.number ?? Int.min) > ($1.number ?? Int.min) }
            return ($0.id.name, $0.id.uid ?? "") < ($1.id.name, $1.id.uid ?? "")
        }
    }

    static func sections(visible: [DesktopResourceRow], all: [DesktopResourceRow],
                         replicaSets: [DesktopResourceReference: ReplicaSetInfo]) -> [Section] {
        let groupOwner: (DesktopResourceRow) -> DesktopResourceReference? = { owner(for: $0, replicaSets: replicaSets) }
        let inventory = Dictionary(grouping: all, by: groupOwner)
        let ownershipsByNamespace = inventory.reduce(into: [String: [String: Set<OwnershipRevision>]]()) { ownerships, entry in
            guard let owner = entry.key else { return }
            let revisions = Set(entry.value.map { ownershipRevision(for: $0, workload: owner, replicaSets: replicaSets) })
            ownerships[owner.namespace, default: [:]][owner.name, default: []].formUnion(revisions)
        }
        let visibleWithOwners = visible.map { ($0, groupOwner($0)) }
        let visibleByOwner = Dictionary(grouping: visibleWithOwners, by: \.1)
        var categories: [Category: [Item]] = [:]
        var visited: Set<DesktopResourceReference> = []
        for (pod, owner) in visibleWithOwners {
            guard let owner else {
                let category: Category = pod.controllerOwner != nil || pod.hasUnresolvedController ? .otherControllers : .independent
                categories[category, default: []].append(.pod(pod))
                continue
            }
            guard visited.insert(owner).inserted, let pods = visibleByOwner[owner]?.map(\.0) else { continue }
            let allPods = inventory[owner] ?? pods
            let revisions = owner.kind == .deployments ? revisions(visible: pods, all: allPods, replicaSets: replicaSets) : []
            let unknown = owner.kind == .replicasets && (replicaSets[owner]?.deploymentOwnershipUnknown ?? true)
            let group = DesktopPodGroup(owner: owner, members: .init(visible: pods, all: allPods), revisions: revisions,
                                        deploymentOwnershipUnknown: unknown,
                                        ownershipsByNamespace: ownershipsByNamespace)
            categories[Category(owner.kind), default: []].append(.group(group))
        }
        return Category.allCases.compactMap { kind in
            categories[kind].map { Section(id: kind, items: $0) }
        }
    }
}
