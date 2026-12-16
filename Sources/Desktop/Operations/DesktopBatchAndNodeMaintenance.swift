import SwiftUI

struct MaintenanceScopeHeader: View {
    let title: String
    let context: String
    let scope: String
    let resource: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            LabeledContent("Context", value: context)
            LabeledContent("Namespace", value: scope)
            if let resource { LabeledContent(studioText("资源"), value: resource) }
        }
    }
}

struct DesktopBatchSheet: View {
    let request: BatchResourceRequest
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [Entry] = []
    @State private var preparing = true
    @State private var running = false
    @State private var finished = false
    @State private var verifying = Set<DesktopResourceReference>()

    private struct Entry: Identifiable {
        let reference: DesktopResourceReference
        var status: Status = .checking
        var jobName: String?
        var id: DesktopResourceReference { reference }
    }

    private enum Status {
        case checking, ready(BatchPreparedItem), blocked(String), running, submitted(String), verified(String)
        case unverified(String), failed(String), skipped(String)

        var label: String {
            switch self {
            case .checking: studioText("正在核对…")
            case .ready(.resource(_, let preview)):
                if let name = preview.jobName { studioText("将创建 Job") + " · " + name }
                else { studioText("待确认") + " · " + studioText("资源版本") + " " + preview.identity.version }
            case .ready(.restart(_, let preview)):
                studioText("待确认") + " · " + studioText("资源版本") + " " + preview.version
            case .running: studioText("正在提交…")
            case .submitted(let detail): detail + " · " + studioText("等待核实")
            case .verified(let detail): studioText("已核实") + " · " + detail
            case .unverified(let detail): studioText("待核实") + " · " + detail
            case .failed(let detail): studioText("失败") + " · " + detail
            case .blocked(let detail), .skipped(let detail): studioText("已跳过") + " · " + detail
            }
        }

        var icon: String {
            switch self {
            case .checking, .running: "clock"
            case .ready: "circle"
            case .blocked: "nosign"
            case .submitted: "paperplane"
            case .verified: "checkmark.circle.fill"
            case .unverified: "exclamationmark.triangle"
            case .failed: "exclamationmark.circle"
            case .skipped: "forward.end"
            }
        }

        var color: Color {
            switch self {
            case .blocked, .unverified, .failed: .orange
            case .submitted: .blue
            case .verified: .green
            default: .secondary
            }
        }

        var ready: Bool { if case .ready = self { return true }; return false }
        var submitted: Bool { if case .submitted = self { return true }; return false }
        var verified: Bool { if case .verified = self { return true }; return false }
        var failed: Bool { if case .failed = self { return true }; return false }
        var unverified: Bool { if case .unverified = self { return true }; return false }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(request.action.title).font(.headline)
                Spacer()
                Text(studioText("候选目标") + " " + request.resources.count.formatted())
                    .monospacedDigit()
                    .accessibilityIdentifier(request.action == .delete ? "desktopBatchDeleteTargetCount" : "desktopBatchTargetCount")
            }
            Text([request.connection.context.name, request.namespace.title].joined(separator: " / "))
                .font(.callout.monospaced()).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                .help(request.connection.context.name + " / " + request.namespace.title)
            if let issue = resultIssue {
                Label(issue, systemImage: "lock").foregroundStyle(.orange)
            }
            if finished {
                Text(summary)
                    .font(.headline).accessibilityIdentifier("desktopBatchResult")
            } else {
                if !request.hiddenResources.isEmpty {
                    Label(studioText("含 \(request.hiddenResources.count.formatted()) 项隐藏资源"), systemImage: "eye.slash")
                        .foregroundStyle(.orange).accessibilityIdentifier("desktopBatchHiddenTargets")
                }
                if request.excludedParentCount > 0 {
                    Text(studioText("不含 \(request.excludedParentCount.formatted()) 个仅用于分组的父计划。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            List {
                if !finished {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(studioText("逐项核对并提交。单项失败会保留结果，其余获准目标继续处理。"))
                        if request.action == .delete {
                            Text(studioText("集群将按普通删除流程处理这些资源及其依赖对象。"))
                        } else if request.action == .resume {
                            Text(studioText("恢复后，集群可能立即补跑符合条件的错过任务。"))
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary).padding(.vertical, 4)
                }
                ForEach(entries) { entry in entryView(entry) }
            }
            .frame(minHeight: 135)
            HStack {
                Spacer()
                if preparing || running { ProgressView().controlSize(.small) }
                Button(finished ? studioText("完成") : studioText("取消")) { dismiss() }
                    .keyboardShortcut(.cancelAction).disabled(running)
                if !finished {
                    let ready = entries.filter(\.status.ready).map(\.reference)
                    let title = running ? studioText("正在提交…") : preparing ? studioText("正在核对…")
                        : request.action.confirmationTitle(for: ready)
                    Button(title, role: request.action == .delete ? .destructive : nil) { submit() }
                        .buttonStyle(.borderedProminent)
                        .disabled(preparing || running || ready.isEmpty || resultIssue != nil)
                        .accessibilityIdentifier("desktopBatchConfirm")
                }
            }
        }
        .padding(16).frame(minWidth: 440, idealWidth: 560, minHeight: 340, idealHeight: 430)
        .interactiveDismissDisabled(running)
        .task { await prepare() }
    }

    private var summary: String {
        let submitted = entries.count(where: { $0.status.submitted })
        let verified = entries.count(where: { $0.status.verified })
        let failed = entries.count(where: { $0.status.failed })
        let unverified = entries.count(where: { $0.status.unverified })
        let skipped = entries.count - submitted - verified - failed - unverified
        return [(studioText("已提交"), submitted), (studioText("已核实"), verified),
                (studioText("待核实"), unverified), (studioText("失败"), failed), (studioText("已跳过"), skipped)]
            .filter { $0.1 > 0 }.map { $0.0 + " " + $0.1.formatted() }.joined(separator: " · ")
    }

    private func entryView(_ entry: Entry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text([entry.reference.namespace, entry.reference.kind.objectKind + "/" + entry.reference.name]
                .filter { !$0.isEmpty }.joined(separator: " / "))
                .font(.callout.monospaced()).textSelection(.enabled)
            if request.hiddenResources.contains(entry.reference) {
                Label(studioText("筛选或折叠隐藏的标记"), systemImage: "eye.slash")
                    .font(.caption).foregroundStyle(.orange)
            }
            Label(entry.status.label, systemImage: entry.status.icon)
                .font(.caption).foregroundStyle(entry.status.color).textSelection(.enabled)
            if finished, entry.status.unverified, let name = entry.jobName {
                Text("Job/" + name).font(.caption.monospaced()).textSelection(.enabled)
                Button(studioText("核对原 Job")) { verifyJob(name, for: entry.reference) }
                    .controlSize(.small)
                    .disabled(verifying.contains(entry.reference) || !sameScope)
                    .accessibilityIdentifier("desktopBatchVerifyJob")
            }
        }
        .padding(.vertical, 3)
    }

    private func verifyJob(_ name: String, for source: DesktopResourceReference) {
        guard let index = entries.firstIndex(where: { $0.id == source }),
              verifying.insert(source).inserted else { return }
        Task {
            defer { verifying.remove(source) }
            do {
                guard sameScope else { throw ResourceMutationFailure.changedScope }
                let reference = DesktopResourceReference(kind: .jobs, name: name, namespace: source.namespace, uid: nil)
                let job = try await DesktopResourceReader.row(reference, in: request.connection)
                guard sameScope else { throw ResourceMutationFailure.changedScope }
                guard ResourceMutations.matchesManualJob(job, name: name, owner: source)
                else { throw ResourceMutationFailure.targetChanged }
                workbench.batchLogArchive.registerManualJob(job, cron: source, connection: request.connection)
                let detail = studioText("已创建 Job \(name)")
                entries[index].status = .verified(detail)
                record(.init(connection: request.connection, resource: source), detail: detail, outcome: .succeeded)
            } catch {
                entries[index].status = .unverified(error.localizedDescription)
            }
        }
    }

    private var resultIssue: String? {
        do { try validate(); return nil }
        catch { return error.localizedDescription }
    }

    private var sameScope: Bool {
        workspace.dialogs.batchRequest?.id == request.id && workspace.namespace == request.namespace
            && workspace.matches(request.connection, workbench: workbench)
    }

    private func validate() throws {
        guard !workbench.isReadOnly(request.connection) else { throw ConfigurationFailure.readOnly }
        guard sameScope else { throw ResourceMutationFailure.changedScope }
    }

    private func prepare() async {
        entries = request.resources.map { Entry(reference: $0) }
        defer { preparing = false }
        for index in entries.indices {
            do {
                try validate()
                let item = try await BatchResourceOperations.prepare(entries[index].reference, request: request)
                try Task.checkCancellation()
                if case .resource(_, let preview) = item { entries[index].jobName = preview.jobName }
                entries[index].status = .ready(item)
            } catch is CancellationError { return }
            catch {
                entries[index].status = .blocked(error.localizedDescription)
            }
        }
    }

    private func submit() {
        guard !preparing, !running, !finished, resultIssue == nil else { return }
        running = true
        Task {
            for index in entries.indices {
                let target = MaintenanceTarget(connection: request.connection, resource: entries[index].reference)
                if case .ready(let item) = entries[index].status {
                    entries[index].status = .running
                    do {
                        let detail = try await BatchResourceOperations.execute(item, onCreatedJob: { job, source in
                            workbench.batchLogArchive.registerManualJob(job, cron: source.resource, connection: source.connection)
                        }, validate: validate)
                        let outcome = request.action.acceptedOutcome
                        entries[index].status = outcome == .submitted ? .submitted(detail) : .verified(detail)
                        record(target, detail: detail, outcome: outcome)
                    } catch {
                        let outcome = BatchAction.failureOutcome(error)
                        let detail = error.localizedDescription
                        switch outcome {
                        case .skipped: entries[index].status = .skipped(detail)
                        case .attention: entries[index].status = .unverified(detail)
                        default: entries[index].status = .failed(detail)
                        }
                        let job = outcome == .skipped ? "" : entries[index].jobName.map { "Job/" + $0 + " · " } ?? ""
                        record(target, detail: job + detail, outcome: outcome)
                    }
                }
            }
            running = false
            finished = true
            workspace.setBatchMode(false)
            if let resource = request.resources.first {
                workspace.maintenance.workloadChanged.send(.init(connection: request.connection, resource: resource))
            }
            workspace.showSessions(.activity)
        }
    }

    private func record(_ target: MaintenanceTarget, detail: String, outcome: MaintenanceRecord.Outcome) {
        workspace.maintenance.record(request.action.title, target: target,
            detail: detail.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? detail, outcome: outcome)
    }
}

struct DesktopNodeMaintenanceSheet: View {
    let request: NodeMaintenanceRequest
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var preview: NodeMaintenancePreview?
    @State private var problem: String?
    @State private var submitting = false
    @State private var attempt = 0
    @State private var stale = false

    private var target: MaintenanceTarget { request.target }
    private var action: NodeMaintenanceAction { request.action }

    private var canConfirm: Bool {
        guard let preview, !submitting, !stale, (try? validate()) != nil else { return false }
        switch action {
        case .cordon: return !preview.isCordoned
        case .uncordon: return preview.isCordoned
        case .drain: return !preview.pods.contains(where: { $0.disposition.isBlocked })
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MaintenanceScopeHeader(title: action.title, context: target.connection.context.name,
                                   scope: studioText("集群级"), resource: target.argument)
            if workbench.isReadOnly(target.connection) {
                Label(studioText("此 Context 已启用只读模式。"), systemImage: "lock").foregroundStyle(.secondary)
            }
            if let problem { Text(problem).foregroundStyle(.red).textSelection(.enabled)
                .accessibilityIdentifier("desktopNodeMaintenanceError") }
            if let preview {
                LabeledContent(studioText("资源版本"), value: preview.version)
                LabeledContent(studioText("节点调度"), value: preview.isCordoned ? studioText("已禁止节点调度") : studioText("允许调度"))
                if action == .drain { drainPreview(preview.pods) }
            } else if problem == nil { ProgressView(studioText("正在核对资源与权限…")).controlSize(.small) }
            HStack {
                if stale {
                    Button(studioText("重新读取并核对")) { attempt += 1 }.disabled(submitting)
                }
                Spacer()
                if submitting { ProgressView().controlSize(.small) }
                Button(studioText("取消")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(submitting)
                Button(action == .drain ? studioText("确认排空节点") : studioText("确认 \(action.title)"),
                       role: action == .drain ? .destructive : nil) { submit() }
                    .buttonStyle(.borderedProminent).disabled(!canConfirm)
                    .tint(action == .drain ? Color(red: 0.68, green: 0.13, blue: 0.23) : Color.accentColor)
                    .accessibilityIdentifier("desktopNodeConfirm")
            }
        }
        .padding(20).frame(minWidth: 510)
        .interactiveDismissDisabled(submitting)
        .task(id: attempt) { await load() }
    }

    private func drainPreview(_ pods: [DrainPod]) -> some View {
        let palette = WorkbenchPalette(scheme: scheme)
        return VStack(alignment: .leading, spacing: 7) {
            Text(studioText("先禁止调度，再通过 Eviction 请求驱逐 Pod。DaemonSet 和静态 Pod 会保留。"))
                .font(.caption).foregroundStyle(.secondary)
            if pods.isEmpty { Text(studioText("此节点上没有 Pod")).font(.callout) }
            else {
                let blocked = pods.count { $0.disposition.isBlocked }
                let planned = pods.count { $0.disposition == .evict }
                let terminating = pods.count { $0.disposition == .terminating }
                let retained = pods.count - blocked - planned - terminating
                HStack(spacing: 8) {
                    drainCount(studioText("将请求驱逐"), planned, color: palette.warning)
                    drainCount(studioText("保留"), retained, color: palette.reference)
                    if terminating > 0 { drainCount(studioText("正在终止"), terminating, color: palette.muted) }
                    if blocked > 0 { drainCount(studioText("阻塞"), blocked, color: palette.critical) }
                }
                List(pods) { pod in
                    VStack(alignment: .leading) {
                        Text(pod.title).font(.callout.monospaced())
                        Text(pod.disposition.title).font(.caption)
                            .foregroundStyle(pod.disposition.isBlocked ? .orange : .secondary)
                    }
                }
                .frame(height: min(240, max(56, CGFloat(pods.count) * 44 + 8)))
            }
        }
    }

    private func drainCount(_ title: String, _ count: Int, color: Color) -> some View {
        Text(title + " " + count.formatted())
            .font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(color)
            .padding(.horizontal, 5).padding(.vertical, 3)
            .background(color.opacity(0.12), in: .rect(cornerRadius: 4))
    }

    private func validate() throws {
        guard !workbench.isReadOnly(target.connection) else { throw ConfigurationFailure.readOnly }
        guard workspace.dialogs.nodeMaintenance?.id == request.id, workspace.matches(target.connection, workbench: workbench) else {
            throw ResourceMutationFailure.changedScope
        }
    }

    private func load() async {
        preview = nil
        problem = nil
        stale = false
        do {
            try validate()
            let result = try await NodeMaintenance.prepare(request)
            try Task.checkCancellation()
            try validate()
            preview = result
        } catch is CancellationError { return }
        catch { fail(error) }
    }

    private func submit() {
        guard let preview, canConfirm else { return }
        submitting = true
        Task {
            defer { submitting = false }
            do {
                let detail = try await NodeMaintenance.execute(request, preview: preview, validate: validate)
                workspace.maintenance.record(action.title, target: target, detail: detail, failed: false)
                workspace.maintenance.workloadChanged.send(target)
                workspace.showSessions(.activity)
                dismiss()
            } catch {
                fail(error)
                workspace.maintenance.workloadChanged.send(target)
            }
        }
    }

    private func fail(_ error: any Error) {
        preview = nil
        problem = error.localizedDescription
        stale = true
        workspace.maintenance.record(action.title, target: target, detail: error.localizedDescription, failed: true)
    }
}
