import SwiftUI

struct ProjectInspector: View {
    @ObservedObject var workspace: ProjectWorkspace
    @ObservedObject var files: ProjectFiles
    let projects: ProjectWindows
    @Environment(\.colorScheme) private var scheme
    @State private var chosenField: ProjectProvenance.Key?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 0) {
                header
                Divider().padding(.horizontal, -12)
                if workspace.authorized, !workspace.needsTarget, let result = workspace.output {
                    modes(result)
                }
            }
            if workspace.needsTarget {
                targetPicker
            } else if !workspace.authorized {
                targetLine
                authorization
            } else {
                targetLine
                if let error = workspace.error {
                    Button { workspace.panel = .issues } label: {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .multilineTextAlignment(.leading).lineLimit(4).foregroundStyle(.red)
                    }.buttonStyle(.plain).help(error)
                }
                if let result = workspace.output {
                    if result.containsSecrets {
                        Label(studioText("Secret YAML 已隐藏"), systemImage: "lock.shield").font(.caption)
                    }
                    if workspace.showYAML {
                        Picker(studioText("预览资源"), selection: $workspace.resourceID) {
                            Text(studioText("全部资源")).tag(Int?.none)
                            ForEach(result.resources) { item in
                                Text(verbatim: title(item)).tag(Optional(item.id))
                            }
                        }.labelsHidden()
                        YAMLCodeView(text: workspace.resource?.yaml ?? result.yaml, wraps: false)
                            .id(workspace.resourceID)
                            .padding(.bottom, 8)
                    } else {
                        resources(result)
                        if let item = workspace.resource ?? result.resources.first {
                            Divider()
                            details(item).id(item.id)
                        }
                    }
                } else if workspace.error == nil && !workspace.rendering {
                    if workspace.renderCancelled {
                        Button(studioText("渲染"), action: workspace.requestRender)
                    } else {
                        ContentUnavailableView(studioText("选择文件查看预览"), systemImage: "doc.text")
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .background(Color.projectPanel)
        .onChange(of: workspace.resourceID) { chosenField = nil }
        .onChange(of: workspace.entry) { chosenField = nil }
        .onChange(of: workspace.cursor) { chosenField = nil }
        .accessibilityIdentifier("project.inspector")
    }

    private var header: some View {
        HStack {
            Text(studioText("本地渲染结果")).font(.callout.weight(.semibold))
            Spacer()
            Label(studioText("只读"), systemImage: "lock").foregroundStyle(.secondary).font(.caption)
            Button {
                if workspace.exportable { workspace.showingExport = true }
            } label: {
                Label(studioText("导出 YAML"), systemImage: "square.and.arrow.up")
                    .labelStyle(.iconOnly).frame(width: ProjectMetrics.control, height: ProjectMetrics.control)
                    .foregroundStyle(scheme == .dark ? Color.white.opacity(0.9) : Color.black.opacity(0.84))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .modifier(ProjectGlass(interactive: true))
            .opacity(workspace.exportable ? 1 : 0.5)
            .help(studioText("导出 YAML")).accessibilityIdentifier("project.export")
            .disabled(!workspace.exportable)
            #if DESKTOP_GUI_REGRESSION
            .background { DesktopGUIRegression.probe(.projectExport) }
            #endif
        }
        .frame(height: ProjectMetrics.rail)
    }

    private var targetPicker: some View {
        ContentUnavailableView {
            Label(studioText("选择渲染目标"), systemImage: "square.3.layers.3d")
        } actions: {
            Menu(studioText("选择渲染目标")) {
                Button(studioText("单文件预览")) { workspace.select(nil) }
                Divider()
                ForEach(files.entries, id: \.self) { entry in
                    Button { workspace.select(entry) } label: { Text(verbatim: entry) }
                }
            }
        }
    }

    private var authorization: some View {
        ContentUnavailableView {
            Label(studioText("尚未启用渲染"), systemImage: "lock")
        } description: {
            Text(projects.model.tools.kubectl == nil
                 ? studioText("找不到 kubectl。可以在设置里指定路径。")
                 : studioText("保存后自动更新预览，仅限项目内的本地依赖。"))
        } actions: {
            if projects.model.tools.kubectl == nil {
                Button(studioText("集群连接"), action: projects.toolSettings)
            } else {
                Button(studioText("允许本地渲染…"), action: workspace.requestRender)
                    .accessibilityIdentifier("project.allowRender")
            }
        }
    }

    private var targetLine: some View {
        let target = workspace.entry == nil ? files.selected ?? workspace.entryLabel : workspace.entryLabel
        return HStack(spacing: 5) {
            Image(systemName: workspace.entry == nil ? "doc.text" : "square.3.layers.3d")
                .foregroundStyle(.purple)
            Text(verbatim: target).font(.system(.caption, design: .monospaced))
                .lineLimit(1).truncationMode(.middle).help(target)
            Spacer(minLength: 2)
            Group {
                if workspace.rendering {
                    Label(studioText("正在渲染…"), systemImage: "clock")
                } else if workspace.renderCancelled {
                    Text(studioText("已停止")).foregroundStyle(.secondary)
                } else if workspace.error != nil, workspace.output != nil {
                    Text(studioText("上次成功结果")).foregroundStyle(.orange)
                } else if workspace.output != nil {
                    if workspace.stale {
                        Text(studioText("预览已过期")).foregroundStyle(.orange)
                            .help(studioText("预览已过期，保存后更新。"))
                    } else {
                        Text(studioText("已保存版本")).foregroundStyle(.secondary)
                    }
                }
            }.font(.caption).fixedSize()
        }
    }

    private func modes(_ result: ProjectRenderResult) -> some View {
        ProjectModeSwitch(kind: .preview,
                          first: studioText("资源") + " · \(result.resources.count)",
                          second: studioText("最终 YAML"), selection: $workspace.showYAML)
        .frame(maxWidth: 290).frame(height: ProjectMetrics.rail)
        .accessibilityIdentifier("project.previewMode")
        .onChange(of: workspace.showYAML) {
            if !workspace.showYAML, workspace.resourceID == nil {
                workspace.resourceID = result.resources.first?.id
            }
        }
    }

    private func title(_ item: ProjectRenderedResource) -> String {
        [item.kind, item.namespace, item.name].filter { !$0.isEmpty }.joined(separator: " / ")
    }

    private func resources(_ result: ProjectRenderResult) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(result.resources) { item in
                        let selected = (workspace.resourceID ?? result.resources.first?.id) == item.id
                        Button { workspace.resourceID = item.id } label: {
                            HStack(spacing: 8) {
                                resourceIcon(item)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(verbatim: item.name).fontWeight(.medium)
                                    Text(verbatim: [item.kind, item.namespace].filter { !$0.isEmpty }.joined(separator: " · "))
                                        .foregroundStyle(.secondary).font(.caption)
                                }
                                Spacer(minLength: 2)
                                if selected { Image(systemName: "checkmark").foregroundStyle(.tint) }
                            }
                            .font(.callout).lineLimit(1).truncationMode(.middle)
                            .padding(.horizontal, 7).frame(height: 40)
                            .background(selected ? Color.accentColor.opacity(0.14) : Color.clear, in: .rect(cornerRadius: 6))
                            .contentShape(Rectangle())
                        }
                        .help(title(item)).buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .id(item.id)
                    }
                }
            }
            .onChange(of: workspace.resourceID, initial: true) {
                if let selected = workspace.resourceID { reader.scrollTo(selected) }
            }
        }.frame(idealHeight: 126, maxHeight: min(210, CGFloat(result.resources.count) * 42))
    }

    private func resourceIcon(_ item: ProjectRenderedResource) -> some View {
        let color: Color = item.kind == "Service" ? .teal : item.kind == "Deployment" ? .purple : .blue
        let symbol = item.kind == "Service" ? "network" : item.kind == "Deployment" ? "square.3.layers.3d" : "doc.text"
        return Image(systemName: item.containsSecrets ? "lock.shield" : symbol).font(.title3).foregroundStyle(color)
            .frame(width: 23)
    }

    private func details(_ item: ProjectRenderedResource) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(verbatim: item.kind).font(.callout.weight(.semibold))
                    Spacer()
                    Button(studioText("查看 YAML")) { workspace.showYAML = true }.buttonStyle(.link)
                }
                detail(studioText("命名空间"), item.namespace.isEmpty ? studioText("未指定") : item.namespace)
                ForEach(item.details.indices, id: \.self) { index in
                    detail(item.details[index].label, item.details[index].value)
                }
                if let entry = workspace.entry, let manifest = files.entryPath(entry) {
                    Divider()
                    if !item.containsSecrets { origins(item) }
                    DisclosureGroup(studioText("渲染入口")) {
                        ForEach([manifest] + workspace.references, id: \.self) { source in
                            Button {
                                files.open(source)
                                workspace.showEditor()
                                workspace.showForm = false
                            } label: {
                                Label { Text(verbatim: source).lineLimit(2).truncationMode(.middle) }
                                icon: { Image(systemName: "doc.text") }
                            }
                            .buttonStyle(.link).help(source)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .font(.callout)
                }
            }
            .font(.callout).padding(.vertical, 5)
        }
    }

    @ViewBuilder private func origins(_ item: ProjectRenderedResource) -> some View {
        let traces = workspace.provenance.traces(for: item)
        let keys: [ProjectProvenance.Key] = (item.replicas.isEmpty ? [] : [.replicas])
            + item.imagesByContainer.keys.sorted().map { .image($0) }
        let active = traces.first { trace in
            trace.steps.contains { $0.source.path == files.selected && $0.source.position.line == workspace.cursor.line }
        }
        if let key = chosenField.flatMap({ keys.contains($0) ? $0 : nil }) ?? active?.id ?? keys.first {
            HStack {
                if keys.count > 1 {
                    Menu {
                        ForEach(keys, id: \.self) { option in
                            Button { chosenField = option } label: {
                                if option == key { Label(originTitle(option), systemImage: "checkmark") }
                                else { Text(verbatim: originTitle(option)) }
                            }
                        }
                    } label: { Text(verbatim: originTitle(key)) }
                    .menuStyle(.borderlessButton).lineLimit(1).truncationMode(.middle)
                } else {
                    Text(verbatim: originTitle(key)).fontWeight(.semibold).lineLimit(1)
                }
                Spacer(minLength: 2)
                Text(studioText("已保存版本")).font(.caption).foregroundStyle(.secondary).fixedSize()
            }
            if let trace = traces.first(where: { $0.id == key }) {
                ForEach(trace.steps.indices, id: \.self) { index in
                    let step = trace.steps[index]
                    VStack(alignment: .leading, spacing: 3) {
                        detail(step.role == .base ? studioText("基础值") :
                                step.role == .patch ? studioText("补丁") : studioText("转换"), step.value)
                        sourceLink(step.source)
                    }
                }
                if trace.steps.count > 1, let last = trace.steps.last {
                    Label(last.role == .patch ? studioText("最终值由补丁设置。") : studioText("最终值由 Kustomization 设置。"),
                          systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
                }
            } else {
                unknown
            }
            Divider()
        } else if let source = workspace.provenance.source(for: item) {
            sourceLink(source)
        } else {
            unknown
        }
    }

    private var unknown: some View {
        Label(studioText("来源未确认"), systemImage: "questionmark.circle")
            .font(.callout).foregroundStyle(.secondary)
    }

    private func originTitle(_ key: ProjectProvenance.Key) -> String {
        switch key {
        case .replicas: return studioText("副本数来源")
        case .image(let name): return studioText("镜像来源") + " · " + name
        }
    }

    private func sourceLink(_ source: ProjectProvenance.Source) -> some View {
        let title = source.path + ":\(source.position.line)"
        return Button {
            guard workspace.exportable else { return }
            workspace.reveal(source.path, position: source.position)
        } label: {
            Label { Text(verbatim: title).lineLimit(1).truncationMode(.middle) }
            icon: { Image(systemName: "arrow.up.left.square") }
        }
        .buttonStyle(.link).font(.system(.caption, design: .monospaced))
        .disabled(!workspace.exportable || !files.paths.contains(source.path))
        .help(title).accessibilityIdentifier("project.origin." + source.path)
    }

    private func detail(_ key: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(key).foregroundStyle(.secondary).fixedSize()
            Spacer(minLength: 2)
            Text(verbatim: value).font(.system(.callout, design: .monospaced))
                .multilineTextAlignment(.trailing).textSelection(.enabled)
        }
    }
}
