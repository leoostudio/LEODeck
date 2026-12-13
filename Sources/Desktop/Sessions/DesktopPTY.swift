import Darwin
import Foundation

/// Binds the exact clipboard snapshot to the session and scope being reviewed.
struct DesktopTerminalPaste {
    struct Target: Equatable {
        let id: UUID
        let title: String
    }
    enum Choice { case cancel, stripTrailingNewlines, original }

    static let byteLimit = 64 * 1024
    let text: String
    let target: Target

    var tooLarge: Bool { text.utf8.count > Self.byteLimit }
    var needsReview: Bool {
        text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }
    }
    var hasTrailingNewline: Bool { text.last?.isNewline == true }
    var lineCount: Int { text.lazy.filter(\.isNewline).count + (hasTrailingNewline ? 0 : 1) }
    var preview: String {
        var result = ""
        for scalar in text.unicodeScalars {
            if scalar == "\n" { result += "↵\n" }
            else if CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar) {
                result += String(format: "<U+%04X>", scalar.value)
            } else { result.unicodeScalars.append(scalar) }
        }
        return result
    }

    func deliver(_ choice: Choice, to current: Target?, send: (String) -> Void) {
        guard !tooLarge, target == current, choice != .cancel else { return }
        var value = text
        if choice == .stripTrailingNewlines {
            while value.last?.isNewline == true { value.removeLast() }
        }
        if !value.isEmpty { send(value) }
    }
}

enum DesktopContainerOperation: String, CaseIterable {
    case shell, attach

    var title: String {
        switch self {
        case .shell: studioText("原生 Shell")
        case .attach: studioText("附着到容器")
        }
    }

    var subresource: String { self == .shell ? "exec" : "attach" }

    var sessionDescription: String {
        switch self {
        case .shell: studioText("在容器内启动一个新的 /bin/sh，供你输入命令。")
        case .attach: studioText("连接容器已有进程的输入和输出，输入取决于容器配置。")
        }
    }

    func canUseDefaultPrompt(for target: MaintenanceTarget, container: PodResult.Container) async throws -> Bool {
        guard self == .shell else { return false }
        // Bash can unset an inherited PS1 in a noninteractive shell. Check it before running any shell.
        let invocation = target.command(["exec", target.argument, "--container", container.name, "--", "printenv", "PS1"],
                                        requestTimeout: "3s")
        // Absence is the expected exit status. Keep this internal check out of command history.
        let probe = Command(executable: invocation.executable, arguments: invocation.arguments, environment: invocation.environment)
        do {
            let result = try await CommandRunner.runInMemory(probe, timeout: 3, outputLimit: 256)
            return result.exitCode == 1 && !result.timedOut && !result.truncated && result.stdout.isEmpty
                && result.errorText.split(whereSeparator: \.isNewline).contains("command terminated with exit code 1")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return false
        }
    }

    func command(for target: MaintenanceTarget, container: PodResult.Container, useDefaultPrompt: Bool = false) -> Command {
        var arguments = [subresource, target.argument, "--container", container.name]
        if self == .shell || container.stdin { arguments.append("-i") }
        if self == .shell || (container.stdin && container.tty) { arguments.append("-t") }
        if self == .shell {
            arguments += ["--", "/bin/sh"]
            if useDefaultPrompt {
                arguments += ["-c", Self.defaultPromptScript, "leo-deck", target.resource.name]
            }
        }
        return target.command(arguments, requestTimeout: "0")
    }

    private static let defaultPromptScript = #"""
    if [ "${ENV:+x}${PROMPT_COMMAND+x}" ]; then
        exec /bin/sh -i
    fi

    prompt_uid=$(id -u 2>/dev/null) || prompt_uid=
    LEODECK_PROMPT_USER=$(id -un 2>/dev/null) || LEODECK_PROMPT_USER=${prompt_uid:-${USER:-${LOGNAME:-?}}}
    LEODECK_PROMPT_POD=$1
    export LEODECK_PROMPT_USER LEODECK_PROMPT_POD
    prompt_sign='$'
    if [ "$prompt_uid" = 0 ]; then prompt_sign='#'; fi

    # Bash and BusyBox's line editor need their ANSI sequences marked as zero-width.
    shell_path=$(readlink /bin/sh 2>/dev/null) || shell_path=
    case ${BASH_VERSION:+bash}$shell_path in
        *bash*|*busybox*|*/ash|ash) sgr='\[\033[%sm\]' ;;
        *) sgr='\033[%sm' ;;
    esac
    green=$(printf "$sgr" 32)
    blue=$(printf "$sgr" 34)
    purple=$(printf "$sgr" 35)
    reset=$(printf "$sgr" 0)
    PS1=$(printf '%s${LEODECK_PROMPT_USER}%s@%s${LEODECK_PROMPT_POD}%s:%s${PWD}%s %s ' \
            "$green" "$reset" "$blue" "$reset" "$purple" "$reset" "$prompt_sign")
    export PS1
    exec /bin/sh -i
    """#
}

final class DesktopPTY: @unchecked Sendable {
    private enum Child {
        case process(Process, group: pid_t?)
        case shell(pid_t)

        func signal(_ signal: Int32) {
            switch self {
            case .process(let process, let group):
                guard process.isRunning else { return }
                kill(group.map { -$0 } ?? process.processIdentifier, signal)
            case .shell(let pid):
                if kill(-pid, signal) == -1 { kill(pid, signal) }
            }
        }
    }

    private let child: Child
    private let lock = NSLock()
    private var master: Int32

    convenience init(_ command: Command, output: @escaping @Sendable (Data) -> Void,
                     didExit: @escaping @Sendable (Int32) -> Void) throws {
        var master: Int32 = -1
        var slave: Int32 = -1
        var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&master, &slave, nil, nil, &size) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        _ = fcntl(slave, F_SETFD, FD_CLOEXEC)
        let handle = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
        let process = CommandRunner.makeProcess(command)
        process.environment?["TERM"] = "vt100"
        process.standardInput = handle
        process.standardOutput = handle
        process.standardError = handle
        do { try process.run() }
        catch { Darwin.close(master); throw error }
        try? handle.close()
        let pid = process.processIdentifier
        let group = getpgid(pid) == pid ? pid : nil
        self.init(master: master, child: .process(process, group: group), output: output, didExit: didExit)
    }

    convenience init(shell command: Command, workingDirectory: URL, output: @escaping @Sendable (Data) -> Void,
                     didExit: @escaping @Sendable (Int32) -> Void) throws {
        var environment = command.environment
        environment["TERM"] = "vt100"
        var arguments = ([command.executable] + command.arguments).map { strdup($0) }
        var variables = environment.map { strdup("\($0.key)=\($0.value)") }
        defer {
            arguments.forEach { free($0) }
            variables.forEach { free($0) }
        }
        guard !arguments.contains(nil), !variables.contains(nil) else { throw POSIXError(.ENOMEM) }
        arguments.append(nil)
        variables.append(nil)
        var master: Int32 = -1
        var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
        let pid = command.executable.withCString { executable in
            workingDirectory.path.withCString { directory in
                arguments.withUnsafeMutableBufferPointer { argv in
                    variables.withUnsafeMutableBufferPointer { envp in
                        let childArguments = argv.baseAddress!
                        let childEnvironment = envp.baseAddress!
                        let pid = forkpty(&master, nil, nil, &size)
                        // The child can only use async-signal-safe calls until exec.
                        if pid == 0 {
                            if chdir(directory) != 0 { _exit(126) }
                            execve(executable, childArguments, childEnvironment)
                            _exit(127)
                        }
                        return pid
                    }
                }
            }
        }
        guard pid > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        self.init(master: master, child: .shell(pid), output: output, didExit: didExit)
    }

    private init(master: Int32, child: Child, output: @escaping @Sendable (Data) -> Void,
                 didExit: @escaping @Sendable (Int32) -> Void) {
        self.master = master
        self.child = child

        DispatchQueue.global(qos: .userInitiated).async {
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(master, $0.baseAddress, $0.count) }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                output(Data(buffer.prefix(count)))
            }
            didExit(self.waitForExit())
        }
    }

    private func waitForExit() -> Int32 {
        switch child {
        case .process(let process, _):
            process.waitUntilExit()
            lock.withLock { closeMaster() }
            return process.terminationStatus
        case .shell(let pid):
            // Keep the PID reserved until reaping and disabling further signals under the lock.
            var info = siginfo_t()
            while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == -1 && errno == EINTR {}
            return lock.withLock {
                defer { closeMaster() }
                var status: Int32 = 0
                var result: pid_t
                repeat { result = waitpid(pid, &status, 0) } while result == -1 && errno == EINTR
                guard result == pid else { return 1 }
                let signal = status & 0x7f
                return signal == 0 ? (status >> 8) & 0xff : 128 + signal
            }
        }
    }

    private func closeMaster() {
        Darwin.close(master)
        master = -1
    }

    private let inputQueue = DispatchQueue(label: "LEOStudio.terminal.input")

    func send(_ text: String) {
        guard !text.isEmpty, text.utf8.count <= DesktopTerminalPaste.byteLimit else { return }
        let bytes = Data(text.utf8)
        inputQueue.async {
            let fd = self.lock.withLock { self.master < 0 ? -1 : dup(self.master) }
            guard fd >= 0 else { return }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try? handle.write(contentsOf: bytes)
        }
    }

    func resize(columns: Int, rows: Int) {
        lock.withLock {
            guard master >= 0 else { return }
            var size = winsize(ws_row: UInt16(clamping: rows), ws_col: UInt16(clamping: columns), ws_xpixel: 0, ws_ypixel: 0)
            if ioctl(master, TIOCSWINSZ, &size) == 0, case .process(let process, _) = child, process.isRunning {
                kill(process.processIdentifier, SIGWINCH)
            }
        }
    }

    func stop() {
        let stopping = lock.withLock {
            guard master >= 0 else { return false }
            switch child {
            case .process: child.signal(SIGTERM)
            case .shell: child.signal(SIGHUP)
            }
            return true
        }
        guard stopping else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
            self.lock.withLock {
                if self.master >= 0 { self.child.signal(SIGKILL) }
            }
        }
    }
}

final class DesktopTerminalOutput: @unchecked Sendable {
    private let queue = DispatchQueue(label: "LEOStudio.terminal.output", qos: .userInitiated)
    private let publish: @MainActor @Sendable (DesktopTerminalScreen.Display) -> Void
    private var screen = DesktopTerminalScreen()
    private var needsRender = false
    private var renderPending = false
    private var finished = false

    init(columns: Int, rows: Int, publish: @escaping @MainActor @Sendable (DesktopTerminalScreen.Display) -> Void) {
        self.publish = publish
        screen.resize(columns: columns, rows: rows)
    }

    func receive(_ bytes: Data) {
        // The PTY reader waits for parsing here, so bursts cannot build up a second raw output buffer.
        queue.sync {
            screen.receive(bytes)
            needsRender = true
            scheduleRender()
        }
    }

    func resize(columns: Int, rows: Int) {
        queue.async { self.screen.resize(columns: columns, rows: rows) }
    }

    func finish(_ didExit: @escaping @MainActor @Sendable () -> Void) {
        queue.async {
            self.finished = true
            // Deliver the last parsed bytes before the session handles process exit or restarts.
            let finalDisplay = self.needsRender ? self.screen.display : nil
            DispatchQueue.main.async {
                if let finalDisplay { self.publish(finalDisplay) }
                didExit()
            }
        }
    }

    private func scheduleRender() {
        guard needsRender, !renderPending, !finished else { return }
        renderPending = true
        queue.asyncAfter(deadline: .now() + .milliseconds(16)) {
            guard !self.finished else { return }
            self.needsRender = false
            let display = self.screen.display
            DispatchQueue.main.async {
                self.publish(display)
                // Keep at most one regular display queued while the main thread is busy.
                self.queue.async {
                    self.renderPending = false
                    self.scheduleRender()
                }
            }
        }
    }
}

struct DesktopTerminalScreen {
    enum Color: Equatable, Sendable {
        case indexed(UInt8)
        case rgb(UInt8, UInt8, UInt8)
    }

    struct Style: Equatable, Sendable {
        var foreground: Color?
        var background: Color?
        var bold = false

        static let plain = Self()
    }

    struct StyledRun: Equatable, Sendable {
        let range: NSRange
        let style: Style
    }

    struct Cursor: Equatable, Sendable {
        let utf16Offset: Int
        let virtualColumns: Int
    }

    struct Display: Equatable, Sendable {
        let text: String
        let styledRuns: [StyledRun]
        let cursor: Cursor?
    }

    private struct Cell {
        var character: Character = " "
        var style: Style = .plain
    }

    private var lines: [[Cell]] = [[]]
    private var row = 0
    private var column = 0
    private var columns = 80
    private var height = 24
    private var saved = (0, 0)
    private var sequence: String?
    private var pendingUTF8 = Data()
    private var primary: (lines: [[Cell]], row: Int, column: Int)?
    private var cursorVisible = true
    private var style = Style.plain

    var display: Display {
        var text = ""
        var offset = 0
        var cursor: Cursor?
        var runs: [StyledRun] = []
        for (lineIndex, line) in lines.enumerated() {
            if lineIndex > 0 { text.append("\n"); offset += 1 }
            var runStart = offset
            var runStyle = Style.plain
            for (cellIndex, cell) in line.enumerated() {
                if cursorVisible, lineIndex == row, cellIndex == column {
                    cursor = Cursor(utf16Offset: offset, virtualColumns: 0)
                }
                if cell.style != runStyle {
                    if runStyle != .plain {
                        runs.append(.init(range: NSRange(location: runStart, length: offset - runStart), style: runStyle))
                    }
                    runStart = offset
                    runStyle = cell.style
                }
                text.append(cell.character)
                offset += cell.character.utf16.count
            }
            if runStyle != .plain {
                runs.append(.init(range: NSRange(location: runStart, length: offset - runStart), style: runStyle))
            }
            if cursorVisible, lineIndex == row, column >= line.count {
                cursor = Cursor(utf16Offset: offset, virtualColumns: column - line.count)
            }
        }
        return Display(text: text, styledRuns: runs, cursor: cursor)
    }

    mutating func resize(columns: Int, rows: Int) {
        self.columns = max(20, min(240, columns))
        height = max(4, min(160, rows))
    }

    mutating func receive(_ bytes: Data) {
        pendingUTF8.append(bytes)
        let pending = pendingUTF8.suffix(4)
        var remaining = 0
        for (distance, byte) in pending.reversed().enumerated() {
            if byte < 0x80 { break }
            if byte >= 0xC2 && byte <= 0xF4 {
                let length = byte < 0xE0 ? 2 : byte < 0xF0 ? 3 : 4
                if length > distance + 1 { remaining = distance + 1 }
                break
            }
        }
        let complete = pendingUTF8.dropLast(remaining)
        for char in String(decoding: complete, as: UTF8.self).unicodeScalars { receive(char) }
        pendingUTF8 = Data(pendingUTF8.suffix(remaining))
    }

    private mutating func receive(_ scalar: UnicodeScalar) {
        let code = scalar.value
        if var current = sequence {
            if current.isEmpty {
                switch code {
                case 91: sequence = "["; return
                case 93: sequence = "]"; return
                case 40, 41: sequence = "("; return
                case 55: saved = (row, column)
                case 56: (row, column) = saved
                case 68: step()
                case 69: column = 0; step()
                case 99:
                    lines = [[]]
                    row = 0
                    column = 0
                    cursorVisible = true
                    style = .plain
                default: break
                }
                sequence = nil
            } else if current.first == "]" {
                if code == 7 || (code == 92 && current.last == "\u{1B}") { sequence = nil }
                else { sequence = code == 27 ? "]\u{1B}" : "]" }
            } else if current == "(" {
                sequence = nil
            } else if (0x40...0x7E).contains(code) {
                control(Character(scalar), arguments: String(current.dropFirst()))
                sequence = nil
            } else if current.count < 96 {
                current.unicodeScalars.append(scalar)
                sequence = current
            } else { sequence = nil }
            return
        }
        switch code {
        case 27: sequence = ""
        case 13: column = 0
        case 10, 11, 12: step()
        case 8: column = max(0, column - 1)
        case 9: column = min(columns, (column / 8 + 1) * 8)
        case 32...126, 160...0x10FFFF:
            if column >= columns { column = 0; step() }
            ensureRow()
            if column >= lines[row].count { lines[row] += Array(repeating: Cell(), count: column - lines[row].count + 1) }
            lines[row][column] = Cell(character: Character(scalar), style: style)
            column += 1
        default: break
        }
    }

    private mutating func step() {
        row += 1
        ensureRow()
        if lines.count > 1200 {
            lines.removeFirst(200)
            row -= 200
            saved.0 = max(0, saved.0 - 200)
        }
    }

    private mutating func ensureRow() {
        while lines.count <= row { lines.append([]) }
    }

    private mutating func control(_ code: Character, arguments: String) {
        if code == "m" { applyStyle(arguments); return }
        let numbers = arguments.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
        let value = min(max(1, numbers.first ?? 1), max(240, height))
        let top = max(0, lines.count - height)
        switch code {
        case "A": row = max(top, row - value)
        case "B": row = min(top + height - 1, row + value); ensureRow()
        case "C": column = min(columns - 1, column + value)
        case "D": column = max(0, column - value)
        case "G": column = min(columns - 1, value - 1)
        case "H", "f":
            row = top + min(height, value) - 1
            column = min(columns, max(1, numbers.dropFirst().first ?? 1)) - 1
            ensureRow()
        case "s": saved = (row, column)
        case "u": (row, column) = saved
        case "K":
            ensureRow()
            if numbers.first == 2 { lines[row] = [] }
            else if numbers.first == 1 {
                for index in 0..<min(column + 1, lines[row].count) { lines[row][index] = Cell() }
            } else { lines[row] = Array(lines[row].prefix(column)) }
        case "J":
            if numbers.first == 2 { lines = [[]]; row = 0; column = 0 }
            else if numbers.first ?? 0 == 0 {
                ensureRow()
                lines = Array(lines.prefix(row + 1))
                lines[row] = Array(lines[row].prefix(column))
            }
        case "h" where arguments == "?25": cursorVisible = true
        case "l" where arguments == "?25": cursorVisible = false
        case "h" where ["?47", "?1047", "?1049"].contains(arguments):
            if primary == nil { primary = (lines, row, column); lines = [[]]; row = 0; column = 0 }
        case "l" where ["?47", "?1047", "?1049"].contains(arguments):
            if let old = primary { (lines, row, column) = old; primary = nil }
        default: break
        }
    }

    private mutating func applyStyle(_ arguments: String) {
        let parameters: [Substring] = arguments.isEmpty ? [""] : arguments.split(separator: ";", omittingEmptySubsequences: false)
        var index = 0
        while index < parameters.count {
            let parameter = parameters[index]
            index += 1
            guard let code = parameter.isEmpty ? 0 : Int(parameter) else { continue }
            switch code {
            case 0: style = .plain
            case 1: style.bold = true
            case 22: style.bold = false
            case 30...37: style.foreground = .indexed(UInt8(code - 30))
            case 39: style.foreground = nil
            case 40...47: style.background = .indexed(UInt8(code - 40))
            case 49: style.background = nil
            case 90...97: style.foreground = .indexed(UInt8(code - 82))
            case 100...107: style.background = .indexed(UInt8(code - 92))
            case 38, 48:
                guard index < parameters.count else { return }
                let mode = parameters[index]
                index += 1
                let componentCount = mode == "5" ? 1 : mode == "2" ? 3 : 0
                guard componentCount > 0, index + componentCount <= parameters.count else { return }
                let components = parameters[index..<(index + componentCount)].compactMap { UInt8($0) }
                index += componentCount
                guard components.count == componentCount else { continue }
                let color: Color = componentCount == 1 ? .indexed(components[0]) : .rgb(components[0], components[1], components[2])
                if code == 38 { style.foreground = color } else { style.background = color }
            default: break
            }
        }
    }
}
