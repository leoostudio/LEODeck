import Foundation

struct DesktopAPIResource: Decodable, Hashable, Sendable {
    let name: String
    let singularName: String
    let kind: String
    let group: String
    let version: String
    let namespaced: Bool
    let shortNames: [String]

    var groupVersion: String { group.isEmpty ? version : group + "/" + version }
    var argument: String { group.isEmpty ? name : [name, version, group].joined(separator: ".") }

    private enum CodingKeys: String, CodingKey {
        case name, singularName, kind, group, version, namespaced, shortNames
    }

    init(name: String, singularName: String = "", kind: String, group: String, version: String,
         namespaced: Bool, shortNames: [String] = []) {
        self.name = name
        self.singularName = singularName
        self.kind = kind
        self.group = group
        self.version = version
        self.namespaced = namespaced
        self.shortNames = shortNames
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(name: try fields.decode(String.self, forKey: .name),
                  singularName: try fields.decodeIfPresent(String.self, forKey: .singularName) ?? "",
                  kind: try fields.decode(String.self, forKey: .kind),
                  group: try fields.decodeIfPresent(String.self, forKey: .group) ?? "",
                  version: try fields.decode(String.self, forKey: .version),
                  namespaced: try fields.decode(Bool.self, forKey: .namespaced),
                  shortNames: try fields.decodeIfPresent([String].self, forKey: .shortNames) ?? [])
    }

    private var isValid: Bool {
        KubernetesResourceKind.validName(name) && KubernetesResourceKind.validName(version)
            && (group.isEmpty || KubernetesResourceKind.validName(group))
    }

    struct Catalog: Sendable {
        let resources: [DesktopAPIResource]
        let warning: String?
    }

    static func discover(in connection: DesktopConnection, includingBuiltIn: Bool = false) async throws -> Catalog {
        struct JSONList: Decodable {
            let kind: String
            let resources: [DesktopAPIResource]?
        }
        let command = ["api-resources", "--verbs=list"]
        var result = try await CommandRunner.runInMemory(connection.command(command + ["-o", "json"]))
        try Task.checkCancellation()
        let resources: [DesktopAPIResource]
        if let list = try? JSONDecoder().decode(JSONList.self, from: result.stdout), list.kind == "APIResourceList" {
            resources = list.resources ?? []
        } else if result.errorText.localizedCaseInsensitiveContains("output format") || result.succeeded {
            result = try await CommandRunner.runInMemory(connection.command(command + ["--no-headers"]))
            try Task.checkCancellation()
            resources = parseTable(String(decoding: result.stdout, as: UTF8.self))
            if result.succeeded, !result.stdout.isEmpty, resources.isEmpty {
                throw DesktopReadError(studioText("无法识别 API 资源目录。"))
            }
        } else {
            throw DesktopReadError(result: result)
        }
        guard !result.truncated, result.succeeded || !resources.isEmpty else { throw DesktopReadError(result: result) }
        let visible = resources.filter { api in
            api.isValid && (includingBuiltIn || !DesktopResourceKind.allCases.contains {
                $0.rawValue == api.name && $0.apiGroup == api.group
            })
        }
        var keys: Set<String> = []
        return Catalog(resources: visible.filter {
            keys.insert(includingBuiltIn ? $0.groupVersion + "/" + $0.name : $0.argument).inserted
        }.sorted {
            ($0.kind.lowercased(), $0.group, $0.version) < ($1.kind.lowercased(), $1.group, $1.version)
        }, warning: result.succeeded ? nil : DesktopReadError(result: result).localizedDescription)
    }

    static func parseTable(_ text: String) -> [DesktopAPIResource] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let columns = line.split(whereSeparator: \.isWhitespace)
            guard columns.count == 4 || columns.count == 5, let namespaced = Bool(String(columns[columns.count - 2])) else { return nil }
            let api = columns[columns.count - 3].split(separator: "/", omittingEmptySubsequences: false)
            guard api.count <= 2, let version = api.last else { return nil }
            return DesktopAPIResource(name: String(columns[0]), kind: String(columns[columns.count - 1]),
                                      group: api.count == 2 ? String(api[0]) : "", version: String(version),
                                      namespaced: namespaced,
                                      shortNames: columns.count == 5 ? columns[1].split(separator: ",").map(String.init) : [])
        }
    }
}
