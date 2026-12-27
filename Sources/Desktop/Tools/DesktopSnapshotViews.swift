import SwiftUI
import UniformTypeIdentifiers

struct DesktopSnapshotSheet: View {
    let request: DesktopSnapshotRequest
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    @Environment(\.dismiss) private var dismiss
    @State private var yaml: String?
    @State private var issue: String?
    @State private var saving = false

    private var current: Bool {
        workspace.dialogs.snapshotRequest?.id == request.id && workspace.matches(request.connection, workbench: workbench)
            && workspace.namespace == request.namespace
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(studioText("保存资源快照")).font(.headline)
            LabeledContent("Context", value: request.connection.context.name)
            LabeledContent("Namespace", value: request.resource.namespace.isEmpty ? studioText("集群级") : request.resource.namespace)
            LabeledContent(studioText("资源"), value: request.resource.qualifiedName)
            DesktopLocalGuide(label: studioText("核对快照范围"), lines: [
                "UID · " + (request.resource.uid ?? "—"),
                request.resource.kind == .secrets ? studioText("Secret 快照仅保存脱敏后内容。")
                    : studioText("先核对本机保存内容是否含敏感字段。快照只代表采集时刻。")
            ])
            if let issue { StudioStatusLabel(.init(title: issue, severity: .failure)).textSelection(.enabled) }
            if let yaml {
                if request.resource.kind == .secrets {
                    Text(studioText("Secret 快照仅保存脱敏后内容。")).font(.caption).foregroundStyle(.secondary)
                }
                YAMLDocumentView(text: yaml).frame(minHeight: 200, idealHeight: 260, maxHeight: 350)
            } else if issue == nil { ProgressView(studioText("正在读取…")).controlSize(.small) }
            HStack {
                Spacer()
                Button(studioText("取消")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button(studioText("保存快照"), action: save).keyboardShortcut(.defaultAction)
                    .disabled(yaml == nil || saving || !current).accessibilityIdentifier("desktopSnapshotSave")
            }
        }
        .padding(20).frame(width: 620)
        .interactiveDismissDisabled(saving)
        .task {
            do {
                let result = try await DesktopSnapshotCapture.yaml(request.resource, in: request.connection)
                guard !Task.isCancelled, current else { return }
                yaml = result
            } catch {
                guard !Task.isCancelled else { return }
                fail(error)
            }
        }
    }

    private func save() {
        guard current, let yaml, !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                let store = workbench.snapshotStore
                let snapshot = try await store.save(yaml, connection: request.connection, resource: request.resource)
                workspace.maintenance.record(studioText("保存资源快照"),
                    target: .init(connection: request.connection, resource: request.resource),
                    detail: studioText("已保存快照"), failed: false)
                if current {
                    workspace.openAuxiliary(.snapshots(selecting: snapshot.id))
                    dismiss()
                }
            } catch { fail(error) }
        }
    }

    private func fail(_ error: any Error) {
        issue = error.localizedDescription
        workspace.maintenance.record(studioText("保存资源快照"),
            target: .init(connection: request.connection, resource: request.resource),
            detail: error.localizedDescription, failed: true)
    }
}

struct DesktopSnapshotHistory: View {
    static var title: String { StudioLanguage.preference.resolved() == .english ? "Snapshots" : "快照" }

    @ObservedObject var workspace: DesktopWorkspace
    let store: DesktopSnapshotStore
    @State private var loaded: Result<[DesktopResourceSnapshot], Error>?
    @State private var selection: UUID?
    @State private var document: (id: UUID, text: String)?
    @State private var issue: String?
    @State private var mode = Mode.yaml
    @State private var comparison: (id: UUID, result: Result<[DesktopSnapshotChange], Error>)?
    @State private var exportDocument: SnapshotFile?
    @State private var exporting = false
    @Environment(\.colorScheme) private var scheme

    private enum Mode { case yaml, differences }
    private struct ComparisonRequest: Equatable {
        let selected: UUID?
        let previous: UUID?
        let mode: Mode
    }

    init(workspace: DesktopWorkspace, store: DesktopSnapshotStore, selection: UUID?) {
        self.workspace = workspace
        self.store = store
        _selection = State(initialValue: selection)
    }

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }
    private var records: [DesktopResourceSnapshot] { (try? loaded?.get()) ?? [] }

    private var guide: DesktopInspectorGuidance {
        .init(title: studioText("选择资源快照"), icon: "archivebox",
              what: studioText("资源快照是在指定时间保存的本地 YAML 副本。"),
              can: studioText("查看和导出 YAML，或与上一份快照比较字段差异。"),
              start: studioText("从列表选择快照。也可以在资源的操作菜单中保存快照。"))
    }

    private var item: DesktopResourceSnapshot? {
        return records.first { $0.id == selection }
    }

    private var artifact: String? { document?.id == selection ? document?.text : nil }
    private var baseline: DesktopResourceSnapshot? { item?.previous(in: records) }
    private var comparisonRequest: ComparisonRequest { .init(selected: selection, previous: baseline?.id, mode: mode) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { workspace.closeAuxiliary() } label: {
                    Label(studioText("返回资源列表"), systemImage: "chevron.left")
                }
                Text(Self.title).font(.title2.bold())
                Spacer()
                Button(studioText("导出 YAML…")) {
                    if let artifact {
                        exportDocument = SnapshotFile(text: artifact)
                        exporting = true
                    }
                }.disabled(artifact == nil)
            }
            if let connection = workspace.connection {
                Label(connection.context.name + " / " + workspace.namespace.title, systemImage: "server.rack")
                    .font(.caption.monospaced()).foregroundStyle(palette.reference)
                if let issue { StudioStatusLabel(.init(title: issue, severity: .failure)).textSelection(.enabled) }
                switch loaded {
                case .none: DesktopInspectorGuidanceView(guide: guide, state: .loading)
                case .failure(let error):
                    let state = DesktopInspectorGuidanceState.toolReadFailure(error)
                    DesktopInspectorGuidanceView(guide: guide, state: state, stateDetail: state.localReadRecovery)
                case .success(let records) where records.isEmpty:
                    DesktopInspectorGuidanceView(guide: guide, state: .empty,
                        stateDetail: studioText("在资源的操作菜单中保存快照后，即可在这里查看。"))
                case .success(let records):
                    HSplitView {
                        List(records, selection: $selection) { record in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(record.kind + "/" + record.name).font(.callout.weight(.medium))
                                Text(record.namespace.isEmpty ? studioText("集群级") : record.namespace)
                                    .font(.caption).foregroundStyle(palette.reference)
                                Text(record.date, format: .dateTime.year().month().day().hour().minute().second())
                                    .font(.caption).foregroundStyle(.secondary)
                            }.tag(record.id)
                        }.frame(minWidth: 160, idealWidth: 210)
                        snapshotDetail.frame(minWidth: 190, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: workspace.revision) {
            guard let connection = workspace.connection else { return }
            do {
                let rows = try await store.list(scope: connection.environmentScope, namespace: workspace.namespace)
                try Task.checkCancellation()
                if let selection, !rows.contains(where: { $0.id == selection }) { self.selection = nil }
                loaded = .success(rows)
            } catch {
                if !Task.isCancelled { loaded = .failure(error) }
            }
        }
        .task(id: item?.id) {
            document = nil
            issue = nil
            guard let item, let connection = workspace.connection else { return }
            do {
                let content = try await store.yaml(for: item, scope: connection.environmentScope)
                if !Task.isCancelled, selection == item.id { document = (item.id, content) }
            } catch {
                if !Task.isCancelled, selection == item.id { issue = error.localizedDescription }
            }
        }
        .task(id: comparisonRequest) {
            let request = comparisonRequest
            comparison = nil
            guard request.mode == .differences, let item, let baseline, let connection = workspace.connection else { return }
            do {
                let scope = connection.environmentScope
                async let previous = store.yaml(for: baseline, scope: scope)
                async let current = store.yaml(for: item, scope: scope)
                let changes = try await DesktopSnapshotChange.compare(previous: previous, current: current)
                guard !Task.isCancelled, comparisonRequest == request else { return }
                comparison = (item.id, .success(changes))
            } catch {
                guard !Task.isCancelled, comparisonRequest == request else { return }
                comparison = (item.id, .failure(error))
            }
        }
        .fileExporter(isPresented: $exporting, document: exportDocument, contentType: .yaml,
                      defaultFilename: (item?.name ?? "resource") + ".yaml") { result in
            if case .failure(let error) = result { issue = error.localizedDescription }
        }
    }

    @ViewBuilder private var snapshotDetail: some View {
        if let item {
            VStack(alignment: .leading, spacing: 7) {
                Text(item.kind + "/" + item.name).font(.headline).textSelection(.enabled)
                if let baseline, mode == .yaml {
                    DesktopLocalGuide(label: studioText("定位前一份快照"), lines: [
                        "UID · " + item.uid, baseline.date.formatted() + " → " + item.date.formatted()
                    ], actionTitle: studioText("字段差异"), action: { mode = .differences })
                }
                LabeledContent("Namespace", value: item.namespace.isEmpty ? studioText("集群级") : item.namespace)
                    .font(.caption)
                LabeledContent(studioText("采集时间"), value: item.date.formatted(date: .abbreviated, time: .standard))
                    .font(.caption)
                Picker(studioText("显示方式"), selection: $mode) {
                    Text(studioText("原始 YAML")).tag(Mode.yaml)
                    Text(studioText("字段差异")).tag(Mode.differences)
                }.pickerStyle(.segmented).labelsHidden()
                if mode == .differences {
                    differenceView
                } else if let artifact {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(artifact, forType: .string)
                    } label: {
                        Label(studioText("复制"), systemImage: "doc.on.doc")
                    }
                    .controlSize(.small)
                    YAMLDocumentView(text: artifact)
                    #if DESKTOP_GUI_REGRESSION
                        .background { DesktopGUIRegression.probe(.snapshotDocument, message: artifact) }
                    #endif
                } else if issue == nil {
                    ProgressView(studioText("正在读取…")).controlSize(.small)
                }
            }
            .padding(.leading, 8)
        } else {
            DesktopInspectorGuidanceView(guide: guide, state: .ready)
                .inspectorGuidancePlacement(for: .ready)
        }
    }

    @ViewBuilder private var differenceView: some View {
        if let baseline {
            let date = baseline.date.formatted(date: .abbreviated, time: .standard)
            Label(studioText("与 \(date) 的快照比较"), systemImage: "clock.arrow.circlepath")
                .font(.caption).foregroundStyle(palette.reference)
            switch comparison?.id == selection ? comparison?.result : nil {
            case .none:
                ProgressView(studioText("正在准备差异…")).controlSize(.small)
            case .failure(let error):
                StudioStatusLabel(.init(title: error.localizedDescription, severity: .failure)).textSelection(.enabled)
            case .success(let rows) where rows.isEmpty:
                StudioStatusLabel(.init(title: studioText("未发现字段变更"), severity: .healthy))
            case .success(let rows):
                let preferred = rows.filter { $0.path.first != "status" && $0.path.first != "metadata" }
                DesktopLocalGuide(label: studioText("查看关键字段"), lines: [
                    studioText("共 \(rows.count) 处变化。优先核对配置，再检查标签、注解和状态。仅在本机比较。")
                ] + preferred.map(\.pointer))
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        ForEach(rows) { row in
                            Divider()
                            differenceRow(row)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityIdentifier("desktopSnapshotDifferences")
            }
        } else {
            Text(studioText("没有同一资源的较早快照")).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func differenceRow(_ row: DesktopSnapshotChange) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(row.pointer).font(.caption.monospaced()).foregroundStyle(palette.configuration)
            if let before = row.before {
                let value = brief(before)
                Label(value, systemImage: "minus.circle")
                    .foregroundStyle(palette.critical).accessibilityLabel(studioText("变更前") + " " + value)
            }
            if let after = row.after {
                let value = brief(after)
                Label(value, systemImage: "plus.circle")
                    .foregroundStyle(palette.positive).accessibilityLabel(studioText("变更后") + " " + value)
            }
        }
        .font(.caption.monospaced())
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func brief(_ value: String) -> String {
        guard let cutoff = value.index(value.startIndex, offsetBy: 320, limitedBy: value.endIndex),
              cutoff < value.endIndex else { return value }
        return String(value[..<cutoff]) + "…"
    }
}

private struct SnapshotFile: FileDocument {
    static let readableContentTypes: [UTType] = [.yaml]
    let text: String
    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        text = String(decoding: data, as: UTF8.self)
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: Data(text.utf8)) }
}
