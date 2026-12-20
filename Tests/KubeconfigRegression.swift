import Foundation

extension MaintenanceSmoke {
    static func verifyKubeconfigSecurity(in root: URL) async throws {
        let directory = root.appendingPathComponent("kubeconfig-security", isDirectory: true)
        let sources = directory.appendingPathComponent("sources", isDirectory: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        let credentialCommand = sources.appendingPathComponent("bin/credential-fixture")
        try FileManager.default.createDirectory(at: credentialCommand.deletingLastPathComponent(), withIntermediateDirectories: true)
        for file in [credentialCommand, sources.appendingPathComponent("ca.pem"), sources.appendingPathComponent("token")] {
            try Data().write(to: file)
        }
        let files = EnvironmentFiles(directory: directory.appendingPathComponent("preferences"))
        let primaryFile = sources.appendingPathComponent("primary.json")
        let additionalFile = sources.appendingPathComponent("additional.json")
        let combinedSources = primaryFile.path + ":" + additionalFile.path
        let kubectl = directory.appendingPathComponent("kubectl")
        let stub = """
        #!/bin/sh
        [ "$1 $2" = 'config view' ] || exit 99
        exec /bin/cat "$KUBECONFIG"

        """
        try Data(stub.utf8).write(to: kubectl)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: kubectl.path)

        func write(_ url: URL, server: String, pluginArgument: String, token: String = "fixture-value",
                   tlsServerName: String? = nil) throws {
            var cluster = ["server": server]
            cluster["tls-server-name"] = tlsServerName
            let config: [String: Any] = [
                "current-context": "ordinary",
                "contexts": [
                    ["name": "ordinary", "context": ["cluster": "fixture", "user": "ordinary"]],
                    ["name": "anonymous", "context": ["cluster": "fixture"]],
                    ["name": "plugin", "context": ["cluster": "plugin-api", "user": "plugin"]],
                    ["name": "missing", "context": ["cluster": "missing", "user": "ordinary"]],
                ],
                "clusters": [
                    ["name": "fixture", "cluster": cluster],
                    ["name": "plugin-api", "cluster": ["server": "https://plugin.example.invalid",
                                                        "certificate-authority": "./ca.pem"]],
                ],
                "users": [
                    ["name": "ordinary", "user": ["token": token]],
                    ["name": "plugin", "user": ["tokenFile": "./token", "exec": [
                        "command": "./bin/credential-fixture", "args": [pluginArgument],
                    ]]],
                ],
            ]
            try JSONSerialization.data(withJSONObject: config).write(to: url, options: .atomic)
        }

        try write(primaryFile, server: "https://old.example.invalid", pluginArgument: "first")
        try write(additionalFile, server: "https://shadowed.example.invalid", pluginArgument: "secondary")
        var preferences = Preferences()
        preferences.kubeconfig = primaryFile.path
        preferences.kubectlExecutable = kubectl.path
        let ordinary = KubernetesContext(name: "ordinary", context: .init(cluster: "fixture", user: "ordinary"))
        preferences.contextSettings = [DesktopContextKey(ordinary, kubeconfig: combinedSources): .init(readOnly: false)]
        try files.save(preferences)

        let model = WorkbenchModel(files: files)
        await model.refresh()
        let old = try requireKubeconfig(model.connection(for: ordinary))
        let oldSnapshot = try requireKubeconfig(old.kubeconfigSnapshot)
        let terminalPath = try requireKubeconfig(model.preferences.terminalKubeconfig)
        let terminalSnapshot = URL(fileURLWithPath: terminalPath)
        let terminalContents = try Data(contentsOf: terminalSnapshot)
        let initialSnapshot = try Data(contentsOf: oldSnapshot)
        check(terminalSnapshot != oldSnapshot && KubeconfigSnapshotStore.isManagedPath(terminalPath)
              && terminalContents == initialSnapshot,
              "zsh receives its own copy of the reviewed kubeconfig")
        model.selectNamespace("fixture-ns")
        let selectedTerminal = try requireKubeconfig(model.preferences.terminalKubeconfig)
        let terminalPaths = selectedTerminal.split(separator: ":").map(String.init)
        let overlayPath = try requireKubeconfig(terminalPaths.first)
        let overlay = try String(contentsOfFile: overlayPath, encoding: .utf8)
        check(terminalPaths.count == 2 && terminalPaths.last == terminalPath && overlay.contains("fixture-ns"),
              "zsh applies the chosen namespace on top of the reviewed snapshot")
        func shellSelection() async throws -> String {
            let script = #"source "$1" && printf '%s' "$KUBECONFIG""#
            let command = Command(executable: "/bin/zsh", arguments: ["-f", "-c", script, "fixture", files.shellScript.path],
                                  environment: ["KUBECONFIG": "inherited"])
            let result = try await CommandRunner.runInMemory(command)
            check(result.succeeded, "zsh sources the managed environment")
            return String(decoding: result.stdout, as: UTF8.self)
        }
        let completeSelection = try await shellSelection()
        check(completeSelection == selectedTerminal, "zsh exports the complete managed selection")
        try FileManager.default.removeItem(atPath: overlayPath)
        let incompleteSelection = try await shellSelection()
        check(incompleteSelection == "inherited", "a missing overlay must not redirect zsh to the base namespace")
        model.selectNamespace("fixture-ns")
        check(model.pendingKubeconfigTrust.map(\.context) == ["plugin"], "risky kubeconfig contexts require individual trust")
        let plugin = try requireKubeconfig(model.contexts.first { $0.name == "plugin" })
        let missing = try requireKubeconfig(model.contexts.first { $0.name == "missing" })
        let anonymous = try requireKubeconfig(model.contexts.first { $0.name == "anonymous" })
        check(model.connection(for: plugin) == nil && model.connection(for: missing) == nil,
              "a pending trust decision or missing endpoint cannot produce a connection")
        check(model.connection(for: anonymous) != nil, "a kubeconfig without a user can represent anonymous authentication")
        let command = old.command(["get", "pods"])
        check(!oldSnapshot.path.contains(sources.path) && command.environment["KUBECONFIG"] == oldSnapshot.path
              && command.preview.contains("--kubeconfig " + Shell.quote(oldSnapshot.path))
              && old.terminalCommand(["get", "pods"], namespace: "default").contains(oldSnapshot.path),
              "in-app and copied commands bind to the same snapshot")
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: oldSnapshot.deletingLastPathComponent().path)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: oldSnapshot.path)
        check(dirAttrs[.posixPermissions] as? Int == 0o700 && fileAttrs[.posixPermissions] as? Int == 0o600,
              "kubeconfig snapshots have private directory and file permissions")
        var shell = try DesktopLocalShell(under: directory)
        defer { shell.close() }
        try shell.synchronize(connection: old, namespace: .named("default"), readOnly: false)
        let terminalDirectory = try requireKubeconfig(FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ).first { $0.lastPathComponent.hasPrefix("leodeck-terminal-") })
        let shellCopy = terminalDirectory.appendingPathComponent("base-" + oldSnapshot.lastPathComponent)
        let originalBytes = try Data(contentsOf: oldSnapshot)
        let shellBytes = try Data(contentsOf: shellCopy)
        check(originalBytes == shellBytes, "the embedded shell receives an independent copy of the bound revision")
        try Data("{}".utf8).write(to: shellCopy)
        let capturedBytes = try Data(contentsOf: oldSnapshot)
        check(capturedBytes == originalBytes, "a shell-side configuration write cannot change the application connection")
        check(model.saveContextSettings(displayName: nil, readOnly: true, for: model.contextScope(for: ordinary)),
              "the effective target can be set read-only")
        check(model.saveToolPaths(kubectl: kubectl.path, kubeconfig: combinedSources), "the combined file list can be saved")
        check(model.connection(for: ordinary) == nil, "saving different sources invalidates the old published discovery immediately")
        try await wait { !model.refreshing && model.connection(for: ordinary) != nil }
        let combined = try requireKubeconfig(model.connection(for: ordinary))
        check(combined.kubeconfigSnapshot == oldSnapshot && model.isReadOnly(combined),
              "first-file precedence is preserved and the target policy supersedes an old writable path setting")
        let reloaded = WorkbenchModel(files: files)
        await reloaded.refresh()
        let reloadedConnection = try requireKubeconfig(reloaded.connection(for: ordinary))
        check(reloaded.isReadOnly(reloadedConnection), "the target policy supersedes old writable settings after app reload")

        let firstRequest = try requireKubeconfig(model.kubeconfigTrustRequest(for: plugin.name))
        func normalizedPath(_ path: String) -> String {
            URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        }
        let commandPath = try requireKubeconfig(firstRequest.executable)
        check(normalizedPath(commandPath) == normalizedPath(sources.appendingPathComponent("bin/credential-fixture").path),
              "the trust dialog identifies the resolved executable")
        try write(primaryFile, server: "https://new.example.invalid", pluginArgument: "changed")
        let oldContents = try String(contentsOf: oldSnapshot, encoding: .utf8)
        check(oldContents.contains("https://old.example.invalid") && !oldContents.contains("https://new.example.invalid"),
              "replacing the source file does not redirect a previously captured connection")
        let pinnedTerminal = try String(contentsOf: terminalSnapshot, encoding: .utf8)
        check(pinnedTerminal == oldContents, "replacing the source file does not redirect a synchronized zsh session")
        await model.approveKubeconfigTrust(firstRequest)
        check(model.connection(for: plugin) == nil, "a stale trust decision does not approve a changed credential command")
        let secondRequest = try requireKubeconfig(model.kubeconfigTrustRequest(for: plugin.name))
        check(secondRequest.id != firstRequest.id, "credential changes produce a new trust decision")
        await model.approveKubeconfigTrust(secondRequest)
        let pluginConnection = try requireKubeconfig(model.connection(for: plugin))
        let pluginSnapshot = try requireKubeconfig(pluginConnection.kubeconfigSnapshot)
        let pluginDocument = try JSONDecoder().decode(KubernetesConfig.self, from: Data(contentsOf: pluginSnapshot))
        let authority = try requireKubeconfig(pluginDocument.clusters?.first?.cluster.certificateAuthority)
        let token = try requireKubeconfig(pluginDocument.users?.first?.user.tokenFile)
        let executable = try requireKubeconfig(pluginDocument.credentialPlugin(for: plugin)?.command)
        check(normalizedPath(authority) == normalizedPath(sources.appendingPathComponent("ca.pem").path)
              && normalizedPath(token) == normalizedPath(sources.appendingPathComponent("token").path)
              && normalizedPath(executable) == normalizedPath(sources.appendingPathComponent("bin/credential-fixture").path),
              "relative credential, executable and certificate references keep their original directory")
        check(model.connection(for: ordinary)?.kubeconfigSnapshot != oldSnapshot,
              "a fresh scan changes the approved operational target when the API server changes")

        try write(primaryFile, server: "https://new.example.invalid", pluginArgument: "changed", token: "fixture-rotated")
        await model.refresh()
        check(model.connection(for: plugin)?.kubeconfigSnapshot == pluginSnapshot && model.pendingKubeconfigTrust.isEmpty,
              "unrelated credential rotation does not invalidate a trusted Context")
        model.selectContext(plugin)
        try write(primaryFile, server: "127.0.0.1:1", pluginArgument: "review-again")
        await model.refresh()
        check(model.preferences.terminalKubeconfig == nil && model.preferences.terminalEnvironment == nil,
              "a changed definition requiring approval clears the managed shell selection")
        let implicitRequest = try requireKubeconfig(model.kubeconfigTrustRequest(for: ordinary.name))
        check(implicitRequest.overridesTransport, "a scheme-less kubeconfig address can be reviewed")
        await model.approveKubeconfigTrust(implicitRequest)
        let implicitSnapshot = try requireKubeconfig(model.connection(for: ordinary)?.kubeconfigSnapshot)
        let implicitConfig = try JSONDecoder().decode(KubernetesConfig.self, from: Data(contentsOf: implicitSnapshot))
        check(implicitConfig.clusters?.first?.cluster.server == "127.0.0.1:1",
              "kubectl receives the original address without an explicit scheme")
        try write(primaryFile, server: "https://new.example.invalid", pluginArgument: "changed",
                  tlsServerName: "tls.example.invalid")
        await model.refresh()
        let tlsRequest = try requireKubeconfig(model.kubeconfigTrustRequest(for: ordinary.name))
        check(tlsRequest.overridesTransport && tlsRequest.tlsServerName == "tls.example.invalid"
              && model.connection(for: ordinary) == nil,
              "overriding the server identity requires transport review even on HTTPS")
        await model.approveKubeconfigTrust(tlsRequest)
        check(model.connection(for: ordinary) != nil, "the reviewed TLS name permits a connection")
        try write(primaryFile, server: "https://new.example.invalid", pluginArgument: "changed",
                  tlsServerName: "other.example.invalid")
        await model.refresh()
        let changedTLS = try requireKubeconfig(model.kubeconfigTrustRequest(for: ordinary.name))
        check(changedTLS.id != tlsRequest.id && model.connection(for: ordinary) == nil,
              "changing the TLS name invalidates the previous approval")
        model.removeKubeconfigSnapshots()
        check(!FileManager.default.fileExists(atPath: oldSnapshot.path)
              && !FileManager.default.fileExists(atPath: pluginSnapshot.path)
              && !FileManager.default.fileExists(atPath: terminalPath), "app cleanup removes retained revisions")
        print("PASS kubeconfig target binding, source precedence, read-only migration and credential trust")
    }

    static func verifyNamespaceConfigurationSharing(in root: URL) async throws {
        let directory = root.appendingPathComponent("namespace-configuration")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let kubectl = directory.appendingPathComponent("kubectl")
        try Data("""
        #!/bin/sh
        [ "$1 $2" = 'config view' ] || exit 99
        exec /bin/cat "$KUBECONFIG"

        """.utf8).write(to: kubectl)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: kubectl.path)

        func writeConfig(_ file: String, name: String, cluster: String, server: String) throws -> String {
            let url = directory.appendingPathComponent(file)
            let config: [String: Any] = [
                "current-context": name,
                "contexts": [["name": name, "context": ["cluster": cluster, "user": "fixture"]]],
                "clusters": [["name": cluster, "cluster": ["server": server]]],
            ]
            try JSONSerialization.data(withJSONObject: config).write(to: url)
            return url.path
        }
        let primary = try writeConfig("primary", name: "prod", cluster: "production", server: "https://prod.example.invalid")
        let extra = try writeConfig("extra", name: "dev", cluster: "development", server: "https://dev.example.invalid")
        let shadow = try writeConfig("shadow", name: "prod", cluster: "production", server: "https://other.example.invalid")
        let files = EnvironmentFiles(directory: directory.appendingPathComponent("preferences"))
        let prod = KubernetesContext(name: "prod", context: .init(cluster: "production", user: "fixture"))
        let legacy = DesktopContextKey(prod, kubeconfig: primary)
        var preferences = Preferences()
        preferences.kubeconfig = primary
        preferences.kubectlExecutable = kubectl.path
        preferences.contextName = prod.name
        preferences.namespaces[prod.name] = "last-used"
        preferences.contextSettings = [legacy: .init(displayName: "Production", defaultNamespace: "shared",
            namespaceAppearances: ["shared": .init(color: .blue, icon: .flask)], configuredNamespaces: ["shared", "monitoring"])]
        preferences.namespaceAliases = [.init(scope: legacy, namespace: "shared", displayName: "Team")]
        try files.save(preferences)

        let model = WorkbenchModel(files: files)
        defer { model.removeKubeconfigSnapshots() }
        // Save a new file list before discovery has had an opportunity to migrate the legacy records.
        check(model.saveToolPaths(kubectl: kubectl.path, kubeconfig: primary + ":" + extra), "append a kubeconfig")
        try await wait { model.contexts.count == 2 && !model.refreshing }
        let prodScope = model.contextScope(for: prod)
        check(model.activeContext == prod && model.activeNamespace == "last-used"
              && model.contextAlias(for: prod) == "Production", "new files preserve the active Context and migrate its preferences")
        let workspace = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: .init())
        defer { workspace.close() }
        workspace.synchronize(with: model)
        check(workspace.connection?.environmentScope == prodScope, "the open desktop workspace starts on the original Context")
        let source = model.namespaceConfiguration(in: prodScope)
        let payload = try JSONEncoder().encode(source)
        let imported = try JSONDecoder().decode(DesktopNamespaceConfiguration.self, from: payload)
        check(imported == source && imported.isValid && imported.workspaceNames == ["monitoring", "shared"]
              && !String(decoding: payload, as: UTF8.self).contains("production"),
              "Namespace sharing round trips its preferences without including Context identity")
        let dev = try requireKubeconfig(model.contexts.first { $0.name == "dev" })
        let devScope = model.contextScope(for: dev)
        check(model.saveContextSettings(displayName: nil, readOnly: nil, defaultNamespace: .set("local"),
              namespaceChanges: ["shared": .init(displayName: "Local name", appearance: .init(color: .green),
                                                   includeInSettings: true)], for: devScope),
              "save conflicting preferences for the local target")
        check(model.namespaces.isEmpty && model.namespaceChoices == ["default", "last-used", "monitoring", "shared"],
              "quick actions include configured namespaces without list permission and exclude other contexts")
        model.selectNamespace("invalid/name")
        check(model.activeNamespace == "last-used", "invalid names must not replace the saved namespace")
        let baseline = model.namespaceConfiguration(in: devScope)
        let preview = baseline.merging(imported, replacingConflicts: false)
        check(preview.defaultNamespace == "local" && preview.workspaceNames == ["local", "monitoring", "shared"]
              && model.namespaceConfiguration(in: devScope) == baseline, "preview shows the merged workspace without writing")
        check(model.importNamespaceConfiguration(imported, into: devScope, replacingConflicts: false, reviewed: baseline)
              && model.namespaceConfiguration(in: devScope) == preview
              && model.preferences.namespaceAlias(for: "shared", in: devScope) == "Local name"
              && model.preferences.namespaceAppearanceOverride(for: "shared", in: devScope) == .init(color: .green, icon: .flask)
              && model.namespaceConfiguration(in: prodScope) == source, "import keeps local fields and fills missing fields in the chosen target")
        check(!model.importNamespaceConfiguration(imported, into: devScope, replacingConflicts: true, reviewed: baseline),
              "a stale preview cannot overwrite newer settings")
        check(model.importNamespaceConfiguration(imported, into: devScope, replacingConflicts: true, reviewed: preview)
              && model.preferences.namespaceAlias(for: "shared", in: devScope) == "Team",
              "explicitly replacing conflicts uses the imported fields")
        var invalid = imported
        invalid.namespaces.append(imported.namespaces[0])
        check(!invalid.isValid, "duplicate Namespace names are rejected before merging")

        check(model.saveToolPaths(kubectl: kubectl.path, kubeconfig: extra + ":" + primary), "reorder independent kubeconfigs")
        try await wait { model.contexts.count == 2 && !model.refreshing }
        check(model.contextScope(for: prod) == prodScope && model.activeContext == prod
              && model.activeNamespace == "last-used", "reordering independent kubeconfigs preserves the selected Context and Namespace")
        workspace.synchronize(with: model)
        check(workspace.connection?.environmentScope == prodScope, "reordering independent files preserves the open desktop connection")
        let reloaded = WorkbenchModel(files: files)
        await reloaded.refresh()
        defer { reloaded.removeKubeconfigSnapshots() }
        check(reloaded.activeNamespace == "last-used" && reloaded.namespaceConfiguration(in: reloaded.contextScope(for: dev))
              == preview.merging(imported, replacingConflicts: true), "imported settings and remembered choices survive restart")
        check(model.saveToolPaths(kubectl: kubectl.path, kubeconfig: shadow + ":" + primary + ":" + extra),
              "load a kubeconfig that shadows a Context with the same name")
        try await wait { model.contexts.count == 2 && !model.refreshing }
        let shadowScope = model.contextScope(for: prod)
        check(shadowScope != prodScope && model.activeContext == nil && model.namespaceConfiguration(in: shadowScope).isEmpty
              && model.namespaceChoices.isEmpty
              && !model.importNamespaceConfiguration(imported, into: prodScope, replacingConflicts: false, reviewed: source),
              "a shadowing Context does not inherit preferences and a stale target cannot receive an import")
        workspace.synchronize(with: model)
        check(workspace.connection == nil && workspace.selectedContext(in: model) == nil,
              "a new definition with the same name is not selected or connected automatically in an open desktop window")
        let shadowed = try requireKubeconfig(model.contexts.first { $0.name == prod.name })
        workspace.setContext(shadowed, workbench: model)
        check(workspace.connection?.environmentScope == shadowScope, "the new definition connects after explicit selection")
        print("PASS Namespace configuration preservation, migration, sharing and conflict handling")
    }

    static func verifyContextStorageMigration(in root: URL) async throws {
        let directory = root.appendingPathComponent("context-storage")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let kubectl = directory.appendingPathComponent("kubectl")
        try Data("#!/bin/sh\n[ \"$1 $2\" = 'config view' ] || exit 99\nexec /bin/cat \"$KUBECONFIG\"\n".utf8).write(to: kubectl)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: kubectl.path)
        let namespace = DesktopNamespace.named("qa")
        let prod = KubernetesContext(name: "prod", context: .init(cluster: "prod-api", user: "prod-user", namespace: "qa"))
        let dev = KubernetesContext(name: "dev", context: .init(cluster: "dev-api", user: "dev-user", namespace: "qa"))
        let primary = directory.appendingPathComponent("primary").path
        let added = directory.appendingPathComponent("added").path
        let shadow = directory.appendingPathComponent("shadow").path

        func write(_ context: KubernetesContext, server: String, to path: String) throws {
            let document: [String: Any] = [
                "current-context": context.name,
                "contexts": [try JSONSerialization.jsonObject(with: JSONEncoder().encode(context))],
                "clusters": [["name": context.context.cluster, "cluster": ["server": server]]],
                "users": [["name": context.context.user, "user": [:]]],
            ]
            try JSONSerialization.data(withJSONObject: document).write(to: URL(fileURLWithPath: path), options: .atomic)
        }

        let originalServer = "https://prod.example.invalid"
        try write(prod, server: originalServer, to: primary)
        try write(prod, server: "https://shadow.example.invalid", to: shadow)
        try write(dev, server: "https://dev.example.invalid", to: added)
        let files = EnvironmentFiles(directory: directory.appendingPathComponent("settings"))
        var prefs = Preferences()
        prefs.kubectlExecutable = kubectl.path
        prefs.kubeconfig = primary
        prefs.contextName = prod.name
        let original = try await KubeconfigScan.load(using: Toolchain(preferences: prefs, files: files), executable: kubectl.path)
        let confirmed = try requireKubeconfig(original.config.preferenceScopes[prod.name])
        prefs.selectedContextScope = confirmed

        let legacy = DesktopContextKey(prod, kubeconfig: primary)
        let reversedLegacy = DesktopContextKey(prod, kubeconfig: added + ":" + primary)
        let unproven = DesktopContextKey(dev, kubeconfig: added)
        let shadowedLegacy = DesktopContextKey(prod, kubeconfig: shadow + ":" + primary + ":" + added)
        func awsKey(_ scope: DesktopContextKey, _ context: KubernetesContext) -> AWSPreferences.LegacyContextKey {
            .init(kubeconfig: scope.kubeconfig, name: context.name, cluster: context.context.cluster, user: context.context.user)
        }
        prefs.awsSettings = .init(legacyContexts: [
            awsKey(legacy, prod): .init(explicitlyEnabled: true, profile: .named("recorded-profile")),
            awsKey(unproven, dev): .init(explicitlyEnabled: true, profile: .named("unproven-profile")),
        ])
        let pod = DesktopResourceReference(kind: .pods, name: "fixture", namespace: "qa", uid: "fixture-uid")
        func oldConnection(_ context: KubernetesContext, _ scope: DesktopContextKey) -> DesktopConnection {
            .init(context: context, executable: kubectl.path, environment: ["KUBECONFIG": scope.kubeconfig])
        }
        let ports = try requireKubeconfig(ForwardPorts(local: "", remote: "8080", namedPorts: [], browserScheme: .http))
        let legacyPreset = DesktopForwardPreset(target: .init(connection: oldConnection(prod, legacy), resource: pod),
                                                title: "fixture-forward", ports: ports)
        let shadowPreset = DesktopForwardPreset(target: .init(connection: oldConnection(prod, shadowedLegacy), resource: pod),
                                                title: "unresolved-forward", ports: ports)
        prefs.forwardPresets = [legacyPreset, shadowPreset]
        let layout = DesktopColumnLayout(scope: reversedLegacy, resource: DesktopColumnLayout.resourceKey(.pods),
                                         columns: [.init(kind: .created, visible: false)])
        let unknownLayout = DesktopColumnLayout(scope: unproven, resource: layout.resource, columns: [.init(kind: .restarts)])
        prefs.resourceColumns = [layout, unknownLayout]
        try files.save(prefs)

        let suite = "ContextStorageFixture-" + UUID().uuidString
        let defaults = try requireKubeconfig(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = WorkbenchModel(files: files, searchHistoryDefaults: defaults)
        defer { model.removeKubeconfigSnapshots() }
        func history() -> DesktopResourceSearchHistory {
            .init(data: defaults.data(forKey: DesktopResourceSearchHistory.storageKey) ?? Data())
        }
        let query = DesktopResourceSearchHistory.Query(kind: .pods, scope: .init(namespace), name: "stored-query", labels: [])
        model.recordResourceSearch(query, in: reversedLegacy)
        model.recordResourceSearch(query, in: unproven)
        let yaml = "kind: Pod\nmetadata:\n  name: fixture\n"
        let legacySnapshot = try await model.snapshotStore.save(yaml, connection: oldConnection(prod, reversedLegacy), resource: pod)
        let unknownSnapshot = try await model.snapshotStore.save(yaml, connection: oldConnection(dev, unproven), resource: pod)

        func use(_ paths: [String]) async throws {
            check(model.saveToolPaths(kubectl: kubectl.path, kubeconfig: paths.joined(separator: ":")), "save fixture kubeconfig sources")
            try await wait { model.contexts.count == 2 && !model.refreshing }
        }

        func checkIsolated(_ context: KubernetesContext, in model: WorkbenchModel) async throws {
            let connection = try requireKubeconfig(model.connection(for: context))
            let scope = connection.environmentScope
            let snapshots = try await model.snapshotStore.list(scope: scope, namespace: namespace)
            check(model.awsAuthentication(for: context) == nil
                  && model.preferences.forwardPresets?.contains(where: { $0.matches(.init(connection: connection, resource: pod)) }) == false
                  && model.preferences.resourceColumns?.contains(where: { $0.scope == scope }) == false
                  && history().entries(in: scope).isEmpty && snapshots.isEmpty,
                  "a replacement or unproven Context cannot inherit any of the five scoped data types")
        }

        func checkMigrated(in model: WorkbenchModel) async throws {
            let connection = try requireKubeconfig(model.connection(for: prod))
            let scope = connection.environmentScope
            let snapshots = try await model.snapshotStore.list(scope: scope, namespace: namespace)
            let snapshot = try requireKubeconfig(snapshots.first)
            let savedYAML = try await model.snapshotStore.yaml(for: snapshot, scope: scope)
            let presets = try requireKubeconfig(model.preferences.forwardPresets)
            check(scope == confirmed && model.awsAuthentication(for: prod)?.selectedProfile == "recorded-profile"
                  && connection.environmentOverrides.variables["AWS_PROFILE"] == "recorded-profile"
                  && presets.filter { $0.matches(.init(connection: connection, resource: pod)) }.map(\.id) == [legacyPreset.id]
                  && model.preferences.resourceColumns?.first(where: { $0.scope == scope })?.columns == layout.columns
                  && history().entries(in: scope).map(\.query) == [query]
                  && snapshots.map(\.id) == [legacySnapshot.id] && snapshot.date == legacySnapshot.date && savedYAML == yaml,
                  "all five legacy data types retain their contents under the confirmed Context scope")
        }

        try write(prod, server: "https://replacement.example.invalid", to: primary)
        try await use([primary, added])
        try await checkIsolated(prod, in: model)
        check(model.preferences.awsSettings.legacyContexts[awsKey(legacy, prod)] != nil,
              "a replacement at the same path cannot promote an AWS profile without the recorded endpoint")
        try await use([shadow, primary, added])
        try await checkIsolated(prod, in: model)
        let shadowScope = model.contextScope(for: prod)
        let scan = try await KubeconfigScan.load(using: model.tools, executable: kubectl.path)
        let ambiguous = LegacyContextMigration(scan: scan, recordedScopes: [confirmed, shadowScope])
        check(ambiguous.destination(for: shadowedLegacy) == nil,
              "legacy files with multiple recorded owners stay unresolved even when current precedence chooses one")
        try write(prod, server: originalServer, to: primary)
        try await use([primary, added, shadow])
        try await checkMigrated(in: model)
        try await use([added, primary, shadow])
        try await checkMigrated(in: model)
        try await use([shadow, added, primary])
        try await checkIsolated(prod, in: model)
        try await use([added, primary])
        model.selectContext(dev)
        let reloaded = WorkbenchModel(files: files, searchHistoryDefaults: defaults)
        defer { reloaded.removeKubeconfigSnapshots() }
        await reloaded.refresh()
        try await checkMigrated(in: reloaded)
        try await checkIsolated(dev, in: reloaded)
        let saved = try files.load()
        let untouched = try await reloaded.snapshotStore.list(scope: unproven, namespace: namespace)
        check(Set(saved.awsSettings.legacyContexts.keys) == [awsKey(unproven, dev)]
              && saved.forwardPresets?.contains(shadowPreset) == true && saved.resourceColumns?.contains(unknownLayout) == true
              && history().entries(in: unproven).map(\.query) == [query] && untouched.map(\.id) == [unknownSnapshot.id],
              "ambiguous records stay in their original stores, including after selection and restart")
        print("PASS Context storage migration, added and reordered kubeconfigs, endpoint and shadow isolation, and restart")
    }

    private static func requireKubeconfig<Value>(_ value: Value?) throws -> Value {
        guard let value else { throw CocoaError(.fileReadUnknown) }
        return value
    }
}
