import Foundation

extension MaintenanceSmoke {
    static func verifyTerminalPasteAndLogSearch() {
        let target = DesktopTerminalPaste.Target(id: UUID(), title: "fixture")
        let replacement = DesktopTerminalPaste.Target(id: UUID(), title: "fixture")
        var writes: [String] = []
        let paste = DesktopTerminalPaste(text: "first\r\nsecond\n\n", target: target)
        check(paste.needsReview && paste.hasTrailingNewline && paste.lineCount == 3,
              "terminal paste counts CRLF once and distinguishes trailing returns")
        paste.deliver(.cancel, to: target) { writes.append($0) }
        paste.deliver(.original, to: replacement) { writes.append($0) }
        paste.deliver(.original, to: nil) { writes.append($0) }
        check(writes.isEmpty, "cancelled, replaced and closed terminals receive no paste")
        paste.deliver(.stripTrailingNewlines, to: target) { writes.append($0) }
        check(writes == ["first\r\nsecond"], "stripping returns preserves embedded newlines")
        let escape = DesktopTerminalPaste(text: "test\u{1b}", target: target)
        check(escape.needsReview && escape.preview.contains("<U+001B>"), "terminal control characters are visible in review")
        for size in [65_535, 65_536, 65_537] {
            let text = String(repeating: "x", count: size - 3) + "文"
            let entry = DesktopTerminalPaste(text: text, target: target)
            writes.removeAll()
            entry.deliver(.original, to: target) { writes.append($0) }
            check(!entry.needsReview && entry.tooLarge == (size > 65_536)
                  && writes == (size > 65_536 ? [] : [text]), "UTF-8 paste is complete or rejected at \(size) bytes")
        }

        let id = UUID()
        var buffer = PodLogDisplayBuffer()
        let first = "Connecting\r\n"
        let line = "🌿 Error Error"
        let body = line + "\nRetrying"
        let output = first + body
        for regex in [false, true] {
            let term = regex ? "Err.r" : "error"
            let query = PodLogDisplayBuffer.Query(term: term, regex: regex, inverted: false, matchesOnly: false)
            let all = buffer.resolve(output, id: id, offset: 0, mode: .original, query: query)
            check(all.filteredText == nil && all.text == output && all.matchCount == 1 && all.hits.count == 2
                  && all.hits.map { (output as NSString).substring(with: $0.range) } == ["Error", "Error"],
                  "log search preserves context and indexes each occurrence in UTF-16")
            let anchor = all.hits[1].anchor
            let filtered = buffer.resolve(output, id: id, offset: 0, mode: .original,
                query: .init(term: term, regex: regex, inverted: false, matchesOnly: true))
            check(filtered.filteredText == line && filtered.matchingLines == [1] && filtered.index(for: anchor) == 1
                  && (line as NSString).substring(with: filtered.hits[1].range) == "Error",
                  "filtering preserves source coordinates while remapping displayed matches")
            let rolled = buffer.resolve(body + "\nError", id: id, offset: first.utf8.count, mode: .original, query: query)
            check(rolled.index(for: anchor) == 1 && rolled.hits[1].anchor == anchor && rolled.hits.count == 3,
                  "appending, trimming and restoring full log context preserve the active hit")
        }
        print("PASS guarded terminal paste, contextual log search and rolling match positions")
    }

    static func verifyTerminalOutputDelivery() async throws {
        var displays: [DesktopTerminalScreen.Display] = []
        var completed = false
        let output = DesktopTerminalOutput(columns: 80, rows: 24) { displays.append($0) }
        output.receive(Data("prompt".utf8))
        try await wait { displays.last?.text == "prompt" }

        let burst = (0..<100).map { "\r\nline-\($0)" }
        for line in burst { output.receive(Data(line.utf8)) }
        let tail = Data("\u{1B}[32m中文\u{1B}[0m".utf8)
        output.receive(tail.prefix(7))
        output.receive(tail.dropFirst(7))
        output.finish { completed = true }
        try await wait { completed }

        let expected = (["prompt"] + (0..<100).map { "line-\($0)" }).joined(separator: "\n") + "中文"
        check(displays.last?.text == expected && displays.last?.styledRuns.last?.style.foreground == .indexed(2),
              "terminal output preserves order, split UTF-8 and styles through process exit")
        check(displays.count <= 3, "a terminal burst does not queue a separate display for each PTY chunk")
        print("PASS terminal output batching and final output delivery")
    }

    static func verifyLocalTerminal(in root: URL) async throws {
        let fixture = root.appendingPathComponent("terminal fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        let kubectl = fixture.appendingPathComponent("kubectl fixture")
        let stub = #"""
        #!/bin/sh
        overlay="${KUBECONFIG%%:*}"
        context=$(/usr/bin/plutil -extract current-context raw -o - "$overlay") || exit 2
        namespace=$(/usr/bin/plutil -extract contexts.0.context.namespace raw -o - "$overlay") || exit 2
        printf '%s|%s|%s|%s|%s|%s\n' "$context" "$namespace" "${KUBECONFIG#*:}" "${AWS_PROFILE-}" "${AWS_DEFAULT_PROFILE-}" "$1"
        """# + "\n"
        try Data(stub.utf8).write(to: kubectl)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: kubectl.path)
        let primaryBase = fixture.appendingPathComponent("primary config")
        let alternateBase = fixture.appendingPathComponent("alternate config")
        try Data("[]".utf8).write(to: primaryBase)
        try Data("{}".utf8).write(to: alternateBase)
        func connection(_ name: String, base: URL, profile: String, profileKey: String) -> DesktopConnection {
            let context = KubernetesContext(name: name, context: .init(cluster: name, user: "fixture", namespace: nil))
            let otherProfileKey = profileKey == "AWS_PROFILE" ? "AWS_DEFAULT_PROFILE" : "AWS_PROFILE"
            let overrides = CommandEnvironmentOverrides(variables: [profileKey: profile], unset: [otherProfileKey])
            return .init(context: context, executable: kubectl.path,
                         environment: overrides.applying(to: ["KUBECONFIG": base.path, "PATH": fixturePath]),
                         environmentOverrides: overrides)
        }

        let primary = connection("dev's fixture", base: primaryBase, profile: "dev profile", profileKey: "AWS_PROFILE")
        let alternate = connection("qa fixture", base: alternateBase, profile: "qa profile", profileKey: "AWS_DEFAULT_PROFILE")
        let userStartup = fixture.appendingPathComponent("fixture startup", isDirectory: true)
        try FileManager.default.createDirectory(at: userStartup, withIntermediateDirectories: true)
        try Data("PROMPT='fixture> '\nunsetopt PROMPT_SP\nprint -r -- fixture-startup-ready\n".utf8)
            .write(to: userStartup.appendingPathComponent(".zshrc"))
        let environment = ["HOME": fixture.path, "ZDOTDIR": userStartup.path, "PATH": fixturePath,
                           "AWS_PROFILE": "local profile"]
        var shell = try DesktopLocalShell(under: fixture)
        defer { shell.close() }
        try shell.synchronize(connection: primary, namespace: .named("dev"), readOnly: false)
        var output = ""
        var exitStatus: Int32?
        let terminal = try DesktopPTY(shell: shell.command(environment: environment), workingDirectory: fixture) { data in
            DispatchQueue.main.async { output += String(decoding: data, as: UTF8.self) }
        } didExit: { code in
            DispatchQueue.main.async { exitStatus = code }
        }
        defer { terminal.stop() }
        func expectLine(_ line: String) async throws {
            try await wait { output.contains(line + "\r\n") || exitStatus != nil }
            check(exitStatus == nil && output.contains(line + "\r\n"), "local terminal produced \(line)")
        }
        try await expectLine("fixture-startup-ready")
        terminal.send("kubectl first\r")
        try await expectLine("dev's fixture|dev|\(primaryBase.path)|dev profile||first")
        try shell.synchronize(connection: primary, namespace: .named("dev-two"), readOnly: false)
        terminal.send("kubectl second\r")
        try await expectLine("dev's fixture|dev-two|\(primaryBase.path)|dev profile||second")
        try shell.synchronize(connection: alternate, namespace: .named("qa"), readOnly: false)
        terminal.send("kubectl third\r")
        try await expectLine("qa fixture|qa|\(alternateBase.path)||qa profile|third")

        let ordinary = DesktopConnection(context: alternate.context, executable: kubectl.path,
                                         environment: ["KUBECONFIG": alternateBase.path, "PATH": fixturePath])
        try shell.synchronize(connection: ordinary, namespace: .named("qa"), readOnly: false)
        terminal.send("kubectl ordinary\r")
        try await expectLine("qa fixture|qa|\(alternateBase.path)|local profile||ordinary")

        try shell.synchronize(connection: alternate, namespace: .all, readOnly: false)
        terminal.send("kubectl blocked-all; printf 'all:%s\\n' $?\r")
        try await expectLine("all:1")
        try shell.synchronize(connection: alternate, namespace: .named("qa"), readOnly: true)
        terminal.send("kubectl blocked-readonly; printf 'readonly:%s\\n' $?\r")
        try await expectLine("readonly:1")
        try shell.synchronize(connection: nil, namespace: .named("qa"), readOnly: false)
        terminal.send("kubectl blocked-disconnected; printf 'disconnected:%s\\n' $?\r")
        try await expectLine("disconnected:1")

        terminal.resize(columns: 102, rows: 33)
        terminal.send("/bin/stty size\r")
        try await expectLine("33 102")
        terminal.send("/bin/sh -c 'echo fixture-sleeping; exec /bin/sleep 20'\r")
        try await expectLine("fixture-sleeping")
        terminal.send("\u{03}")
        terminal.send("printf 'interrupt:%s\\n' ready\r")
        try await expectLine("interrupt:ready")
        terminal.send("exit 7\r")
        try await wait { exitStatus != nil }
        check(exitStatus == 7, "local terminal reports the shell exit status")

        var otherWindow = try DesktopLocalShell(under: fixture)
        defer { otherWindow.close() }
        try otherWindow.synchronize(connection: primary, namespace: .named("other"), readOnly: false)
        let other = otherWindow.command(environment: environment)
        let result = try await CommandRunner.runInMemory(.init(executable: other.executable,
            arguments: other.arguments + ["-c", "kubectl other"], environment: other.environment))
        check(result.succeeded && result.output.contains("dev's fixture|other|\(primaryBase.path)|dev profile||other"),
              "another workspace launches an independently scoped local shell")
        let primaryData = try Data(contentsOf: primaryBase)
        let alternateData = try Data(contentsOf: alternateBase)
        check(primaryData == Data("[]".utf8) && alternateData == Data("{}".utf8),
              "desktop terminal keeps base kubeconfig files unchanged")

        let session = DesktopLocalTerminalSession()
        defer { session.stop() }
        func startSession(_ namespace: String) {
            session.start(connection: primary, namespace: .named(namespace), readOnly: false, environment: environment)
        }
        startSession("dev")
        try await wait { session.display.text.contains("fixture-startup-ready") }
        check(session.scopeTitle == "dev's fixture / dev", "the terminal footer shows the published scope")
        let originalTarget = session.inputTarget
        session.synchronize(connection: primary, namespace: .all, readOnly: false)
        check(originalTarget != nil && originalTarget?.id != session.inputTarget?.id,
              "switching local terminal scope invalidates pending paste previews")
        check(session.scopeTitle == studioText("请选择具体命名空间"), "an aggregate namespace shows the reason synchronization is unavailable")
        session.synchronize(connection: primary, namespace: .named("dev"), readOnly: true)
        check(session.scopeTitle == studioText("只读 · Kubernetes 同步暂停"), "a read-only scope is shown as paused")
        session.send("printf 'old-%s\\n' session-marker\r")
        try await wait { session.display.text.contains("old-session-marker") }

        var restarts = 0
        session.restart {
            check(!session.running && !session.stopping, "restart waits for the old PTY to finish")
            restarts += 1
            startSession("next")
        }
        check(session.stopping && restarts == 0, "restart queues a new session behind the current process")
        try await wait { restarts == 1 && session.running && session.display.text.contains("fixture-startup-ready") }
        check(session.scopeTitle == "dev's fixture / next" && !session.display.text.contains("old-session-marker"),
              "restart clears the old output and publishes the new scope")
        session.send("printf 'new-%s\\n' session-marker\r")
        try await wait { session.display.text.contains("new-session-marker") }
        session.restart { restarts += 1 }
        session.stop()
        try await wait { !session.running }
        check(restarts == 1 && session.presentationStatus.phase == .stopped
            && session.scopeTitle == nil && session.display.text.contains("new-session-marker"),
              "closing cancels a queued restart and leaves prior output available")
        print("PASS embedded local shell, PTY resize and interrupt, workspace scope synchronization and isolation")
    }

    static func verifyLocalTerminalStartup(in root: URL) async throws {
        let fixture = root.appendingPathComponent("local-shell-startup", isDirectory: true)
        let files = FileManager.default
        let userBin = fixture.appendingPathComponent("user bin", isDirectory: true)
        let custom = fixture.appendingPathComponent("custom brew", isDirectory: true)
        let fallback = fixture.appendingPathComponent("fallback brew", isDirectory: true)
        func makeTool(_ name: String, in directory: URL, script: String) throws {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            let executable = directory.appendingPathComponent(name)
            try Data(("#!/bin/sh\n" + script + "\n").utf8).write(to: executable)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }
        for prefix in [custom, fallback] {
            try makeTool("brew", in: prefix.appendingPathComponent("bin"), script: "exit 99")
            try files.createDirectory(at: prefix.appendingPathComponent("sbin"), withIntermediateDirectories: true)
        }
        try makeTool("fzf", in: custom.appendingPathComponent("bin"), script: "printf 'fixture-fzf\\n'")
        try makeTool("shared-tool", in: userBin, script: "printf 'original-tool\\n'")
        try makeTool("shared-tool", in: custom.appendingPathComponent("bin"), script: "printf 'brew-tool\\n'")
        let originalPath = userBin.path + ":/usr/bin:/bin"
        let augmentedPath = originalPath + ":" + custom.path + "/bin:" + custom.path + "/sbin"
        let environment = ["PATH": originalPath, "HOMEBREW_PREFIX": custom.path, "HOME": fixture.path]
        check(DesktopLocalShell.pathIncludingHomebrew(environment) == augmentedPath,
              "Homebrew directories append after the user's original PATH")

        let existing = userBin.path + "::" + fallback.path + "/bin/:/usr/bin:/usr/bin"
        check(DesktopLocalShell.pathIncludingHomebrew(["PATH": existing], fallbackPrefixes: [custom.path])
              == existing + ":" + fallback.path + "/sbin",
              "the inherited brew wins and existing PATH spellings, duplicates, and empty entries are preserved")
        check(DesktopLocalShell.pathIncludingHomebrew(["PATH": originalPath, "HOMEBREW_PREFIX": "/missing"],
                                                     fallbackPrefixes: [fallback.path, custom.path])
              == originalPath + ":" + fallback.path + "/bin:" + fallback.path + "/sbin",
              "fallback discovery selects the first valid installation")
        check(DesktopLocalShell.pathIncludingHomebrew(["PATH": originalPath], fallbackPrefixes: ["/missing"]) == originalPath,
              "PATH is unchanged when Homebrew cannot be found")

        let startup = #"""
        print -r -- "fzf-path=$(command -v fzf)"
        fzf --version
        shared-tool
        PROMPT='%n@%m %1~ %# '
        RPROMPT=''
        unset NO_COLOR
        setopt promptpercent
        """#
        try Data(startup.utf8).write(to: fixture.appendingPathComponent(".zshrc"))
        let shell = try DesktopLocalShell(under: fixture)
        defer { shell.close() }
        let command = shell.command(environment: environment)
        let result = try await CommandRunner.runInMemory(.init(executable: command.executable,
            arguments: command.arguments + ["-c", ":"], environment: command.environment))
        check(result.succeeded && result.output.contains("fzf-path=" + custom.path + "/bin/fzf")
            && result.output.contains("fixture-fzf") && result.output.contains("original-tool"),
              "the user's startup file can run fzf while conflicting executables keep their original precedence")

        let session = DesktopLocalTerminalSession()
        defer { session.stop() }
        session.resize(columns: 24, rows: 24)
        session.start(connection: nil, namespace: .all, readOnly: false, environment: environment)
        let promptColors: [DesktopTerminalScreen.Color] = [.indexed(2), .indexed(4), .indexed(5)]
        do {
            try await wait {
                var visibleColors: [DesktopTerminalScreen.Color] = []
                for color in session.display.styledRuns.compactMap(\.style.foreground) where color != visibleColors.last {
                    visibleColors.append(color)
                }
                return visibleColors == promptColors
            }
        } catch {
            let display = session.display
            throw DesktopReadError("Fixture default prompt did not render the expected colors. Output: \(display.text.debugDescription)")
        }
        session.send("cd /usr\r")
        try await wait {
            let display = session.display
            let pathRuns = display.styledRuns.reversed().prefix { $0.style.foreground == .indexed(5) }.reversed()
            let text = display.text as NSString
            return pathRuns.map { text.substring(with: $0.range) }.joined() == "/usr"
        }
        session.stop()
        try await wait { !session.running }

        try Data("PROMPT='custom prompt> '\n".utf8).write(to: fixture.appendingPathComponent(".zshrc"))
        session.start(connection: nil, namespace: .all, readOnly: false, environment: environment)
        try await wait { session.display.text.contains("custom prompt> ") }
        check(session.display.styledRuns.isEmpty, "a custom prompt remains unmodified")
        session.stop()
        try await wait { !session.running }
        print("PASS local terminal Homebrew PATH order, fzf lookup at startup, and default and custom prompt rendering")
    }
}
