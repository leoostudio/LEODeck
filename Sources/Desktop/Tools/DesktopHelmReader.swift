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
    let description: String?
    let updated: String?
    var id: Int { revision }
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
