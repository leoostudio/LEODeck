import Darwin
import Foundation

enum DesktopContainerOperation: String, CaseIterable {
    case shell, attach

    var title: String {
        switch self {
        case .shell: studioText("原生 Shell")
        case .attach: studioText("附着到容器")
        }
    }

    var subresource: String { self == .shell ? "exec" : "attach" }

    func command(for target: MaintenanceTarget, container: PodResult.Container) -> Command {
        var arguments = [subresource, target.argument, "--container", container.name]
        if self == .shell || container.stdin { arguments.append("-i") }
        if self == .shell || (container.stdin && container.tty) { arguments.append("-t") }
        if self == .shell { arguments += ["--", "/bin/sh"] }
        return target.command(arguments, requestTimeout: "0")
    }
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
        guard !text.isEmpty else { return }
        let bytes = Data(text.utf8.prefix(64 * 1024))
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

struct DesktopTerminalScreen {
    struct Cursor: Equatable, Sendable {
        let utf16Offset: Int
        let virtualColumns: Int
    }

    struct Display: Equatable, Sendable {
        let text: String
        let cursor: Cursor?
    }

    private var lines: [[Character]] = [[]]
    private var row = 0
    private var column = 0
    private var columns = 80
    private var height = 24
    private var saved = (0, 0)
    private var sequence: String?
    private var pendingUTF8 = Data()
    private var primary: (lines: [[Character]], row: Int, column: Int)?
    private var cursorVisible = true

    var display: Display {
        let renderedLines = lines.map { String($0) }
        let text = renderedLines.joined(separator: "\n")
        guard cursorVisible, lines.indices.contains(row) else { return Display(text: text, cursor: nil) }
        let offset = renderedLines.prefix(row).reduce(0) { $0 + $1.utf16.count + 1 }
            + String(lines[row].prefix(column)).utf16.count
        return Display(text: text, cursor: Cursor(utf16Offset: offset, virtualColumns: max(0, column - lines[row].count)))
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
            if column >= lines[row].count { lines[row] += Array(repeating: " ", count: column - lines[row].count + 1) }
            lines[row][column] = Character(scalar)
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
                for index in 0..<min(column + 1, lines[row].count) { lines[row][index] = " " }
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
}
