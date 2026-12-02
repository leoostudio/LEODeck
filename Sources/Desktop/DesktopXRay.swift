import SwiftUI

struct DesktopXRayRequest: Identifiable, Equatable {
    let id = UUID()
    let connection: DesktopConnection
    let namespace: DesktopNamespace
    let root: DesktopResourceReference
}

struct DesktopXRay: View {
    @ObservedObject var workspace: DesktopWorkspace
    let request: DesktopXRayRequest
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button { workspace.closeXRay() } label: {
                    Label(studioText("返回资源列表"), systemImage: "chevron.left")
                }
                Text("XRay").font(.title2.bold())
                Spacer()
                if let row = workspace.xrayRow {
                    Button(studioText("在资源列表中打开")) {
                        workspace.closeXRay()
                        workspace.navigate(to: row.reference, remember: true)
                    }
                }
            }
            Label(request.connection.context.name + " / " + request.namespace.title, systemImage: "server.rack")
                .font(.caption.monospaced()).foregroundStyle(WorkbenchPalette(scheme: scheme).reference)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                XRayBranch(workspace: workspace, request: request, target: request.root,
                           label: nil, ancestors: [], expanded: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopXRay")
        .id(request.id)
    }
}

private struct XRayBranch: View {
    @ObservedObject var workspace: DesktopWorkspace
    let request: DesktopXRayRequest
    let target: DesktopResourceReference
    let label: String?
    let ancestors: [DesktopResourceReference]
    @State var expanded = false
    @State private var loaded: DesktopResourceRelations?
    @State private var loadedRevision: Int?
    @State private var failure: String?
    @State private var loading = false
    @Environment(\.colorScheme) private var scheme

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    private struct Load: Equatable {
        let expanded: Bool
        let revision: Int
    }

    private var repeated: Bool {
        ancestors.contains { $0.kind == target.kind && $0.namespace == target.namespace && $0.name == target.name }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if !repeated {
                    Button { expanded.toggle() } label: {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .frame(width: 16)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(studioText(expanded ? "折叠分支" : "展开分支") + " " + target.name)
                }
                let name = Label(target.name, systemImage: target.kind.symbol)
                    .fontWeight(.medium)
                    .fixedSize(horizontal: false, vertical: true)
                if workspace.showsResource(target.kind) {
                    Button { workspace.inspectXRay(target, request: request) } label: { name }
                        .buttonStyle(.link)
                } else {
                    name.textSelection(.enabled)
                }
                VStack(alignment: .leading, spacing: 2) {
                    if let label {
                        let category = DesktopRelationCategory(label: label)
                        Label(StudioTranslations.lookup(label), systemImage: category.symbol)
                            .foregroundStyle(category.color(in: palette))
                    }
                    Text([target.kind.title, target.namespace].filter { !$0.isEmpty }.joined(separator: " · "))
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            }
            if expanded && !repeated {
                VStack(alignment: .leading, spacing: 5) {
                    if let failure {
                        StudioStatusLabel(.init(title: failure, severity: .failure)).textSelection(.enabled)
                    } else if let issue = loaded?.issue {
                        StudioStatusLabel(.init(title: issue, severity: .attention)).textSelection(.enabled)
                    }
                    if loading { ProgressView().controlSize(.small) }
                    if let loaded {
                        if loaded.links.isEmpty && loaded.issue == nil {
                            Text(studioText("没有关联资源")).font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(loaded.links) { link in
                            XRayBranch(workspace: workspace, request: request,
                                       target: link.target, label: link.label, ancestors: ancestors + [target])
                        }
                    }
                }
                .padding(.leading, 20)
                .overlay(alignment: .leading) {
                    Rectangle().fill(DesktopRelationCategory(label: label ?? "").color(in: palette).opacity(0.25))
                        .frame(width: 1).padding(.leading, 8).accessibilityHidden(true)
                }
            }
        }
        .task(id: Load(expanded: expanded, revision: workspace.revision)) { [expanded, revision = workspace.revision] in
            guard expanded, !repeated, loadedRevision != revision else { return }
            failure = nil
            loading = true
            defer { if !Task.isCancelled { loading = false } }
            do {
                let row = try await DesktopResourceReader.row(target, in: request.connection)
                let result = try await DesktopResourceRelations.load(for: row, in: request.connection, tree: true)
                guard !Task.isCancelled, workspace.xrayRequest == request else { return }
                loaded = result
                loadedRevision = revision
            } catch {
                guard !Task.isCancelled, workspace.xrayRequest == request else { return }
                failure = error.localizedDescription
            }
        }
    }
}

extension DesktopRelationCategory {
    var symbol: String {
        switch self {
        case .reference: "link"
        case .network: "network"
        case .configuration: "slider.horizontal.3"
        }
    }

    func color(in palette: WorkbenchPalette) -> Color {
        switch self {
        case .reference: palette.reference
        case .network: palette.network
        case .configuration: palette.configuration
        }
    }
}
