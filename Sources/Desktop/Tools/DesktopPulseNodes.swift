import SwiftUI

private extension StudioStatus {
    var pulseSymbol: String {
        switch severity {
        case .healthy: "checkmark.circle.fill"
        case .failure: "xmark.octagon.fill"
        case .neutral: "questionmark.circle"
        case .attention: "exclamationmark.triangle.fill"
        }
    }
}

struct PulseNodeRack: View {
    let nodes: [PulseNode]
    let palette: WorkbenchPalette
    @Binding var page: Int
    let select: (PulseNode) -> Void
    @State private var hovered: DesktopResourceReference?

    private let pageSize = 6
    private let rowHeight: CGFloat = 23
    private let gutter: CGFloat = 18
    private let rail: CGFloat = 6

    var body: some View {
        let last = max(0, (nodes.count - 1) / pageSize)
        let index = min(page, last)
        VStack(spacing: 5) {
            VStack(spacing: 0) {
                // Slot numbers belong to the drawing. Node order follows the inventory.
                ForEach(0..<pageSize, id: \.self) { slot in
                    let offset = index * pageSize + slot
                    HStack(spacing: 0) {
                        Text(String(format: "%02d", pageSize - slot))
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(palette.muted.opacity(offset < nodes.count ? 1 : 0.5))
                            .frame(width: gutter, alignment: .leading)
                            .accessibilityHidden(true)
                        if offset < nodes.count {
                            server(nodes[offset]).id(nodes[offset].id)
                        } else {
                            RoundedRectangle(cornerRadius: 3).fill(palette.background)
                                .padding(.vertical, 1).padding(.horizontal, rail)
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(height: rowHeight)
                }
            }
            .padding(.vertical, 7)
            .background { chassis.padding(.leading, gutter).allowsHitTesting(false) }
            if last > 0 {
                HStack(spacing: 10) {
                    Button { page = index - 1 } label: { Image(systemName: "chevron.left") }
                        .disabled(index == 0).accessibilityLabel(studioText("上一页"))
                        #if DESKTOP_GUI_REGRESSION
                        .background(DesktopGUIRegression.probe(.pulseRackPrevious))
                        #endif
                    Text("\(index + 1) / \(last + 1)").monospacedDigit().foregroundStyle(palette.muted)
                    Button { page = index + 1 } label: { Image(systemName: "chevron.right") }
                        .disabled(index == last).accessibilityLabel(studioText("下一页"))
                        #if DESKTOP_GUI_REGRESSION
                        .background(DesktopGUIRegression.probe(.pulseRackNext))
                        #endif
                }
                .font(.caption).controlSize(.small).padding(.leading, gutter)
            }
        }
        .frame(minWidth: 166, maxWidth: 198)
        .onChange(of: last, initial: true) { _, limit in
            if page > limit { page = limit }
        }
        .onChange(of: page) { hovered = nil }
    }

    private func server(_ node: PulseNode) -> some View {
        let state = node.state
        let active = hovered == node.id
        let description = [node.row.name, node.roleTitle, state.title].joined(separator: " · ")
        return Button { select(node) } label: {
            HStack(spacing: 5) {
                Image(systemName: state.pulseSymbol)
                    .font(.system(size: 10)).foregroundStyle(palette.color(for: state.severity))
                    .frame(width: 11)
                Text(node.row.name).font(.caption.monospaced())
                    .foregroundStyle(active ? palette.reference : palette.ink)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                grille(control: node.control)
                    .frame(width: 26, height: 10)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 13)
            .frame(height: rowHeight - 2)
            .background {
                let panel = RoundedRectangle(cornerRadius: 3)
                panel.fill(palette.surface)
                panel.fill(active ? palette.reference.opacity(0.12) : .clear)
                panel.strokeBorder(active ? palette.reference : palette.border, lineWidth: 0.8)
                HStack {
                    handle
                    Spacer()
                    handle.scaleEffect(x: -1)
                }.padding(.horizontal, 3.5)
            }
            .frame(height: rowHeight)
            .padding(.horizontal, rail)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hovered = node.id }
            else if hovered == node.id { hovered = nil }
        }
        .help(description)
        .accessibilityLabel(description)
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.pulseRackSlot(node.row.name), message: description))
        #endif
    }

    private var chassis: some View {
        let outline = RoundedRectangle(cornerRadius: 6)
        return outline.fill(palette.well)
            .overlay { outline.strokeBorder(palette.muted.opacity(0.48), lineWidth: 0.8) }
            .overlay {
                VStack {
                    HStack { fastener; Spacer(); fastener }
                    Spacer()
                    HStack { fastener; Spacer(); fastener }
                }.padding(3)
            }
    }

    private var fastener: some View {
        Circle().fill(palette.muted.opacity(0.65)).frame(width: 2, height: 2)
    }

    private var handle: some View {
        Path { path in
            path.addLines([CGPoint(x: 0.5, y: 0.5), CGPoint(x: 3, y: 0.5),
                           CGPoint(x: 6, y: 3.5), CGPoint(x: 6, y: 10.5),
                           CGPoint(x: 3, y: 13.5), CGPoint(x: 0.5, y: 13.5)])
            path.closeSubpath()
        }
        .fill(palette.well)
        .stroke(palette.muted.opacity(0.72), style: StrokeStyle(lineWidth: 0.9, lineJoin: .round))
        .frame(width: 6.5, height: 14)
    }

    // Reserve a fixed area so the perforations never compete with a long hostname.
    private func grille(control: Bool) -> some View {
        Canvas { context, _ in
            var holes = Path()
            for column in 0..<(control ? 5 : 10) {
                for row in 0..<4 {
                    let x = CGFloat(column) * 2.5 + 0.5
                    let y = CGFloat(row) * 2.5 + 0.5
                    holes.addEllipse(in: CGRect(x: x, y: y, width: 1.5, height: 1.5))
                }
            }
            let tint = GraphicsContext.Shading.color(palette.muted.opacity(0.72))
            context.fill(holes, with: tint)
            if control {
                for y: CGFloat in [1, 6] {
                    context.stroke(Path(roundedRect: CGRect(x: 15, y: y, width: 10, height: 3), cornerRadius: 0.7),
                                   with: tint, lineWidth: 0.9)
                }
            }
        }
    }
}

struct PulseHealthStrip: View {
    let states: [PulseHistory.State?]
    let now: Date
    let palette: WorkbenchPalette
    @State private var expanded = false

    private func description(_ state: PulseHistory.State?) -> (String, Color) {
        switch state {
        case .ready: (studioText("就绪"), palette.positive)
        case .unavailable: (studioText("未就绪"), palette.critical)
        case .pressure: (studioText("节点压力或网络异常"), palette.warning)
        case .unknown: (studioText("未知"), palette.muted)
        case nil: (studioText("未采集"), palette.border)
        }
    }

    var body: some View {
        DesktopPulsePanel {
            Button { expanded.toggle() } label: {
                HStack(spacing: 9) {
                    Label(studioText("节点就绪"), systemImage: "waveform.path.ecg").font(.callout.weight(.medium))
                    HStack(spacing: 1.5) {
                        ForEach(states.indices, id: \.self) { i in
                            let state = states[i]
                            let label = description(state)
                            let time = now.addingTimeInterval(Double(i - 59) * 60)
                            RoundedRectangle(cornerRadius: 1.8)
                                .fill(label.1).frame(height: state == nil ? 4 : state == .ready ? 11 : 16)
                                .help(time.formatted(date: .omitted, time: .shortened) + " · " + label.0)
                        }
                    }.frame(height: 17)
                    Text(studioText("近 1 小时")).font(.caption).foregroundStyle(palette.muted)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            if expanded {
                Divider()
                DesktopPulseGrid(minimumColumnWidth: 122, columnOptions: [1, 2, 3, 5], spacing: 6) {
                    ForEach([PulseHistory.State.ready, .pressure, .unavailable, .unknown, nil], id: \.self) { state in
                        let label = description(state)
                        HStack(spacing: 5) {
                            Circle().fill(label.1).frame(width: 7, height: 7)
                            Text(label.0)
                            Text(states.count { $0 == state }.formatted()).monospacedDigit()
                        }.font(.caption)
                    }
                }
                Text(studioText("每格代表一分钟内的观测。空白表示未采集，不计为正常。"))
                    .font(.caption).foregroundStyle(palette.muted)
            }
        }
    }
}

struct PulseBar: View {
    let value: Double
    let color: Color
    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.17))
                Capsule().fill(color).frame(width: proxy.size.width * min(1, max(0, value)))
            }
        }.frame(height: 6).accessibilityHidden(true)
    }
}

private struct PulseTrend: View {
    let points: [Double?]
    let color: Color
    let fraction: Bool

    var body: some View {
        Canvas { context, size in
            let maximum = max(fraction ? 1 : 0.001, points.compactMap { $0 }.max() ?? 0)
            var line = Path()
            var previous = false
            for (index, sample) in points.enumerated() {
                guard let sample else { previous = false; continue }
                let x = 1.5 + CGFloat(index) / CGFloat(max(1, points.count - 1)) * max(0, size.width - 3)
                let y = 1.5 + (1 - sample / maximum) * (size.height - 3)
                let point = CGPoint(x: x, y: y)
                if previous { line.addLine(to: point) }
                else {
                    line.move(to: point)
                    context.fill(Path(ellipseIn: CGRect(x: x - 1.5, y: y - 1.5, width: 3, height: 3)), with: .color(color))
                }
                previous = true
            }
            context.stroke(line, with: .color(color), lineWidth: 1.6)
        }
        .frame(height: 20).background(color.opacity(0.055), in: .rect(cornerRadius: 3))
        .accessibilityHidden(true)
    }
}

enum PulseOrder: CaseIterable {
    case status, name, cpu, memory, zone
    var title: String {
        switch self {
        case .status: studioText("异常优先")
        case .name: studioText("名称")
        case .cpu: "CPU ↓"
        case .memory: studioText("内存") + " ↓"
        case .zone: studioText("可用区")
        }
    }

    func ordered(_ nodes: [PulseNode]) -> [PulseNode] {
        guard self != .status else { return nodes }
        return nodes.sorted { a, b in
            if self == .cpu && a.cpu != b.cpu { return (a.cpu ?? -1) > (b.cpu ?? -1) }
            if self == .memory && a.memory != b.memory { return (a.memory ?? -1) > (b.memory ?? -1) }
            if self == .zone && a.zone != b.zone { return (a.zone ?? "~") < (b.zone ?? "~") }
            return a.row.name.localizedStandardCompare(b.row.name) == .orderedAscending
        }
    }
}

struct PulseNodeTile: View {
    let node: PulseNode
    let palette: WorkbenchPalette
    let compact: Bool
    let selected: Bool
    let showsIO: Bool
    let showsZone: Bool
    let history: PulseHistory
    let now: Date
    let select: () -> Void
    @State private var hovering = false

    private func reading(_ value: Double?, percent: Bool = true) -> String {
        guard let value else { return "—" }
        return percent ? value.formatted(.percent.precision(.fractionLength(0))) : value.formatted(.number.precision(.fractionLength(0...1)))
    }
    private var podCount: String {
        guard let count = node.pods?.count, count > 0, let ready = node.ready else { return "—" }
        return "\(ready)/\(count)"
    }

    var body: some View {
        Button(action: select) {
            Group {
                if compact {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            identity.frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)
                            status.frame(width: 94, alignment: .leading)
                            compactMetrics
                        }
                        VStack(alignment: .leading, spacing: 7) {
                            HStack { identity; Spacer(); status }
                            HStack { compactMetrics }
                        }
                    }.padding(10)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 7) {
                            Image(systemName: "server.rack").foregroundStyle(palette.muted)
                            identity
                            Spacer(minLength: 4)
                            status
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(palette.muted)
                        }
                        metrics
                        Divider()
                        hostDetails
                    }.padding(13)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(selected ? Color.accentColor.opacity(0.13) : hovering ? palette.well : palette.surface,
                        in: .rect(cornerRadius: compact ? 6 : 10))
            .overlay {
                RoundedRectangle(cornerRadius: compact ? 6 : 10)
                    .strokeBorder(selected ? Color.accentColor : palette.border)
            }
        }.buttonStyle(.plain).onHover { hovering = $0 }
        .accessibilityIdentifier("pulseNode." + node.row.name)
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.pulseNode(node.row.name),
                    message: compact ? "list" : node.cpu == nil ? "unknown" : "sample"))
        #endif
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(node.row.name).font(.headline).lineLimit(1).truncationMode(.middle).help(node.row.name)
            let secondary = [node.row.nodeStatus?.internalIP, showsZone ? node.zone : nil].compactMap { $0 }.joined(separator: " · ")
            HStack(spacing: 5) {
                if !compact {
                    Text(node.roleTitle).fixedSize()
                    if !secondary.isEmpty { Text("·") }
                }
                if !secondary.isEmpty {
                    Text(secondary).monospaced().lineLimit(1).truncationMode(.middle).help(secondary)
                }
            }.font(.caption).foregroundStyle(palette.muted)
        }
    }

    private var hostDetails: some View {
        let image = node.row.nodeStatus?.osImage?.trimmed ?? ""
        let boot = node.host?.boot
        let dateStyle = Date.FormatStyle.dateTime.year().month(.twoDigits).day(.twoDigits)
            .hour().minute().locale(StudioLanguage.preference.locale)
        let unavailable = showsIO ? studioText("暂无有效样本") : studioText("未接入主机指标")
        return VStack(spacing: 4) {
            detail("OS Image", value: image.isEmpty ? "—" : image)
            detail(studioText("主机启动时间"), value: boot?.formatted(dateStyle) ?? "—",
                   help: boot?.formatted(dateStyle.second().timeZone()) ?? unavailable)
        }
        .font(.caption)
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.pulseThroughput(node.row.name),
                    message: node.host?.throughput.map { String($0) } ?? "—"))
        .background(DesktopGUIRegression.probe(.pulseHostDetails(node.row.name),
                    message: [node.roleTitle, image, boot?.ISO8601Format() ?? "—"].joined(separator: "|")))
        #endif
    }

    private func detail(_ title: String, value: String, help: String? = nil) -> some View {
        HStack(spacing: 10) {
            Text(title).foregroundStyle(palette.muted).fixedSize()
            Text(value).foregroundStyle(palette.ink.opacity(0.85)).monospacedDigit()
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .help(title + " · " + (help ?? value))
    }

    private var status: some View {
        let state = node.state
        return HStack(spacing: 4) {
            Image(systemName: state.pulseSymbol)
            Text(state.title).lineLimit(1).truncationMode(.tail)
        }.foregroundStyle(palette.color(for: state.severity)).font(.caption.weight(.medium)).help(state.title)
    }

    @ViewBuilder private var compactMetrics: some View {
        small("CPU", reading(node.cpu), palette.reference)
        small(studioText("内存"), reading(node.memory), palette.configuration)
        if showsIO { small("MiB/s", reading(node.host?.throughput, percent: false), palette.network) }
        if node.pods != nil { small("Pods", podCount, node.problems.isEmpty ? palette.ink : palette.warning) }
    }

    private func small(_ name: String, _ value: String, _ color: Color) -> some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text(name).font(.caption2).foregroundStyle(palette.muted)
            Text(value).font(.callout.monospacedDigit().weight(.medium)).foregroundStyle(color)
        }.frame(width: 51, alignment: .trailing)
    }

    private var metrics: some View {
        let series = history.series(node.id, now: now)
        return HStack(spacing: 12) {
            metric("CPU", node.cpu, series.map { $0?.cpu }, palette.reference)
            metric(studioText("内存"), node.memory, series.map { $0?.memory }, palette.configuration)
            if showsIO {
                metric("I/O", node.host?.throughput, series.map { $0?.io }, palette.network, false)
            }
            if let pods = node.pods, let ready = node.ready {
                VStack(spacing: 6) {
                    HStack(spacing: 3) {
                        Text("Pods").foregroundStyle(palette.muted)
                        Spacer(minLength: 0)
                        Text(podCount).monospacedDigit()
                    }.font(.caption)
                    GeometryReader { proxy in
                        let fraction = Double(ready) / Double(max(1, pods.count))
                        ZStack(alignment: .leading) {
                            Capsule().fill(node.problems.isEmpty ? palette.border : palette.warning.opacity(0.6))
                            Capsule().fill(palette.positive).frame(width: proxy.size.width * fraction)
                        }.frame(height: 6).frame(height: 20)
                    }.frame(height: 20)
                }
            }
        }
    }

    private func metric(_ title: String, _ current: Double?, _ points: [Double?], _ color: Color, _ percent: Bool = true) -> some View {
        let value = reading(current, percent: percent)
        return VStack(spacing: 6) {
            HStack(spacing: 3) {
                Text(title).foregroundStyle(palette.muted)
                Spacer(minLength: 0)
                Text(value).monospacedDigit().lineLimit(1)
            }.font(.caption)
            if percent && points.compactMap({ $0 }).count < 2 {
                PulseBar(value: current ?? 0, color: color).frame(height: 20)
            } else {
                PulseTrend(points: points, color: color, fraction: percent)
            }
        }.help(title + " · " + value + (percent ? "" : " MiB/s") + " · " + studioText("近 1 小时"))
    }
}

struct PulseSourceForm: View {
    @Binding var source: PulseHostSource?
    @State private var direct = true
    @Environment(\.dismiss) private var dismiss
    @State private var namespace = "monitoring"
    @State private var service = "prometheus"
    @State private var port = "9090"
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(studioText("主机指标")).font(.headline)
            Picker(studioText("指标来源"), selection: $direct) {
                Text("Kubernetes").tag(true)
                Text("Prometheus").tag(false)
            }.pickerStyle(.segmented).labelsHidden()
            if direct {
                Text(studioText("通过 Kubernetes API 读取各节点的 kubelet 启动和磁盘指标。I/O 需要两次采样，部分集群不提供计数器。"))
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                Text(studioText("仅使用已有的 nodes/proxy 权限。此权限可执行高权限操作，请勿为监控单独授予。"))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(studioText("通过当前集群的服务代理读取 Prometheus 中的磁盘吞吐量和启动时间。仅在本次概览中启用。"))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Grid(alignment: .leading) {
                    GridRow { Text("Namespace"); TextField("monitoring", text: $namespace) }
                    GridRow { Text("Service"); TextField("prometheus", text: $service) }
                    GridRow { Text(studioText("端口")); TextField("9090", text: $port) }
                }
            }
            let target: PulseHostSource? = direct ? .kubelet :
                PulsePrometheus(namespace: namespace, service: service, port: port).map(PulseHostSource.prometheus)
            HStack {
                if source != nil { Button(studioText("断开")) { source = nil; dismiss() } }
                Spacer()
                Button(studioText("取消")) { dismiss() }
                Button(studioText("连接")) { source = target; dismiss() }.disabled(target == nil).keyboardShortcut(.defaultAction)
            }
        }.padding(16).frame(width: 325)
        .onAppear {
            if case let .prometheus(config) = source {
                direct = false
                namespace = config.namespace
                service = config.service
                port = String(config.port)
            }
        }
    }
}
