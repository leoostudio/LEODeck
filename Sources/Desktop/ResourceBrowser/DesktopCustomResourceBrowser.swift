import SwiftUI

/// The existing workspace navigation is the leading column of this page.
struct DesktopCustomResourceBrowser: View {
    @ObservedObject var workspace: DesktopWorkspace
    let initialScope: DesktopCustomResourceCatalogScope

    typealias Catalog = DesktopCustomResourceCatalog

    @Environment(\.colorScheme) private var scheme
    @State private var scope: DesktopCustomResourceCatalogScope?
    @State private var selectedEntryID: String?
    @State private var versionName: String?
    @State private var definitionVersionName: String?
    @State private var selection: Selection?
    @State private var catalogSearch = ""
    @State private var resultSearch = ""
    @State private var healthFilter: DesktopCustomResourceHealth?
    @State private var collapsedGroups: Set<String> = []
    @State private var compactTypesPresented = false
    @State private var loadedCatalog: LoadedCatalog?
    @State private var loadedInstances: LoadedInstances?
    @State private var catalogRefresh = 0
    @State private var catalogGeneration = 0
    @State private var instanceRefresh = 0
    @FocusState private var focusedRow: Selection?
    @FocusState private var resultSearchFocused: Bool

    private enum Selection: Hashable {
        case definition(String)
        case instance(String)
    }

    private struct CatalogRequest: Equatable {
        let connection: DesktopConnection
        let inventoryIdentity: UUID
        let refresh: Int
    }

    private struct LoadedCatalog {
        let request: CatalogRequest
        let result: Result<Catalog, any Error>
    }

    private struct InstanceScope: Equatable {
        let connection: DesktopConnection
        let inventoryIdentity: UUID
        let namespace: DesktopNamespace
        let workspaceNamespace: DesktopNamespace
        let entry: String
        let version: String
    }

    private struct InstanceRequest: Equatable {
        let scope: InstanceScope
        let generation: Int
        let revision: Int
        let refresh: Int
        let pollSeconds: Int?
    }

    private struct LoadedInstances {
        let request: InstanceRequest
        let result: Result<[Catalog.Instance], any Error>
    }

    private struct CatalogGroup: Identifiable {
        let id: String
        let entries: [Catalog.Entry]
        var title: String { id.isEmpty ? studioText("核心 API") : id }
    }

    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var effectiveScope: DesktopCustomResourceCatalogScope { scope ?? initialScope }
    private var catalogResult: Result<Catalog, any Error>? {
        guard let loadedCatalog, loadedCatalog.request.connection == workspace.connection,
              loadedCatalog.request.inventoryIdentity == workspace.inventoryAccess.identity else { return nil }
        return loadedCatalog.result
    }
    private var catalog: Catalog? { try? catalogResult?.get() }

    private var scopeBinding: Binding<DesktopCustomResourceCatalogScope> {
        Binding(get: { effectiveScope }, set: { changeScope($0) })
    }

    private var entries: [Catalog.Entry] {
        (catalog?.entries ?? []).filter { effectiveScope == .all || $0.source == .customDefinition }
    }

    private var selectedEntry: Catalog.Entry? {
        entries.first { $0.id == selectedEntryID }
    }

    private var selectedVersion: Catalog.Version? {
        guard let selectedEntry else { return nil }
        return selectedEntry.versions.first { $0.served && $0.name == versionName } ?? selectedEntry.preferredVersion
    }

    private var hasEmptyInstanceList: Bool {
        if case .success(let rows) = instanceResult { return rows.isEmpty }
        return false
    }

    private var showsResultsSearch: Bool {
        guard workspace.connection != nil else { return false }
        if selectedEntry != nil {
            return selectedVersion != nil && !hasEmptyInstanceList
        }
        if case .success = catalogResult { return !entries.isEmpty }
        return true
    }

    private var catalogEntries: [Catalog.Entry] {
        entries.filter { matches($0, query: resultSearch) }
    }

    private var groups: [CatalogGroup] {
        let indexed = Dictionary(grouping: entries.filter { matches($0, query: catalogSearch) }, by: \.group)
        return indexed.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { group in
            let items = (indexed[group] ?? []).sorted { $0.kind.localizedStandardCompare($1.kind) == .orderedAscending }
            return CatalogGroup(id: group, entries: items)
        }
    }

    private var allGroupsExpanded: Bool {
        groups.allSatisfy { !collapsedGroups.contains($0.id) }
    }

    private var catalogRequest: CatalogRequest? {
        workspace.connection.map {
            .init(connection: $0, inventoryIdentity: workspace.inventoryAccess.identity, refresh: catalogRefresh)
        }
    }

    private var instanceRequest: InstanceRequest? {
        guard let connection = workspace.connection, let selectedEntry, let selectedVersion else { return nil }
        let configuredNamespaces = selectedEntry.group.isEmpty && selectedEntry.plural == "namespaces"
            && workspace.namespace.configuredNames != nil
        let namespace = selectedEntry.namespaced || configuredNamespaces ? workspace.namespace : .all
        let location = InstanceScope(connection: connection, inventoryIdentity: workspace.inventoryAccess.identity,
                                     namespace: namespace, workspaceNamespace: workspace.namespace,
                                     entry: selectedEntry.id, version: selectedVersion.name)
        return .init(scope: location, generation: catalogGeneration, revision: workspace.revision,
                     refresh: instanceRefresh, pollSeconds: workspace.autoRefresh ? workspace.refreshIntervals[.resourceList] : nil)
    }

    private var instanceResult: Result<[Catalog.Instance], any Error>? {
        guard let loadedInstances, loadedInstances.request.scope == instanceRequest?.scope else { return nil }
        return loadedInstances.result
    }

    private var instances: [Catalog.Instance] { (try? instanceResult?.get()) ?? [] }

    private var searchedInstances: [Catalog.Instance] {
        let query = resultSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return instances }
        return instances.filter { $0.row.name.localizedStandardContains(query) || $0.row.namespace.localizedStandardContains(query) }
    }

    private var filteredInstances: [Catalog.Instance] {
        guard let healthFilter else { return searchedInstances }
        return searchedInstances.filter { $0.health == healthFilter }
    }

    private var inspectorGuide: DesktopCatalogGuideState? {
        guard workspace.connection != nil else { return nil }
        if let entry = selectedEntry {
            return .instances(entry, selectedVersion ?? defaultDefinitionVersion(entry), instanceListState)
        }
        return .catalog(effectiveScope, catalogListState)
    }

    private var catalogListState: DesktopCatalogGuideState.ListState {
        if let problem = catalogListProblem {
            return problem.denied ? .permissionDenied(problem.detail) : .unavailable(problem.detail)
        }
        guard catalog != nil else { return .loading }
        if entries.isEmpty { return .empty }
        return catalogEntries.isEmpty ? .filtered : .ready
    }

    private var instanceListState: DesktopCatalogGuideState.ListState {
        guard selectedVersion != nil else { return .unavailable(studioText("没有可用的 API 版本")) }
        switch instanceResult {
        case nil: return .loading
        case .failure(let error):
            if (error as? DesktopReadError)?.accessDenial == .forbidden {
                return .permissionDenied(error.localizedDescription)
            }
            return .unavailable(error.localizedDescription)
        case .success(let rows) where rows.isEmpty: return .empty
        case .success: return filteredInstances.isEmpty ? .filtered : .ready
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let drawerWidth = workspace.panes.catalogInspectorCompactLayout && workspace.isCatalogInspectorVisible
                ? DesktopCatalogInspectorLayout.drawerWidth(in: width) : 0
            let sidebarWidth: CGFloat = width >= 745 ? 198 : 175
            let inlineTypes = width >= DesktopCatalogInspectorLayout.browserMinimum && width - drawerWidth - sidebarWidth >= 250
            HStack(spacing: 0) {
                if inlineTypes {
                    typeSidebar
                        .frame(width: sidebarWidth)
                    Divider()
                }
                content(inlineTypes: inlineTypes)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.trailing, drawerWidth)
            .clipped()
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopCustomResourceBrowser")
        .onChange(of: workspace.connection) { _, _ in
            catalogSearch = ""
            collapsedGroups = []
            showCatalog()
        }
        .onChange(of: workspace.namespace) { _, _ in clearSelection() }
        .onChange(of: instanceRequest) { old, new in
            guard case .instance = selection else { return }
            if old?.scope != new?.scope { clearSelection() }
            else { updateInspection() }
        }
        .onChange(of: resultSearch) { _, _ in reconcileSelection() }
        .onChange(of: healthFilter) { _, _ in reconcileSelection() }
        .onChange(of: inspectorGuide, initial: true) { _, guide in
            if workspace.catalogGuide != guide { workspace.catalogGuide = guide }
        }
        .onChange(of: workspace.findRequest) { resultSearchFocused = showsResultsSearch }
        .onChange(of: workspace.revision) {
            if selectedEntryID == nil { catalogRefresh &+= 1 }
        }
        .onChange(of: workspace.isCatalogInspectorVisible) { _, visible in
            if !visible, selectionIsVisible { focusedRow = selection }
        }
        .task(id: catalogRequest) { [catalogRequest] in
            guard let catalogRequest else { return }
            await loadCatalog(catalogRequest)
        }
        .task(id: instanceRequest) { [instanceRequest, selectedVersion] in
            guard let instanceRequest, let selectedVersion else { return }
            await trackInstances(instanceRequest, version: selectedVersion)
        }
    }

    private func matches(_ entry: Catalog.Entry, query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return ([entry.kind, entry.group, entry.plural, fullName(entry)] + entry.shortNames)
            .contains { $0.localizedStandardContains(query) }
    }

    private var selectionIsVisible: Bool {
        switch selection {
        case .definition(let id): catalogEntries.contains { $0.id == id }
        case .instance(let id): filteredInstances.contains { $0.id == id }
        case nil: true
        }
    }

    private func loadCatalog(_ request: CatalogRequest) async {
        let result: Result<Catalog, any Error>
        do { result = .success(try await Catalog.load(in: request.connection)) }
        catch { result = .failure(error) }
        guard !Task.isCancelled, catalogRequest == request else { return }
        loadedCatalog = .init(request: request, result: result)
        catalogGeneration &+= 1
        if selectedEntryID != nil, selectedEntry == nil {
            showCatalog()
        } else {
            reconcileSelection()
            updateInspection()
        }
    }

    private func trackInstances(_ request: InstanceRequest, version: Catalog.Version) async {
        let watch = request.pollSeconds == nil ? nil : Catalog.watchSource(
            version, in: request.scope.connection, namespace: request.scope.namespace)
        var canWatch = watch != nil
        while !Task.isCancelled, instanceRequest == request {
            let result: Result<Catalog.InstanceSnapshot, any Error>
            do {
                result = .success(try await Catalog.snapshot(version, in: request.scope.connection,
                                                              namespace: request.scope.namespace))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled, instanceRequest == request else { return }
            loadedInstances = .init(request: request, result: result.map(\.instances))
            reconcileSelection()
            updateInspection()
            guard let seconds = request.pollSeconds, seconds > 0 else { return }
            if canWatch, let watch, let snapshot = try? result.get(), let version = snapshot.resourceVersion {
                do {
                    // Refresh from the API after a change so printer columns use the complete object.
                    if try await watchReportsChange(watch, version: version) {
                        try await Task.sleep(for: .milliseconds(400))
                        continue
                    }
                } catch is CancellationError {
                    return
                } catch {
                    canWatch = false
                    continue
                }
            }
            do { try await Task.sleep(for: .seconds(seconds)) }
            catch { return }
        }
    }

    private func watchReportsChange(_ source: DesktopWatchSource, version: String) async throws -> Bool {
        let subscription = try source.subscribe(version: version)
        defer { subscription.stop() }
        for try await event in subscription.events {
            switch event.change {
            case .upsert, .delete: return true
            case .bookmark: continue
            }
        }
        return false
    }

    private func refresh() {
        if selectedEntry == nil {
            if entries.isEmpty { loadedCatalog = nil }
            catalogRefresh &+= 1
        } else {
            if case .failure = instanceResult { loadedInstances = nil }
            instanceRefresh &+= 1
        }
    }

    private func changeScope(_ value: DesktopCustomResourceCatalogScope) {
        guard value != effectiveScope else { return }
        scope = value
        if selectedEntryID != nil, selectedEntry == nil { showCatalog() }
        else if !selectionIsVisible { clearSelection() }
    }

    private func showCatalog() {
        selectedEntryID = nil
        versionName = nil
        definitionVersionName = nil
        resultSearch = ""
        healthFilter = nil
        clearSelection()
        compactTypesPresented = false
    }

    private func openKind(_ entry: Catalog.Entry) {
        compactTypesPresented = false
        if selectedEntryID == entry.id { return }
        selectedEntryID = entry.id
        collapsedGroups.remove(entry.group)
        versionName = nil
        definitionVersionName = nil
        resultSearch = ""
        healthFilter = nil
        clearSelection()
    }

    private func changeVersion(_ version: String) {
        guard selectedVersion?.name != version else { return }
        versionName = version
        healthFilter = nil
        clearSelection()
    }

    private func selectDefinition(_ selection: Selection) {
        guard case .definition(let id) = selection, let connection = workspace.connection,
              let entry = catalogEntries.first(where: { $0.id == id }) else { return }
        self.selection = selection
        workspace.inspectCatalogResource(definitionTarget(entry), in: connection,
                                         namespace: workspace.namespace, allowEditing: false)
    }

    private func selectInstance(_ selection: Selection, scope: InstanceScope) {
        guard scope == instanceRequest?.scope, case .instance(let id) = selection,
              let entry = selectedEntry, let instance = filteredInstances.first(where: { $0.id == id }) else { return }
        self.selection = selection
        workspace.inspectCatalogResource(.instance(entry, instance.row), specializedRow: instance.specializedRow,
                                         in: scope.connection, namespace: scope.workspaceNamespace,
                                         allowEditing: allowEditing(entry))
    }

    private func definitionTarget(_ entry: Catalog.Entry) -> DesktopCustomResourceInspectorTarget {
        .definition(entry, entry.versions.first { $0.name == definitionVersionName } ?? defaultDefinitionVersion(entry))
    }

    private func defaultDefinitionVersion(_ entry: Catalog.Entry) -> Catalog.Version? {
        entry.preferredVersion ?? entry.versions.first(where: \.storage) ?? entry.versions.first
    }

    private func inspectSelectedDefinition(_ entry: Catalog.Entry) {
        guard entry.id == selectedEntryID, entry.definition != nil, let connection = workspace.connection else { return }
        definitionVersionName = selectedVersion?.name
        workspace.inspectCatalogResource(definitionTarget(entry), in: connection,
                                         namespace: workspace.namespace, allowEditing: false)
        if workspace.isCatalogInspectorVisible { workspace.inspectorTab = .schema }
    }

    private func updateInspection() {
        guard let inspection = workspace.catalogInspection,
              let connection = workspace.connection, inspection.connection == connection,
              inspection.namespace == workspace.namespace else { return }
        let target: DesktopCustomResourceInspectorTarget
        let specializedRow: DesktopResourceRow?
        let canEdit: Bool
        if inspection.target.row == nil {
            let id = inspection.target.entry.id
            guard let entry = selectedEntry?.id == id ? selectedEntry : catalogEntries.first(where: { $0.id == id }) else { return }
            let version = entry.versions.first { $0.name == inspection.target.definitionVersion?.name }
            target = .definition(entry, version)
            specializedRow = nil
            canEdit = false
        } else {
            guard case .instance(let id) = selection, let entry = selectedEntry,
                  let instance = filteredInstances.first(where: { $0.id == id }) else { return }
            target = .instance(entry, instance.row)
            specializedRow = instance.specializedRow
            canEdit = allowEditing(entry)
        }
        guard target.identity == inspection.target.identity else {
            workspace.clearCatalogInspection()
            return
        }
        workspace.updateCatalogInspection(target, specializedRow: specializedRow, in: connection,
                                          namespace: inspection.namespace, allowEditing: canEdit)
    }

    private func clearSelection() {
        selection = nil
        workspace.clearCatalogInspection()
    }

    private func reconcileSelection() {
        guard !selectionIsVisible else { return }
        if case .instance = selection, workspace.catalogInspection?.target.row == nil {
            selection = nil
        } else {
            clearSelection()
        }
    }

    private var typeSidebar: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(studioText("资源类型")).font(.headline)
                Spacer()
                let action = studioText(allGroupsExpanded ? "收起全部分组" : "展开全部分组")
                Button {
                    if allGroupsExpanded { collapsedGroups.formUnion(groups.map(\.id)) }
                    else { collapsedGroups.subtract(groups.map(\.id)) }
                } label: {
                    Label(action, systemImage: allGroupsExpanded ? "rectangle.compress.vertical" : "rectangle.expand.vertical")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help(action)
                .accessibilityLabel(action)
                .disabled(groups.isEmpty || !catalogSearch.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityIdentifier("desktopCustomResourceToggleGroups")
            }
            Picker(studioText("目录范围"), selection: scopeBinding) {
                Text(studioText("自定义")).tag(DesktopCustomResourceCatalogScope.custom)
                Text(studioText("全部 API")).tag(DesktopCustomResourceCatalogScope.all)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("desktopCustomResourceScope")
            TextField(studioText("搜索资源类型"), text: $catalogSearch, prompt: Text("Kind / API Group"))
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("desktopCustomResourceTypeSearch")
            ScrollView {
                LazyVStack(spacing: 3) {
                    sidebarButton(catalogTitle, icon: effectiveScope == .custom ? "doc.on.doc" : "list.bullet.rectangle",
                                  selected: selectedEntry == nil, action: showCatalog)
                        .accessibilityIdentifier("desktopCustomResourceDefinitions")
                    ForEach(groups) { group in
                        typeGroup(group)
                    }
                    if groups.isEmpty, !entries.isEmpty, !catalogSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(studioText("没有匹配的资源类型"))
                            .font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 5)
                        Button(studioText("清除搜索")) { catalogSearch = "" }
                            .controlSize(.small)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(10)
        .background(palette.surface)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopCustomResourceTypes")
    }

    private func typeGroup(_ group: CatalogGroup) -> some View {
        let searching = !catalogSearch.trimmingCharacters(in: .whitespaces).isEmpty
        let expanded = searching || !collapsedGroups.contains(group.id)
        let tint = groupTint(group)
        return VStack(alignment: .leading, spacing: 2) {
            Divider().padding(.vertical, 3)
            Button {
                if expanded { collapsedGroups.insert(group.id) }
                else { collapsedGroups.remove(group.id) }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .frame(width: 10)
                    Text(group.title).font(.caption.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 2)
                    Text(group.entries.count.formatted()).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
                .foregroundStyle(palette.muted)
                .padding(.horizontal, 4)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(searching)
            .help(studioText(expanded ? "收起分组" : "展开分组"))
            .accessibilityLabel(group.title)
            .accessibilityValue(studioText(expanded ? "已展开" : "已收起"))
            if expanded {
                ForEach(group.entries) { entry in
                    sidebarButton(entry.kind, icon: symbol(for: entry), tint: tint, selected: selectedEntryID == entry.id) {
                        openKind(entry)
                    }
                    .padding(.leading, 8)
                    .accessibilityIdentifier("desktopCustomResourceKind.\(entry.id)")
                }
            }
        }
    }

    private func sidebarButton(_ title: String, icon: String, tint: Color? = nil,
                               selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundStyle(tint ?? palette.reference).frame(width: 15)
                Text(title).lineLimit(1).help(title)
                Spacer(minLength: 0)
            }
            .font(.callout)
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? palette.reference.opacity(0.13) : .clear, in: .rect(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var catalogTitle: String {
        studioText(effectiveScope == .custom ? "资源定义" : "API 资源目录")
    }

    private func content(inlineTypes: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            header(inlineTypes: inlineTypes)
            Divider()
            contents
        }
    }

    private func header(inlineTypes: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if !inlineTypes || selectedEntry != nil {
                HStack(spacing: 6) {
                    if !inlineTypes {
                        Button {
                            compactTypesPresented.toggle()
                        } label: {
                            Label(studioText("资源类型"), systemImage: "sidebar.left")
                        }
                        .controlSize(.small)
                        .popover(isPresented: $compactTypesPresented, arrowEdge: .bottom) {
                            typeSidebar.frame(width: 215, height: 425)
                        }
                    }
                    if let selectedEntry {
                        Button(catalogTitle, action: showCatalog)
                            .buttonStyle(.borderless)
                            .font(.caption)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.tertiary)
                        Text(selectedEntry.group.isEmpty ? studioText("核心 API") : selectedEntry.group)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            HStack(spacing: 6) {
                Text(selectedEntry?.kind ?? catalogTitle)
                    .font(.title2.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    .accessibilityAddTraits(.isHeader)
                if let selectedEntry { sourceBadge(selectedEntry) }
                Spacer(minLength: 2)
                if !hasEmptyInstanceList, let selectedEntry, selectedEntry.definition != nil {
                    Button { inspectSelectedDefinition(selectedEntry) } label: {
                        ViewThatFits(in: .horizontal) {
                            Label(studioText("定义与 Schema"), systemImage: "doc.text").fixedSize()
                            Label(studioText("定义与 Schema"), systemImage: "doc.text").labelStyle(.iconOnly)
                        }
                    }
                    .controlSize(.small)
                    .help(studioText("定义与 Schema"))
                    .accessibilityLabel(studioText("定义与 Schema"))
                    .accessibilityIdentifier("desktopCustomResourceInspectDefinition")
                }
                let inspectorTitle = workspace.isCatalogInspectorVisible ? studioText("关闭检查器") : studioText("打开检查器")
                Button {
                    if workspace.isCatalogInspectorVisible { workspace.closeRightPane() }
                    else { workspace.showCatalogInspector() }
                } label: {
                    Label(inspectorTitle, systemImage: "sidebar.right").labelStyle(.iconOnly)
                }
                .controlSize(.small)
                .help(inspectorTitle)
                .accessibilityLabel(inspectorTitle)
                .accessibilityIdentifier("desktopCustomResourceToggleInspector")
                if !hasEmptyInstanceList {
                    Button(action: refresh) {
                        Label(studioText("刷新当前列表"), systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                    }
                    .controlSize(.small)
                    .help(studioText("刷新当前列表"))
                    .disabled(workspace.connection == nil)
                    .accessibilityIdentifier("desktopCustomResourceRefresh")
                }
            }
            if let entry = selectedEntry {
                let context = fullName(entry) + " · " + instanceScopeTitle(entry)
                Text(context)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    .help(instanceRequest?.scope.namespace.configuredNames?.joined(separator: ", ") ?? context)
            }
            if showsResultsSearch || selectedVersion != nil {
                resultsControls
            }
            if let guidance = compactGuidance {
                DesktopInspectorGuidanceView(guide: guidance, state: .ready, compact: true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private var compactGuidance: DesktopInspectorGuidance? {
        guard workspace.panes.catalogInspectorCompactLayout, !workspace.isCatalogInspectorVisible,
              workspace.catalogInspection == nil else { return nil }
        switch inspectorGuide {
        case .catalog(let scope, .ready):
            return DesktopCatalogInspectorGuide.catalogGuidance(scope)
        case .instances(let entry, _, .ready):
            return DesktopCatalogInspectorGuide.instanceGuidance(entry)
        default:
            return nil
        }
    }

    private var resultsControls: some View {
        HStack(spacing: 7) {
            if showsResultsSearch {
                let placeholder = studioText(selectedEntry == nil ? "搜索资源定义或类型" : "搜索实例名或命名空间")
                TextField(placeholder, text: $resultSearch)
                    .textFieldStyle(.roundedBorder)
                    .focused($resultSearchFocused)
                    .accessibilityIdentifier("desktopCustomResourceResultsSearch")
            }
            if let selectedEntry, let selectedVersion {
                let served = selectedEntry.versions.filter(\.served)
                if served.count > 1 {
                    Picker(studioText("API 版本"), selection: Binding(get: { selectedVersion.name }, set: changeVersion)) {
                        ForEach(served, id: \.name) { Text($0.name).tag($0.name) }
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .accessibilityIdentifier("desktopCustomResourceVersion")
                } else {
                    Text("API \(selectedVersion.name)")
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder private var contents: some View {
        if workspace.connection == nil {
            emptyState(studioText("选择 Context"), icon: "server.rack",
                       description: studioText("请在顶部环境栏选择 Context。")) { EmptyView() }
        } else if let entry = selectedEntry {
            instanceContent(entry)
        } else {
            catalogContent
        }
    }

    private var catalogListProblem: (title: String, detail: String, offersAllAPIs: Bool, denied: Bool)? {
        switch catalogResult {
        case .failure(let error):
            return (studioText("无法读取资源目录"), error.localizedDescription, false,
                    (error as? DesktopReadError)?.accessDenial == .forbidden)
        case .success(let catalog):
            if effectiveScope == .custom, let issue = catalog.crdIssue {
                return (studioText("当前无法读取 CRD 定义"), issue, true, catalog.crdAccessDenial == .forbidden)
            }
            if effectiveScope == .all, entries.isEmpty, let issue = catalog.discoveryIssue ?? catalog.crdIssue {
                let denial = catalog.discoveryIssue != nil ? catalog.discoveryAccessDenial : catalog.crdAccessDenial
                return (studioText("无法读取资源目录"), issue, false, denial == .forbidden)
            }
            return nil
        case nil:
            return nil
        }
    }

    private var catalogEmptyTitle: String {
        studioText(effectiveScope == .custom ? "当前 Context 没有自定义资源定义" : "没有可用的 API 资源")
    }

    @ViewBuilder private var catalogContent: some View {
        if catalogListProblem != nil || (catalog != nil && catalogEntries.isEmpty) {
            DesktopLocalGuide(label: studioText("核对资源目录"), lines: [
                effectiveScope == .custom
                    ? studioText("当前只查 CRD。先核对定义读取权限、API 组和可服务版本。")
                    : studioText("当前查全部 API。先核对发现结果是否完整，再检查 API 组和过滤条件。")
            ]).padding(.horizontal, 9)
        }
        if let problem = catalogListProblem {
            if problem.offersAllAPIs {
                emptyState(problem.title, icon: "exclamationmark.triangle", description: problem.detail, warning: true) {
                    HStack(spacing: 8) {
                        Button(studioText("重试"), action: refresh)
                            #if DESKTOP_GUI_REGRESSION
                            .background { DesktopGUIRegression.probe(.retry) }
                            #endif
                        Button(studioText("打开全部 API")) { changeScope(.all) }
                            #if DESKTOP_GUI_REGRESSION
                            .background { DesktopGUIRegression.probe(.allAPIs) }
                            #endif
                    }
                }
            } else {
                errorContent(problem.title, issue: problem.detail, retry: refresh)
            }
        } else if let catalog {
            VStack(alignment: .leading, spacing: 0) {
                if effectiveScope == .all {
                    if let issue = catalog.crdIssue {
                        notice(studioText("当前无法读取 CRD 定义"), issue: issue).padding(9)
                    }
                    if let issue = catalog.discoveryIssue {
                        notice(studioText("API 资源发现未完成，可能仅显示部分结果"), issue: issue).padding(9)
                    }
                }
                catalogResults
            }
        } else {
            loading(studioText("正在读取资源目录…"))
        }
    }

    @ViewBuilder private var catalogResults: some View {
        if entries.isEmpty, effectiveScope == .custom {
            emptyState(catalogEmptyTitle, icon: "list.bullet.rectangle",
                       description: studioText("可以在全部 API 中浏览集群提供的其他资源类型。")) {
                Button(studioText("打开全部 API")) { changeScope(.all) }
            }
        } else if entries.isEmpty {
            emptyState(catalogEmptyTitle, icon: "list.bullet.rectangle",
                       description: studioText("当前 Context 的 API 目录为空。")) {
                Button(studioText("刷新当前列表"), action: refresh)
            }
        } else if catalogEntries.isEmpty {
            emptyState(studioText("没有匹配的资源类型"), icon: "magnifyingglass",
                       description: studioText("请调整 Kind、API Group 或资源名称的搜索条件。")) {
                Button(studioText("清除搜索")) { resultSearch = "" }
            }
        } else {
            definitionTable(catalogEntries)
            footer(studioText("\(catalogEntries.count) 种资源"))
        }
    }

    private var instanceAccess: String {
        switch instanceListState {
        case .loading: studioText("正在读取…")
        case .permissionDenied: studioText("权限不足")
        case .unavailable: studioText("读取失败")
        case .empty, .filtered, .ready: studioText("读取正常")
        }
    }

    @ViewBuilder private func instanceContent(_ entry: Catalog.Entry) -> some View {
        if let version = selectedVersion {
            DesktopLocalGuide(label: studioText("核对资源目录"), lines: [
                version.api.groupVersion + " · " + entry.kind,
                entry.namespaced ? workspace.namespace.title : studioText("集群级"),
                "list · " + instanceAccess,
                studioText("发现资源类型和列出实例不能证明有权读取单个对象。请在详情页核对读取结果。")
            ]).padding(.horizontal, 9)
        }
        if selectedVersion == nil {
            emptyState(studioText("没有可用的 API 版本"), icon: "exclamationmark.circle",
                       description: studioText("此资源类型没有提供查询服务的 API 版本。请查看定义中的版本配置。"), warning: true) {
                if entry.definition != nil {
                    Button(studioText("查看定义版本")) {
                        inspectSelectedDefinition(entry)
                        workspace.inspectorTab = .versions
                    }
                }
            }
        } else {
            switch instanceResult {
            case nil:
                loading(studioText("正在读取实例…"))
            case .failure(let error):
                errorContent(instanceReadFailureTitle(error), issue: error.localizedDescription, retry: refresh)
            case .success where hasEmptyInstanceList:
                emptyInstances(entry)
            case .success:
                VStack(spacing: 0) {
                    if entry.source != .builtIn { healthFilters }
                    if filteredInstances.isEmpty {
                        emptyState(studioText("没有匹配的实例"), icon: "magnifyingglass",
                                   description: studioText("当前范围内有实例。请调整搜索条件或状态筛选。")) {
                            Button(studioText("清除筛选")) {
                                resultSearch = ""
                                healthFilter = nil
                            }
                        }
                    } else {
                        instanceTable(entry, rows: filteredInstances, column: selectedVersion?.summaryColumn)
                        footer(studioText("\(filteredInstances.count) 个实例"))
                    }
                }
            }
        }
    }

    private func instanceReadFailureTitle(_ error: any Error) -> String {
        let denied = (error as? DesktopReadError)?.accessDenial == .forbidden
        return studioText(denied ? "当前范围无权列出实例" : "无法读取资源实例")
    }

    private func emptyInstances(_ entry: Catalog.Entry) -> some View {
        let namespace = instanceRequest?.scope.namespace
        let title: String
        switch namespace {
        case .named(let name): title = studioText("\(name) 命名空间中没有 \(entry.kind) 实例")
        case .configured: title = studioText("已配置的命名空间范围内没有 \(entry.kind) 实例")
        case .all, nil:
            title = entry.namespaced ? studioText("所有命名空间中没有 \(entry.kind) 实例")
                : studioText("当前集群中没有 \(entry.kind) 实例")
        }
        let mayChangeNamespace = entry.namespaced || namespace?.configuredNames != nil
        let explanation = mayChangeNamespace
            ? studioText("可以在顶部环境栏切换命名空间，或刷新列表。")
            : studioText("可以刷新列表，确认集群中的最新结果。")
        return emptyState(title, icon: "tray", description: explanation) {
            HStack(spacing: 8) {
                Button(studioText("刷新当前列表"), action: refresh)
                    .accessibilityIdentifier("desktopCustomResourceRefresh")
                if entry.definition != nil {
                    Button(studioText("定义与 Schema")) { inspectSelectedDefinition(entry) }
                        .accessibilityIdentifier("desktopCustomResourceInspectDefinition")
                }
            }
        }
    }

    private var healthFilters: some View {
        let matches = searchedInstances
        let counts = matches.reduce(into: [DesktopCustomResourceHealth: Int]()) { $0[$1.health, default: 0] += 1 }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 5) {
                healthFilterButton(nil, count: matches.count)
                ForEach(DesktopCustomResourceHealth.allCases) { health in
                    healthFilterButton(health, count: counts[health, default: 0])
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    healthFilterButton(nil, count: matches.count)
                    healthFilterButton(.ready, count: counts[.ready, default: 0])
                    healthFilterButton(.progressing, count: counts[.progressing, default: 0])
                }
                HStack(spacing: 5) {
                    healthFilterButton(.failed, count: counts[.failed, default: 0])
                    healthFilterButton(.unknown, count: counts[.unknown, default: 0])
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(studioText("按状态筛选"))
    }

    private func healthFilterButton(_ health: DesktopCustomResourceHealth?, count: Int) -> some View {
        let title = health?.presentation.title ?? studioText("全部")
        let isSelected = healthFilter == health
        return Button { healthFilter = health } label: {
            HStack(spacing: 4) {
                if let health {
                    Image(systemName: health.symbol)
                        .foregroundStyle(palette.color(for: health.presentation.severity))
                        .accessibilityHidden(true)
                }
                Text(title).foregroundStyle(isSelected ? palette.reference : palette.ink)
                Text(count.formatted()).monospacedDigit().foregroundStyle(palette.muted)
            }
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(isSelected ? palette.reference.opacity(0.16) : palette.well, in: .rect(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(count.formatted())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("desktopCustomResourceHealth.\(health?.rawValue ?? "all")")
    }

    private func loading(_ title: String) -> some View {
        ProgressView(title).controlSize(.small)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func notice(_ title: String, issue: String) -> some View {
        Label(title, systemImage: "exclamationmark.triangle")
            .font(.callout).foregroundStyle(palette.warning)
            .help(issue)
            .accessibilityHint(issue)
    }

    private func errorContent(_ title: String, issue: String, retry: @escaping () -> Void) -> some View {
        emptyState(title, icon: "exclamationmark.circle", description: issue, warning: true) {
            Button(studioText("重试"), action: retry)
        }
    }

    private func emptyState<Actions: View>(_ title: String, icon: String, description: String, warning: Bool = false,
                                           @ViewBuilder actions: () -> Actions) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Label {
                    Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                } icon: {
                    Image(systemName: icon).foregroundStyle(warning ? palette.warning : palette.muted)
                }
                if warning { actions().controlSize(.small) }
                Text(description).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                if !warning { actions().controlSize(.small) }
            }
            .frame(maxWidth: 520, alignment: .leading)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func definitionTable(_ entries: [Catalog.Entry]) -> some View {
        GeometryReader { geometry in
            let showsScope = geometry.size.width >= 420
            let sourceWidth: CGFloat = 104
            let scopeWidth: CGFloat = 83
            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section {
                        ForEach(entries) { entry in
                            let item = Selection.definition(entry.id)
                            tableRow(item, name: entry.kind, onSelect: {
                                if selection != item { definitionVersionName = nil }
                                selectDefinition(item)
                            }) {
                                HStack(spacing: 8) {
                                    titleCell(entry.kind, subtitle: fullName(entry))
                                    sourceBadge(entry).frame(width: sourceWidth, alignment: .leading)
                                    if showsScope {
                                        Text(scopeTitle(entry)).font(.caption).foregroundStyle(.secondary)
                                            .frame(width: scopeWidth, alignment: .leading)
                                    }
                                    Color.clear.frame(width: 66, height: 1)
                                }
                            }
                            .overlay(alignment: .trailing) {
                                Button { openKind(entry) } label: {
                                    Text(studioText("查看实例")).font(.caption)
                                }
                                .controlSize(.small).buttonStyle(.borderless)
                                .accessibilityLabel(studioText("查看 \(entry.kind) 实例"))
                                .padding(.trailing, 9)
                            }
                            .accessibilityIdentifier("desktopCustomResourceDefinition.\(entry.id)")
                            Divider().padding(.horizontal, 7)
                        }
                    } header: {
                        tableHeader {
                            headerCell(studioText("Kind / 资源"))
                            headerCell(studioText("来源"), width: sourceWidth)
                            if showsScope { headerCell(studioText("范围"), width: scopeWidth) }
                            headerCell(studioText("实例"), width: 66)
                        }
                    }
                }
            }
            .accessibilityIdentifier("desktopCustomResourceDefinitionList")
        }
    }

    private func instanceTable(_ entry: Catalog.Entry, rows: [Catalog.Instance], column: Catalog.PrinterColumn?) -> some View {
        let scope = instanceRequest?.scope
        return GeometryReader { geometry in
            let showHealth = entry.source != .builtIn
            let keyColumn = geometry.size.width >= 335 ? column : nil
            let showAge = geometry.size.width >= (column == nil ? 285 : 410)
            let healthWidth: CGFloat = 91
            let keyWidth = min(144, floor(geometry.size.width * 0.25))
            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section {
                        ForEach(rows) { instance in
                            let row = instance.row
                            let item = Selection.instance(instance.id)
                            tableRow(item, name: row.name, onSelect: {
                                if let scope { selectInstance(item, scope: scope) }
                            }) {
                                HStack(spacing: 8) {
                                    titleCell(row.name, subtitle: entry.namespaced ? row.namespace : nil)
                                    if showHealth {
                                        StudioStatusLabel(instance.health.presentation, icon: instance.health.symbol)
                                            .lineLimit(1).frame(width: healthWidth, alignment: .leading)
                                    }
                                    if let keyColumn {
                                        printerCell(instance.columns[keyColumn.id])
                                            .frame(width: keyWidth, alignment: .leading)
                                    }
                                    if showAge { ageCell(row.created).frame(width: 64, alignment: .leading) }
                                }
                            }
                            .accessibilityValue([row.namespace, showHealth ? instance.health.presentation.title : ""]
                                .filter { !$0.isEmpty }.joined(separator: " · "))
                            .accessibilityIdentifier("desktopCustomResourceInstance.\(row.namespace).\(row.name)")
                            Divider().padding(.horizontal, 7)
                        }
                    } header: {
                        tableHeader {
                            headerCell(studioText(entry.namespaced ? "实例 / 命名空间" : "实例"))
                            if showHealth { headerCell(studioText("状态"), width: healthWidth) }
                            if let keyColumn {
                                headerCell(keyColumn.name, width: keyWidth).help(keyColumn.description)
                            }
                            if showAge { headerCell(studioText("年龄"), width: 64) }
                        }
                    }
                }
            }
            .accessibilityIdentifier("desktopCustomResourceInstanceList")
        }
    }

    private func tableRow<Content: View>(_ item: Selection, name: String, onSelect: @escaping () -> Void,
                                        @ViewBuilder content: () -> Content) -> some View {
        let selected = selection == item
        return Button(action: onSelect) {
            content()
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, minHeight: 33, alignment: .leading)
                .background(selected ? palette.reference.opacity(0.13) : .clear)
                .overlay(alignment: .leading) {
                    if selected { Rectangle().fill(palette.reference).frame(width: 3) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable()
        .focused($focusedRow, equals: item)
        .onKeyPress(.return) {
            onSelect()
            return .handled
        }
        .accessibilityLabel(name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func tableHeader<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8, content: content)
                .padding(.horizontal, 10).padding(.vertical, 6)
            Divider()
        }
        .background(palette.surface)
    }

    private func headerCell(_ title: String, width: CGFloat? = nil) -> some View {
        Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(width: width, alignment: .leading)
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
    }

    private func titleCell(_ title: String, subtitle: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.callout.weight(.medium)).foregroundStyle(palette.ink).lineLimit(1).truncationMode(.middle)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(title)
    }

    private func ageCell(_ created: String) -> some View {
        Group {
            if let date = DesktopCronJobTiming.timestamp(created) {
                Text(date, format: .relative(presentation: .numeric, unitsStyle: .narrow)).help(created)
            } else {
                Text("—")
            }
        }
        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
    }

    @ViewBuilder private func printerCell(_ value: String?) -> some View {
        if let value, !value.isEmpty {
            Text(value).font(.caption.monospaced()).foregroundStyle(palette.muted)
                .lineLimit(1).truncationMode(.middle).help(value)
        } else {
            Text("—").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func footer(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            Text(title).font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10).padding(.vertical, 6)
        }
    }

    private func groupTint(_ group: CatalogGroup) -> Color {
        if group.id.hasPrefix("cert-manager.") { return palette.configuration }
        if group.id.contains("networking") { return palette.network }
        return group.entries.contains { $0.source == .customDefinition } ? palette.reference : palette.muted
    }

    private func symbol(for entry: Catalog.Entry) -> String {
        switch entry.source {
        case .customDefinition: "square.stack.3d.up"
        case .builtIn: "cube"
        case .discovered: "network"
        }
    }

    private func sourceBadge(_ entry: Catalog.Entry) -> some View {
        let title: String
        let color: Color
        switch entry.source {
        case .customDefinition: (title, color) = ("CRD", palette.configuration)
        case .builtIn: (title, color) = (studioText("内置"), palette.network)
        case .discovered: (title, color) = (studioText("API 发现"), palette.muted)
        }
        return Label(title, systemImage: symbol(for: entry))
            .font(.caption2.weight(.medium)).lineLimit(1)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .foregroundStyle(color).background(color.opacity(0.12), in: .rect(cornerRadius: 4))
    }

    private func fullName(_ entry: Catalog.Entry) -> String {
        entry.group.isEmpty ? entry.plural : entry.plural + "." + entry.group
    }

    private func scopeTitle(_ entry: Catalog.Entry) -> String {
        studioText(entry.namespaced ? "命名空间级" : "集群级")
    }

    private func instanceScopeTitle(_ entry: Catalog.Entry) -> String {
        switch instanceRequest?.scope.namespace {
        case .named(let name): studioText("命名空间：\(name)")
        case .configured(let names): studioText("已配置的命名空间（\(names.count)）")
        case .all where entry.namespaced: studioText("全部命名空间")
        case .all, nil: scopeTitle(entry)
        }
    }

    private func allowEditing(_ entry: Catalog.Entry) -> Bool {
        guard entry.source == .customDefinition,
              let instanceRequest, instanceRequest == loadedInstances?.request else { return false }
        return !workspace.readOnly
    }
}
