import Foundation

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

    static func localLogFindings(in excerpt: String) -> [String] {
        var findings: [String] = []
        let missing = missingVariables(in: excerpt).count
        if missing > 0 {
            findings.append(studioText("片段中有 \(missing) 项环境变量缺失的报错。请核对应用需求、配置引用和发布差异。"))
        }
        let signals: [(pattern: String, finding: StudioMessage)] = [
            (#"(?i)\b(?:no such host|name or service not known|temporary failure in name resolution|nxdomain)\b"#,
             "片段报告名称解析失败。请核对依赖地址和集群 DNS。"),
            (#"(?i)\b(?:connection refused|connection reset by peer|i/o timeout|connect(?:ion)? timed out|context deadline exceeded)\b"#,
             "片段报告连接失败或超时。请核对报错时间、依赖服务及其就绪端点。"),
            (#"(?i)\b(?:permission denied|authentication failed|invalid credentials|access denied)\b"#,
             "片段报告认证或访问失败。请核对应用身份、配置引用与依赖的访问权限。"),
            (#"(?i)\b(?:no space left on device|disk quota exceeded|read-only file system)\b"#,
             "片段报告存储写入失败。请核对挂载、容量和文件系统状态。"),
            (#"(?i)\b(?:address already in use|eaddrinuse)\b"#,
             "片段报告监听地址被占用。请核对启动配置和容器监听端口。")
        ]
        for signal in signals where findings.count < 3 {
            if excerpt.range(of: signal.pattern, options: .regularExpression) != nil {
                findings.append(studioText(signal.finding))
            }
        }
        if findings.isEmpty {
            if excerpt.range(of: #"(?im)^[^\n]{0,96}\b(?:ERROR|FATAL|PANIC)\b"#, options: .regularExpression) != nil {
                return [studioText("片段包含错误级别的输出。请对齐事件与报错时间，再核实应用依赖。")]
            }
            return [studioText("在已检查的片段中未提取到明确的启动错误，仍需结合退出记录与事件判断。")]
        }
        return findings
    }
}
