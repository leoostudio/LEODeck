import Foundation

struct DesktopResourceFinderRequest: Identifiable {
    let id = UUID()
    let connection: DesktopConnection
    let namespace: DesktopNamespace
}

struct DesktopRBACSubjectRequest: Identifiable, Equatable {
    let id = UUID()
    let connection: DesktopConnection
    let namespace: DesktopNamespace
    let selected: DesktopRBACSubject?
    var checkResource: DesktopResourceReference? = nil
}

struct DesktopXRayRequest: Identifiable, Equatable {
    let id = UUID()
    let connection: DesktopConnection
    let namespace: DesktopNamespace
    let root: DesktopResourceReference
}

enum DesktopAuxiliaryPage { case snapshots, helm }

enum DesktopSessionLaunch {
    case forward
    case container(DesktopContainerOperation)

    var title: String {
        switch self {
        case .forward: studioText("新建转发")
        case .container(.shell): studioText("打开 Shell")
        case .container(.attach): DesktopContainerOperation.attach.title
        }
    }

    var kinds: [DesktopResourceKind] {
        switch self {
        case .forward: [.pods, .services, .deployments, .statefulsets, .daemonsets]
        case .container: [.pods]
        }
    }

    func supports(_ row: DesktopResourceRow) -> Bool {
        guard row.reference.uid != nil, kinds.contains(row.reference.kind) else { return false }
        if case .container = self { return row.pod?.containers.isEmpty == false }
        return true
    }
}
