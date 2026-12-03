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

        func write(_ url: URL, server: String, pluginArgument: String, token: String = "fixture-value") throws {
            let config: [String: Any] = [
                "current-context": "ordinary",
                "contexts": [
                    ["name": "ordinary", "context": ["cluster": "fixture", "user": "ordinary"]],
                    ["name": "anonymous", "context": ["cluster": "fixture"]],
                    ["name": "plugin", "context": ["cluster": "plugin-api", "user": "plugin"]],
                    ["name": "missing", "context": ["cluster": "missing", "user": "ordinary"]],
                ],
                "clusters": [
                    ["name": "fixture", "cluster": ["server": server]],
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
        let overlay = try String(contentsOfFile: try requireKubeconfig(terminalPaths.first), encoding: .utf8)
        check(terminalPaths.count == 2 && terminalPaths.last == terminalPath && overlay.contains("fixture-ns"),
              "zsh applies the chosen namespace on top of the reviewed snapshot")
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
        model.removeKubeconfigSnapshots()
        check(!FileManager.default.fileExists(atPath: oldSnapshot.path)
              && !FileManager.default.fileExists(atPath: pluginSnapshot.path)
              && !FileManager.default.fileExists(atPath: terminalPath), "app cleanup removes retained revisions")
        print("PASS kubeconfig target binding, source precedence, read-only migration and credential trust")
    }

    private static func requireKubeconfig<Value>(_ value: Value?) throws -> Value {
        guard let value else { throw CocoaError(.fileReadUnknown) }
        return value
    }
}
