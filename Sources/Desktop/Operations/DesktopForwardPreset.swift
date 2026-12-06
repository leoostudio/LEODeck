import Foundation

struct DesktopForwardPreset: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let scope: DesktopContextKey
    let kind: String
    let resource: String
    let namespace: String
    let title: String
    let local: String
    let remote: String
    let browserScheme: ForwardBrowserScheme?

    init(id: UUID = UUID(), target: MaintenanceTarget, title: String, ports: ForwardPorts) {
        self.id = id
        scope = DesktopContextKey(target.connection)
        kind = target.resource.kind.rawValue
        resource = target.resource.name
        namespace = target.resource.namespace
        self.title = title
        local = ports.local.map(String.init) ?? ""
        remote = ports.remote
        browserScheme = ports.browserScheme
    }

    func matches(_ target: MaintenanceTarget) -> Bool {
        scope == DesktopContextKey(target.connection) && namespace == target.resource.namespace
            && kind == target.resource.kind.rawValue && resource == target.resource.name
    }
}
