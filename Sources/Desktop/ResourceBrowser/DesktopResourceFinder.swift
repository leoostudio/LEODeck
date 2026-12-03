import SwiftUI

struct DesktopResourceFinderRequest: Identifiable {
    let id = UUID()
    let connection: DesktopConnection
    let namespace: DesktopNamespace
}

struct DesktopResourceFinder: View {
    @ObservedObject var workspace: DesktopWorkspace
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
    @State private var showingHistory = false
    @State private var loadAttempt = 0
    @State private var loaded: Loaded?
    @State private var labels: [DesktopResourceSearchInventory.Label] = []
    @State private var editingLabel = false
    @State private var draftKey = ""
    @State private var draftValue = ""
    @State private var highlighted: DesktopResourceReference?
    @State private var openingResource: DesktopResourceReference?
    @State private var openIssue: String?

    private struct Request: Equatable {
        let kinds: [DesktopResourceKind]
        let namespaces: [DesktopNamespace]
        let attempt: Int

        var queryCount: Int { kinds.count * namespaces.count }
    }

    private struct Loaded {
        let request: Request
        let inventory: DesktopResourceSearchInventory
        let issues: [String]
    }

    init(workspace: DesktopWorkspace, scope: DesktopResourceFinderRequest,
         updateSearch: @escaping (DesktopResourceSearchHistory.Query) -> Void, close: @escaping () -> Void) {
        self.workspace = workspace
        self.scope = scope
        self.updateSearch = updateSearch
        closeFinder = close
        _searchScope = State(initialValue: DesktopResourceSearchScope(scope.namespace))
    }

    private var connection: DesktopConnection { scope.connection }
    private var workspaceNamespace: DesktopNamespace { scope.namespace }
    private var namespaces: [String] { workspace.connection == connection ? workspace.namespaces : [] }

    private var request: Request {
        .init(kinds: kind.map { [$0] } ?? DesktopResourceSearchInventory.supportedKinds,
              namespaces: searchScope.namespaces, attempt: loadAttempt)
    }
    private var namespaceChoices: [DesktopNamespace] {
        let named = Set(namespaces.map(DesktopNamespace.named))
            .union([workspaceNamespace]).union(searchScope.selection)
            .union(draftScope?.selection ?? []).subtracting([.all])
        return [.all] + named.sorted { $0.title < $1.title }
    }
    private var scopeTitle: String {
        if searchScope.selection.count == 1, let namespace = searchScope.selection.first { return namespace.title }
        return studioText("\(searchScope.selection.count) 个命名空间")
    }
    private var currentLoad: Loaded? { loaded?.request == request ? loaded : nil }
    private var palette: WorkbenchPalette { .init(scheme: scheme) }
    private var searchContext: DesktopContextKey { .init(connection) }
    private var currentQuery: DesktopResourceSearchHistory.Query {
        .init(kind: kind, scope: searchScope, name: name, labels: labels)
    }
    private var inventory: DesktopResourceSearchInventory? { currentLoad?.inventory }
    private var values: [String] { inventory?.labelValues[draftKey] ?? [] }
    private var availableKeys: [String] {
        let selectedKeys = Set(labels.map(\.key))
        return inventory?.labelKeys.filter { !selectedKeys.contains($0) } ?? []
    }

    var body: some View {
        let groups = inventory?.groups(name: name, labels: labels) ?? []
        let results = groups.flatMap(\.rows)
        let active = highlighted.flatMap { reference in results.first { $0.reference == reference } } ?? results.first
        let loadRequest = request
        let target = openingResource
        VStack(alignment: .leading, spacing: 10) {
            header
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
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(palette.well.opacity(0.5), in: .capsule)
            .glassEffect(.regular, in: .capsule)
            controls
            if showingHistory {
                recentSearches
            } else if draftScope != nil {
                scopeEditor
            } else {
                if editingLabel { labelEditor }
                resultContent(groups, count: results.count, highlight: active?.reference)
                if openingResource != nil {
                    ProgressView(studioText("正在打开资源…")).controlSize(.small)
                } else if let openIssue {
                    issueLabel(openIssue)
                }
            }
        }
        .padding(14)
        .frame(width: 410)
        .accessibilityIdentifier("desktopResourceFinder")
        .task {
            await Task.yield()
            nameFocused = true
        }
        .task(id: loadRequest) { await load(loadRequest) }
        .task(id: target) { if let target { await loadDetails(target, request: loadRequest) } }
        .onChange(of: currentQuery, initial: true) { updateSearch(currentQuery) }
        .onChange(of: request) {
            highlighted = nil
            openingResource = nil
            openIssue = nil
            editingLabel = false
        }
        .onChange(of: name) { highlighted = nil; openIssue = nil; showingHistory = false }
        .onChange(of: labels) { highlighted = nil; openIssue = nil }
        .onChange(of: draftKey) {
            if !values.contains(draftValue) { draftValue = values.first ?? "" }
        }
        .onExitCommand(perform: close)
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(studioText("查找资源")).font(.headline).accessibilityAddTraits(.isHeader)
                Label(connection.context.name, systemImage: "server.rack")
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(connection.context.name)
            }
            Spacer(minLength: 8)
            Picker(studioText("资源类型"), selection: $kind) {
                Text(studioText("全部类型")).tag(nil as DesktopResourceKind?)
                ForEach(DesktopResourceSearchInventory.supportedKinds) { kind in
                    Text(kind.title).tag(Optional(kind))
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(maxWidth: 125, alignment: .trailing)
            .accessibilityIdentifier("desktopResourceFinderKind")
            Button(action: closeFinder) { Image(systemName: "xmark") }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel(studioText("关闭"))
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    showingHistory = false
                    editingLabel = false
                    draftScope = draftScope == nil ? searchScope : nil
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                        Text(scopeTitle).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(palette.ink)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
                .accessibilityLabel(studioText("搜索范围"))
                .accessibilityValue(scopeTitle)
                .help(searchScope.namespaces.map(\.title).joined(separator: ", "))
                .accessibilityIdentifier("desktopResourceFinderScope")
                Button(action: editLabel) {
                    Label(studioText("添加标签"), systemImage: "plus")
                        .foregroundStyle(palette.ink)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
                .disabled(availableKeys.isEmpty)
                .accessibilityIdentifier("desktopResourceFinderAddLabel")
                Spacer(minLength: 0)
            }
            if !labels.isEmpty { labelFilters }
        }
        .controlSize(.small)
    }

    private var recentSearches: some View {
        let entries = DesktopResourceSearchHistory(data: historyData).entries(in: searchContext)
        let visibleRows = CGFloat(min(entries.count, 5))
        return VStack(alignment: .leading, spacing: 7) {
            Text(studioText("最近搜索")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            if entries.isEmpty {
                Text(studioText("暂无搜索记录")).font(.callout).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(entries) { entry in historyRow(entry.query) }
                    }
                }
                .frame(height: visibleRows * resultRowHeight + (visibleRows - 1) * 2)
            }
        }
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
        let choices = namespaceChoices
        return VStack(alignment: .leading, spacing: 8) {
            Text(studioText("选择命名空间")).font(.caption.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(choices, id: \.self) { namespace in
                        Toggle(isOn: Binding(get: { draftScope?.selection.contains(namespace) == true }, set: { selected in
                            draftScope?.set(namespace, selected: selected)
                        })) {
                            Text(namespace.title).lineLimit(1).truncationMode(.middle)
                                .foregroundStyle(palette.ink)
                        }
                        .toggleStyle(.checkbox)
                        .tint(palette.reference)
                        .help(namespace.title)
                        .accessibilityIdentifier("desktopResourceFinderNamespace-" + namespace.title)
                        .frame(minHeight: labelRowHeight)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: CGFloat(min(choices.count, 5)) * labelRowHeight)
            HStack {
                Spacer()
                Button(studioText("取消"), action: closeScopeEditor)
                Button(studioText("应用")) {
                    guard let draftScope, !draftScope.selection.isEmpty else { return }
                    searchScope = draftScope
                    closeScopeEditor()
                }
                .disabled(draftScope?.selection.isEmpty != false)
                .accessibilityIdentifier("desktopResourceFinderApplyNamespaces")
            }
            .controlSize(.small)
        }
        .padding(12)
        .foregroundStyle(palette.ink)
        .background {
            RoundedRectangle(cornerRadius: 16).fill(palette.well.opacity(0.5))
                .glassEffect(.regular, in: .rect(cornerRadius: 16))
        }
        .accessibilityIdentifier("desktopResourceFinderNamespaceEditor")
    }

    private var labelFilters: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(labels, id: \.key) { label in
                        Button {
                            labels.removeAll { $0.key == label.key }
                            nameFocused = true
                        } label: {
                            Label(label.title, systemImage: "xmark.circle.fill")
                                .font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                        }
                        .help(studioText("移除标签 \(label.title)"))
                        .accessibilityLabel(studioText("移除标签 \(label.title)"))
                        .accessibilityIdentifier("desktopResourceFinderLabel-" + label.key)
                        .frame(height: labelRowHeight)
                        .id(label.key)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: CGFloat(min(labels.count, 3)) * labelRowHeight)
            .onChange(of: labels.count) { previous, current in
                if current > previous, let key = labels.last?.key { scroll.scrollTo(key, anchor: .bottom) }
            }
        }
    }

    private var labelEditor: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Picker(studioText("标签键"), selection: $draftKey) {
                ForEach(availableKeys, id: \.self) { Text($0).tag($0) }
            }
            .help(draftKey)
            .accessibilityIdentifier("desktopResourceFinderLabelKey")
            Picker(studioText("标签值"), selection: $draftValue) {
                ForEach(values, id: \.self) { value in
                    Text(value.isEmpty ? studioText("空值") : value).tag(value)
                }
            }
            .help(draftValue)
            .accessibilityIdentifier("desktopResourceFinderLabelValue")
            Button(studioText("应用")) {
                guard availableKeys.contains(draftKey), values.contains(draftValue) else { return }
                labels.append(.init(key: draftKey, value: draftValue))
                editingLabel = false
                nameFocused = true
            }
            .disabled(!values.contains(draftValue))
            .accessibilityIdentifier("desktopResourceFinderApplyLabel")
        }
        .controlSize(.small)
    }

    @ViewBuilder private func resultContent(_ groups: [DesktopResourceSearchInventory.Group], count: Int,
                                            highlight: DesktopResourceReference?) -> some View {
        if let currentLoad, !currentLoad.issues.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                issueLabel(currentLoad.issues.joined(separator: "\n"))
                Button(studioText("重试")) { loadAttempt += 1 }
                    .controlSize(.small)
            }
        }
        if currentLoad == nil {
            ProgressView(studioText("正在读取资源…")).controlSize(.small)
        } else if let currentLoad, currentLoad.issues.count < currentLoad.request.queryCount {
            if name.trimmed.isEmpty, labels.isEmpty {
                Text(studioText("输入资源名称或添加标签。"))
                    .font(.callout).foregroundStyle(.secondary)
            } else if groups.isEmpty {
                Text(studioText("没有符合筛选的资源"))
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                resultList(groups, count: count, highlight: highlight)
            }
        }
    }

    private func resultList(_ groups: [DesktopResourceSearchInventory.Group], count: Int,
                            highlight: DesktopResourceReference?) -> some View {
        let showHeadings = kind == nil
        let headingCount = showHeadings ? groups.count : 0
        let rowSpacing: CGFloat = 2
        let contentHeight = CGFloat(count) * resultRowHeight + CGFloat(headingCount) * groupHeadingHeight
            + CGFloat(count + headingCount - 1) * rowSpacing
        let maxHeight = showHeadings ? 7 * resultRowHeight : 6 * resultRowHeight + 5 * rowSpacing
        return VStack(alignment: .leading, spacing: 10) {
            Text(studioText("\(count) 个匹配结果")).font(.caption).foregroundStyle(.secondary)
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(spacing: rowSpacing) {
                        ForEach(groups) { group in
                            if showHeadings {
                                Text(group.kind.title)
                                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    .padding(.horizontal, 7)
                                    .frame(maxWidth: .infinity, minHeight: groupHeadingHeight, alignment: .leading)
                                    .accessibilityAddTraits(.isHeader)
                            }
                            ForEach(group.rows, id: \.reference) { row in
                                resultRow(row, highlighted: highlight == row.reference).id(row.reference)
                            }
                        }
                    }
                }
                // A popover sizes to its content, and a scroll view has no intrinsic row height.
                .frame(height: min(contentHeight, maxHeight))
                .onChange(of: highlight) { if let highlight { scroll.scrollTo(highlight) } }
            }
        }
    }

    private func resultRow(_ row: DesktopResourceRow, highlighted: Bool) -> some View {
        let labelText = labels.isEmpty ? row.labels["app"].map { "app=" + $0 } : nil
        return Button { open(row) } label: {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.reference.name).font(.callout.monospaced().weight(.medium))
                        .lineLimit(1).truncationMode(.middle).help(row.reference.name)
                    Text([row.namespace, labelText].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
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
        .accessibilityAddTraits(highlighted ? .isSelected : [])
        .accessibilityIdentifier("desktopResourceFinderResult-" + row.reference.kind.rawValue + "/" + row.namespace + "/" + row.reference.name)
    }

    private func issueLabel(_ issue: String) -> some View {
        Label(issue, systemImage: "exclamationmark.triangle")
            .font(.callout).foregroundStyle(palette.warning)
            .lineLimit(5).textSelection(.enabled)
    }

    private func editLabel() {
        guard !editingLabel else { editingLabel = false; return }
        guard let firstKey = availableKeys.first else { return }
        showingHistory = false
        draftScope = nil
        draftKey = firstKey
        draftValue = values.first ?? ""
        editingLabel = true
    }

    private func move(_ offset: Int, from active: DesktopResourceRow?, in results: [DesktopResourceRow]) -> KeyPress.Result {
        guard let active, let index = results.firstIndex(where: { $0.reference == active.reference }) else { return .ignored }
        highlighted = results[min(max(index + offset, 0), results.count - 1)].reference
        return .handled
    }

    @discardableResult
    private func submit(_ row: DesktopResourceRow?) -> KeyPress.Result {
        guard !showingHistory, draftScope == nil, let row else { return .ignored }
        open(row)
        return .handled
    }

    private func close() {
        if showingHistory { showingHistory = false; nameFocused = true }
        else if draftScope != nil { closeScopeEditor() }
        else if editingLabel { editingLabel = false; nameFocused = true }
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
        searchScope = query.scope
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
        nameFocused = true
    }

    private func open(_ row: DesktopResourceRow) {
        guard openingResource == nil, request.kinds.contains(row.reference.kind) else { return }
        openIssue = nil
        openingResource = row.reference
    }

    private func load(_ request: Request) async {
        let connection = self.connection
        let queries = request.kinds.flatMap { kind in request.namespaces.map { (kind: kind, namespace: $0) } }
        var rows: [DesktopResourceRow] = []
        var issues = [String?](repeating: nil, count: queries.count)
        await withTaskGroup(of: (Int, Result<[DesktopResourceRow], Error>).self) { group in
            var pending = queries.indices.makeIterator()
            func enqueueNext() {
                guard !Task.isCancelled, let index = pending.next() else { return }
                let query = queries[index]
                group.addTask {
                    do { return (index, .success(try await DesktopResourceReader.list(query.kind, in: connection, namespace: query.namespace))) }
                    catch { return (index, .failure(error)) }
                }
            }
            for _ in 0..<min(6, queries.count) { enqueueNext() }
            while let (index, result) = await group.next() {
                switch result {
                case .success(let matches): rows.append(contentsOf: matches)
                case .failure(let error):
                    let query = queries[index]
                    issues[index] = [query.kind.title, query.namespace.title, error.localizedDescription].joined(separator: " · ")
                }
                enqueueNext()
            }
        }
        guard self.request == request, !Task.isCancelled else { return }
        let snapshot = rows
        let inventory = await Task.detached { DesktopResourceSearchInventory(snapshot) }.value
        guard self.request == request, !Task.isCancelled else { return }
        loaded = .init(request: request, inventory: inventory, issues: issues.compactMap { $0 })
    }

    private func loadDetails(_ target: DesktopResourceReference, request: Request) async {
        do {
            let row = try await DesktopResourceReader.row(target, in: connection)
            guard openingResource == target, self.request == request, !Task.isCancelled else { return }
            openingResource = nil
            if workspace.inspectFoundResource(row, in: connection, workspaceNamespace: workspaceNamespace) { closeFinder() }
            else { openIssue = ResourceMutationFailure.changedScope.localizedDescription }
        } catch {
            guard openingResource == target, self.request == request, !Task.isCancelled else { return }
            openingResource = nil
            openIssue = error.localizedDescription
        }
    }
}
