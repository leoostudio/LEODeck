import Foundation

struct MaintenanceTarget: Sendable {
    let connection: DesktopConnection
    let resource: DesktopResourceReference

    var arguments: [String] { resource.kind.clusterScoped ? [] : ["--namespace", resource.namespace] }
    var argument: String { resource.kind.rawValue + "/" + resource.name }
    var scalePath: String {
        "/apis/apps/v1/namespaces/" + resource.namespace + "/" + argument + "/scale"
    }
    var title: String {
        [connection.context.name, resource.namespace, argument].filter { !$0.isEmpty }.joined(separator: " / ")
    }
    var forwardsThroughWorkload: Bool { [.deployments, .statefulsets, .daemonsets].contains(resource.kind) }

    func command(_ values: [String], requestTimeout: String = "12s") -> Command {
        connection.command(values, namespace: arguments, requestTimeout: requestTimeout, historySource: .maintenance)
    }
}

enum MaintenanceAction: CaseIterable, Identifiable, Sendable {
    case restart, scale, rollback, forward
    var id: Self { self }

    init?(_ preset: CommandPreset) {
        guard let action = Self.allCases.first(where: { $0.preset == preset }) else { return nil }
        self = action
    }

    var preset: CommandPreset {
        switch self {
        case .restart: .restart
        case .scale: .scale
        case .rollback: .rollback
        case .forward: .forward
        }
    }

    var title: String { preset.title }

    func supports(_ kind: DesktopResourceKind) -> Bool {
        kind.presetKind.map(preset.resourceKinds.contains) == true
    }
}

enum MaintenanceInput: Sendable {
    case value(String)
    case forward(local: String, remote: String, browserScheme: ForwardBrowserScheme? = nil)
}

struct MaintenanceRequest: Identifiable, Sendable {
    var fromCrashLoop = false
    let id = UUID()
    let action: MaintenanceAction
    let target: MaintenanceTarget
    var input: MaintenanceInput = .value("")
    var workspaceNamespace: DesktopNamespace? = nil
    var replacingFailedForward: ForwardSession.ID? = nil
    var sourcePort: PodResult.DeclaredPort? = nil
}

struct WorkloadRevision: Identifiable, Sendable {
    let id: Int64
    let title: String
    let images: [String]
    let template: Data
    let uid: String?
    let annotations: [String: String]
    var createdAt: Date? = nil
}

struct ForwardPortOption: Hashable, Sendable {
    let number: Int
    let name: String?
    let container: String?
    let targetPort: String?
    let hasConflictingTarget: Bool
    var appProtocol: String? = nil

    var browserScheme: ForwardBrowserScheme? {
        if let appProtocol, !appProtocol.isEmpty {
            return ForwardBrowserScheme(rawValue: appProtocol.lowercased())
        }
        guard let name = name?.lowercased() else { return nil }
        return ForwardBrowserScheme.allCases.first { name == $0.rawValue || name.hasPrefix($0.rawValue + "-") }
    }

    func argument(for kind: DesktopResourceKind) -> String {
        if kind != .pods, let name, Int(name) == nil { return name }
        return String(number)
    }

    func matches(_ input: String) -> Bool {
        if let port = Int(input) { return number == port }
        return name == input
    }
}

struct MaintenancePreview: Sendable {
    let requestID: UUID
    let uid: String
    let version: String
    let replicas: Int?
    let currentRevision: Int64?
    let revisions: [WorkloadRevision]
    let templateMetadata: Data?
    let deploymentAnnotations: [String: String]
    let forwardPorts: [ForwardPortOption]
    let updateStrategy: String?
    let updatePartition: Int?

    var availableForwardPorts: [ForwardPortOption] { forwardPorts.filter { !$0.hasConflictingTarget } }
    var namedPorts: [String] { Set(availableForwardPorts.compactMap(\.name)).sorted() }

    func browserScheme(for remote: String) -> ForwardBrowserScheme? {
        let matchingPorts = availableForwardPorts.filter { $0.matches(remote) }
        guard let scheme = matchingPorts.first?.browserScheme,
              matchingPorts.allSatisfy({ $0.browserScheme == scheme }) else { return nil }
        return scheme
    }
}

enum WorkloadMaintenance {
    struct WriteUnverified: LocalizedError {
        var message: String? = nil
        var errorDescription: String? { message ?? ConfigurationFailure.uncertainWrite.errorDescription }
    }

    private static let deploymentAnnotationsToKeep: Set<String> = [
        "kubectl.kubernetes.io/last-applied-configuration",
        "deployment.kubernetes.io/revision", "deployment.kubernetes.io/revision-history",
        "deployment.kubernetes.io/desired-replicas", "deployment.kubernetes.io/max-replicas",
        "deprecated.deployment.rollback.to"
    ]

    static func prepare(_ request: MaintenanceRequest) async throws -> MaintenancePreview {
        let target = request.target
        guard request.action.supports(target.resource.kind), validIdentity(target.resource) else {
            throw DesktopReadError(studioText("此操作需要一个明确的命名空间和支持的资源类型。"))
        }
        let object = try await readObject(target)
        let metadata = fields(object["metadata"])
        let spec = fields(object["spec"])
        let template = fields(spec["template"])
        let templateMetadata = template["metadata"] as? [String: Any]
        let annotations = metadata["annotations"] as? [String: String] ?? [:]
        guard let uid = metadata["uid"] as? String, !uid.isEmpty,
              let version = metadata["resourceVersion"] as? String, !version.isEmpty else {
            throw DesktopReadError(studioText("资源缺少 UID 或版本，无法确认操作目标。"))
        }
        if request.action == .restart, metadata["deletionTimestamp"] != nil {
            throw DesktopReadError(studioText("工作负载正在删除。"))
        }
        if target.resource.kind == .deployments, request.action == .restart || request.action == .rollback,
           spec["paused"] as? Bool == true {
            throw DesktopReadError(studioText("Deployment 已暂停，请恢复发布后再操作。"))
        }

        var replicas = spec["replicas"] as? Int
        switch request.action {
        case .restart, .rollback:
            try await requireAccess("patch", resource: target.resource.kind.rawValue + ".apps/" + target.resource.name,
                                    target: target)
        case .scale:
            let named = target.resource.kind.rawValue + ".apps/" + target.resource.name
            try await requireAccess("get", resource: named, subresource: "scale", target: target)
            try await requireAccess("update", resource: named, subresource: "scale", target: target)
            let data = try await DesktopResourceReader.read(target.command(["get", "--raw", target.scalePath]))
            let scale = fields(try JSONSerialization.jsonObject(with: data))
            let scaleMetadata = fields(scale["metadata"])
            guard scaleMetadata["uid"] as? String == uid,
                  scaleMetadata["resourceVersion"] as? String == version,
                  let current = fields(scale["spec"])["replicas"] as? Int else {
                throw DesktopReadError(studioText("读取副本数期间资源已变更，请重新读取并核对目标。"))
            }
            replicas = current
        case .forward:
            if target.resource.kind == .pods {
                try await requirePodStreamAccess("portforward", target: target, allowsGet: true)
            } else {
                if target.resource.kind == .services, fields(spec["selector"]).isEmpty {
                    throw DesktopReadError(studioText("此 Service 没有 Pod 选择器，无法转发。请选择一个 Pod。"))
                }
                // kubectl lists matching Pods for indirect targets. Its selected Pod can vary.
                try await requireAccess("list", resource: "pods", target: target)
            }
        }

        let revisions = request.action == .rollback
            ? try await revisionHistory(for: target, uid: uid, selector: labelSelector(spec["selector"])) : []
        let currentRevision: Int64?
        if target.resource.kind == .deployments {
            currentRevision = annotations["deployment.kubernetes.io/revision"].flatMap(Int64.init)
        } else {
            let state = fields(object["status"])
            currentRevision = revisions.first { $0.title == state["updateRevision"] as? String }?.id
        }
        let strategy = fields(spec[target.resource.kind == .deployments ? "strategy" : "updateStrategy"])
        if request.action == .restart, target.resource.kind == .daemonsets {
            replicas = fields(object["status"])["desiredNumberScheduled"] as? Int
        }
        return MaintenancePreview(requestID: request.id, uid: uid, version: version, replicas: replicas,
                                  currentRevision: currentRevision, revisions: revisions,
                                  templateMetadata: try templateMetadata.map { try JSONSerialization.data(withJSONObject: $0) },
                                  deploymentAnnotations: annotations,
                                  forwardPorts: request.action == .forward ? forwardPorts(for: target.resource.kind, spec: spec) : [],
                                  updateStrategy: strategy["type"] as? String,
                                  updatePartition: target.resource.kind == .statefulsets ? fields(strategy["rollingUpdate"])["partition"] as? Int : nil)
    }

    private static func forwardPorts(for kind: DesktopResourceKind, spec: [String: Any]) -> [ForwardPortOption] {
        if kind == .services {
            return serviceForwardPorts(spec)
        }
        let podSpec = kind == .pods ? spec : fields(fields(spec["template"])["spec"])
        return PodResult.declaredPorts(in: podSpec).filter(\.canForward).map { port in
            .init(number: port.number, name: port.name, container: port.container, targetPort: nil, hasConflictingTarget: false)
        }
    }

    private static func serviceForwardPorts(_ spec: [String: Any]) -> [ForwardPortOption] {
        let headless = spec["clusterIP"] as? String == "None"
        let ports = spec["ports"] as? [[String: Any]] ?? []
        var firstTargets: [Int: String] = [:]
        var options: [ForwardPortOption] = []
        for port in ports {
            guard let number = port["port"] as? Int, (1...65535).contains(number) else { continue }
            var target = String(number)
            if !headless {
                if let name = port["targetPort"] as? String, !name.isEmpty {
                    target = name
                } else if let value = port["targetPort"] as? Int, (1...65535).contains(value) {
                    target = String(value)
                }
            }
            // kubectl resolves the first matching Service port number, regardless of its protocol.
            let firstTarget = firstTargets[number] ?? target
            firstTargets[number] = firstTarget
            guard (port["protocol"] as? String ?? "TCP") == "TCP" else { continue }
            let name = port["name"] as? String ?? ""
            options.append(.init(number: number, name: name.isEmpty ? nil : name, container: nil,
                                 targetPort: target, hasConflictingTarget: firstTarget != target,
                                 appProtocol: port["appProtocol"] as? String))
        }
        return options.sorted { $0.number < $1.number }
    }

    static func runningForwardPods(for target: MaintenanceTarget, uid: String) async throws -> [DesktopResourceReference] {
        guard target.forwardsThroughWorkload, validIdentity(target.resource) else { return [] }
        let object = try await readObject(target)
        guard fields(object["metadata"])["uid"] as? String == uid else {
            throw DesktopReadError(studioText("同名资源已经被替换，请重新选择。"))
        }
        let issue = studioText("无法读取工作负载的 Pod 标签选择器。")
        let selector = try labelSelector(fields(object["spec"])["selector"], invalid: issue, empty: issue)
        let rows = try await DesktopResourceReader.list(.pods, in: target.connection,
                                                        namespace: .named(target.resource.namespace),
                                                        selector: selector, fieldSelector: "status.phase=Running")
        return rows.map(\.reference).filter { $0.uid?.isEmpty == false && KubernetesResourceKind.validName($0.name) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func execute(_ request: MaintenanceRequest, preview: MaintenancePreview, value: String) async throws {
        let target = request.target
        guard request.id == preview.requestID, request.action.supports(target.resource.kind), validIdentity(target.resource),
              target.resource.uid == nil || target.resource.uid == preview.uid else {
            throw DesktopReadError(studioText("操作目标已变更。"))
        }
        switch request.action {
        case .scale:
            guard let replicas = Int32(value), replicas >= 0, Int(replicas) != preview.replicas else {
                throw DesktopReadError(studioText("请输入不同的有效副本数。"))
            }
            let scale: [String: Any] = [
                "apiVersion": "autoscaling/v1", "kind": "Scale",
                "metadata": ["name": target.resource.name, "namespace": target.resource.namespace,
                             "uid": preview.uid, "resourceVersion": preview.version],
                "spec": ["replicas": replicas]
            ]
            try await runWrite(target.command(["replace", "--raw", target.scalePath, "-f", "-"]),
                               input: try JSONSerialization.data(withJSONObject: scale))
        case .restart:
            var metadata = try preview.templateMetadata.map {
                fields(try JSONSerialization.jsonObject(with: $0))
            } ?? [:]
            var annotations = metadata["annotations"] as? [String: String] ?? [:]
            annotations["kubectl.kubernetes.io/restartedAt"] = Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(Date())
            metadata["annotations"] = annotations
            try await patch(target, preview: preview,
                            changes: [["op": "add", "path": "/spec/template/metadata", "value": metadata]])
        case .rollback:
            guard let revision = Int64(value), revision != preview.currentRevision,
                  let selected = preview.revisions.first(where: { $0.id == revision }) else {
                throw DesktopReadError(studioText("请选择可回滚的历史 Revision。"))
            }
            let template = try JSONSerialization.jsonObject(with: selected.template)
            var changes = [["op": "replace", "path": "/spec/template", "value": template]]
            // The incident review covers only the Pod template. Keep unrelated Deployment annotations intact.
            if target.resource.kind == .deployments && !request.fromCrashLoop {
                let annotations = preview.deploymentAnnotations.filter { deploymentAnnotationsToKeep.contains($0.key) }
                    .merging(selected.annotations.filter { !deploymentAnnotationsToKeep.contains($0.key) }) { current, _ in current }
                changes.append(["op": "add", "path": "/metadata/annotations", "value": annotations])
            }
            try await patch(target, preview: preview, changes: changes)
        case .forward:
            throw DesktopReadError(studioText("请通过端口转发会话启动连接。"))
        }
    }

    static func verifyIdentity(_ target: MaintenanceTarget, uid: String) async throws {
        let object = try await readObject(target)
        guard fields(object["metadata"])["uid"] as? String == uid else {
            throw DesktopReadError(studioText("同名资源已经被替换，请重新选择。"))
        }
    }

    static func readObject(_ target: MaintenanceTarget) async throws -> [String: Any] {
        let data = try await DesktopResourceReader.read(target.command(["get", target.argument, "-o", "json"]))
        let object = fields(try JSONSerialization.jsonObject(with: data))
        let metadata = fields(object["metadata"])
        guard metadata["name"] as? String == target.resource.name,
              metadata["namespace"] as? String == target.resource.namespace,
              target.resource.uid == nil || metadata["uid"] as? String == target.resource.uid else {
            throw DesktopReadError(studioText("资源身份与所选目标不一致，可能已被替换。"))
        }
        return object
    }

    static func canAccess(_ verb: String, resource: String, subresource: String? = nil,
                          target: MaintenanceTarget) async throws -> Bool {
        let arguments = ["auth", "can-i", verb, resource] + (subresource.map { ["--subresource", $0] } ?? [])
        let result = try await CommandRunner.runInMemory(target.command(arguments), timeout: 16)
        try Task.checkCancellation()
        let answer = String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: \.isWhitespace).first
        guard !result.timedOut, !result.truncated, result.exitedNormally else { throw DesktopReadError(result: result) }
        if result.succeeded, answer == "yes" { return true }
        if answer == "no" { return false }
        throw DesktopReadError(result: result)
    }

    static func requireAccess(_ verb: String, resource: String, subresource: String? = nil,
                                      target: MaintenanceTarget) async throws {
        guard try await canAccess(verb, resource: resource, subresource: subresource, target: target) else {
            let targetName = subresource.map { resource + " · " + $0 } ?? resource
            throw DesktopReadError(studioText("权限不足 · \(verb) \(targetName)"))
        }
    }

    static func requirePodStreamAccess(_ subresource: String, target: MaintenanceTarget, allowsGet: Bool = false) async throws {
        let resource = target.argument
        if try await canAccess("create", resource: resource, subresource: subresource, target: target) { return }
        if allowsGet, try await canAccess("get", resource: resource, subresource: subresource, target: target) { return }
        throw DesktopReadError(studioText("权限不足 · pods/\(subresource)"))
    }

    static func revisionHistory(for target: MaintenanceTarget, uid: String, selector: String) async throws -> [WorkloadRevision] {
        let deployment = target.resource.kind == .deployments
        let kind = deployment ? "replicasets.apps" : "controllerrevisions.apps"
        let data = try await DesktopResourceReader.read(target.command(["get", kind, "--selector", selector, "-o", "json"]),
                                                        outputLimit: 32 * 1024 * 1024)
        let list = fields(try JSONSerialization.jsonObject(with: data))
        guard let items = list["items"] as? [[String: Any]] else { throw DesktopReadError(studioText("无法读取 Revision 列表。")) }
        var revisions: [Int64: WorkloadRevision] = [:]
        for item in items {
            let metadata = fields(item["metadata"])
            let owners = metadata["ownerReferences"] as? [[String: Any]] ?? []
            guard metadata["namespace"] as? String == target.resource.namespace,
                  owners.contains(where: { $0["uid"] as? String == uid && $0["controller"] as? Bool == true }),
                  let name = metadata["name"] as? String else { continue }
            let annotations = metadata["annotations"] as? [String: String] ?? [:]
            let number = deployment ? annotations["deployment.kubernetes.io/revision"].flatMap(Int64.init) : item["revision"] as? Int64
            guard let number, number > 0 else { continue }
            var template = fields(fields(deployment ? item["spec"] : fields(item["data"])["spec"])["template"])
            if deployment {
                var metadata = fields(template["metadata"])
                var labels = metadata["labels"] as? [String: String] ?? [:]
                labels.removeValue(forKey: "pod-template-hash")
                metadata["labels"] = labels
                template["metadata"] = metadata
            } else if template.removeValue(forKey: "$patch") as? String != "replace" {
                continue
            }
            let containers = fields(template["spec"])["containers"] as? [[String: Any]] ?? []
            guard !containers.isEmpty else { continue }
            let revision = WorkloadRevision(id: number, title: name, images: containers.compactMap { $0["image"] as? String },
                                            template: try JSONSerialization.data(withJSONObject: template, options: [.sortedKeys]),
                                            uid: metadata["uid"] as? String, annotations: annotations,
                                            createdAt: DesktopCronJobTiming.timestamp(metadata["creationTimestamp"] as? String))
            if let existing = revisions[number], existing.template != revision.template {
                throw DesktopReadError(studioText("Revision \(number) 对应多个不同的模板，无法确认回滚目标。"))
            }
            revisions[number] = revision
        }
        return revisions.values.sorted { $0.id > $1.id }
    }

    static func labelSelector(_ object: Any?,
                                      invalid: String = studioText("无法核对历史版本的标签选择器。"),
                                      empty: String = studioText("资源缺少标签选择器，无法核对历史版本。")) throws -> String {
        let selector = fields(object)
        let labels = selector["matchLabels"] as? [String: String] ?? [:]
        var values = labels.keys.sorted().map { "\($0)=\(labels[$0] ?? "")" }
        for expression in selector["matchExpressions"] as? [[String: Any]] ?? [] {
            guard let key = expression["key"] as? String, let operation = expression["operator"] as? String else {
                throw DesktopReadError(invalid)
            }
            let operands = expression["values"] as? [String] ?? []
            switch operation {
            case "In", "NotIn":
                values.append("\(key) \(operation.lowercased()) (\(operands.joined(separator: ",")))")
            case "Exists": values.append(key)
            case "DoesNotExist": values.append("!" + key)
            default: throw DesktopReadError(invalid)
            }
        }
        guard !values.isEmpty else { throw DesktopReadError(empty) }
        return values.joined(separator: ",")
    }

    private static func patch(_ target: MaintenanceTarget, preview: MaintenancePreview,
                              changes: [[String: Any]]) async throws {
        let preconditions = [
            ["op": "test", "path": "/metadata/uid", "value": preview.uid],
            ["op": "test", "path": "/metadata/resourceVersion", "value": preview.version]
        ]
        // kubectl parses a JSON Patch array through its YAML decoder, which rejects escaped slashes.
        let data = try JSONSerialization.data(withJSONObject: preconditions + changes, options: .withoutEscapingSlashes)
        try await runWrite(target.command(["patch", target.argument, "--type=json", "--patch-file=/dev/stdin"]), input: data)
    }

    // An explicit API rejection can itself quote a disconnected admission webhook.
    static func lostWriteReply(_ message: String) -> Bool {
        if message.isEmpty || message.contains("error from server (timeout)") ||
            message.contains("error from server (servertimeout)") { return true }
        guard !message.contains("error from server ("), DesktopAccessDenial(diagnostic: message) == nil else { return false }
        return message == "eof" || message.hasSuffix(": eof") ||
            ["timed out", "timeout", "deadline exceeded", "unexpected eof", "connection reset", "connection lost", "broken pipe", "transport is closing",
             "stream error:"].contains(where: message.contains)
    }

    @discardableResult
    static func runWrite(_ command: Command, input: Data, dryRun: Bool = false) async throws -> Data {
        try Task.checkCancellation()
        let result: CommandResult
        do {
            result = try await CommandRunner.runInMemory(command, input: input, timeout: 20)
        } catch {
            // Cancellation or failed capture can occur after the server accepted the request.
            guard !dryRun, error is CancellationError || (error as? CocoaError)?.code == .fileReadUnknown else { throw error }
            throw WriteUnverified()
        }
        guard !result.timedOut, !result.truncated, result.exitedNormally else {
            if dryRun { throw DesktopReadError(result: result) }
            if result.timedOut { throw WriteUnverified(message: studioText("提交超时，结果待确认。请刷新资源检查实际状态。")) }
            throw WriteUnverified()
        }
        guard result.succeeded else {
            let message = result.errorText.lowercased()
            if !dryRun, lostWriteReply(message) { throw WriteUnverified() }
            if ["conflict", "object has been modified", "test failed", "test operation", "testing value", "precondition",
                "expected resource version", "expected replicas"]
                .contains(where: message.contains) {
                throw DesktopReadError(studioText("资源在确认后已变更。请重新读取并核对目标。"))
            }
            throw DesktopReadError(result: result)
        }
        return result.stdout
    }

    private static func fields(_ object: Any?) -> [String: Any] { object as? [String: Any] ?? [:] }

    private static func validIdentity(_ resource: DesktopResourceReference) -> Bool {
        resource.namespace.count <= 63 && KubernetesResourceKind.validName(resource.name)
            && resource.namespace.range(of: #"\A[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\z"#,
                                        options: .regularExpression) != nil
    }
}
