import AppKit
import SwiftUI

struct DesktopResourceSidebar: View {
    static let width: CGFloat = 52
    static let expandedWidth: CGFloat = 166
    fileprivate static let rowSpacing: CGFloat = 4
    private static let iconHeight: CGFloat = 30

    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let openQuickCommands: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingCatalog = false
    @Environment(\.projectWindows) private var projects
    @State private var showingProjects = false
    @State private var catalogProjects = false
    @State private var catalogSearch = ""
    @State private var managingSidebar = false
    @State private var managedSelection: String?
    @AppStorage("desktop.sidebarOrder") private var savedOrder: String?
    @AppStorage("desktop.sidebarHiddenItems") private var savedHidden = ""
    @AppStorage("desktop.sidebarPins") private var legacyPins: String?
    @AppStorage("desktop.favoriteResourceTypes") private var legacyFavorites: String?

    private enum SidebarIcon {
        case system(String)
        case asset(ImageResource)

        @ViewBuilder
        func image(size: CGFloat) -> some View {
            switch self {
            case .system(let name): Image(systemName: name)
            case .asset(let resource): Image(resource).resizable().frame(width: size, height: size)
            }
        }
    }

    private struct NavigationItem: Identifiable {
        let id: String
        let title: String
        let icon: SidebarIcon
        var help: String?
        var aliases: [String] = []
        var betaFeature: DesktopBetaFeature?
        var isSelected = false
        var isEnabled = true
        let activate: () -> Void
    }

    private struct NavigationSection: Identifiable {
        let id: String
        let items: [NavigationItem]

        var title: String { StudioTranslations.lookup(id) }
    }

    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var selectedTint: Color { workspace.environmentColor(in: workbench)?.foreground ?? palette.reference }
    private var selectionBackground: Color { selectedTint.opacity(scheme == .dark ? 0.20 : 0.11) }

    private var selectedKind: DesktopResourceKind? {
        workspace.showingCommandHistory || workspace.showingPulse || workspace.rbacSubjectRequest != nil ||
            workspace.auxiliaryPage != nil ? nil : workspace.kind
    }

    private var navigationSections: [NavigationSection] {
        let sections = [
            NavigationSection(id: "概览", items: [
                NavigationItem(id: DesktopSidebarLayout.homeID, title: studioText("概览"), icon: .asset(.sidebarHome),
                               aliases: ["Home", "集群概览", "Cluster Overview"], isSelected: workspace.isShowingPulse,
                               activate: workspace.openPulse),
                NavigationItem(id: "desktopAIWorkbench", title: studioText("AI 工作台"), icon: .system("sparkles"),
                               aliases: ["AI", "Assistant", "对话"], betaFeature: .aiAssistant,
                               isSelected: workspace.showsAIWorkbench, activate: workspace.openAIWorkbench)
            ]),
            NavigationSection(id: "工作负载", items: [
                resourceItem(.pods), resourceItem(.deployments), resourceItem(.statefulsets),
                resourceItem(.daemonsets), resourceItem(.replicasets), resourceItem(.cronjobs)
            ]),
            NavigationSection(id: "网络", items: [.services, .ingresses].map(resourceItem)),
            NavigationSection(id: "配置与存储", items: [.configmaps, .secrets, .persistentvolumeclaims].map(resourceItem)),
            NavigationSection(id: "集群", items: [.nodes, .namespaces, .events, .horizontalpodautoscalers].map(resourceItem)),
            NavigationSection(id: "权限", items: [
                NavigationItem(id: "desktopOpenRBACSubjects", title: studioText("RBAC 主体"),
                               icon: .system("person.2"), aliases: ["RBAC Subjects", "RBAC 主体"], betaFeature: .rbac,
                               isSelected: !workspace.showingCommandHistory && workspace.rbacSubjectRequest != nil,
                               isEnabled: workspace.connection != nil) { workspace.openRBACSubjects() }
            ] + [.serviceaccounts, .roles, .rolebindings, .clusterroles, .clusterrolebindings].map(resourceItem)),
            NavigationSection(id: "工具与扩展", items: [
                NavigationItem(id: DesktopBetaPreferences.projectID, title: studioText("YAML 项目"),
                               icon: .system("folder"), aliases: ["YAML", "YML", "Kustomize", "项目", "IDE", "Projects"],
                               betaFeature: .projects) {
                    guard let projects else { return }
                    if projects.hasHistory { showingProjects = true } else { projects.choose() }
                },
                NavigationItem(id: "desktopCommandHistory", title: studioText("命令历史"),
                               icon: .system("clock.arrow.circlepath"), aliases: ["Command History", "命令历史", "命令记录", "命令执行记录"],
                               isSelected: workspace.showingCommandHistory, activate: workspace.toggleCommandHistory),
                NavigationItem(id: "desktopOpenQuickCommands", title: studioText("快捷操作"), icon: .system("bolt.circle"),
                               aliases: ["Quick Actions", "Quick Commands", "快捷操作", "快操作"], betaFeature: .tools, activate: openQuickCommands),
                NavigationItem(id: "desktopOpenHelm", title: "Helm", icon: .system("sailboat"), betaFeature: .tools,
                               isSelected: !workspace.showingCommandHistory && workspace.auxiliaryPage == .helm) {
                    workspace.openAuxiliary(.helm)
                },
                NavigationItem(id: "desktopOpenSnapshots", title: DesktopSnapshotHistory.title, icon: .system("archivebox"),
                               aliases: ["Snapshots", "快照", "Resource Snapshots", "资源快照"], betaFeature: .tools,
                               isSelected: !workspace.showingCommandHistory && workspace.auxiliaryPage?.isSnapshotHistory == true) {
                    workspace.openAuxiliary(.snapshots())
                },
                NavigationItem(id: "desktopResourceCatalog", title: studioText("自定义资源"), icon: .system("puzzlepiece.extension"),
                               aliases: ["Custom Resources", "CRD", "CRDs", "Browse API Resources", "浏览 API 资源", "API 资源目录"],
                               isSelected: !workspace.showingCommandHistory
                                   && (workspace.isShowingCustomResources || selectedKind?.group == .discovered),
                               activate: workspace.openCustomResources)
            ])
        ]
        guard workspace.showsAIWorkbench else { return sections }
        return sections.map { section in
            NavigationSection(id: section.id, items: section.items.map { item in
                var entry = item
                entry.isSelected = entry.id == "desktopAIWorkbench"
                return entry
            })
        }
    }

    private func resourceItem(_ kind: DesktopResourceKind) -> NavigationItem {
        let icon: SidebarIcon = switch kind {
        case .statefulsets: .asset(.sidebarStatefulSets)
        case .jobs, .cronjobs: .asset(.sidebarBatch)
        case .services: .asset(.sidebarServices)
        case .ingresses: .asset(.sidebarIngress)
        case .horizontalpodautoscalers: .asset(.sidebarHPA)
        case .clusterroles: .asset(.sidebarClusterRoles)
        case .configmaps: .system("doc.text")
        case .secrets: .system("key")
        case .events: .system("bell")
        case .clusterrolebindings: .system("link.circle")
        default: .system(kind.symbol)
        }
        return NavigationItem(id: DesktopSidebarLayout.resourceID(kind), title: kind.navigationTitle, icon: icon,
                              help: kind == .horizontalpodautoscalers ? studioText("水平自动伸缩（HPA）") : nil,
                              aliases: kind.navigationAliases, betaFeature: kind.group.betaFeature,
                              isSelected: selectedKind == kind) {
            workspace.setKind(kind)
        }
    }

    var body: some View {
        let sections = navigationSections
        let layout = DesktopSidebarLayout(
            defaults: sections.map { .init(title: $0.id, ids: $0.items.map(\.id)) },
            savedOrder: savedOrder, legacyPins: legacyPins, legacyFavorites: legacyFavorites, savedHidden: savedHidden
        )
        let availableSections = sections.compactMap { section -> NavigationSection? in
            let items = section.items.filter { $0.betaFeature.map(workspace.shows) ?? true }
            return items.isEmpty ? nil : .init(id: section.id, items: items)
        }
        let items = Dictionary(uniqueKeysWithValues: availableSections.flatMap(\.items).map { ($0.id, $0) })
        let visible = layout.visibleRows(available: Set(items.keys))
        let activeInCatalog = !visible.contains { items[$0]?.isSelected == true }

        VStack(spacing: 0) {
            if !visible.isEmpty {
                DesktopSidebarOrderList(ids: visible, tint: selectedTint, canMove: layout.canMove(_:onto:),
                                        move: { moveEntry($0, to: $1, in: visible, layout: layout) }) { id, index in
                    if let item = items[id] {
                        sidebarItem(item, at: index, in: visible, layout: layout)
                    } else {
                        sidebarDivider.frame(height: 9).accessibilityHidden(true)
                    }
                }
                .padding(.top, 6)
                sidebarDivider.padding(.vertical, 5)
            }
            catalogButton(availableSections, items: items, layout: layout, selected: activeInCatalog)
                .padding(.top, visible.isEmpty ? 8 : 0).padding(.bottom, 8)
            Spacer(minLength: 0).layoutPriority(-1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopResourceSidebar")
        .onChange(of: workspace.resourceFinder?.id) { _, request in
            if request != nil { showingCatalog = false }
        }
    }

    private var sidebarDivider: some View {
        Rectangle()
            .fill(contrast == .increased ? palette.muted : palette.border)
            .frame(width: workspace.showsSidebarLabels ? Self.expandedWidth - 32 : 24, height: pixelLength)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func sidebarItem(_ item: NavigationItem, at index: Int, in ids: [String], layout: DesktopSidebarLayout) -> some View {
        let canMoveUp = index > 0 && layout.canMove(item.id, onto: ids[index - 1])
        let canMoveDown = index + 1 < ids.count && layout.canMove(item.id, onto: ids[index + 1])
        let hideTitle = studioText("在侧栏隐藏")
        let button = Button(action: item.activate) {
            railIcon(item.icon, selected: item.isSelected, title: item.title)
                .overlay(alignment: .topTrailing) {
                    if item.id == "desktopAIWorkbench" {
                        DesktopSidebarAIStatus(assistant: workspace.aiAssistant)
                            .padding(5).allowsHitTesting(false)
                    }
                }
                #if DESKTOP_GUI_REGRESSION
                .background {
                    if item.id == "desktopAIWorkbench" { DesktopGUIRegression.probe(.aiWorkbenchEntry) }
                }
                #endif
        }
        .buttonStyle(.plain)
        .disabled(!item.isEnabled)
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(item.isSelected ? .isSelected : [])
        .accessibilityIdentifier(item.id)
        .help(item.help ?? item.title)
        .contextMenu {
            Button(studioText("上移")) { moveEntry(item.id, to: index - 1, in: ids, layout: layout) }.disabled(!canMoveUp)
            Button(studioText("下移")) { moveEntry(item.id, to: index + 1, in: ids, layout: layout) }.disabled(!canMoveDown)
            Divider()
            Button(hideTitle) { setVisibility(of: item.id, to: false) }
        }
        .accessibilityActions {
            if canMoveUp { Button(studioText("上移")) { moveEntry(item.id, to: index - 1, in: ids, layout: layout) } }
            if canMoveDown { Button(studioText("下移")) { moveEntry(item.id, to: index + 1, in: ids, layout: layout) } }
            Button(hideTitle) { setVisibility(of: item.id, to: false) }
        }
        if item.id == DesktopBetaPreferences.projectID, let projects {
            button.popover(isPresented: $showingProjects, arrowEdge: .trailing) {
                ProjectLauncher(projects: projects, current: nil) { showingProjects = false }
            }
        } else { button }
    }

    private func moveEntry(_ id: String, to index: Int, in displayed: [String], layout: DesktopSidebarLayout) {
        guard displayed.indices.contains(index),
              let reordered = layout.moving(id, onto: displayed[index], among: Set(displayed)) else { return }
        withAnimation(PanelMotion.feedback(reduceMotion)) {
            savedOrder = reordered.joined(separator: ",")
        }
    }

    private func setVisibility(of id: String, to isVisible: Bool) {
        var hidden = Set(DesktopSidebarLayout.decode(savedHidden))
        if isVisible { hidden.remove(id) }
        else { hidden.insert(id) }
        savedHidden = hidden.sorted().joined(separator: ",")
    }

    private func railIcon(_ icon: SidebarIcon, selected: Bool, highlighted: Bool = false, title: String? = nil) -> some View {
        let expanded = workspace.showsSidebarLabels && title != nil
        return HStack(spacing: 4) {
            icon.image(size: 16)
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(selected || highlighted ? selectedTint : palette.muted)
                .frame(width: 32)
            if expanded, let title {
                Text(title).font(.callout.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? selectedTint : palette.ink)
                    .lineLimit(1).allowsTightening(true).minimumScaleFactor(0.88)
                    .padding(.trailing, 5)
            }
        }
        .frame(width: expanded ? Self.expandedWidth - 16 : 36, height: Self.iconHeight,
               alignment: expanded ? .leading : .center)
        .background(selected ? selectionBackground : .clear, in: .rect(cornerRadius: 7))
        .contentShape(.rect(cornerRadius: 7))
    }

    private func catalogButton(_ sections: [NavigationSection], items: [String: NavigationItem],
                               layout: DesktopSidebarLayout, selected: Bool) -> some View {
        Button {
            catalogSearch = ""
            catalogProjects = false
            managingSidebar = false
            showingCatalog = true
        } label: {
            railIcon(.system("ellipsis"), selected: selected, highlighted: showingCatalog, title: studioText("更多"))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(studioText("更多资源与功能"))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("desktopSidebarMore")
        .help(studioText("更多资源与功能"))
        .popover(isPresented: $showingCatalog, arrowEdge: .trailing) {
            if catalogProjects, let projects {
                ProjectLauncher(projects: projects, current: nil) { showingCatalog = false }
            } else if managingSidebar { sidebarManager(items, layout: layout) }
            else { navigationCatalog(sections) }
        }
    }

    private func matchingSections(_ sections: [NavigationSection], search query: String) -> [NavigationSection] {
        return sections.compactMap { section -> NavigationSection? in
            let items = section.items.filter { item in
                query.isEmpty || ([item.title, section.title, section.id] + item.aliases).contains { $0.localizedStandardContains(query) }
            }
            return items.isEmpty ? nil : .init(id: section.id, items: items)
        }
    }

    #if DESKTOP_GUI_REGRESSION
    func catalogTitles(matching search: String) -> [String: String] {
        let items = matchingSections(navigationSections, search: search).flatMap(\.items)
            .filter { $0.betaFeature.map(workspace.shows) ?? true }
        return Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.title) })
    }
    #endif

    private func navigationCatalog(_ sections: [NavigationSection]) -> some View {
        let query = catalogSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = matchingSections(sections, search: query)
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(studioText("更多资源与功能")).font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button { showingCatalog = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(studioText("关闭"))
            }
            TextField(studioText("在导航中搜索"), text: $catalogSearch)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("desktopNavigationSearch")
                .onSubmit {
                    let matches = filtered.flatMap(\.items)
                    guard !query.isEmpty, matches.count == 1, let item = matches.first, item.isEnabled else { return }
                    activate(item)
                }

            if filtered.isEmpty {
                Text(studioText("没有符合筛选条件的结果"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 10)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        ForEach(filtered) { section in
                            VStack(alignment: .leading, spacing: 1) {
                                sectionHeading(section.title)
                                ForEach(section.items) { catalogRow($0) }
                            }
                        }
                    }
                }
                .frame(maxHeight: 350)
            }
            Divider()
            Button {
                managedSelection = nil
                managingSidebar = true
            } label: {
                Label(studioText("管理侧栏"), systemImage: "sidebar.left")
            }
            .accessibilityIdentifier("desktopManageSidebar")
        }
        .padding(12)
        .frame(width: 310)
        .accessibilityIdentifier("desktopNavigationCatalog")
    }

    private func sectionHeading(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.leading, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }

    private func catalogIcon(_ item: NavigationItem) -> some View {
        item.icon.image(size: 14)
            .frame(width: 18)
            .accessibilityHidden(true)
    }

    private func catalogRow(_ item: NavigationItem) -> some View {
        Button { activate(item) } label: {
            HStack(spacing: 6) {
                catalogIcon(item)
                    .foregroundStyle(item.isSelected ? selectedTint : .primary)
                Text(item.title).lineLimit(1)
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .background(item.isSelected ? selectionBackground : .clear, in: .rect(cornerRadius: 5))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!item.isEnabled)
        .accessibilityAddTraits(item.isSelected ? .isSelected : [])
        .accessibilityIdentifier("desktopCatalog-" + item.id)
        .help(item.help ?? item.title)
    }

    private func sidebarManager(_ items: [String: NavigationItem], layout: DesktopSidebarLayout) -> some View {
        let groups = layout.groups.filter { group in group.ids.contains { items[$0] != nil } }
        let headings = Dictionary(uniqueKeysWithValues: groups.compactMap { group in
            group.ids.first.map { ("heading-" + $0, group.title) }
        })
        let entries = groups.flatMap { group in
            ["heading-" + group.ids[0]] + group.ids.filter { items[$0] != nil || DesktopSidebarLayout.isSeparator($0) }
        }

        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(studioText("管理侧栏")).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(studioText("完成")) { managingSidebar = false }
                    .accessibilityIdentifier("desktopSidebarManagementDone")
            }
            DesktopSidebarOrderList(ids: entries, tint: selectedTint, canMove: layout.canMove(_:onto:),
                                    move: { moveEntry($0, to: $1, in: entries, layout: layout) }) { id, index in
                if let heading = headings[id] {
                    sectionHeading(StudioTranslations.lookup(heading)).padding(.top, 4)
                } else {
                    managedRow(id, at: index, in: entries, item: items[id], layout: layout)
                }
            }
            .frame(maxHeight: 350)
            Divider()
            HStack {
                Button {
                    guard let id = managedSelection, let index = layout.order.firstIndex(of: id) else { return }
                    var order = layout.order
                    let separator = DesktopSidebarLayout.newSeparator()
                    order.insert(separator, at: index + 1)
                    savedOrder = order.joined(separator: ",")
                    managedSelection = separator
                } label: {
                    Label(studioText("添加分隔线"), systemImage: "plus")
                }
                .disabled(managedSelection.flatMap { items[$0] } == nil)
                .accessibilityIdentifier("desktopAddSidebarSeparator")
                Spacer()
                Button(studioText("恢复默认布局")) {
                    savedOrder = ""
                    savedHidden = ""
                    managedSelection = nil
                }
                .accessibilityIdentifier("desktopResetSidebar")
            }
        }
        .padding(12)
        .frame(width: 310)
        .accessibilityIdentifier("desktopSidebarManagement")
    }

    private func managedRow(_ id: String, at index: Int, in entries: [String], item: NavigationItem?,
                            layout: DesktopSidebarLayout) -> some View {
        let title = item?.title ?? studioText("分隔线")
        let canMoveUp = index > 0 && layout.canMove(id, onto: entries[index - 1])
        let canMoveDown = index + 1 < entries.count && layout.canMove(id, onto: entries[index + 1])
        let removeTitle = studioText("删除分隔线")
        let remove = {
            savedOrder = layout.order.filter { $0 != id }.joined(separator: ",")
            if managedSelection == id { managedSelection = nil }
        }
        let visibilityTitle = studioText("在侧栏显示 \(title)")
        return HStack(spacing: 6) {
            Button { managedSelection = id } label: {
                HStack(spacing: 8) {
                    Image(systemName: "line.3.horizontal").foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    if let item { catalogIcon(item) }
                    Text(title).lineLimit(1)
                    if item == nil { Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1) }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(managedSelection == id ? .isSelected : [])
            .accessibilityIdentifier("desktopSidebarManaged-" + id)
            .help(studioText("拖动以排序"))

            if item != nil {
                Toggle(visibilityTitle, isOn: Binding(get: { !layout.hidden.contains(id) }, set: {
                    setVisibility(of: id, to: $0)
                }))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .accessibilityLabel(visibilityTitle)
                .accessibilityIdentifier("desktopSidebarVisibility-" + id)
                .help(visibilityTitle)
            } else {
                Button(action: remove) {
                    Label(removeTitle, systemImage: "minus.circle").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("desktopRemoveSidebarSeparator")
                .help(removeTitle)
            }
        }
        .padding(.horizontal, 6)
        .background(managedSelection == id ? selectionBackground : .clear, in: .rect(cornerRadius: 5))
        .contextMenu {
            Button(studioText("上移")) { moveEntry(id, to: index - 1, in: entries, layout: layout) }.disabled(!canMoveUp)
            Button(studioText("下移")) { moveEntry(id, to: index + 1, in: entries, layout: layout) }.disabled(!canMoveDown)
            if item == nil {
                Divider()
                Button(removeTitle, action: remove)
            }
        }
        .accessibilityActions {
            if canMoveUp { Button(studioText("上移")) { moveEntry(id, to: index - 1, in: entries, layout: layout) } }
            if canMoveDown { Button(studioText("下移")) { moveEntry(id, to: index + 1, in: entries, layout: layout) } }
            if item == nil { Button(removeTitle, action: remove) }
        }
    }

    private func activate(_ item: NavigationItem) {
        if item.id == DesktopBetaPreferences.projectID, let projects {
            if projects.hasHistory { catalogProjects = true }
            else {
                showingCatalog = false
                DispatchQueue.main.async { projects.choose() }
            }
            return
        }
        showingCatalog = false
        item.activate()
    }
}

private struct DesktopSidebarOrderList<Row: View>: View {
    let ids: [String]
    let tint: Color
    let canMove: (String, String) -> Bool
    let move: (String, Int) -> Void
    @ViewBuilder let row: (String, Int) -> Row

    @Namespace private var viewportSpace
    @Namespace private var contentSpace
    @State private var scrollPosition = ScrollPosition()
    @State private var scrollGeometry = ScrollMetrics()
    @State private var rowCenters: [String: CGFloat] = [:]
    @GestureState private var drag: RowDrag?

    private struct RowDrag {
        let id: String
        let location: CGPoint
    }

    private struct ScrollMetrics: Equatable {
        var viewport: CGSize = .zero
        var offset: CGFloat = 0
        var maxOffset: CGFloat = 0
        var contentHeight: CGFloat?

        func contains(_ point: CGPoint) -> Bool { CGRect(origin: .zero, size: viewport).contains(point) }
    }

    var body: some View {
        let insertion = drag.flatMap(insertionIndex)
        let scrollDirection = dragScrollDirection
        ScrollView {
            VStack(spacing: DesktopResourceSidebar.rowSpacing) {
                ForEach(Array(ids.enumerated()), id: \.element) { index, id in
                    let insertingAtEnd = insertion == ids.count && index == ids.count - 1
                    row(id, index)
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(contentSpace)).midY } action: {
                            rowCenters[id] = $0
                        }
                        .opacity(drag?.id == id ? 0.55 : 1)
                        .highPriorityGesture(reorderGesture(id, at: index), including: ids.count > 1 ? .all : .none)
                        .overlay(alignment: insertingAtEnd ? .bottom : .top) {
                            if insertion == index || insertingAtEnd {
                                Capsule().fill(tint).frame(height: 2).offset(y: insertingAtEnd ? 2 : -2)
                                    .allowsHitTesting(false).accessibilityHidden(true)
                            }
                        }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, DesktopResourceSidebar.rowSpacing / 2)
            .coordinateSpace(name: contentSpace)
        }
        .coordinateSpace(name: viewportSpace)
        .scrollPosition($scrollPosition)
        .onScrollGeometryChange(for: ScrollMetrics.self) { geometry in
            ScrollMetrics(viewport: geometry.containerSize, offset: geometry.contentOffset.y,
                          maxOffset: max(0, geometry.contentSize.height - geometry.containerSize.height),
                          contentHeight: geometry.contentSize.height)
        } action: { _, geometry in
            scrollGeometry = geometry
        }
        .onChange(of: ids) { _, current in
            let active = Set(current)
            rowCenters = rowCenters.filter { active.contains($0.key) }
        }
        .task(id: scrollDirection) {
            guard scrollDirection != 0 else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard !Task.isCancelled, dragScrollDirection == scrollDirection else { return }
                let offset = scrollGeometry.offset + CGFloat(scrollDirection) * 10
                scrollPosition.scrollTo(y: min(max(0, offset), scrollGeometry.maxOffset))
            }
        }
        .frame(maxHeight: scrollGeometry.contentHeight)
    }

    private var dragScrollDirection: Int {
        guard let point = drag?.location, scrollGeometry.contains(point) else { return 0 }
        let edge = min(30, scrollGeometry.viewport.height / 3)
        if point.y < edge, scrollGeometry.offset > 0 { return -1 }
        if point.y > scrollGeometry.viewport.height - edge, scrollGeometry.offset < scrollGeometry.maxOffset { return 1 }
        return 0
    }

    private func insertionIndex(for drag: RowDrag) -> Int? {
        guard scrollGeometry.contains(drag.location), let source = ids.firstIndex(of: drag.id),
              ids.allSatisfy({ rowCenters[$0] != nil }) else { return nil }
        let contentY = drag.location.y + scrollGeometry.offset
        let insertion = ids.firstIndex { rowCenters[$0].map { contentY < $0 } ?? false } ?? ids.count
        let destination = insertion > source ? insertion - 1 : insertion
        return canMove(drag.id, ids[destination]) ? insertion : nil
    }

    private func reorderGesture(_ id: String, at index: Int) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(viewportSpace))
            .updating($drag) { value, state, _ in state = RowDrag(id: id, location: value.location) }
            .onEnded { value in
                if let insertion = insertionIndex(for: RowDrag(id: id, location: value.location)) {
                    move(id, insertion > index ? insertion - 1 : insertion)
                }
            }
    }
}

private struct DesktopSidebarLayout {
    struct Group {
        let title: String
        var ids: [String]
    }

    static let homeID = "desktopOpenPulse"
    private static let separatorPrefix = "desktopSidebarDivider-"

    let order: [String]
    let hidden: Set<String>
    let groups: [Group]

    init(defaults: [Group], savedOrder: String?, legacyPins: String?, legacyFavorites: String?, savedHidden: String) {
        let groupIndices = Dictionary(uniqueKeysWithValues: defaults.enumerated().flatMap { index, group in
            group.ids.map { ($0, index) }
        })
        let previousOrder: [String]
        if let savedOrder {
            previousOrder = Self.decode(savedOrder)
        } else if let legacyPins {
            previousOrder = Self.decode(legacyPins).map { id in
                switch id {
                case "desktopResource-jobs", "desktopResource-cronjobs": Self.resourceID(.cronjobs)
                default: id
                }
            }
        } else {
            previousOrder = Self.decode(legacyFavorites ?? "").compactMap { DesktopResourceKind(rawValue: $0).map(Self.resourceID) }
        }

        var seen: Set<String> = []
        var ordered = previousOrder.filter { id in
            (groupIndices[id] != nil || Self.isSeparator(id)) && seen.insert(id).inserted
        }
        if savedOrder == nil, !ordered.isEmpty {
            // These two entries lived above the customizable list in the legacy layout.
            let leading = [Self.homeID, Self.resourceID(.pods)].filter { groupIndices[$0] != nil }
            ordered.removeAll { leading.contains($0) }
            ordered.insert(contentsOf: leading, at: 0)
        }

        for (groupIndex, group) in defaults.enumerated() {
            let ranks = Dictionary(uniqueKeysWithValues: group.ids.enumerated().map { ($0.element, $0.offset) })
            // Fill gaps without sorting entries that the user has already arranged.
            for (rank, id) in group.ids.enumerated() where !ordered.contains(id) {
                let laterInGroup = ordered.firstIndex { existing in ranks[existing].map { $0 > rank } ?? false }
                let endOfGroup = ordered.lastIndex { ranks[$0] != nil }.map { $0 + 1 }
                let nextGroup = ordered.firstIndex { existing in groupIndices[existing].map { $0 > groupIndex } ?? false }
                ordered.insert(id, at: laterInGroup ?? endOfGroup ?? nextGroup ?? ordered.count)
            }
        }

        order = ordered
        hidden = Set(Self.decode(savedHidden))
        var sections: [Group] = []
        var leadingSeparators: [String] = []
        var lastGroupIndex: Int?
        for id in ordered {
            if let groupIndex = groupIndices[id] {
                if groupIndex != lastGroupIndex {
                    sections.append(Group(title: defaults[groupIndex].title, ids: leadingSeparators))
                    leadingSeparators.removeAll()
                    lastGroupIndex = groupIndex
                }
                sections[sections.count - 1].ids.append(id)
            } else if sections.isEmpty {
                leadingSeparators.append(id)
            } else {
                sections[sections.count - 1].ids.append(id)
            }
        }
        groups = sections
    }

    static func isSeparator(_ id: String) -> Bool { id.hasPrefix(separatorPrefix) }
    static func newSeparator() -> String { separatorPrefix + UUID().uuidString }

    static func resourceID(_ kind: DesktopResourceKind) -> String {
        if kind == .jobs || kind == .cronjobs { return "desktopResourceBatch" }
        return "desktopResource-" + kind.rawValue
    }

    static func decode(_ value: String) -> [String] {
        value.split(separator: ",").map(String.init)
    }

    func visibleRows(available: Set<String>) -> [String] {
        var rows: [String] = []
        for group in groups {
            var needsDivider = !rows.isEmpty
            for id in group.ids {
                if Self.isSeparator(id) {
                    needsDivider = !rows.isEmpty
                } else if available.contains(id), !hidden.contains(id) {
                    if needsDivider { rows.append("divider-before-" + id) }
                    rows.append(id)
                    needsDivider = false
                }
            }
        }
        return rows
    }

    func canMove(_ id: String, onto target: String) -> Bool {
        id != target && groups.contains { $0.ids.contains(id) && $0.ids.contains(target) }
    }

    func moving(_ id: String, onto target: String, among displayed: Set<String>) -> [String]? {
        guard canMove(id, onto: target) else { return nil }
        let slots = order.indices.filter { displayed.contains(order[$0]) }
        var visible = slots.map { order[$0] }
        guard let source = visible.firstIndex(of: id), let destination = visible.firstIndex(of: target) else { return nil }
        visible.remove(at: source)
        visible.insert(id, at: destination)
        var reordered = order
        for (slot, entry) in zip(slots, visible) { reordered[slot] = entry }
        return reordered
    }
}

private struct DesktopSidebarAIStatus: View {
    @ObservedObject var assistant: DesktopAIAssistant
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let status = DesktopAIActivityBadge.Status(assistant)
        if status.running > 0 || status.unread > 0 {
            Image(systemName: "circle.fill").font(.system(size: 7))
                .foregroundStyle(Color.accentColor)
                .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion && status.running > 0)
                .accessibilityLabel(status.details.joined(separator: ", "))
        }
    }
}
