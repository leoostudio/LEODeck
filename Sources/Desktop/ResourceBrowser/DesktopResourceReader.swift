import Foundation
import Synchronization

enum DesktopResourceReader {
    /// Optional per-operation ceiling, inherited by child reads (including async let).
    /// Reserve at the command boundary so a composite reader cannot silently add requests.
    final class ReadBudget: Sendable {
        let maximum: Int
        static let maximumListSize = 2_048
        static let maximumBytes = 8 * 1024 * 1024
        private let started = Mutex(0)
        init(maximum: Int) { self.maximum = maximum }
        var count: Int { started.withLock { $0 } }

        func charge() throws {
            try started.withLock { count in
                guard count < maximum else { throw DesktopReadError(studioText("读取失败")) }
                count += 1
            }
        }
    }
    @TaskLocal static var readBudget: ReadBudget?

    // Emit only identity, type, metadata and a count. Never emit Secret keys or values in the list.
    private static let secretTemplate = #"""
    {{range .items}}{{.metadata.uid}}{{"\t"}}{{.metadata.namespace}}{{"\t"}}{{.metadata.name}}{{"\t"}}{{.type}}{{"\t"}}{{.metadata.creationTimestamp}}{{"\t"}}{{.metadata.resourceVersion}}{{"\t#keys="}}{{if .data}}{{len .data}}{{else}}0{{end}}{{range $key, $value := .metadata.labels}}{{"\t"}}{{$key}}={{$value}}{{end}}{{"\n"}}{{end}}
    """#

    static func row(_ target: DesktopResourceReference, in connection: DesktopConnection) async throws -> DesktopResourceRow {
        guard KubernetesResourceName.valid(target.name, kind: target.kind),
              target.kind.clusterScoped ? target.namespace.isEmpty : KubernetesResourceKind.validNamespace(target.namespace)
        else { throw ResourceMutationFailure.targetChanged }
        let scope = DesktopNamespace.named(target.namespace)
        let row: DesktopResourceRow?
        if target.kind == .secrets {
            row = try await list(.secrets, in: connection, namespace: scope, fieldSelector: "metadata.name=" + target.name)
                .first { $0.reference.name == target.name }
        } else {
            let data = try await read(connection.command(["get", target.qualifiedName, "-o", "json"],
                namespace: target.kind.clusterScoped ? [] : scope.listArguments))
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            row = object.flatMap { DesktopResourceRow(kind: target.kind, object: $0) }
        }
        guard let row, row.reference.name == target.name, row.namespace == target.namespace,
              target.uid == nil || target.uid == row.reference.uid else { throw ResourceMutationFailure.targetChanged }
        return row
    }

    static func list(_ kind: DesktopResourceKind, in connection: DesktopConnection,
                     namespace: DesktopNamespace, selector: String = "", fieldSelector: String = "") async throws -> [DesktopResourceRow] {
        try await listSnapshot(kind, in: connection, namespace: namespace, selector: selector, fieldSelector: fieldSelector).rows
    }

    static func listSnapshot(_ kind: DesktopResourceKind, in connection: DesktopConnection,
                             namespace: DesktopNamespace, selector: String = "", fieldSelector: String = "") async throws -> DesktopResourceList {
        if case .configured(let names) = namespace, !kind.clusterScoped || kind == .namespaces {
            var rows: [DesktopResourceRow] = []
            for name in names {
                try Task.checkCancellation()
                let fields = kind == .namespaces
                    ? [fieldSelector, "metadata.name=" + name].filter { !$0.isEmpty }.joined(separator: ",")
                    : fieldSelector
                let scope: DesktopNamespace = kind == .namespaces ? .all : .named(name)
                let list = try await DesktopReadError.scoped(to: scope.name) {
                    try await readList(kind, in: connection, namespace: scope, selector: selector, fieldSelector: fields)
                }
                if kind == .namespaces, list.rows.contains(where: { $0.name != name }) {
                    throw DesktopReadError(studioText("资源的命名空间与请求不一致。"))
                }
                rows += list.rows
            }
            return .init(rows: rows, version: nil)
        }
        return try await readList(kind, in: connection, namespace: namespace, selector: selector, fieldSelector: fieldSelector)
    }

    private static func readList(_ kind: DesktopResourceKind, in connection: DesktopConnection,
                                 namespace: DesktopNamespace, selector: String, fieldSelector: String) async throws -> DesktopResourceList {
        let format = kind == .secrets ? "go-template=" + secretTemplate : "json"
        let resource = kind.group == .access && !kind.apiGroup.isEmpty ? kind.rawValue + "." + kind.apiGroup : kind.rawValue
        let arguments = ["get", resource, "-o", format] + (selector.isEmpty ? [] : ["--selector", selector])
            + (fieldSelector.isEmpty ? [] : ["--field-selector", fieldSelector])
        let command = connection.command(arguments, namespace: kind.clusterScoped ? [] : namespace.listArguments,
                                         requestTimeout: "30s")
        let data = try await read(command, timeout: 35, outputLimit: 64 * 1024 * 1024)
        return try await Task.detached(priority: .userInitiated) {
            let list = try DesktopResourceRow.decodeList(data, kind: kind)
            if !kind.clusterScoped, case .named(let expected) = namespace,
               list.rows.contains(where: { $0.namespace != expected }) {
                throw DesktopReadError(studioText("资源的命名空间与请求不一致。"))
            }
            return list
        }.value
    }

    static func text(_ arguments: [String], in connection: DesktopConnection,
                     namespace: [String] = []) async throws -> String {
        String(decoding: try await read(connection.command(arguments, namespace: namespace)), as: UTF8.self).trimmed
    }

    static func podYAML(_ resource: DesktopResourceReference, in connection: DesktopConnection) async throws -> String {
        guard resource.kind == .pods, let uid = resource.uid, !uid.isEmpty,
              KubernetesResourceKind.validName(resource.name), KubernetesResourceKind.validNamespace(resource.namespace)
        else { throw ResourceMutationFailure.targetChanged }
        let namespace = DesktopNamespace.named(resource.namespace).listArguments
        let command = connection.command(["get", resource.qualifiedName, "-o", "json"], namespace: namespace)
        let data = try await read(command)
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["kind"] as? String == "Pod", var metadata = object["metadata"] as? [String: Any],
              metadata["uid"] as? String == uid, metadata["name"] as? String == resource.name,
              metadata["namespace"] as? String == resource.namespace else { throw ResourceMutationFailure.targetChanged }
        metadata.removeValue(forKey: "managedFields")
        object["metadata"] = metadata
        return try await ConfigurationYAMLParser.renderResource(JSONSerialization.data(withJSONObject: object))
    }

    static func secretKeys(for resource: DesktopResourceReference, in connection: DesktopConnection) async throws -> [String] {
        let fields = #"{{range $key, $value := .data}}{{$key}}{{"\n"}}{{end}}"#
        let output = try await secretOutput(for: resource, in: connection, fields: fields)
        return output.filter { !$0.isEmpty }.sorted()
    }

    static func secretValue(for key: String, resource: DesktopResourceReference, in connection: DesktopConnection)
        async throws -> ConfigurationEntry {
        guard key.range(of: #"\A[a-zA-Z0-9._-]+\z"#, options: .regularExpression) != nil else {
            throw ConfigurationFailure.invalidKey
        }
        let fields = #"{{range $key, $value := .data}}{{if eq $key "\#(key)"}}present{{"\n"}}{{$value}}{{end}}{{end}}"#
        let output = try await secretOutput(for: resource, in: connection, fields: fields)
        guard output.count == 2, output[0] == "present" else { throw ConfigurationFailure.read }
        let display = KubernetesConfiguration.displaySecretValue(output[1])
        return ConfigurationEntry(section: .data, format: display.format, key: key, value: display.value)
    }

    private static func secretOutput(for resource: DesktopResourceReference, in connection: DesktopConnection, fields: String)
        async throws -> [String] {
        guard resource.kind == .secrets, let uid = resource.uid, !uid.isEmpty,
              KubernetesResourceKind.validName(resource.name), KubernetesResourceKind.validNamespace(resource.namespace)
        else { throw ConfigurationFailure.environmentChanged }
        let namespace = DesktopNamespace.named(resource.namespace).listArguments
        let identity = #"{{.metadata.name}}{{"\n"}}{{.metadata.namespace}}{{"\n"}}{{.metadata.uid}}{{"\n"}}"#
        let command = connection.command(
            ["get", resource.qualifiedName, "-o", "go-template=" + identity + fields], namespace: namespace)
        // Keep kubectl diagnostics and any response content out of ordinary error displays.
        let result: CommandResult
        do {
            result = try await CommandRunner.runInMemory(command, timeout: 16, outputLimit: 2 * 1024 * 1024)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ConfigurationFailure.read
        }
        try Task.checkCancellation()
        if !result.succeeded || result.truncated {
            if result.errorText.localizedCaseInsensitiveContains("forbidden") { throw ConfigurationFailure.permission }
            throw ConfigurationFailure.read
        }
        let lines = String(decoding: result.stdout, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count >= 4, lines[0] == resource.name, lines[1] == resource.namespace, lines[2] == uid else {
            throw ConfigurationFailure.environmentChanged
        }
        return lines.dropFirst(3).map(String.init)
    }

    static func namespaces(in connection: DesktopConnection) async throws -> [String] {
        let values = try await text(
            ["get", "namespaces", "-o", #"jsonpath={range .items[*]}{.metadata.name}{"\n"}{end}"#], in: connection
        )
        return values.split(whereSeparator: \.isNewline).map(String.init).filter(KubernetesResourceKind.validNamespace)
    }

    static func checkPodAccess(in connection: DesktopConnection, namespace: String) async throws -> CommandHistory.Diagnosis {
        try await podAccessResult(in: connection, namespace: namespace).diagnosis
    }

    static func podAccessResult(in connection: DesktopConnection, namespace: String) async throws
        -> (diagnosis: CommandHistory.Diagnosis, count: Int?) {
        guard KubernetesResourceKind.validNamespace(namespace) else { return (.failed, nil) }
        let command = connection.command(["get", "pods", "-o", "name"], namespace: ["--namespace", namespace],
                                         historySource: .settings)
        let result = try await CommandRunner.runInMemory(command, outputLimit: 64 * 1024)
        if !result.timedOut, !result.succeeded {
            switch DesktopAccessDenial(diagnostic: result.errorText) {
            case .forbidden: return (.permission, nil)
            case .unauthorized: return (.authentication, nil)
            case nil: break
            }
            // AWS CLI can report an expired SSO session before Kubernetes returns an HTTP status.
            if result.errorText.localizedCaseInsensitiveContains("sso session") { return (.authentication, nil) }
        }
        let diagnosis = CommandHistory.Diagnosis(result)
        guard diagnosis == .success else { return (diagnosis, nil) }
        // Only count complete name-format responses. Never retain names for this check.
        let names = String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: \.isNewline)
        return (diagnosis, names.allSatisfy { $0.hasPrefix("pod/") } ? names.count : nil)
    }

    static func events(for resource: DesktopResourceReference, in connection: DesktopConnection)
        async throws -> [DesktopResourceRow] {
        try await eventOutput(for: resource, in: connection).rows
    }

    static func eventOutput(for resource: DesktopResourceReference, in connection: DesktopConnection,
                            crossNamespaceScope: DesktopNamespace = .all)
        async throws -> (rows: [DesktopResourceRow], raw: String) {
        guard let uid = resource.uid, !uid.isEmpty else { return ([], "") }
        let arguments = ["get", "events", "--field-selector", "involvedObject.uid=" + uid, "-o", "json"]
        let namespace = resource.namespace.isEmpty ? crossNamespaceScope : .named(resource.namespace)
        let data: Data
        if let names = namespace.configuredNames {
            var items: [[String: Any]] = []
            for name in names {
                let response = try await DesktopReadError.scoped(to: name) {
                    try await read(connection.command(arguments, namespace: DesktopNamespace.named(name).listArguments))
                }
                guard let object = try JSONSerialization.jsonObject(with: response) as? [String: Any],
                      let events = object["items"] as? [[String: Any]],
                      events.allSatisfy({ ($0["metadata"] as? [String: Any])?["namespace"] as? String == name }) else {
                    throw DesktopReadError(studioText("资源的命名空间与请求不一致。"))
                }
                items += events
            }
            data = try JSONSerialization.data(withJSONObject: ["apiVersion": "v1", "kind": "List", "items": items],
                                              options: [.prettyPrinted, .sortedKeys])
        } else {
            data = try await read(connection.command(arguments, namespace: namespace.listArguments))
        }
        return try await Task.detached {
            let rows = try DesktopResourceRow.decode(data, kind: .events).sorted {
                let left = $0.eventDetail?.lastObserved ?? .distantPast
                let right = $1.eventDetail?.lastObserved ?? .distantPast
                return left == right ? $0.created > $1.created : left > right
            }
            return (rows, String(decoding: data, as: UTF8.self))
        }.value
    }

    static func read(_ command: Command, timeout: TimeInterval = 16, outputLimit: Int = 4 * 1024 * 1024)
        async throws -> Data {
        try Task.checkCancellation()
        try readBudget?.charge()
        let limit = readBudget == nil ? outputLimit : min(outputLimit, ReadBudget.maximumBytes)
        let result = try await CommandRunner.runInMemory(command, timeout: timeout, outputLimit: limit)
        try Task.checkCancellation()
        guard result.succeeded, !result.truncated else { throw DesktopReadError(result: result) }
        // Reject over-limit lists as a whole. A prefix would give misleading counts.
        if readBudget != nil, command.arguments.contains("get"), command.arguments.contains("json"),
           let list = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any],
           let items = list["items"] as? [Any], items.count > ReadBudget.maximumListSize {
            throw DesktopReadError(studioText("集群响应过大"))
        }
        return result.stdout
    }
}
