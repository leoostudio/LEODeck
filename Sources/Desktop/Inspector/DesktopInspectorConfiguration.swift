import AppKit
import SwiftUI

extension DesktopInspector {
    var pageDetailFacts: DesktopPageDetail? {
        guard workspace.shows(.aiAssistant), matchesLoadedRequest, let content = activeContent,
              !content.isPreview, content.error == nil else { return nil }
        let ref = row.reference
        var facts = DesktopPageDetail(source: ref, version: row.resourceVersion, revision: workspace.revision)
        facts.reclaim = content.pvcReclaimPolicy
        if let access = content.eventsAccess, content.inlineEventsError == nil, ref.uid?.isEmpty == false {
            facts.eventsAccess = access
            var counts: [String: Int] = [:]
            if let latest = content.events.filter({ $0.warning && $0.eventDetail?.target == ref })
                .compactMap(\.eventDetail).max(by: { ($0.lastObserved ?? .distantPast) < ($1.lastObserved ?? .distantPast) }) {
                facts.latestWarning = [latest.reason, latest.lastObserved?.formatted()].compactMap { $0 }.joined(separator: " · ")
            }
            for event in content.events where event.warning {
                guard let info = event.eventDetail, info.target == ref else { continue }
                if workspace.aiFocus.section?.source == ref, workspace.aiFocus.section?.value == .warning(event.id) {
                    facts.selectedWarning = .init(id: event.id, reason: info.reason, time: info.lastObserved?.formatted())
                }
                if let path = info.containerField, path.contains("containers{") || path.contains("Containers{") {
                    counts[path, default: 0] += 1
                }
                if info.reason == "FailedCreate", let date = info.firstObserved ?? info.lastObserved {
                    if date < (facts.firstFailure ?? .distantFuture) {
                        facts.firstFailure = date
                        facts.failureEvent = event.id
                    }
                }
                if info.reason == "FailedMount" || info.reason == "FailedAttachVolume" { facts.mountFailed = true }
            }
            facts.repeatedWarnings = counts.values.max() ?? 0
        }
        if let access = content.relationsAccess, content.relations.issue == nil {
            facts.relationsAccess = access
            facts.consumers = content.relations.links.filter { $0.target.kind == .pods }.count
            facts.usage = content.relations.usage
            if [.jobs, .daemonsets, .statefulsets].contains(ref.kind), ref.uid?.isEmpty == false {
                let children = ref.kind == .jobs ? content.jobPods : content.relations.workloadChildren
                let affected = children.filter {
                    $0.controllerOwner == ref && $0.reference.uid?.isEmpty == false &&
                        (ref.kind == .jobs ? $0.podPhase == "Failed" : [.failure, .unready, .waiting].contains(DesktopPodState($0)))
                }
                if let first = affected.min(by: { $0.created < $1.created }) {
                    facts.pod = first.reference
                    let claims = Set(first.pvcVolumes.map(\.claim))
                    if ref.kind == .statefulsets, claims.count == 1, let name = claims.first, !name.isEmpty,
                       workspace.showsResource(.persistentvolumeclaims) {
                        facts.dependency = .init(kind: .persistentvolumeclaims, name: name, namespace: ref.namespace, uid: nil)
                    }
                }
            }
            if isDeployment, let replica = currentReplica?.current, let pods = content.deploymentPods,
               let stamp = content.deploymentPodsAccess, content.deploymentPodsError == nil {
                facts.podsAccess = stamp
                facts.pod = pods.first {
                    $0.controllerOwner == replica && $0.reference.uid?.isEmpty == false &&
                        [.failure, .unready, .waiting].contains(DesktopPodState($0))
                }?.reference
            }
        }
        if [.configmaps, .secrets].contains(ref.kind), tab == .data {
            if configuration.draft?.changed == true { facts.key = .changed }
            else if let key = configuration.key {
                switch content.configurationRows.first(where: { $0.id == key })?.summary {
                case .empty: facts.key = .empty
                case .binary: facts.key = .binary
                case .hidden: facts.key = .hidden
                case nil: facts.key = .missing
                default: facts.key = .present
                }
            }
        }
        return facts
    }

    struct ConfigurationPresentation {
        fileprivate var mode = ConfigurationDataMode.table
        var query = ""
        var key: ConfigurationKey?
        var savedKey: ConfigurationKey?
        var document: ConfigurationDocument?
        var draft: InlineConfiguration?
        var reveal: SecretReveal?
        fileprivate var value: ConfigurationEntry?
        fileprivate var error: String?
    }

    fileprivate enum ConfigurationDataMode: CaseIterable, Hashable {
        case table, preview

        var title: String { studioText(self == .table ? "键值表" : "逐键预览") }
    }

    enum ConfigurationValueSummary {
        case text(String), empty, multiline(Int), binary(Int?), hidden

        var title: String {
            switch self {
            case .text(let value): value
            case .empty: studioText("空值")
            case .multiline(let lines): studioText("\(lines.formatted()) 行")
            case .binary(let bytes): bytes.map { "Base64 · " + $0.formatted() + " B" } ?? "Base64"
            case .hidden: studioText("值已隐藏")
            }
        }
    }

    struct ConfigurationDataRow: Identifiable {
        let id: ConfigurationKey
        let summary: ConfigurationValueSummary
        let entry: ConfigurationEntry?

        init(entry: ConfigurationEntry) {
            self.id = entry.configurationKey
            self.entry = entry
            if entry.format == .base64 {
                summary = .binary(Data(base64Encoded: entry.value)?.count)
            } else if entry.value.isEmpty {
                summary = .empty
            } else {
                let lines = entry.value.lazy.filter(\.isNewline).count + 1
                let prefix = entry.value.prefix(120)
                summary = lines > 1 ? .multiline(lines)
                    : .text(prefix.endIndex == entry.value.endIndex ? String(prefix) : String(prefix) + "…")
            }
        }

        init(secretKey: String) {
            id = .init(section: .data, name: secretKey)
            summary = .hidden
            entry = nil
        }
    }

    struct ConfigurationDocument: Identifiable {
        let edit: DesktopConfigurationEdit
        let entry: ConfigurationEntry
        var id: UUID { edit.id }
    }

    struct InlineConfiguration {
        let edit: DesktopConfigurationEdit
        let key: ConfigurationKey
        var original: String
        var value: String
        var busy = false
        var failure: ConfigurationFailure?
        var needsReload = false

        var id: UUID { edit.id }
        var changed: Bool { !original.utf8.elementsEqual(value.utf8) }
    }

    struct SecretReveal: Equatable {
        let request: Request
        let key: String
    }

    var configurationHeader: some View {
        let appearance = configurationAppearance
        let type = isSecret ? (row.status.isEmpty ? "Secret" : "Secret · " + row.status) : "ConfigMap"
        return HStack(alignment: .top, spacing: 9) {
            Image(systemName: isSecret ? "lock.fill" : "list.bullet.rectangle")
                .font(.system(size: 16, weight: .medium)).foregroundStyle(appearance.kindColor)
                .frame(width: 33, height: 33)
                .background(appearance.kindColor.opacity(0.12), in: .rect(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                resourceTitle
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        configurationKindBadge(type)
                        configurationNamespaceLabel
                        Text(connection.context.name).foregroundStyle(.secondary)
                    }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 4) {
                        configurationKindBadge(type)
                        configurationNamespaceLabel
                        Text(connection.context.name).foregroundStyle(.secondary)
                    }
                }
                if activeContent?.configurationImmutable == true {
                    Label(studioText("不可变"), systemImage: "lock").foregroundStyle(.secondary)
                } else if workspace.readOnly {
                    Label(studioText("只读"), systemImage: "lock").foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 5) {
                locateResourceButton
                if isListSelection { resourceActions }
            }
            .controlSize(.small)
        }
    }

    private func configurationKindBadge(_ type: String) -> some View {
        Text(type).fontWeight(.medium).foregroundStyle(configurationAppearance.kindColor)
            .lineLimit(1).truncationMode(.middle).help(type)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(configurationAppearance.kindColor.opacity(0.10), in: .rect(cornerRadius: 4))
    }

    private var configurationNamespaceLabel: some View {
        DesktopScopeLabel(title: row.namespace, appearance: configurationAppearance.namespace, defaultIcon: .folder)
            .lineLimit(1).truncationMode(.middle).help(row.namespace)
    }

    @ViewBuilder var configurationData: some View {
        if let content = activeContent {
            let items = configurationRows(in: content)
            if let error = content.error, configuration.draft == nil {
                ScrollView { errorLabel(error).padding(12) }
            } else if items.isEmpty {
                VStack(spacing: 8) {
                    ContentUnavailableView(studioText("没有数据键。"), systemImage: isSecret ? "key" : "doc")
                    configurationAddButton
                }
                .padding(12)
            } else {
                let query = configuration.query.trimmed
                let rows = items.filter { configurationKeyMatches($0.id, query: query) }
                let groups = Set(items.map { $0.id.section }).count > 1
                VStack(alignment: .leading, spacing: 8) {
                    configurationDataControls(total: items.count, matches: rows.count, filtering: !query.isEmpty)
                    if let error = content.error { errorLabel(error) }
                    if rows.isEmpty {
                        ContentUnavailableView(studioText("没有匹配的键名"), systemImage: "magnifyingglass")
                    } else if configuration.mode == .table {
                        configurationTable(rows, groups: groups)
                    } else if let current = rows.first(where: { $0.id == configuration.key }) ?? rows.first {
                        configurationSplitView(rows, selected: current, isSecret: isSecret)
                    }
                }
                .padding(Self.configurationInset)
                .tint(configurationAppearance.kindColor)
            }
        } else {
            ProgressView(studioText("正在读取…")).controlSize(.small).padding(12)
        }
    }

    private func configurationRows(in content: Content) -> [ConfigurationDataRow] {
        guard let draft = configuration.draft,
              !content.configurationRows.contains(where: { $0.id == draft.key }) else { return content.configurationRows }
        let entry = ConfigurationEntry(section: draft.key.section, format: .text, key: draft.key.name, value: draft.original)
        return content.configurationRows + [.init(entry: entry)]
    }

    private func configurationDataControls(total: Int, matches: Int, filtering: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text(filtering ? studioText("匹配 \(matches.formatted())/\(total.formatted())") : studioText("\(total.formatted()) 个键"))
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if total > 1 {
                    Picker(studioText("数据视图"), selection: Binding(get: { configuration.mode }, set: { mode in
                        if configuration.mode != mode { hideSecretValue() }
                        configuration.mode = mode
                    })) {
                        ForEach(ConfigurationDataMode.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                    .disabled(configuration.draft != nil)
                    .accessibilityIdentifier("desktopConfigurationDataMode")
                }
                configurationAddButton
            }
            if total > 1 || filtering {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField(studioText("按键名筛选"), text: Binding(get: { configuration.query }, set: updateConfigurationQuery))
                        .textFieldStyle(.plain)
                        .accessibilityIdentifier("desktopConfigurationKeyFilter")
                    if !configuration.query.isEmpty {
                        Button { updateConfigurationQuery("") } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .help(studioText("清除筛选"))
                            .accessibilityLabel(studioText("清除筛选"))
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .background(palette.well, in: .rect(cornerRadius: 6))
                .disabled(configuration.draft != nil)
            }
        }
        .controlSize(.small)
    }

    @ViewBuilder private var configurationAddButton: some View {
        if isListSelection {
            Button {
                hideSecretValue()
                workspace.presentConfiguration(row, action: .addKey)
            } label: {
                Label(studioText("添加键"), systemImage: "plus")
            }
            .disabled(!canEditConfiguration || configuration.draft != nil)
            .accessibilityIdentifier("desktopConfigurationAddKey")
        }
    }

    private static let configurationInset: CGFloat = 12
    private static let configurationRowInset: CGFloat = 9
    private static let configurationColumnDividerWidth: CGFloat = 16
    private static let configurationActionSpacing: CGFloat = 8
    private static let configurationMinimumKeyWidth: CGFloat = 100
    private static let configurationMinimumValueWidth: CGFloat = 110
    private static let configurationKeyIconWidth: CGFloat = 16
    private static let configurationKeyIconSpacing: CGFloat = 5

    private var configurationTableContentWidth: CGFloat {
        max(0, width - 2 * (Self.configurationInset + Self.configurationRowInset))
    }
    private var configurationActionColumnWidth: CGFloat { isSecret ? 216 : 128 }
    private var compactConfigurationRows: Bool {
        configurationTableContentWidth < Self.configurationMinimumKeyWidth + Self.configurationColumnDividerWidth
            + Self.configurationMinimumValueWidth + configurationActionColumnWidth + Self.configurationActionSpacing
    }
    private var configurationKeyWidthLimits: ClosedRange<CGFloat> {
        let actionWidth = compactConfigurationRows ? 0 : configurationActionColumnWidth + Self.configurationActionSpacing
        let available = configurationTableContentWidth - Self.configurationColumnDividerWidth
            - Self.configurationMinimumValueWidth - actionWidth
        let maximum = max(0, available)
        return min(Self.configurationMinimumKeyWidth, maximum)...maximum
    }
    private var configurationKeyBaseWidth: CGFloat {
        clampedConfigurationKeyWidth(workspace.dialogs.preferredConfigurationKeyWidth
            ?? min(220, configurationTableContentWidth * 0.34))
    }
    private var configurationKeyColumnWidth: CGFloat {
        clampedConfigurationKeyWidth(configurationKeyBaseWidth + configurationKeyResizeOffset)
    }
    private var configurationKeyFont: NSFont {
        .monospacedSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize, weight: .medium)
    }

    private func clampedConfigurationKeyWidth(_ value: CGFloat) -> CGFloat {
        let limits = configurationKeyWidthLimits
        return min(max(value, limits.lowerBound), limits.upperBound)
    }

    private func resizeConfigurationKeyColumn(to value: CGFloat) {
        let adjusted = clampedConfigurationKeyWidth(value)
        if adjusted != configurationKeyBaseWidth { workspace.dialogs.preferredConfigurationKeyWidth = adjusted }
    }

    private func fitConfigurationKeyColumn(to rows: [ConfigurationDataRow]) {
        let attributes: [NSAttributedString.Key: Any] = [.font: configurationKeyFont]
        let longest = rows.lazy.map { ($0.id.name as NSString).size(withAttributes: attributes).width }.max() ?? 0
        // Keep the requested width when the current inspector is too narrow to show it.
        workspace.dialogs.preferredConfigurationKeyWidth = ceil(longest) + Self.configurationKeyIconWidth
            + Self.configurationKeyIconSpacing + 2
    }

    private func configurationTable(_ rows: [ConfigurationDataRow], groups: Bool) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section {
                        if groups {
                            ForEach(ConfigurationSection.allCases, id: \.self) { section in
                                let entries = rows.filter { $0.id.section == section }
                                if !entries.isEmpty {
                                    Text(section.rawValue).font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 8).padding(.vertical, 5)
                                        .accessibilityAddTraits(.isHeader)
                                    ForEach(entries) { configurationTableRow($0) }
                                }
                            }
                        } else {
                            ForEach(rows) { configurationTableRow($0) }
                        }
                    } header: {
                        configurationTableHeader(rows)
                    }
                }
                .background(palette.surface)
                .clipShape(.rect(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(palette.border).allowsHitTesting(false))
            }
            .onAppear {
                if let key = configuration.key { scroll.scrollTo(key, anchor: .center) }
            }
            .onChange(of: configuration.key) { _, key in
                if let key { scroll.scrollTo(key, anchor: .center) }
            }
        }
        .accessibilityIdentifier("desktopConfigurationKeyValueTable")
    }

    private func configurationTableHeader(_ rows: [ConfigurationDataRow]) -> some View {
        HStack(spacing: 0) {
            Text(studioText("键名")).frame(width: configurationKeyColumnWidth, alignment: .leading)
            configurationKeyColumnDivider(rows)
            Text(studioText(isSecret ? "值状态" : "值")).frame(maxWidth: .infinity, alignment: .leading)
            if !compactConfigurationRows {
                Spacer(minLength: 0).frame(width: Self.configurationActionSpacing)
                Text(studioText("操作")).frame(width: configurationActionColumnWidth, alignment: .trailing)
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(configurationAppearance.kindColor)
        .padding(.horizontal, Self.configurationRowInset).padding(.vertical, 3)
        .background(configurationAppearance.kindColor.opacity(0.11))
        .background(palette.surface)
    }

    private func configurationKeyColumnDivider(_ rows: [ConfigurationDataRow]) -> some View {
        Color.clear
            .frame(width: Self.configurationColumnDividerWidth, height: 24)
            .overlay {
                Rectangle().fill(configurationAppearance.kindColor.opacity(0.45))
                    .frame(width: 1, height: 18).allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .pointerStyle(.columnResize)
            .gesture(
                DragGesture(minimumDistance: 3, coordinateSpace: .global)
                    .updating($configurationKeyResizeOffset) { value, offset, _ in
                        offset = value.translation.width
                    }
                    .onEnded { value in
                        resizeConfigurationKeyColumn(to: configurationKeyBaseWidth + value.translation.width)
                    }
                    .simultaneously(with: TapGesture(count: 2).onEnded { fitConfigurationKeyColumn(to: rows) })
            )
            .help(studioText("拖动调整键名列宽，双击自动适配。"))
            .accessibilityElement()
            .accessibilityLabel(studioText("键名列宽"))
            .accessibilityValue(Int(configurationKeyColumnWidth.rounded()).formatted())
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: resizeConfigurationKeyColumn(to: configurationKeyBaseWidth + 20)
                case .decrement: resizeConfigurationKeyColumn(to: configurationKeyBaseWidth - 20)
                @unknown default: break
                }
            }
            .accessibilityAction(named: Text(studioText("自动适配键名列宽"))) { fitConfigurationKeyColumn(to: rows) }
            .accessibilityIdentifier("desktopConfigurationKeyColumnResize")
    }

    private func configurationTableRow(_ item: ConfigurationDataRow) -> some View {
        let draft = configuration.draft.flatMap { $0.key == item.id ? $0 : nil }
        let revealing = isSecret && configuration.reveal == SecretReveal(request: request, key: item.id.name)
        let visible = revealing && configuration.value != nil
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 0) {
                configurationRowKey(item)
                    .frame(width: configurationKeyColumnWidth, alignment: .leading)
                Spacer(minLength: 0).frame(width: Self.configurationColumnDividerWidth)
                Group {
                    if let draft {
                        inlineConfigurationField(draft)
                    } else if isSecret {
                        Label(studioText(visible ? "当前可见" : "值已隐藏"), systemImage: visible ? "eye" : "lock")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(visible ? palette.network : configurationAppearance.kindColor)
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background((visible ? palette.network : configurationAppearance.kindColor).opacity(0.10),
                                        in: .rect(cornerRadius: 4))
                    } else {
                        configurationSummary(item)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !compactConfigurationRows {
                    Spacer(minLength: 0).frame(width: Self.configurationActionSpacing)
                    configurationRowActions(item, draft: draft)
                        .frame(width: configurationActionColumnWidth, alignment: .trailing)
                }
            }
            if compactConfigurationRows {
                configurationRowActions(item, draft: draft).frame(maxWidth: .infinity, alignment: .trailing)
            }
            if let draft { inlineConfigurationStatus(draft) }
            if item.id == configuration.savedKey {
                Label(studioText("已保存"), systemImage: "checkmark.circle")
                    .font(.caption).foregroundStyle(palette.positive)
            }
            if revealing { secretRevealContent }
        }
        .padding(.horizontal, Self.configurationRowInset).padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(visible ? palette.network.opacity(0.10)
                    : draft != nil || item.id == configuration.key ? configurationAppearance.namespaceColor.opacity(0.10) : .clear)
        .overlay(alignment: .bottom) { Divider() }
        .contextMenu {
            Button(studioText("复制键名")) { copy(item.id.name) }
            if let entry = item.entry {
                Button(studioText("复制")) { copy(entry.value) }
                if entry.supportsInlineEditing {
                    Button(studioText("在弹窗中打开…")) { openConfigurationDocument(entry) }
                        .disabled(configuration.draft != nil)
                }
            }
            configurationKeyRemovalButton(item.id)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopConfigurationKeyRow")
        .id(item.id)
    }

    private func configurationRowKey(_ item: ConfigurationDataRow) -> some View {
        let symbol = switch item.summary {
        case .hidden: "key"
        case .binary: "01.square"
        default: "doc.text"
        }
        return HStack(alignment: .firstTextBaseline, spacing: Self.configurationKeyIconSpacing) {
            Image(systemName: symbol).frame(width: Self.configurationKeyIconWidth, alignment: .leading)
                .accessibilityHidden(true)
            Text(verbatim: item.id.name)
                .lineLimit(compactConfigurationRows ? 2 : 1)
                .truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(Font(configurationKeyFont))
        .help(item.id.name)
    }

    private func configurationSummary(_ item: ConfigurationDataRow) -> some View {
        let syntax = item.id.syntax
        let structured = syntax == .yaml || syntax == .json
        let summary: String
        if structured {
            let lines = item.entry.flatMap { entry in entry.value.isEmpty ? nil : entry.value.lazy.filter(\.isNewline).count + 1 }
            summary = [syntax.title, lines.map { studioText("\($0.formatted()) 行") } ?? item.summary.title].joined(separator: " · ")
        } else {
            summary = item.summary.title
        }
        return Text(verbatim: summary)
            .font(.system(.callout, design: structured ? .default : .monospaced))
            .foregroundStyle(structured ? AnyShapeStyle(configurationAppearance.kindColor) : AnyShapeStyle(.secondary))
            .lineLimit(1)
            .help(summary)
    }

    private func configurationRowActions(_ item: ConfigurationDataRow, draft: InlineConfiguration?) -> some View {
        HStack(spacing: 5) {
            if let draft {
                Button(studioText("取消")) { configuration.draft = nil }.disabled(draft.busy)
                Button(studioText("保存")) { Task { await submitInlineConfiguration() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.busy || draft.needsReload || !draft.changed || !canEditConfiguration)
                    .accessibilityIdentifier("desktopConfigurationInlineSave")
            } else if isSecret {
                secretRevealButton(item.id)
                configurationKeyEditButton(item.id)
            } else if let entry = item.entry {
                if entry.supportsInlineEditing {
                    if isListSelection {
                        Button(studioText("编辑")) { beginInlineConfiguration(entry) }
                            .disabled(!canEditConfiguration || configuration.draft != nil)
                            .accessibilityIdentifier("desktopConfigurationInlineEdit")
                    }
                } else {
                    configurationDocumentButton(entry)
                }
            }
            if draft == nil { configurationKeyRemovalButton(item.id, iconOnly: true) }
        }
        .controlSize(.small)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func inlineConfigurationField(_ draft: InlineConfiguration) -> some View {
        TextField(studioText("新值"), text: Binding(get: { configuration.draft?.value ?? draft.value },
            set: { configuration.draft?.value = $0 }))
            .textFieldStyle(.roundedBorder)
            .font(.system(.callout, design: .monospaced))
            .autocorrectionDisabled()
            .focused($inlineConfigurationFocused)
            .onAppear { inlineConfigurationFocused = true }
            .disabled(draft.busy)
            .onSubmit { Task { await submitInlineConfiguration() } }
            .accessibilityIdentifier("desktopConfigurationInlineValue")
    }

    private func inlineConfigurationStatus(_ draft: InlineConfiguration) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(studioText("原值") + " · " + (draft.original.isEmpty ? studioText("空值") : draft.original))
                .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2)
            if let failure = draft.failure {
                Label(failure.localizedDescription, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(palette.warning)
                    .accessibilityIdentifier("desktopConfigurationInlineError")
            }
            if draft.needsReload {
                Button(studioText("重新读取并保留输入")) { Task { await submitInlineConfiguration(.reload) } }
                    .controlSize(.small).disabled(draft.busy || !canEditConfiguration)
            } else if draft.changed {
                Button(studioText("复制修改命令")) { Task { await submitInlineConfiguration(.copy) } }
                    .controlSize(.small).disabled(draft.busy || !canEditConfiguration)
                    .accessibilityIdentifier("desktopConfigurationInlineCopyCommand")
            }
            if draft.busy { ProgressView().controlSize(.small) }
        }
    }

    private func configurationSplitView(_ rows: [ConfigurationDataRow], selected: ConfigurationDataRow, isSecret: Bool) -> some View {
        Group {
            if width >= 530 {
                HStack(alignment: .top, spacing: 12) {
                    configurationKeyList(rows, selected: selected.id, isSecret: isSecret)
                        .frame(width: min(200, width * 0.30))
                    Divider()
                    configurationValue(selected)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Picker(studioText("键名"), selection: Binding(get: { selected.id }, set: { selectConfigurationKey($0) })) {
                        ForEach(rows) { item in Text(item.id.name).lineLimit(1).tag(item.id) }
                    }
                    .controlSize(.small)
                    .accessibilityIdentifier("desktopConfigurationKey")
                    configurationValue(selected)
                }
            }
        }
    }

    private func configurationKeyList(_ rows: [ConfigurationDataRow], selected: ConfigurationKey, isSecret: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            sectionTitle(studioText("键名"), symbol: isSecret ? "key" : "list.bullet")
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(rows) { item in
                        let key = item.id
                        Button { selectConfigurationKey(key) } label: {
                            Label(key.name, systemImage: isSecret ? "key" : "doc.text")
                                .lineLimit(2).truncationMode(.middle).help(key.name)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .multilineTextAlignment(.leading)
                                .padding(6)
                                .background {
                                    if key == selected { RoundedRectangle(cornerRadius: 5).fill(palette.reference.opacity(0.14)) }
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(key == selected ? .isSelected : [])
                    }
                }
            }
            .accessibilityIdentifier("desktopConfigurationKey")
        }
    }

    func configurationKeyMatches(_ key: ConfigurationKey, query: String) -> Bool {
        query.isEmpty || key.name.localizedCaseInsensitiveContains(query)
    }

    private func updateConfigurationQuery(_ query: String) {
        hideSecretValue()
        configuration.query = query
        if let key = configuration.key, !configurationKeyMatches(key, query: query.trimmed) {
            configuration.key = nil
        }
    }

    func selectConfigurationKey(_ key: ConfigurationKey?) {
        hideSecretValue()
        configuration.key = key
    }

    private func configurationEditRequest(for key: ConfigurationKey) -> DesktopConfigurationEdit {
        .init(connection: connection, reference: row.reference, workspaceNamespace: workspace.namespace, action: .changeKey(key))
    }

    func isCurrentConfigurationEdit(_ edit: DesktopConfigurationEdit) -> Bool {
        guard let reference = edit.reference, canEditConfiguration else { return false }
        return workspace.canEditSelectedConfiguration(reference, in: edit.connection, namespace: edit.workspaceNamespace)
    }

    private func openConfigurationDocument(_ entry: ConfigurationEntry) {
        guard !isSecret, configuration.draft == nil else { return }
        configuration.savedKey = nil
        configuration.document = .init(edit: configurationEditRequest(for: entry.configurationKey), entry: entry)
    }

    private func beginInlineConfiguration(_ entry: ConfigurationEntry) {
        guard canEditConfiguration, !isSecret, configuration.draft == nil, entry.supportsInlineEditing else { return }
        configuration.savedKey = nil
        let key = entry.configurationKey
        configuration.draft = .init(edit: configurationEditRequest(for: key), key: key, original: entry.value, value: entry.value)
    }

    private enum InlineConfigurationAction { case save, reload, copy }

    private func submitInlineConfiguration(_ action: InlineConfigurationAction = .save) async {
        guard let draft = configuration.draft, !draft.busy, canEditConfiguration,
              action == .reload ? draft.needsReload : draft.changed && !draft.needsReload,
              let reference = draft.edit.reference, reference.kind == .configmaps,
              let scope = workbench.lookupScope(for: draft.edit.connection.context, namespace: reference.namespace),
              scope.connection == draft.edit.connection else { return }
        let isCurrent = {
            self.configuration.draft?.id == draft.id && self.isCurrentConfigurationEdit(draft.edit)
        }
        guard isCurrent() else { return }
        configuration.draft?.busy = true
        configuration.draft?.failure = nil
        defer { if configuration.draft?.id == draft.id { configuration.draft?.busy = false } }
        let resource = KubernetesResource(kind: .configMap, name: reference.name)
        do {
            try await workbench.verifyConfigurationPatchPermission(resource, in: scope, validate: isCurrent)
            let current = try await workbench.loadConfiguration(resource, in: scope, validate: isCurrent)
            guard current.metadata.uid == reference.uid, let previous = current.data?[draft.key.name] else {
                throw ConfigurationFailure.conflict
            }
            guard current.immutable != true else { throw ConfigurationFailure.immutable }
            if action == .reload {
                configuration.draft?.original = previous
                configuration.draft?.needsReload = false
                return
            }
            guard previous.utf8.elementsEqual(draft.original.utf8) else { throw ConfigurationFailure.conflict }
            let entry = ConfigurationEntry(section: .data, format: .text, key: draft.key.name, value: draft.value)
            let review = try current.reviewEntry(entry, replacing: draft.key)
            if action == .copy {
                if isCurrent(), let command = review.terminalCommand(in: scope) { workbench.copy(command) }
                return
            }
            _ = try await workbench.saveConfiguration(review, resource: resource, in: scope, validate: isCurrent)
            guard isCurrent() else { return }
            configuration.draft = nil
            workspace.configurationDidSave(reference, in: draft.edit.connection, key: draft.key)
        } catch is CancellationError {
            return
        } catch {
            guard configuration.draft?.id == draft.id else { return }
            let failure = (error as? ConfigurationFailure) ?? .read
            configuration.draft?.failure = failure
            switch failure {
            case .conflict, .uncertainWrite: configuration.draft?.needsReload = true
            default: break
            }
        }
    }

    @ViewBuilder private func configurationValue(_ item: ConfigurationDataRow) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            sectionTitle(item.id.name, symbol: isSecret ? "key" : "doc.text")
            HStack {
                if let entry = item.entry {
                    Button(studioText("复制")) { copy(entry.value) }
                    configurationDocumentButton(entry)
                    Spacer(minLength: 0)
                    Text(entry.configurationKey.syntax.title).font(.caption).foregroundStyle(.secondary)
                } else {
                    secretRevealButton(item.id)
                    configurationKeyEditButton(item.id)
                }
                configurationKeyRemovalButton(item.id)
            }
            .controlSize(.small)
            if let entry = item.entry {
                DesktopConfigurationValuePreview(entry: entry, wraps: wrapsText)
            } else if configuration.reveal == SecretReveal(request: request, key: item.id.name) {
                secretRevealContent
            } else {
                Label(studioText("值已隐藏"), systemImage: "lock")
                    .font(.caption).foregroundStyle(configurationAppearance.kindColor)
            }
        }
    }

    private func configurationDocumentButton(_ entry: ConfigurationEntry) -> some View {
        Button(studioText(entry.configurationKey.syntax == .yaml ? "打开 YAML…" : "打开值…")) {
            openConfigurationDocument(entry)
        }
        .disabled(configuration.draft != nil)
        .accessibilityIdentifier("desktopConfigurationOpenValue")
    }

    private func secretRevealButton(_ key: ConfigurationKey) -> some View {
        let reveal = SecretReveal(request: request, key: key.name)
        let revealing = configuration.reveal == reveal
        return Button {
            hideSecretValue()
            if !revealing { configuration.reveal = reveal }
        } label: {
            Label(studioText(revealing ? "隐藏值" : "显示值"), systemImage: revealing ? "eye.slash" : "eye")
        }
        .disabled(request.resource.uid == nil)
        .accessibilityIdentifier("desktopRevealSecretValue")
    }

    @ViewBuilder private var secretRevealContent: some View {
        if let value = configuration.value {
            VStack(alignment: .leading, spacing: 4) {
                if value.format == .base64 { Text("Base64").font(.caption).foregroundStyle(.secondary) }
                DesktopConfigurationValuePreview(entry: value, wraps: wrapsText)
                    .frame(height: value.value.isEmpty ? 34 : value.value.contains(where: \.isNewline) ? 124 : 54)
            }
        } else if let error = configuration.error {
            errorLabel(error)
        } else {
            ProgressView(studioText("正在读取…")).controlSize(.small)
        }
    }

    var configurationMetadata: some View {
        VStack(alignment: .leading, spacing: 0) {
            formatPicker(tabs: [.metadata, .yaml], identifier: "desktopConfigurationFormat")
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !row.created.isEmpty { field(studioText("创建时间"), row.created) }
                    if let uid = row.reference.uid { field("UID", uid) }
                    if row.reference.kind == .secrets {
                        Text(studioText("敏感字段已隐藏。")).font(.caption).foregroundStyle(.secondary)
                    }
                    configurationEditButton(startsInYAML: false)
                    metadata("Labels", row.labels)
                    metadata("Annotations", row.annotations)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
        }
    }

    func hideSecretValue() {
        configuration.reveal = nil
        configuration.value = nil
        configuration.error = nil
    }

    @ViewBuilder func configurationEditButton(startsInYAML: Bool) -> some View {
        if isListSelection {
            Button(studioText("编辑配置…")) {
                hideSecretValue()
                workspace.presentConfiguration(row, startsInYAML: startsInYAML)
            }
            .disabled(workspace.readOnly || row.reference.uid == nil)
            .accessibilityIdentifier("desktopInspectorEditConfiguration")
        }
    }

    @ViewBuilder private func configurationKeyEditButton(_ key: ConfigurationKey) -> some View {
        if isListSelection && isSecret {
            Button(studioText("替换值…")) {
                hideSecretValue()
                configuration.savedKey = nil
                workspace.presentConfiguration(row, action: .changeKey(key))
            }
            .disabled(!canEditConfiguration)
            .accessibilityIdentifier("desktopConfigurationEditKey")
        }
    }

    @ViewBuilder private func configurationKeyRemovalButton(_ key: ConfigurationKey, iconOnly: Bool = false) -> some View {
        if isListSelection {
            Button(role: .destructive) {
                guard canEditConfiguration, configuration.draft == nil else { return }
                hideSecretValue()
                configuration.savedKey = nil
                workspace.presentConfiguration(row, action: .removeKey(key))
            } label: {
                if iconOnly { Image(systemName: "trash") }
                else { Text(studioText("删除键…")) }
            }
            .disabled(!canEditConfiguration || configuration.draft != nil)
            .help(studioText("删除键…"))
            .accessibilityLabel(studioText("删除键…"))
            .accessibilityIdentifier("desktopConfigurationRemoveKey")
        }
    }

    func loadSecretValue(_ reveal: SecretReveal) async {
        do {
            guard workspace.connection == reveal.request.connection else { throw ConfigurationFailure.environmentChanged }
            let value = try await DesktopResourceReader.secretValue(for: reveal.key, resource: reveal.request.resource,
                                                                    in: reveal.request.connection)
            guard isCurrentSecretReveal(reveal) else { return }
            configuration.value = value
        } catch {
            guard isCurrentSecretReveal(reveal) else { return }
            configuration.error = error.localizedDescription
        }
    }

    private func isCurrentSecretReveal(_ reveal: SecretReveal) -> Bool {
        !Task.isCancelled && configuration.reveal == reveal && request == reveal.request
            && workspace.connection == reveal.request.connection
    }
}
