import AppKit
import SwiftUI

struct DesktopBatchTimeZonePicker: View {
    @ObservedObject var workbench: WorkbenchModel
    let connection: DesktopConnection
    @State private var open = false
    @State private var search = ""
    @State private var saveFailed = false
    @FocusState private var searching: Bool

    private static let zones = TimeZone.knownTimeZoneIdentifiers.filter { $0 != "UTC" && $0 != "Etc/UTC" }.sorted()
    private var selected: String? { workbench.batchDisplayTimeZoneID(for: connection) }
    private var label: String { selected ?? studioText("本机时区") }

    var body: some View {
        Button {
            search = ""
            saveFailed = false
            open = true
        } label: {
            Label(studioText("显示时区") + " · " + label, systemImage: "globe")
                .lineLimit(1).truncationMode(.middle)
        }
        .buttonStyle(InspectorActionStyle())
        .help(studioText("显示时区") + " · " + label)
        .accessibilityIdentifier("desktopBatchDisplayTimeZone")
        .popover(isPresented: $open) {
            VStack(alignment: .leading, spacing: 8) {
                TextField(studioText("搜索时区"), text: $search)
                    .textFieldStyle(.roundedBorder)
                    .focused($searching)
                    .accessibilityIdentifier("desktopBatchSearchTimeZone")
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if search.trimmed.isEmpty {
                            choice(studioText("本机时区"), identifier: nil)
                            choice("UTC", identifier: "UTC")
                            Divider()
                        } else if "UTC".localizedCaseInsensitiveContains(search.trimmed) {
                            choice("UTC", identifier: "UTC")
                        }
                        ForEach(Self.zones.filter { search.trimmed.isEmpty || $0.localizedCaseInsensitiveContains(search.trimmed) },
                                id: \.self) { identifier in
                            choice(identifier, identifier: identifier)
                        }
                    }
                }
                if saveFailed { Text(studioText("无法保存显示时区。")).foregroundStyle(.secondary) }
            }
            .padding(12)
            .frame(width: 290, height: 300, alignment: .topLeading)
            .onAppear { searching = true }
        }
    }

    private func choice(_ title: String, identifier: String?) -> some View {
        Button {
            if workbench.saveBatchDisplayTimeZone(identifier, for: connection) { open = false }
            else { saveFailed = true }
        } label: {
            HStack {
                Text(title)
                Spacer()
                if selected == identifier { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
            .padding(.horizontal, 5).padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected == identifier ? .isSelected : [])
    }
}

struct DesktopCronScheduleSwitch: View {
    @ObservedObject var workspace: DesktopWorkspace
    let row: DesktopResourceRow
    let connection: DesktopConnection
    var compact = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let blocked = workspace.cronScheduleChangeBlock(for: row, in: connection)
        let unverified = workspace.unverifiedCronSchedules.contains(row.reference)
        let status = studioText(unverified ? "待核实" : row.cronSuspended ? "已暂停" : "已启用")
        HStack(spacing: 4) {
            Toggle(isOn: Binding(get: { !row.cronSuspended }, set: {
                workspace.presentCronScheduleChange(row, enabled: $0, in: connection)
            })) {
                Text(row.name + " · " + studioText("自动调度"))
            }
            .toggleStyle(.switch)
            .labelsHidden()
            .controlSize(compact ? .mini : .small)
            .tint(palette.configuration)
            .disabled(blocked != nil)
            .accessibilityHint(blocked ?? studioText("打开暂停或恢复调度确认"))
            .accessibilityIdentifier(compact ? "desktopCronScheduleSwitch-" + row.id : "desktopCronInspectorScheduleSwitch")
            Text(status).font(.caption)
                .foregroundStyle(row.cronSuspended || unverified ? palette.warning : palette.configuration)
                .fixedSize()
        }
        .help(blocked ?? studioText("自动调度") + " · " + status)
    }
}

struct DesktopCronNextTime: View {
    let timing: DesktopCronJobTiming
    let time: DesktopBatchDisplayTime
    let compact: Bool
    var unverified = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let interval = timing.refreshInterval
        let tick = Date(timeIntervalSince1970: floor(Date.now.timeIntervalSince1970 / interval) * interval)
        TimelineView(.periodic(from: tick, by: interval)) { context in
            let prediction = timing.prediction(after: context.date)
            let title = studioText(compact ? "下次" : "下次预计调度")
            let date = unverified ? nil : prediction.date
            let text = date.map { compact ? time.compact($0) : time.full($0) }
                ?? (unverified ? studioText("调度状态待确认") : prediction.unavailableTitle)
            let palette = WorkbenchPalette(scheme: scheme)
            DesktopCronTimeValue(title: title, text: text, detail: !compact ? timing.timeZoneName : nil,
                                 fullTime: date.map(time.full), color: palette.configuration, compact: compact)
                .accessibilityIdentifier(compact ? "desktopCronListNextSchedule" : "desktopCronJobNextSchedule")
        }
    }
}

struct DesktopCronRecentTime: View {
    let latest: DesktopResourceRelations.CronJobRunHistory.Latest?
    let time: DesktopBatchDisplayTime
    let compact: Bool
    let issue: String?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        switch latest {
        case .job(let row):
            let started = row.jobRun?.started
            let date = started ?? DesktopCronJobTiming.timestamp(row.created)
            let title = if started == nil && date != nil { studioText(compact ? "创建" : "最近 Job 创建于") }
                        else { studioText(compact ? "最近" : "最近执行") }
            DesktopCronTimeValue(title: title, text: formatted(date, fallback: studioText("启动时间未记录")),
                                 detail: !compact && started == nil && date != nil ? studioText("启动时间未记录") : nil,
                                 fullTime: date.map(time.full), color: row.batchStatus?.color(palette) ?? palette.muted,
                                 compact: compact, status: row.batchStatus)
        case .unavailable(let scheduled):
            DesktopCronTimeValue(title: studioText(scheduled == nil ? "最近执行" : compact ? "调度" : "最近调度"),
                                 text: formatted(scheduled, fallback: studioText("Job 记录不可用")),
                                 detail: scheduled != nil ? studioText("Job 记录不可用") : nil,
                                 fullTime: scheduled.map(time.full), color: palette.muted, compact: compact)
        case .empty:
            unavailable(studioText("暂无保留的执行记录"), palette: palette)
        case nil:
            unavailable(issue.map { _ in studioText("Job 记录不可用") } ?? studioText("正在读取…"), palette: palette)
        }
    }

    private func formatted(_ date: Date?, fallback: String) -> String {
        date.map { compact ? time.compact($0) : time.full($0) } ?? fallback
    }

    private func unavailable(_ text: String, palette: WorkbenchPalette) -> some View {
        DesktopCronTimeValue(title: studioText(compact ? "最近" : "最近执行"), text: text,
                             detail: !compact ? issue : nil, fullTime: nil, color: palette.muted, compact: compact)
            .help(issue ?? text)
    }
}

private struct DesktopCronTimeValue: View {
    let title: String
    let text: String
    let detail: String?
    let fullTime: String?
    let color: Color
    let compact: Bool
    var status: DesktopBatchStatus? = nil

    var body: some View {
        Group {
            if compact {
                HStack(spacing: 4) {
                    Text(title).foregroundStyle(.secondary).fixedSize()
                    Text(text).foregroundStyle(color).monospacedDigit().lineLimit(1).minimumScaleFactor(0.9)
                    if let status { Image(systemName: status.symbol).foregroundStyle(color) }
                    else if detail != nil { Image(systemName: "info.circle").foregroundStyle(color) }
                }
                .font(.caption2)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.caption.weight(.semibold)).foregroundStyle(color)
                    Text(text).font(.callout.weight(.semibold)).monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                    if let status { DesktopBatchStatusGlyph(status: status, showsTitle: true) }
                    if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(9)
                .background(color.opacity(0.10), in: .rect(cornerRadius: 8))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([title, fullTime ?? text, status?.title, detail].compactMap { $0 }.joined(separator: " · "))
        .help([fullTime ?? text, status?.title, detail].compactMap { $0 }.joined(separator: " · "))
    }
}
