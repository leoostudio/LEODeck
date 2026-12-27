import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DesktopJobHistoryView: View {
    let comparison: DesktopJobComparison
    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var scheme
    @State private var expanded = false

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let median = duration(comparison.median)
        VStack(alignment: .leading, spacing: 7) {
            Label(studioText("对照历史运行"), systemImage: "clock.arrow.circlepath").font(.callout.weight(.semibold))
            if comparison.hasBaseline {
                Text(studioText("之前 \(comparison.previous.count) 次成功运行的中位数为 \(median)。"))
            } else {
                Text(studioText("可比运行 \(comparison.matched) / \(comparison.previous.count)。至少需要 3 次同模板、同策略且无失败重试的历史运行。仅展示耗时。"))
                    .foregroundStyle(palette.warning)
            }
            let longest = max(comparison.selected.seconds, comparison.previous.map(\.seconds).max() ?? 0)
            ForEach([comparison.selected] + comparison.previous, id: \.uid) { run in
                let current = run.uid == comparison.selected.uid
                HStack {
                    Text(run.name).lineLimit(1).truncationMode(.middle).help(run.name)
                    if !run.comparable { Text(studioText("仅观察")).foregroundStyle(palette.warning) }
                    Spacer()
                    Text(duration(run.seconds)).monospacedDigit()
                }
                ProgressView(value: run.seconds, total: longest)
                    .tint(current ? palette.reference : palette.muted)
                    .help(run.start.formatted())
                if expanded {
                    Text(run.start.formatted()).foregroundStyle(palette.muted)
                    if !run.images.isEmpty { Text(run.images.joined(separator: "\n")).textSelection(.enabled) }
                    if let budget = run.budget { Text(budget).foregroundStyle(palette.reference) }
                }
            }
            Button(expanded ? studioText("收起运行详情") : studioText("查看镜像和资源申请")) {
                expanded.toggle()
            }.buttonStyle(.link)
            Text(studioText("仅对比同一计划、触发方式和完成目标。耗时变化不能单独证明性能退化。"))
                .foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
        .accessibilityIdentifier("jobHistoryComparison")
    }

    private func duration(_ seconds: Double) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated).locale(locale))
    }
}

struct DesktopScaleHistoryView: View {
    let trace: DesktopScaleTrace
    let stabilization: Int?

    var body: some View {
        let window = stabilization.map { studioText("\($0) 秒") } ?? studioText("未显式设置")
        let note = trace.reversals > 0
            ? studioText("已确认 \(trace.reversals) 次方向变化。请对照负载与扩缩间隔，方向变化本身不能证明抖动。")
            : studioText("目前不能确认反复扩缩。缺少保留记录时，无法还原完整过程。")
        DesktopLocalGuide(label: studioText("对照伸缩记录"), lines: [
            note,
            studioText("缩容稳定窗口 \(window) · 失败事件 \(trace.failures) · 不可比较 \(trace.omitted)"),
            studioText("仅按可识别的成功事件比较。合并事件、时间冲突和失败事件不用于推算方向。")
        ] + intervals)
    }

    private var intervals: [String] {
        var lines: [String] = []
        var previous: DesktopScaleTrace.Point?
        for point in trace.points.suffix(12) {
            var line = point.at.formatted(date: .numeric, time: .standard) + " · " + String(point.replicas)
            if let previous, trace.omitted == 0 {
                let delta = Int(point.at.timeIntervalSince(previous.at))
                line += " · " + studioText("间隔 \(delta) 秒")
            }
            lines.append(line)
            previous = point
        }
        return lines
    }
}

/// A name-only scaleTargetRef cannot establish the target instance. Verify on demand,
/// then recheck on import without fetching the list or retaining the target's spec.
struct DesktopHPAHistoryImport: View {
    @ObservedObject var workspace: DesktopWorkspace
    let row: DesktopResourceRow
    let connection: DesktopConnection
    let hpa: DesktopHPADetails
    @State private var checking = false
    @State private var verified: DesktopUsageHistory.Scope?
    @State private var created: Date?
    @State private var issue = false

    var body: some View {
        if hpa.metrics.count == 1, hpa.metrics.first?.name == "cpu",
           hpa.metrics.first?.field == "averageUtilization", hpa.metrics.first?.type == "Resource",
           let target = hpa.target(in: row.namespace), [.deployments, .statefulsets, .replicasets].contains(target.kind),
           workspace.showsResource(target.kind) {
            VStack(alignment: .leading, spacing: 6) {
                Text(studioText("核对和导入时只读检查 \(hpa.targetDisplay) 的 UID 与修订。")).font(.caption)
                if let verified {
                    DesktopUsageHistoryView(scope: verified, source: row.reference, focus: workspace.aiFocus,
                                            created: created, autoscaler: hpa, verifyTarget: {
                        let result = try await read(target)
                        return verified == result.scope
                    })
                    Button(studioText("重新核对目标")) {
                        self.verified = nil
                        checking = true
                    }.buttonStyle(.link)
                } else {
                    Button(studioText("核对伸缩目标")) { checking = true }
                        .buttonStyle(InspectorActionStyle()).disabled(checking)
                    if issue { Text(studioText("无法核对目标实例，暂不预演。")).font(.caption) }
                }
            }
            .task(id: checking) {
                guard checking else { return }
                defer { checking = false }
                issue = false
                do {
                    let result = try await read(target)
                    created = result.created
                    verified = result.scope
                } catch {
                    issue = !Task.isCancelled
                }
            }
        }
    }

    private func read(_ target: DesktopResourceReference) async throws -> (scope: DesktopUsageHistory.Scope, created: Date?) {
        let access = workspace.inventoryAccess.stamp(for: .list(.horizontalpodautoscalers, namespace: workspace.namespace))
        let workload = try await workspace.readFinderResource(target, in: connection, source: access)
        guard !Task.isCancelled, workspace.inspectedResource == row.reference,
              workspace.showsResource(target.kind), workspace.shows(.aiAssistant),
              let scope = DesktopUsageHistory.Scope(row: row, context: connection.context.name, target: workload)
        else { throw DesktopUsageHistory.Issue.scope }
        let dates = [workload.created, row.created].compactMap { DesktopCronJobTiming.timestamp($0) }
        return (scope, dates.max())
    }
}

/// A per-inspector import. No background collection, persistence, or model attachment.
struct DesktopUsageHistoryView: View {
    typealias History = DesktopUsageHistory
    let scope: History.Scope
    let source: DesktopResourceReference
    let focus: DesktopAIFocus
    let created: Date?
    var requests: DesktopCompute?
    var limits: DesktopCompute?
    var autoscaler: DesktopHPADetails?
    var verifyTarget: (() async throws -> Bool)?
    @State private var open = false
    @State private var previewID = UUID()
    @State private var choosing = false
    @State private var input: Input?
    @State private var summary: History.Summary?
    @State private var issue: String?
    @State private var loading = false
    @State private var copied = false
    @Environment(\.colorScheme) private var scheme

    struct Input: Equatable {
        let id = UUID()
        let url: URL
        let scope: History.Scope
    }

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        DisclosureGroup(isExpanded: $open) {
            VStack(alignment: .leading, spacing: 9) {
                if let result = summary, result.scope == scope {
                    if let first = result.records.first, let last = result.records.last {
                        Text(studioText("本机文件 · 每 \(result.interval) 秒 · 高峰内 \(result.peakCount) 点"))
                        Text(first.date.formatted(date: .numeric, time: .standard) + " – " +
                             last.date.formatted(date: .numeric, time: .standard)).font(.caption)
                    }
                    let start = result.peak.lowerBound.formatted(date: .numeric, time: .shortened)
                    let end = result.peak.upperBound.formatted(date: .numeric, time: .shortened)
                    Text(studioText("\(result.records.count) 个样本 · 声明高峰 \(start) 至 \(end)"))
                        .font(.caption).foregroundStyle(palette.muted)
                    if !result.canPreview {
                        Text(studioText("仅观察。预演需至少 20 点，声明高峰至少 10 分钟且含 10 点，峰前峰后均需采样。"))
                            .font(.caption).foregroundStyle(palette.warning).fixedSize(horizontal: false, vertical: true)
                    }
                    if let autoscaler {
                        Text(scope.revision + " · UID " + (scope.targetUID ?? "—")).font(.caption.monospaced())
                        if result.canPreview { ScalingPreview(summary: result, hpa: autoscaler) }
                    } else {
                        RequestPreview(summary: result, requests: requests, limits: limits)
                    }
                    Button(studioText("移除本次导入")) { summary = nil; input = nil; copied = false }
                        .buttonStyle(.link).foregroundStyle(palette.reference)
                } else {
                    Text(studioText("导入当前对象的 JSON 时间序列。需覆盖文件声明的业务高峰。仅在此检查器使用，不发送给模型。"))
                        .foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
                    if let issue { Text(issue).foregroundStyle(palette.warning) }
                    WorkloadFilterLayout {
                        Button(studioText("选择历史文件…")) { choosing = true }
                            .buttonStyle(InspectorActionStyle())
                        Button(copied ? studioText("已复制格式") : studioText("复制数据格式")) { copyTemplate() }
                            .buttonStyle(.link).foregroundStyle(palette.reference)
                        if loading { ProgressView().controlSize(.small) }
                    }
                    .disabled(loading)
                }
            }
            .padding(.top, 6)
        } label: {
            Label(studioText("本机历史数据"), systemImage: "chart.xyaxis.line").foregroundStyle(palette.reference)
        }
        .font(.callout)
        // Only report which inspector is open. Samples, paths and candidate values stay in the view.
        .onChange(of: open && summary?.scope == scope && summary?.canPreview == true) { _, visible in
            focus.focus(.usagePreview(previewID), in: source, expanded: visible)
        }
        .onDisappear { focus.focus(.usagePreview(previewID), in: source, expanded: false) }
        #if DESKTOP_GUI_REGRESSION
        .background {
            DesktopGUIRegression.probe(.historyImport, message: scope.uid) {
                guard let url = DesktopGUIRegression.historyFixture else { return }
                open = true
                input = Input(url: url, scope: scope)
            }
        }
        #endif
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.json]) { result in
            switch result {
            case .success(let url): input = Input(url: url, scope: scope)
            case .failure: issue = studioText("无法打开历史文件。")
            }
        }
        .task(id: input) { [input] in
            guard let input, input.scope == scope, summary == nil else { return }
            loading = true
            issue = nil
            let access = input.url.startAccessingSecurityScopedResource()
            defer {
                if access { input.url.stopAccessingSecurityScopedResource() }
                if self.input == input { loading = false }
            }
            do {
                let result = try await History.read(input.url, for: scope, created: created)
                if let verifyTarget, try await verifyTarget() == false { throw History.Issue.scope }
                guard !Task.isCancelled, self.input == input, result.scope == scope else { return }
                summary = result
            } catch {
                guard !Task.isCancelled, self.input == input else { return }
                switch error {
                case History.Issue.scope:
                    issue = studioText("环境、命名空间、对象 UID、修订或容器不匹配。")
                case History.Issue.coverage:
                    issue = studioText("检查时间范围、重复或缺失采样。高峰内至少需要 3 个连续样本并覆盖起止时间。")
                default:
                    issue = studioText("无法解析历史数据。请核对 JSON 字段、单位和 8 MiB 大小限制。")
                }
            }
        }
    }

    private func copyTemplate() {
        guard let encoded = try? JSONEncoder().encode(scope),
              let identity = try? JSONSerialization.jsonObject(with: encoded) else { return }
        let times = (0..<21).map { String(format: "YYYY-MM-DDTHH:%02d:00Z", $0) }
        let fields = autoscaler == nil ? ["cpuMilli", "memoryMiB", "latencyMs", "restarts"] : ["replicas", "utilizationPercent"]
        let samples = times.map { time -> [String: Any] in
            var example: [String: Any] = ["time": time]
            for key in fields { example[key] = NSNull() }
            return example
        }
        var template: [String: Any] = ["scope": identity, "peakStart": times[5], "peakEnd": times[15],
                                       "intervalSeconds": 60, "samples": samples]
        if autoscaler == nil { template["restartMode"] = "cumulative" }
        guard let data = try? JSONSerialization.data(withJSONObject: template, options: [.prettyPrinted, .sortedKeys]) else { return }
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(String(decoding: data, as: UTF8.self), forType: .string)
    }
}

private struct RequestPreview: View {
    let summary: DesktopUsageHistory.Summary
    let requests: DesktopCompute?
    let limits: DesktopCompute?
    @State private var cpu = ""
    @State private var memory = ""
    @State private var editing = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        VStack(alignment: .leading, spacing: 7) {
            if let usage = summary.cpu, let memoryUsage = summary.memory {
                Text(summary.scope.name + " · " + summary.scope.revision + " / " + (summary.scope.container ?? "—"))
                    .lineLimit(2).truncationMode(.middle)
                distribution("CPU", usage, "m")
                distribution(studioText("内存"), memoryUsage, "Mi")
                if let cpu = summary.peakCPU, let memory = summary.peakMemory {
                    distribution(studioText("高峰时段") + " · CPU", cpu, "m")
                    distribution(studioText("高峰时段") + " · " + studioText("内存"), memory, "Mi")
                }
                if let latency = summary.latency { distribution(studioText("延迟"), latency, "ms") }
                else { Text(studioText("延迟样本不完整。")).foregroundStyle(palette.muted) }
                if let restarts = summary.restarts { Text(studioText("样本期间新增重启 \(restarts) 次")) }
                else { Text(studioText("累计重启计数缺失或回落，增量未知。")).foregroundStyle(palette.muted) }
                if summary.canPreview {
                    requestEditor(usage, memoryUsage, palette)
                }
            }
        }
        .onAppear {
            cpu = initial(requests?.cpu, scale: 1000)
            memory = initial(requests?.memory, scale: 1 / 1048576)
        }
    }

    private func requestEditor(_ usage: DesktopUsageHistory.Distribution, _ memoryUsage: DesktopUsageHistory.Distribution,
                               _ palette: WorkbenchPalette) -> some View {
        DisclosureGroup(studioText("预览配置差异"), isExpanded: $editing) {
            VStack(alignment: .leading, spacing: 8) {
                candidate("cpu", input: $cpu, original: requests?.cpu, limit: limits?.cpu, scale: 1000,
                          unit: "m", usage: usage)
                candidate("memory", input: $memory, original: requests?.memory, limit: limits?.memory,
                          scale: 1 / 1048576, unit: "Mi", usage: memoryUsage)
                Text(studioText("仅计算单容器申请量变化。CPU 占比基于 P95 和候选申请量，不代表实际 HPA 结果或节点余量。"))
                    .foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
                Text(studioText("先验证单个副本。若出现限流、重启或延迟上升，恢复原申请量。"))
                    .fixedSize(horizontal: false, vertical: true)
            }.padding(.top, 6)
            #if DESKTOP_GUI_REGRESSION
            .background { DesktopGUIRegression.probe(.historyCandidate) }
            #endif
        }
        #if DESKTOP_GUI_REGRESSION
        .background { DesktopGUIRegression.probe(.historyResult, message: String(usage.p95)) { editing = true } }
        #endif
    }

    private func initial(_ text: String?, scale: Double) -> String {
        guard let value = text.flatMap(DesktopCompute.quantity), value.isFinite, value > 0 else { return "" }
        return (value * scale).formatted(.number.grouping(.never).precision(.fractionLength(0...3)).locale(Locale(identifier: "en_US_POSIX")))
    }

    private func distribution(_ name: String, _ value: DesktopUsageHistory.Distribution, _ unit: String) -> some View {
        Text(name + " · P95 " + value.p95.formatted() + unit + " · " + studioText("峰值") + " " + value.max.formatted() + unit)
            .monospacedDigit()
    }

    private func candidate(_ name: String, input: Binding<String>, original: String?, limit: String?, scale: Double,
                           unit: String, usage: DesktopUsageHistory.Distribution) -> some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let useP95 = { input.wrappedValue = String(usage.p95.rounded(.up)) }
        return VStack(alignment: .leading, spacing: 4) {
            Text("requests." + name + " · " + (original ?? "—")).font(.caption.monospaced())
            WorkloadFilterLayout {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.right").foregroundStyle(palette.muted)
                    TextField(name, text: input).textFieldStyle(.roundedBorder).frame(width: 86)
                    Text(unit)
                }
                Button("P95", action: useP95)
                    .buttonStyle(InspectorActionStyle()).disabled(usage.p95 <= 0)
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.historyP95(name), message: input.wrappedValue, action: useP95) }
                    #endif
                Button(studioText("峰值")) { input.wrappedValue = String(usage.max.rounded(.up)) }
                    .buttonStyle(InspectorActionStyle()).disabled(usage.max <= 0)
            }
            if let value = Double(input.wrappedValue), value.isFinite, value > 0, value <= 1e12 {
                if let cap = limit.flatMap(DesktopCompute.quantity), value > cap * scale {
                    Text(studioText("候选申请量超过已有上限。")).foregroundStyle(palette.warning)
                } else {
                    if let before = original.flatMap(DesktopCompute.quantity) {
                        Text(studioText("每个容器变化") + " · " +
                             (value - before * scale).formatted(.number.sign(strategy: .always()).precision(.fractionLength(0...3))) + unit)
                    }
                    if name == "cpu", (usage.p95 / value).isFinite {
                        Text("P95 / requests · " + (usage.p95 / value).formatted(.percent.precision(.fractionLength(0...1))))
                    }
                    if value < usage.max {
                        Text(studioText("低于已观察峰值，另查突发负载与调度余量。")).foregroundStyle(palette.warning)
                    }
                }
            } else if !input.wrappedValue.isEmpty {
                Text(studioText("请输入有效的正数。")).foregroundStyle(palette.muted)
            }
        }
    }
}

private struct ScalingPreview: View {
    let summary: DesktopUsageHistory.Summary
    let hpa: DesktopHPADetails
    @State private var target = ""
    @State private var window = ""
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent(studioText("目标 CPU 利用率")) {
                TextField("%", text: $target).frame(width: 72)
                Text("%")
            }
            LabeledContent(studioText("缩容稳定窗口（秒）")) {
                TextField("s", text: $window).frame(width: 72)
            }
            let min = hpa.minimum ?? 1
            if let max = hpa.maximum, min >= 0, max >= min, max <= Int32.max,
               let percent = Int(target), percent > 0, let seconds = Int(window), (0...3600).contains(seconds),
               let result = summary.forecast(target: percent, window: seconds, limits: min...max) {
                Text(studioText("末次样本按比例估算 \(result.raw) 个副本，考虑缩容窗口后为 \(result.stabilized) 个。")).monospacedDigit()
            } else {
                Text(studioText("请核对副本上下限与候选值。缩容窗口需在 0 至 3600 秒内，且历史数据需覆盖整个窗口。"))
                    .foregroundStyle(palette.warning)
            }
            Text(studioText("按历史 CPU 利用率与当时副本数预演，未模拟容差、缺失指标和速率限制。不会修改伸缩策略。"))
                .foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
            Text(studioText("对照实际事件和延迟。若反复扩缩或峰值排队加剧，恢复原目标和窗口。"))
                .fixedSize(horizontal: false, vertical: true)
        }
        .textFieldStyle(.roundedBorder)
        .onAppear {
            target = hpa.metrics.first?.goal ?? ""
            window = hpa.stabilization.map(String.init) ?? ""
        }
    }
}
