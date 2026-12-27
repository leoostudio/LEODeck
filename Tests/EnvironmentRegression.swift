import Foundation

extension MaintenanceSmoke {
    static func verifyQuickStart(in root: URL) async throws {
        let suite = "LEODeckTests.quickStart.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { fatalError("Could not create isolated preferences") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let fresh = EnvironmentFiles(directory: root.appendingPathComponent("quick-start-new"))
        check(fresh.claimAutomaticQuickStart(defaults: defaults), "a fresh profile gets the quick start")
        check(!fresh.claimAutomaticQuickStart(defaults: defaults), "closing the guide before setup still consumes the automatic offer")
        _ = WorkbenchModel(files: fresh)
        check(FileManager.default.fileExists(atPath: fresh.settings.path), "initializing the model writes the new profile")
        let legacy = EnvironmentFiles(directory: root.appendingPathComponent("quick-start-existing"))
        try legacy.save(Preferences())
        defaults.removePersistentDomain(forName: suite)
        check(!legacy.claimAutomaticQuickStart(defaults: defaults), "an upgrade with old settings and no marker skips the guide")

        let stub = root.appendingPathComponent("quick-start-kubectl")
        let script = #"""
        #!/bin/sh
        [ "$1" = --context ] && [ "$2" = test ] && [ "$4" = --kubeconfig ] && [ "$5" = "$KUBECONFIG" ] &&
            [ "$6" = --namespace ] && [ "$8" = get ] && [ "$9" = pods ] && [ "${10}" = -o ] && [ "${11}" = name ] || exit 3
        case "$7" in
          empty) exit 0 ;;
          populated) printf 'pod/one\npod/two\n'; exit 0 ;;
          partial) printf 'pod/one\n'; printf 'Error from server (Forbidden)\n' >&2 ;;
          unexpected) printf 'not a pod response\n'; exit 0 ;;
          private) printf 'Error from server (Forbidden)\n' >&2 ;;
          expired) printf 'Error from server (Unauthorized)\n' >&2 ;;
          unreachable) printf 'Unable to connect to the server: connection refused\n' >&2 ;;
        esac
        exit 1
        """#
        try Data(script.utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
        let context = KubernetesContext(name: "test", context: .init(cluster: "test", user: "test", namespace: nil))
        let connection = KubernetesConnection(context: context, executable: stub.path, environment: [:],
                                              kubeconfigSnapshot: root.appendingPathComponent("quick-start-kubeconfig"))
        for (namespace, expected) in [("empty", CommandHistory.Diagnosis.success), ("private", .permission),
                                      ("expired", .authentication), ("unreachable", .connection)] {
            let result = try await DesktopResourceReader.checkPodAccess(in: connection, namespace: namespace)
            check(result == expected, "quick-start validation uses the selected snapshot and namespace: \(namespace)")
        }
        let cases: [(String, CommandHistory.Diagnosis, Int?)] = [
            ("empty", .success, 0), ("populated", .success, 2), ("unexpected", .success, nil),
            ("partial", .permission, nil), ("private", .permission, nil),
            ("expired", .authentication, nil), ("unreachable", .connection, nil)
        ]
        for (name, expected, count) in cases {
            let result = try await DesktopResourceReader.podAccessResult(in: connection, namespace: name)
            check(result.diagnosis == expected && result.count == count,
                  "quick-start only counts a complete authorized Pod list: \(name)")
        }
        print("PASS quick-start distinguishes empty, populated, unauthorized, partial and unavailable Pod inventories")
    }

    static func verifyDefaultNamespace() throws {
        let context = KubernetesContext(name: "prod", context: .init(cluster: "prod", user: "fixture", namespace: "platform-system"))
        let kubeconfig = "/fixture/config"
        let scope = DesktopContextKey(context, kubeconfig: kubeconfig)
        var preferences = Preferences()
        preferences.namespaces[context.name] = "debug"
        check(preferences.workspaceNamespace(for: context, scope: scope).source == .menuBar, "legacy menu choice is inherited")
        preferences.contextSettings = [scope: .init(defaultNamespace: "observability")]
        preferences = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(preferences))
        check(preferences.workspaceNamespace(for: context, scope: scope).name == "observability",
              "new workbench uses the saved environment default ahead of the menu choice")
        check(preferences.menuBarNamespace(for: context, scope: scope).name == "debug", "explicit menu choice wins for quick actions")
        check(preferences.menuBarNamespace(for: context, scope: scope).source == .menuBar,
              "saved menu choice without session provenance is previous selection")
        preferences.namespaces[context.name] = nil
        check(preferences.menuBarNamespace(for: context, scope: scope).name == "observability", "menu reset uses the environment default")
        let manual = MenuBarNamespaceSelection(scope: scope, namespace: "observability", source: .manual)
        check(preferences.menuBarNamespace(for: context, scope: scope, selection: manual).source == .environment,
              "cleared override keeps its default provenance even when the namespace string matches")
        preferences.namespaces[context.name] = "observability"
        check(preferences.menuBarNamespace(for: context, scope: scope, selection: manual).source == .manual,
              "explicitly choosing an identical value changes the reported source")
        let otherScope = DesktopContextKey(context, kubeconfig: "/fixture/other")
        check(preferences.menuBarNamespace(for: context, scope: otherScope, selection: manual).source == .menuBar,
              "session provenance is bound to the kubeconfig and context")
        preferences.namespaces[context.name] = nil
        check(preferences.workspaceNamespace(for: context, scope: otherScope).source == .kubeconfig,
              "a same-named context from another kubeconfig does not inherit the environment default")
        preferences.contextSettings?[scope]?.defaultNamespace = nil
        check(preferences.menuBarNamespace(for: context, scope: scope).name == "platform-system", "clearing the override restores kubeconfig")
        var unconfigured = context
        unconfigured.context.namespace = nil
        check(preferences.workspaceNamespace(for: unconfigured, scope: scope).source == .fallback, "unset kubeconfig uses the built-in fallback")
        print("PASS default namespace precedence, persistence and kubeconfig isolation")
    }

    static func verifyMenuBarColors() {
        let context = KubernetesContext(name: "prod", context: .init(cluster: "prod", user: "fixture", namespace: "payments"))
        let scope = DesktopContextKey(context, kubeconfig: "/fixture/source")
        let config = KubernetesConfig(contexts: [context], currentContext: context.name, preferenceScopes: [context.name: scope])
        var preferences = Preferences()
        preferences.menuBar = MenuBarSettings()
        func presentation() -> MenuBarPresentation {
            MenuBarPresentation(preferences: preferences, config: config, kubeconfig: "/fixture/merged")
        }
        check(presentation().markerColor == nil, "an unstyled context has no menu bar marker")
        preferences.contextSettings = [scope: .init(displayName: "Production", appearance: .init(color: .red),
                                                   namespaceAppearances: ["payments": .init(color: .amber)])]
        let original = presentation()
        check(original.title.hasPrefix("Production") && original.markerColor == .red, "context color accompanies its alias")
        preferences.contextSettings?[scope]?.appearance?.color = .green
        check(presentation().title == original.title && presentation() != original && presentation().markerColor == .green,
              "color-only changes update the menu bar without changing the title")
        preferences.menuBar?.fields = [.namespace]
        check(presentation().markerColor == .amber, "a namespace-only menu bar follows its color override")
        preferences.rememberNamespace("reports", in: scope)
        check(presentation().markerColor == .green, "switching to an unstyled namespace restores the inherited color")
        preferences.menuBar?.fields = [.awsProfile]
        check(presentation().markerColor == nil, "hiding both scope fields also hides the marker")
        print("PASS menu bar environment colors and namespace overrides")
    }

    static func verifyPreferences(in root: URL) throws {
        check(StudioLanguage.system.resolved(preferredLanguages: ["fr-FR", "zh-CN", "en-US"]) == .simplifiedChinese,
              "system language follows supported preference order")
        check(StudioLanguage.system.resolved(preferredLanguages: ["en-US", "zh-CN"]) == .english,
              "English system language wins when preferred")
        check(StudioLanguage.english.resolved(preferredLanguages: ["zh-CN"]) == .english, "explicit language overrides system")
        check(StudioTranslations.lookup("滚动重启", language: .english) == "Rolling Restart", "bundled English translation")
        check(StudioTranslations.lookup("滚动重启", language: .simplifiedChinese) == "滚动重启", "Chinese translation")
        check(studioText("协议", language: .english) == "Protocol"
              && studioText("环境颜色：\("Green")", language: .english) == "Environment color: Green"
              && studioText("Context：\("test") · \("Green")，Namespace：\("qa") · \("Blue")", language: .english)
                  == "Context: test · Green, Namespace: qa · Blue", "English Service protocol and scope accessibility labels")
        check(studioText("本机端口 \(8800) 已被 \(DeckBrand.name) 的端口转发占用。") == "本机端口 8800 已被 LEO Deck 的端口转发占用。",
              "localized interpolation retains parameters")

        let files = EnvironmentFiles(directory: root.appendingPathComponent("legacy", isDirectory: true))
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Preferences())) as! [String: Any]
        legacy["javaHome"] = "/fixture/legacy-jdk"
        legacy["awsProfile"] = "keep-profile"
        legacy["awsExecutable"] = "/fixture/aws executable"
        legacy["kubeconfig"] = "~/.kube/team alpha:/fixture/team,beta"
        legacy["menuBar"] = ["fields": ["java", "awsProfile"], "environmentNames": ["qa": "Keep Alias"]]
        try JSONSerialization.data(withJSONObject: legacy).write(to: files.settings)
        let migrated = try files.load()
        check(migrated.menuBar?.fields == [.awsProfile] && migrated.menuBar?.environmentNames["qa"] == "Keep Alias",
              "legacy Java status field is ignored without losing other fields")
        check(migrated.awsSettings.defaultProfile == "keep-profile", "legacy AWS profile retained")
        let model = WorkbenchModel(files: files)
        let savedAWS = try files.load().awsIntegration
        check(savedAWS?.defaultProfile == "keep-profile" && savedAWS?.executable == "/fixture/aws executable",
              "legacy AWS profile and executable are migrated into the integration")
        check(model.quickActions.groups.flatMap(\.items).count == 6 && model.podLogColor == .level,
              "existing preferences receive shortcut and log defaults")
        let console = try JSONDecoder().decode(QuickAction.self, from: Data(#"{"sessions":{}}"#.utf8))
        let icons = try JSONDecoder().decode([DesktopScopeIcon].self, from: Data(#"["square.grid.2x2","folder"]"#.utf8))
        check(console == .sessions && console.decoration.title == studioText("控制台") && icons == [.grid, .folder],
              "the Console rename and new namespace icon keep saved shortcuts and explicit grid icons readable")
        check(model.desktopSearchShortcut == .doubleShift, "existing preferences default to double Shift search")
        check(model.setDesktopSearchShortcut(.disabled), "the additional search shortcut can be disabled")
        check(WorkbenchModel(files: files).desktopSearchShortcut == .disabled,
              "the disabled search shortcut survives reloading preferences")
        check(model.setDesktopSearchShortcut(.doubleShift), "the default search shortcut can be restored")
        var layout = model.quickActions
        let source = layout.groups[0].id
        let logs = layout.groups[0].items[1].id
        let pods = layout.groups[0].items[0].id
        layout.move(logs, to: source, before: pods)
        check(layout.groups[0].items.first?.id == logs, "items can be reordered")
        let extra = QuickActionGroup(name: "Fixture Group")
        layout.groups.append(extra)
        layout.move(logs, to: extra.id)
        layout.moveGroup(extra.id, before: source)
        layout.groups[0].items[0].logRange = .fifteenMinutes
        layout.groups[0].items.append(QuickActionItem(action: console))
        layout.columns = 1
        check(layout.groups[0].items.first?.id == logs, "a cross-group move retains item identity")
        check(model.saveQuickActions(layout), "layout saves")
        model.setPodLogColor(.plain)
        let reloaded = try files.load()
        check(reloaded.quickActions == layout && reloaded.podLogColor == .plain
            && WorkbenchModel(files: files).podLogColor == .plain, "layout options and explicit log settings round trip")
        let script = try String(contentsOf: files.shellScript, encoding: .utf8)
        let saved = try String(contentsOf: files.settings, encoding: .utf8)
        check(!script.contains("JAVA_HOME") && !saved.contains("javaHome"), "managed Java integration is removed")

        let originalPaths = ["~/.kube/team alpha", "/fixture/team,beta"]
        check(Toolchain.kubeconfigPaths(migrated.kubeconfig) == originalPaths,
              "legacy kubeconfig paths can be shown on separate lines")
        check(model.tools.kubeconfig == originalPaths.map(Toolchain.expand).joined(separator: ":"),
              "legacy kubeconfig paths still reach kubectl in order")
        let edited = "  /fixture/team,beta\r\n\r\n ~/.kube/team alpha  : /fixture/extra"
        let editedPaths = ["/fixture/team,beta", "~/.kube/team alpha", "/fixture/extra"]
        check(model.saveToolPaths(kubectl: "/usr/bin/false", kubeconfig: edited),
              "multiline kubeconfig paths save successfully")
        let savedPaths = try files.load()
        check(savedPaths.kubeconfig == editedPaths.joined(separator: ":"),
              "paths retain their order and ignore blank lines and surrounding spaces")
        check(model.tools.environment["KUBECONFIG"] == editedPaths.map(Toolchain.expand).joined(separator: ":"),
              "multiline settings become a colon-separated KUBECONFIG with expanded home paths")
    }

    static func verifyAWSIsolation(in root: URL) async throws {
        let directory = root.appendingPathComponent("authentication", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let files = EnvironmentFiles(directory: directory)
        let kubeconfig = directory.appendingPathComponent("mixed kubeconfig.json")
        let kubectl = directory.appendingPathComponent("test kubectl")
        let awsDirectory = directory.appendingPathComponent("AWS CLI bin", isDirectory: true)
        try FileManager.default.createDirectory(at: awsDirectory, withIntermediateDirectories: true)
        let aws = awsDirectory.appendingPathComponent("aws")
        let started = directory.appendingPathComponent("profiles-started")
        let proceed = directory.appendingPathComponent("profiles-proceed")

        func executable(_ text: String, at url: URL) throws {
            try Data(text.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }

        func writeKubeconfig(remoteServer: String) throws {
            let users: [[String: Any]] = [
                ["name": "local", "user": [:]],
                ["name": "eks", "user": ["exec": ["command": "/usr/local/bin/aws", "args": ["eks", "get-token"]]]],
                ["name": "fixed", "user": ["exec": ["command": "aws", "args": ["--profile=pinned", "eks", "get-token"],
                                                      "env": [["name": "AWS_PROFILE", "value": "ignored"]]]]],
                ["name": "oidc", "user": ["exec": ["command": "credential-wrapper", "args": ["login"]]]]
            ]
            let entries = [("local", "local-api", "local"), ("eks alias", "remote-api", "eks"), ("fixed", "remote-api", "fixed"),
                           ("oidc", "arn:aws:eks:region:account:cluster/unrelated", "oidc")]
            let contexts = entries.map { name, cluster, user in
                ["name": name, "context": ["cluster": cluster, "user": user, "namespace": "dev"]] as [String: Any]
            }
            let clusters = [
                ["name": "local-api", "cluster": ["server": "https://local.example.invalid"]],
                ["name": "remote-api", "cluster": ["server": remoteServer]],
                ["name": "arn:aws:eks:region:account:cluster/unrelated",
                 "cluster": ["server": "https://oidc.example.invalid"]]
            ]
            let document: [String: Any] = ["current-context": "local", "contexts": contexts, "users": users,
                                           "clusters": clusters]
            try JSONSerialization.data(withJSONObject: document).write(to: kubeconfig, options: .atomic)
        }
        try writeKubeconfig(remoteServer: "https://cluster.example.invalid")
        try executable("""
        #!/bin/sh
        if [ "$1 $2" = 'config view' ]; then exec /bin/cat "$KUBECONFIG"; fi
        case " $* " in
          *' get namespaces '*) printf 'default\\ndev\\n';;
          *' get pod '*) printf 'pod/fixture-worker\\n';;
          *) exit 1;;
        esac
        """ + "\n", at: kubectl)
        var legacy = Preferences()
        legacy.kubeconfig = kubeconfig.path
        legacy.kubectlExecutable = kubectl.path
        legacy.awsProfile = "legacy"
        legacy.awsExecutable = aws.path
        try files.save(legacy)
        let model = WorkbenchModel(files: files)

        await model.refresh()
        check(model.kubeconfigIssue == nil && model.contexts.count == 4 && model.awsExecutable == nil,
              "ordinary and AWS contexts are discovered even with a missing AWS CLI")
        let local = model.activeContext!
        let localConnection = model.connection(for: local)!
        check(model.activeAWSAuthentication == nil && localConnection.environment == model.tools.environment,
              "ordinary context preserves the base environment with a legacy AWS profile configured")
        await model.refreshNamespaces()
        check(model.namespaces == ["default", "dev"], "namespace discovery works with the AWS CLI absent")
        let resources = try await model.resourceNames(.pod, in: model.kubernetesLookupScope!)
        check(resources == ["fixture-worker"], "resource lookup works with the AWS CLI absent")
        check(!localConnection.terminalCommand(["get", "pods"], namespace: "dev").contains("AWS_PROFILE"),
              "ordinary external terminal command preserves the user's shell credentials")

        let eks = model.contexts.first { $0.name == "eks alias" }!
        let pinned = model.contexts.first { $0.name == "fixed" }!
        let wrapper = model.contexts.first { $0.name == "oidc" }!
        check(model.connection(for: eks) == nil, "discovered exec configurations require approval before connecting")
        for request in model.pendingKubeconfigTrust { await model.approveKubeconfigTrust(request) }
        check(model.awsAuthentication(for: eks)?.profile == "legacy" && model.awsAuthentication(for: wrapper) == nil,
              "AWS authentication follows the exec plugin, including aliased contexts, rather than the cluster name")
        check(model.awsAuthentication(for: pinned)?.pinnedProfile == "pinned", "an explicit exec argument wins over exec.env")
        check(model.awsLoginCommand(for: pinned) == "aws sso login --profile pinned",
              "SSO still works when the AWS CLI is available only on the external shell's PATH")
        let staleConnection = model.connection(for: eks)!
        try writeKubeconfig(remoteServer: "https://replacement.example.invalid")
        await model.refresh()
        check(model.connection(for: eks) != staleConnection, "a changed API server invalidates the old connection")
        check(model.connection(for: local) == localConnection, "ordinary connection is stable when another API server changes")
        for request in model.pendingKubeconfigTrust { await model.approveKubeconfigTrust(request) }

        try executable("""
        #!/bin/sh
        if [ "$1 $2" = 'sso login' ]; then printf '%s' "$4"; exit; fi
        if [ "$1 $2" = 'sts get-caller-identity' ]; then printf '{"Account":"fixture"}'; exit; fi
        [ "$1 $2" = 'configure list-profiles' ] || exit 1
        /usr/bin/touch \(Shell.quote(started.path))
        until [ -e \(Shell.quote(proceed.path)) ]; do /bin/sleep 0.05; done
        printf 'prod\\ndev\\nprod\\n'
        """ + "\n", at: aws)
        let discovery = Task { await model.refreshAWSProfiles() }
        try await wait { FileManager.default.fileExists(atPath: started.path) }
        await model.refresh()
        check(model.loadingAWSProfiles && model.kubeconfigIssue == nil && model.connection(for: local) == localConnection,
              "Kubernetes discovery completes while AWS profile discovery is blocked")
        try Data().write(to: proceed)
        await discovery.value
        check(model.profiles == ["dev", "prod"], "AWS profiles are discovered independently")

        model.selectAWSProfile(.named("dev"), for: eks)
        let awsConnection = model.connection(for: eks)!
        check(awsConnection.environment["AWS_PROFILE"] == "dev", "per-context profile reaches kubectl")
        let firstSearchDirectory = awsConnection.environment["PATH"]?.split(separator: ":").first.map {
            URL(fileURLWithPath: String($0)).resolvingSymlinksInPath().path
        }
        check(firstSearchDirectory == awsDirectory.resolvingSymlinksInPath().path,
              "AWS CLI lookup directory is scoped to AWS connections")
        check(model.connection(for: local) == localConnection, "changing an AWS profile leaves the ordinary connection intact")
        let loginCommand = model.awsLoginCommand(for: pinned)
        check(loginCommand != nil, "AWS SSO login is available when the integration is enabled")
        let login = Command(executable: "/bin/zsh", arguments: ["-f", "-c", loginCommand ?? ""], environment: [:])
        let loginResult = try await CommandRunner.runInMemory(login)
        check(loginResult.succeeded && String(decoding: loginResult.stdout, as: UTF8.self) == "pinned",
              "the external SSO command uses the configured CLI and kubeconfig's pinned profile")
        model.selectContext(eks)
        check(model.awsLoginCommand(for: eks)?.hasSuffix("sso login --profile dev") == true
              && model.command(for: .identity)?.arguments.suffix(2) == ["--profile", "dev"],
              "SSO and STS use the selected context profile")
        func terminalProfiles(managed: Bool = false) async throws -> String {
            let script = "source " + Shell.quote(files.shellScript.path) + #"; printf '%s|%s' "${AWS_PROFILE-}" "${AWS_DEFAULT_PROFILE-}""#
            var environment = ["AWS_PROFILE": "terminal-profile", "AWS_DEFAULT_PROFILE": "terminal-default"]
            if managed { environment["LEODECK_MANAGED_TERMINAL"] = "1" }
            let command = Command(executable: "/bin/zsh", arguments: ["-f", "-c", script], environment: environment)
            let result = try await CommandRunner.runInMemory(command)
            check(result.succeeded, "desktop zsh integration starts")
            return String(decoding: result.stdout, as: UTF8.self)
        }
        let scopedProfiles = try await terminalProfiles()
        check(scopedProfiles == "dev|", "external zsh integration follows the AWS context")
        let managedProfiles = try await terminalProfiles(managed: true)
        check(managedProfiles == "terminal-profile|terminal-default", "embedded terminal avoids sourcing the global context")
        model.run(.identity)
        try await wait { model.output?.finished == true }
        check(model.output?.result?.succeeded == true && model.output?.scope == "dev", "identity uses the active AWS profile")
        model.selectAWSProfile(.named("prod"), for: eks)
        check(model.output == nil, "switching profiles clears an identity result from the previous account")
        model.run(.identity)
        check(model.output?.scope == "prod", "a new identity lookup uses the replacement profile")
        model.selectContext(local)
        check(model.output == nil, "switching to a different credential chain cancels pending identity output")
        let localProfiles = try await terminalProfiles()
        check(localProfiles == "terminal-profile|terminal-default", "switching to an ordinary context preserves shell credentials")

        model.selectAWSProfile(.credentialChain, for: eks)
        check(model.awsAuthentication(for: eks)?.selectedProfile == nil
              && model.connection(for: eks)?.environment["AWS_PROFILE"] == model.tools.environment["AWS_PROFILE"],
              "explicit use of the local chain overrides the integration default")
        check(model.saveAWSContextSettings(.init(explicitlyEnabled: true, profile: .named("wrapper profile")), for: wrapper),
              "custom exec scripts can opt into AWS integration")
        let reloaded = WorkbenchModel(files: files)
        await reloaded.refresh()
        check(reloaded.awsAuthentication(for: wrapper)?.profile == "wrapper profile"
              && reloaded.awsAuthentication(for: eks)?.selection == .credentialChain,
              "per-context profile and custom integration settings persist")
        let freshFiles = EnvironmentFiles(directory: root.appendingPathComponent("aws-switch-fresh"))
        check(!WorkbenchModel(files: freshFiles).preferences.awsSettings.isEnabled,
              "a fresh installation starts with AWS authentication disabled")
        model.selectContext(eks)
        model.run(.identity)
        check(model.output?.query == .identity, "the enabled AWS integration offers the identity quick action")
        check(model.setAWSIntegrationEnabled(false) && model.awsAuthentication(for: eks) == nil
              && model.awsAuthentication(for: pinned) == nil && model.awsAuthentication(for: wrapper) == nil
              && model.connection(for: eks)?.environmentOverrides == .init()
              && model.preferences.terminalEnvironment == nil && model.output == nil
              && model.command(for: .identity) == nil
              && model.terminalCommand(.login, resource: "", container: "", number: "") == nil,
              "turning AWS authentication off clears identity output and disables the identity and SSO quick actions")
        let disabled = WorkbenchModel(files: files)
        await disabled.refresh()
        check(!disabled.preferences.awsSettings.isEnabled && disabled.awsAuthentication(for: wrapper) == nil,
              "the AWS switch persists across launches")
        let wrapperKey = model.contextScope(for: wrapper)
        check(model.setAWSIntegrationEnabled(true)
              && model.awsAuthentication(for: pinned)?.pinnedProfile == "pinned"
              && model.awsAuthentication(for: wrapper)?.profile == "wrapper profile"
              && model.awsAuthentication(for: local) == nil,
              "re-enabling restores configured profiles and continues to exclude non-AWS contexts")
        check(model.saveAWSIntegration(executable: aws.path, defaultProfile: "new-default",
                                       contextChanges: [wrapperKey: .init(explicitlyEnabled: true, profile: .integrationDefault)])
              && model.awsAuthentication(for: wrapper)?.profile == "new-default"
              && model.awsAuthentication(for: pinned)?.profile == "pinned",
              "a settings save applies both the integration default and the context selection while respecting pinned Profile")
        func failure(_ message: String) -> CommandResult {
            CommandResult(status: 1, stdout: Data(), stderr: Data(message.utf8), timedOut: false, truncated: false)
        }
        let unauthorized = failure("Unauthorized")
        check(!commandDiagnosis(unauthorized).contains("AWS") && AWSIntegration.diagnosis(unauthorized).contains("AWS"),
              "only AWS-specific authentication errors suggest AWS settings")
        check(commandDiagnosis(failure("exec: executable oidc-helper not found")) == studioText("找不到 kubeconfig 的凭据插件。请检查插件安装和 PATH。"),
              "a missing non-AWS exec plugin reports a plugin installation issue")
        check(commandDiagnosis(failure("token has expired")) == commandDiagnosis(unauthorized),
              "an expired non-AWS token receives the generic authentication hint")
        print("PASS kubeconfig discovery without AWS, isolated AWS profile lookup, context scope, migration and SSO")
    }

    static func verifyKindWithoutAWS(kubeconfig: String, in root: URL) async throws {
        let directory = root.appendingPathComponent("live-kind", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let files = EnvironmentFiles(directory: directory)
        var preferences = Preferences()
        preferences.kubeconfig = kubeconfig
        preferences.awsProfile = "legacy-profile-must-not-leak"
        let kubectl = Toolchain(preferences: preferences, files: files).kubectl!
        let wrapper = directory.appendingPathComponent("isolated-kubectl")
        let cache = directory.appendingPathComponent("cache").path
        try Data("#!/bin/sh\nexec \(Shell.quote(kubectl)) --cache-dir=\(Shell.quote(cache)) \"$@\"\n".utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        preferences.kubectlExecutable = wrapper.path
        try files.save(preferences)

        let model = WorkbenchModel(files: files)
        await model.refresh()
        check(model.awsExecutable == nil, "live test is running without AWS CLI")
        guard let context = model.activeContext, context.name.hasPrefix("kind-"), let connection = model.connection(for: context) else {
            throw DesktopReadError("Expected an isolated kind context in LEODECK_TEST_KIND_KUBECONFIG")
        }
        check(model.activeAWSAuthentication == nil && connection.environmentOverrides == .init(), "live kind context has no AWS integration")
        model.selectNamespace("kube-system")
        await model.refreshNamespaces()
        check(model.namespaces.contains("kube-system"), "live namespaces load in the workbench")
        let menuCommand = model.command(for: .pods)!
        let result = try await CommandRunner.runInMemory(menuCommand)
        check(result.succeeded, "menu-bar kubectl command reaches the live API server")
        let pods = try await DesktopResourceReader.list(.pods, in: connection, namespace: .named("kube-system"))
        guard let dns = pods.first(where: { $0.reference.name.hasPrefix("coredns-") }), let uid = dns.reference.uid else {
            throw DesktopReadError("No CoreDNS Pod available on the test kind cluster")
        }
        let logs = try await DesktopResourceReader.text(["logs", dns.reference.name, "--tail=4"], in: connection,
                                                         namespace: ["--namespace", "kube-system"])
        check(!logs.isEmpty, "real Pod logs are readable")

        let registry = MaintenanceSessions()
        defer { registry.stopAll() }
        let target = MaintenanceTarget(connection: connection, resource: dns.reference)
        let ports = ForwardPorts(local: "", remote: "9153", namedPorts: [])!
        let forward = try registry.start(target, uid: uid, ports: ports)
        try await wait { forward.state == .listening || forward.state.failed }
        guard let port = forward.boundPort else { throw DesktopReadError("Port forwarding did not bind") }
        let http = try await CommandRunner.runInMemory(Command(executable: "/usr/bin/curl",
            arguments: ["--fail", "--silent", "--max-time", "4", "http://127.0.0.1:\(port)/metrics"], environment: [:]))
        check(http.succeeded && String(decoding: http.stdout, as: UTF8.self).contains("process_cpu_seconds_total"),
              "port forwarding reaches the live CoreDNS endpoint")

        var shell = try DesktopLocalShell(under: directory)
        defer { shell.close() }
        try shell.synchronize(connection: connection, namespace: .named("kube-system"), readOnly: false)
        var output = ""
        let terminal = try DesktopPTY(shell: shell.command(environment: ["HOME": directory.path, "PATH": fixturePath]),
                                      workingDirectory: directory) { data in
            DispatchQueue.main.async { output += String(decoding: data, as: UTF8.self) }
        } didExit: { _ in }
        defer { terminal.stop() }
        terminal.send("kubectl get namespace kube-system -o name\r")
        try await wait { output.contains("namespace/kube-system\r\n") }
        print("PASS real kind cluster without AWS CLI: contexts, namespaces, Pods, logs, port forwarding and terminal")
    }
}
