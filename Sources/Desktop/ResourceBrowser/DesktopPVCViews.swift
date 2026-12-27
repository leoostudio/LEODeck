import SwiftUI

struct DesktopPVCOverviewStrip: View {
    let overview: DesktopPVCOverview
    let active: DesktopPVCFilter?
    let toggle: (DesktopPVCFilter) -> Void
    @Environment(\.colorScheme) private var scheme

    private var palette: WorkbenchPalette { .init(scheme: scheme) }

    var body: some View {
        HStack(spacing: 8) {
            metric(studioText("已分配容量"), DesktopPVCStorage.format(overview.allocated),
                   studioText("\(overview.bound.formatted()) 个已绑定卷"))
            button(.attention, studioText("需要关注"), overview.needsAttention.formatted(), studioText("容量告警或卷异常"),
                   color: overview.needsAttention > 0 ? palette.critical : nil)
            button(.missingMetrics, studioText("用量覆盖"), "\(overview.covered.formatted()) / \(overview.bound.formatted())",
                   studioText("有指标 / 已绑定"))
        }
        .accessibilityIdentifier("desktopPVCOverview")
    }

    private func button(_ filter: DesktopPVCFilter, _ title: String, _ value: String, _ caption: String,
                        color: Color? = nil) -> some View {
        Button { toggle(filter) } label: { metric(title, value, caption, color: color, filter: filter) }
            .buttonStyle(.plain)
            .accessibilityAddTraits(active == filter ? .isSelected : [])
            .accessibilityHint(filter.title)
    }

    private func metric(_ title: String, _ value: String, _ caption: String, color: Color? = nil,
                        filter: DesktopPVCFilter? = nil) -> some View {
        let selected = filter != nil && active == filter
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 3) {
                Text(title).lineLimit(1)
                if filter != nil {
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.up.right").font(.system(size: 8)).accessibilityHidden(true)
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.weight(.semibold).monospacedDigit())
                .foregroundStyle(color ?? palette.ink).lineLimit(1).minimumScaleFactor(0.7)
            Text(caption).font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? palette.reference.opacity(0.12) : palette.surface, in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? palette.reference : palette.border))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct DesktopPVCUsageView: View {
    let entry: DesktopPVCEntry
    var expanded = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let metric = entry.metric {
            let palette = WorkbenchPalette(scheme: scheme)
            let color = metric.severity == .healthy ? palette.reference : palette.color(for: metric.severity)
            let used = DesktopPVCStorage.format(Double(metric.used))
            let capacity = DesktopPVCStorage.format(Double(metric.capacity))
            let available = DesktopPVCStorage.format(Double(metric.available))
            let value = expanded ? studioText("已用 \(used) / \(capacity)") : studioText("余 \(available)")
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(metric.percent).font((expanded ? Font.title3 : .caption).weight(.semibold))
                        .foregroundStyle(metric.severity == .healthy ? palette.ink : color)
                    Spacer(minLength: 0)
                    Text(value).font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.82)
                }
                .monospacedDigit()
                GeometryReader { geometry in
                    Capsule().fill(palette.border)
                        .overlay(alignment: .leading) { Capsule().fill(color).frame(width: geometry.size.width * metric.fraction) }
                }
                .frame(height: expanded ? 6 : 4)
                .accessibilityHidden(true)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(studioText("卷使用率"))
            .accessibilityValue(metric.percent + " · " + value)
            .help(studioText("已用 \(used) / \(capacity)") + " · " + studioText("余 \(available)"))
        } else {
            let details = entry.metricIssues.map(\.title).joined(separator: "\n")
            VStack(alignment: .leading, spacing: 3) {
                Text(studioText("暂无指标")).font(.caption).accessibilityIdentifier("desktopPVCNoMetrics")
                if expanded && !details.isEmpty {
                    Text(details).font(.caption2).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("desktopPVCMetricIssues")
                }
            }
            .foregroundStyle(.secondary)
            .help(details)
        }
    }
}

struct DesktopPVCInspectorOverview: View {
    let entry: DesktopPVCEntry
    let reclaimPolicy: String?
    let openPod: (DesktopResourceReference) -> Void
    @Environment(\.colorScheme) private var scheme

    private var palette: WorkbenchPalette { .init(scheme: scheme) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let binding = entry.bindingDetail, entry.needsAttention || entry.row.status != "Bound" {
                    let critical = entry.row.status == "Lost" || entry.row.pvc?.unhealthy == true || entry.row.pvc?.resize == .failed
                    notice(binding, color: critical ? palette.critical : palette.warning)
                }
                if let metric = entry.metric, metric.severity != .healthy {
                    let threshold = metric.severity == .failure ? "90%" : "80%"
                    let title = metric.severity == .failure ? studioText("容量告警") : studioText("容量提醒")
                    notice(title + " · " + studioText("使用率 ≥\(threshold)"), color: palette.color(for: metric.severity))
                }
                capacityCard
                bindingCard
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("desktopPVCInspectorOverview")
    }

    private var capacityCard: some View {
        card(studioText("容量与用量")) {
            DesktopPVCUsageView(entry: entry, expanded: true)
            fact(studioText("申请容量"), DesktopPVCStorage.format(entry.row.pvc?.requested))
            fact(studioText("已分配容量"), DesktopPVCStorage.format(entry.row.pvc?.allocated))
            fact(studioText("可用空间"), DesktopPVCStorage.format(entry.metric.map { Double($0.available) }))
            if let metric = entry.metric {
                Text(studioText("Kubelet 卷指标") + " · " + metric.sampledAt.formatted(date: .omitted, time: .standard))
                    .font(.caption2).foregroundStyle(.secondary).help(metric.sampledAt.formatted())
                DesktopLocalGuide(label: studioText("查看用量来源"), lines: [
                    "Kubelet · " + metric.sampledAt.formatted() + " · " + metric.percent,
                    studioText("先核对卷指标容量、申请量和剩余空间。单次采样无法预测耗尽时间或判断是否支持扩容。")
                ])
            }
        }
    }

    private var bindingCard: some View {
        card(studioText("绑定与挂载")) {
            fact(studioText("绑定 PV"), entry.row.pvc?.volumeName ?? "—", monospaced: true)
            fact(studioText("访问模式"), entry.row.pvc?.accessTitle ?? "—")
            fact(studioText("回收策略"), reclaimPolicy ?? "—")
            Divider()
            if let consumers = entry.inventory?.consumers {
                if consumers.isEmpty {
                    Text(studioText("当前没有 Pod 引用此 PVC")).font(.caption).foregroundStyle(.secondary)
                }
                ForEach(consumers.sorted { $0.pod.name < $1.pod.name }, id: \.pod) { consumer in
                    VStack(alignment: .leading, spacing: 3) {
                        Button(consumer.pod.name) { openPod(consumer.pod) }
                            .buttonStyle(.link).lineLimit(1).truncationMode(.middle).help(consumer.pod.name)
                        ForEach(consumer.paths, id: \.self) { path in
                            Text(path).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text(studioText("暂无 Pod 引用信息")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func card<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.callout.weight(.semibold)).accessibilityAddTraits(.isHeader)
            content()
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border))
    }

    private func notice(_ title: String, color: Color) -> some View {
        Label(title, systemImage: "exclamationmark.circle")
            .font(.caption.weight(.semibold)).foregroundStyle(color)
            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.1), in: .rect(cornerRadius: 6))
    }

    private func fact(_ title: String, _ value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).foregroundStyle(.secondary).fixedSize()
            Spacer(minLength: 0)
            Text(value).fontDesign(monospaced ? .monospaced : .default).monospacedDigit()
                .lineLimit(1).truncationMode(.middle).help(value).textSelection(.enabled)
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }
}
