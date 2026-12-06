import SwiftUI

struct DesktopForwardToolbar: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let launchError: String?
    let start: () -> Void
    @State private var opening = false
    @State private var error: String?
    @State private var removal: DesktopForwardPreset?

    private var presets: [DesktopForwardPreset] {
        guard let connection = workspace.connection else { return [] }
        let scope = DesktopContextKey(connection)
        return (workbench.preferences.forwardPresets ?? [])
            .filter { $0.scope == scope && workspace.namespace.contains($0.namespace) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        let issue = workspace.sessionLaunchIssue()
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 6) {
                Spacer()
                Button(action: start) { Label(studioText("新建转发"), systemImage: "plus") }
                    .buttonStyle(.borderedProminent)
                    .disabled(issue != nil)
                    .accessibilityIdentifier("desktopForwardNew")
                presetMenu
            }
            if let detail = issue ?? launchError ?? error {
                Text(detail).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .onChange(of: workspace.connection) { error = nil }
        .onChange(of: workspace.namespace) { error = nil }
        .alert(studioText("移除转发预设"), isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } })) {
            Button(studioText("取消"), role: .cancel) { removal = nil }
            Button(studioText("移除"), role: .destructive) {
                if let removal, !workbench.removeForwardPreset(removal) {
                    error = workbench.storageIssue ?? studioText("保存失败")
                }
                removal = nil
            }
        } message: { Text(removal?.title ?? "") }
    }

    private var presetMenu: some View {
        Menu {
            if presets.isEmpty {
                Button(studioText("暂无转发预设")) {}.disabled(true)
            } else {
                ForEach(presets) { preset in
                    Button(preset.title + " · " + preset.namespace + "/" + preset.resource) { open(preset) }
                        .disabled(workspace.readOnly || opening)
                }
                Menu(studioText("移除预设…")) {
                    ForEach(presets) { preset in
                        Button(preset.title + " · " + preset.namespace + "/" + preset.resource, role: .destructive) {
                            removal = preset
                        }
                    }
                }
            }
        } label: {
            Label(studioText("转发预设"), systemImage: "bookmark")
        }
        .fixedSize()
        .accessibilityIdentifier("desktopForwardPresets")
    }

    private func open(_ preset: DesktopForwardPreset) {
        opening = true
        error = nil
        let origin = workspace.connection
        let namespace = workspace.namespace
        Task {
            defer { opening = false }
            do { try await workspace.presentForwardPreset(preset, workbench: workbench) }
            catch {
                guard origin == workspace.connection, namespace == workspace.namespace else { return }
                self.error = error.localizedDescription
            }
        }
    }
}
