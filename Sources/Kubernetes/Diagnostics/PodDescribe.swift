import Foundation

struct PodDescribe: Sendable {
    struct Block: Identifiable, Sendable {
        let id: Int
        let key: String
        let value: String
        let lines: [String]

        var detail: String {
            let indentation = lines.lazy.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                .map { $0.prefix(while: \.isWhitespace).count }.min() ?? 0
            let body = lines.map { String($0.dropFirst(indentation)) }.joined(separator: "\n")
            return [value, body].filter { !$0.isEmpty }.joined(separator: "\n")
        }

        func nestedValue(_ key: String) -> String? {
            let indentation = lines.lazy.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                .map { $0.prefix(while: \.isWhitespace).count }.min()
            return lines.lazy.compactMap { line -> String? in
                guard let indentation, let line = PodDescribe.field(line, at: indentation), line.key == key else { return nil }
                return line.value.isEmpty ? nil : line.value
            }.first
        }
    }

    enum Role: String, CaseIterable, Sendable {
        case application = "Containers"
        case initialization = "Init Containers"
        case ephemeral = "Ephemeral Containers"
    }

    struct Container: Identifiable, Sendable {
        let role: Role
        let name: String
        let fields: [Block]

        var id: String { name }
        var state: Block? { fields.first { $0.key == "State" } }
        var lastState: Block? { fields.first { $0.key == "Last State" } }
        var image: String? { value("Image") }
        var ready: Bool? {
            switch value("Ready") {
            case "True": return true
            case "False": return false
            default: return nil
            }
        }
        var restarts: Int? { value("Restart Count").flatMap(Int32.init).flatMap { $0 >= 0 ? Int($0) : nil } }
        var health: PodContainerStatus {
            .init(name: name, state: state?.value, reason: state?.nestedValue("Reason"),
                  exitCode: state?.nestedValue("Exit Code").flatMap(Int.init), ready: ready,
                  participatesInReadiness: role != .ephemeral, isInitialization: role == .initialization)
        }
        var severity: StudioStatusSeverity { health.presentationStatus.severity }

        private func value(_ key: String) -> String? { fields.first { $0.key == key }?.value }
    }

    struct Condition: Identifiable, Sendable {
        let id: Int
        let type: String
        let status: String
        let reason: String?

        var severity: StudioStatusSeverity {
            switch status {
            case "True": return .healthy
            case "False": return .attention
            default: return .neutral
            }
        }
    }

    struct Event: Identifiable, Sendable {
        let id: Int
        let type: String
        let reason: String
        let age: String
        let source: String
        var message: String

        var warning: Bool { type == "Warning" }
        var presentationStatus: StudioStatus { .event(type) }

        fileprivate static func seconds(_ age: String) -> Double? {
            guard let elapsed = age.split(whereSeparator: \.isWhitespace).first else { return nil }
            let units: [Character: Double] = ["y": 31_536_000, "d": 86_400, "h": 3_600, "m": 60, "s": 1]
            var digits = ""
            var seconds: Double?
            for character in elapsed {
                if character.isASCII && character.isNumber {
                    digits.append(character)
                } else {
                    guard let factor = units[character], let amount = Double(digits), amount.isFinite else { return nil }
                    seconds = (seconds ?? 0) + amount * factor
                    digits = ""
                }
            }
            return digits.isEmpty ? seconds : nil
        }
    }

    enum Events: Sendable {
        case entries([Event])
        case empty
        case unrecognized(Block)
        case unavailable
    }

    enum Section: CaseIterable, Sendable {
        case identity, network, resources, volumes, metadata, other

        init(key: String) {
            switch key {
            case "Name", "Namespace", "Start Time", "Controlled By", "Service Account", "Runtime Class Name",
                 "Termination Grace Period": self = .identity
            case "Node", "IP", "IPs", "Priority", "Priority Class Name", "Node-Selectors", "NominatedNodeName",
                 "Tolerations", "Topology Spread Constraints", "Scheduling Group": self = .network
            case "Resources", "QoS Class", "SeccompProfile", "LocalhostProfile": self = .resources
            case "Volumes": self = .volumes
            case "Labels", "Annotations": self = .metadata
            default: self = .other
            }
        }
    }

    let status: String
    let reason: String?
    let message: String?
    let containers: [Container]
    let conditions: [Condition]
    let readinessGates: [Condition]
    let unrecognizedConditions: [Block]
    let events: Events
    let sections: [Section: [Block]]

    var phase: String { status.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? status }
    var readyCondition: Condition? { conditions.first { $0.type == "Ready" } }
    var applicationCount: Int { containers.filter { $0.role == .application }.count }
    var readyCount: Int? {
        let readiness = containers.filter { $0.role == .application }.compactMap(\.ready)
        return readiness.count == applicationCount ? readiness.filter { $0 }.count : nil
    }

    let health: PodHealth
    var blockingContainer: Container? { containers.first { $0.name == health.blockingContainer } }
    var severity: StudioStatusSeverity { health.status.severity }

    init?(_ text: String, pod name: String, namespace: String) {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" }).map(String.init)
        guard let first = lines.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
              Self.field(first, at: 0)?.key == "Name" else { return nil }
        let blocks = Self.blocks(lines, indentation: 0, eventsAreLast: true)
        guard let nameField = Self.singleValue("Name", in: blocks), nameField == name,
              let namespaceField = Self.singleValue("Namespace", in: blocks), namespaceField == namespace,
              let status = Self.singleValue("Status", in: blocks),
              blocks.filter({ $0.key == Role.application.rawValue }).count == 1 else { return nil }

        var containers: [Container] = []
        for block in blocks {
            guard let role = Role(rawValue: block.key) else { continue }
            guard let parsed = Self.containers(block, role: role) else { return nil }
            containers.append(contentsOf: parsed)
        }
        guard containers.contains(where: { $0.role == .application }),
              Set(containers.map(\.name)).count == containers.count else { return nil }

        self.status = status
        self.reason = Self.singleValue("Reason", in: blocks)
        self.message = blocks.first { $0.key == "Message" }?.detail
        self.containers = containers
        var conditions: [Condition] = []
        var readinessGates: [Condition] = []
        var unrecognizedConditions: [Block] = []
        for block in blocks where block.key == "Conditions" || block.key == "Readiness Gates" {
            if let rows = Self.conditions(block) {
                if block.key == "Conditions" { conditions.append(contentsOf: rows) }
                else { readinessGates.append(contentsOf: rows) }
            } else {
                unrecognizedConditions.append(block)
            }
        }
        self.conditions = conditions
        self.readinessGates = readinessGates
        self.unrecognizedConditions = unrecognizedConditions
        self.events = Self.events(blocks.first { $0.key == "Events" })
        let presented = Set(["Status", "Reason", "Message", "Conditions", "Readiness Gates", "Events"] + Role.allCases.map(\.rawValue))
        self.sections = Dictionary(grouping: blocks.filter { !presented.contains($0.key) }, by: { Section(key: $0.key) })
        let application = containers.filter { $0.role == .application }
        let readiness = application.compactMap(\.ready)
        health = PodHealth(phase: status.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? status, reason: reason,
                           readyCondition: conditions.first { $0.type == "Ready" }?.status,
                           applicationReady: readiness.count == application.count ? readiness.allSatisfy { $0 } : nil,
                           containers: containers.map(\.health))
    }

    private static func singleValue(_ key: String, in blocks: [Block]) -> String? {
        let values = blocks.filter { $0.key == key }.map(\.value)
        guard values.count == 1, let value = values.first, !value.isEmpty else { return nil }
        return value
    }

    private static func field(_ line: String, at indentation: Int) -> (key: String, value: String)? {
        let content = line.dropFirst(indentation)
        guard line.prefix(indentation).allSatisfy(\.isWhitespace),
              let first = content.first, !first.isWhitespace,
              let separator = content.firstIndex(of: ":") else { return nil }
        let key = content[..<separator]
        let value = content[content.index(after: separator)...]
        guard !key.isEmpty, (value.isEmpty || value.first?.isWhitespace == true),
              !key.contains("=") else { return nil }
        return (String(key), value.trimmingCharacters(in: .whitespaces))
    }

    private static func blocks(_ lines: [String], indentation: Int, eventsAreLast: Bool = false) -> [Block] {
        var results: [Block] = []
        var heading: (id: Int, key: String, value: String)?
        var body: [String] = []
        for (index, line) in lines.enumerated() {
            if !(eventsAreLast && heading?.key == "Events"), let field = field(line, at: indentation) {
                if let heading { results.append(Block(id: heading.id, key: heading.key, value: heading.value, lines: body)) }
                heading = (index, field.key, field.value)
                body = []
            } else if heading != nil {
                body.append(line)
            }
        }
        if let heading { results.append(Block(id: heading.id, key: heading.key, value: heading.value, lines: body)) }
        return results
    }

    private static func containers(_ block: Block, role: Role) -> [Container]? {
        if block.value == "<none>" { return [] }
        let records = blocks(block.lines, indentation: 2)
        guard block.value.isEmpty, !records.isEmpty else { return nil }
        var result: [Container] = []
        for record in records {
            let fields = blocks(record.lines, indentation: 4)
            guard record.value.isEmpty, record.key.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
                  fields.contains(where: { $0.key == "Image" }) else { return nil }
            result.append(Container(role: role, name: record.key, fields: fields))
        }
        return result
    }

    private static func conditions(_ block: Block) -> [Condition]? {
        guard block.value.isEmpty else { return nil }
        let rows = block.lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let header = rows.first, header.split(whereSeparator: \.isWhitespace).prefix(2) == ["Type", "Status"] else { return nil }
        var conditions: [Condition] = []
        for (index, row) in rows.dropFirst().enumerated() {
            let columns = row.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            if columns.first?.allSatisfy({ $0 == "-" }) == true { continue }
            guard columns.count >= 2, ["True", "False", "Unknown", "<none>"].contains(columns[1]) else { return nil }
            conditions.append(Condition(id: block.id + index + 1, type: String(columns[0]), status: String(columns[1]),
                                        reason: columns.count == 3 ? columns[2].trimmingCharacters(in: .whitespaces) : nil))
        }
        return conditions
    }

    private static func events(_ block: Block?) -> Events {
        guard let block else { return .unavailable }
        if block.value == "<none>", block.lines.allSatisfy({ $0.allSatisfy(\.isWhitespace) }) { return .empty }
        guard block.value.isEmpty, let header = block.lines.first,
              header.split(whereSeparator: \.isWhitespace) == ["Type", "Reason", "Age", "From", "Message"] else {
            return .unrecognized(block)
        }
        // kubectl aligns its tabwriter columns in spaces, with potentially empty cells and spaces within Age.
        let starts = header.indices.enumerated().compactMap { offset, index -> Int? in
            !header[index].isWhitespace && (offset == 0 || header[header.index(before: index)].isWhitespace) ? offset : nil
        }
        let tabSeparated = header.contains("\t")
        guard let lastRow = block.lines.lastIndex(where: { !$0.allSatisfy(\.isWhitespace) }), lastRow > 0 else {
            return .unrecognized(block)
        }
        var events: [Event] = []
        for (index, row) in block.lines[1...lastRow].enumerated() {
            let trimmed = row.trimmingCharacters(in: .whitespaces)
            if index == 0 && trimmed.contains("-") && trimmed.allSatisfy({ $0 == "-" || $0.isWhitespace }) { continue }
            let columns: [String]
            if tabSeparated {
                columns = row.drop(while: { $0 == " " }).split(separator: "\t", maxSplits: 4, omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
            } else {
                columns = starts.enumerated().map { column, start in
                    let suffix = row.dropFirst(start)
                    let cell = column + 1 < starts.count ? suffix.prefix(starts[column + 1] - start) : suffix
                    return cell.trimmingCharacters(in: .whitespaces)
                }
            }
            if row.prefix(starts[0]).allSatisfy(\.isWhitespace),
               columns.count == 5, !columns[0].isEmpty, !columns[0].contains(where: \.isWhitespace),
               !columns[1].contains(where: \.isWhitespace),
               Event.seconds(columns[2]) != nil || ["<unknown>", "<invalid>"].contains(columns[2].split(separator: " ").first.map(String.init) ?? "") {
                events.append(Event(id: index, type: columns[0], reason: columns[1], age: columns[2], source: columns[3], message: columns[4]))
            } else if !events.isEmpty {
                events[events.count - 1].message += "\n" + row
            } else {
                return .unrecognized(block)
            }
        }
        guard !events.isEmpty else { return .unrecognized(block) }
        return .entries(events.map { ($0, Event.seconds($0.age)) }.sorted { lhs, rhs in
            if lhs.0.warning != rhs.0.warning { return lhs.0.warning }
            if lhs.1 != rhs.1 { return (lhs.1 ?? .infinity) < (rhs.1 ?? .infinity) }
            return lhs.0.id > rhs.0.id
        }.map { $0.0 })
    }
}
