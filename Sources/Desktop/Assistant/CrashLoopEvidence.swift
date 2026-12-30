import Foundation

/// Local-only association between an Unhealthy event and the configured probe.
/// Neither a model response nor a substring in a container log can authorize a change.
struct AIGoalProbe: Equatable, Sendable {
    private enum Kind: String, CaseIterable, Sendable {
        case readiness = "readinessProbe", liveness = "livenessProbe", startup = "startupProbe"

        var prefix: String { String(rawValue.dropLast(5)) + " probe failed" }
    }

    /// Save only explicit integer values. A previous revision may contain sensitive
    /// headers, commands or URLs and must never become the source of an entire probe.
    struct Settings: Sendable {
        fileprivate static let limits = ["timeoutSeconds": 30, "initialDelaySeconds": 300, "failureThreshold": 10]
        fileprivate let values: [String: [String: Int]]

        init(container: CrashTemplate.Object) {
            var values = [String: [String: Int]]()
            for kind in Kind.allCases {
                guard let probe = container[kind.rawValue] as? CrashTemplate.Object else { continue }
                for key in Self.limits.keys {
                    guard let raw = probe[key], let value = raw as? Int, String(describing: raw) == String(value),
                          value >= (key == "initialDelaySeconds" ? 0 : 1) else { continue }
                    values[kind.rawValue, default: [:]][key] = value
                }
            }
            self.values = values
        }
    }

    private let kind: Kind
    private let exit: CrashExit?
    private let timing: String
    private let observed: Date
    // Included in Equatable so an event replaced during confirmation invalidates the plan.
    private let eventUID: String?
    private let ambiguous: Bool
    var canPreview: Bool { exit != nil && !ambiguous }

    var guidance: String {
        var lines = [timing]
        switch kind {
        case .readiness:
            lines.append(studioText("就绪探针失败会影响流量分配，本身不会重启容器。核对探针端口、路径和下游依赖，修复后确认 Pod 就绪并重新加入服务端点。"))
        case .liveness:
            lines.append(studioText("存活探针失败可能触发重启。对照退出时间、响应耗时及 CPU 限流，确认探针检查的是进程存活状态。修复后观察告警和重启计数。"))
        case .startup:
            lines.append(studioText("启动探针失败。比较实际冷启动耗时与探针等待时间，核对初始化依赖和启动端口。修复后确认启动完成、就绪检查通过且重启计数稳定。"))
        }
        if ambiguous { lines.append(studioText("存在多种探针告警，请先核对故障顺序和容器。")) }
        return lines.joined(separator: "\n")
    }

    static func detect(_ snapshot: AIPodSnapshot) -> Self? {
        guard snapshot.observations[.podWarnings]?.isFresh(at: .now) == true else { return nil }
        return snapshot.goalProbe
    }

    static func observe(warnings: [DesktopResourceRow], snapshot: AIPodSnapshot, observedAt: Date) -> Self? {
        guard snapshot.identity.kind == .pods, snapshot.identity.uid?.isEmpty == false else { return nil }
        var matches = [(kind: Kind, name: String, timing: String, date: Date, eventUID: String?)]()
        for warning in warnings.prefix(15) {
            guard warning.warning, warning.namespace == snapshot.identity.namespace,
                  let detail = warning.eventDetail, detail.target == snapshot.identity, detail.reason == "Unhealthy",
                  detail.source == nil || detail.source == "kubelet",
                  let date = detail.lastObserved, (0...300).contains(observedAt.timeIntervalSince(date)),
                  let field = detail.containerField else { continue }
            let message = detail.message.prefix(48).lowercased()
            guard let kind = Kind.allCases.first(where: { message == $0.prefix || message.hasPrefix($0.prefix + ":") }),
                  let probe = snapshot.unreadyProbe(field: field, kind: kind.rawValue) else { continue }
            if let failure = snapshot.failure {
                guard failure.kind == .crash, failure.container == probe.name,
                      let finished = DesktopCronJobTiming.timestamp(failure.finished),
                      (0...120).contains(finished.timeIntervalSince(date)) else { continue }
            } else {
                guard snapshot.isRunningPod else { continue }
                if let started = DesktopCronJobTiming.timestamp(probe.started), date < started { continue }
            }
            matches.append((kind, probe.name, probe.timing, date, detail.source == "kubelet" ? warning.reference.uid : nil))
        }
        guard let latest = matches.max(by: { $0.date < $1.date }) else { return nil }
        let ambiguous = matches.contains { $0.kind != latest.kind || $0.name != latest.name }
        let matchedExit = snapshot.failure.flatMap { failure -> CrashExit? in
            guard latest.eventUID?.isEmpty == false, latest.kind != .readiness, warnings.count <= 15,
                  failure.status == "CrashLoopBackOff", failure.previous != nil, failure.reason != "OOMKilled",
                  let code = failure.code, code != 0, code != 137 else { return nil }
            return failure
        }
        return .init(kind: latest.kind, exit: matchedExit, timing: latest.timing, observed: latest.date,
                     eventUID: latest.eventUID, ambiguous: ambiguous)
    }

    /// Only undo one tightened threshold. Reconstructing the previous digest by
    /// changing exactly this integer rules out unrelated release or handler edits.
    func proposal(_ comparison: CrashComparison, original: Data) throws -> (edited: Data, change: String)? {
        typealias Object = CrashTemplate.Object
        let current = comparison.current
        let probeName = kind.rawValue
        guard canPreview, let exit, comparison.exit == exit, comparison.pod == exit.pod, comparison.onCurrent,
              comparison.target.resource.kind == .deployments, comparison.target.resource.uid?.isEmpty == false,
              comparison.target.resource.namespace == exit.pod.namespace,
              (0...300).contains(Date.now.timeIntervalSince(observed)), comparison.revision > 1,
              comparison.previousRevision == comparison.revision - 1, let previous = comparison.previous,
              current.container == exit.container, previous.container == exit.container,
              current.section == "containers", previous.section == current.section,
              current.image == previous.image, !current.image.isEmpty, current.image != "—",
              let before = previous.goalProbes.values[probeName], let after = current.goalProbes.values[probeName],
              var root = try JSONSerialization.jsonObject(with: original) as? Object,
              var spec = root["spec"] as? Object, var template = spec["template"] as? Object,
              try CrashTemplate.digest(template) == current.digest, var pod = template["spec"] as? Object,
              var containers = pod["containers"] as? [Object],
              let index = containers.firstIndex(where: { $0["name"] as? String == exit.container }),
              var probe = containers[index][probeName] as? Object else { return nil }
        let changed = Settings.limits.keys.filter { before[$0] != after[$0] }
        guard changed.count == 1, let key = changed.first, let prior = before[key], let value = after[key],
              prior > value, let maximum = Settings.limits[key], prior <= maximum,
              timing.split(separator: " ").contains(Substring("\(key)=\(value)")) else { return nil }
        probe[key] = prior
        containers[index][probeName] = probe
        pod["containers"] = containers
        template["spec"] = pod
        guard try CrashTemplate.digest(template) == previous.digest else { return nil }
        spec["template"] = template
        root["spec"] = spec
        let edited = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        return (edited, "\(probeName).\(key) · \(value) → \(prior)")
    }
}

/// A local projection. Never include its findings in AI requests, which have their own evidence selection.
struct CrashLoopEvidence: Sendable {
    struct Hypothesis: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let support: String
        let report: String
    }

    private(set) var facts: [String] = []
    private(set) var hypotheses: [Hypothesis] = []
    private(set) var missing: [String] = []
    private(set) var correlated: [CrashTemplate.Reference] = []

    // Keep object names, env keys, excerpts and resource identifiers out of exported reports.
    var report: String {
        studioText("已确认事实 \(facts.count) 条 · 可能原因 \(hypotheses.count) 项 · 缺失证据 \(missing.count) 项")
    }

    // A nearby Pod warning alone cannot establish container-level causation.
    static func warningTimes(_ events: [DesktopResourceRow], exit: CrashExit) -> [String: Date] {
        guard let finished = DesktopCronJobTiming.timestamp(exit.finished) else { return [:] }
        var times = [String: Date]()
        for event in events {
            guard event.warning, let detail = event.eventDetail, detail.target == exit.pod,
                  let reason = detail.reason, ["BackOff", "Unhealthy"].contains(reason),
                  let observed = detail.lastObserved, (-120...15).contains(observed.timeIntervalSince(finished))
            else { continue }
            if let field = detail.containerField, !field.isEmpty,
               field != "spec.containers{\(exit.container)}", field != "spec.initContainers{\(exit.container)}" { continue }
            times[reason] = max(times[reason] ?? observed, observed)
        }
        return times
    }

    init(exit: CrashExit, comparison: CrashComparison?, log: AILogEvidence?, events: [DesktopResourceRow]? = nil) {
        guard exit.status == "CrashLoopBackOff" else { return }
        let finished = DesktopCronJobTiming.timestamp(exit.finished)
        let code = exit.code.map(String.init) ?? "—"
        facts.append(studioText("S1 · 容器处于 CrashLoopBackOff，重启 \(exit.restarts) 次，上次退出码 \(code)。"))
        if finished == nil || exit.code == nil {
            missing.append(studioText("退出记录不完整。请核对上次终止时间和退出码。"))
        }
        let oom = exit.reason == "OOMKilled"
        if oom {
            facts.append(studioText("S2 · Kubernetes 将上次终止原因标记为 OOMKilled。"))
            hypotheses.append(.init(id: "memory", title: studioText("内存限制或节点内存压力"),
                                    support: studioText("S2 · 终止原因已知，仍需区分容器限制与节点压力。"),
                                    report: studioText("内存限制或节点内存压力")))
            missing.append(studioText("核对退出前的内存峰值、容器限制和节点压力事件。"))
        } else if exit.code == 137 {
            missing.append(studioText("退出码 137 不能单独证明 OOM。请核对终止原因、内存曲线和强制停止事件。"))
        } else if exit.code == 0 {
            hypotheses.append(.init(id: "completed", title: studioText("进程正常结束后被重新启动"),
                                    support: studioText("S1 · 退出码为 0。核对入口命令是否应持续运行。"),
                                    report: studioText("进程正常结束后被重新启动")))
            missing.append(studioText("核对入口命令和重启策略，确认是否应使用一次性任务。"))
        }

        if let events, finished != nil {
            let reasons = Self.warningTimes(events, exit: exit).keys
            if reasons.contains("BackOff") {
                facts.append(studioText("E1 · 同一 Pod 在退出前 120 秒至退出后 15 秒内出现 BackOff 告警。"))
            }
            if reasons.contains("Unhealthy") {
                facts.append(studioText("E2 · 同一 Pod 在退出前 120 秒至退出后 15 秒内出现 Unhealthy 告警。"))
                missing.append(studioText("核对告警对应的容器及探针类型。就绪探针失败本身不会重启容器。"))
            }
        } else if events == nil {
            missing.append(studioText("尚无可核对的 Pod 告警事件，请检查事件读取权限。"))
        }

        let names: Set<String>
        if let log, log.previous, let bound = exit.previous, log.exit == bound, log.container == exit.container {
            names = Self.missingVariables(in: log.evidence.text)
            if names.isEmpty {
                missing.append(studioText("日志片段中未识别出明确的缺失变量报错，请核对完整启动日志。"))
            } else {
                facts.append(studioText("L1 · 上次实例日志报告了 \(names.count) 个缺失变量。"))
            }
        } else {
            names = []
            missing.append(studioText("请读取与本次退出匹配的上次实例日志。"))
        }
        guard let comparison, comparison.pod == exit.pod, comparison.exit == exit,
              comparison.current.container == exit.container, comparison.onCurrent else {
            missing.append(studioText("缺少与本次退出匹配的当前修订，无法关联发布变化。"))
            return
        }
        facts.append(studioText("R1 · 故障 Pod 属于修订 \(comparison.revision)，当前就绪 \(comparison.currentReady)/\(comparison.currentCount)。"))
        guard let previous = comparison.previous, previous.container == exit.container,
              previous.section == comparison.current.section, let prior = comparison.previousRevision, prior < comparison.revision else {
            missing.append(studioText("缺少可比较的上一修订或同一容器的模板。"))
            return
        }
        if comparison.previousCount > 0 {
            facts.append(studioText("R2 · 修订 \(prior) 当前就绪 \(comparison.previousReady)/\(comparison.previousCount)。"))
        }
        if previous.image != comparison.current.image {
            facts.append(studioText("R3 · 两个修订的容器镜像声明不同。"))
            missing.append(studioText("核对新镜像对启动参数和配置的要求是否变化。"))
        }
        let removed = comparison.removed
        if !removed.isEmpty {
            facts.append(studioText("R4 · 同一容器移除了 \(removed.count) 条直接配置引用。"))
        }
        guard !previous.hasImports, !comparison.current.hasImports else {
            missing.append(studioText("存在 envFrom，请手动核对导入项和覆盖顺序。"))
            return
        }
        let matches = removed.filter { names.contains($0.variable) && !$0.optional }
        if matches.count < names.count {
            missing.append(studioText("部分报错变量未匹配到被移除的必需引用。请核对变量来源、可选项和启动参数。"))
        }
        guard !matches.isEmpty else { return }
        guard let code = exit.code, code != 0, code != 137, !oom else {
            missing.append(studioText("缺失变量提示与退出记录不能相互印证，需先核对实际终止原因。"))
            return
        }
        correlated = matches
        for ref in matches {
            hypotheses.append(.init(id: "missing-reference:" + ref.variable,
                                    title: studioText("移除 \(ref.variable) 引用可能导致启动失败"),
                                    support: studioText("S1、L1、R1、R4 · 进程异常退出，日志报错变量与本次修订移除的引用同名。"),
                                    report: studioText("启动配置引用缺失")))
        }
        missing.append(studioText("尚未验证引用对象和键是否可用。请在授权范围内核对，修复后再验证启动结果。"))
    }

    // Accept a narrow, affirmative startup diagnostic. A bare mention, substring, negation or example is not evidence.
    private static let diagnostic: NSRegularExpression = {
        let time = #"(?:\d{4}-\d\d-\d\dT[\d:.]+(?:Z|[+-]\d\d:\d\d)\h+)?"#
        let severity = #"(?:(?:error|fatal|panic)\h*[:\-]?\h+)?"#
        let name = #"["'\x60]?([a-z_][a-z0-9_]{0,127})["'\x60]?"#
        let prefix = #"(?:missing(?:\h+required)?\h+(?:environment variable|env(?: var)?|variable)[: =\t]+|缺少(?:必需的?)?环境变量[：:\h]*)"#
        // Without an explicit variable marker, reject prose such as "missing package".
        let bare = #"missing(?:\h+required)?[: =\t]+["'\x60]?((?-i:[A-Z_][A-Z0-9_]{0,127}))["'\x60]?"#
        let suffix = #"[ :=\t]+(?:is )?(?:missing|unset|required|not (?:set|defined|found|provided))"#
        let end = #"[.!。]?(?:\h+(?:[a-z_][a-z0-9_-]*=)?\[REDACTED\])?$"#
        let body = "(?:" + prefix + name + "|" + name + suffix + "|" + bare + ")"
        return try! NSRegularExpression(pattern: "^" + time + severity + body + end, options: .caseInsensitive)
    }()

    static func missingVariables(in excerpt: String) -> Set<String> {
        Set(excerpt.split(separator: "\n").compactMap { raw -> String? in
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let match = diagnostic.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                  let span = (1..<match.numberOfRanges).compactMap({ Range(match.range(at: $0), in: line) }).first
            else { return nil }
            return String(line[span])
        })
    }

    enum LogSignal: CaseIterable, Sendable {
        case configuration, dns, connection, access, storage, port, probe, memory, application

        var pattern: String {
            switch self {
            case .configuration: #"\brequired configuration [a-z_][a-z_0-9]{0,127} is missing\b"#
            case .dns: #"\b(?:no such host|name or service not known|temporary failure in name resolution|nxdomain)\b"#
            case .connection: #"\b(?:connection refused|connection reset by peer|i/o timeout|connect(?:ion)? timed out|context deadline exceeded)\b"#
            case .access: #"\b(?:permission denied|authentication failed|invalid credentials|access denied)\b"#
            case .storage: #"\b(?:no space left on device|disk quota exceeded|read-only file system)\b"#
            case .port: #"\b(?:address already in use|eaddrinuse)\b"#
            case .probe: #"\b(?:readiness|liveness|startup) (?:probe|handler) (?:failed|deadline exceeded|timed out)\b"#
            case .memory: #"\b(?:out of memory|OutOfMemoryError|oomkilled|cannot allocate memory|heap limit reached)\b"#
            case .application: #"^(?:.{0,96}\s)?(?:ERROR|FATAL|PANIC)\b"#
            }
        }

        var finding: String {
            switch self {
            case .configuration: studioText("片段报告必需配置缺失。请核对配置引用和发布差异。")
            case .dns: studioText("片段报告名称解析失败。请核对依赖地址和集群 DNS。")
            case .connection: studioText("片段报告连接失败或超时。请核对报错时间、依赖服务及其就绪端点。")
            case .access: studioText("片段报告认证或访问失败。请核对应用身份、配置引用与依赖的访问权限。")
            case .storage: studioText("片段报告存储写入失败。请核对挂载、容量和文件系统状态。")
            case .port: studioText("片段报告监听地址被占用。请核对启动配置和容器监听端口。")
            case .probe: studioText("探针处理失败。核对探针类型和超时设置，就绪探针失败本身不会重启容器。")
            case .memory: studioText("片段报告内存分配异常。请对照终止原因和退出前的内存峰值。")
            case .application: studioText("片段包含错误级别的输出。请对齐事件与报错时间，再核实应用依赖。")
            }
        }
    }

    struct LogAnalysis {
        var signals: Set<LogSignal> = []
        var findings: [String] = []
        var conflict = false
        var needsEvents: Bool { conflict || !signals.subtracting([.application]).isEmpty }
    }

    private static let logPatterns = LogSignal.allCases.map {
        ($0, try! NSRegularExpression(pattern: $0.pattern, options: .caseInsensitive))
    }

    /// Line numbers refer to the bounded excerpt. Never retain matched values,
    /// addresses or raw diagnostic text in the local summary.
    private static func analyze(_ excerpt: String, source: AILogEvidence?) -> LogAnalysis {
        var result = LogAnalysis()
        let lines = excerpt.split(separator: "\n").filter { !$0.allSatisfy(\.isWhitespace) }
        var locations: [LogSignal: (Int, Date?)] = [:]
        let exit = source?.exit
        let finished = exit.flatMap { DesktopCronJobTiming.timestamp($0.finished) }
        let started = source?.currentInstance?.startedAt.flatMap { DesktopCronJobTiming.timestamp($0) }
        for (offset, raw) in lines.enumerated() {
            guard source?.incompleteLines.contains(offset) != true else { continue }
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.range(of: #"(?i)\b(?:example|sample|documentation|tutorial|simulated|negated|resolved|ignore|without|never(?=\s)|no longer|not (?:a |an |seeing |reporting )?|no (?:error|connection|permission|access)|false positive)\b|示例|模拟|未发现|没有出现|并非"#, options: .regularExpression) == nil else { continue }
            let range = NSRange(line.startIndex..., in: line)
            var hits = Set(logPatterns.compactMap { signal, pattern in
                pattern.firstMatch(in: line, range: range) != nil ? signal : nil
            })
            if !missingVariables(in: line).isEmpty { hits.insert(.configuration) }
            guard !hits.isEmpty else { continue }
            let first = line.prefix { !$0.isWhitespace }
            let time = source?.sourceTimes[offset] ?? (first.contains("T") && first.count <= 40
                ? DesktopCronJobTiming.timestamp(String(first)) : nil)
            if let source, let time {
                let valid: Bool
                if let finished {
                    valid = (-120...15).contains(time.timeIntervalSince(finished))
                } else {
                    valid = (-300...15).contains(time.timeIntervalSince(source.capturedAt)) &&
                        (started.map { time >= $0 } ?? true)
                }
                if !valid {
                    result.conflict = true
                    continue
                }
            }
            for hit in hits where locations[hit] == nil { locations[hit] = (offset + 1, time) }
            result.signals.formUnion(hits)
        }
        if result.signals.count > 1 { result.signals.remove(.application) }
        if !result.signals.isEmpty && (exit?.code == 0 ||
            (exit?.reason == "OOMKilled" && !result.signals.contains(.memory))) { result.conflict = true }
        for signal in LogSignal.allCases where result.signals.contains(signal) && result.findings.count < 3 {
            var prefix = ""
            if source != nil, let (line, timestamp) = locations[signal] {
                let time = timestamp?.ISO8601Format() ?? studioText("时间未核实")
                prefix = studioText("第 \(line) 行") + " · " + time + "\n"
            }
            result.findings.append(prefix + signal.finding)
        }
        if result.conflict {
            result.findings.append(studioText("报错时间或终止记录与日志不一致，请核对实例和故障时间。"))
        } else if result.findings.isEmpty {
            result.findings.append(studioText("在已检查的片段中未提取到明确的启动错误，仍需结合退出记录与事件判断。"))
        }
        return result
    }

    static func localLogFindings(in excerpt: String) -> [String] {
        analyze(excerpt, source: nil).findings
    }

    static func localLogAnalysis(in log: AILogEvidence) -> LogAnalysis {
        guard log.previous ? (log.exit?.container == log.container && log.currentInstance == nil)
                : (log.currentInstance?.container == log.container && log.exit == nil) else {
            return .init(findings: [studioText("日志实例未核实，请重新选择容器。")], conflict: true)
        }
        return analyze(log.evidence.text, source: log)
    }
}
