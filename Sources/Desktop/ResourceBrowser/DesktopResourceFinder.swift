import SwiftUI

struct DesktopResourceFinder: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var workbench: WorkbenchModel
    let scope: DesktopResourceFinderRequest
    let updateSearch: (DesktopResourceSearchHistory.Query) -> Void
    let closeFinder: () -> Void

    @Environment(\.colorScheme) private var scheme
    @AppStorage(DesktopResourceSearchHistory.storageKey) private var historyData = Data()
    @ScaledMetric(relativeTo: .callout) private var resultRowHeight: CGFloat = 40
    @ScaledMetric(relativeTo: .caption) private var labelRowHeight: CGFloat = 24
    @ScaledMetric(relativeTo: .caption) private var groupHeadingHeight: CGFloat = 22
    @FocusState private var nameFocused: Bool
    @State private var name = ""
    @State private var kind: DesktopResourceKind? = .pods
    @State private var searchScope: DesktopResourceSearchScope
    @State private var draftScope: DesktopResourceSearchScope?
    @State private var namespaceEntry = ""
    @State private var showingHistory = false
    @State private var loaded: Loaded?
    @State private var labels: [DesktopResourceSearchInventory.Label] = []
    @State private var editingLabel = false
    @State private var draftKey = ""
    @State private var draftValue = ""
    @State private var highlighted: DesktopResourceReference?
    @State private var openingResource: DetailRequest?
    @State private var openIssue: String?
    @State private var confirmedEmptyQuery: DesktopResourceSearchHistory.Query?

    private struct Request: Equatable {
        let kinds: [DesktopResourceKind]
        let namespaces: [DesktopNamespace]
        let revision: Int
        let repeats: Bool

        func hasSameScope(as other: Self) -> Bool { kinds == other.kinds && namespaces == other.namespaces }

        var inventoryScopes: Set<DesktopInventoryAccess.Scope> {
            Set(kinds.flatMap { kind in namespaces.map { .list(kind, namespace: $0) } })
        }
    }

    private struct Loaded {
        let request: Request
        let inventory: DesktopResourceSearchInventory
        let coverage: DesktopFinderInventoryCoverage
        let issues: [String]
        var refreshing: Bool
    }

    private struct DetailRequest: Equatable {
        let id = UUID()
        let resource: DesktopResourceReference
        let query: DesktopResourceSearchHistory.Query
        let inventoryRequest: Request
        let access: DesktopInventoryAccess.Stamp
    }

    init(workspace: DesktopWorkspace, workbench: WorkbenchModel, scope: DesktopResourceFinderRequest,
         updateSearch: @escaping (DesktopResourceSearchHistory.Query) -> Void, close: @escaping () -> Void) {
        self.workspace = workspace
        self.workbench = workbench
        self.scope = scope
        self.updateSearch = updateSearch
        closeFinder = close
        _searchScope = State(initialValue: DesktopResourceSearchScope(scope.namespace))
    }

    private var connection: DesktopConnection { scope.connection }
    private var workspaceNamespace: DesktopNamespace { scope.namespace }
    private var namespaces: [String] { workspace.connection == connection ? workspace.configuredNamespaces : [] }
    private var availableSearchScope: DesktopResourceSearchScope {
        searchScope.available(configuredNamespaces: namespaces, fallback: workspaceNamespace)
    }
    private var enteredNamespace: DesktopNamespace? { DesktopResourceSearchScope.namedNamespace(namespaceEntry) }

    private var request: Request {
        .init(kinds: kind.map { [$0] } ?? DesktopResourceSearchInventory.supportedKinds,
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
    private var scopeTitle: String {
        let selection = availableSearchScope.selection
        if selection.count == 1, let namespace = selection.first { return namespace.title }
        return studioText("\(selection.count) 个命名空间")
    }
    private var currentLoad: Loaded? {
        guard workspace.connection == connection, let loaded, loaded.request.hasSameScope(as: request) else { return nil }
        return loaded
    }
    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var searchContext: DesktopContextKey { .init(connection) }
    private var currentQuery: DesktopResourceSearchHistory.Query {
        .init(kind: kind, scope: availableSearchScope, name: name, labels: labels)
    }
    private var inventory: DesktopResourceSearchInventory? {
        guard let currentLoad else { return nil }
        let access = workspace.inventoryAccess
        let visible = currentLoad.coverage.parts.filter { $0.value.isVisible(in: $0.key, access: access) }
        return visible.count == currentLoad.coverage.parts.count ? currentLoad.inventory
            : DesktopResourceSearchInventory(visible.values.flatMap(\.rows))
    }
    private var values: [String] { inventory?.labelValues[draftKey] ?? [] }
    private var showingResults: Bool { !showingHistory && draftScope == nil && !editingLabel }
    private var availableKeys: [String] {
        let selectedKeys = Set(labels.map(\.key))
        return inventory?.labelKeys.filter { !selectedKeys.contains($0) } ?? []
    }

    var body: some View {
        let groups = inventory?.groups(name: name, labels: labels) ?? []
        let results = groups.flatMap(\.rows)
        let keyboard = DesktopResourceSearchInventory.KeyboardSelection(rows: results, name: name, highlighted: highlighted)
        let active = keyboard.active
        let loadRequest = request
        let target = openingResource
        let visibleLoad = currentLoad
        let presentation = DesktopFinderResultPresentation(query: currentQuery, matchCount: results.count,
            hasFullCoverage: visibleLoad?.coverage.covers(loadRequest.inventoryScopes, access: workspace.inventoryAccess) == true,
            revalidating: visibleLoad?.request != loadRequest || visibleLoad?.refreshing == true)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                header
                searchField(active: active, results: results)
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
                    resultContent(groups, presentation: presentation, keyboard: keyboard)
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
            nameFocused = true
        }
        .task(id: loadRequest) { await load(loadRequest) }
        .task(id: target) { if let target { await loadDetails(target) } }
        .onChange(of: currentQuery, initial: true) { updateSearch(currentQuery) }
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
            openingResource = nil
            if !current.hasSameScope(as: previous) {
                highlighted = nil
                openIssue = nil
                editingLabel = false
            }
        }
        .onChange(of: name) {
            highlighted = nil
            openingResource = nil
            openIssue = nil
            showingHistory = false
            draftScope = nil
            namespaceEntry = ""
            editingLabel = false
        }
        .onChange(of: labels) { highlighted = nil; openingResource = nil; openIssue = nil }
        .onChange(of: showingResults) { if !showingResults { openingResource = nil } }
        .onChange(of: draftKey) {
            if !values.contains(draftValue) { draftValue = values.first ?? "" }
        }
        .onExitCommand(perform: close)
    }

    private func searchField(active: DesktopResourceRow?, results: [DesktopResourceRow]) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(studioText("输入资源名称或片段"), text: $name)
                .textFieldStyle(.plain)
                .focused($nameFocused)
                .onSubmit { submit(active) }
                .onKeyPress(.return) { submit(active) }
                .onKeyPress(.downArrow) { move(1, from: active, in: results) }
                .onKeyPress(.upArrow) { move(-1, from: active, in: results) }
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
            Button(action: closeFinder) {
                Image(systemName: "xmark").frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel(studioText("关闭"))
            .accessibilityIdentifier("desktopResourceFinderClose")
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            Picker(studioText("资源类型"), selection: $kind) {
                Text(studioText("全部类型")).tag(nil as DesktopResourceKind?)
                ForEach(DesktopResourceSearchInventory.supportedKinds) { kind in
                    Text(kind.title).tag(Optional(kind))
                }
            }
            .labelsHidden()
            .frame(maxWidth: 135)
            .accessibilityIdentifier("desktopResourceFinderKind")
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
            .accessibilityLabel(studioText("搜索范围"))
            .accessibilityValue(scopeTitle)
            .help(availableSearchScope.namespaces.map(\.title).joined(separator: ", "))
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
            .disabled(availableKeys.isEmpty && labels.isEmpty)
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
        let namespaces = query.scope.namespaces.map(\.title).joined(separator: ", ")
        let metadata = [query.kind?.title ?? studioText("全部类型"), namespaces, query.name.isEmpty ? "" : labelTitles]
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
                        let appearance = workbench.preferences.namespaceAppearance(for: namespace.name, in: searchContext)
                        Toggle(isOn: Binding(get: { draftScope?.selection.contains(namespace) == true }, set: { selected in
                            draftScope?.set(namespace, selected: selected)
                        })) {
                            DesktopScopeLabel(title: namespace.title, appearance: appearance, defaultIcon: .grid)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        .toggleStyle(.checkbox)
                        .disabled(namespace.isAggregate && namespaces.isEmpty)
                        .tint(palette.reference)
                        .help(namespace.title)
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
                    ForEach(labels, id: \.key) { label in
                        Button {
                            labels.removeAll { $0.key == label.key }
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
                if !availableKeys.isEmpty {
                    Button(studioText("应用")) {
                        guard availableKeys.contains(draftKey), values.contains(draftValue) else { return }
                        labels.append(.init(key: draftKey, value: draftValue))
                        closeLabelEditor()
                    }
                    .disabled(!values.contains(draftValue))
                    .accessibilityIdentifier("desktopResourceFinderApplyLabel")
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .controlSize(.small)
    }

    private func resultContent(_ groups: [DesktopResourceSearchInventory.Group], presentation: DesktopFinderResultPresentation,
                               keyboard: DesktopResourceSearchInventory.KeyboardSelection) -> some View {
        let hasQuery = presentation.query.isSearch
        let loaded = currentLoad
        let canReportCount = presentation.showsMatchCount(preserving: confirmedEmptyQuery)
        return VStack(alignment: .leading, spacing: 6) {
            sectionTitle(canReportCount
                         ? studioText("\(presentation.matchCount) 个匹配结果") : studioText("搜索结果"))
                .padding(.horizontal, 14)
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if let issue = workspace.inventoryAccess.authenticationIssue {
                            issueLabel(issue).padding(.horizontal, 6)
                        } else if let currentLoad, !currentLoad.issues.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                issueLabel(currentLoad.issues.joined(separator: "\n"))
                                Button(studioText("重试"), action: workspace.refresh).controlSize(.small)
                            }
                            .padding(.horizontal, 6)
                        }
                        if workspace.inventoryAccess.authenticationIssue != nil {
                            EmptyView()
                        } else if loaded == nil || (hasQuery && groups.isEmpty && presentation.revalidating && !canReportCount) {
                            ProgressView(studioText("正在读取资源…")).controlSize(.small).padding(.horizontal, 6)
                        } else if currentLoad?.coverage.parts.contains(where: { $0.value.isVisible(in: $0.key, access: workspace.inventoryAccess) }) == true {
                            if !hasQuery {
                                Text(studioText("输入资源名称或添加标签。")).foregroundStyle(.secondary).padding(.horizontal, 6)
                            } else if groups.isEmpty {
                                if canReportCount {
                                    Text(studioText("没有符合筛选的资源")).foregroundStyle(.secondary).padding(.horizontal, 6)
                                }
                            } else {
                                if keyboard.exactMatchCount > 1 {
                                    Text(studioText("找到 \(keyboard.exactMatchCount.formatted()) 个同名资源。请查看资源类型和命名空间。"))
                                        .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6)
                                        .accessibilityIdentifier("desktopResourceFinderSameNameResults")
                                }
                                ForEach(groups) { group in
                                    if kind == nil {
                                        sectionTitle(group.kind.title)
                                            .padding(.horizontal, 6)
                                            .frame(minHeight: groupHeadingHeight, alignment: .leading)
                                    }
                                    ForEach(group.rows, id: \.reference) { row in
                                        resultRow(row, highlighted: keyboard.active?.reference == row.reference).id(row.reference)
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
                .onChange(of: highlighted) { if let highlighted { scroll.scrollTo(highlighted) } }
            }
            if openingResource != nil {
                ProgressView(studioText("正在打开资源…")).controlSize(.small)
                    .padding(.horizontal, 14).padding(.bottom, 7)
            } else if let openIssue {
                issueLabel(openIssue, lineLimit: 2).help(openIssue)
                    .padding(.horizontal, 14).padding(.bottom, 7)
            }
        }
        .padding(.top, 8)
    }

    private func resultRow(_ row: DesktopResourceRow, highlighted: Bool) -> some View {
        let labelText = labels.isEmpty ? row.labels["app"].map { "app=" + $0 } : nil
        let resourceScope = [row.reference.kind.title, row.namespace].joined(separator: " · ")
        let description = [kind == nil ? resourceScope : row.namespace, labelText].compactMap { $0 }.joined(separator: " · ")
        return Button { open(row) } label: {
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
        draftKey = availableKeys.first ?? ""
        draftValue = values.first ?? ""
        editingLabel = true
    }

    private func closeLabelEditor() {
        editingLabel = false
        nameFocused = true
    }

    private func move(_ offset: Int, from active: DesktopResourceRow?, in results: [DesktopResourceRow]) -> KeyPress.Result {
        guard showingResults, let active,
              let index = results.firstIndex(where: { $0.reference == active.reference }) else { return .ignored }
        highlighted = results[min(max(index + offset, 0), results.count - 1)].reference
        return .handled
    }

    @discardableResult
    private func submit(_ row: DesktopResourceRow?) -> KeyPress.Result {
        guard showingResults, let row else { return .ignored }
        open(row)
        return .handled
    }

    private func close() {
        if showingHistory { showingHistory = false; nameFocused = true }
        else if draftScope != nil { closeScopeEditor() }
        else if editingLabel { closeLabelEditor() }
        else { closeFinder() }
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
        kind = query.kind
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
        if let data = DesktopResourceSearchHistory.dataByRecording(currentQuery, in: searchContext, from: historyData) {
            historyData = data
        }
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

    private func open(_ row: DesktopResourceRow) {
        guard openingResource == nil, request.kinds.contains(row.reference.kind) else { return }
        let namespace = DesktopNamespace.named(row.namespace)
        guard request.namespaces.contains(namespace) else { return }
        let scope = DesktopInventoryAccess.Scope.list(row.reference.kind, namespace: namespace)
        guard let part = currentLoad?.coverage.parts[scope], part.isVisible(in: scope, access: workspace.inventoryAccess) else { return }
        openIssue = nil
        openingResource = .init(resource: row.reference, query: currentQuery, inventoryRequest: request,
                                access: .init(scope: scope, ticket: part.ticket))
    }

    private func load(_ request: Request) async {
        let connection = self.connection
        let workspace = self.workspace
        let queries = request.kinds.flatMap { kind in request.namespaces.map { (kind: kind, namespace: $0) } }
        var coverage = currentLoad?.coverage ?? .init()
        coverage.retainAuthorized(in: request.inventoryScopes, access: workspace.inventoryAccess)
        for query in queries {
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
                            let snapshot = try await workspace.sharedResources(query.kind, in: connection,
                                namespace: query.namespace, revision: request.revision, freshFor: .seconds(12))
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
        let inventory: DesktopResourceSearchInventory
        if let previous = currentLoad, coverage.hasSameRows(as: previous.coverage) {
            inventory = previous.inventory
        } else {
            let snapshot = coverage.parts.values.flatMap(\.rows)
            inventory = await Task.detached { DesktopResourceSearchInventory(snapshot) }.value
        }
        guard self.request == request, workspace.connection == connection, !Task.isCancelled else { return }
        loaded = .init(request: request, inventory: inventory, coverage: coverage, issues: issues, refreshing: refreshing)
    }

    private func isCurrent(_ target: DetailRequest) -> Bool {
        openingResource == target && currentQuery == target.query && request == target.inventoryRequest && showingResults
    }

    private func loadDetails(_ target: DetailRequest) async {
        do {
            let row = try await workspace.readFinderResource(target.resource, in: connection, source: target.access)
            guard isCurrent(target), !Task.isCancelled else { return }
            openingResource = nil
            if workspace.inspectFoundResource(row, in: connection, workspaceNamespace: workspaceNamespace, source: target.access) { closeFinder() }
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
