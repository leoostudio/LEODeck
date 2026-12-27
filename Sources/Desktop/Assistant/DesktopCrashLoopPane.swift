import SwiftUI
import UniformTypeIdentifiers

struct DesktopCrashLoopPane: View {
    @ObservedObject var session: CrashLoopCase
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    @ObservedObject var assistant: DesktopAIAssistant
    @State private var includeLog = false
    @State private var confirmEnd = false
    @State private var nextFailure: CrashExit?
    @State private var confirmReplace = false
    @State private var exporting = false
    @State private var exportFailed = false
    @State private var logExpanded = false
    @State private var timelineExpanded = false

    private var exit: CrashExit { session.exit }
    private var isCrashLoop: Bool { exit.status == PodFailureKind.crash.rawValue }
    private var scope: AIPodScope { session.scope }
    private var writable: Bool {
        workspace.matches(scope.connection, workbench: workbench) && !workspace.readOnly &&
            !workbench.isReadOnly(scope.connection) && !workspace.changingContext && workspace.namespace == scope.workspaceNamespace
    }
    private var stage: Int {
        switch session.step {
        case .diagnose, .compare: 1
        case .plan: 2
        case .submitted, .verifying, .recovered: 3
        case .report: 4
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label(exit.title, systemImage: "stethoscope").font(.headline)
                Spacer(minLength: 3)
                Button(studioText("检查器")) { workspace.showingCrashLoop = false }
                    .buttonStyle(.link)
            }
            Text(verbatim: scope.title + " / " + exit.container)
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            HStack(spacing: 3) {
                let names = [studioText("诊断"), studioText("处理"), studioText("验证"), studioText("复盘")]
                ForEach(names.indices, id: \.self) { index in
                    if index != 0 { Rectangle().fill(.quaternary).frame(height: 1) }
                    Text(names[index]).font(.caption.weight(index + 1 == stage ? .bold : .regular))
                        .foregroundStyle(index + 1 <= stage ? Color.accentColor : .secondary)
                        .fixedSize()
                }
            }
            Divider()
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 11) {
                        Color.clear.frame(height: 0).id("start")
                        if let target = session.target {
                            Label(target.argument, systemImage: "square.stack.3d.up").font(.callout.bold())
                                .textSelection(.enabled)
                        }
                        if isCrashLoop { timeline }
                        if let issue = session.issue { warning(issue) }
                        if session.busy && session.step != .verifying {
                            HStack {
                                ProgressView().controlSize(.small)
                                Text(studioText("正在核对证据…")).foregroundStyle(.secondary)
                                Spacer()
                                Button(studioText("取消")) { session.cancel() }
                            }
                        }
                        Group {
                            switch session.step {
                            case .diagnose: diagnose
                            case .compare: compare
                            case .plan: plan
                            case .submitted: submitted
                            case .verifying: verifying
                            case .recovered: recovered
                            case .report: report
                            }
                        }
                        .disabled(session.busy && session.step != .verifying)
                    }
                    .padding(.horizontal, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: session.step) {
                    timelineExpanded = false
                    reader.scrollTo("start", anchor: .top)
                }
                .onChange(of: session.issue) { if session.issue != nil { reader.scrollTo("start", anchor: .top) } }
                .onChange(of: workspace.aiFocus.reportPreview, initial: true) { _, requested in
                    guard session.step == .report, requested == session.exit else { return }
                    workspace.aiFocus.reportPreview = nil
                    reader.scrollTo("reportPreview", anchor: .top)
                }
            }
            Divider()
            HStack {
                if session.step == .diagnose || session.step == .compare || session.step == .plan {
                    Button(studioText("更新证据")) { session.refresh() }.disabled(session.busy)
                }
                Spacer()
                if session.step != .report {
                    Button { exporting = true } label: { Image(systemName: "square.and.arrow.up") }
                        .help(studioText("导出复盘…")).accessibilityLabel(studioText("导出复盘…"))
                        .disabled(session.busy && session.step != .verifying)
                }
                Button(studioText("结束排查")) { confirmEnd = true }
            }
        }
        .controlSize(.small)
        .font(.callout)
        .padding(12)
        .accessibilityIdentifier("desktopCrashLoopCase")
        #if DESKTOP_GUI_REGRESSION
        .background { DesktopGUIRegression.probe(.crashPane) }
        #endif
        .alert(studioText("保存失败"), isPresented: $exportFailed) {
            Button(studioText("完成")) {}
        }
        .onChange(of: workspace.inspectedResource) { _, selected in
            // Keep the incident pinned, but let an explicit selection use the usual inspector.
            if let selected, selected != scope.pod, session.operation == nil, session.step.rawValue <= CrashLoopCase.Step.plan.rawValue {
                workspace.showingCrashLoop = false
            }
        }
        .alert(studioText("结束本次排查？"), isPresented: $confirmEnd) {
            Button(studioText("取消"), role: .cancel) {}
            Button(studioText("结束排查"), role: .destructive) { workspace.endCrashLoop() }
        } message: {
            Text(studioText("停止观察并清除本次排查进度。已提交的变更不会撤销。"))
        }
        .alert(studioText("切换 AI 诊断目标？"), isPresented: $confirmReplace) {
            Button(studioText("取消"), role: .cancel) {}
            Button(studioText("继续")) { openAI() }
        } message: {
            Text(studioText("将替换助手中的资源或日志。切换资源会清除未保存的对话。"))
        }
        .alert(studioText("开始新一轮排查？"), isPresented: Binding(get: { nextFailure != nil }, set: { if !$0 { nextFailure = nil } }),
               presenting: nextFailure) { failure in
            Button(studioText("取消"), role: .cancel) {}
            Button(studioText("开始排查")) { session.investigate(failure, in: workspace) }
        } message: { failure in
            Text(studioText("保留本轮摘要，重新采集 \(failure.pod.name) 的证据。已提交的变更不会撤销。"))
        }
        .onChange(of: session.log?.capturedAt) {
            includeLog = false
            logExpanded = false
        }
        .fileExporter(isPresented: $exporting, document: AIDiagnosisReport(text: session.report),
                      contentType: AIDiagnosisReport.contentType, defaultFilename: exit.title) { result in
            if case .failure = result { exportFailed = true }
        }
    }

    private func warning(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func primary(_ title: String, _ icon: String, _ id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).frame(maxWidth: .infinity).padding(.vertical, 3)
        }
        .buttonStyle(.borderedProminent)
        .accessibilityIdentifier(id)
    }

    @ViewBuilder private var diagnose: some View {
        if !session.previousRounds.isEmpty {
            DisclosureGroup(studioText("排障复盘")) {
                Text(verbatim: session.previousRounds.joined(separator: "\n\n")).font(.caption).textSelection(.enabled)
            }
        }
        if let details = session.findings, details.containers.count > 1 {
            Picker(studioText("故障容器"), selection: Binding(get: { exit.container }, set: { session.refresh(container: $0) })) {
                ForEach(details.containers, id: \.self) { Text(verbatim: $0) }
            }
        }
        VStack(alignment: .leading, spacing: 6) {
            if exit.kind == .crash || exit.kind == .memory {
                Text(studioText("故障快照 · 重启 \(exit.restarts) 次 · 退出码 \(exit.code.map(String.init) ?? "—")"))
                    .fontWeight(.semibold)
                if let time = exit.finished { Text(verbatim: time).font(.caption).foregroundStyle(.secondary) }
            }
            if let details = session.findings {
                if exit.kind == .memory { Text(verbatim: details.resources).fontWeight(.medium) }
                if exit.kind == .image { Text(verbatim: details.image).font(.callout.monospaced()) }
            }
            Text(exit.kind.guidance)
            if let hint = session.findings?.hint { Text(hint).fontWeight(.medium) }
        }
        .textSelection(.enabled)
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.09), in: .rect(cornerRadius: 9))
        if let comparison = session.comparison, !isCrashLoop {
            Text(comparison.summary).textSelection(.enabled)
        } else if let notice = session.contextNotice { warning(notice) }

        if let details = session.findings, exit.kind == .crash && !details.probes.isEmpty {
            DisclosureGroup(studioText("探针设置")) {
                ForEach(details.probes, id: \.self) { Text(verbatim: $0).font(.caption.monospaced()) }
            }
        }
        if let event = session.findings?.event {
            DisclosureGroup(studioText("相关 Pod 事件")) {
                Text(verbatim: event).font(.caption).textSelection(.enabled)
            }
        }

        if session.nextCheck == .previousLog {
            primary(PodCheck.previousLog.title, "clock.arrow.circlepath", "crashReadLog", action: readLog)
            #if DESKTOP_GUI_REGRESSION
                .background { DesktopGUIRegression.probe(.crashRead, action: readLog) }
            #endif
        } else if session.comparison != nil {
            primary(PodCheck.compare.title, "arrow.left.arrow.right", "crashCompare") { session.step = .compare }
        } else if session.findings != nil {
            primary(studioText("查看处理建议"), "list.bullet", "crashPlan") { session.step = .plan }
        }

        if let log = session.log {
            DisclosureGroup(studioText("日志片段 · 已截取并脱敏"), isExpanded: $logExpanded) {
                excerpt(log)
            }
        }
        if isCrashLoop, session.findings != nil { evidenceReview(session.evidence) }
        if let old = session.previouslyRead, let previous = old.exit, previous.container == exit.container {
            DisclosureGroup(studioText("历史日志 · \(previous.container) · \(previous.finished)")) {
                excerpt(old)
            }
        }
        if exit.previous != nil {
            DisclosureGroup(studioText("为什么看上次日志？")) {
                Text(studioText("当前实例可能还没启动。--previous 读取同一容器前一个实例的输出。"))
                Text(verbatim: "kubectl --context=\(Shell.quote(scope.connection.context.name)) -n \(Shell.quote(scope.pod.namespace)) logs \(Shell.quote(scope.pod.name)) -c \(Shell.quote(exit.container)) --previous --tail=100 --timestamps")
                    .font(.caption.monospaced()).textSelection(.enabled)
            }
        } else if exit.kind == .crash {
            Text(studioText("退出记录不完整，无法安全关联上次日志。请先核对 Pod 事件。")).font(.caption)
        }
        VStack(alignment: .leading, spacing: 6) {
            Button(PodCheck.events.title) { session.showEvents(in: workspace) }
            if exit.previous != nil && session.nextCheck != .previousLog {
                Button(PodCheck.previousLog.title, action: readLog)
            } else if session.nextCheck == .previousLog {
                Button(session.comparison != nil ? PodCheck.compare.title : studioText("查看处理建议")) {
                    session.step = session.comparison != nil ? .compare : .plan
                }
            }
        }.buttonStyle(.link)
        if workspace.shows(.aiAssistant) { aiReview }
        external
    }

    private func readLog() {
        session.collectLog(strict: assistant.strictPrivacy(for: scope.connection))
    }

    private func evidenceReview(_ evidence: CrashLoopEvidence) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(studioText("已确认事实"), systemImage: "checkmark.circle")
                .font(.callout.bold()).foregroundStyle(Color.accentColor)
                .accessibilityIdentifier("crashFacts")
                #if DESKTOP_GUI_REGRESSION
                .background { DesktopGUIRegression.probe(.crashFacts, message: evidence.facts.joined(separator: "\n")) }
                #endif
            if let date = session.comparison?.capturedAt {
                Text(studioText("修订快照 · \(date.ISO8601Format())")).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(Array(evidence.facts.enumerated()), id: \.offset) { entry in
                Text(verbatim: entry.element).textSelection(.enabled)
            }
            Divider()
            Label(studioText("可能原因"), systemImage: "questionmark.circle")
                .font(.callout.bold()).accessibilityIdentifier("crashHypotheses")
            if evidence.hypotheses.isEmpty {
                Text(studioText("当前证据不足，暂不能判断根因。")).foregroundStyle(.secondary)
            }
            ForEach(evidence.hypotheses) { cause in
                causeRow(cause)
            }
            if !evidence.hypotheses.isEmpty {
                Text(studioText("确认仅记录你的判断，不会执行变更。更新证据后需重新确认。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            Label(studioText("缺失证据"), systemImage: "magnifyingglass")
                .font(.callout.bold()).accessibilityIdentifier("crashMissing")
                #if DESKTOP_GUI_REGRESSION
                .background { DesktopGUIRegression.probe(.crashMissing, message: evidence.missing.joined(separator: "\n")) }
                #endif
            if evidence.missing.isEmpty {
                Text(studioText("本轮检查没有发现证据缺口。")).foregroundStyle(.secondary)
            }
            ForEach(Array(evidence.missing.enumerated()), id: \.offset) { entry in
                Text(verbatim: entry.element).textSelection(.enabled)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: .rect(cornerRadius: 9))
    }

    private func causeRow(_ cause: CrashLoopEvidence.Hypothesis) -> some View {
        let selected = session.confirmedHypothesis == cause
        let toggle: () -> Void = { session.confirmCause(selected ? nil : cause) }
        return VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: cause.title).fontWeight(.medium).textSelection(.enabled)
            Text(verbatim: cause.support).font(.caption).textSelection(.enabled)
            if selected {
                Label(studioText("你已确认此根因"), systemImage: "person.crop.circle.badge.checkmark")
                    .font(.caption.bold()).foregroundStyle(Color.accentColor)
            }
            Button(selected ? studioText("撤销确认") : studioText("我已核实此根因"), action: toggle)
                .disabled(!selected && (session.confirmedHypothesis != nil || session.confirmedCause != .unknown))
                .accessibilityHint(Text(verbatim: cause.title))
                .accessibilityIdentifier("crashConfirmCause.\(cause.id)")
                #if DESKTOP_GUI_REGRESSION
                .background {
                    DesktopGUIRegression.probe(.crashCause(cause.id), message: selected ? "confirmed" : "pending", action: toggle)
                }
                #endif
        }
    }

    @ViewBuilder private var confirmedCause: some View {
        if isCrashLoop, let cause = session.confirmedHypothesis {
            Label(studioText("你已确认此根因"), systemImage: "person.crop.circle.badge.checkmark")
                .font(.caption.bold()).foregroundStyle(Color.accentColor)
            Text(verbatim: cause.title).textSelection(.enabled)
        }
    }

    private func excerpt(_ log: AILogEvidence) -> some View {
        Text(verbatim: log.evidence.text).font(.caption.monospaced()).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func openAI() {
        guard workspace.crashLoop === session, workspace.matches(scope.connection, workbench: workbench),
              workspace.shows(.aiAssistant), workspace.namespace == scope.workspaceNamespace,
              workspace.inventoryAccess.authenticationIssue == nil, assistant.phase == .idle else { return }
        let result = assistant.open(scope, log: includeLog ? session.log : nil, comparison: session.comparison)
        if result == .capacity { workspace.showAssistant(); return }
        guard result.opened, assistant.scope == scope else { return }
        workspace.showAssistant()
        assistant.page = .evidence
    }

    private var timeline: some View {
        let events = session.timeline
        return VStack(alignment: .leading, spacing: 8) {
            Button { timelineExpanded.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: timelineExpanded ? "chevron.down" : "chevron.right").frame(width: 12)
                    Label(studioText("故障时间线"), systemImage: "clock.arrow.circlepath")
                    Text(verbatim: String(events.entries.count)).monospacedDigit()
                    Spacer(minLength: 0)
                    if let recent = events.entries.last {
                        Text(recent.at, format: .dateTime.hour().minute().second())
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                .font(.caption.weight(.medium)).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("crashTimeline")
            #if DESKTOP_GUI_REGRESSION
            .background {
                DesktopGUIRegression.probe(.crashTimeline, message: timelineExpanded ? "expanded" : "collapsed") {
                    timelineExpanded.toggle()
                }
            }
            #endif
            if timelineExpanded {
                ForEach(events.entries.reversed()) { item in
                    HStack(alignment: .top, spacing: 7) {
                        Image(systemName: item.symbol).frame(width: 16).foregroundStyle(tint(item.kind))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 4) {
                                Text(item.at, format: .dateTime.month(.twoDigits).day().hour().minute().second())
                                    .monospacedDigit().help(item.at.ISO8601Format())
                                Text(verbatim: item.source)
                                if events.round > 1 { Text(verbatim: "#\(item.round)") }
                            }.foregroundStyle(.secondary)
                            Text(verbatim: item.title).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        }
                    }
                    .font(.caption)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("crashTimeline.\(item.id)")
                }
                if events.truncated { Text(studioText("部分早期记录已省略。")).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .padding(8).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 7))
    }

    private func tint(_ kind: CrashLoopTimeline.Kind) -> Color {
        switch kind {
        case .exit, .businessFailed, .uncertain: .red
        case .reset, .warning, .withdrawn, .interrupted: .orange
        case .stable, .businessPassed: .green
        default: .accentColor
        }
    }

    @ViewBuilder private var aiReview: some View {
        Divider()
        if session.log != nil {
            Toggle(studioText("附加上次日志到 AI 预览"), isOn: $includeLog).toggleStyle(.checkbox)
        }
        Button {
            if let previous = assistant.scope, previous != scope || assistant.expired ||
                assistant.log?.capturedAt != (includeLog ? session.log?.capturedAt : nil) && assistant.log != nil {
                confirmReplace = true
            } else { openAI() }
        } label: {
            Label(studioText("预览 AI 诊断请求"), systemImage: "sparkles")
        }.disabled(assistant.phase != .idle).accessibilityIdentifier("crashAI")
        Text(studioText("在底部助手核对证据和发送目标后再发送。配置差异仅在本地显示。"))
            .foregroundStyle(.secondary).font(.caption)
        if assistant.scope == scope, !assistant.expired, let turn = assistant.turns.last,
           turn.input.capturedAt >= session.started {
            Label(studioText("AI 诊断"), systemImage: "sparkles").fontWeight(.medium)
            Text(turn.input.capturedAt, style: .time).font(.caption)
            EvidenceExpiryView(turn: turn) { now in
                if let check = session.crossCheck(turn, assistant: assistant, now: now) {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(studioText("证据核对"), systemImage: "checklist").fontWeight(.medium)
                        Text(verbatim: check.report).monospacedDigit()
                        if let conflict = check.items.first(where: { $0.verdict == .conflict }) {
                            Label(conflict.reason, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                        } else if check.items.contains(where: { $0.verdict == .stale }) {
                            Label(studioText("结论来自较早的证据"), systemImage: "clock").foregroundStyle(.orange)
                        }
                    }.font(.caption)
                } else if turn.historical || assistant.snapshot?.failure != exit || assistant.isStale ||
                            assistant.snapshot?.capturedAt != turn.input.capturedAt ||
                            (session.comparison?.capturedAt ?? session.started) > turn.input.capturedAt ||
                            (turn.input.logCapturedAt != nil && turn.input.logCapturedAt != session.log?.capturedAt) {
                    warning(studioText("结论来自较早的证据"))
                }
            }
            Text(verbatim: turn.diagnosis.summary).textSelection(.enabled)
            if let missing = turn.diagnosis.missingInformation { warning(missing) }
            Button(studioText("查看对话与引用")) {
                guard workspace.crashLoop === session, workspace.matches(scope.connection, workbench: workbench),
                      let source = assistant.sessions.first(where: { $0.scope == scope && $0.turns.contains(where: { $0.id == turn.id }) })
                else { return }
                assistant.select(source)
                guard assistant.current === source else { return }
                workspace.showAssistant()
                assistant.page = .conversation
            }.buttonStyle(.link)
        }
    }

    @ViewBuilder private var compare: some View {
        if let c = session.comparison {
            confirmedCause
            Text(c.summary)
            Text(c.capturedAt, style: .time).font(.caption).foregroundStyle(.secondary)
            if let old = c.previous, let revision = c.previousRevision {
                LabeledContent(studioText("修订 \(revision)"), value: old.image)
                LabeledContent(studioText("修订 \(c.revision)"), value: c.current.image)
                if exit.kind == .memory {
                    Text(studioText("内存限制 \(old.memoryLimit ?? "—") → \(c.current.memoryLimit ?? "—")"))
                }
                if exit.kind == .crash || exit.kind == .configuration {
                    if !c.removed.isEmpty {
                        let supported = session.supportedReferences
                        Text(studioText("已移除的直接引用")).fontWeight(.semibold)
                        ForEach(c.removed, id: \.variable) { ref in
                            if exit.kind == .crash, supported.contains(ref) {
                                Label(studioText("日志与修订差异均指向缺失的配置引用，仍需验证。"), systemImage: "link")
                                    .font(.caption).foregroundStyle(Color.accentColor)
                            }
                            Text(verbatim: ref.description).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                    if c.current.hasImports || old.hasImports {
                        warning(studioText("存在 envFrom，请手动核对导入项和覆盖顺序。"))
                    }
                }
                Text(studioText("上一修订的就绪数仅代表本次采样，不能证明历史稳定性。")).font(.caption)
            } else { warning(studioText("没有可比较的上一修订或同名容器。")) }
            primary(studioText("查看处理方案"), "list.bullet", "crashPlan") { session.step = .plan }
        }
        Button(studioText("返回诊断")) { session.step = .diagnose }
    }

    @ViewBuilder private var plan: some View {
        confirmedCause
        Text(exit.kind.action).fontWeight(.medium)
        if exit.kind == .crash {
            DisclosureGroup(studioText("为什么不直接重启？")) {
                Text(studioText("容器已在自动重试。先核对启动错误、配置、探针和资源限制。删除 Pod 可能丢失上次日志，新副本仍会使用原模板。"))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        if let hint = session.findings?.hint { Text(hint) }
        if exit.kind == .memory, let details = session.findings { Text(verbatim: details.resources) }
        if let c = session.comparison, c.onCurrent {
            Text(studioText("修改将影响整个 Deployment。若使用 GitOps，请优先更新配置源。"))
            if writable {
                if !session.supportedReferences.isEmpty {
                    Text(studioText("请确认应用仍需该变量，并核对引用的来源和键。未读取 Secret 值。"))
                    ForEach(session.supportedReferences, id: \.variable) { ref in
                        Text(verbatim: ref.description).font(.caption.monospaced()).textSelection(.enabled)
                        Button(studioText("补回 \(ref.variable) 并预览 YAML…")) {
                            session.present(workspace, workbench: workbench, reference: ref)
                        }.accessibilityIdentifier("crashRestoreRef")
                    }
                }
                Button(studioText("编辑 Deployment YAML…")) { session.present(workspace, workbench: workbench) }
                if c.previous != nil, let previous = c.previousRevision {
                    Divider()
                    Text(studioText("上一修订的就绪数仅代表本次采样，不能证明历史稳定性。"))
                    Text(studioText("回滚会替换 Pod 模板，外部配置和数据库不会随之恢复。请先核对兼容性。"))
                    Button(studioText("预览回滚至修订 \(previous)…")) {
                        session.present(workspace, workbench: workbench, rollback: true)
                    }.accessibilityIdentifier("crashRollback")
                }
            } else { warning(studioText("当前环境只读或已发生变化，无法提交变更。")) }
        } else {
            warning(studioText("无法确认故障属于当前修订。请从配置源检查启动参数、资源限制和依赖。"))
        }
        external
        Button(studioText("返回诊断")) { session.step = .diagnose }
    }

    private var external: some View {
        Button(studioText("已在其他地方处理，验证恢复")) { session.verify() }
            .buttonStyle(.link).accessibilityIdentifier("crashExternal")
    }

    @ViewBuilder private var submitted: some View {
        if let operation = session.operation {
            Text(operation).fontWeight(.semibold)
            if session.unverified { warning(studioText("变更回执不确定，请单独核对。")) }
            else { Text(studioText("变更已提交，恢复状态待验证。")) }
        }
        Text(studioText("约每 15 秒读取一次，连续就绪且重启不增加满 5 分钟后通过。最多观察 15 分钟。"))
        if session.failures.contains(where: { $0.kind != exit.kind }) {
            Text(studioText("开始新一轮排查？")).fontWeight(.medium)
            failureLinks
            Button(studioText("重新观察")) { session.verify() }
        } else {
            primary(studioText("开始验证恢复"), "waveform.path.ecg", "crashVerify") { session.verify() }
            failureLinks
        }
        if session.operation == nil { Button(studioText("返回诊断")) { session.step = .diagnose } }
    }

    @ViewBuilder private var failureLinks: some View {
        ForEach(session.failures.prefix(5), id: \.pod) { failure in
            Button { nextFailure = failure } label: {
                Label(failure.pod.name + " / " + failure.container + " · " + failure.title, systemImage: "stethoscope")
                    .multilineTextAlignment(.leading)
            }
            .buttonStyle(.link)
        }
    }

    @ViewBuilder private var verifying: some View {
        Label(studioText("正在验证恢复"), systemImage: "waveform.path.ecg").font(.headline)
        if let sample = session.observation.last {
            if let revision = sample.revision { Text(studioText("修订 \(revision)")) }
            Text(studioText("就绪 \(sample.readyCount)/\(sample.desired)"))
            if !sample.healthy { warning(studioText("等待目标副本全部就绪并可用。")) }
            failureLinks
        }
        ProgressView(value: Double(session.observation.seconds), total: Double(CrashObservation.duration))
        Text(studioText("连续稳定 \(session.observation.seconds) / 300 秒")).monospacedDigit()
        if let reason = session.resetReason { Text(reason).font(.caption) }
        if let last = session.lastSampleAt {
            LabeledContent(studioText("最近检查")) { Text(last, style: .time) }.font(.caption)
        }
        Text(studioText("副本替换、重启或采样中断会重新计时。收起面板后继续观察。")).foregroundStyle(.secondary)
        Button(studioText("停止观察")) { session.cancel() }.accessibilityIdentifier("crashStop")
    }

    @ViewBuilder private var recovered: some View {
        if session.issue == nil {
            Label(session.target == nil ? studioText("原 Pod 已稳定") : studioText("工作负载已稳定"),
                  systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.headline)
        } else {
            Text(studioText("最近一次通过稳定性验证的时间")).foregroundStyle(.secondary)
        }
        if let date = session.recoveredAt { Text(date, style: .time) }
        Button(studioText("核对 Service 就绪端点")) { session.inspectEndpoints() }
        if !session.endpoints.isEmpty {
            Text(studioText("仅统计明确就绪、未终止且 UID 匹配的端点。覆盖率不能证明业务可用。"))
                .font(.caption).foregroundStyle(.secondary)
        }
        ForEach(session.endpoints, id: \.self) { line in Text(line).font(.caption) }
        Divider()
        if session.business == .failed {
            warning(studioText("业务验证失败。请继续检查 Service、网关和依赖后重试。"))
        }
        Text(studioText("请在业务端实际验证。此处仅记录你的判断，不发送业务请求。"))
        primary(studioText("我已确认业务恢复"), "checkmark.circle", "crashConfirm") { session.recordBusiness(.passed) }
        Button(studioText("业务仍异常")) { session.recordBusiness(.failed) }
        if session.business == .failed {
            Button(studioText("记录业务异常并复盘")) { session.step = .report }
        } else {
            Button(studioText("业务未验证，先复盘")) { session.recordBusiness(.unknown) }
        }
        Button(studioText("重新观察")) { session.verify() }
    }

    @ViewBuilder private var report: some View {
        Text(studioText("排障复盘")).font(.headline)
        if isCrashLoop {
            confirmedCause
            DisclosureGroup(studioText("复核本地证据与根因")) {
                evidenceReview(session.evidence)
            }
        }
        if session.confirmedHypothesis == nil {
            Picker(studioText("我已核实的原因"), selection: $session.confirmedCause) {
                ForEach(CrashLoopCase.Cause.allCases, id: \.self) { cause in
                    Text(cause.label).tag(cause)
                }
            }
        } else {
            Button(studioText("撤销确认")) { session.confirmCause(nil) }
                .accessibilityIdentifier("crashWithdrawCause")
        }
        Text(verbatim: session.report).textSelection(.enabled).id("reportPreview")

        primary(studioText("导出复盘…"), "square.and.arrow.up", "crashExport") {
            exportFailed = false
            exporting = true
        }
        Button(studioText("返回业务验证")) { session.step = .recovered }
    }
}
