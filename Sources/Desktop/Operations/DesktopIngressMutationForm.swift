import SwiftUI

struct DesktopIngressMutationForm: View {
    @Binding var draft: IngressDraft
    @Binding var state: State
    let services: [DesktopResourceRow]
    let editable: Bool

    @Environment(\.colorScheme) private var scheme
    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }
    private var configuration: IngressConfiguration { draft.configuration }

    enum Section: Hashable {
        case routes, settings
    }

    enum Subject {
        case rule(IngressConfiguration.Rule?)
        case tls(IngressConfiguration.TLSBinding?)
        case controller

        var title: String {
            switch self {
            case .rule(nil): studioText("新增规则")
            case .rule: studioText("编辑路由规则")
            case .tls(nil): studioText("添加 TLS 绑定")
            case .tls: studioText("编辑 TLS 绑定")
            case .controller: studioText("编辑控制器与默认后端")
            }
        }
    }

    enum BackendMode: Hashable {
        case service, resource, none
    }

    struct Input {
        let id = UUID()
        let subject: Subject
        private let originalBackend: IngressConfiguration.Backend?
        var host = ""
        var path = "/"
        var type: IngressConfiguration.PathType = .prefix
        var controller = ""
        var backendMode: BackendMode = .service
        var service = ""
        var port = ""
        var tlsHosts = ""
        var secret = ""

        init(_ subject: Subject, configuration: IngressConfiguration) {
            self.subject = subject
            let backend: IngressConfiguration.Backend?
            switch subject {
            case .rule(let rule):
                backend = rule?.backend
                host = rule?.host ?? ""
                path = rule?.path ?? "/"
                type = rule.flatMap { .init(rawValue: $0.pathType) } ?? .prefix
            case .controller:
                backend = configuration.defaultBackend
                controller = configuration.className ?? ""
                backendMode = .none
            case .tls(let binding):
                backend = nil
                tlsHosts = binding?.hosts.joined(separator: ", ") ?? ""
                secret = binding?.secretName ?? ""
            }
            originalBackend = backend
            switch backend {
            case .service(let name, let port):
                backendMode = .service
                service = name
                self.port = port?.text ?? ""
            case .resource:
                backendMode = .resource
            case nil: break
            }
        }

        var resourceBackend: IngressConfiguration.Backend? {
            if case .resource = originalBackend { return originalBackend }
            return nil
        }

        var hosts: [String] {
            tlsHosts.split(whereSeparator: { $0 == "," || $0 == "，" || $0.isWhitespace }).map(String.init)
        }

        func backend() throws -> IngressConfiguration.Backend? {
            switch backendMode {
            case .service:
                if originalBackend?.serviceName == service.trimmed, (originalBackend?.port?.text ?? "") == port.trimmed {
                    return originalBackend
                }
                return try .service(name: service, port: port)
            case .resource: return resourceBackend
            case .none: return nil
            }
        }
    }

    struct State {
        var section = Section.routes
        var input: Input?
        var issue: String?

        init(focus: IngressEditFocus? = nil, configuration: IngressConfiguration? = nil) {
            guard let focus, let configuration else { return }
            let subject: Subject?
            switch focus {
            case .newRule: subject = .rule(nil)
            case .rule(let route):
                subject = configuration.rules.contains(route) ? .rule(route) : nil
                if subject == nil { issue = studioText("所选路由已更新，请在当前规则中重新选择。") }
            case .controller: section = .settings; subject = .controller
            case .newTLS: section = .settings; subject = .tls(nil)
            case .tls(let binding):
                section = .settings
                subject = configuration.tls.contains(binding) ? .tls(binding) : nil
                if subject == nil { issue = studioText("所选 TLS 绑定已更新，请重新选择。") }
            }
            input = subject.map { Input($0, configuration: configuration) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let issue = state.issue {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(palette.critical).font(.callout)
                    .accessibilityIdentifier("ingressDraftError")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    if let input = state.input {
                        editor(Binding(get: {
                            // SwiftUI can still read a field's binding as the editor disappears.
                            state.input.flatMap { $0.id == input.id ? $0 : nil } ?? input
                        }, set: { value in
                            if state.input?.id == input.id { state.input = value }
                        }))
                    } else {
                        Picker(studioText("Ingress 配置"), selection: $state.section) {
                            Text(studioText("路由规则")).tag(Section.routes)
                            Text(studioText("设置")).tag(Section.settings)
                        }
                        .labelsHidden().pickerStyle(.segmented)
                        if state.section == .routes { routes }
                        else { settings }
                    }
                }
                .padding(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 275)
        }
        .disabled(!editable)
        .accessibilityIdentifier("ingressMutationForm")
    }

    private var routes: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(studioText("路由规则")).font(.headline)
                Spacer()
                Button { open(.rule(nil)) } label: { Label(studioText("新增规则"), systemImage: "plus") }
                    .accessibilityIdentifier("ingressDraftAddRule")
            }
            if configuration.rules.isEmpty {
                Text(studioText("没有 Host 路由")).foregroundStyle(.secondary)
            }
            ForEach(IngressConfiguration.grouped(configuration.rules)) { group in
                VStack(alignment: .leading, spacing: 7) {
                    Label(IngressConfiguration.Rule.title(for: group.id), systemImage: "globe")
                        .font(.callout.monospaced().weight(.semibold))
                        .foregroundStyle(palette.network)
                    ForEach(group.rules) { route in
                        Divider()
                        HStack(spacing: 8) {
                            Text(route.pathTitle).font(.callout.monospaced()).lineLimit(2)
                            Text(route.pathType).font(.caption.monospaced()).foregroundStyle(palette.reference)
                            Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
                            Text(route.backend?.title ?? studioText("未配置后端")).font(.callout.monospaced()).lineLimit(2)
                            Spacer(minLength: 4)
                            Button(studioText("编辑")) { open(.rule(route)) }
                                .accessibilityLabel(studioText("编辑路由规则") + " " + route.address)
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.well, in: .rect(cornerRadius: 8))
            }
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text(studioText("控制器与默认后端")).font(.headline)
                Spacer()
                Button(studioText("编辑")) { open(.controller) }
                    .accessibilityIdentifier("ingressDraftEditController")
            }
            LabeledContent("IngressClass", value: configuration.className ?? studioText("未指定"))
            LabeledContent(studioText("默认后端"), value: configuration.defaultBackend?.title ?? studioText("未配置"))
            Divider()
            HStack {
                Text(studioText("TLS 绑定")).font(.headline)
                Spacer()
                Button { open(.tls(nil)) } label: { Label(studioText("添加绑定"), systemImage: "plus") }
                    .accessibilityIdentifier("ingressDraftAddTLS")
            }
            if configuration.tls.isEmpty {
                Text(studioText("未配置 TLS 绑定")).foregroundStyle(.secondary)
            }
            ForEach(configuration.tls) { binding in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(binding.secretTitle, systemImage: "lock").foregroundStyle(palette.positive)
                        Text(binding.hostTitle).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(studioText("编辑")) { open(.tls(binding)) }
                        .accessibilityLabel(studioText("编辑 TLS 绑定") + " " + binding.secretTitle)
                }
            }
        }
        .padding(10)
        .background(palette.well, in: .rect(cornerRadius: 8))
    }

    private func editor(_ input: Binding<Input>) -> some View {
        let value = input.wrappedValue
        return VStack(alignment: .leading, spacing: 12) {
            Text(value.subject.title).font(.headline)
            switch value.subject {
            case .rule:
                field("Host", hint: studioText("留空匹配任意 Host"), text: input.host, prompt: "shop.example.com")
                HStack(alignment: .top, spacing: 12) {
                    field(studioText("路径"), text: input.path, prompt: "/api")
                    VStack(alignment: .leading, spacing: 4) {
                        Text(studioText("匹配方式"))
                        Picker(studioText("匹配方式"), selection: input.type) {
                            ForEach(IngressConfiguration.PathType.allCases, id: \.self) {
                                Text($0.rawValue).tag($0)
                            }
                        }
                        .labelsHidden()
                    }
                }
                backendFields(input, optional: false)
            case .controller:
                field("IngressClass", text: input.controller, prompt: "nginx")
                backendFields(input, optional: true)
            case .tls(let binding):
                field("TLS Secret", hint: studioText("使用同命名空间中的 Secret，留空由控制器处理。"),
                      text: input.secret, prompt: "storefront-tls")
                HStack(alignment: .top, spacing: 8) {
                    field(studioText("关联 Host"), hint: studioText("多个 Host 用逗号分隔。"), text: input.tlsHosts,
                          prompt: "shop.example.com, admin.example.com")
                    if configuration.rules.contains(where: { !$0.host.isEmpty }) {
                        Menu(studioText("选用 Host")) {
                            ForEach(IngressConfiguration.grouped(configuration.rules).map(\.id).filter { !$0.isEmpty }, id: \.self) { host in
                                Button(host) { input.tlsHosts.wrappedValue = (value.hosts + [host]).joined(separator: ", ") }
                                    .disabled(value.hosts.contains(host) ||
                                              configuration.tls.contains { $0.id != binding?.id && $0.hosts.contains(host) })
                            }
                        }
                        .fixedSize().padding(.top, 20)
                    }
                }
            }
            Divider()
            HStack {
                switch value.subject {
                case .rule(let rule?): Button(studioText("移除规则"), role: .destructive) { stage { try $0.removeRule(rule) } }
                case .tls(let binding?): Button(studioText("移除绑定"), role: .destructive) { stage { try $0.removeTLS(binding) } }
                default: EmptyView()
                }
                Spacer()
                Button(studioText("取消编辑")) { closeEditor() }
                Button(studioText("加入草稿")) { stage { try commit(value, to: &$0) } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("ingressDraftStage")
            }
        }
        .padding(12)
        .background(palette.well, in: .rect(cornerRadius: 9))
    }

    @ViewBuilder private func backendFields(_ input: Binding<Input>, optional: Bool) -> some View {
        let value = input.wrappedValue
        if optional || value.resourceBackend != nil {
            Picker(studioText(optional ? "默认后端" : "后端"), selection: input.backendMode) {
                if optional { Text(studioText("未配置")).tag(BackendMode.none) }
                Text("Service").tag(BackendMode.service)
                if let resource = value.resourceBackend { Text(resource.title).tag(BackendMode.resource) }
            }
        }
        if value.backendMode == .service {
            let ports = services.first { $0.reference.name == value.service.trimmed }?.servicePorts ?? []
            HStack(alignment: .top, spacing: 12) {
                field(studioText("后端 Service"), text: input.service, prompt: "storefront-api") {
                    if !services.isEmpty {
                        Menu(studioText("选择")) {
                            ForEach(services) { service in
                                Button(service.reference.name) {
                                    if input.service.wrappedValue != service.reference.name {
                                        input.service.wrappedValue = service.reference.name
                                        input.port.wrappedValue = ""
                                    }
                                }
                            }
                        }.fixedSize()
                    }
                }
                field(studioText("Service 端口"), text: input.port, prompt: "8080 / http") {
                    if !ports.isEmpty {
                        Menu(studioText("选择")) {
                            ForEach(Array(Set(ports)).sorted(), id: \.self) { port in
                                Button(port) { input.port.wrappedValue = port }
                            }
                        }.fixedSize()
                    }
                }
            }
        }
    }

    private func field(_ title: String, hint: String? = nil, text: Binding<String>, prompt: String) -> some View {
        field(title, hint: hint, text: text, prompt: prompt) { EmptyView() }
    }

    private func field<Trailing: View>(_ title: String, hint: String? = nil, text: Binding<String>, prompt: String,
                                      @ViewBuilder trailing: () -> Trailing) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
            HStack(spacing: 6) {
                TextField(title, text: text, prompt: Text(prompt))
                    .labelsHidden().textFieldStyle(.roundedBorder).font(.body.monospaced())
                trailing()
            }
            if let hint { Text(hint).font(.caption).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func open(_ subject: Subject) {
        state.issue = nil
        state.input = Input(subject, configuration: configuration)
    }

    private func closeEditor() {
        state.input = nil
        state.issue = nil
    }

    private func stage(_ update: (inout IngressDraft) throws -> Void) {
        guard editable else { return }
        do {
            var updated = draft
            try update(&updated)
            draft = updated
            closeEditor()
        } catch {
            state.issue = error.localizedDescription
        }
    }

    private func commit(_ input: Input, to draft: inout IngressDraft) throws {
        switch input.subject {
        case .rule(let rule):
            guard let backend = try input.backend() else {
                throw DesktopReadError(studioText("请选择路由的后端。"))
            }
            try draft.setRule(rule, host: input.host, path: input.path, type: input.type, backend: backend)
        case .controller:
            try draft.setController(className: input.controller, defaultBackend: input.backend())
        case .tls(let binding):
            try draft.setTLS(binding, hosts: input.hosts, secret: input.secret)
        }
    }
}
