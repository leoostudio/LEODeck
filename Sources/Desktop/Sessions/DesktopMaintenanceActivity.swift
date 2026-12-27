import AppKit
import SwiftUI

private enum MaintenanceActivityColumns {
    static let status: CGFloat = 96
    static let time: CGFloat = 85
    static let disclosure: CGFloat = 16
    static let spacing: CGFloat = 12
}

struct MaintenanceActivity: View {
    @Environment(\.desktopGuidanceEnabled) private var guidance
    private enum Filter: Hashable { case all, failed }

    @ObservedObject var maintenance: MaintenanceSessions
    let findRequest: Int
    let requestedDetail: DesktopActivityDetailRequest?
    let searchFocusChanged: (Bool) -> Void
    @Environment(\.colorScheme) private var scheme
    @FocusState private var searchFocused: Bool
    @State private var query = ""
    @State private var filter = Filter.all
    @State private var expandedRecordID: MaintenanceRecord.ID?
    @State private var scrollPosition = ScrollPosition(idType: MaintenanceRecord.ID.self)
    @State private var copyFeedback: String?

    private var palette: WorkbenchPalette { .init(scheme: scheme) }

    var body: some View {
        let filtered = maintenance.records
            .filter { (filter == .all || $0.failed) && $0.matches(query) }
            .sorted { $0.date > $1.date }
        GeometryReader { geometry in
            let wide = geometry.size.width >= 485
            VStack(spacing: 0) {
                toolbar(stacked: geometry.size.width < 355)
                Divider()
                if wide { tableHeader }
                if filtered.isEmpty {
                    ContentUnavailableView(studioText("暂无匹配记录"), systemImage: "clock.arrow.circlepath")
                        .frame(maxHeight: .infinity)
                } else {
                    list(filtered, wide: wide)
                }
                Divider()
                footer(count: filtered.count, failed: filtered.count(where: \.failed),
                       latest: filtered.first { $0.failed || $0.outcome == .attention || $0.outcome == .stopped }?.id)
            }
        }
        .onChange(of: findRequest) { searchFocused = true }
        .onChange(of: requestedDetail, initial: true) { _, request in
            if let request { reveal(request.recordID) }
        }
        .onChange(of: searchFocused) { searchFocusChanged(searchFocused) }
        .onChange(of: query) { copyFeedback = nil }
        .onChange(of: filter) { copyFeedback = nil }
        .onDisappear { searchFocusChanged(false) }
    }

    private func toolbar(stacked: Bool) -> some View {
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 6)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(palette.muted)
                    .accessibilityHidden(true)
                TextField(studioText("搜索操作、Context、资源或结果"), text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .accessibilityIdentifier("desktopMaintenanceSearch")
            }
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(palette.well, in: RoundedRectangle(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5).strokeBorder(searchFocused ? palette.reference : palette.border)
                    .allowsHitTesting(false)
            }
            Picker(studioText("结果"), selection: $filter) {
                Text(studioText("全部")).tag(Filter.all)
                Text(studioText("仅失败")).tag(Filter.failed)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .accessibilityIdentifier("desktopActivityFilter")
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    private var tableHeader: some View {
        HStack(spacing: MaintenanceActivityColumns.spacing) {
            Text(studioText("操作与目标")).frame(maxWidth: .infinity, alignment: .leading)
            Text(studioText("结果")).frame(width: MaintenanceActivityColumns.status, alignment: .leading)
            Text(studioText("时间")).frame(width: MaintenanceActivityColumns.time, alignment: .leading)
            Color.clear.frame(width: MaintenanceActivityColumns.disclosure, height: 1)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(palette.muted)
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(palette.surface)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityHidden(true)
    }

    private func list(_ records: [MaintenanceRecord], wide: Bool) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(records) { item in
                    MaintenanceActivityRow(item: item, wide: wide, expanded: expandedRecordID == item.id,
                                           toggleDetails: { toggle(item.id) }, copyDetails: { copyDetails(item) })
                        .id(item.id)
                }
            }
            .scrollTargetLayout()
        }
        .scrollPosition($scrollPosition)
        .accessibilityIdentifier("desktopActivityList")
    }

    private func footer(count: Int, failed: Int, latest: MaintenanceRecord.ID?) -> some View {
        HStack(spacing: 8) {
            Text(studioText("显示 \(count) 条 · \(failed) 失败"))
                .foregroundStyle(palette.muted)
                .monospacedDigit()
                .accessibilityIdentifier("desktopActivityCounts")
            Spacer(minLength: 0)
            if guidance, let latest {
                DesktopLocalGuide(label: studioText("核对实际状态"), lines: [
                    studioText("超时或停止后写入仍可能生效。先检查目标、操作时间和最新资源状态。"),
                    studioText("按目标核对成功和未确定项，避免重复执行。")
                ], actionTitle: studioText("展开最近异常"), action: { reveal(latest) })
            }
            if let copyFeedback {
                Text(copyFeedback).foregroundStyle(palette.ink)
            }
        }
        .font(.caption)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(palette.surface)
    }

    private func reveal(_ id: MaintenanceRecord.ID) {
        guard let item = maintenance.records.first(where: { $0.id == id }) else { return }
        if filter == .failed, !item.failed { filter = .all }
        if !item.matches(query) { query = "" }
        searchFocused = false
        copyFeedback = nil
        expandedRecordID = id
        scrollPosition.scrollTo(id: id, anchor: .center)
    }

    private func toggle(_ id: MaintenanceRecord.ID) {
        copyFeedback = nil
        if expandedRecordID == id {
            expandedRecordID = nil
        } else {
            expandedRecordID = id
            scrollPosition.scrollTo(id: id, anchor: .center)
        }
    }

    private func copyDetails(_ item: MaintenanceRecord) {
        let timestamp = item.date.formatted(date: .abbreviated, time: .standard)
        let summary = [timestamp, item.action, item.outcome.title].joined(separator: " · ")
        let content = [summary, item.scope, item.resource, item.detail].filter { !$0.isEmpty }.joined(separator: "\n")
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        copyFeedback = pasteboard.setString(content, forType: .string) ? studioText("已复制详情") : studioText("无法复制详情")
    }
}

private struct MaintenanceActivityRow: View {
    let item: MaintenanceRecord
    let wide: Bool
    let expanded: Bool
    let toggleDetails: () -> Void
    let copyDetails: () -> Void
    @Environment(\.colorScheme) private var scheme

    private var palette: WorkbenchPalette { .init(scheme: scheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggleDetails) {
                VStack(alignment: .leading, spacing: 4) {
                    rowContent
                    if let reason = item.failureReason {
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(palette.critical)
                            .lineLimit(expanded ? nil : 1)
                            .accessibilityIdentifier("desktopActivityFailureReason")
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(expanded ? palette.reference.opacity(0.12) : .clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(expanded ? studioText("收起操作详情") : studioText("查看详情"))
            .accessibilityIdentifier("desktopActivityStatus")
            if expanded { details }
            Divider()
        }
    }

    @ViewBuilder private var rowContent: some View {
        if wide {
            HStack(spacing: MaintenanceActivityColumns.spacing) {
                identity.frame(maxWidth: .infinity, alignment: .leading)
                statusLabel.frame(width: MaintenanceActivityColumns.status, alignment: .leading)
                timeLabel.frame(width: MaintenanceActivityColumns.time, alignment: .leading)
                disclosure
            }
        } else {
            HStack(spacing: 8) {
                identity.frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .trailing, spacing: 2) {
                    statusLabel
                    timeLabel
                }
                disclosure
            }
        }
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 2) {
            let layout = wide ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            layout {
                Text(item.action)
                    .font(.callout.weight(.semibold))
                    .fixedSize(horizontal: wide, vertical: false)
                Text(item.resource)
                    .font(.caption.monospaced())
                    .truncationMode(.middle)
            }
            .foregroundStyle(palette.ink)
            Text(item.scope).font(.caption).foregroundStyle(palette.muted)
        }
        .lineLimit(1)
        .help(item.target)
    }

    private var statusLabel: some View {
        let (symbol, tint): (String, Color) = switch item.outcome {
        case .submitted: ("paperplane", palette.reference)
        case .succeeded: ("checkmark.circle", palette.positive)
        case .inProgress: ("circle.dotted", palette.reference)
        case .stopped: ("stop.circle", palette.muted)
        case .skipped: ("forward.end", palette.muted)
        case .attention: ("exclamationmark.triangle", palette.warning)
        case .failed: ("exclamationmark.octagon", palette.critical)
        }
        return Label(item.outcome.title, systemImage: symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(tint)
            .fixedSize()
    }

    private var timeLabel: some View {
        let format = Date.FormatStyle().hour().minute().second()
        return Text(item.date, format: format)
            .font(.caption.monospacedDigit())
            .foregroundStyle(palette.muted)
            .help(item.date.formatted(date: .abbreviated, time: .standard))
    }

    private var disclosure: some View {
        Image(systemName: expanded ? "chevron.up" : "chevron.down")
            .font(.caption)
            .foregroundStyle(palette.muted)
            .frame(width: MaintenanceActivityColumns.disclosure)
            .accessibilityHidden(true)
    }

    private var details: some View {
        let detail = item.detail.trimmed
        let body = item.failureReason.map { String(detail.dropFirst($0.count)).trimmed } ?? detail
        return VStack(alignment: .leading, spacing: 6) {
            if !body.isEmpty {
                Text(body)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if item.failed {
                Button(action: copyDetails) {
                    Label(studioText("复制详情"), systemImage: "doc.on.doc")
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("desktopActivityCopyDetail")
            }
        }
        .font(.caption)
        .foregroundStyle(palette.ink)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(palette.surface)
        .accessibilityIdentifier("desktopActivityDetail")
    }
}
