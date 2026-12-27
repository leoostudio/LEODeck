import AppKit
import SwiftUI

struct CommandResultsView: View {
    let output: QueryOutput
    @ObservedObject var model: WorkbenchModel
    let back: () -> Void
    var openDesktopLog: ((MenuDesktopLogSelection) -> Void)? = nil
    var openResource: ((MenuBarResourceRoute, KubernetesLookupScope) -> Void)? = nil

    @Environment(\.colorScheme) private var scheme
    @FocusState private var searchFocused: Bool
    @FocusState private var listFocused: Bool
    @State private var search = ""
    @State private var sort = Sort.defaultOrder
    @State private var warningsOnly = false
    @State private var selected: String?
    @State private var scrollPosition: String?
    @State private var inspection: Inspection?
    @State private var showingRaw = false
    @State private var showingCommand = false

    private enum Sort: String, CaseIterable, Identifiable {
        case defaultOrder = "默认顺序"
        case name = "按名称"
        case restarts = "重启次数最多"
        var id: Self { self }
    }

    private struct Inspection {
        let pod: PodResult
        let initialTab: PodInspectionView.Tab
    }

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }
    private var stale: Bool { output.environment.map { $0 != model.kubernetesLookupScope } ?? false }
    private var isEventList: Bool { output.query == .events || output.query == .warnings }
    private var hasWarnings: Bool {
        isEventList || output.query == .pods || output.query == .deployments || output.query == .nodes || output.query == .claims
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading
            if stale {
                ProgressView(studioText("正在切换环境…")).controlSize(.small)
            } else if let inspection, let scope = output.environment {
                PodInspectionView(model: model, pod: inspection.pod, scope: scope, initialTab: inspection.initialTab,
                                  openDesktopLog: openDesktopLog, openResource: openResource)
            } else {
                resultBody
            }
        }
        .controlSize(.small)
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                Button {
                    if inspection != nil { inspection = nil } else { back() }
                } label: {
                    Label(inspection == nil ? studioText("命令") : output.title, systemImage: "chevron.left")
                }
                .buttonStyle(.plain)
                Text(inspection == nil ? output.title : "Pod")
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if inspection == nil && !stale {
                    if !output.finished {
                        ProgressView().controlSize(.mini)
                    } else {
                        StudioStatusLabel(StudioStatus(title: statusLabel, severity: output.result?.succeeded == true ? .healthy : .failure))
                            .font(.system(size: 10, weight: .medium))
                    }
                    Button { model.refreshOutput() } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(!output.finished)
                        .help(studioText("刷新结果"))
                        .accessibilityLabel(studioText("刷新结果"))
                }
                Button { model.toggleResultsSize() } label: {
                    Image(systemName: model.resultsExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                }
                .help(model.resultsExpanded ? studioText("收起面板") : studioText("展开面板"))
                .accessibilityLabel(model.resultsExpanded ? studioText("收起面板") : studioText("展开面板"))
            }
            if output.environment != nil && !stale {
                NativeMenuButton(makeMenu: makeScopeMenu, accessibilityLabel: studioText("切换环境，\(output.scope)"), help: output.scope) {
                    scopeLabel
                }
            } else {
                scopeLabel.textSelection(.enabled)
            }
        }
    }

    private var scopeLabel: some View {
        Text(output.scope)
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(palette.reference)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(output.scope)
    }

    private func makeScopeMenu() -> NSMenu {
        let menu = NSMenu()
        let contexts = NSMenu()
        for context in model.contexts {
            contexts.addItem(NativeMenuActionItem(context.name, checked: context == model.activeContext) {
                model.selectContext(context)
            })
        }
        menu.addItem(withTitle: "Context", action: nil, keyEquivalent: "").submenu = contexts

        if output.query?.clusterScoped != true {
            let namespaces = model.makeMenuBarNamespaceMenu()
            namespaces.addItem(.separator())
            namespaces.addItem(NativeMenuActionItem(studioText("从集群读取 Namespaces"), enabled: !model.loadingNamespaces) {
                Task { await model.refreshNamespaces() }
            })
            if let issue = model.namespaceIssue {
                namespaces.addItem(NSMenuItem(title: issue, action: nil, keyEquivalent: ""))
            }
            menu.addItem(withTitle: "Namespace", action: nil, keyEquivalent: "").submenu = namespaces
        }

        if let context = model.activeContext, let authentication = model.activeAWSAuthentication {
            let profiles = NSMenu()
            profiles.autoenablesItems = false
            if let pinned = authentication.pinnedProfile {
                let item = NSMenuItem(title: pinned, action: nil, keyEquivalent: "")
                item.isEnabled = false
                item.image = NSImage(systemSymbolName: "lock", accessibilityDescription: nil)
                profiles.addItem(item)
            } else {
                for option in authentication.profileOptions(discovered: model.profiles) {
                    profiles.addItem(NativeMenuActionItem(option.title, checked: authentication.selection == option.id) {
                        model.selectAWSProfile(option.id, for: context)
                    })
                }
            }
            profiles.addItem(.separator())
            profiles.addItem(NativeMenuActionItem(studioText("刷新 AWS Profile"), enabled: !model.loadingAWSProfiles) {
                Task { await model.refreshAWSProfiles() }
            })
            menu.addItem(withTitle: "AWS Profile", action: nil, keyEquivalent: "").submenu = profiles
        }
        return menu
    }

    private var statusLabel: String {
        let status: String
        if output.result?.timedOut == true { status = studioText("超时") }
        else if output.result?.succeeded == true { status = studioText("完成") }
        else if let code = output.result?.status { status = studioText("退出码 \(code)") }
        else { status = studioText("启动失败") }
        guard let elapsed = output.elapsed else { return status }
        return status + " · " + elapsed.formatted(.number.precision(.fractionLength(1))) + "s"
    }

    @ViewBuilder private var resultBody: some View {
        if let result = output.result, result.truncated || !result.succeeded {
            DesktopLocalGuide(label: studioText("查看诊断信息"), lines: [
                result.timedOut ? studioText("命令超时。先核对本机工具、连接和查询范围。") :
                    studioText("退出码") + " · " + (result.exitCode.map(String.init) ?? "—"),
                result.truncated ? studioText("输出已截断，无法根据可见内容判断全部结果。")
                    : studioText("先区分工具启动、认证连接和集群响应。完整命令与输出留在本机。")
            ])
        } else if output.error != nil {
            DesktopLocalGuide(label: studioText("查看诊断信息"), lines: [
                studioText("未得到完整结果。先核对工具是否可用，再检查连接和查询权限。")
            ])
        }
        if let result = output.result, !result.succeeded {
            let usesAWS = output.query == .identity || output.environment.map { model.awsAuthentication(for: $0.context) != nil } == true
            Label(usesAWS ? AWSIntegration.diagnosis(result) : commandDiagnosis(result), systemImage: "exclamationmark.triangle")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.warning)
        }
        if let error = output.error {
            Text(error).font(.system(size: 11)).foregroundStyle(palette.warning).textSelection(.enabled)
        }

        if let rendered = output.presentation {
            if showingRaw {
                if let result = output.result { RawCommandOutput(result: result, copy: model.copy) }
            } else {
                switch rendered {
                case .rows(let rows): table(rows)
                case .fields(let fields):
                    ScrollView { CommandFieldsView(fields: fields) }
                        .frame(maxHeight: .infinity, alignment: .top)
                case .text:
                    if let result = output.result {
                        RawCommandOutput(result: result, copy: model.copy)
                    }
                }
            }
        } else if !output.finished {
            Text(studioText("正在执行…")).font(.system(size: 11)).foregroundStyle(palette.muted)
            Spacer(minLength: 0)
        }

        HStack {
            Button {
                showingCommand.toggle()
            } label: {
                Label(studioText("命令详情"), systemImage: showingCommand ? "chevron.down" : "chevron.right")
            }
            .buttonStyle(.plain)
            Spacer()
            if let rendered = output.presentation, output.finished {
                switch rendered {
                case .text: EmptyView()
                default:
                    Button(showingRaw ? studioText("渲染结果") : studioText("原始输出")) { showingRaw.toggle() }.buttonStyle(.link)
                    if output.result?.stderr.isEmpty == false, !showingRaw {
                        Image(systemName: "exclamationmark.circle").help(studioText("原始输出中有诊断信息"))
                            .accessibilityLabel(studioText("原始输出中有诊断信息"))
                    }
                }
            }
        }
        .font(.system(size: 11)).foregroundStyle(palette.muted)
        if showingCommand {
            HStack(alignment: .top, spacing: 5) {
                CodeBox(text: output.command.preview, panel: palette.well).frame(height: 43)
                Button { model.copy(output.command.preview) } label: { Image(systemName: "doc.on.doc") }
                    .help(studioText("复制命令")).accessibilityLabel(studioText("复制命令"))
            }
        }
    }

    private func table(_ rows: [CommandRow]) -> some View {
        let visible = displayedRows(rows)
        let pod = visible.first { $0.id == selected }?.pod
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Button { searchFocused = true } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.plain).keyboardShortcut("f").accessibilityLabel(studioText("查找资源"))
                TextField(isEventList ? studioText("搜索事件") : studioText("搜索名称或 Label"), text: $search)
                    .textFieldStyle(.roundedBorder)
                    .focused($searchFocused)
                if hasWarnings {
                    Toggle(isEventList ? studioText("仅 Warning") : studioText("仅异常"), isOn: $warningsOnly).toggleStyle(.button)
                }
                Picker(studioText("排序"), selection: $sort) {
                    Text(isEventList ? studioText("最新优先") : studioText("异常优先")).tag(Sort.defaultOrder)
                    Text(StudioTranslations.lookup(Sort.name.rawValue)).tag(Sort.name)
                    if output.query == .pods { Text(StudioTranslations.lookup(Sort.restarts.rawValue)).tag(Sort.restarts) }
                }
                .labelsHidden().frame(maxWidth: 108)
            }
            HStack {
                Text(studioText("\(visible.count) / \(rows.count) 项"))
                Spacer()
                if !output.finished { Text(studioText("正在刷新…")) }
            }
            .font(.system(size: 10)).foregroundStyle(palette.muted)
            if visible.isEmpty {
                Text(rows.isEmpty ? studioText("当前范围内没有资源") : studioText("没有符合筛选条件的结果"))
                    .font(.system(size: 12)).foregroundStyle(palette.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(visible) { row in
                            Button {
                                selected = row.id
                                listFocused = true
                            } label: {
                                ResultRowView(row: row, selected: selected == row.id)
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected == row.id ? .isSelected : [])
                            .simultaneousGesture(TapGesture(count: 2).onEnded {
                                if let pod = row.pod { inspect(pod, at: .details) }
                            })
                            .id(row.id)
                        }
                    }
                    .scrollTargetLayout()
                    .padding(3)
                }
                .scrollPosition(id: $scrollPosition, anchor: .top)
                .background(palette.well, in: RoundedRectangle(cornerRadius: 8))
                .focusable()
                .focused($listFocused)
                .onKeyPress(.upArrow) { move(-1, in: visible); return .handled }
                .onKeyPress(.downArrow) { move(1, in: visible); return .handled }
                .onKeyPress(.return) {
                    if let pod { inspect(pod, at: .details); return .handled }
                    return .ignored
                }
            }
            if output.query == .pods, let pod {
                HStack(spacing: 6) {
                    Button(studioText("详情")) { inspect(pod, at: .details) }
                    Button(studioText("事件")) { inspect(pod, at: .events) }
                    Button(studioText("日志")) { inspect(pod, at: .logs) }
                    Button("YAML") { inspect(pod, at: .yaml) }
                    Spacer()
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }

    private func displayedRows(_ rows: [CommandRow]) -> [CommandRow] {
        rows.filter { (!warningsOnly || $0.warning) && $0.matches(search.trimmed) }.sorted { a, b in
            if sort == .restarts, let left = a.pod?.restartCount, let right = b.pod?.restartCount, left != right {
                return left > right
            }
            if sort == .defaultOrder {
                if isEventList, a.time != b.time { return (a.time ?? .distantPast) > (b.time ?? .distantPast) }
                if !isEventList, a.warning != b.warning { return a.warning }
            }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    private func move(_ step: Int, in rows: [CommandRow]) {
        guard let first = rows.first else { return }
        let current = rows.firstIndex { $0.id == selected }
        let row = current.map { rows[min(rows.count - 1, max(0, $0 + step))] } ?? first
        selected = row.id
        scrollPosition = row.id
    }

    private func inspect(_ pod: PodResult, at tab: PodInspectionView.Tab) {
        guard !stale, output.environment != nil else { return }
        inspection = Inspection(pod: pod, initialTab: tab)
    }
}

struct ResultRowView: View {
    let row: CommandRow
    var selected = false

    @Environment(\.colorScheme) private var scheme
    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(row.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    .truncationMode(.middle).help(row.name)
                Spacer(minLength: 2)
                if !row.status.isEmpty {
                    StudioStatusLabel(row.presentationStatus)
                        .font(.system(size: 10, weight: .medium))
                        .lineLimit(1)
                        .layoutPriority(1)
                }
            }
            if !row.detail.isEmpty {
                Text(row.detail).font(.system(size: 10)).foregroundStyle(palette.muted)
                    .lineLimit(row.time == nil ? 2 : 5)
                    .help(row.detail)
            }
            if let time = row.time {
                Text(time.formatted(.dateTime.month().day().hour().minute().second()))
                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(palette.muted)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? palette.surface : .clear, in: RoundedRectangle(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? palette.muted : .clear).allowsHitTesting(false) }
        .contentShape(Rectangle())
    }
}

struct CommandFieldsView: View {
    let fields: [CommandField]

    @Environment(\.colorScheme) private var scheme
    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    var body: some View {
        PanelCard {
            ForEach(fields) { field in
                if field.id != fields.first?.id { Divider().overlay(palette.border) }
                VStack(alignment: .leading, spacing: 3) {
                    Text(field.name).font(.system(size: 10, weight: .medium)).foregroundStyle(palette.muted)
                    Text(field.value).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

struct RawCommandOutput: View {
    let result: CommandResult
    let copy: (String) -> Void

    @Environment(\.colorScheme) private var scheme
    @FocusState private var searchFocused: Bool
    @State private var search = ""
    @State private var errors = false
    @State private var wrap = false
    @State private var nextMatch = 0

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }
    private var text: String { String(decoding: errors || result.stdout.isEmpty ? result.stderr : result.stdout, as: UTF8.self) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if !result.stdout.isEmpty && !result.stderr.isEmpty {
                    Picker(studioText("输出"), selection: $errors) {
                        Text(studioText("标准输出")).tag(false)
                        Text(studioText("诊断信息")).tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                } else {
                    Text(result.stderr.isEmpty ? studioText("标准输出") : studioText("诊断信息")).font(.system(size: 10)).foregroundStyle(palette.muted)
                }
                Button { searchFocused = true } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.plain).keyboardShortcut("f").accessibilityLabel(studioText("查找输出"))
                TextField(studioText("查找"), text: $search).textFieldStyle(.roundedBorder).focused($searchFocused)
                    .onSubmit { nextMatch += 1 }
                    .help(studioText("按回车跳到下一处"))
                Toggle(isOn: $wrap) { Image(systemName: "text.word.spacing") }
                    .toggleStyle(.button).help(studioText("自动换行")).accessibilityLabel(studioText("自动换行"))
                Button { copy(text) } label: { Image(systemName: "doc.on.doc") }
                    .disabled(text.isEmpty).help(studioText("复制输出")).accessibilityLabel(studioText("复制输出"))
            }
            if result.truncated {
                Label(studioText("输出已截断，显示已读取的内容"), systemImage: "info.circle")
                    .font(.system(size: 10)).foregroundStyle(palette.warning)
            }
            ConsoleTextView(text: text.isEmpty ? studioText("没有输出") : text, search: search, wraps: wrap, nextMatch: nextMatch)
                .background(palette.well, in: RoundedRectangle(cornerRadius: 8))
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }
}
