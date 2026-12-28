import SwiftUI

struct DesktopResourceFinder: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let scope: DesktopResourceFinderRequest
    let updateSearch: (DesktopResourceSearchHistory.Query) -> Void
    let closeFinder: (_ openedResult: Bool) -> Void

    @Environment(\.colorScheme) private var scheme
    @AppStorage(DesktopResourceSearchHistory.storageKey) private var historyData = Data()
    @ScaledMetric(relativeTo: .callout) private var resultRowHeight: CGFloat = 40
    @ScaledMetric(relativeTo: .caption) private var labelRowHeight: CGFloat = 24
    @ScaledMetric(relativeTo: .caption) private var groupHeadingHeight: CGFloat = 22
    @FocusState private var nameFocused: Bool
    @State private var name = ""
    @State private var kind: DesktopResourceKind?
    @State private var allBuiltIns = false
    @State private var discovered: [DesktopAPIResource] = []
    @State private var discovering = false
    @State private var discoveryIssue: String?
    @State private var pendingRestore: DesktopResourceSearchHistory.Query?
    @State private var searchScope: DesktopResourceSearchScope
    @State private var draftScope: DesktopResourceSearchScope?
    @State private var namespaceEntry = ""
    @State private var showingHistory = false
    @State private var loaded: Loaded?
    @State private var retryAttempt = 0
    @State private var retrySource: Request?
    @State private var matched: SearchMatches?
    @State private var matching: Task<Void, Never>?
    @State private var debounceUntil = ContinuousClock.now
    @State private var pendingSubmit: PendingSubmission?
    @State private var labels: [DesktopResourceSearchInventory.Label] = []
    @State private var editingLabel = false
    @State private var draftLabels: [DesktopResourceSearchInventory.Label] = []
    @State private var draftKey = ""
    @State private var draftValue = ""
    @State private var highlighted: DesktopResourceReference?
    @State private var openingResource: DetailRequest?
    @State private var openIssue: String?
    @State private var submittedIncompleteScope = false
    @State private var confirmedEmptyQuery: DesktopResourceSearchHistory.Query?

    private struct Request: Equatable {
        let kinds: [DesktopResourceKind]
        let namespaces: [DesktopNamespace]
        let revision: Int
        let repeats: Bool

        func hasSameScope(as other: Self) -> Bool { kinds == other.kinds && namespaces == other.namespaces }

        var inventoryScopes: Set<DesktopInventoryAccess.Scope> {
            Set(queries.map { .list($0.kind, namespace: $0.namespace) })
        }

        var queries: [(kind: DesktopResourceKind, namespace: DesktopNamespace)] {
            DesktopResourceSearchInventory.queries(kinds: kinds, namespaces: namespaces)
        }
    }

    private struct LoadKey: Equatable {
        let request: Request
        let retry: Int
    }

    private struct Loaded {
        let request: Request
        let coverage: DesktopFinderInventoryCoverage
        let indexes: [DesktopInventoryAccess.Scope: InventoryIndex]
        let issues: [String]
        var refreshing: Bool
    }

    private struct InventoryIndex: Sendable {
        let id = UUID()
        let ticket: DesktopInventoryAccess.Ticket
        let inventory: DesktopResourceSearchInventory
    }

    private struct SearchRequest: Equatable, Sendable {
        let query: DesktopResourceSearchHistory.Query
        let versions: [DesktopInventoryAccess.Scope: UUID]
    }

    private typealias Hit = DesktopResourceSearchInventory.Hit

    private struct SearchMatches: Sendable {
        let request: SearchRequest
        let tickets: [DesktopInventoryAccess.Scope: DesktopInventoryAccess.Ticket]
        let groups: [DesktopResourceSearchInventory.Group]
        let rows: [Hit]
        let positions: [DesktopResourceReference: Int]
        let selection: DesktopResourceSearchInventory.KeyboardSelection

        func active(highlighted: DesktopResourceReference?) -> Hit? {
            highlighted.flatMap { positions[$0] }.map { rows[$0] } ?? selection.active
        }
    }

    private struct PendingSubmission {
        let query: DesktopResourceSearchHistory.Query
        let tickets: [DesktopInventoryAccess.Scope: DesktopInventoryAccess.Ticket]
    }

    private struct DetailRequest: Equatable {
        let id = UUID()
        let resource: DesktopResourceReference
        let query: DesktopResourceSearchHistory.Query
        let inventoryRequest: Request
        let access: DesktopInventoryAccess.Stamp
    }

    init(workspace: DesktopWorkspace, workbench: WorkbenchModel, scope: DesktopResourceFinderRequest,
         updateSearch: @escaping (DesktopResourceSearchHistory.Query) -> Void, close: @escaping (_ openedResult: Bool) -> Void) {
        self.workspace = workspace
        self.workbench = workbench
        self.scope = scope
        self.updateSearch = updateSearch
        closeFinder = close
        var initial = DesktopResourceSearchScope(scope.namespace)
        if workspace.activeNamespaceGroup != nil, let names = scope.namespace.configuredNames {
            for name in names { initial.set(.named(name), selected: true) }
        }
        _searchScope = State(initialValue: initial)
    }

    private var connection: DesktopConnection { scope.connection }
    private var workspaceNamespace: DesktopNamespace { scope.namespace }
    private var namespaces: [String] { workspace.connection == connection ? workspace.configuredNamespaces : [] }
    private var availableSearchScope: DesktopResourceSearchScope {
        searchScope.available(configuredNamespaces: namespaces, fallback: workspaceNamespace)
    }
    private var enteredNamespace: DesktopNamespace? { DesktopResourceSearchScope.namedNamespace(namespaceEntry) }

    private var enabledKinds: [DesktopResourceKind] {
        DesktopResourceSearchInventory.supportedKinds.filter { workspace.showsResource($0) }
    }

    private var request: Request {
        let filter = DesktopSearchDocument.Filter(name)
        let extended = allBuiltIns || filter.kind != nil || !filter.fields.isEmpty
        let selected = kind.map { [$0] } ?? (extended ? enabledKinds : DesktopResourceSearchInventory.commonKinds)
        let kinds = selected.filter { workspace.showsResource($0) && filter.accepts($0) }
        return .init(kinds: kinds,
              namespaces: availableSearchScope.inventoryNamespaces(configuredNamespaces: namespaces),
              revision: workspace.revision, repeats: workspace.autoRefresh)
    }
    private var namespaceChoices: [DesktopNamespace] {
        let names = namespaces + workbench.preferences.styledNamespaceNames(in: searchContext)
        let named = Set(names.map(DesktopNamespace.named))
            .union([workspaceNamespace]).union(availableSearchScope.selection)
            .union(draftScope?.selection ?? []).filter { !$0.isAggregate }
        return [.all] + named.sorted { $0.title < $1.title }
    }
    private var allKindsTitle: String {
        studioText("常用资源")
    }

    private func displayTitle(_ namespace: DesktopNamespace) -> String {
        namespace.isAggregate ? DesktopNamespace.configured(namespaces).title : namespace.title
    }

    private var scopeTitle: String {
        let selection = availableSearchScope.selection
        if selection.count == 1, let namespace = selection.first { return displayTitle(namespace) }
        return studioText("\(selection.count) 个命名空间")
    }
    private var currentLoad: Loaded? {
        guard workspace.connection == connection, let loaded, loaded.request.hasSameScope(as: request) else { return nil }
        return loaded
    }
    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var searchContext: DesktopContextKey { connection.environmentScope }
    private var currentQuery: DesktopResourceSearchHistory.Query {
        .init(kind: kind, scope: availableSearchScope, name: name, labels: labels, allBuiltIns: allBuiltIns)
    }
    private var visibleIndexes: [DesktopInventoryAccess.Scope: InventoryIndex] {
        guard let currentLoad else { return [:] }
        let access = workspace.inventoryAccess
        return currentLoad.indexes.filter { access.allows($0.key) && access.ticket(for: $0.key) == $0.value.ticket }
    }
    private var values: [String] {
        Set(visibleIndexes.values.flatMap { $0.inventory.labelValues[draftKey] ?? [] }).sorted()
    }
    private var showingResults: Bool { !showingHistory && draftScope == nil && !editingLabel }
    private var availableKeys: [String] {
        let selectedKeys = Set((editingLabel ? draftLabels : labels).map(\.key))
        return Set(visibleIndexes.values.flatMap { $0.inventory.labelKeys }).subtracting(selectedKeys).sorted()
    }

    private func searchRequest(for query: DesktopResourceSearchHistory.Query,
                               indexes: [DesktopInventoryAccess.Scope: InventoryIndex]) -> SearchRequest? {
        guard query.isSearch, !indexes.isEmpty else { return nil }
        return .init(query: query, versions: indexes.mapValues(\.id))
    }

    private func authorizedMatches(for query: DesktopResourceSearchHistory.Query,
                                   indexes: [DesktopInventoryAccess.Scope: InventoryIndex]) -> SearchMatches? {
        guard let matched, matched.request.query == query,
              matched.tickets.allSatisfy({ indexes[$0.key]?.ticket == $0.value }) else { return nil }
        return matched
    }

    var body: some View {
        let query = currentQuery
        let indexes = visibleIndexes
        let search = searchRequest(for: query, indexes: indexes)
        let results = authorizedMatches(for: query, indexes: indexes)
        let active = results?.active(highlighted: highlighted)
        let filtering = search != nil && results?.request != search
        let loadRequest = request
        let target = openingResource
        let visibleLoad = currentLoad
        let scopes = loadRequest.inventoryScopes
        let confirmed = visibleLoad?.coverage.confirmedCount(in: scopes, access: workspace.inventoryAccess) ?? 0
        let presentation = DesktopFinderResultPresentation(query: query, matchCount: results?.rows.count ?? 0,
            hasFullCoverage: visibleLoad != nil && confirmed == scopes.count
                && (!filtering || (results != nil && confirmedEmptyQuery == query)),
            revalidating: visibleLoad?.request != loadRequest || visibleLoad?.refreshing == true)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                header
                if discovering { ProgressView().controlSize(.small) }
                if let discoveryIssue { issueLabel(discoveryIssue, lineLimit: 2) }
                searchField
                controls
            }
            .padding(14)
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            Group {
                if showingHistory {
                    recentSearches
                } else if draftScope != nil {
                    scopeEditor
                } else if editingLabel {
                    labelEditor
                } else {
                    resultContent(results, active: active, presentation: presentation, filtering: filtering,
                                  confirmed: confirmed, total: scopes.count)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.surface)
        .clipShape(.rect(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(palette.border).allowsHitTesting(false) }
        .accessibilityIdentifier("desktopResourceFinder")
        .task {
            await Task.yield()
            guard !Task.isCancelled, workspace.resourceFinder?.id == scope.id else { return }
            nameFocused = true
        }
        .task(id: discovering) {
            guard discovering else { return }
            defer { discovering = false; pendingRestore = nil }
            do {
                let catalog = try await DesktopAPIResource.discover(in: connection)
                guard !Task.isCancelled, workspace.connection == connection else { return }
                discovered = catalog.resources
                discoveryIssue = catalog.warning
                if let pendingRestore {
                    if discovered.contains(where: { $0.argument == pendingRestore.discoveredArgument }) { restore(pendingRestore) }
                    else { discoveryIssue = studioText("当前集群未提供此资源类型。") }
                }
            } catch {
                if !Task.isCancelled { discoveryIssue = error.localizedDescription }
            }
        }
        .onChange(of: workspace.betaFeatures) {
            if let kind, !workspace.showsResource(kind) { selectKind(nil) }
        }
        .task(id: LoadKey(request: loadRequest, retry: retryAttempt)) { await load(loadRequest) }
        .onChange(of: search, initial: true) { previous, current in
            if previous?.query != current?.query { debounceUntil = .now + .milliseconds(150) }
            scheduleMatch()
        }
        .onDisappear { matching?.cancel(); matching = nil }
        .task(id: target) { if let target { await loadDetails(target) } }
        .onChange(of: currentQuery, initial: true) {
            submittedIncompleteScope = false
            updateSearch(currentQuery)
        }
        .onChange(of: presentation, initial: true) { _, current in
            confirmedEmptyQuery = current.confirmedEmptyQuery(preserving: confirmedEmptyQuery)
        }
        .onChange(of: openingResource.map { $0.access.isVisible(in: workspace.inventoryAccess) }) { _, allowed in
            if allowed == false {
                openingResource = nil
                openIssue = nil
            }
        }
        .onChange(of: request) { previous, current in
            pendingSubmit = nil
            openingResource = nil
            if !current.hasSameScope(as: previous) {
                highlighted = nil
                openIssue = nil
                editingLabel = false
            }
        }
        .onChange(of: name) {
            if pendingSubmit?.query != currentQuery { pendingSubmit = nil }
            highlighted = nil
            openingResource = nil
            openIssue = nil
            showingHistory = false
            draftScope = nil
            namespaceEntry = ""
            editingLabel = false
        }
        .onChange(of: labels) {
            if pendingSubmit?.query != currentQuery { pendingSubmit = nil }
            highlighted = nil
            openingResource = nil
            openIssue = nil
        }
        .onChange(of: confirmed) { if confirmed == scopes.count { submittedIncompleteScope = false } }
        .onChange(of: showingResults) { if !showingResults { pendingSubmit = nil; openingResource = nil } }
        .onReceive(scope.escape) { close() }
        .onExitCommand(perform: close)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(studioText("输入资源名称或片段"), text: $name)
                .textFieldStyle(.plain)
                .focused($nameFocused)
                .onSubmit { submit() }
                .onKeyPress(.return) { submit() }
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.upArrow) { move(-1) }
                .accessibilityLabel(studioText("资源名称"))
                .accessibilityIdentifier("desktopResourceFinderName")
            if !name.isEmpty {
                Button { name = ""; nameFocused = true } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(studioText("清除名称筛选"))
            }
            Button(action: toggleHistory) {
                Image(systemName: "clock").frame(width: 20, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(showingHistory ? palette.reference : palette.muted)
            .accessibilityLabel(studioText("最近搜索"))
            .accessibilityAddTraits(showingHistory ? .isSelected : [])
            .accessibilityIdentifier("desktopResourceFinderHistory")
            .help(studioText("最近搜索"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(palette.well, in: .rect(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(nameFocused ? palette.reference : palette.border)
                .allowsHitTesting(false)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(studioText("查找资源")).font(.headline).accessibilityAddTraits(.isHeader)
                .fixedSize(horizontal: true, vertical: false)
            Text(connection.context.name).font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).help(connection.context.name)
            Spacer(minLength: 8)
            Button(action: workspace.refresh) {
                Image(systemName: "arrow.clockwise").frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel(studioText("刷新资源"))
            .accessibilityIdentifier("desktopResourceFinderRefresh")
            .help(studioText("刷新资源（⌘R）"))
            Button { closeFinder(false) } label: {
                Image(systemName: "xmark").frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel(studioText("关闭"))
            .accessibilityIdentifier("desktopResourceFinderClose")
        }
    }

    private func selectKind(_ value: DesktopResourceKind?, all: Bool = false) {
        kind = value
        allBuiltIns = all
        pendingRestore = nil
        highlighted = nil
        showingHistory = false
        nameFocused = true
    }

    private var kindPicker: some View {
        Menu {
            Button(allKindsTitle) { selectKind(nil) }
            Button(studioText("全部内置资源")) { selectKind(nil, all: true) }
            Divider()
            ForEach(DesktopResourceGroup.allCases.filter { $0 != .discovered && workspace.showsResourceGroup($0) }, id: \.self) { group in
                Menu(StudioTranslations.lookup(group.rawValue)) {
                    ForEach(enabledKinds.filter { $0.group == group }) { type in
                        Button(type.title) { selectKind(type) }
                    }
                }
            }
            Divider()
            Button(studioText("加载更多 API 类型…")) { discovering = true }.disabled(discovering)
            ForEach(Array(Set(discovered.map(\.group))).sorted(), id: \.self) { group in
                Menu(group.isEmpty ? "core" : group) {
                    ForEach(discovered.filter { $0.group == group }, id: \.argument) { api in
                        Button(api.kind + " · " + api.version) { selectKind(.discovered(api)) }
                    }
                }
            }
        } label: {
            Text(kind?.title ?? (allBuiltIns ? studioText("全部内置资源") : allKindsTitle))
                .lineLimit(1).truncationMode(.middle)
        }
        .frame(maxWidth: 145)
        .help(studioText("常用资源包括 Pod、Deployment 和 Service。可按类型展开搜索。"))
        .accessibilityIdentifier("desktopResourceFinderKind")
    }

    private var controls: some View {
        HStack(spacing: 8) {
            kindPicker
            Menu {
                ForEach(["kind", "ns", "label"] + DesktopSearchDocument.Field.allCases.map(\.rawValue), id: \.self) { field in
                    Button(field + ":") {
                        name = (name.trimmed.isEmpty ? "" : name.trimmed + " ") + field + ":"
                        nameFocused = true
                    }
                }
            } label: { Image(systemName: "text.magnifyingglass") }
            .fixedSize()
            .help(studioText("按字段查找，如 image:nginx、host:api.example.com"))
            .accessibilityLabel(studioText("搜索字段"))
            Button {
                showingHistory = false
                editingLabel = false
                if draftScope == nil {
                    namespaceEntry = ""
                    draftScope = availableSearchScope
                } else {
                    closeScopeEditor()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                    Text(scopeTitle).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                }
                .foregroundStyle(palette.ink)
            }
            .buttonStyle(.bordered)
            .tint(draftScope != nil ? palette.reference : nil)
            .layoutPriority(1)
            .accessibilityLabel(studioText("搜索范围"))
            .accessibilityValue(scopeTitle)
            .help(request.namespaces.map(\.title).joined(separator: ", "))
            .accessibilityIdentifier("desktopResourceFinderScope")
            Button(action: editLabel) {
                HStack(spacing: 5) {
                    Label(studioText("标签"), systemImage: "tag")
                    if !labels.isEmpty { Text(labels.count.formatted()).monospacedDigit() }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(.bordered)
            .tint(editingLabel ? palette.reference : nil)
            .disabled(labels.isEmpty && !visibleIndexes.values.contains(where: { !$0.inventory.labelKeys.isEmpty }))
            .accessibilityValue(labels.map(\.title).joined(separator: ", "))
            .help(labels.isEmpty ? studioText("标签") : labels.map(\.title).joined(separator: ", "))
            .accessibilityIdentifier("desktopResourceFinderAddLabel")
            Spacer(minLength: 0)
        }
        .controlSize(.small)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if showingResults {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        keyboardHint("↑ ↓", studioText("选择结果"))
                        keyboardHint("↵", studioText("打开检查器"))
                    }
                    keyboardHint("↑ ↓ · ↵", nil)
                }
            }
            Spacer(minLength: 0)
            keyboardHint("Esc", showingResults ? studioText("关闭") : studioText("返回结果"))
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .accessibilityHidden(true)
    }

    private func keyboardHint(_ keys: String, _ title: String?) -> some View {
        HStack(spacing: 4) {
            Text(keys).font(.caption.monospaced())
                .padding(.horizontal, 4)
                .background(palette.well, in: .rect(cornerRadius: 4))
            if let title { Text(title) }
        }
        .fixedSize()
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    private var recentSearches: some View {
        let entries = DesktopResourceSearchHistory(data: historyData).entries(in: searchContext)
            .filter { $0.query.kind.map { workspace.showsResource($0) } ?? true }
        return VStack(alignment: .leading, spacing: 6) {
            sectionTitle(studioText("最近搜索")).padding(.horizontal, 14)
            if entries.isEmpty {
                Text(studioText("暂无搜索记录")).font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(entries) { entry in historyRow(entry.query) }
                    }
                    .padding(.horizontal, 8)
                }
            }
        }
        .padding(.top, 8)
        .accessibilityIdentifier("desktopResourceFinderRecentResults")
    }

    private func historyRow(_ query: DesktopResourceSearchHistory.Query) -> some View {
        let labelTitles = query.labels.map(\.title).joined(separator: ", ")
        let title = query.name.isEmpty ? labelTitles : query.name
        let namespaces = query.scope.available(configuredNamespaces: self.namespaces, fallback: workspaceNamespace).namespaces.map(displayTitle).joined(separator: ", ")
        let metadata = [query.discoveredArgument ?? query.kind?.title ?? (query.allBuiltIns == true ? studioText("全部内置资源") : allKindsTitle), namespaces, query.name.isEmpty ? "" : labelTitles]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        return Button { restore(query) } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.monospaced().weight(.medium)).lineLimit(1).truncationMode(.middle)
                Text(metadata).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, minHeight: resultRowHeight, alignment: .leading)
            .padding(.horizontal, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title + "\n" + metadata)
        .accessibilityIdentifier("desktopResourceFinderRestoreHistory")
    }

    private var scopeEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(studioText("选择命名空间"))
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if namespaces.isEmpty {
                        Text(studioText("请在设置 → 环境中添加命名空间。"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(namespaceChoices, id: \.self) { namespace in
                        let appearance = workbench.preferences.namespaceAppearance(for: namespace.name, in: connection.environmentScope)
                        Toggle(isOn: Binding(get: { draftScope?.selection.contains(namespace) == true }, set: { selected in
                            draftScope?.set(namespace, selected: selected)
                        })) {
                            DesktopScopeLabel(title: displayTitle(namespace), appearance: appearance, defaultIcon: .folder)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        .toggleStyle(.checkbox)
                        .disabled(namespace.isAggregate && namespaces.isEmpty)
                        .tint(palette.reference)
                        .help(displayTitle(namespace))
                        .accessibilityIdentifier("desktopResourceFinderNamespace-" + namespace.title)
                        .frame(minHeight: labelRowHeight)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                TextField(studioText("命名空间名称"), text: $namespaceEntry)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addEnteredNamespace)
                    .accessibilityIdentifier("desktopResourceFinderNamespaceEntry")
                Button(studioText("添加命名空间"), action: addEnteredNamespace)
                    .disabled(enteredNamespace == nil)
            }
            HStack {
                Spacer()
                Button(studioText("取消"), action: closeScopeEditor)
                Button(studioText("应用")) {
                    addEnteredNamespace()
                    guard let draftScope, !draftScope.selection.isEmpty else { return }
                    searchScope = draftScope
                    closeScopeEditor()
                }
                .disabled(namespaceEntry.trimmed.isEmpty ? draftScope?.selection.isEmpty != false : enteredNamespace == nil)
                .accessibilityIdentifier("desktopResourceFinderApplyNamespaces")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .controlSize(.small)
        .accessibilityIdentifier("desktopResourceFinderNamespaceEditor")
    }

    private var labelEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(studioText("标签"))
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if !availableKeys.isEmpty {
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(studioText("标签键")).font(.caption).foregroundStyle(.secondary)
                                Picker(studioText("标签键"), selection: $draftKey) {
                                    ForEach(availableKeys, id: \.self) { Text($0).tag($0) }
                                }
                                .labelsHidden()
                                .help(draftKey)
                                .accessibilityIdentifier("desktopResourceFinderLabelKey")
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(studioText("标签值")).font(.caption).foregroundStyle(.secondary)
                                Picker(studioText("标签值"), selection: $draftValue) {
                                    ForEach(values, id: \.self) { value in
                                        Text(value.isEmpty ? studioText("空值") : value).tag(value)
                                    }
                                }
                                .labelsHidden()
                                .help(draftValue)
                                .accessibilityIdentifier("desktopResourceFinderLabelValue")
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    ForEach(draftLabels, id: \.key) { label in
                        Button {
                            draftLabels.removeAll { $0.key == label.key }
                            if draftKey.isEmpty, let first = availableKeys.first { draftKey = first }
                        } label: {
                            Label(label.title, systemImage: "xmark.circle.fill")
                                .font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                        }
                        .help(studioText("移除标签 \(label.title)"))
                        .accessibilityLabel(studioText("移除标签 \(label.title)"))
                        .accessibilityIdentifier("desktopResourceFinderLabel-" + label.key)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button(studioText("取消"), action: closeLabelEditor)
                let canAdd = availableKeys.contains(draftKey) && values.contains(draftValue)
                if !labels.isEmpty || !draftLabels.isEmpty {
                    Button(studioText("添加标签")) {
                        draftLabels.append(.init(key: draftKey, value: draftValue))
                        draftKey = availableKeys.first ?? ""
                    }.disabled(!canAdd)
                }
                Button(studioText("应用")) {
                    if labels.isEmpty, draftLabels.isEmpty, canAdd {
                        draftLabels.append(.init(key: draftKey, value: draftValue))
                    }
                    labels = draftLabels
                    closeLabelEditor()
                }
                .disabled(draftLabels == labels && (!labels.isEmpty || !canAdd))
                .accessibilityIdentifier("desktopResourceFinderApplyLabel")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .controlSize(.small)
        .onChange(of: availableKeys) {
            if editingLabel, !availableKeys.contains(draftKey) { draftKey = availableKeys.first ?? "" }
        }
        .onChange(of: values) {
            if !values.contains(draftValue) { draftValue = values.first ?? "" }
        }
    }

    private func resultContent(_ matches: SearchMatches?, active: Hit?, presentation: DesktopFinderResultPresentation,
                               filtering: Bool, confirmed: Int, total: Int) -> some View {
        let groups = matches?.groups ?? []
        let hasQuery = presentation.query.isSearch
        let loaded = currentLoad
        let canReportCount = presentation.showsMatchCount(preserving: confirmedEmptyQuery)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                sectionTitle(canReportCount
                             ? studioText("\(presentation.matchCount) 个匹配结果") : studioText("搜索结果"))
                Spacer(minLength: 0)
                if !filtering, hasQuery, (canReportCount && matches?.rows.isEmpty == true) || loaded?.issues.isEmpty == false {
                    DesktopLocalGuide(label: studioText("定位限制条件"), lines: [
                        studioText("已读取 \(confirmed.formatted()) / \(total.formatted()) 个资源范围"),
                        studioText("先核对当前 Context、命名空间、类型和搜索字段。读取失败的范围无法排除匹配项。")
                    ] + scopeNotes)
                }
                if workspace.shows(.aiAssistant), !filtering, canReportCount, let matches, let active {
                    let hits = matches.rows.filter { $0.reference.name == active.reference.name }
                    if hits.count > 1 {
                        DesktopLocalGuide(label: studioText("区分同名结果"), lines: [
                            studioText("核对类型和命名空间，按回车打开当前高亮项。")
                        ] + hits.map { $0.reference.kind.title + " · " + $0.namespace + "/" + $0.reference.name })
                    }
                }
                if total > 1, confirmed < total, loaded == nil || loaded?.refreshing == true,
                   workspace.inventoryAccess.authenticationIssue == nil {
                    Text(studioText("已读取 \(confirmed.formatted()) / \(total.formatted()) 个资源范围"))
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .padding(.horizontal, 14)
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if let issue = workspace.inventoryAccess.authenticationIssue {
                            issueLabel(issue).padding(.horizontal, 6)
                        } else if let currentLoad, !currentLoad.issues.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                issueLabel(currentLoad.issues.joined(separator: "\n"))
                                Button(studioText("仅重试未确认的范围")) {
                                    guard currentLoad.request == request, !currentLoad.refreshing else { return }
                                    retrySource = request
                                    retryAttempt &+= 1
                                }
                                .controlSize(.small)
                                .disabled(currentLoad.refreshing || currentLoad.request != request)
                                .accessibilityIdentifier("desktopFinderRetryFailed")
                            }
                            .padding(.horizontal, 6)
                        }
                        if request.kinds.isEmpty {
                            Text(studioText("没有匹配此搜索条件的已启用类型。")).foregroundStyle(.secondary)
                        } else if workspace.inventoryAccess.authenticationIssue != nil {
                            EmptyView()
                        } else if filtering && groups.isEmpty && !canReportCount {
                            ProgressView(studioText("正在筛选资源…")).controlSize(.small).padding(.horizontal, 6)
                        } else if loaded == nil || (hasQuery && groups.isEmpty && presentation.revalidating && !canReportCount) {
                            ProgressView(studioText("正在读取资源…")).controlSize(.small).padding(.horizontal, 6)
                        } else if currentLoad?.coverage.parts.contains(where: { $0.value.isVisible(in: $0.key, access: workspace.inventoryAccess) }) == true {
                            if !hasQuery {
                                Text(studioText("输入资源名称或添加标签。")).foregroundStyle(.secondary).padding(.horizontal, 6)
                            } else if groups.isEmpty {
                                if canReportCount {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(studioText("没有符合筛选的资源"))
                                        Text(request.kinds.map(\.title).joined(separator: " · "))
                                        Text(request.namespaces.map(\.title).joined(separator: ", "))
                                        Button(studioText("调整命名空间…")) {
                                            namespaceEntry = ""
                                            draftScope = availableSearchScope
                                        }.buttonStyle(.link)
                                    }
                                    .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 6)
                                }
                            } else {
                                if let exactMatchCount = matches?.selection.exactMatchCount, exactMatchCount > 1 {
                                    Text(studioText("找到 \(exactMatchCount.formatted()) 个同名资源。请用方向键选择或点按目标。"))
                                        .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6)
                                        .accessibilityIdentifier("desktopResourceFinderSameNameResults")
                                }
                                ForEach(groups) { group in
                                    if kind == nil {
                                        sectionTitle(group.exact ? studioText("完全匹配") + " · " + group.kind.title : group.kind.title)
                                            .padding(.horizontal, 6)
                                            .frame(minHeight: groupHeadingHeight, alignment: .leading)
                                    }
                                    ForEach(group.rows, id: \.reference) { row in
                                        resultRow(row, highlighted: active?.reference == row.reference, query: presentation.query).id(row.reference)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityIdentifier("desktopResourceFinderResults")
                .onChange(of: active?.reference, initial: true) { _, target in
                    if let target { scroll.scrollTo(target) }
                }
            }
            if openingResource != nil {
                ProgressView(studioText("正在打开资源…")).controlSize(.small)
                    .padding(.horizontal, 14).padding(.bottom, 7)
            } else if let openIssue {
                issueLabel(openIssue, lineLimit: 2).help(openIssue)
            } else if submittedIncompleteScope && confirmed < total {
                issueLabel(studioText("部分范围尚未核实。请用方向键选择或点按结果。"), lineLimit: 2)
                    .padding(.horizontal, 14).padding(.bottom, 7)
            }
        }
        .padding(.top, 8)
        #if DESKTOP_GUI_REGRESSION
        .background {
            DesktopGUIRegression.probe(.finderState,
                message: "\(confirmed)/\(total) scopes, query=\(name.count), focused=\(nameFocused), filtering=\(filtering), refreshing=\(loaded?.refreshing == true), matches=\(matches?.selection.exactMatchCount ?? -1), issues=\(loaded?.issues.count ?? 0)")
            if confirmed == total, !filtering, loaded?.refreshing == false, nameFocused,
               let count = matches?.selection.exactMatchCount, count > 1 {
                DesktopGUIRegression.probe(.finderDuplicates, message: openIssue == nil ? String(count) : "confirm")
            }
        }
        #endif
    }

    private func resultRow(_ row: Hit, highlighted: Bool, query: DesktopResourceSearchHistory.Query) -> some View {
        let labelText = labels.isEmpty ? row.labels["app"].map { "app=" + $0 } : nil
        let location = row.namespace.isEmpty ? studioText("集群级") : row.namespace
        let resourceScope = [row.reference.kind.title, location].joined(separator: " · ")
        let description = [kind == nil ? resourceScope : location, labelText].compactMap { $0 }.joined(separator: " · ")
        return Button {
            if query == currentQuery { open(row) }
        } label: {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.reference.name).font(.callout.monospaced().weight(.medium))
                        .lineLimit(1).truncationMode(.middle).help(row.reference.name)
                    Text(description)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .help(description)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                StudioStatusLabel(row.presentationStatus).lineLimit(1)
            }
            .padding(.horizontal, 7)
            .frame(minHeight: resultRowHeight)
            .background(highlighted ? palette.reference.opacity(0.13) : .clear,
                        in: .rect(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel([row.reference.name, resourceScope, row.presentationStatus.title].joined(separator: ", "))
        .accessibilityAddTraits(highlighted ? .isSelected : [])
        .accessibilityIdentifier("desktopResourceFinderResult-" + row.reference.kind.rawValue + "/" + row.namespace + "/" + row.reference.name)
    }

    private func issueLabel(_ issue: String, lineLimit: Int = 5) -> some View {
        Label(issue, systemImage: "exclamationmark.triangle")
            .font(.callout).foregroundStyle(palette.warning)
            .lineLimit(lineLimit).textSelection(.enabled)
    }

    private func editLabel() {
        guard !editingLabel else { closeLabelEditor(); return }
        showingHistory = false
        draftScope = nil
        draftLabels = labels
        draftKey = availableKeys.first ?? ""
        draftValue = values.first ?? ""
        editingLabel = true
    }

    private func closeLabelEditor() {
        editingLabel = false
        draftLabels = []
        nameFocused = true
    }

    private func move(_ offset: Int) -> KeyPress.Result {
        guard showingResults, let results = authorizedMatches(for: currentQuery, indexes: visibleIndexes),
              let active = results.active(highlighted: highlighted), let index = results.positions[active.reference] else { return .ignored }
        pendingSubmit = nil
        openingResource = nil
        openIssue = nil
        submittedIncompleteScope = false
        highlighted = results.rows[min(max(index + offset, 0), results.rows.count - 1)].reference
        return .handled
    }

    @discardableResult
    private func submit() -> KeyPress.Result {
        guard showingResults else { return .ignored }
        let query = currentQuery
        let indexes = visibleIndexes
        let current = authorizedMatches(for: query, indexes: indexes)
        if let current, current.request == searchRequest(for: query, indexes: indexes) {
            pendingSubmit = nil
            submitSelection(in: current)
            return .handled
        }
        if let search = searchRequest(for: query, indexes: indexes), current?.request != search {
            pendingSubmit = .init(query: query, tickets: indexes.mapValues(\.ticket))
            return .handled
        }
        return .ignored
    }

    private func submitSelection(in results: SearchMatches) {
        guard let row = results.active(highlighted: highlighted) else { return }
        // A prefix from an early scope must not win over a later exact match.
        // Keep partial results usable through an explicit click or arrow-key choice.
        if highlighted != row.reference,
           currentLoad?.coverage.covers(request.inventoryScopes, access: workspace.inventoryAccess) != true {
            submittedIncompleteScope = true
            return
        }
        if results.selection.exactMatchCount > 1, highlighted != row.reference {
            highlighted = row.reference
            openIssue = studioText("同名资源，请用方向键选择或再次按回车确认高亮项。")
            return
        }
        open(row)
    }

    private func close() {
        if showingHistory { showingHistory = false; nameFocused = true }
        else if draftScope != nil { closeScopeEditor() }
        else if editingLabel { closeLabelEditor() }
        else { closeFinder(false) }
    }

    private func toggleHistory() {
        if !showingHistory {
            recordCurrentSearch()
            draftScope = nil
            editingLabel = false
        } else {
            nameFocused = true
        }
        showingHistory.toggle()
    }

    private func restore(_ query: DesktopResourceSearchHistory.Query) {
        if let argument = query.discoveredArgument {
            guard let api = discovered.first(where: { $0.argument == argument }) else {
                pendingRestore = query
                discovering = true
                return
            }
            kind = .discovered(api)
        } else { kind = query.kind }
        allBuiltIns = query.allBuiltIns == true
        searchScope = query.scope.available(configuredNamespaces: namespaces, fallback: workspaceNamespace)
        name = query.name
        labels = query.labels
        highlighted = nil
        openingResource = nil
        openIssue = nil
        showingHistory = false
        nameFocused = true
        recordCurrentSearch()
    }

    private func recordCurrentSearch() {
        workbench.recordResourceSearch(currentQuery, in: searchContext)
    }

    private func closeScopeEditor() {
        draftScope = nil
        namespaceEntry = ""
        nameFocused = true
    }

    private func addEnteredNamespace() {
        guard let enteredNamespace else { return }
        draftScope?.set(enteredNamespace, selected: true)
        namespaceEntry = ""
    }

    private func open(_ row: Hit) {
        guard openingResource?.resource != row.reference, request.kinds.contains(row.reference.kind) else { return }
        guard let namespace = request.queries.first(where: {
            $0.kind == row.reference.kind && ($0.kind.clusterScoped || $0.namespace.contains(row.namespace))
        })?.namespace else { return }
        let scope = DesktopInventoryAccess.Scope.list(row.reference.kind, namespace: namespace)
        guard let part = currentLoad?.coverage.parts[scope], part.isVisible(in: scope, access: workspace.inventoryAccess) else { return }
        pendingSubmit = nil
        highlighted = row.reference
        openIssue = nil
        openingResource = .init(resource: row.reference, query: currentQuery, inventoryRequest: request,
                                access: .init(scope: scope, ticket: part.ticket))
    }

    private var scopeNotes: [String] {
        guard let currentLoad, currentLoad.request == request else { return [] }
        let access = workspace.inventoryAccess
        let successes = request.queries.compactMap { item -> String? in
            let key = DesktopInventoryAccess.Scope.list(item.kind, namespace: item.namespace)
            guard currentLoad.coverage.isConfirmed(key, access: access) else { return nil }
            return "✓ " + item.kind.title + " · " + item.namespace.title
        }
        return currentLoad.issues + successes
    }

    private func load(_ request: Request) async {
        let connection = self.connection
        let workspace = self.workspace
        var retryOnly = retrySource == request && currentLoad?.request == request
        retrySource = nil
        if loaded?.request.kinds != request.kinds, !name.isEmpty {
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
        }
        let allQueries = request.queries
        var coverage = loaded?.coverage ?? .init()
        coverage.retainAuthorized(in: request.inventoryScopes, access: workspace.inventoryAccess)
        for query in allQueries {
            let scope = DesktopInventoryAccess.Scope.list(query.kind, namespace: query.namespace)
            if let cached = workspace.cachedResources(query.kind, in: connection, namespace: query.namespace) {
                coverage.seed(.init(rows: cached.value, ticket: workspace.inventoryAccess.ticket(for: scope),
                                    receivedAt: cached.receivedAt), for: scope)
            }
        }
        if !coverage.parts.isEmpty {
            await publish(coverage, issues: currentLoad?.issues ?? [], for: request, refreshing: true)
        }
        repeat {
            guard self.request == request, workspace.connection == connection, !Task.isCancelled else { return }
            // Skip only authorized successes of this exact request. Automatic refresh
            // always revalidates every source on its next cycle.
            let queries = retryOnly ? allQueries.filter {
                !coverage.isConfirmed(.list($0.kind, namespace: $0.namespace), access: workspace.inventoryAccess)
            } : allQueries
            retryOnly = false
            if currentLoad != nil { loaded?.refreshing = true }
            var issues = [String?](repeating: nil, count: queries.count)
            await withTaskGroup(of: (Int, Result<DesktopFinderInventoryPart, Error>).self) { group in
                var pending = queries.indices.makeIterator()
                func enqueueNext() {
                    guard !Task.isCancelled, let index = pending.next() else { return }
                    let query = queries[index]
                    let scope = DesktopInventoryAccess.Scope.list(query.kind, namespace: query.namespace)
                    group.addTask { @MainActor in
                        let ticket = workspace.inventoryAccess.ticket(for: scope)
                        do {
                            let snapshot = try await workspace.finderResources(query.kind, in: connection,
                                namespace: query.namespace, revision: request.revision)
                            return (index, .success(.init(rows: snapshot.value, ticket: ticket, receivedAt: snapshot.receivedAt)))
                        } catch { return (index, .failure(error)) }
                    }
                }
                for _ in 0..<min(6, queries.count) { enqueueNext() }
                while let (index, result) = await group.next() {
                    let query = queries[index]
                    let scope = DesktopInventoryAccess.Scope.list(query.kind, namespace: query.namespace)
                    enqueueNext()
                    switch result {
                    case .success(let matches):
                        coverage.confirm(matches, for: scope)
                    case .failure(let error):
                        issues[index] = [query.kind.title, query.namespace.title, error.localizedDescription].joined(separator: " · ")
                        let denial = (error as? DesktopReadError)?.accessDenial
                        coverage.fail(scope, accessDenied: denial != nil)
                        if denial == .unauthorized {
                            coverage = .init()
                            group.cancelAll()
                            await publish(coverage, issues: issues.compactMap { $0 }, for: request, refreshing: false)
                            return
                        }
                    }
                    await publish(coverage, issues: issues.compactMap { $0 }, for: request, refreshing: true)
                }
            }
            await publish(coverage, issues: issues.compactMap { $0 }, for: request, refreshing: false)
            guard request.repeats else { return }
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        } while !Task.isCancelled
    }

    private func publish(_ coverage: DesktopFinderInventoryCoverage, issues: [String], for request: Request, refreshing: Bool) async {
        guard self.request == request, workspace.connection == connection, !Task.isCancelled else { return }
        let previous = loaded
        var indexes: [DesktopInventoryAccess.Scope: InventoryIndex] = [:]
        var changed: [DesktopInventoryAccess.Scope: DesktopFinderInventoryPart] = [:]
        for (scope, part) in coverage.parts {
            if let old = previous?.coverage.parts[scope], let index = previous?.indexes[scope], let receivedAt = part.receivedAt,
               receivedAt == old.receivedAt, part.ticket == old.ticket {
                indexes[scope] = index
            } else {
                changed[scope] = part
            }
        }
        if !changed.isEmpty {
            let worker = Task.detached(priority: .userInitiated) { [changed] in
                var replacements: [DesktopInventoryAccess.Scope: InventoryIndex] = [:]
                for (scope, part) in changed {
                    if Task.isCancelled { break }
                    replacements[scope] = .init(ticket: part.ticket, inventory: .init(part.rows))
                }
                return replacements
            }
            let replacements = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            indexes.merge(replacements) { _, replacement in replacement }
        }
        guard self.request == request, workspace.connection == connection, !Task.isCancelled else { return }
        loaded = .init(request: request, coverage: coverage, indexes: indexes, issues: issues, refreshing: refreshing)
        if !refreshing, currentQuery.isSearch { scheduleMatch() }
    }

    // SwiftUI can coalesce several inventory updates into one frame. Read
    // the latest authorized indexes after debouncing, then catch up if an
    // additional scope arrived while the detached matcher was running.
    private func scheduleMatch() {
        matching?.cancel()
        guard currentQuery.isSearch else {
            matched = nil
            pendingSubmit = nil
            return
        }
        matching = Task { @MainActor in
            do { try await Task.sleep(until: debounceUntil, clock: .continuous) } catch { return }
            while !Task.isCancelled, workspace.resourceFinder?.id == scope.id {
                let latest = visibleIndexes
                guard let pending = searchRequest(for: currentQuery, indexes: latest),
                      pending != matched?.request else { return }
                await match(pending, indexes: latest)
                if currentQuery != pending.query { return }
            }
        }
    }

    private func match(_ request: SearchRequest, indexes: [DesktopInventoryAccess.Scope: InventoryIndex]) async {
        let worker = Task.detached(priority: .userInitiated) {
            let groups = DesktopResourceSearchInventory.rankedGroups(in: indexes.values.map(\.inventory),
                                                               name: request.query.name, labels: request.query.labels)
            let rows = groups.flatMap(\.rows)
            let positions = Dictionary(rows.enumerated().lazy.map { ($0.element.reference, $0.offset) }, uniquingKeysWith: { first, _ in first })
            let selection = DesktopResourceSearchInventory.KeyboardSelection(rows: rows, name: request.query.name, highlighted: nil)
            return SearchMatches(request: request, tickets: indexes.mapValues(\.ticket), groups: groups, rows: rows,
                                 positions: positions, selection: selection)
        }
        let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled, searchRequest(for: currentQuery, indexes: visibleIndexes) == request else { return }
        matched = result
        if let pendingSubmit, pendingSubmit.query == request.query {
            self.pendingSubmit = nil
            if showingResults, pendingSubmit.tickets.allSatisfy({ indexes[$0.key]?.ticket == $0.value }) {
                submitSelection(in: result)
            }
        }
    }

    private func isCurrent(_ target: DetailRequest) -> Bool {
        openingResource == target && currentQuery == target.query && request == target.inventoryRequest && showingResults
    }

    private func loadDetails(_ target: DetailRequest) async {
        do {
            let row = try await workspace.readFinderResource(target.resource, in: connection, source: target.access)
            guard isCurrent(target), !Task.isCancelled else { return }
            openingResource = nil
            if workspace.inspectFoundResource(row, in: connection, workspaceNamespace: workspaceNamespace, source: target.access) { closeFinder(true) }
            else { openIssue = ResourceMutationFailure.changedScope.localizedDescription }
        } catch is CancellationError {
            if isCurrent(target), !Task.isCancelled { openingResource = nil }
        } catch {
            guard isCurrent(target), !Task.isCancelled else { return }
            openingResource = nil
            openIssue = error.localizedDescription
        }
    }
}
