import AppKit
import SwiftUI

extension DesktopInspector {
    struct IngressPresentation {
        var query = ""
        var tlsOnly = false
        var expandedHosts: [String: Bool] = [:]
    }

    private var canEditIngress: Bool {
        isListSelection && !workspace.readOnly && !workbench.isReadOnly(connection) && row.reference.uid != nil
    }

    private func editIngress(_ focus: IngressEditFocus) {
        guard canEditIngress else { return }
        workspace.presentResourceMutation(.editIngress, for: row, ingressFocus: focus)
    }

    var ingressHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 18, weight: .semibold)).foregroundStyle(palette.network)
                    .frame(width: 40, height: 40)
                    .background(palette.network.opacity(0.14), in: .rect(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Ingress / " + row.namespace).font(.caption.weight(.medium))
                        .foregroundStyle(palette.network)
                        .lineLimit(1).truncationMode(.middle).help(connection.context.name)
                    resourceTitle
                }
                Spacer(minLength: 0)
                locateResourceButton
                if isListSelection { resourceActions }
            }
            HStack(spacing: 6) {
                ingressBadge(row.ingress?.className ?? studioText("未指定 Class"), symbol: "square.stack.3d.up", color: palette.configuration)
                if let address = row.ingressAddresses.first {
                    ingressBadge(address, symbol: "network", color: palette.positive)
                } else {
                    ingressBadge(studioText("等待分配"), symbol: "clock", color: palette.warning)
                }
            }
            if !row.labels.isEmpty {
                HStack(spacing: 6) {
                    ForEach(row.labels.keys.sorted().prefix(2), id: \.self) { key in
                        ingressBadge(key + "=" + (row.labels[key] ?? ""), symbol: "tag", color: palette.reference)
                    }
                }
            }
        }
        .controlSize(.small)
        .accessibilityIdentifier("desktopIngressInspectorHeader")
    }

    private func ingressBadge(_ title: String, symbol: String, color: Color) -> some View {
        Label(title, systemImage: symbol)
            .font(.caption.weight(.medium)).lineLimit(1).truncationMode(.middle)
            .foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(color.opacity(0.11), in: .rect(cornerRadius: 5))
            .help(title)
    }

    var serviceHeader: some View {
        let type = row.service?.displayType ?? row.status
        return HStack(alignment: .top, spacing: 9) {
            Image(systemName: DesktopResourceKind.services.symbol)
                .font(.system(size: 16, weight: .semibold)).foregroundStyle(palette.network)
                .frame(width: 34, height: 34)
                .background(palette.network.opacity(0.14), in: .rect(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Service / " + row.namespace)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(row.namespace)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 7) { resourceTitle; serviceTypeBadge(type) }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 4) { resourceTitle; serviceTypeBadge(type) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            locateResourceButton
            if isListSelection { resourceActions }
        }
        .controlSize(.small)
        .accessibilityIdentifier("desktopServiceInspectorHeader")
    }

    @ViewBuilder private func serviceTypeBadge(_ type: String) -> some View {
        if !type.isEmpty {
            Text(type).font(.caption.weight(.medium)).foregroundStyle(palette.network)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(palette.network.opacity(0.11), in: .rect(cornerRadius: 5))
        }
    }

    var serviceOverview: some View {
        ScrollViewReader { proxy in
            serviceDetails
                .onChange(of: endpointFacts, initial: true) { _, facts in
                    workspace.aiFocus.endpoints = facts
                }
                .onChange(of: workspace.aiFocus.jump, initial: true) { _, jump in
                    guard let jump, jump.source == row.reference else { return }
                    workspace.aiFocus.jump = nil
                    proxy.scrollTo(jump.section, anchor: .top)
                }
        }
    }

    private var endpointFacts: DesktopAIFocus.Endpoints {
        let content = matchesLoadedRequest ? activeContent : nil
        let endpoints = content.flatMap { $0.isPreview ? nil : $0.serviceEndpoints }
        return .init(resource: row.reference, revision: workspace.revision, version: row.resourceVersion, access: content?.relationsAccess,
                     failed: content?.serviceEndpointsError != nil || content?.error != nil,
                     counts: endpoints.map(DesktopResourceRelations.EndpointReadiness.init),
                     backend: endpoints?.first(where: { !$0.ready && $0.pod?.uid != nil })?.pod)
    }

    private var serviceDetails: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let details = row.service {
                    serviceAddresses(details).id(DesktopAIFocus.Section.addresses)
                        .simultaneousGesture(TapGesture().onEnded { workspace.aiFocus.focus(.addresses, in: row.reference) })
                    servicePorts(details).id(DesktopAIFocus.Section.ports)
                        .simultaneousGesture(TapGesture().onEnded { workspace.aiFocus.focus(.ports, in: row.reference) })
                    serviceBackends(details).id(DesktopAIFocus.Section.endpoints)
                }
                metadata("Labels", row.labels)
                metadata("Annotations", row.annotations)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("desktopServiceInspectorDetails")
    }

    private func servicePanel<Panel: View>(
        _ title: String, symbol: String, identifier: String, status: DesktopServiceEndpointStatus? = nil,
        @ViewBuilder content: () -> Panel
    ) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                sectionTitle(title, symbol: symbol)
                Spacer(minLength: 0)
                if let status {
                    status.simultaneousGesture(TapGesture().onEnded { workspace.aiFocus.focus(.endpoints, in: row.reference) })
                }
            }
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: .rect(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary).allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }

    private func serviceAddresses(_ details: DesktopServiceDetails) -> some View {
        servicePanel(studioText("访问地址"), symbol: "globe", identifier: "desktopServiceAddresses") {
            let columnCount = width >= 365 ? 2 : 1
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .topLeading), count: columnCount),
                      alignment: .leading, spacing: 8) {
                if details.kind == .loadBalancer {
                    serviceAddress(studioText("负载均衡地址"), details.loadBalancerAddresses,
                                   empty: studioText("等待分配"), emptyColor: palette.warning)
                }
                if details.kind != .externalName {
                    serviceAddress("ClusterIP", details.clusterIPs)
                }
                if !row.namespace.isEmpty {
                    // Use a cluster DNS search name so custom cluster domains do not appear as cluster.local.
                    serviceAddress(studioText("集群内 DNS"), [row.name + "." + row.namespace + ".svc"])
                }
                if details.kind == .externalName {
                    serviceAddress(studioText("DNS 别名目标"), [details.externalName].compactMap { $0 })
                }
                if !details.externalIPs.isEmpty {
                    serviceAddress(studioText("额外外部 IP"), details.externalIPs)
                }
                if details.kind == .nodePort {
                    let ports = details.ports.compactMap(\.nodePort)
                    if !ports.isEmpty {
                        serviceAddress(studioText("节点访问方式"), ports.map { studioText("节点 IP") + ":" + String($0) })
                    }
                }
            }
        }
    }

    private func serviceAddress(_ title: String, _ values: [String], empty: String = "—", emptyColor: Color? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            if values.isEmpty {
                Text(empty).font(.callout).foregroundStyle(emptyColor ?? palette.muted)
            } else {
                ForEach(values.indices, id: \.self) { index in
                    Text(values[index]).font(.callout.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func servicePorts(_ details: DesktopServiceDetails) -> some View {
        let hasNodePort = details.ports.contains { $0.nodePort != nil }
        return servicePanel(studioText("端口映射"), symbol: "arrow.left.arrow.right", identifier: "desktopServicePorts") {
            if details.ports.isEmpty {
                Text(studioText("未配置端口")).font(.callout).foregroundStyle(.secondary)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 7, verticalSpacing: 6) {
                    GridRow(alignment: .top) {
                        servicePortCell(studioText("名称"))
                        servicePortCell("Service Port")
                        servicePortCell("Target Port")
                        servicePortCell(studioText("协议"))
                        if hasNodePort { servicePortCell("NodePort") }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    ForEach(details.ports.indices, id: \.self) { index in
                        let port = details.ports[index]
                        Divider().gridCellUnsizedAxes(.horizontal)
                        GridRow(alignment: .top) {
                            servicePortCell(port.name ?? "—")
                            servicePortCell(String(port.number))
                            servicePortCell(port.target)
                            servicePortCell(port.protocolName)
                            if hasNodePort { servicePortCell(port.nodePort.map(String.init) ?? "—") }
                        }
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(servicePortAccessibilityLabel(port))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func servicePortCell(_ value: String) -> some View {
        Text(value).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func servicePortAccessibilityLabel(_ port: DesktopServiceDetails.Port) -> String {
        [port.name, "Service Port \(port.number)", "Target Port \(port.target)", port.protocolName,
         port.nodePort.map { "NodePort \($0)" }].compactMap { $0 }.joined(separator: ", ")
    }

    private func serviceBackends(_ details: DesktopServiceDetails) -> some View {
        let alias = details.kind == .externalName
        let content = activeContent
        let status = DesktopServiceEndpointStatus(readiness: content?.serviceEndpoints.map(DesktopResourceRelations.EndpointReadiness.init),
                                                  alias: alias)
        return servicePanel(studioText("后端端点"), symbol: "server.rack", identifier: "desktopServiceEndpoints", status: status) {
            if alias {
                Text(studioText("ExternalName 通过 DNS 别名访问。")).font(.callout).foregroundStyle(.secondary)
            } else {
                if let error = content?.serviceEndpointsError { errorLabel(error) }
                if let endpoints = content?.serviceEndpoints {
                    if endpoints.isEmpty {
                        Text(studioText("当前没有后端端点。")).font(.callout).foregroundStyle(.secondary)
                    }
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(endpoints) { endpoint in serviceEndpointRow(endpoint) }
                    }
                    .simultaneousGesture(TapGesture().onEnded {
                        guard workspace.inspectedResource == row.reference else { return }
                        workspace.aiFocus.focus(.endpoints, in: row.reference)
                    })
                } else if content?.serviceEndpointsError == nil {
                    ProgressView(studioText("正在读取端点…")).controlSize(.small)
                }
                Divider()
                serviceSelectors.id(DesktopAIFocus.Section.selectors)
                    .simultaneousGesture(TapGesture().onEnded { workspace.aiFocus.focus(.selectors, in: row.reference) })
            }
        }
    }

    private func serviceEndpointRow(_ endpoint: DesktopResourceRelations.ServiceEndpoint) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                if let pod = endpoint.pod {
                    resourceLinkValue(pod)
                    if workspace.shows(.aiAssistant), pod.uid?.isEmpty == false,
                       let owner = workspace.recentRows(.pods, namespace: pod.namespace)?.first(where: { $0.reference == pod })?.controllerOwner,
                       owner.uid?.isEmpty == false, workspace.showsResource(owner.kind) {
                        resourceLinkValue(owner)
                    }
                }
                Text(endpoint.address).font(.callout.monospaced())
                    .foregroundStyle(endpoint.pod == nil ? palette.ink : palette.muted)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 2)
            DesktopServiceEndpointStatus(label: studioText(endpoint.ready ? "已就绪" : "未就绪"), warning: !endpoint.ready)
                .fixedSize()
        }
        .padding(.vertical, 2)
    }

    private var serviceSelectors: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(studioText("选择器")).font(.caption).foregroundStyle(.secondary)
            if row.serviceSelector.isEmpty {
                Text(studioText("未配置")).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(row.serviceSelector.keys.sorted(), id: \.self) { key in
                Text(key + "=" + (row.serviceSelector[key] ?? ""))
                    .font(.caption.monospaced()).foregroundStyle(palette.network)
                    .textSelection(.enabled)
            }
        }
    }

    var ingressOverview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let ingress = row.ingress {
                    ingressRoutes(ingress)
                    HStack(spacing: 7) {
                        Label(studioText("默认后端"), systemImage: "arrow.turn.down.right")
                            .font(.caption).foregroundStyle(.secondary)
                        Text(ingress.defaultBackend?.title ?? studioText("未配置")).font(.caption.monospaced())
                            .lineLimit(2).truncationMode(.middle)
                        Spacer(minLength: 4)
                        if canEditIngress {
                            Button(studioText("配置")) { editIngress(.controller) }
                                .controlSize(.small)
                                .accessibilityIdentifier("desktopIngressConfigureDefault")
                        }
                    }
                } else {
                    Text(studioText("暂无 Ingress 路由数据")).foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("desktopIngressInspectorDetails")
    }

    private func ingressRoutes(_ ingress: IngressConfiguration) -> some View {
        let query = ingressDetail.query.trimmed
        let filtered = ingress.rules.filter { rule in
            let bindings = ingress.bindings(for: rule.host)
            return (!ingressDetail.tlsOnly || !bindings.isEmpty) && (query.isEmpty ||
                [rule.hostTitle, rule.path, rule.pathType, rule.backend?.title ?? "",
                 bindings.map(\.secretTitle).joined(separator: " ")]
                    .contains { $0.localizedCaseInsensitiveContains(query) })
        }
        let groups = IngressConfiguration.grouped(filtered)
        let firstHost = groups.first?.id
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                sectionTitle(studioText("路由规则"), symbol: "arrow.triangle.branch")
                Text("\(filtered.count)/\(ingress.rules.count)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if workspace.shows(.aiAssistant) {
                    DesktopIngressCheck(ingress: ingress, draft: false).id(row.reference)
                }
                if canEditIngress {
                    Button { editIngress(.newRule) } label: {
                        Label(studioText("新增规则"), systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent).tint(palette.configuration).controlSize(.small)
                    .accessibilityIdentifier("desktopIngressAddRule")
                }
            }
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(studioText("筛选 Host、路径或 Service"), text: $ingressDetail.query)
                    .textFieldStyle(.plain)
                if !ingressDetail.query.isEmpty {
                    Button { ingressDetail.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .accessibilityLabel(studioText("清除搜索"))
                }
                Toggle(studioText("仅 TLS"), isOn: $ingressDetail.tlsOnly)
                    .toggleStyle(.button).controlSize(.small).tint(palette.configuration)
            }
            .padding(8)
            .background(palette.well, in: .rect(cornerRadius: 7))
            if groups.isEmpty {
                Text(ingress.rules.isEmpty ? studioText("没有 Host 路由") : studioText("没有符合当前筛选的路由"))
                    .font(.callout).foregroundStyle(.secondary).padding(.vertical, 12)
            } else {
                ForEach(groups) { group in
                    ingressHostGroup(group, bindings: ingress.bindings(for: group.id), initiallyOpen: group.id == firstHost)
                }
            }
        }
        .onChange(of: query) { ingressDetail.expandedHosts = [:] }
        .accessibilityIdentifier("desktopIngressRoutes")
    }

    private func ingressHostGroup(_ group: IngressConfiguration.HostGroup, bindings: [IngressConfiguration.TLSBinding],
                                  initiallyOpen: Bool) -> some View {
        let expanded = Binding(get: { ingressDetail.expandedHosts[group.id] ?? (initiallyOpen || !ingressDetail.query.trimmed.isEmpty) },
                               set: { ingressDetail.expandedHosts[group.id] = $0 })
        return DisclosureGroup(isExpanded: expanded) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(group.rules) { rule in
                    Divider()
                    ingressRouteRow(rule)
                }
            }
            .padding(.top, 3)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Image(systemName: "globe").foregroundStyle(palette.network)
                    Text(IngressConfiguration.Rule.title(for: group.id))
                        .font(.callout.monospaced().weight(.semibold)).lineLimit(2).truncationMode(.middle)
                        .help(IngressConfiguration.Rule.title(for: group.id))
                    Spacer(minLength: 0)
                    Text(group.rules.count.formatted()).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(palette.well, in: Capsule())
                }
                if !bindings.isEmpty {
                    ingressBadge("TLS · " + bindings.map(\.secretTitle).joined(separator: ", "), symbol: "lock.fill", color: palette.positive)
                } else {
                    Text(studioText("无显式 TLS 绑定")).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 5)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(palette.surface, in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border, lineWidth: 1))
    }

    private func ingressRouteRow(_ rule: IngressConfiguration.Rule) -> some View {
        HStack(alignment: .center, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 9) {
                    ingressRoutePath(rule).fixedSize()
                    ingressRouteBackend(rule).fixedSize()
                }
                VStack(alignment: .leading, spacing: 5) {
                    ingressRoutePath(rule)
                    ingressRouteBackend(rule)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture().onEnded {
                guard workspace.inspectedResource == row.reference else { return }
                workspace.aiFocus.focusRoute(rule, in: row.reference)
            })
            Button { copy(rule.address) } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help(studioText("复制路由"))
                .accessibilityLabel(studioText("复制路由") + " " + rule.address)
            if canEditIngress {
                Button { editIngress(.rule(rule)) } label: { Image(systemName: "pencil") }
                    .buttonStyle(.borderless).foregroundStyle(palette.configuration)
                    .help(studioText("编辑路由规则"))
                    .accessibilityLabel(studioText("编辑路由规则") + " " + rule.address)
                    .accessibilityIdentifier("desktopIngressEditRule")
            }
        }
        .padding(.vertical, 8)
        .padding(.leading, 16)
    }

    private func ingressRoutePath(_ rule: IngressConfiguration.Rule) -> some View {
        HStack(spacing: 6) {
            Text(rule.pathTitle).font(.callout.monospaced().weight(.medium))
                .lineLimit(2).truncationMode(.middle).help(rule.pathTitle)
            Text(rule.pathType).font(.caption2.weight(.medium))
                .foregroundStyle(rule.pathType == "Exact" ? palette.configuration : palette.reference)
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background((rule.pathType == "Exact" ? palette.configuration : palette.reference).opacity(0.11),
                            in: .rect(cornerRadius: 4))
        }
    }

    @ViewBuilder private func ingressRouteBackend(_ rule: IngressConfiguration.Rule) -> some View {
        if let backend = rule.backend {
            HStack(spacing: 5) {
                Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
                if let service = backend.serviceName, workspace.showsResource(.services) {
                    Button {
                        workspace.inspectRelation(.init(kind: .services, name: service, namespace: row.namespace, uid: nil),
                                                  from: row.reference, in: connection)
                    } label: {
                        Text(service).font(.callout.monospaced()).lineLimit(2).truncationMode(.middle)
                    }
                    .buttonStyle(.link).tint(palette.network).help(service)
                } else {
                    Text(backend.serviceName ?? backend.title).font(.callout.monospaced()).foregroundStyle(palette.network)
                        .lineLimit(2).truncationMode(.middle).help(backend.title)
                }
                if let port = backend.port {
                    Text(port.text).font(.caption.monospaced()).padding(.horizontal, 4)
                        .background(palette.well, in: .rect(cornerRadius: 4))
                }
            }
        } else {
            Label(studioText("未配置后端"), systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(palette.warning)
        }
    }

    var ingressSettingsPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let ingress = row.ingress {
                    detailSection(studioText("控制器与默认后端"), symbol: "slider.horizontal.3") {
                        LabeledContent("IngressClass", value: ingress.className ?? studioText("未指定"))
                        LabeledContent(studioText("默认后端"), value: ingress.defaultBackend?.title ?? studioText("未配置"))
                        if canEditIngress {
                            Button(studioText("编辑配置")) { editIngress(.controller) }
                                .controlSize(.small)
                                .accessibilityIdentifier("desktopIngressEditConfiguration")
                        }
                    }
                    detailSection(studioText("TLS 绑定"), symbol: "lock.fill") {
                        if ingress.tls.isEmpty {
                            Text(studioText("未配置 TLS 绑定")).font(.callout).foregroundStyle(.secondary)
                        }
                        ForEach(ingress.tls) { binding in
                            HStack(alignment: .top, spacing: 8) {
                                VStack(alignment: .leading, spacing: 4) {
                                    ingressBadge(binding.secretTitle, symbol: "lock.fill", color: palette.configuration)
                                    if workspace.shows(.aiAssistant), let name = binding.secretName {
                                        let secrets = workspace.recentRows(.secrets, namespace: row.namespace)
                                        let status = secrets.map { rows in
                                            rows.contains { $0.name == name } ? studioText("已见同名 Secret，证书未验证") : studioText("当前清单未找到此 Secret")
                                        } ?? studioText("未读取 Secret 清单")
                                        Text(status).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Text(binding.hostTitle).font(.caption.monospaced()).textSelection(.enabled)
                                }
                                Spacer(minLength: 0)
                                if canEditIngress {
                                    Button(studioText("编辑")) { editIngress(.tls(binding)) }
                                        .controlSize(.small)
                                        .accessibilityIdentifier("desktopIngressEditTLS")
                                }
                            }
                        }
                        if canEditIngress {
                            Button { editIngress(.newTLS) } label: {
                                Label(studioText("添加绑定"), systemImage: "plus")
                            }
                            .controlSize(.small)
                            .accessibilityIdentifier("desktopIngressAddTLS")
                        }
                    }
                }
                detailSection(studioText("入口地址"), symbol: "network") {
                    LabeledContent("LoadBalancer") {
                        Text(row.ingressAddresses.isEmpty ? studioText("等待分配") : row.ingressAddresses.joined(separator: ", "))
                            .font(.callout.monospaced()).textSelection(.enabled)
                    }
                }
                if !row.labels.isEmpty || !row.annotations.isEmpty {
                    detailSection(studioText("标签与注解"), symbol: "tag") {
                        metadataFields("Labels", row.labels)
                        metadataFields("Annotations", row.annotations)
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("desktopIngressSettings")
    }
}

struct DesktopServiceEndpointStatus: View {
    @Environment(\.colorScheme) private var scheme
    let label: String
    let severity: StudioStatusSeverity

    init(readiness: DesktopResourceRelations.EndpointReadiness?, alias: Bool) {
        if alias {
            label = studioText("DNS 别名")
            severity = .neutral
        } else if let readiness {
            label = readiness.total == 0 ? studioText("无端点")
                : studioText("\(readiness.ready.formatted())/\(readiness.total.formatted()) 就绪")
            severity = readiness.total > 0 && readiness.ready == readiness.total ? .healthy : .attention
        } else {
            label = studioText("状态未知")
            severity = .neutral
        }
    }

    init(label: String, warning: Bool) {
        self.label = label
        severity = warning ? .attention : .healthy
    }

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let tint = severity == .healthy ? palette.positive : (severity == .attention ? palette.warning : palette.muted)
        HStack(spacing: 4) {
            Circle().fill(tint).frame(width: 5, height: 5).accessibilityHidden(true)
            Text(label).lineLimit(1).monospacedDigit().help(label)
        }
        .font(.caption)
        .foregroundStyle(tint)
    }
}

struct DesktopIngressCheck: View {
    let ingress: IngressConfiguration
    let draft: Bool
    @State private var open = false
    @State private var host = ""
    @State private var path = "/"

    var body: some View {
        Button { open.toggle() } label: {
            Label(studioText("预览路由匹配"), systemImage: "point.3.connected.trianglepath.dotted")
                .labelStyle(.iconOnly).frame(minWidth: 22, minHeight: 22)
        }
        .accessibilityIdentifier("desktopIngressMatch")
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.ingressCheck))
        #endif
        .help(studioText("预览路由匹配"))
        .buttonStyle(.link)
        .popover(isPresented: $open) {
            VStack(alignment: .leading, spacing: 10) {
                Text(studioText("预览路由匹配")).font(.headline)
                if draft { Text(studioText("仅包含已加入草稿的规则。逐项核对后端端口和 TLS 主机，不能据此确认凭据有效。")) }
                TextField("Host", text: $host, prompt: Text("api.example.org"))
                TextField("Path", text: $path)
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.ingressPath, message: path))
                    #endif
                let match = ingress.preview(host: host, path: path)
                ViewThatFits(in: .vertical) {
                    result(match).fixedSize(horizontal: false, vertical: true)
                    ScrollView { result(match) }
                }.frame(minHeight: 36, maxHeight: 158, alignment: .topLeading)
                if case .invalid = match { EmptyView() } else { tlsSummary }
                Divider()
                Label(studioText("仅在本机核对"), systemImage: "lock").foregroundStyle(.secondary)
            }
            .padding(14).frame(width: 330).font(.callout).lineLimit(nil)
            .onAppear { if host.isEmpty { host = ingress.rules.first(where: { !$0.host.contains("*") })?.host ?? "" } }
        }
    }

    private func result(_ match: IngressConfiguration.Match) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            switch match {
            case .invalid: Text(studioText("输入具体 Host 和以 / 开头的路径，不含查询参数。"))
            case .fallback:
                Text("defaultBackend → " + (ingress.defaultBackend?.title ?? studioText("未配置")))
            case .candidates(let rules, let uncertain):
                if uncertain { Text(studioText("存在歧义或依赖控制器实现，请核对实际路由。")).foregroundStyle(.orange) }
                ForEach(rules) { rule in
                    Text(verbatim: rule.address + " · " + rule.pathType + " → " + (rule.backend?.title ?? "—"))
                        #if DESKTOP_GUI_REGRESSION
                        .background(DesktopGUIRegression.probe(.ingressCandidate, message: rule.backend?.serviceName))
                        #endif
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var tlsSummary: some View {
        let bindings = ingress.bindings(for: host.trimmed.lowercased())
        let title = bindings.isEmpty ? studioText("此 Host 未显式绑定 TLS") :
            "TLS · " + bindings.map(\.secretTitle).joined(separator: ", ")
        return Text(verbatim: title)
            .lineLimit(3).fixedSize(horizontal: false, vertical: true).help(title)
            .foregroundStyle(.secondary)
            #if DESKTOP_GUI_REGRESSION
            .background(DesktopGUIRegression.probe(.ingressTLS, message: title))
            #endif
    }
}
