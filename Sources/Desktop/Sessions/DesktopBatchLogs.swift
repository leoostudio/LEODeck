import AppKit
import SwiftUI

struct DesktopCronLogTracking: View {
    @ObservedObject var archive: BatchLogArchive
    let cron: DesktopResourceReference
    let connection: DesktopConnection

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle(studioText("自动跟踪 Pod 日志"), isOn: Binding(
                get: { archive.tracks(cron, connection: connection) },
                set: { archive.setTracking($0, cron: cron, connection: connection) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(cron.uid == nil || !archive.canArchive)
            .accessibilityIdentifier("desktopCronAutoArchive")
            Text(studioText("从下次调度开始保存到本机。LEO Deck 需保持运行并连接集群。关闭跟踪后，正在采集的 Job 会继续。"))
                .font(.caption).foregroundStyle(.secondary)
            if let issue = archive.issue ?? archive.trackingIssue(for: cron, connection: connection) {
                Label(issue, systemImage: "exclamationmark.triangle").font(.caption)
                    .textSelection(.enabled)
            }
        }
    }
}

struct DesktopBatchArchiveIndicator: View {
    @ObservedObject var archive: BatchLogArchive
    let job: DesktopResourceReference
    let connection: DesktopConnection

    var body: some View {
        if let run = archive.run(for: job, connection: connection) {
            Image(systemName: "archivebox")
                .font(.caption2).foregroundStyle(.secondary)
                .help(run.status).accessibilityLabel(run.status)
        }
    }
}

struct DesktopBatchJobArchiveLink: View {
    @ObservedObject var archive: BatchLogArchive
    let job: DesktopResourceReference
    let connection: DesktopConnection
    let open: (UUID) -> Void

    var body: some View {
        if let run = archive.run(for: job, connection: connection) {
            HStack {
                Button { open(run.id) } label: {
                    Label(studioText("查看本地日志"), systemImage: "archivebox")
                }
                .buttonStyle(.link)
                .accessibilityIdentifier("desktopBatchJobLocalLogs")
                Text(run.status).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct DesktopCronArchivedRuns: View {
    @ObservedObject var archive: BatchLogArchive
    let cron: DesktopResourceReference
    let connection: DesktopConnection
    let liveUIDs: Set<String>
    let open: (UUID) -> Void

    var body: some View {
        ForEach(archive.history(for: cron, connection: connection).filter { !liveUIDs.contains($0.jobUID) }) { run in
            Button { open(run.id) } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(run.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                        Text(studioText("本地归档") + " · " + run.status)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "archivebox").foregroundStyle(.secondary)
                }
                .padding(8).background(.quaternary.opacity(0.40), in: .rect(cornerRadius: 6))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}

struct DesktopBatchArchiveBrowser: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var archive: BatchLogArchive
    let scope: DesktopContextKey
    @State private var managing = false

    private var allRuns: [BatchLogRun] {
        archive.runs(scope: scope, namespace: workspace.namespace)
    }

    private var runs: [BatchLogRun] {
        allRuns.matchingArchiveSearch(workspace.batchArchiveSearch)
    }

    private var hasDockedInspector: Bool {
        workspace.isWorkspaceInspectorVisible && !workspace.panes.compactResourceLayout
    }

    private var guidanceState: DesktopInspectorGuidanceState {
        archive.guidanceState(hasRuns: !allRuns.isEmpty, hasMatches: !runs.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(workspace.resourceTitle).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button(studioText("返回集群列表"), action: workspace.closeBatchArchive)
                }
                HStack {
                    TextField(studioText("筛选名称"), text: $workspace.batchArchiveSearch)
                        .textFieldStyle(.roundedBorder)
                    Button(studioText("管理归档")) { managing = true }
                }
                .controlSize(.small)
                Text(studioText("本地归档") + " · " + scope.context + " / " + workspace.namespace.title)
                    .font(.caption).foregroundStyle(.secondary)
                if !allRuns.isEmpty, let issue = archive.issue {
                    Text(issue).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(12)
            Divider()
            if runs.isEmpty {
                if hasDockedInspector {
                    Text(studioText(allRuns.isEmpty ? "暂无本地运行记录" : "没有匹配的运行记录"))
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    DesktopInspectorGuidanceView(guide: .batchArchive, state: guidanceState,
                        stateDetail: guidanceState.batchArchiveRecovery)
                        .padding(12)
                }
            } else {
                if !hasDockedInspector && workspace.batchArchiveSelection == nil {
                    DesktopInspectorGuidanceView(guide: .batchArchive, state: .ready, compact: true)
                        .padding(12)
                }
                Table(runs, selection: Binding(get: { workspace.batchArchiveSelection },
                    set: { workspace.selectBatchArchive($0) })) {
                    TableColumn(studioText("名称")) { run in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(run.name).lineLimit(1).truncationMode(.middle)
                            Text(run.namespace + " · " + (run.manual ? studioText("手动触发") : studioText("定时调度")))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    TableColumn(studioText("执行时间")) { run in
                        Text(run.started, format: .dateTime.month().day().hour().minute())
                    }.width(min: 75, ideal: 105)
                    TableColumn(studioText("归档状态")) { run in
                        Text(run.status).lineLimit(1)
                    }.width(min: 66, ideal: 86)
                }
                .tableStyle(.inset(alternatesRowBackgrounds: false))
                .accessibilityIdentifier("desktopBatchArchiveList")
                .contextMenu(forSelectionType: UUID.self) { ids in
                    if let id = ids.first, ids.count == 1 {
                        Button(studioText("查看详情")) { workspace.selectBatchArchive(id) }
                    }
                } primaryAction: { ids in
                    if let id = ids.first, ids.count == 1 { workspace.selectBatchArchive(id) }
                }
                .onKeyPress(.return) {
                    guard let id = workspace.batchArchiveSelection, runs.contains(where: { $0.id == id }) else {
                        return .ignored
                    }
                    workspace.selectBatchArchive(id)
                    return .handled
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: runs.map(\.id)) { _, ids in
            if let selected = workspace.batchArchiveSelection, !ids.contains(selected) {
                workspace.selectBatchArchive(nil)
            }
        }
        .sheet(isPresented: $managing) { DesktopBatchArchiveManagement(archive: archive) }
    }
}

struct DesktopBatchArchiveInspector: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var archive: BatchLogArchive

    var body: some View {
        let runs = workspace.batchArchiveScope.map { archive.runs(scope: $0, namespace: workspace.namespace) } ?? []
        let matches = runs.matchingArchiveSearch(workspace.batchArchiveSearch)
        if let id = workspace.batchArchiveSelection, matches.contains(where: { $0.id == id }) {
            DesktopBatchArchiveDetail(archive: archive, runID: id).id(id)
        } else {
            let state = archive.guidanceState(hasRuns: !runs.isEmpty, hasMatches: !matches.isEmpty)
            DesktopInspectorGuidanceView(guide: .batchArchive, state: state, stateDetail: state.batchArchiveRecovery)
                .inspectorGuidancePlacement(for: state)
        }
    }
}

private extension Array where Element == BatchLogRun {
    func matchingArchiveSearch(_ search: String) -> Self {
        let query = search.trimmed
        return query.isEmpty ? self : filter { $0.name.localizedStandardContains(query) }
    }
}

private extension BatchLogArchive {
    func guidanceState(hasRuns: Bool, hasMatches: Bool) -> DesktopInspectorGuidanceState {
        if hasRuns { return hasMatches ? .ready : .filtered }
        if let issue { return issueIsPermissionDenied ? .permissionDenied(issue) : .unavailable(issue) }
        return .empty
    }
}

private extension DesktopInspectorGuidanceState {
    var batchArchiveRecovery: String? {
        self == .empty ? studioText("有本地日志归档的运行会显示在这里。") : localReadRecovery
    }
}

extension DesktopInspectorGuidance {
    static var batchArchive: Self {
        .init(title: studioText("选择归档运行"), icon: "archivebox",
              what: studioText("批处理运行归档保留已采集的 Job 日志和运行状态。"),
              can: studioText("按容器查看归档日志，也可以检查采集状态。"),
              start: studioText("从本地归档列表选择一次运行。"))
    }
}

struct DesktopBatchArchiveDetail: View {
    @ObservedObject var archive: BatchLogArchive
    let runID: UUID
    var back: (() -> Void)? = nil
    @State private var streamID: UUID?
    @State private var output = ""
    @State private var readError: String?
    @State private var confirmingDelete = false
    @State private var showCaptureDetails = false

    var body: some View {
        if let run = archive.run(runID) {
            let streams = run.streams
            let stream = streams.first { $0.id == streamID } ?? run.preferredStream
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let back {
                        Button(action: back) { Label(studioText("返回概览"), systemImage: "chevron.left") }
                            .buttonStyle(.link)
                    }
                    Label(run.name, systemImage: "archivebox").font(.headline).textSelection(.enabled)
                    Text(run.context + " / " + run.namespace + " · " + run.status)
                        .font(.caption).foregroundStyle(.secondary)
                    if let cron = run.cronName {
                        Text("CronJob / " + cron).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(run.started, format: .dateTime.year().month().day().hour().minute().second())
                        .font(.caption).foregroundStyle(.secondary)
                    if run.removed == true {
                        Label(studioText("Job 已从集群回收"), systemImage: "archivebox")
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("desktopBatchArchiveJobRemoved")
                    } else if let state = run.workload.flatMap(DesktopBatchStatus.init(rawValue:)) {
                        Text(studioText("Job 最后状态") + " · " + state.title)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let issue = run.issue { Text(issue).font(.caption).foregroundStyle(.secondary) }
                    if run.removed == true || run.issue != nil || streams.contains(where: { $0.state == .interrupted }) {
                        let captured = streams.count { $0.bytes > 0 }
                        let interrupted = streams.count { $0.state == .interrupted }
                        DesktopLocalGuide(label: studioText("核对采集范围"), lines: [
                            "Job UID · " + run.jobUID,
                            studioText("本机有输出 \(captured) / \(streams.count) 路，采集中断 \(interrupted) 路。仅按原 Job 核对。")
                        ] + streams.map { $0.pod + "/" + $0.container + " · #" + String($0.attempt + 1) + " · " + String($0.bytes) + " B" })
                    }
                    if let stream {
                        Picker(studioText("日志来源"), selection: Binding(get: { stream.id }, set: { streamID = $0 })) {
                            ForEach(streams) { item in
                                Text(item.pod + " / " + item.container + " · " + studioText("实例 \(item.attempt + 1)")).tag(item.id)
                            }
                        }
                        .accessibilityIdentifier("desktopBatchArchiveStream")
                        if let readError {
                            Text(readError).font(.caption).textSelection(.enabled)
                        } else if !output.isEmpty {
                            ScrollView(.horizontal) {
                                Text(output).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(8)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 6))
                            .accessibilityIdentifier("desktopBatchArchiveOutput")
                        } else {
                            Text(studioText("没有已保存的输出")).font(.caption).foregroundStyle(.secondary)
                        }
                        if stream.bytes > 0 {
                            HStack {
                                Text(studioText("本机副本") + " · " + ByteCountFormatter.string(fromByteCount: Int64(stream.bytes), countStyle: .file))
                                    .font(.caption).foregroundStyle(.secondary)
                                Button(studioText("在访达中显示")) {
                                    NSWorkspace.shared.activateFileViewerSelecting([archive.file(run: runID, stream: stream.id)])
                                }.buttonStyle(.link)
                            }
                            if stream.bytes > 1024 * 1024 {
                                Text(studioText("此处显示日志末尾，完整文件保存在本机。"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        captureMessage(stream)
                    } else {
                        Text(studioText("没有已保存的输出")).font(.caption).foregroundStyle(.secondary)
                    }
                    HStack {
                        Button(studioText(run.pinned ? "取消保留" : "保留此归档")) { archive.pin(runID) }
                        if run.ended != nil {
                            Button(studioText("删除本地归档"), role: .destructive) { confirmingDelete = true }
                        }
                    }.controlSize(.small)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
            .onChange(of: stream?.id) { showCaptureDetails = false }
            .task(id: LoadKey(stream: stream?.id, bytes: stream?.bytes)) {
                output = ""
                readError = nil
                guard let stream else { return }
                do { output = try archive.text(run: runID, stream: stream.id) }
                catch { readError = error.localizedDescription }
            }
            .confirmationDialog(studioText("删除本地归档？"), isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button(studioText("删除本地归档"), role: .destructive) { archive.remove([runID]) }
            } message: {
                Text(run.name + " · " + studioText("仅删除当前 Mac 保存的日志。"))
            }
        } else {
            ContentUnavailableView(studioText("暂无本地运行记录"), systemImage: "archivebox")
        }
    }

    @ViewBuilder private func captureMessage(_ stream: BatchLogRun.Stream) -> some View {
        if stream.state == .interrupted {
            if stream.podWasRemoved {
                Text(BatchLogRun.Stream.removedMessage)
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("desktopBatchArchivePodRemoved")
            } else {
                Text(studioText(stream.bytes > 0 ? "采集中断，已保留此前收到的日志。" : "采集中断，尚未收到日志。"))
                    .font(.caption).foregroundStyle(.secondary)
                if let issue = stream.issue, !issue.isEmpty {
                    DisclosureGroup(studioText("采集诊断"), isExpanded: $showCaptureDetails) {
                        Text(issue).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    .font(.caption)
                }
            }
        }
    }

    private struct LoadKey: Equatable {
        let stream: UUID?
        let bytes: UInt64?
    }
}

private struct DesktopBatchArchiveManagement: View {
    @ObservedObject var archive: BatchLogArchive
    @Environment(\.dismiss) private var dismiss
    @State private var days = 14
    @State private var capacity = 512
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(studioText("本地归档管理")).font(.headline)
            Text(studioText("本机占用") + " · " + ByteCountFormatter.string(fromByteCount: Int64(archive.bytes), countStyle: .file))
                .font(.caption).foregroundStyle(.secondary)
            Text(studioText("此策略适用于本机所有连接。采集中及标记保留的归档会跳过清理。"))
                .font(.caption).foregroundStyle(.secondary)
            Picker(studioText("保留期限"), selection: $days) {
                ForEach([7, 14, 30], id: \.self) { value in
                    Text(studioText("\(value) 天")).tag(value)
                }
            }
            Picker(studioText("容量上限"), selection: $capacity) {
                ForEach([256, 512, 1024], id: \.self) { value in Text("\(value) MiB").tag(value) }
            }
            let preview = archive.policyPreview(days: days, capacityMiB: capacity)
            Text(studioText("应用后将清理 \(preview.removable) 份归档。"))
                .font(.caption).foregroundStyle(.secondary)
            if archive.canArchive {
                let freed = ByteCountFormatter.string(fromByteCount: Int64(clamping: preview.reclaimed), countStyle: .file)
                let remaining = ByteCountFormatter.string(fromByteCount: Int64(clamping: preview.remaining), countStyle: .file)
                DesktopLocalGuide(label: studioText("查看归档状态"), lines: [
                    studioText("采集中 \(preview.recording) · 标记保留 \(preview.pinned) · 策略内保留 \(preview.kept) · 可清理 \(preview.removable)"),
                    studioText("其中 \(preview.interrupted) 份有采集异常。预计释放 \(freed)，剩余 \(remaining)。"),
                    studioText("按当前选择估算所有连接的本机日志。预览不执行清理，应用策略不删除集群任务。")
                ])
            }
            if let issue = archive.issue { Text(issue).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button(studioText("关闭")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(studioText("应用保留策略")) { confirming = true }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!archive.canArchive)
            }
        }
        .padding(16).frame(width: 390)
        .onAppear { days = archive.days; capacity = archive.capacityMiB }
        .confirmationDialog(studioText("应用保留策略？"), isPresented: $confirming, titleVisibility: .visible) {
            Button(studioText("应用保留策略")) { archive.setPolicy(days: days, capacityMiB: capacity) }
        } message: {
            Text(studioText("符合条件的本地归档会被清理。"))
        }
    }
}
