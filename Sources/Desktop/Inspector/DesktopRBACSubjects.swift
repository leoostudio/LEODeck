import SwiftUI

struct DesktopRolePaths: View {
    let workspace: DesktopWorkspace
    let rules: [String]
    let grants: [DesktopRBACDetails.Grant]
    @State private var selectedRule: String?

    var body: some View {
        DisclosureGroup(studioText("核对规则与可见主体")) {
            VStack(alignment: .leading, spacing: 6) {
                if !rules.isEmpty {
                    Picker(studioText("授权规则"), selection: $selectedRule) {
                        Text(studioText("全部")).tag(String?.none)
                        ForEach(Set(rules).sorted(), id: \.self) { value in Text(value).tag(Optional(value)) }
                    }
                    if let selectedRule, rules.contains(selectedRule) {
                        Text(selectedRule).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
                Text(studioText("绑定引用整个角色。请按规则范围核对主体，不凭绑定推断实际权限。"))
                    .font(.caption).foregroundStyle(.secondary)
                ForEach([DesktopResourceKind.rolebindings, .clusterrolebindings], id: \.self) { kind in
                    let paths = grants.filter { $0.binding.kind == kind }
                    if !paths.isEmpty {
                        Text(kind.title).font(.caption.bold())
                        ForEach(Array(paths.enumerated()), id: \.offset) { _, path in
                            Button {
                                workspace.openRBACSubjects(path.subject)
                            } label: {
                                let scope = path.binding.namespace.isEmpty ? studioText("集群级") : path.binding.namespace
                                Text(scope + " / " + path.binding.name + " → " + path.subject.title)
                                    .font(.callout).multilineTextAlignment(.leading)
                            }.buttonStyle(.link)
                        }
                    }
                }
            }
        }
        .onChange(of: rules) { _, values in
            if let selectedRule, !values.contains(selectedRule) { self.selectedRule = nil }
        }
    }
}

struct DesktopRBACSubjects: View {
    @ObservedObject var workspace: DesktopWorkspace
    let request: DesktopRBACSubjectRequest
    @State private var grants: [DesktopRBACDetails.Grant] = []
    @State private var issues: [String] = []
    @State private var permissionIssues: [String] = []
    @State private var loading = true
    @State private var search = ""
    @State private var subject: DesktopRBACSubject?
    @State private var showCheck = false
    @Environment(\.colorScheme) private var scheme

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    private var guide: DesktopInspectorGuidance {
        .init(title: studioText("选择 RBAC 主体"), icon: "person.2",
              what: studioText("RBAC 主体是接收集群权限的用户、组或服务账户。"),
              can: studioText("追溯可见的角色绑定，也可以检查指定资源上的权限。"),
              start: studioText("选一个主体查看授权，或点「检查权限」。"))
    }

    private var allSubjects: Set<DesktopRBACSubject> {
        var values = Set(grants.map(\.subject))
        if let selected = request.selected { values.insert(selected) }
        return values
    }

    private var subjects: [DesktopRBACSubject] {
        let query = search.trimmed
        return allSubjects.filter { query.isEmpty || $0.title.localizedStandardContains(query) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private var guidanceState: DesktopInspectorGuidanceState {
        if loading { return .loading }
        if !allSubjects.isEmpty { return subjects.isEmpty ? .filtered : .ready }
        let diagnostic = issues.joined(separator: "\n")
        if !permissionIssues.isEmpty { return .permissionDenied(diagnostic) }
        if !issues.isEmpty { return .unavailable(diagnostic) }
        return .empty
    }

    private var subjectGrants: [DesktopRBACDetails.Grant] {
        grants.filter { $0.subject == subject }.sorted { lhs, rhs in
            (lhs.binding.namespace, lhs.binding.name) < (rhs.binding.namespace, rhs.binding.name)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button { workspace.closeRBACSubjects() } label: {
                    Label(studioText("返回资源列表"), systemImage: "chevron.left")
                }
                Text(studioText("RBAC 主体")).font(.title2.bold())
                Spacer()
                Button(studioText("检查权限")) { showCheck = true }
                    .accessibilityIdentifier("desktopRBACCheck")
            }
            Label(request.connection.context.name + " / " + request.namespace.title, systemImage: "server.rack")
                .font(.caption.monospaced()).foregroundStyle(palette.reference)
            Divider()
            if !allSubjects.isEmpty {
                ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                    StudioStatusLabel(.init(title: issue, severity: .attention)).lineLimit(2).help(issue)
                }
            }
            HSplitView {
                VStack(spacing: 6) {
                    TextField(studioText("查找主体"), text: $search).textFieldStyle(.roundedBorder)
                    List(subjects, selection: $subject) { item in
                        Text(item.title).tag(item).accessibilityIdentifier("desktopRBACSubjectRow")
                    }
                }
                .frame(minWidth: 130, idealWidth: 210)
                subjectDetail.frame(minWidth: 180)
            }
        }
        .padding(16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopRBACSubjects")
        .onAppear {
            subject = request.selected
            if request.checkResource != nil { showCheck = true }
        }
        .task(id: workspace.revision) {
            loading = true
            defer { if !Task.isCancelled { loading = false } }
            do {
                let result = try await DesktopRBACDetails.grants(in: request.connection, namespace: request.namespace)
                guard !Task.isCancelled, workspace.rbacSubjectRequest == request else { return }
                grants = result.grants
                issues = result.issues
                permissionIssues = result.permissionIssues
            } catch {
                guard !Task.isCancelled, workspace.rbacSubjectRequest == request else { return }
                grants = []
                issues = [error.localizedDescription]
                permissionIssues = (error as? DesktopReadError)?.accessDenial == .forbidden ? issues : []
            }
        }
        .sheet(isPresented: $showCheck) {
            DesktopRBACCheck(workspace: workspace, request: request, subject: subject)
        }
    }

    @ViewBuilder private var subjectDetail: some View {
        if let subject, subjects.contains(subject) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Label(subject.title, systemImage: "person.crop.circle")
                        .font(.headline).foregroundStyle(palette.reference)
                    Text(studioText("可见的授权来源")).font(.caption).foregroundStyle(.secondary)
                    if workspace.shows(.aiAssistant) {
                        let cluster = subjectGrants.count { $0.binding.kind == .clusterrolebindings }
                        DesktopLocalGuide(label: studioText("核对授权范围"), lines: [
                            studioText("命名空间绑定 \(subjectGrants.count - cluster) · 集群级绑定 \(cluster)"),
                            studioText("同名主体按类型和命名空间区分。未看到绑定不等于拒绝，组成员还需核实。")
                        ])
                    }
                    if subjectGrants.isEmpty { Text(studioText("没有可见的授权绑定")).foregroundStyle(.secondary) }
                    ForEach(subjectGrants) { grant in
                        VStack(alignment: .leading, spacing: 4) {
                            grantStep(studioText("授权绑定"), icon: "link", tint: palette.reference, resource: grant.binding)
                            grantStep(studioText("绑定的角色"), icon: "key", tint: palette.configuration, resource: grant.role)
                        }
                        Divider()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10)
            }
        } else {
            DesktopInspectorGuidanceView(guide: guide, state: guidanceState)
                .inspectorGuidancePlacement(for: guidanceState)
        }
    }

    private func grantStep(_ title: String, icon: String, tint: Color, resource: DesktopResourceReference?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(title, systemImage: icon).font(.caption.weight(.medium)).foregroundStyle(tint)
            if let resource {
                Button {
                    workspace.closeRBACSubjects()
                    workspace.navigate(to: resource, remember: true)
                } label: {
                    Text([resource.kind.title, resource.namespace, resource.name].filter { !$0.isEmpty }.joined(separator: " / "))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.link)
            } else {
                Text(studioText("无法识别角色引用")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct DesktopRBACCheck: View {
    @ObservedObject var workspace: DesktopWorkspace
    let request: DesktopRBACSubjectRequest
    let subject: DesktopRBACSubject?
    @Environment(\.dismiss) private var dismiss
    @State private var selfCheck = false
    @State private var namespace = ""
    @State private var verb = "get"
    @State private var group = ""
    @State private var resource = "pods"
    @State private var subresource = ""
    @State private var name = ""
    @State private var groups = ""
    @State private var task: Task<Void, Never>?
    @State private var outcome: (status: StudioStatus, detail: String)?
    @State private var checking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(studioText("检查权限")).font(.headline)
                Spacer()
                if workspace.shows(.aiAssistant) {
                    DesktopLocalGuide(label: studioText("核对查询条件"), lines: [
                        selfCheck || subject == nil ? studioText("检查当前凭据") : subject?.title ?? "—",
                        [namespace, verb, group, resource].filter { !$0.isEmpty }.joined(separator: " · "),
                        studioText("结论只适用于本次身份和动作。无法核实不表示权限被拒绝。")
                    ])
                }
            }
            LabeledContent("Context", value: request.connection.context.name)
            if let subject {
                Toggle(studioText("检查当前凭据"), isOn: $selfCheck)
                if !selfCheck { Text(subject.title).foregroundStyle(.secondary) }
            }
            Form {
                TextField("Namespace", text: $namespace, prompt: Text(studioText("留空表示无命名空间限定")))
                TextField(studioText("动词"), text: $verb)
                TextField("API Group", text: $group, prompt: Text("core"))
                TextField(studioText("资源"), text: $resource)
                TextField(studioText("子资源"), text: $subresource, prompt: Text("logs"))
                TextField(studioText("资源名称"), text: $name)
                if !selfCheck, subject?.kind == .user {
                    TextField(studioText("组（以逗号分隔）"), text: $groups)
                    Text(studioText("检查使用所填组，不会自动发现用户组。")).font(.caption).foregroundStyle(.secondary)
                }
            }
            .disabled(checking)
            if let outcome {
                StudioStatusLabel(outcome.status, prominent: true).accessibilityIdentifier("desktopRBACVerdict")
                if !outcome.detail.isEmpty {
                    ScrollView { Text(outcome.detail).textSelection(.enabled) }.frame(maxHeight: 92)
                }
            }
            HStack {
                Spacer()
                if checking { ProgressView().controlSize(.small) }
                Button(studioText("完成")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(studioText("查询"), action: check)
                    .keyboardShortcut(.defaultAction)
                    .disabled(checking || verb.trimmed.isEmpty || resource.trimmed.isEmpty ||
                        (!namespace.trimmed.isEmpty && !DesktopWorkspace.validNamespace(namespace.trimmed)))
                    .accessibilityIdentifier("desktopRBACSubmit")
            }
        }
        .padding(20).frame(width: 500)
        .onAppear {
            if let target = request.checkResource {
                namespace = target.namespace
                resource = target.kind.resourcePlural
                group = target.kind.apiGroup
                name = target.name
            } else if case .named(let value) = request.namespace {
                namespace = value
            }
        }
        .onChange(of: [namespace, verb, group, resource, subresource, name, groups, String(selfCheck)]) { _, _ in
            task?.cancel()
            outcome = nil
        }
        .onDisappear { task?.cancel() }
    }

    private func check() {
        guard workspace.rbacSubjectRequest == request else { return }
        checking = true
        outcome = nil
        task = Task {
            defer { checking = false }
            do {
                let result = try await DesktopRBACDetails.check(connection: request.connection,
                    subject: selfCheck ? nil : subject, namespace: namespace.trimmed, verb: verb.trimmed,
                    group: group.trimmed, resource: resource.trimmed, subresource: subresource.trimmed, name: name.trimmed,
                    extraGroups: groups.split(separator: ",").map { String($0).trimmed }.filter { !$0.isEmpty })
                guard !Task.isCancelled, workspace.rbacSubjectRequest == request else { return }
                switch result {
                case .allowed(let reason): outcome = (.init(title: studioText("允许"), severity: .healthy), reason)
                case .denied(let reason): outcome = (.init(title: studioText("拒绝"), severity: .failure), reason)
                case .unknown(let reason): outcome = (.init(title: studioText("当前凭据无法核实"), severity: .neutral), reason)
                }
            } catch {
                guard !Task.isCancelled, workspace.rbacSubjectRequest == request else { return }
                outcome = (.init(title: studioText("当前凭据无法核实"), severity: .neutral), error.localizedDescription)
            }
        }
    }
}
