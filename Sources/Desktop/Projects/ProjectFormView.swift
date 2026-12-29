import SwiftUI

struct ProjectFormView: View {
    @Binding var text: String
    let path: String
    let entry: String?
    let session: YAMLEditorSession
    let showSource: () -> Void
    var workspace: ProjectWorkspace?

    @State private var form: ProjectForm?
    @State private var documentID = 0
    @State private var containerID = 0
    @State private var parseIssue: String?
    @State private var editIssue: String?
    @State private var highlighted: Int?
    @FocusState private var focused: Int?

    private struct Revision: Equatable {
        let path: String
        let source: String

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.path == rhs.path && lhs.source.utf8.elementsEqual(rhs.source.utf8)
        }
    }

    var body: some View {
        let revision = Revision(path: path, source: text)
        VStack(spacing: 0) {
            if let form, form.source.utf8.elementsEqual(text.utf8), form.documents.indices.contains(documentID) {
                let doc = form.documents[documentID]
                if form.documents.count > 1 {
                    Picker(studioText("文档"), selection: Binding(get: { documentID }, set: { index in
                        documentID = index
                        containerID = 0
                        editIssue = nil
                        highlighted = nil
                        session.projectReveal(NSRange(location: form.documents[index].start, length: 0))
                    })) {
                        ForEach(form.documents) { item in
                            Text(verbatim: "\(item.id + 1) · \(item.kind) \(item.name)").tag(item.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).frame(height: ProjectMetrics.rail)
                    Divider()
                }
                if doc.fields.isEmpty {
                    fallback(doc.complex ? studioText("此编辑器不支持该 YAML 节点、锚点、别名或标签。")
                             : studioText("当前文档没有可安全编辑的表单字段。"))
                } else {
                    ScrollViewReader { reader in
                        fields(doc)
                            .task(id: doc.id) {
                                guard let highlighted else { return }
                                await Task.yield()
                                guard !Task.isCancelled else { return }
                                reader.scrollTo(highlighted, anchor: .center)
                            }
                    }
                }
            } else if let parseIssue {
                fallback(parseIssue)
            } else if form?.documents.isEmpty == true {
                fallback(studioText("当前文档没有可安全编辑的表单字段。"))
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task(id: revision) {
            guard form?.source.utf8.elementsEqual(revision.source.utf8) != true else { return }
            parseIssue = nil
            editIssue = nil
            do {
                let result = try await ProjectForm.parse(revision.source, path: revision.path)
                guard !Task.isCancelled else { return }
                form = result
                let selected = result.selection(at: session.projectSelection?.location ?? 0)
                documentID = selected?.document ?? 0
                highlighted = selected?.field?.id
                containerID = selected?.field?.group ?? 0
                if let field = selected?.field { select(field, in: result) }
            } catch {
                guard !Task.isCancelled else { return }
                form = nil
                parseIssue = error.localizedDescription
            }
        }
        .onChange(of: focused) {
            guard let form, let focused, form.documents.indices.contains(documentID),
                  form.documents[documentID].fields.indices.contains(focused) else { return }
            select(form.documents[documentID].fields[focused], in: form)
        }
        .accessibilityIdentifier("project.form")
    }

    private func select(_ field: ProjectForm.Field, in form: ProjectForm) {
        highlighted = field.id
        session.projectReveal(field.range)
        workspace?.cursor = form.position(of: field)
    }

    private func fallback(_ reason: String) -> some View {
        ContentUnavailableView {
            Label(studioText("请使用源码编辑"), systemImage: "doc.text")
        } description: {
            Text(reason)
        } actions: {
            Button(studioText("查看源码"), action: showSource)
        }
    }

    private func fields(_ doc: ProjectForm.Document) -> some View {
        let containers = doc.fields.filter { [.containerName, .image, .containerPort].contains($0.role) }
        let groups = Set(containers.map(\.group)).sorted()
        let selected = groups.contains(containerID) ? containerID : groups.first ?? 0
        let other = doc.fields.filter { ![.containerName, .image, .containerPort].contains($0.role) }
        return Form {
            HStack(spacing: 10) {
                Image(systemName: doc.kind == "Kustomization" ? "slider.horizontal.3" : "square.3.layers.3d")
                    .font(.title2).foregroundStyle(.purple)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: [doc.kind, doc.name].filter { !$0.isEmpty }.joined(separator: " · ")).font(.headline)
                    Text(studioText("正在编辑 \(path)")).lineLimit(2).truncationMode(.middle)
                        .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).help(path)
                }
                Spacer()
                HStack(spacing: 0) {
                    replayButton(redo: false)
                    Divider().frame(height: 14)
                    replayButton(redo: true)
                }
                .buttonStyle(.plain).modifier(ProjectGlass())
            }
            if !other.isEmpty {
                Section(doc.kind == "Deployment" ? studioText("工作负载") : studioText("配置")) {
                    ForEach(other) { field in
                        row(field, document: doc.id)
                    }
                }
            }
            if !groups.isEmpty {
                Section(studioText("容器")) {
                    if groups.count > 1 {
                        Picker(studioText("容器"), selection: Binding(get: { selected }, set: { group in
                            containerID = group
                            if let form, let first = containers.first(where: { $0.group == group }) {
                                select(first, in: form)
                            }
                        })) {
                            ForEach(groups, id: \.self) { group in
                                let name = containers.first { $0.group == group && $0.role == .containerName }?.value ?? ""
                                Text(verbatim: "\(group + 1) · \(name)").tag(group)
                            }
                        }
                    }
                    ForEach(containers.filter { $0.group == selected }) { field in
                        row(field, document: doc.id)
                    }
                }
            }
            if let editIssue {
                Label(editIssue, systemImage: "exclamationmark.circle").foregroundStyle(.red)
            }
            if doc.partial {
                Button(studioText("部分字段需在源码中编辑。"), action: showSource)
                    .buttonStyle(.link)
            }
            if let source = overrideSource(in: doc), let workspace {
                VStack(alignment: .leading, spacing: 5) {
                    Label(studioText("当前值被补丁覆盖"), systemImage: "info.circle")
                    Button { workspace.reveal(source.path, position: source.position) } label: {
                        Text(verbatim: source.path + ":\(source.position.line)").lineLimit(1).truncationMode(.middle)
                    }.buttonStyle(.link)
                }.font(.callout)
            } else if let entry {
                Label(studioText("仅修改当前文件。\(entry) 的其他配置可能覆盖这里的值。"), systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func overrideSource(in document: ProjectForm.Document) -> ProjectProvenance.Source? {
        guard let workspace, workspace.exportable, workspace.entry != nil,
              let highlighted, document.fields.indices.contains(highlighted),
              let output = workspace.output else { return nil }
        let field = document.fields[highlighted]
        guard field.role == .replicas || field.role == .image else { return nil }
        for resource in output.resources where resource.kind == document.kind {
            for trace in workspace.provenance.traces(for: resource) {
                guard let last = trace.steps.last, last.role == .patch else { continue }
                if trace.steps.dropLast().contains(where: {
                    $0.source.path == path && $0.source.position == workspace.cursor && $0.value == field.value
                }) { return last.source }
            }
        }
        return nil
    }

    private func replayButton(redo: Bool) -> some View {
        let label = redo ? studioText("重做") : studioText("撤销")
        return Button {
            if let next = session.replay(source: text, redo: redo) { text = next }
        } label: {
            Label(label, systemImage: redo ? "arrow.uturn.forward" : "arrow.uturn.backward")
                .frame(width: 32, height: ProjectMetrics.control).contentShape(Rectangle())
        }
        .keyboardShortcut("z", modifiers: redo ? [.command, .shift] : .command)
        .labelStyle(.iconOnly)
        .help(label)
        .disabled(!session.canReplay(source: text, redo: redo))
    }

    private func row(_ field: ProjectForm.Field, document: Int) -> some View {
        let label = field.title
        let binding = Binding<String>(get: {
            guard let form, form.documents.indices.contains(document),
                  form.documents[document].fields.indices.contains(field.id) else { return field.value }
            return form.documents[document].fields[field.id].value
        }, set: { value in
            guard var updated = form, document == documentID, updated.documents.indices.contains(document),
                  updated.documents[document].fields.indices.contains(field.id),
                  updated.source.utf8.elementsEqual(text.utf8) else { return }
            do {
                let edit = try updated.replace(document: document, field: field.id, with: value)
                guard !updated.source.utf8.elementsEqual(text.utf8) else { return }
                session.recordFormEdit(edit, source: text)
                form = updated
                text = updated.source
                highlighted = field.id
                session.projectReveal(updated.documents[document].fields[field.id].range)
                editIssue = nil
            } catch { editIssue = error.localizedDescription }
        })
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let bounds = field.bounds {
                let number = Binding<Int>(get: { Int(binding.wrappedValue) ?? bounds.lowerBound },
                                          set: { binding.wrappedValue = String($0) })
                LabeledContent(label) {
                    HStack(spacing: 6) {
                        TextField("", value: number, format: .number.grouping(.never))
                            .labelsHidden().accessibilityLabel(label)
                            .focused($focused, equals: field.id)
                            .textFieldStyle(.roundedBorder).frame(width: 104).monospacedDigit()
                            #if DESKTOP_GUI_REGRESSION
                            .background {
                                if field.role == .replicas { DesktopGUIRegression.probe(.projectReplicas) }
                            }
                            #endif
                        Stepper("", value: number, in: bounds).labelsHidden().accessibilityLabel(label)
                    }
                }
            } else if field.multiline {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: label)
                    TextEditor(text: binding)
                        .font(.system(.body, design: .monospaced)).frame(minHeight: 90, maxHeight: 220)
                        .focused($focused, equals: field.id)
                        .accessibilityLabel(label)
                }
            } else {
                TextField(label, text: binding)
                    .focused($focused, equals: field.id)
                    .textFieldStyle(.roundedBorder)
            }
            Button {
                guard NSApp.keyWindow?.makeFirstResponder(nil) != false,
                      let form, form.documents.indices.contains(document),
                      form.documents[document].fields.indices.contains(field.id) else { return }
                select(form.documents[document].fields[field.id], in: form)
                showSource()
            } label: {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .foregroundStyle(highlighted == field.id ? Color.accentColor : .secondary)
            }
            .buttonStyle(.borderless).help(studioText("在源码中定位"))
            .accessibilityLabel(studioText("在源码中定位") + " · " + label)
        }
        .id(field.id)
        .listRowBackground(highlighted == field.id ? Color.accentColor.opacity(0.1) : nil)
        .accessibilityIdentifier("project.form." + field.role.rawValue + "." + String(field.id))
    }
}

private extension ProjectForm.Field {
    var title: String {
        switch role {
        case .replicas: return studioText("副本数")
        case .containerName: return studioText("容器名称")
        case .image: return studioText("容器镜像")
        case .containerPort: return studioText("容器端口") + " · " + key
        case .port: return studioText("服务端口") + " · " + String(group + 1)
        case .targetPort: return studioText("目标端口") + " · " + String(group + 1)
        case .data: return key
        case .namespace: return studioText("命名空间")
        case .newTag: return studioText("镜像标签") + " · " + key
        case .patch: return studioText("补丁路径") + " · " + String(group + 1)
        }
    }
}
