import Foundation

struct DesktopHelmRelease: Decodable, Identifiable, Sendable {
    struct ID: Hashable { let name: String; let namespace: String }
    let name: String
    let namespace: String
    let chart: String
    let status: String
    var id: ID { .init(name: name, namespace: namespace) }
}

struct DesktopHelmRevision: Decodable, Identifiable, Sendable {
    let revision: Int
    let status: String
    let chart: String
    let app_version: String?
    let description: String?
    let updated: String?
    var id: Int { revision }
}

/// Only compare two documents the user explicitly revealed. Never fetch a revision here.
enum DesktopHelmComparison {
    struct Comparison: Sendable {
        let paths: [String]
        let workloads: [DesktopResourceReference]
    }

    static func paths(previous: String, current: String, tab: DesktopHelmTab) async throws -> [String] {
        try await compare(previous: previous, current: current, tab: tab, releaseNamespace: "").paths
    }

    static func compare(previous: String, current: String, tab: DesktopHelmTab, releaseNamespace: String) async throws -> Comparison {
        guard tab.mayContainSecrets else { throw ConfigurationFailure.invalidYAML }
        async let previousJSON = document(previous, tab: tab)
        async let currentJSON = document(current, tab: tab)
        let changes = try await DesktopSnapshotChange.compare(previousJSON: previousJSON, currentJSON: currentJSON)
        var targets: [DesktopResourceReference] = []
        if tab == .manifest, !releaseNamespace.isEmpty {
            var seen = Set<DesktopResourceReference>()
            for change in changes {
                // Only match identities produced by document(), never a nested field of Values.
                guard let identity = change.path.first else { continue }
                let fields = identity.components(separatedBy: " · ")
                guard fields.count == 4, KubernetesResourceKind.validName(fields[2]) else { continue }
                let namespace = fields[1].isEmpty ? releaseNamespace : fields[1]
                guard KubernetesResourceKind.validNamespace(namespace) else { continue }
                let kind: DesktopResourceKind
                switch (fields[0], fields[3]) {
                case ("Deployment", "apps/v1"): kind = .deployments
                case ("DaemonSet", "apps/v1"): kind = .daemonsets
                case ("StatefulSet", "apps/v1"): kind = .statefulsets
                case ("ReplicaSet", "apps/v1"): kind = .replicasets
                case ("CronJob", "batch/v1"): kind = .cronjobs
                case ("Job", "batch/v1"): kind = .jobs
                case ("Pod", "v1"): kind = .pods
                default: continue
                }
                let target = DesktopResourceReference(kind: kind, name: fields[2], namespace: namespace, uid: nil)
                if seen.insert(target).inserted { targets.append(target) }
            }
        }
        return .init(paths: changes.map(\.pointer), workloads: targets)
    }

    private static func document(_ text: String, tab: DesktopHelmTab) async throws -> Data {
        if tab == .values { return try await ConfigurationYAMLParser.parseEditing(text, resource: false).data }
        var resources: [String: Any] = [:]
        for document in try await ConfigurationYAMLParser.manifests(text) {
            try Task.checkCancellation()
            guard let item = try JSONSerialization.jsonObject(with: document.data) as? [String: Any],
                  let kind = item["kind"] as? String, let api = item["apiVersion"] as? String,
                  let metadata = item["metadata"] as? [String: Any], let name = metadata["name"] as? String
            else { throw ConfigurationFailure.invalidYAML }
            let key = [kind, metadata["namespace"] as? String ?? "", name, api].joined(separator: " · ")
            guard resources.updateValue(item, forKey: key) == nil else { throw ConfigurationFailure.invalidYAML }
        }
        return try JSONSerialization.data(withJSONObject: resources)
    }
}

struct DesktopHelmStatusOutput {
    let status: String
    let revision: String?
    let deployedAt: String?
    let description: String?
    let notes: String?

    init?(_ text: String, release: DesktopHelmRelease) {
        var fields: [String: String] = [:]
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var notes: String?
        for index in lines.indices {
            let parts = lines[index].split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let key = String(parts[0])
            let value = String(parts[1]).trimmed
            if key == "NOTES" {
                let body = ([value] + lines.dropFirst(index + 1).map(String.init)).joined(separator: "\n").trimmed
                if !body.isEmpty { notes = body }
                break
            }
            if ["NAME", "NAMESPACE", "STATUS", "REVISION", "LAST DEPLOYED", "DESCRIPTION"].contains(key) {
                guard fields.updateValue(value, forKey: key) == nil else { return nil }
            }
        }
        guard fields["NAME"] == release.name, fields["NAMESPACE"] == release.namespace,
              let status = fields["STATUS"], !status.isEmpty else { return nil }
        self.status = status
        revision = fields["REVISION"]
        deployedAt = fields["LAST DEPLOYED"]
        description = fields["DESCRIPTION"]
        self.notes = notes
    }
}

enum DesktopHelmTab: String, CaseIterable, Identifiable {
    case status, history, values, manifest
    var id: Self { self }
    var title: String {
        switch self {
        case .status: studioText("状态")
        case .history: studioText("发布历史")
        case .values: "Values"
        case .manifest: studioText("清单")
        }
    }
    var mayContainSecrets: Bool { self == .values || self == .manifest }
}

struct DesktopHelmReader: Equatable, Sendable {
    let executable: String
    let connection: DesktopConnection
    let namespace: DesktopNamespace

    func releases() async throws -> [DesktopHelmRelease] {
        if let names = namespace.configuredNames {
            var rows: [DesktopHelmRelease] = []
            for name in names {
                let reader = Self(executable: executable, connection: connection, namespace: .named(name))
                rows += try await reader.releases()
            }
            return rows
        }
        let limit = 128
        var rows: [DesktopHelmRelease] = []
        var identities: Set<DesktopHelmRelease.ID> = []
        for page in 0..<32 {
            let flags = ["--deployed", "--failed", "--pending", "--superseded", "--uninstalled", "--uninstalling"]
            let data = try await read(["list", "-o", "json", "--max", String(limit), "--offset", String(page * limit)] + flags,
                                      scope: namespace)
            if data.isEmpty { return rows }
            let found = try JSONDecoder().decode([DesktopHelmRelease].self, from: data)
            guard found.allSatisfy(matches) else { throw ResourceMutationFailure.changedScope }
            rows += found.filter { identities.insert($0.id).inserted }
            if found.count < limit { return rows }
        }
        throw DesktopReadError(studioText("Helm 发布过多，请选择具体命名空间。"))
    }

    func history(_ release: DesktopHelmRelease) async throws -> [DesktopHelmRevision] {
        guard matches(release) else { throw ResourceMutationFailure.changedScope }
        let data = try await read(["history", release.name, "-o", "json"], scope: .named(release.namespace))
        return try JSONDecoder().decode([DesktopHelmRevision].self, from: data).sorted { $0.revision > $1.revision }
    }

    func detail(_ release: DesktopHelmRelease, tab: DesktopHelmTab, revision: Int?) async throws -> String {
        guard matches(release), revision.map({ $0 > 0 }) ?? true else { throw ResourceMutationFailure.changedScope }
        let args: [String]
        switch tab {
        case .status: args = ["status", release.name]
        case .values: args = ["get", "values", release.name, "--all", "-o", "yaml"]
        case .manifest: args = ["get", "manifest", release.name]
        case .history: throw ResourceMutationFailure.targetChanged
        }
        let revisionArgs = revision.map { ["--revision", String($0)] } ?? []
        let data = try await read(args + revisionArgs, scope: .named(release.namespace))
        return String(decoding: data, as: UTF8.self)
    }

    private func matches(_ release: DesktopHelmRelease) -> Bool {
        KubernetesResourceKind.validName(release.name) && KubernetesResourceKind.validNamespace(release.namespace)
            && namespace.contains(release.namespace)
    }

    private func read(_ args: [String], scope: DesktopNamespace) async throws -> Data {
        var environment = connection.commandEnvironment
        // Helm-specific overrides can otherwise replace the API server and credentials from the bound kubeconfig.
        for name in ["HELM_KUBEAPISERVER", "HELM_KUBETOKEN", "HELM_KUBEASUSER", "HELM_KUBEASGROUPS",
                     "HELM_KUBECAFILE", "HELM_KUBEINSECURE_SKIP_TLS_VERIFY", "HELM_KUBETLS_SERVER_NAME"] {
            environment[name] = nil
        }
        let command = Command(executable: executable, arguments: args + ["--kube-context", connection.context.name] + scope.listArguments,
                              environment: environment, history: .helm(args, context: connection.context.name,
                                                                      scope: .from(arguments: scope.listArguments)))
        return try await DesktopResourceReader.read(command, timeout: 24, outputLimit: 8 * 1024 * 1024)
    }
}
