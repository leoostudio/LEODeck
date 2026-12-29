import Foundation

struct CommandField: Identifiable, Sendable {
    let name: String
    let value: String
    var id: String { name }
}

struct CommandRow: Identifiable, Sendable {
    let id: String
    var name: String
    var detail: String
    var status: String
    var warning = false
    var labels: [String: String] = [:]
    var pod: PodResult?
    var time: Date?
    var reportedStatus: StudioStatus?

    var presentationStatus: StudioStatus { pod?.presentationStatus ?? reportedStatus ?? .resource(status, warning: warning) }

    func matches(_ filter: String) -> Bool {
        filter.isEmpty || [name, detail, status].contains(where: { $0.localizedStandardContains(filter) })
            || labels.contains { "\($0.key)=\($0.value)".localizedStandardContains(filter) }
    }
}

struct PodResult: Sendable {
    struct DeclaredPort: Hashable, Identifiable, Sendable {
        let number: Int
        let name: String?
        let transport: String
        let container: String
        let canForward: Bool

        var id: Self { self }
    }

    struct Condition: Identifiable, Sendable {
        let type: String
        let status: String
        let reason: String?
        let message: String?

        var id: String { type }
    }

    let name: String
    let uid: String?
    let restartCount: Int
    let ready: String
    let reason: String
    let fields: [CommandField]
    let containers: [Container]
    var defaultContainer: String? = nil
    var health: PodHealth? = nil
    var phase: String? = nil
    var schedulingBlocked = false
    var addresses: [String] = []
    var conditions: [Condition] = []
    var controllerDisplayName: String? = nil
    var declaredPorts: [DeclaredPort] = []

    var presentationStatus: StudioStatus { health?.status ?? .resource(reason, warning: false) }

    var applicationContainers: [Container] {
        containers.filter { $0.health?.participatesInReadiness == true && $0.health?.isInitialization == false }
    }

    var primaryApplicationContainer: Container? {
        let applications = applicationContainers
        return applications.first { $0.name == defaultContainer } ?? applications.first
    }

    static func declaredPorts(in spec: [String: Any]) -> [DeclaredPort] {
        let keys = ["containers", "initContainers", "ephemeralContainers"]
        let declarations = keys.flatMap { key in
            (spec[key] as? [[String: Any]] ?? []).flatMap { definition -> [DeclaredPort] in
                guard let container = definition["name"] as? String, !container.isEmpty else { return [] }
                let eligible = key == "containers" || (key == "initContainers" && definition["restartPolicy"] as? String == "Always")
                return (definition["ports"] as? [[String: Any]] ?? []).compactMap { port in
                    guard let number = port["containerPort"] as? Int, (1...65535).contains(number) else { return nil }
                    let name = port["name"] as? String ?? ""
                    let transport = port["protocol"] as? String ?? "TCP"
                    return .init(number: number, name: name.isEmpty ? nil : name, transport: transport,
                                 container: container, canForward: eligible && transport == "TCP")
                }
            }
        }
        return Set(declarations).sorted {
            ($0.number, $0.transport, $0.container, $0.name ?? "") < ($1.number, $1.transport, $1.container, $1.name ?? "")
        }
    }

    struct Container: Identifiable, Sendable {
        let name: String
        let role: String
        let image: String
        let state: String
        let restarts: Int
        var observedRestarts = false
        var termination: String? = nil
        var terminationReason: String? = nil
        var terminationExitCode: Int? = nil
        var terminatedAt: String? = nil
        var isRunning = false
        var stdin = false
        var tty = false
        var health: PodContainerStatus? = nil
        var imageID: String? = nil
        var containerID: String? = nil
        var startedAt: String? = nil
        var terminatedContainerID: String? = nil
        var id: String { name }
        var declaredImage: PodImageReference? { .init(image) }
        var presentationStatus: StudioStatus { health?.presentationStatus ?? .resource(state, warning: false) }
    }
}

struct PodImageReference: Hashable, Sendable {
    let fullName: String
    let repository: String
    let tag: String?
    let digest: String?

    init?(_ value: String) {
        let value = value.trimmed
        guard !value.isEmpty, value != "–", value != "—" else { return nil }
        let parts = value.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        guard let taggedName = parts.first, let imageName = taggedName.split(separator: "/").last else { return nil }
        fullName = value
        if let separator = imageName.lastIndex(of: ":") {
            let version = imageName[imageName.index(after: separator)...]
            repository = String(taggedName[..<separator])
            tag = version.isEmpty ? nil : String(version)
        } else {
            repository = String(taggedName)
            tag = nil
        }
        digest = parts.count == 2 && !parts[1].isEmpty ? String(parts[1]) : nil
    }

    var compactName: String {
        let name = repository.split(separator: "/").last.map(String.init) ?? repository
        return name + (tag.map { ":" + $0 } ?? "") + (shortDigest.map { "@" + $0 } ?? "")
    }

    var compactVersion: String {
        if let shortDigest { return tag.map { $0 + "@" + shortDigest } ?? shortDigest }
        return tag ?? studioText("未指定镜像标签")
    }

    private var shortDigest: String? {
        guard let digest, let separator = digest.firstIndex(of: ":") else { return digest }
        let hash = digest[digest.index(after: separator)...]
        return hash.count > 10 ? String(digest[...separator]) + hash.prefix(10) + "…" : digest
    }
}

enum RenderedCommandResult: Sendable {
    case rows([CommandRow])
    case fields([CommandField])
    case text

    init(_ query: Query?, preset: CommandPreset? = nil, result: CommandResult) {
        guard result.succeeded, !result.truncated else { self = .text; return }
        guard let query else {
            self = Self.preset(preset, stdout: String(decoding: result.stdout, as: UTF8.self))
            return
        }
        if query == .podMetrics || query == .nodeMetrics {
            self = Self.metrics(result.stdout)
            return
        }
        guard let json = try? JSONSerialization.jsonObject(with: result.stdout) as? [String: Any] else {
            self = .text
            return
        }
        if query == .identity {
            let fields = ["Account", "Arn", "UserId"].compactMap { key in
                (json[key] as? String).map { CommandField(name: key, value: $0) }
            }
            self = fields.isEmpty ? .text : .fields(fields)
        } else if let items = json["items"] as? [[String: Any]] {
            let rows = items.compactMap { Self.row(for: query, object: $0) }
            guard rows.count == items.count else { self = .text; return }
            self = .rows(rows)
        } else {
            self = .text
        }
    }

    private static func preset(_ preset: CommandPreset?, stdout: String) -> Self {
        switch preset {
        case .describePod:
            let recognized = ["Name", "Namespace", "Node", "Start Time", "Status", "IP", "Controlled By"]
            let fields = stdout.split(whereSeparator: \.isNewline).compactMap { line -> CommandField? in
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2, recognized.contains(String(parts[0])) else { return nil }
                return CommandField(name: String(parts[0]), value: String(parts[1]).trimmed)
            }
            return fields.isEmpty ? .text : .fields(fields)
        case .rolloutStatus:
            return stdout.trimmed.isEmpty ? .text : .fields([CommandField(name: studioText("发布状态"), value: stdout.trimmed)])
        case .rolloutHistory:
            return rolloutRevisions(stdout).map(Self.fields) ?? .text
        default: return .text
        }
    }

    static func rolloutRevisions(_ stdout: String) -> [CommandField]? {
        let lines = stdout.split(whereSeparator: \.isNewline)
        guard let header = lines.firstIndex(where: { $0.split(whereSeparator: \.isWhitespace).first == "REVISION" }) else { return nil }
        let revisions = lines.dropFirst(header + 1)
        let fields = revisions.compactMap { line -> (Int, CommandField)? in
            let values = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard let revision = values.first, let number = Int(revision) else { return nil }
            return (number, CommandField(name: "Revision \(revision)", value: values.count == 2 ? String(values[1]) : "–"))
        }
        guard !fields.isEmpty, fields.count == revisions.count, Set(fields.map(\.0)).count == fields.count else { return nil }
        return fields.sorted { $0.0 > $1.0 }.map(\.1)
    }

    private static func metrics(_ data: Data) -> Self {
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        // The first line is the header. Nodes also include utilization percentages.
        guard let header = lines.first, header.hasPrefix("NAME"), header.contains("CPU"), header.contains("MEMORY") else {
            return .text
        }
        let columns = header.split(whereSeparator: \.isWhitespace)
        guard columns.count == 3 || columns.count == 5 else { return .text }
        let rows = lines.dropFirst().compactMap { line -> CommandRow? in
            let values = line.split(whereSeparator: \.isWhitespace)
            guard values.count == columns.count else { return nil }
            let name = String(values[0])
            let cpu = values.count == 5 ? "\(values[1]) (\(values[2]))" : String(values[1])
            let memory = values.count == 5 ? "\(values[3]) (\(values[4]))" : String(values[2])
            return CommandRow(id: name, name: name, detail: studioText("CPU \(cpu)  ·  内存 \(memory)"), status: "")
        }
        return rows.count == lines.count - 1 ? .rows(rows) : .text
    }

    static func row(for query: Query, object: [String: Any]) -> CommandRow? {
        let metadata = dictionary(object["metadata"])
        guard let name = metadata["name"] as? String else { return nil }
        let spec = dictionary(object["spec"])
        let status = dictionary(object["status"])
        let uid = metadata["uid"] as? String
        let labels = metadata["labels"] as? [String: String] ?? [:]
        let id = uid ?? name
        var row = CommandRow(id: id, name: name, detail: "", status: "", labels: labels)
        switch query {
        case .pods:
            let pod = makePod(name: name, uid: uid, metadata: metadata, spec: spec, status: status, labels: labels)
            let phase = status["phase"] as? String
            row.status = pod.reason
            row.detail = studioText("就绪 \(pod.ready)    重启 \(pod.restartCount)")
            row.warning = pod.presentationStatus.needsAttention || phase == nil || phase == "Unknown"
            row.pod = pod
        case .deployments:
            let desired = spec["replicas"] as? Int ?? 1
            let ready = status["readyReplicas"] as? Int ?? 0
            let updated = status["updatedReplicas"] as? Int ?? 0
            let available = status["availableReplicas"] as? Int ?? 0
            let generation = metadata["generation"] as? Int ?? 0
            let observed = status["observedGeneration"] as? Int ?? 0
            row.warning = observed < generation || available < desired || updated != desired
            row.status = row.warning ? studioText("未就绪") : studioText("就绪")
            let conditions = objects(status["conditions"])
            if observed >= generation, let failure = conditions.first(where: {
                ($0["type"] as? String == "Progressing" && $0["status"] as? String == "False" && $0["reason"] as? String == "ProgressDeadlineExceeded")
                    || ($0["type"] as? String == "ReplicaFailure" && $0["status"] as? String == "True")
            }) {
                row.status = failure["reason"] as? String ?? "Failed"
                row.warning = true
                row.reportedStatus = .init(title: row.status, severity: .failure)
            }
            row.detail = studioText("就绪 \(ready)/\(desired)    已更新 \(updated)    可用 \(available)")
        case .services:
            row.status = spec["type"] as? String ?? ""
            let ports = objects(spec["ports"]).compactMap { port -> String? in
                guard let number = port["port"] as? Int else { return nil }
                return "\(number)/\(port["protocol"] as? String ?? "TCP")"
            }
            row.detail = ([spec["clusterIP"] as? String ?? ""] + ports).filter { !$0.isEmpty }.joined(separator: "  ·  ")
        case .events, .warnings:
            let reference = dictionary(object["involvedObject"] ?? object["regarding"])
            let target = [reference["kind"] as? String, reference["name"] as? String].compactMap { $0 }.joined(separator: "/")
            let reason = object["reason"] as? String ?? name
            let message = object["message"] as? String ?? object["note"] as? String ?? ""
            let timestamp = dictionary(object["series"])["lastObservedTime"] as? String
                ?? object["lastTimestamp"] as? String ?? object["deprecatedLastTimestamp"] as? String
                ?? object["eventTime"] as? String ?? metadata["creationTimestamp"] as? String
            if let timestamp {
                row.time = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(timestamp))
                    ?? (try? Date.ISO8601FormatStyle().parse(timestamp))
            }
            row.name = reason
            row.detail = [target, message].filter { !$0.isEmpty }.joined(separator: "  ·  ")
            row.status = object["type"] as? String ?? ""
            row.warning = row.status == "Warning"
            row.reportedStatus = .event(row.status)
        case .nodes:
            let conditions = objects(status["conditions"])
            let ready = conditions.contains { $0["type"] as? String == "Ready" && $0["status"] as? String == "True" }
            let cordoned = spec["unschedulable"] as? Bool == true
            row.warning = !ready || cordoned
            row.status = !ready ? "NotReady" : cordoned ? "SchedulingDisabled" : "Ready"
            row.detail = dictionary(status["nodeInfo"])["kubeletVersion"] as? String ?? ""
        case .claims:
            row.status = status["phase"] as? String ?? ""
            row.warning = row.status != "Bound"
            row.detail = [dictionary(status["capacity"])["storage"] as? String, spec["storageClassName"] as? String]
                .compactMap { $0 }.joined(separator: "  ·  ")
        case .ingress:
            row.status = spec["ingressClassName"] as? String ?? ""
            row.detail = objects(spec["rules"]).compactMap { $0["host"] as? String }.joined(separator: "  ·  ")
        case .autoscalers:
            let current = status["currentReplicas"] as? Int ?? 0
            let desired = status["desiredReplicas"] as? Int ?? 0
            let target = dictionary(spec["scaleTargetRef"])
            row.detail = [target["name"] as? String, studioText("当前 \(current)    目标 \(desired)")].compactMap { $0 }.joined(separator: "  ·  ")
        default: return nil
        }
        return row
    }

    private static func makePod(name: String, uid: String?, metadata: [String: Any], spec: [String: Any],
                                status: [String: Any], labels: [String: String]) -> PodResult {
        let groups = [("containers", "containerStatuses", studioText("应用容器")),
                      ("initContainers", "initContainerStatuses", studioText("初始化")),
                      ("ephemeralContainers", "ephemeralContainerStatuses", studioText("临时"))]
        var containers: [PodResult.Container] = []
        var appCount = 0
        var ready = 0
        var restartCount = 0
        var observedApplicationReadiness = 0
        for (specKey, statusKey, role) in groups {
            let definitions = objects(spec[specKey])
            let states = objects(status[statusKey])
            let application = specKey == "containers"
            for definition in definitions {
                guard let container = definition["name"] as? String else { continue }
                let entry = states.first { $0["name"] as? String == container } ?? [:]
                let state = dictionary(entry["state"])
                let restarts = entry["restartCount"] as? Int ?? 0
                restartCount += restarts
                let isReady = entry["ready"] as? Bool
                if application {
                    appCount += 1
                    if let isReady {
                        observedApplicationReadiness += 1
                        if isReady { ready += 1 }
                    }
                }
                let currentState: String?
                let reason: String?
                let exitCode: Int?
                if let waiting = state["waiting"] as? [String: Any] {
                    currentState = "Waiting"
                    reason = waiting["reason"] as? String
                    exitCode = nil
                } else if let exited = state["terminated"] as? [String: Any] {
                    currentState = "Terminated"
                    reason = exited["reason"] as? String
                    exitCode = exited["exitCode"] as? Int
                } else if state["running"] != nil {
                    currentState = "Running"
                    reason = nil
                    exitCode = nil
                } else {
                    currentState = entry.isEmpty ? nil : "Waiting"
                    reason = nil
                    exitCode = nil
                }
                let health = PodContainerStatus(name: container, state: currentState, reason: reason, exitCode: exitCode, ready: isReady,
                                                participatesInReadiness: specKey != "ephemeralContainers",
                                                isInitialization: specKey == "initContainers")
                let last = dictionary(entry["lastState"])
                let exited = (state["terminated"] ?? last["terminated"]) as? [String: Any]
                let termination = exited.map { value in
                    [value["reason"] as? String, (value["exitCode"] as? Int).map { studioText("退出码 \($0)") },
                     value["finishedAt"] as? String, value["message"] as? String]
                        .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                }
                let imageID = (entry["imageID"] as? String).flatMap { $0.trimmed.isEmpty ? nil : $0 }
                containers.append(.init(name: container, role: role, image: definition["image"] as? String ?? "–",
                                        state: health.presentationStatus.title, restarts: restarts,
                                        observedRestarts: entry["restartCount"] as? Int != nil, termination: termination,
                                        terminationReason: exited?["reason"] as? String, terminationExitCode: exited?["exitCode"] as? Int,
                                        terminatedAt: exited?["finishedAt"] as? String,
                                        isRunning: state["running"] != nil, stdin: definition["stdin"] as? Bool == true,
                                        tty: definition["tty"] as? Bool == true, health: health, imageID: imageID,
                                        containerID: entry["containerID"] as? String,
                                        startedAt: dictionary(state["running"])["startedAt"] as? String,
                                        terminatedContainerID: exited?["containerID"] as? String))
            }
        }
        let phase = status["phase"] as? String ?? "Unknown"
        let deleting = metadata["deletionTimestamp"] != nil && phase != "Failed" && phase != "Succeeded"
        let owner = objects(metadata["ownerReferences"]).first { $0["controller"] as? Bool == true }
        let controller = [owner?["kind"] as? String, owner?["name"] as? String].compactMap { $0 }.joined(separator: "/")
        let conditions = objects(status["conditions"])
        let schedulingBlocked = conditions.contains {
            $0["type"] as? String == "PodScheduled" && $0["status"] as? String == "False"
                && $0["reason"] as? String == "Unschedulable"
        }
        let health = PodHealth(phase: deleting ? "Terminating" : phase, reason: status["reason"] as? String,
                               readyCondition: conditions.first { $0["type"] as? String == "Ready" }?["status"] as? String,
                               applicationReady: observedApplicationReadiness == appCount && appCount > 0 ? ready == appCount : nil,
                               containers: containers.compactMap(\.health))
        let podConditions = conditions.compactMap { condition -> PodResult.Condition? in
            guard let type = condition["type"] as? String, let value = condition["status"] as? String else { return nil }
            return .init(type: type, status: value, reason: condition["reason"] as? String, message: condition["message"] as? String)
        }
        let conditionValues = podConditions.map {
            [$0.type + " " + $0.status, $0.reason].compactMap { $0 }.joined(separator: " · ")
        }
        var addresses = [status["podIP"] as? String].compactMap { $0 }.filter { !$0.isEmpty }
        for address in objects(status["podIPs"]).compactMap({ $0["ip"] as? String }) where !address.isEmpty && !addresses.contains(address) {
            addresses.append(address)
        }
        let fields = [
            CommandField(name: studioText("节点"), value: spec["nodeName"] as? String ?? ""),
            CommandField(name: "Pod IP", value: status["podIP"] as? String ?? ""),
            CommandField(name: studioText("控制器"), value: controller),
            CommandField(name: studioText("条件"), value: conditionValues.joined(separator: "\n")),
            CommandField(name: "Labels", value: labels.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n"))
        ].filter { !$0.value.isEmpty }
        let annotated = (metadata["annotations"] as? [String: String])?["kubectl.kubernetes.io/default-container"]
        let defaultContainer = annotated.flatMap { name in containers.contains { $0.name == name } ? name : nil }
            ?? objects(spec["containers"]).first?["name"] as? String
        return PodResult(name: name, uid: uid, restartCount: restartCount,
                         ready: "\(ready)/\(appCount)", reason: health.status.title, fields: fields, containers: containers,
                         defaultContainer: defaultContainer, health: health, phase: phase, schedulingBlocked: schedulingBlocked,
                         addresses: addresses, conditions: podConditions, controllerDisplayName: controller.isEmpty ? nil : controller,
                         declaredPorts: PodResult.declaredPorts(in: spec))
    }

    private static func dictionary(_ object: Any?) -> [String: Any] { object as? [String: Any] ?? [:] }
    private static func objects(_ object: Any?) -> [[String: Any]] { object as? [[String: Any]] ?? [] }
}
