import SwiftUI

struct DesktopColumnEditor: View {
    let kind: DesktopResourceKind
    let namespaceAvailable: Bool
    let defaults: [DesktopResourceColumn]
    let save: ([DesktopResourceColumn]) -> String?
    @Environment(\.dismiss) private var dismiss
    @State var draft: [DesktopResourceColumn]
    @State private var fieldName = ""
    @State private var fieldPath = ""
    @State private var issue: String?

    private var validField: Bool {
        !fieldName.trimmed.isEmpty && fieldName.trimmed.count <= 40
            && !fieldPath.trimmed.isEmpty && fieldPath.trimmed.count <= 180
            && fieldPath.trimmed.split(separator: ".").count >= 2
            && !draft.contains { $0.path == fieldPath.trimmed }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(studioText("列布局")).font(.headline)
            Text(kind.title + " · " + studioText("名称列始终显示。")).font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(Array(draft.enumerated()), id: \.element.id) { index, item in
                        HStack {
                            Toggle(item.title, isOn: $draft[index].visible)
                                .disabled(item.kind == .namespace && !namespaceAvailable)
                            if let path = item.path {
                                Text(path).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Button { draft.swapAt(index, index - 1) } label: { Image(systemName: "chevron.up") }
                                .disabled(index == 0).accessibilityLabel(studioText("上移") + " " + item.title)
                            Button { draft.swapAt(index, index + 1) } label: { Image(systemName: "chevron.down") }
                                .disabled(index == draft.count - 1).accessibilityLabel(studioText("下移") + " " + item.title)
                            if item.kind == .field {
                                Button { draft.remove(at: index) } label: { Image(systemName: "minus.circle") }
                                    .accessibilityLabel(studioText("移除") + " " + item.title)
                            }
                        }
                    }
                }.padding(2)
            }.frame(minHeight: 150, maxHeight: 300)
            HStack {
                TextField(studioText("列名称"), text: $fieldName).frame(maxWidth: 155)
                TextField(studioText("字段路径"), text: $fieldPath, prompt: Text("spec.replicas"))
                    .accessibilityIdentifier("desktopColumnFieldPath")
                Button(studioText("添加列")) {
                    draft.append(.init(kind: .field, name: fieldName.trimmed, path: fieldPath.trimmed))
                    fieldName = ""; fieldPath = ""
                }.disabled(!validField || draft.count >= 25)
            }.textFieldStyle(.roundedBorder)
            if let issue { Text(issue).foregroundStyle(.orange) }
            HStack {
                Button(studioText("恢复默认列")) { draft = defaults }
                Spacer()
                Button(studioText("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(studioText("保存"), action: {
                    issue = save(draft)
                    if issue == nil { dismiss() }
                }).keyboardShortcut(.defaultAction).accessibilityIdentifier("desktopColumnSave")
            }
        }
        .padding(20).frame(width: 560)
    }
}
