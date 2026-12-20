import CryptoKit
import Darwin
import Foundation

struct KubeconfigTrustRequest: Equatable, Identifiable, Sendable {
    let id: String
    let context: String
    let sources: [String]
    let executable: String?
    let usesLocalFiles: Bool
    let overridesTransport: Bool
    let tlsServerName: String?
    let usesAuthProvider: Bool
}

struct KubeconfigScan: Sendable {
    struct SourceDefinitions: Sendable {
        var contexts: Set<Data> = []
        var clusters: Set<Data> = []
        var users: Set<Data> = []
    }

    struct Candidate: Sendable {
        let contents: Data
        let policyTarget: String
        let trust: KubeconfigTrustRequest?
        let preferenceScope: DesktopContextKey
        let sources: Set<String>
        let clusterSource: String
        let userSource: String?
    }

    let config: KubernetesConfig
    let candidates: [String: Candidate]
    let sources: [String]
    let definitionsBySource: [String: SourceDefinitions]

    private enum Failure: Error { case unreadable, invalid, tooLarge }

    static func load(using tools: Toolchain, executable: String) async throws -> Self {
        var entries = Entries()
        let paths = sourcePaths(using: tools)
        for path in paths {
            try Task.checkCancellation()
            let source = URL(fileURLWithPath: path)
            var environment = tools.environment
            environment["KUBECONFIG"] = source.path
            // config view resolves the kubeconfig data model without authenticating to a cluster.
            // Handle the output in memory because it includes fields excluded by ordinary redaction.
            let result = try await CommandRunner.runInMemory(
                Command(executable: executable, arguments: ["config", "view", "--raw", "-o", "json"],
                        environment: environment,
                        history: .init("kubectl config view", category: .environment, source: .backgroundRefresh)),
                outputLimit: 16 * 1024 * 1024
            )
            guard !result.truncated else { throw Failure.tooLarge }
            guard result.succeeded else { throw Failure.unreadable }
            let document = try object(result.stdout)
            try entries.append(document, source: source)
        }
        try Task.checkCancellation()
        return try entries.scan(sources: paths)
    }

    static func sourceIssue(using tools: Toolchain) -> String? {
        let files = FileManager.default
        var foundSource = false
        for path in sourcePaths(using: tools) {
            do {
                _ = try files.attributesOfItem(atPath: path)
                foundSource = true
                if !files.isReadableFile(atPath: path) {
                    return studioText("无法访问 kubeconfig。请重新选择文件或检查文件夹访问权限。")
                }
            } catch let error as NSError where error.domain == NSCocoaErrorDomain {
                switch error.code {
                case NSFileReadNoPermissionError:
                    return studioText("无法访问 kubeconfig。请重新选择文件或检查文件夹访问权限。")
                case NSFileNoSuchFileError, NSFileReadNoSuchFileError:
                    continue
                default:
                    foundSource = true
                }
            } catch {
                foundSource = true
            }
        }
        return foundSource ? nil : studioText("找不到 kubeconfig 文件。")
    }

    private static func sourcePaths(using tools: Toolchain) -> [String] {
        let defaultPath = tools.environment["HOME"].flatMap { $0.isEmpty ? nil : $0 }
            .map { URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent(".kube/config").path }
            ?? EnvironmentFiles.defaultKubeconfig
        return sourcePaths(tools.kubeconfig ?? defaultPath)
    }

    static func sourcePaths(_ kubeconfig: String) -> [String] {
        var seen = Set<String>()
        return kubeconfig.split(separator: ":")
            .map { URL(fileURLWithPath: String($0)).standardizedFileURL.path }
            .filter { seen.insert($0).inserted }
    }

    private typealias JSON = [String: Any]

    private struct Entry {
        let name: String
        let fields: JSON
        let source: String

        func encoded(as key: String) -> JSON { ["name": name, key: fields] }
    }

    private struct Entries {
        private var currentContext: String?
        private var contexts: [Data: Entry] = [:]
        private var clusters: [Data: Entry] = [:]
        private var users: [Data: Entry] = [:]
        private var definitionsBySource: [String: SourceDefinitions] = [:]

        mutating func append(_ document: JSON, source: URL) throws {
            if currentContext == nil, let current = document["current-context"] as? String, !current.isEmpty {
                currentContext = current
            }
            let contextNames = try Self.merge(document["contexts"], key: "context", source: source, into: &contexts)
            let clusterNames = try Self.merge(document["clusters"], key: "cluster", source: source, into: &clusters)
            let userNames = try Self.merge(document["users"], key: "user", source: source, into: &users)
            definitionsBySource[source.path] = .init(contexts: contextNames, clusters: clusterNames, users: userNames)
        }

        private static func merge(_ value: Any?, key: String, source: URL, into entries: inout [Data: Entry]) throws -> Set<Data> {
            guard let value, !(value is NSNull) else { return [] }
            guard let rows = value as? [JSON] else { throw Failure.invalid }
            var names: Set<Data> = []
            for row in rows {
                guard let name = row["name"] as? String, var fields = row[key] as? JSON else { throw Failure.invalid }
                let lookup = Data(name.utf8)
                names.insert(lookup)
                // Kubernetes uses the first file defining a named object, including when fields are missing.
                guard entries[lookup] == nil else { continue }
                if key == "context", fields["user"] == nil {
                    fields["user"] = ""
                } else if key == "cluster" {
                    fields["certificate-authority"] = relativePath(fields["certificate-authority"], source: source)
                } else if key == "user" {
                    for key in ["client-certificate", "client-key", "tokenFile"] {
                        fields[key] = relativePath(fields[key], source: source)
                    }
                    if var exec = fields["exec"] as? JSON, let command = exec["command"] as? String, command.contains("/") {
                        exec["command"] = relativePath(command, source: source)
                        fields["exec"] = exec
                    }
                }
                entries[lookup] = Entry(name: name, fields: fields, source: source.path)
            }
            return names
        }

        func scan(sources: [String]) throws -> KubeconfigScan {
            // Swift string equality canonicalizes Unicode; client-go compares the original bytes.
            // Ambiguous context labels cannot safely be offered as a single selection in the UI.
            guard [contexts, clusters, users].allSatisfy({
                Set($0.values.map(\.name)).count == $0.count
            }) else { throw Failure.invalid }
            var config = try JSONDecoder().decode(KubernetesConfig.self, from: data(Self.document(
                contexts: contexts.values.sorted { $0.name < $1.name },
                clusters: Array(clusters.values), users: Array(users.values), currentContext: currentContext
            )))
            var candidates: [String: Candidate] = [:]
            for context in contexts.values {
                guard let clusterName = context.fields["cluster"] as? String,
                      let userName = context.fields["user"] as? String else { throw Failure.invalid }
                guard let cluster = clusters[Data(clusterName.utf8)],
                      let server = cluster.fields["server"] as? String,
                      Self.validEndpoint(server) else { continue }
                let user = users[Data(userName.utf8)]
                let config = Self.document(contexts: [context], clusters: [cluster],
                                           users: [user].compactMap { $0 }, currentContext: context.name)
                let policyFields: JSON = [
                    "context": context.name, "cluster": clusterName, "user": userName,
                    "transport": cluster.fields.filter { $0.key != "extensions" },
                ]
                let definitionSources: JSON = ["cluster": cluster.source, "user": user?.source ?? ""]
                let preferenceScope = DesktopContextKey(kubeconfig: context.source, context: context.name,
                    cluster: clusterName, user: userName, definitionSources: try digest(definitionSources),
                    preferenceTarget: try digest(["server": server]))
                candidates[context.name] = Candidate(contents: try data(config), policyTarget: try digest(policyFields),
                    trust: try Self.trust(context: context, cluster: cluster, user: user),
                    preferenceScope: preferenceScope,
                    sources: Set([context.source, cluster.source, user?.source].compactMap { $0 }),
                    clusterSource: cluster.source, userSource: user?.source)
            }
            config.preferenceScopes = candidates.mapValues(\.preferenceScope)
            return KubeconfigScan(config: config, candidates: candidates, sources: sources, definitionsBySource: definitionsBySource)
        }

        private static func document(contexts: [Entry], clusters: [Entry], users: [Entry], currentContext: String?) -> JSON {
            [
                "apiVersion": "v1", "kind": "Config", "current-context": currentContext ?? "",
                "contexts": contexts.map { $0.encoded(as: "context") },
                "clusters": clusters.map { $0.encoded(as: "cluster") },
                "users": users.map { $0.encoded(as: "user") },
            ]
        }

        private static func validEndpoint(_ server: String) -> Bool {
            // client-go also accepts a host with no scheme and selects the transport from its configuration.
            let address = server.contains("://") ? server : "http://" + server
            guard let endpoint = URLComponents(string: address), let scheme = endpoint.scheme?.lowercased(),
                  ["https", "http"].contains(scheme), let host = endpoint.host, !host.isEmpty else { return false }
            return true
        }

        private static func trust(context: Entry, cluster: Entry, user: Entry?) throws -> KubeconfigTrustRequest? {
            let plugin = user?.fields["exec"] as? JSON
            let provider = user?.fields["auth-provider"] as? JSON
            let references = (user?.fields ?? [:]).filter { ["client-certificate", "client-key", "tokenFile"].contains($0.key) }
            let transport = cluster.fields
            let usesLocalFiles = !references.isEmpty || transport["certificate-authority"] != nil
            let explicitlyHTTPS = (transport["server"] as? String)?.lowercased().hasPrefix("https://") == true
            let tlsServerName = (transport["tls-server-name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let overridesTransport = transport["insecure-skip-tls-verify"] as? Bool == true || tlsServerName != nil
                || transport["proxy-url"] != nil || !explicitlyHTTPS
            guard plugin != nil || provider != nil || usesLocalFiles || overridesTransport else { return nil }

            let sources = Set([context.source, cluster.source, user?.source].compactMap { $0 }).sorted()
            let providerConfig = (provider?["config"] as? JSON ?? [:]).filter {
                !["access-token", "id-token", "refresh-token", "expiry", "token-expiry"].contains($0.key)
            }
            let definition: JSON = [
                "context": context.name, "sources": sources, "cluster": transport, "references": references,
                "exec": plugin ?? [:], "authProvider": provider?["name"] as? String ?? "",
                "authProviderConfig": providerConfig,
            ]
            // Store a digest of relevant settings, excluding ordinary token and basic-auth rotation.
            return KubeconfigTrustRequest(id: try digest(definition), context: context.name, sources: sources,
                executable: plugin?["command"] as? String ?? providerConfig["cmd-path"] as? String,
                usesLocalFiles: usesLocalFiles,
                overridesTransport: overridesTransport, tlsServerName: tlsServerName, usesAuthProvider: provider != nil)
        }
    }

    private static func relativePath(_ value: Any?, source: URL) -> String? {
        guard let value = value as? String, !value.isEmpty else { return nil }
        return value.hasPrefix("/") ? value : source.deletingLastPathComponent().appendingPathComponent(value).standardizedFileURL.path
    }

    private static func object(_ value: Data) throws -> JSON {
        guard let document = try JSONSerialization.jsonObject(with: value) as? JSON else { throw Failure.invalid }
        return document
    }

    private static func data(_ value: JSON) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func digest(_ value: JSON) throws -> String {
        KubeconfigSnapshotStore.digest(try data(value))
    }
}

/// The private directory retains prior revisions for copied commands and in-flight sessions until app exit.
final class KubeconfigSnapshotStore {
    private static let directoryPrefix = "leodeck-kubeconfig."
    private let root: URL

    init() throws {
        let template = FileManager.default.temporaryDirectory.appendingPathComponent(Self.directoryPrefix + "XXXXXX").path
        var path = Array(template.utf8CString)
        guard let directory = path.withUnsafeMutableBufferPointer({ buffer in
            buffer.baseAddress.flatMap { mkdtemp($0) }.map { String(cString: $0) }
        }) else { throw POSIXError(.EIO) }
        root = URL(fileURLWithPath: directory, isDirectory: true)
    }

    deinit { removeSnapshots() }

    func url(for data: Data, replacingExisting: Bool = false) throws -> URL {
        let url = root.appendingPathComponent(Self.digest(data) + ".json")
        let files = FileManager.default
        if files.fileExists(atPath: url.path) {
            if !replacingExisting || (try? Data(contentsOf: url)) == data { return url }
        }
        let staging = root.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: staging) }
        let descriptor = open(staging.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        if replacingExisting {
            guard rename(staging.path, url.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else {
            try files.moveItem(at: staging, to: url)
        }
        return url
    }

    func removeSnapshots() { try? FileManager.default.removeItem(at: root) }

    static func isManagedPath(_ path: String) -> Bool {
        let folder = URL(fileURLWithPath: path).deletingLastPathComponent().standardizedFileURL
        return folder.lastPathComponent.hasPrefix(directoryPrefix)
            && folder.deletingLastPathComponent().resolvingSymlinksInPath().path
                == FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
