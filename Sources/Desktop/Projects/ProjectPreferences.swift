import Foundation

/// Local window preferences. No project file, credential or permission to run a tool is persisted.
struct ProjectPreferences {
    private let defaults: UserDefaults
    private let recentKey = "desktop.projects.recent"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    static func canonical(_ root: URL) -> URL {
        ProjectDisk.canonical(root)
    }

    func key(_ root: URL, _ field: String) -> String {
        "desktop.project." + Data(Self.canonical(root).path.utf8).base64EncodedString() + "." + field
    }

    var recent: [URL] {
        (defaults.stringArray(forKey: recentKey) ?? []).map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    func remember(_ root: URL) {
        let path = Self.canonical(root).path
        defaults.set([path] + recent.map(\.path).filter { $0 != path }.prefix(9), forKey: recentKey)
    }

    func clearRecent() { defaults.removeObject(forKey: recentKey) }
    func forget(_ root: URL) { defaults.set(recent.map(\.path).filter { $0 != root.path }, forKey: recentKey) }

    func pane(_ root: URL, field: String, fallback: Bool = true) -> Bool {
        defaults.object(forKey: key(root, field)) as? Bool ?? fallback
    }

    func setPane(_ visible: Bool, _ root: URL, field: String) {
        defaults.set(visible, forKey: key(root, field))
    }

    func width(_ root: URL, field: String, fallback: CGFloat) -> CGFloat {
        let value = defaults.double(forKey: key(root, field))
        guard value.isFinite, value > 0 else { return fallback }
        return field == "sidebar" ? min(320, max(190, value)) : min(480, max(280, value))
    }

    func saveWidths(_ root: URL, sidebar: CGFloat, preview: CGFloat) {
        defaults.set(Double(sidebar), forKey: key(root, "sidebar"))
        defaults.set(Double(preview), forKey: key(root, "preview"))
    }

    func association(_ root: URL) -> DesktopContextKey? {
        guard let data = defaults.data(forKey: key(root, "context")) else { return nil }
        return try? JSONDecoder().decode(DesktopContextKey.self, from: data)
    }

    func associate(_ scope: DesktopContextKey?, with root: URL) {
        defaults.set(scope.flatMap { try? JSONEncoder().encode($0) }, forKey: key(root, "context"))
    }

    func entry(_ root: URL) -> String? { defaults.string(forKey: key(root, "entry")) }
    func setEntry(_ entry: String?, for root: URL) { defaults.set(entry, forKey: key(root, "entry")) }
}
