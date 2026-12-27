import SwiftUI

struct PodInspectionView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case details = "详情"
        case events = "事件"
        case logs = "日志"
        case yaml = "YAML"
        var id: Self { self }
        var title: String { StudioTranslations.lookup(rawValue) }
    }

    @ObservedObject var model: WorkbenchModel
    let pod: PodResult
    let scope: KubernetesLookupScope
    let openDesktopLog: ((MenuDesktopLogSelection) -> Void)?
    let openResource: ((MenuBarResourceRoute, KubernetesLookupScope) -> Void)?

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tab: Tab
    @State private var container = ""
    @State private var result: CommandResult?
    @State private var events: [CommandRow]?
    @State private var error: String?
    @State private var loaded: Tab?
    @State private var generation = 0
    @State private var warningsOnly = false

    private struct Request: Equatable {
        let tab: Tab
        let generation: Int
    }

    init(model: WorkbenchModel, pod: PodResult, scope: KubernetesLookupScope, initialTab: Tab,
         openDesktopLog: ((MenuDesktopLogSelection) -> Void)? = nil,
         openResource: ((MenuBarResourceRoute, KubernetesLookupScope) -> Void)? = nil) {
        self.openDesktopLog = openDesktopLog
        self.openResource = openResource
        self.model = model
        self.pod = pod
        self.scope = scope
        _tab = State(initialValue: initialTab)
    }

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }
    private var request: Request? {
        guard scope == model.kubernetesLookupScope, tab == .events || tab == .yaml else { return nil }
        return Request(tab: tab, generation: generation)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(pod.name).font(.system(size: 13, weight: .semibold))
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled).help(pod.name)
                StudioStatusLabel(pod.presentationStatus, prominent: true)
                Text(studioText("就绪 \(pod.ready)    重启 \(pod.restartCount)"))
                    .font(.system(size: 11)).foregroundStyle(palette.muted)
            }
            PanelTabs(items: Tab.allCases, active: tab, title: \.title, icon: nil, prominent: false) { tab = $0 }
            Group {
                switch tab {
                case .details: details
                case .events, .yaml: fetchedContent
                case .logs:
                    LiveLogView(model: model, scope: scope, target: KubernetesResource(kind: .pod, name: pod.name),
                                containers: pod.containers.map(\.name), initialContainer: container, uid: pod.uid,
                                openDesktopLog: openDesktopLog)
                }
            }
            .transition(PanelMotion.transition(reduceMotion))
        }
        .animation(PanelMotion.page(reduceMotion), value: tab)
        .task(id: request) {
            guard let request else { return }
            await load(request)
        }
    }

    private var details: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if !pod.fields.isEmpty { CommandFieldsView(fields: pod.fields) }
                if !pod.containers.isEmpty {
                    Text(studioText("容器")).font(.system(size: 11, weight: .semibold)).foregroundStyle(palette.muted)
                    ForEach(pod.containers) { entry in
                        PanelCard {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(entry.name).font(.system(size: 12, weight: .medium))
                                    Spacer()
                                    Button(studioText("日志")) { container = entry.name; tab = .logs }
                                        .buttonStyle(.link)
                                }
                                StudioStatusLabel(entry.presentationStatus)
                                Text(entry.role + " · " + studioText("重启 \(entry.restarts)"))
                                    .font(.system(size: 11)).foregroundStyle(palette.muted)
                                Text(entry.image).font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(palette.configuration).textSelection(.enabled)
                            }
                            .padding(8)
                        }
                    }
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder private var fetchedContent: some View {
        HStack {
            Text(tab == .events ? studioText("关联事件") : studioText("只读 YAML"))
                .font(.system(size: 11, weight: .medium)).foregroundStyle(palette.muted)
            Spacer()
            if tab == .events, events != nil {
                Toggle(studioText("仅 Warning"), isOn: $warningsOnly).toggleStyle(.button)
            }
            if let openResource, let uid = pod.uid, !uid.isEmpty, scope == model.kubernetesLookupScope,
               loaded == tab, error == nil, result?.succeeded == true {
                let target = DesktopResourceReference(kind: .pods, name: pod.name, namespace: scope.namespace, uid: uid)
                let selectedTab = tab
                Button {
                    guard tab == selectedTab, scope == model.kubernetesLookupScope else { return }
                    openResource(.init(kind: .pods, selecting: target, showEvents: selectedTab == .events,
                                       showYAML: selectedTab == .yaml), scope)
                } label: {
                    Image(systemName: "arrow.up.right.square")
                }
                .help(studioText("在工作台查看") + " · " + tab.title)
                .accessibilityLabel(studioText("在工作台查看") + " · " + tab.title)
                .accessibilityIdentifier("menuPodInspectorHandoff")
            }
            Button { generation += 1 } label: { Image(systemName: "arrow.clockwise") }
                .disabled(loaded != tab)
                .help(studioText("刷新")).accessibilityLabel(studioText("刷新"))
        }
        if loaded != tab {
            ProgressView(studioText("正在读取…")).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error {
            Text(error).font(.system(size: 11)).foregroundStyle(palette.warning).textSelection(.enabled)
            Spacer()
        } else if let events, tab == .events {
            let visible = events.filter { !warningsOnly || $0.warning }
            if visible.isEmpty {
                Text(warningsOnly ? studioText("没有 Warning 事件") : studioText("没有关联事件"))
                    .font(.system(size: 12)).foregroundStyle(palette.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(visible) { row in ResultRowView(row: row).textSelection(.enabled) }
                    }
                    .padding(3)
                }
                .background(palette.well, in: RoundedRectangle(cornerRadius: 8))
            }
        } else if let result {
            if !result.succeeded {
                let message = model.awsAuthentication(for: scope.context) == nil ? commandDiagnosis(result) : AWSIntegration.diagnosis(result)
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11)).foregroundStyle(palette.warning)
            }
            RawCommandOutput(result: result, copy: model.copy)
        }
    }

    private func load(_ request: Request) async {
        guard !Task.isCancelled, self.request == request else { return }
        loaded = nil
        result = nil
        error = nil
        events = nil
        let args: [String]
        if request.tab == .events {
            let selector = pod.uid.map { "involvedObject.uid=" + $0 }
                ?? "involvedObject.kind=Pod,involvedObject.name=" + pod.name
            args = ["get", "events", "--field-selector", selector, "-o", "json"]
        } else {
            args = ["get", "pod", pod.name, "-o", "yaml", "--show-managed-fields=false"]
        }
        guard let command = model.kubectlCommand(args, historyCategory: .diagnostics, historySource: .menuBar) else {
            error = studioText("找不到 kubectl，无法读取 Pod。")
            loaded = request.tab
            return
        }
        do {
            let response = try await CommandRunner.runInMemory(command)
            if request.tab == .yaml, response.succeeded, let uid = pod.uid, !uid.isEmpty {
                // Match the exact response being shown, not a later read of a same-name Pod.
                let yaml = try await ConfigurationYAMLParser.parseEditing(String(decoding: response.stdout, as: UTF8.self), resource: true)
                guard let object = try JSONSerialization.jsonObject(with: yaml.data) as? [String: Any],
                      object["kind"] as? String == "Pod", let metadata = object["metadata"] as? [String: Any],
                      metadata["uid"] as? String == uid, metadata["name"] as? String == pod.name,
                      metadata["namespace"] as? String == scope.namespace else {
                    throw ResourceMutationFailure.targetChanged
                }
            }
            let rendered = request.tab == .events
                ? await Task.detached { RenderedCommandResult(.events, result: response) }.value
                : .text
            guard !Task.isCancelled, self.request == request else { return }
            if case .rows(let rows) = rendered {
                events = rows.sorted { ($0.time ?? .distantPast) > ($1.time ?? .distantPast) }
            }
            result = response
        } catch {
            guard !Task.isCancelled, self.request == request else { return }
            self.error = error.localizedDescription
        }
        loaded = request.tab
    }
}
