import Combine
import Foundation

struct DesktopLocalShell {
    private let directory: URL
    private var publishedScope: Scope?
    private(set) var scopeID = UUID()

    private var state: URL { directory.appendingPathComponent("scope.zsh") }
    private var inactiveKubeconfig: URL { directory.appendingPathComponent("inactive-kubeconfig.json") }
    var scopeTitle: String? { publishedScope?.footerTitle }

    private enum Scope: Equatable {
        case connected(DesktopConnection, namespace: String)
        case unavailable, allNamespaces, readOnly

        init(connection: DesktopConnection?, namespace: DesktopNamespace, readOnly: Bool) {
            if readOnly { self = .readOnly }
            else if let connection {
                if case .named(let name) = namespace { self = .connected(connection, namespace: name) }
                else { self = .allNamespaces }
            } else { self = .unavailable }
        }

        var explanation: String {
            switch self {
            case .connected(let connection, let namespace):
                studioText("Kubernetes：\(connection.context.name) / \(namespace)")
            case .unavailable:
                studioText("此工作台没有可用的 Kubernetes 连接。")
            case .allNamespaces:
                studioText("在工作台选择具体命名空间以同步 Kubernetes。")
            case .readOnly:
                studioText("当前 Context 为只读，终端的 Kubernetes 连接已暂停。")
            }
        }

        var footerTitle: String {
            switch self {
            case .connected(let connection, let namespace): connection.context.name + " / " + namespace
            case .unavailable: studioText("Kubernetes 未连接")
            case .allNamespaces: studioText("请选择具体命名空间")
            case .readOnly: studioText("只读 · Kubernetes 同步暂停")
            }
        }
    }

    init(under parent: URL = FileManager.default.temporaryDirectory) throws {
        let files = FileManager.default
        directory = parent.appendingPathComponent("leodeck-terminal-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        do {
            try Data(startup.utf8).write(to: directory.appendingPathComponent(".zshrc"), options: .atomic)
            try Data(#"{"apiVersion":"v1","kind":"Config","contexts":[],"clusters":[],"users":[]}"#.utf8)
                .write(to: inactiveKubeconfig, options: .atomic)
        } catch {
            close()
            throw error
        }
    }

    func command(environment inherited: [String: String] = ProcessInfo.processInfo.environment) -> Command {
        var environment = inherited
        environment["PATH"] = Self.pathIncludingHomebrew(inherited)
        environment["LEODECK_PREVIOUS_ZDOTDIR"] = inherited["ZDOTDIR"]
        environment["LEODECK_MANAGED_TERMINAL"] = "1"
        environment["ZDOTDIR"] = directory.path
        return Command(executable: "/bin/zsh", arguments: ["-i"], environment: environment)
    }

    static func pathIncludingHomebrew(_ environment: [String: String],
                                     fallbackPrefixes: [String] = homebrewFallbackPrefixes) -> String? {
        let original = environment["PATH"]
        let path = original ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let entries = path.components(separatedBy: ":")
        let inheritedPrefixes = entries.filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0, isDirectory: true) }
            .filter { $0.lastPathComponent == "bin" }.map { $0.deletingLastPathComponent().path }
        let prefixes = [environment["HOMEBREW_PREFIX"]].compactMap { $0 } + inheritedPrefixes + fallbackPrefixes
        let files = FileManager.default
        guard let prefix = prefixes.lazy.filter({ $0.hasPrefix("/") && !$0.contains(":") })
            .map({ URL(fileURLWithPath: $0, isDirectory: true) })
            .first(where: { prefix in
                let brew = prefix.appendingPathComponent("bin/brew").path
                var isDirectory: ObjCBool = false
                return files.fileExists(atPath: brew, isDirectory: &isDirectory) && !isDirectory.boolValue
                    && files.isExecutableFile(atPath: brew)
            }) else { return original }

        // Compare directory spellings without rewriting inherited PATH entries or their order.
        let present = Set(entries.filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        let additions = ["bin", "sbin"].map { prefix.appendingPathComponent($0, isDirectory: true) }.filter { directory in
            var isDirectory: ObjCBool = false
            return !present.contains(directory.standardizedFileURL.path)
                && files.fileExists(atPath: directory.path, isDirectory: &isDirectory) && isDirectory.boolValue
        }.map(\.path)
        return additions.isEmpty ? original : (entries + additions).joined(separator: ":")
    }

    private static var homebrewFallbackPrefixes: [String] {
        #if arch(arm64)
        ["/opt/homebrew", "/usr/local"]
        #else
        ["/usr/local", "/opt/homebrew"]
        #endif
    }

    mutating func synchronize(connection: DesktopConnection?, namespace: DesktopNamespace, readOnly: Bool) throws {
        let scope = Scope(connection: connection, namespace: namespace, readOnly: readOnly)
        guard publishedScope != scope else { return }
        scopeID = UUID()
        do {
            // Strip control characters before displaying context names in the terminal.
            let description = scope.explanation.unicodeScalars
                .filter { !CharacterSet.controlCharacters.contains($0) }
            var lines = ["_leodeck_description=" + Shell.quote(String(String.UnicodeScalarView(description)))]
            if case .connected(let connection, let namespace) = scope {
                let base = try terminalBaseKubeconfig(for: connection)
                let kubeconfig = try EnvironmentFiles(directory: directory).terminalKubeconfig(
                    context: connection.context, namespace: namespace, base: base
                )
                lines += [
                    "_leodeck_kubectl=" + Shell.quote(connection.executable),
                    "_leodeck_kubectl_path=" + Shell.quote(connection.environment["PATH"] ?? ""),
                    "export KUBECONFIG=" + Shell.quote(kubeconfig),
                ]
                let overrides = connection.environmentOverrides
                for name in overrides.unset {
                    lines.append("_leodeck_override " + Shell.quote(name))
                }
                for (name, value) in overrides.variables.sorted(by: { $0.key < $1.key }) {
                    lines.append("_leodeck_override " + Shell.quote(name) + " " + Shell.quote(value))
                }
                if let directory = overrides.executableDirectory {
                    lines.append("_leodeck_override PATH " + Shell.quote(directory) + ":\"$PATH\"")
                }
            }
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: state, options: .atomic)
            publishedScope = scope
        } catch {
            publishedScope = nil
            try? FileManager.default.removeItem(at: state)
            throw error
        }
    }

    private func terminalBaseKubeconfig(for connection: DesktopConnection) throws -> String? {
        guard let snapshot = connection.kubeconfigSnapshot else { return connection.commandEnvironment["KUBECONFIG"] }
        // kubectl config can write its active files. Give the interactive shell its own copy of the bound revision.
        let destination = directory.appendingPathComponent("base-" + snapshot.lastPathComponent)
        let files = FileManager.default
        if !files.fileExists(atPath: destination.path) { try files.copyItem(at: snapshot, to: destination) }
        return destination.path
    }

    func close() { try? FileManager.default.removeItem(at: directory) }

    private var startup: String {
        """
        if [[ -n ${LEODECK_PREVIOUS_ZDOTDIR:-} ]]; then
          export ZDOTDIR="$LEODECK_PREVIOUS_ZDOTDIR"
        else
          unset ZDOTDIR
        fi
        unset LEODECK_PREVIOUS_ZDOTDIR
        if [[ -r "${ZDOTDIR:-$HOME}/.zshrc" ]]; then
          source "${ZDOTDIR:-$HOME}/.zshrc"
        fi
        # Only replace the stock Zsh or macOS prompt after user configuration has run.
        if [[ ( ${PROMPT-} == '%m%# ' || ${PROMPT-} == '%n@%m %1~ %# ' ) && -z ${RPROMPT-} && -z ${NO_COLOR-} && -o promptpercent ]]; then
          PROMPT='%F{green}%n%f@%F{blue}%m%f:%F{magenta}%2~%f %# '
        fi
        typeset -g _leodeck_description='' _leodeck_kubectl='' _leodeck_kubectl_path=''
        typeset -ga _leodeck_scoped_names
        typeset -gA _leodeck_previous_env

        function _leodeck_override {
          local name="$1"
          _leodeck_scoped_names+=("$name")
          if (( ${+parameters[$name]} )); then
            _leodeck_previous_env[$name]="${(P)name}"
          fi
          if (( $# == 2 )); then
            export "$name=$2"
          else
            unset -- "$name"
          fi
        }

        function _leodeck_refresh_scope {
          local name
          _leodeck_description=\(Shell.quote(studioText("工作台终端连接不可用。")))
          _leodeck_kubectl=''
          _leodeck_kubectl_path=''
          export KUBECONFIG=\(Shell.quote(inactiveKubeconfig.path))
          for name in "${_leodeck_scoped_names[@]}"; do
            if (( ${+_leodeck_previous_env[$name]} )); then
              export "$name=${_leodeck_previous_env[$name]}"
            else
              unset -- "$name"
            fi
          done
          _leodeck_scoped_names=()
          _leodeck_previous_env=()
          if [[ -r \(Shell.quote(state.path)) ]]; then
            source \(Shell.quote(state.path))
          fi
          return 0
        }

        unalias kubectl 2>/dev/null || true
        function kubectl {
          _leodeck_refresh_scope
          if [[ -z "$_leodeck_kubectl" ]]; then
            print -r -- "$_leodeck_description" >&2
            return 1
          fi
          local -x PATH="${_leodeck_kubectl_path:+$_leodeck_kubectl_path:}$PATH"
          command "$_leodeck_kubectl" "$@"
        }
        autoload -Uz add-zsh-hook
        add-zsh-hook precmd _leodeck_refresh_scope
        add-zsh-hook preexec _leodeck_refresh_scope
        _leodeck_refresh_scope
        """ + "\n"
    }
}

@MainActor
final class DesktopLocalTerminalSession: ObservableObject {
    @Published private(set) var display = DesktopTerminalScreen().display
    @Published private(set) var running = false
    @Published private(set) var stopping = false
    @Published private(set) var status = DesktopTerminalStatus(phase: .idle, title: studioText("本地终端"))
    @Published private(set) var scopeIssue: String?
    @Published private(set) var scopeTitle: String?

    private var shell: DesktopLocalShell?
    private var process: DesktopPTY?
    private var output: DesktopTerminalOutput?
    private var size = (columns: 80, rows: 24)
    private var restartAfterExit: (() -> Void)?

    var presentationStatus: DesktopTerminalStatus {
        stopping ? .init(phase: .stopping, title: restartAfterExit == nil ? studioText("正在停止") : studioText("正在重启终端…")) : status
    }

    var scopeWarning: DesktopTerminalStatus? {
        scopeIssue.map { _ in .init(phase: .interrupted, title: studioText("Kubernetes 同步失败")) }
    }

    var inputTarget: DesktopTerminalPaste.Target? {
        guard running, !stopping, let shell else { return nil }
        return .init(id: shell.scopeID, title: [studioText("本地终端"), scopeTitle].compactMap { $0 }.joined(separator: " · "))
    }

    func start(connection: DesktopConnection?, namespace: DesktopNamespace, readOnly: Bool,
               environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard process == nil else { return }
        display = DesktopTerminalScreen().display
        do {
            let shell = try DesktopLocalShell()
            self.shell = shell
            synchronize(connection: connection, namespace: namespace, readOnly: readOnly)
            let output = DesktopTerminalOutput(columns: size.columns, rows: size.rows) { [weak self] next in
                guard let self, self.display != next else { return }
                self.display = next
            }
            process = try DesktopPTY(shell: shell.command(environment: environment), workingDirectory: FileManager.default.homeDirectoryForCurrentUser) {
                data in output.receive(data)
            } didExit: { [weak self] code in
                output.finish { [weak self] in self?.finished(code) }
            }
            self.output = output
            process?.resize(columns: size.columns, rows: size.rows)
            running = true
            status = .init(phase: .running, title: studioText("终端会话已启动"))
        } catch {
            closeScope()
            status = .init(phase: .failed, title: error.localizedDescription)
        }
    }

    func synchronize(connection: DesktopConnection?, namespace: DesktopNamespace, readOnly: Bool) {
        guard shell != nil else { return }
        do {
            try shell?.synchronize(connection: connection, namespace: namespace, readOnly: readOnly)
            if scopeTitle != shell?.scopeTitle { scopeTitle = shell?.scopeTitle }
            if scopeIssue != nil { scopeIssue = nil }
        } catch {
            if scopeTitle != nil { scopeTitle = nil }
            let issue = error.localizedDescription
            if scopeIssue != issue { scopeIssue = issue }
        }
    }

    func send(_ text: String) {
        if running && !stopping { process?.send(text) }
    }

    func resize(columns: Int, rows: Int) {
        size = (columns, rows)
        output?.resize(columns: columns, rows: rows)
        process?.resize(columns: columns, rows: rows)
    }

    func stop() {
        restartAfterExit = nil
        stopProcess()
    }

    func restart(using start: @escaping () -> Void) {
        guard !stopping else { return }
        if running {
            restartAfterExit = start
            stopProcess()
        } else {
            start()
        }
    }

    private func stopProcess() {
        guard running, !stopping else { return }
        stopping = true
        closeScope()
        process?.stop()
    }

    private func finished(_ code: Int32) {
        process = nil
        output = nil
        closeScope()
        running = false
        if stopping { status = .init(phase: .stopped, title: studioText("终端会话已停止")) }
        else if code == 0 { status = .init(phase: .exited, title: studioText("终端会话已结束")) }
        else { status = .init(phase: .failed, title: studioText("终端会话已退出（\(code)）")) }
        stopping = false
        let restart = restartAfterExit
        restartAfterExit = nil
        restart?()
    }

    private func closeScope() {
        shell?.close()
        shell = nil
        if scopeIssue != nil { scopeIssue = nil }
        if scopeTitle != nil { scopeTitle = nil }
    }
}
