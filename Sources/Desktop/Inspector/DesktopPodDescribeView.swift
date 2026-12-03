import SwiftUI

struct DesktopPodDescribeView: View {
    let describe: PodDescribe
    @Environment(\.colorScheme) private var scheme

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                summary
                ForEach(PodDescribe.Role.allCases, id: \.self) { role in
                    let containers = describe.containers.filter { $0.role == role }
                    if !containers.isEmpty {
                        group(roleTitle(role), icon: "shippingbox", detail: containers.count.formatted(), expanded: true) {
                            ForEach(containers) { container in
                                containerRow(container)
                            }
                        }
                    }
                }
                events
                conditions
                ForEach(PodDescribe.Section.allCases, id: \.self) { section in
                    if let fields = describe.sections[section] {
                        let style = sectionStyle(section)
                        group(style.title, icon: style.icon, tint: style.tint, expanded: section == .network) {
                            blocks(fields)
                        }
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("desktopPodDescribeStructured")
    }

    private var summary: some View {
        let blocking = describe.blockingContainer
        let status = describe.health.status
        let tint = palette.color(for: status.severity)
        return VStack(alignment: .leading, spacing: 6) {
            StudioStatusLabel(status, prominent: true)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("desktopPodDescribeStatus")
            if let blocking {
                Text(blocking.name).font(.caption.monospaced())
                if let previous = blocking.lastState {
                    let termination = [previous.nestedValue("Reason"), previous.nestedValue("Exit Code").map { studioText("退出码 \($0)") }]
                        .compactMap { $0 }.joined(separator: " · ")
                    if !termination.isEmpty {
                        Text(studioText("上次终止 · \(termination)")).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if let message = describe.message, !message.isEmpty {
                Text(message).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { summaryMetrics }
                    .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 4) { summaryMetrics }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(9)
        .padding(.leading, 3)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        .overlay(alignment: .leading) {
            Capsule().fill(tint).frame(width: 3).padding(.vertical, 4).accessibilityHidden(true)
        }
    }

    @ViewBuilder private var summaryMetrics: some View {
        let ready = describe.readyCount?.formatted() ?? "—"
        let readiness = "\(ready)/\(describe.applicationCount.formatted())"
        let restarts = describe.containers.compactMap(\.restarts)
        let total = restarts.reduce(0, +)
        let restartCount = restarts.isEmpty ? "—" : (restarts.count == describe.containers.count ? "" : "≥") + total.formatted()
        Text(describe.phase == "Terminating" ? studioText("状态 \(describe.status)") : studioText("阶段 \(describe.status)"))
        Text(studioText("容器就绪 \(readiness)"))
            .foregroundStyle(describe.phase != "Succeeded" && (describe.readyCount.map { $0 < describe.applicationCount } ?? false) ? palette.warning : palette.muted)
        Text(studioText("重启 \(restartCount)"))
    }

    private func containerRow(_ container: PodDescribe.Container) -> some View {
        DisclosureGroup(isExpanded: bindingForContainer(container)) {
            containerDetails(container)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Text(container.name).font(.callout.weight(.semibold))
                        Spacer(minLength: 0)
                        containerStatus(container)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(container.name).font(.callout.weight(.semibold))
                        containerStatus(container)
                    }
                }
                if let image = container.image, !image.isEmpty {
                    Text(image).font(.caption.monospaced()).foregroundStyle(palette.configuration)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
    }

    @State private var containerExpansion: [String: Bool] = [:]

    private func bindingForContainer(_ container: PodDescribe.Container) -> Binding<Bool> {
        Binding(
            get: { containerExpansion[container.id] ?? container.health.presentationStatus.needsAttention },
            set: { containerExpansion[container.id] = $0 }
        )
    }

    @ViewBuilder private func containerStatus(_ container: PodDescribe.Container) -> some View {
        StudioStatusLabel(container.health.presentationStatus)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func containerDetails(_ container: PodDescribe.Container) -> some View {
        let sections: [(String, String, Set<String>, Color?)] = [
            (studioText("状态"), "waveform.path", ["State", "Last State", "Ready", "Restart Count"], nil),
            (studioText("资源与探针"), "gauge.with.dots.needle.50percent", ["Limits", "Requests", "Liveness", "Readiness", "Startup"], palette.configuration),
            (studioText("卷与挂载"), "externaldrive", ["Mounts", "Devices"], palette.configuration)
        ]
        let sectionKeys = sections.reduce(into: Set<String>()) { $0.formUnion($1.2) }
        VStack(alignment: .leading, spacing: 7) {
            ForEach(sections.indices, id: \.self) { index in
                let section = sections[index]
                let fields = container.fields.filter { section.2.contains($0.key) }
                if !fields.isEmpty {
                    if index == 0 { blocks(fields) }
                    else {
                        group(section.0, icon: section.1, tint: section.3) { blocks(fields) }
                    }
                }
            }
            let other = container.fields.filter { $0.key != "Image" && !sectionKeys.contains($0.key) }
            if !other.isEmpty {
                group(studioText("容器配置"), icon: "slider.horizontal.3", tint: palette.configuration) { blocks(other) }
            }
        }
    }

    @ViewBuilder private var events: some View {
        switch describe.events {
        case .entries(let entries):
            let warnings = entries.filter(\.warning).count
            group(studioText("事件"), icon: "clock", tint: warnings > 0 ? palette.warning : nil,
                  detail: warnings > 0 ? studioText("\(warnings) 条 Warning") : entries.count.formatted(), expanded: warnings > 0) {
                ForEach(entries) { event in
                    VStack(alignment: .leading, spacing: 4) {
                        StudioStatusLabel(event.presentationStatus)
                        if !event.reason.isEmpty { Text(event.reason).font(.callout.weight(.medium)) }
                        let details = [event.age, event.source].filter { !$0.isEmpty }.joined(separator: " · ")
                        Text(details).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        if !event.message.isEmpty {
                            Text(event.message).font(.caption).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .textSelection(.enabled)
                    if event.id != entries.last?.id { Divider() }
                }
            }
        case .empty:
            group(studioText("事件"), icon: "clock", detail: studioText("没有相关事件")) {
                Text(studioText("没有相关事件")).font(.caption).foregroundStyle(.secondary)
            }
        case .unrecognized(let block):
            group(studioText("事件"), icon: "clock", expanded: true) { blocks([block]) }
        case .unavailable:
            group(studioText("事件"), icon: "clock", detail: studioText("输出中无事件信息")) {
                Text(studioText("输出中无事件信息")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var conditions: some View {
        if !describe.conditions.isEmpty || !describe.readinessGates.isEmpty || !describe.unrecognizedConditions.isEmpty {
            let ready = describe.readyCondition
            group(studioText("条件"), icon: "checklist", tint: ready.map { palette.color(for: $0.severity) },
                  detail: ready.map { "\($0.type)=\($0.status)" }) {
                ForEach(describe.conditions) { condition in conditionRow(condition) }
                if !describe.readinessGates.isEmpty {
                    Text(studioText("就绪门控")).font(.caption.weight(.semibold))
                    ForEach(describe.readinessGates) { condition in conditionRow(condition) }
                }
                blocks(describe.unrecognizedConditions)
            }
        }
    }

    private func conditionRow(_ condition: PodDescribe.Condition) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text(condition.type).font(.caption.monospaced())
                    StudioStatusLabel(.init(title: condition.status, severity: condition.severity))
                }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 3) {
                    Text(condition.type).font(.caption.monospaced())
                    StudioStatusLabel(.init(title: condition.status, severity: condition.severity))
                }
            }
            if let reason = condition.reason { Text(reason).font(.caption).foregroundStyle(.secondary) }
        }
        .textSelection(.enabled)
    }

    private func blocks(_ fields: [PodDescribe.Block]) -> some View {
        ForEach(fields) { field in
            let detail = field.detail
            let label = Text(field.key).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            let value = Text(detail.isEmpty ? "—" : detail)
                .font(.caption.monospaced())
                .foregroundStyle(fieldColor(field.key))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            let stacked = VStack(alignment: .leading, spacing: 2) {
                label
                value
            }
            if detail.contains("\n") {
                stacked
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        label
                        value
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    stacked
                }
            }
        }
    }

    private func group<Content: View>(_ title: String, icon: String, tint: Color? = nil, detail: String? = nil,
                                      expanded: Bool = false, @ViewBuilder content: () -> Content) -> some View {
        PodDescribeGroup(title: title, icon: icon, tint: tint, detail: detail, expanded: expanded, content: content)
    }

    private func roleTitle(_ role: PodDescribe.Role) -> String {
        switch role {
        case .application: studioText("应用容器")
        case .initialization: studioText("初始化容器")
        case .ephemeral: studioText("临时容器")
        }
    }

    private func sectionStyle(_ section: PodDescribe.Section) -> (title: String, icon: String, tint: Color?) {
        switch section {
        case .identity: (studioText("Pod 信息"), "info.circle", palette.reference)
        case .network: (studioText("网络与调度"), "network", palette.network)
        case .resources: (studioText("资源配置"), "gauge.with.dots.needle.50percent", palette.configuration)
        case .volumes: (studioText("卷与挂载"), "externaldrive", palette.configuration)
        case .metadata: (studioText("标签与注解"), "tag", palette.reference)
        case .other: (studioText("其他字段"), "doc.text", nil)
        }
    }

    private func fieldColor(_ key: String) -> Color {
        switch key {
        case "IP", "IPs", "Port", "Ports", "Host Port", "Host Ports": palette.network
        case "Name", "Namespace", "Node", "Controlled By", "Service Account": palette.reference
        case "Image", "Image ID", "Limits", "Requests", "Resources", "Liveness", "Readiness", "Startup": palette.configuration
        default: .primary
        }
    }
}

private struct PodDescribeGroup<Content: View>: View {
    let title: String
    let icon: String
    let tint: Color?
    let detail: String?
    let content: Content
    @State private var expanded: Bool

    init(title: String, icon: String, tint: Color?, detail: String?, expanded: Bool, @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.tint = tint
        self.detail = detail
        self.content = content()
        _expanded = State(initialValue: expanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 7) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 5)
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { heading }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 3) { heading }
                }
                .accessibilityAddTraits(.isHeader)
            }
        }
    }

    @ViewBuilder private var heading: some View {
        Label(title, systemImage: icon).font(.callout.weight(.semibold)).foregroundStyle(tint ?? .primary)
        if let detail { Text(detail).font(.caption).foregroundStyle(tint ?? .secondary) }
    }
}
