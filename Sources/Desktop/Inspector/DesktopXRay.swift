import SwiftUI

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
    @State private var result: DesktopResourceRelations?
    @State private var resultAccess: DesktopInventoryAccess.Stamp?
    @State private var resolvedTarget: DesktopResourceReference?
    private var loaded: DesktopResourceRelations? {
        guard loadedRevision == workspace.revision, let result else { return nil }
        guard resultAccess?.isVisible(in: workspace.inventoryAccess) != false else {
            return .init(issue: studioText("权限不足"))
        }
        return result
    }
    @State private var loadedRevision: Int?
    @State private var failure: Error?
    @State private var loading = false
    @Environment(\.colorScheme) private var scheme

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    private var guide: DesktopInspectorGuidance {
        .init(title: studioText("浏览依赖树"), icon: "point.3.connected.trianglepath.dotted",
              what: studioText("依赖树从当前资源出发，展示它的上下级和引用关系。"),
              can: studioText("展开分支，并查看关联资源的详情。"),
              start: studioText("点箭头展开分支，点资源名称查看详情。"))
    }

    private var guidanceState: DesktopInspectorGuidanceState {
        if !expanded { return .ready }
        if let failure { return .toolReadFailure(failure) }
        if loading || loaded == nil { return .loading }
        if let loaded, loaded.links.isEmpty {
            if case .denied(let error) = loaded.inventoryFailure { return .toolReadFailure(error) }
            if let issue = loaded.issue {
                return DesktopAccessDenial(diagnostic: issue) == .forbidden ? .permissionDenied(issue) : .unavailable(issue)
            }
            return .empty
        }
        return .ready
    }

    private var guidanceDetail: String? {
        guidanceState == .empty ? studioText("此分支没有关联资源。可以点根资源查看详情。") : nil
    }

    private struct Load: Equatable {
        let expanded: Bool
        let revision: Int
    }

    private var repeated: Bool {
        ancestors.contains { $0.kind == target.kind && $0.namespace == target.namespace && $0.name == target.name }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if ancestors.isEmpty {
                DesktopInspectorGuidanceView(guide: guide, state: guidanceState, compact: true,
                                             stateDetail: guidanceDetail)
            }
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
                    if let failure, !ancestors.isEmpty {
                        StudioStatusLabel(.init(title: failure.localizedDescription, severity: .failure)).textSelection(.enabled)
                    } else if let issue = loaded?.issue, !ancestors.isEmpty || loaded?.links.isEmpty == false {
                        StudioStatusLabel(.init(title: issue, severity: .attention)).textSelection(.enabled)
                    }
                    if loading && !ancestors.isEmpty { ProgressView().controlSize(.small) }
                    if let loaded {
                        if loaded.links.isEmpty && loaded.issue == nil && !ancestors.isEmpty {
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
                let row = try await workspace.readXRayBranch(resolvedTarget ?? target, request: request, revision: revision)
                resolvedTarget = row.reference
                let scope = request.namespace.configuredNames == nil ? .all : request.namespace
                // Tree-mode Pods use only direct links, without a Services LIST.
                let access = target.kind == .pods ? nil : DesktopResourceRelations.inventoryScope(
                    for: target, crossNamespaceScope: scope).map(workspace.inventoryAccess.stamp)
                let tree = try await DesktopResourceRelations.load(for: row, in: request.connection, tree: true,
                    crossNamespaceScope: scope) { [workspace, request] kind, namespace in
                        // Join an identical live LIST, never reuse a completed inventory for a tree refresh.
                        try await workspace.readResourceRows(kind, in: request.connection, namespace: namespace, revision: revision)
                    }
                guard !Task.isCancelled, workspace.xrayRequest == request, workspace.revision == revision else { return }
                if let access {
                    if case .denied(let error) = tree.inventoryFailure {
                        workspace.recordInventoryError(error, scope: access.scope, ticket: access.ticket, in: request.connection)
                    } else if tree.inventoryFailure == nil && [.nodes, .services].contains(target.kind) {
                        workspace.confirmInventoryAccess(access.scope, ticket: access.ticket, in: request.connection)
                    }
                }
                resultAccess = access
                result = tree
                loadedRevision = revision
            } catch {
                guard !Task.isCancelled, workspace.xrayRequest == request, workspace.revision == revision else { return }
                result = nil
                loadedRevision = nil
                failure = error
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
