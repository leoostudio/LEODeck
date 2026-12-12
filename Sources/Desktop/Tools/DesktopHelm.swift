import SwiftUI

struct DesktopHelmBrowser: View {
    @ObservedObject var workspace: DesktopWorkspace
    let executable: String?
    @State private var loaded: (request: LoadRequest, result: Result<[DesktopHelmRelease], Error>)?
    @State private var selection: DesktopHelmRelease.ID?
    @State private var search = ""
    @Environment(\.colorScheme) private var scheme

    private struct LoadRequest: Equatable {
        let reader: DesktopHelmReader
        let revision: Int
    }

    private var loadRequest: LoadRequest? {
        guard let executable, let connection = workspace.connection else { return nil }
        let reader = DesktopHelmReader(executable: executable, connection: connection, namespace: workspace.namespace)
        return .init(reader: reader, revision: workspace.revision)
    }

    private var guide: DesktopInspectorGuidance {
        .init(title: studioText("选择 Helm 发布"), icon: "sailboat",
              what: studioText("Helm 发布是 Chart 在一个命名空间中的安装实例。"),
              can: studioText("查看发布状态、修订历史、Values 和清单。"),
              start: studioText("从列表选择一个发布。"))
    }

    var body: some View {
        let request = loadRequest
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { workspace.closeAuxiliary() } label: {
                    Label(studioText("返回资源列表"), systemImage: "chevron.left")
                }
                Text("Helm").font(.title2.bold())
            }
            if let request {
                let reader = request.reader
                Label(reader.connection.context.name + " / " + reader.namespace.title, systemImage: "server.rack")
                    .font(.caption.monospaced()).foregroundStyle(WorkbenchPalette(scheme: scheme).reference)
                switch loaded?.request == request ? loaded?.result : nil {
                case nil: DesktopInspectorGuidanceView(guide: guide, state: .loading)
                case .failure(let error):
                    DesktopInspectorGuidanceView(guide: guide, state: .toolReadFailure(error))
                        .accessibilityIdentifier("desktopHelmError")
                case .success(let records):
                    if records.isEmpty {
                        DesktopInspectorGuidanceView(guide: guide, state: .empty,
                            stateDetail: studioText("当前范围没有 Helm 发布。可以切换 Context 或命名空间。"))
                    } else {
                        results(records, reader: reader)
                    }
                }
            } else if executable == nil {
                DesktopInspectorGuidanceView(guide: guide,
                    state: .unavailable(studioText("Helm 查看需要 PATH 中有可执行的 helm。")))
            }
        }
        .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: request) {
            guard !Task.isCancelled, let request, loadRequest == request else { return }
            if loaded?.request.reader != request.reader { selection = nil }
            do {
                let rows = try await request.reader.releases()
                guard !Task.isCancelled, loadRequest == request else { return }
                if let selection, !rows.contains(where: { $0.id == selection }) { self.selection = nil }
                loaded = (request, .success(rows))
            } catch {
                guard !Task.isCancelled, loadRequest == request else { return }
                loaded = (request, .failure(error))
            }
        }
    }

    private func results(_ rows: [DesktopHelmRelease], reader: DesktopHelmReader) -> some View {
        let query = search.trimmed
        let matches = rows.filter { query.isEmpty || $0.name.localizedStandardContains(query) }
        return HSplitView {
            VStack(spacing: 6) {
                TextField(studioText("查找 Helm 发布"), text: $search).textFieldStyle(.roundedBorder)
                List(matches, selection: $selection) { release in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(release.name).font(.callout.weight(.medium))
                        Text([release.namespace, release.chart].joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                        StudioStatusLabel(helmStatus(release.status))
                    }.tag(release.id)
                }
            }.frame(minWidth: 130, idealWidth: 200)
            if let release = matches.first(where: { $0.id == selection }) {
                HelmReleaseDetail(reader: reader, release: release).id(release.id).frame(minWidth: 220)
            } else {
                let state: DesktopInspectorGuidanceState = matches.isEmpty ? .filtered : .ready
                DesktopInspectorGuidanceView(guide: guide, state: state)
                    .inspectorGuidancePlacement(for: state)
                    .frame(minWidth: 220)
            }
        }
    }
}

private struct HelmReleaseDetail: View {
    let reader: DesktopHelmReader
    let release: DesktopHelmRelease
    @State private var tab = DesktopHelmTab.status
    @State private var selectedRevision: Int?
    @State private var history: [DesktopHelmRevision] = []
    @State private var historyLoading = true
    @State private var historyIssue: String?
    @State private var detail: (request: DetailRequest, result: Result<String, Error>)?
    @State private var revealed = false
    @State private var rawStatus = false
    @Environment(\.colorScheme) private var scheme

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    private struct DetailRequest: Equatable {
        let tab: DesktopHelmTab
        let revision: Int?
        let revealed: Bool
    }

    private var request: DetailRequest { .init(tab: tab, revision: selectedRevision, revealed: revealed) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(release.name).font(.headline)
            Label(release.namespace, systemImage: "square.stack")
                .font(.caption.monospaced()).foregroundStyle(palette.reference)
            Picker(studioText("发布详情"), selection: $tab) {
                ForEach(DesktopHelmTab.allCases) { Text($0.title).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            if !history.isEmpty && tab != .history {
                Picker("Revision", selection: $selectedRevision) {
                    Text(studioText("最新")).tag(nil as Int?)
                    ForEach(history) { item in Text(String(item.revision)).tag(Optional(item.revision)) }
                }
            }
            if tab == .history {
                revisionTimeline
            } else if tab.mayContainSecrets && !revealed {
                Text(studioText("Values 或清单可能含敏感数据。")).font(.caption).foregroundStyle(.secondary)
                Button(studioText("读取内容"), action: { revealed = true })
                    .accessibilityIdentifier("desktopHelmReveal")
                Spacer()
            } else {
                switch detail?.request == request ? detail?.result : nil {
                case nil: ProgressView().controlSize(.small)
                case .failure(let error):
                    StudioStatusLabel(.init(title: error.localizedDescription, severity: .failure)).textSelection(.enabled)
                        .accessibilityIdentifier("desktopHelmDetailError")
                case .success(let value):
                    releaseContent(value)
                        .accessibilityIdentifier("desktopHelmDetail")
                }
            }
        }
        .padding(.leading, 12)
        .onChange(of: tab) {
            revealed = false
            detail = nil
            rawStatus = false
        }
        .task {
            defer { historyLoading = false }
            do {
                let revisions = try await reader.history(release)
                guard !Task.isCancelled else { return }
                history = revisions
            }
            catch { if !Task.isCancelled { historyIssue = error.localizedDescription } }
        }
        .task(id: request) {
            let request = request
            detail = nil
            guard request.tab != .history, !request.tab.mayContainSecrets || request.revealed else { return }
            do {
                let text = try await reader.detail(release, tab: request.tab, revision: request.revision)
                guard !Task.isCancelled, self.request == request else { return }
                detail = (request, .success(text))
            } catch {
                guard !Task.isCancelled, self.request == request else { return }
                detail = (request, .failure(error))
            }
        }
    }

    @ViewBuilder private var revisionTimeline: some View {
        if let historyIssue {
            StudioStatusLabel(.init(title: historyIssue, severity: .failure)).textSelection(.enabled)
        } else if historyLoading {
            ProgressView(studioText("正在读取…")).controlSize(.small)
        } else if history.isEmpty {
            Text(studioText("暂无输出")).foregroundStyle(.secondary)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(history) { revision in
                        VStack(alignment: .leading, spacing: 4) {
                            Label("Revision " + revision.revision.formatted(), systemImage: "clock")
                                .font(.callout.weight(.semibold))
                            StudioStatusLabel(helmStatus(revision.status))
                            Text(revision.chart).font(.caption.monospaced()).foregroundStyle(palette.configuration)
                            if let updated = revision.updated, !updated.isEmpty {
                                Text(updated).font(.caption).foregroundStyle(.secondary)
                            }
                            if let description = revision.description, !description.isEmpty {
                                Text(description).font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                            }
                            Button(studioText("查看详情")) {
                                selectedRevision = revision.revision
                                tab = .status
                            }.buttonStyle(.link)
                        }
                        .padding(.leading, 10)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .leading) {
                    Rectangle().fill(palette.reference.opacity(0.25)).frame(width: 1).accessibilityHidden(true)
                }
            }
        }
    }

    @ViewBuilder private func releaseContent(_ value: String) -> some View {
        if value.isEmpty {
            Text(studioText("暂无输出")).foregroundStyle(.secondary)
        } else {
            let status = tab == .status ? DesktopHelmStatusOutput(value, release: release) : nil
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { outputControls(value, canStructure: status != nil) }
                    .fixedSize()
                VStack(alignment: .leading, spacing: 5) { outputControls(value, canStructure: status != nil) }
            }
            .controlSize(.small)
            if let status, !rawStatus {
                structuredStatus(status)
            } else if tab.mayContainSecrets {
                YAMLDocumentView(text: value)
            } else {
                ConsoleTextView(text: value, search: "", wraps: true)
            }
        }
    }

    @ViewBuilder private func outputControls(_ value: String, canStructure: Bool) -> some View {
        if canStructure {
            Picker(studioText("显示方式"), selection: $rawStatus) {
                Text(studioText("结构化")).tag(false)
                Text(studioText("原始输出")).tag(true)
            }.pickerStyle(.segmented).labelsHidden()
        }
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
        } label: {
            Label(studioText("复制原始输出"), systemImage: "doc.on.doc")
        }
    }

    private func structuredStatus(_ result: DesktopHelmStatusOutput) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                StudioStatusLabel(helmStatus(result.status), prominent: true)
                if let revision = result.revision { LabeledContent("Revision", value: revision) }
                if let deployed = result.deployedAt { LabeledContent(studioText("上次部署"), value: deployed) }
                if let description = result.description { LabeledContent(studioText("描述"), value: description) }
                if let notes = result.notes {
                    Divider()
                    Text("NOTES").font(.caption.weight(.semibold))
                    Text(notes).font(.caption.monospaced())
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        }
    }
}

private func helmStatus(_ title: String) -> StudioStatus {
    let severity: StudioStatusSeverity
    switch title {
    case "deployed": severity = .healthy
    case "failed": severity = .failure
    case "pending-install", "pending-upgrade", "pending-rollback", "uninstalling": severity = .attention
    default: severity = .neutral
    }
    return StudioStatus(title: title, severity: severity)
}
