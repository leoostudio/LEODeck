import Foundation
import SQLite3
import Synchronization

enum CommandHistory {
    enum Category: String, CaseIterable, Codable, Identifiable, Sendable {
        case query, diagnostics, write, helm, environment
        var id: Self { self }
        var title: String {
            switch self {
            case .query: studioText("资源查询")
            case .diagnostics: studioText("故障排查")
            case .write: studioText("写入操作")
            case .helm: "Helm"
            case .environment: studioText("环境与认证")
            }
        }
    }

    enum Source: String, Codable, Sendable {
        case resourceBrowser, inspector, maintenance, menuBar, helm, pulse, settings, backgroundRefresh
        var title: String {
            switch self {
            case .resourceBrowser: studioText("资源浏览器")
            case .inspector: studioText("资源检查器")
            case .maintenance: studioText("工作负载维护")
            case .menuBar: studioText("菜单栏快捷操作")
            case .helm: "Helm"
            case .pulse: studioText("概览")
            case .settings: studioText("环境设置")
            case .backgroundRefresh: studioText("后台刷新")
            }
        }
    }

    enum Status: String, CaseIterable, Codable, Identifiable, Sendable {
        case success, failed, timeout, cancelled, launchFailed
        var id: Self { self }
        var isError: Bool { self == .failed || self == .launchFailed || self == .timeout }
        var title: String {
            switch self {
            case .success: studioText("成功")
            case .failed: studioText("失败")
            case .timeout: studioText("超时")
            case .cancelled: studioText("已取消")
            case .launchFailed: studioText("启动失败")
            }
        }
    }

    enum Scope: Codable, Sendable, Equatable {
        case local, cluster, allNamespaces, namespace(String)
        var title: String {
            switch self {
            case .local: studioText("本机")
            case .cluster: studioText("集群级")
            case .allNamespaces: studioText("全部命名空间")
            case .namespace(let name): name
            }
        }

        static func from(arguments: [String]) -> Self {
            if arguments.contains("--all-namespaces") || arguments.contains("-A") { return .allNamespaces }
            if let option = arguments.firstIndex(where: { $0 == "--namespace" || $0 == "-n" }),
               let name = arguments.dropFirst(option + 1).first, KubernetesResourceKind.validNamespace(name) {
                return .namespace(name)
            }
            return .cluster
        }
    }

    struct Metadata: Codable, Sendable {
        let summary: String
        let category: Category
        let source: Source
        let context: String?
        let scope: Scope

        init(_ summary: String, category: Category, source: Source, context: String? = nil, scope: Scope = .local) {
            self.summary = summary
            self.category = category
            self.source = source
            self.context = context.map { Self.recordableContext($0) ?? "…" }
            self.scope = scope
        }

        static func recordableContext(_ value: String) -> String? {
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " ._:/@-"))
            guard !value.isEmpty, value.utf8.count <= 253, !value.contains("://"),
                  value.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
            return value
        }

        static func kubectl(_ arguments: [String], context: String, scope: Scope,
                            resource: String? = nil, category override: Category? = nil,
                            source sourceOverride: Source? = nil) -> Self {
            let verb = arguments.first ?? ""
            let category: Category
            let source: Source
            var summary = "kubectl"
            switch verb {
            case "get", "api-resources", "api-versions", "version":
                category = arguments.dropFirst().first == "events" ? .diagnostics : .query
                source = category == .diagnostics ? .inspector : .resourceBrowser
            case "describe", "logs", "top", "auth", "diff":
                category = .diagnostics
                source = .inspector
            case "rollout" where ["status", "history"].contains(arguments.dropFirst().first ?? ""):
                category = .diagnostics
                source = .inspector
            case "apply", "create", "delete", "edit", "patch", "replace", "scale", "rollout", "cordon",
                 "uncordon", "drain", "label", "annotate":
                category = .write
                source = .maintenance
            default:
                return .init(summary + " …", category: override ?? .diagnostics, source: sourceOverride ?? .inspector,
                             context: context, scope: scope)
            }
            summary += " " + verb
            if verb == "rollout", let action = arguments.dropFirst().first,
               ["status", "history", "restart", "undo", "pause", "resume"].contains(action) {
                summary += " " + action
            }
            let operands = arguments.dropFirst(verb == "rollout" ? 2 : 1)
            if let target = resource ?? operands.first,
               ["get", "describe", "logs", "top", "patch", "delete", "scale", "rollout"].contains(verb),
               isResourceReference(target) {
                summary += " " + target
                if resource == nil, ["get", "describe"].contains(verb), !target.contains("/"),
                   let name = operands.dropFirst().first, KubernetesResourceKind.validName(name) {
                    summary += " " + name
                }
            } else if operands.first == "--raw" {
                summary += " --raw …"
            }
            return .init(summary, category: override ?? category, source: sourceOverride ?? source, context: context, scope: scope)
        }

        static func helm(_ arguments: [String], context: String, scope: Scope) -> Self {
            let operation = arguments.first ?? ""
            let words = operation == "get" ? 2 : 1
            let allowed = ["list", "history", "status", "get"]
            var summary = allowed.contains(operation) ? "helm " + operation : "helm …"
            if operation == "get", let name = arguments.dropFirst().first, ["values", "manifest"].contains(name) {
                summary += " " + name
            }
            if ["history", "status", "get"].contains(operation),
               let release = arguments.dropFirst(words).first, KubernetesResourceKind.validName(release) {
                summary += " " + release
            }
            return .init(summary, category: .helm, source: .helm, context: context, scope: scope)
        }

        private static func isResourceReference(_ value: String) -> Bool {
            let components = value.split(separator: "/", omittingEmptySubsequences: false)
            return (1...2).contains(components.count) && components.allSatisfy { KubernetesResourceKind.validName(String($0)) }
        }
    }

    enum Diagnosis: String, Codable, Sendable {
        case permission, credentialPlugin, authentication, connection, missing, timeout, truncated, failed
        case launchFailed, cancelled, success

        init(_ result: CommandResult) {
            if result.timedOut { self = .timeout; return }
            if result.succeeded { self = result.truncated ? .truncated : .success; return }
            let error = result.errorText.lowercased()
            if error.contains("deadline exceeded") || error.contains("i/o timeout") { self = .timeout }
            else if error.contains("forbidden") || error.contains("permission denied") { self = .permission }
            else if error.contains("exec: executable"), error.contains("not found") { self = .credentialPlugin }
            else if ["expiredtoken", "token has expired", "unauthorized", "provide credentials",
                     "getting credentials", "unable to locate credentials"].contains(where: error.contains) { self = .authentication }
            else if ["unable to connect", "connection refused", "x509:"].contains(where: error.contains) { self = .connection }
            else if error.contains("notfound") || error.contains("not found") { self = .missing }
            else { self = .failed }
        }

        var title: String {
            switch self {
            case .permission: studioText("当前身份没有执行此操作的权限")
            case .credentialPlugin: studioText("找不到 kubeconfig 的凭据插件。请检查插件安装和 PATH。")
            case .authentication: studioText("认证失败，请检查 kubeconfig 和凭据，或重新登录凭据插件。")
            case .connection: studioText("无法连接 Kubernetes API，请检查地址、网络和 TLS 配置。")
            case .missing: studioText("找不到目标资源或依赖，请查看诊断信息")
            case .timeout: studioText("命令超时，请检查连接后重试")
            case .truncated: studioText("命令已完成，输出达到大小限制。")
            case .failed: studioText("命令执行失败，请查看诊断信息")
            case .launchFailed: studioText("无法启动工具，请检查可执行文件路径和权限。")
            case .cancelled: studioText("命令已取消。")
            case .success: studioText("命令已完成。")
            }
        }
    }

    struct Entry: Codable, Identifiable, Sendable {
        let id: UUID
        let startedAt: Date
        let duration: TimeInterval
        let metadata: Metadata
        let source: Source
        let status: Status
        let exitCode: Int32?
        let diagnosis: Diagnosis
    }

    struct Recording: Sendable {
        let store: CommandHistoryStore
        private let metadata: Metadata
        private let source: Source
        private let startedAt = Date.now
        private let uptime = ProcessInfo.processInfo.systemUptime

        init?(_ metadata: Metadata?) {
            guard let metadata, let store = CommandHistory.store else { return nil }
            self.store = store
            self.metadata = metadata
            source = CommandHistory.source ?? metadata.source
        }

        func entry(for result: CommandResult) -> Entry {
            let diagnosis = Diagnosis(result)
            let status: Status = diagnosis == .timeout ? .timeout : result.succeeded ? .success : .failed
            return entry(status, diagnosis: diagnosis, exitCode: result.exitCode)
        }

        func entry(_ status: Status, diagnosis: Diagnosis, exitCode: Int32? = nil) -> Entry {
            .init(id: UUID(), startedAt: startedAt, duration: ProcessInfo.processInfo.systemUptime - uptime,
                  metadata: metadata, source: source, status: status, exitCode: exitCode, diagnosis: diagnosis)
        }
    }

    enum Range: Int, CaseIterable, Identifiable, Sendable {
        case fifteenMinutes = 15, halfHour = 30, sixHours = 360, day = 1_440, week = 10_080
        var id: Self { self }
        var seconds: TimeInterval { TimeInterval(rawValue) * 60 }
        var bucketCount: Int {
            switch self {
            case .fifteenMinutes: 5
            case .halfHour, .sixHours: 6
            case .day: 8
            case .week: 7
            }
        }
        var title: String {
            switch self {
            case .fifteenMinutes: studioText("最近 15 分钟")
            case .halfHour: studioText("最近半小时")
            case .sixHours: studioText("最近 6 小时")
            case .day: studioText("最近 24 小时")
            case .week: studioText("最近 7 天")
            }
        }
    }

    enum Tool: CaseIterable, Identifiable, Sendable {
        case kubectl, helm, aws, docker, lsof, other
        var id: Self { self }
        var title: String {
            switch self {
            case .kubectl: "kubectl"
            case .helm: "Helm"
            case .aws: "AWS CLI"
            case .docker: "Docker"
            case .lsof: "lsof"
            case .other: studioText("其他工具")
            }
        }
        init(_ entry: Entry) {
            switch entry.metadata.summary.split(separator: " ", maxSplits: 1).first {
            case "kubectl": self = .kubectl
            case "helm": self = .helm
            case "aws": self = .aws
            case "docker": self = .docker
            case "lsof": self = .lsof
            default: self = .other
            }
        }
    }

    struct Filter: Equatable, Sendable {
        var range = Range.day
        var context: String?
        var includeBackground = true
        var tool: Tool?
        var status: Status?

        func contains(_ entry: Entry, ending now: Date) -> Bool {
            entry.startedAt >= now.addingTimeInterval(-range.seconds) && entry.startedAt <= now &&
                (context == nil || context == (entry.metadata.context ?? "")) &&
                (includeBackground || entry.source != .backgroundRefresh) &&
                (tool == nil || tool == Tool(entry)) && (status == nil || status == entry.status)
        }
    }

    struct Bucket: Identifiable {
        let id: Int
        let interval: DateInterval
        let includesEnd: Bool
        var counts: [Status: Int] = [:]
        var successfulDurations: [TimeInterval] = []

        var count: Int { counts.values.reduce(0, +) }
        var p95: TimeInterval? { CommandHistory.p95(successfulDurations) }
        func contains(_ date: Date) -> Bool {
            date >= interval.start && (date < interval.end || (includesEnd && date == interval.end))
        }
    }

    static func p95(_ samples: [TimeInterval]) -> TimeInterval? {
        guard samples.count >= 20 else { return nil }
        let rank = Int(ceil(Double(samples.count) * 0.95))
        return samples.sorted()[rank - 1]
    }

    static func buckets(_ entries: [Entry], range: Range, ending end: Date) -> [Bucket] {
        let width = range.seconds / Double(range.bucketCount)
        let start = end.addingTimeInterval(-range.seconds)
        var buckets = (0..<range.bucketCount).map { index in
            Bucket(id: index, interval: .init(start: start.addingTimeInterval(Double(index) * width), duration: width),
                   includesEnd: index == range.bucketCount - 1)
        }
        for entry in entries where entry.startedAt >= start && entry.startedAt <= end {
            let index = min(Int(entry.startedAt.timeIntervalSince(start) / width), buckets.count - 1)
            buckets[index].counts[entry.status, default: 0] += 1
            if entry.status == .success { buckets[index].successfulDurations.append(entry.duration) }
        }
        return buckets
    }

    @TaskLocal static var source: Source?
    @TaskLocal static var testStore: CommandHistoryStore?
    private static let installed = Mutex<CommandHistoryStore?>(nil)

    static var store: CommandHistoryStore? { testStore ?? installed.withLock { $0 } }

    static func install(in directory: URL) {
        installed.withLock { $0 = CommandHistoryStore(directory: directory) }
    }
}

actor CommandHistoryStore {
    private struct StorageError: Error {}
    private final class Database {
        let handle: OpaquePointer

        init(_ file: URL) throws {
            var opened: OpaquePointer?
            let result = sqlite3_open_v2(file.path, &opened, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil)
            guard result == SQLITE_OK, let handle = opened else {
                sqlite3_close(opened)
                throw StorageError()
            }
            self.handle = handle
        }

        deinit { sqlite3_close(handle) }
    }

    static let retention: TimeInterval = 7 * 24 * 3600
    private let directory: URL
    private var database: Database?
    private var listeners: [UUID: AsyncStream<Void>.Continuation] = [:]
    private(set) var writeFailed = false

    init(directory: URL) {
        self.directory = directory.appendingPathComponent("Command History", isDirectory: true)
    }

    func updates() -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        listeners[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.removeListener(id) } }
        continuation.yield(())
        return stream
    }

    private func removeListener(_ id: UUID) { listeners.removeValue(forKey: id) }

    func append(_ entry: CommandHistory.Entry) {
        do {
            let db = try connection()
            let encoded = try JSONEncoder().encode(entry)
            try execute("BEGIN IMMEDIATE", on: db)
            do {
                // Finalize the statement before leaving the borrowed buffer.
                try encoded.withUnsafeBytes { bytes in
                    try statement("INSERT INTO history (started, entry) VALUES (?, ?)", on: db) { query in
                        try check(sqlite3_bind_double(query, 1, entry.startedAt.timeIntervalSince1970))
                        try check(sqlite3_bind_blob(query, 2, bytes.baseAddress, Int32(bytes.count), nil))
                        try check(sqlite3_step(query), expected: SQLITE_DONE)
                    }
                }
                try prune(on: db, now: .now)
                try execute("COMMIT", on: db)
            } catch {
                try? execute("ROLLBACK", on: db)
                throw error
            }
            writeFailed = false
        } catch {
            writeFailed = true
        }
        for listener in listeners.values { listener.yield(()) }
    }

    func entries(now: Date = .now) throws -> [CommandHistory.Entry] {
        let db = try connection()
        try prune(on: db, now: now)
        return try statement("SELECT entry FROM history ORDER BY started DESC, sequence DESC", on: db) { query in
            let decoder = JSONDecoder()
            var entries: [CommandHistory.Entry] = []
            var code = sqlite3_step(query)
            while code == SQLITE_ROW {
                if let bytes = sqlite3_column_blob(query, 0) {
                    let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(query, 0)))
                    if let entry = try? decoder.decode(CommandHistory.Entry.self, from: data) { entries.append(entry) }
                }
                code = sqlite3_step(query)
            }
            try check(code, expected: SQLITE_DONE)
            return entries
        }
    }

    private func connection() throws -> OpaquePointer {
        if let database { return database.handle }
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let file = directory.appendingPathComponent("history.sqlite")
        let opened = try Database(file)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try check(sqlite3_busy_timeout(opened.handle, 1000))
        try execute("PRAGMA secure_delete = ON", on: opened.handle)
        try execute("CREATE TABLE IF NOT EXISTS history (sequence INTEGER PRIMARY KEY, started REAL NOT NULL, entry BLOB NOT NULL)", on: opened.handle)
        try execute("CREATE INDEX IF NOT EXISTS history_started ON history(started DESC, sequence DESC)", on: opened.handle)
        database = opened
        return opened.handle
    }

    private func prune(on db: OpaquePointer, now: Date) throws {
        try statement("DELETE FROM history WHERE started < ?", on: db) { query in
            try check(sqlite3_bind_double(query, 1, now.timeIntervalSince1970 - Self.retention))
            try check(sqlite3_step(query), expected: SQLITE_DONE)
        }
        try execute("""
            DELETE FROM history WHERE sequence IN (
                SELECT sequence FROM history ORDER BY started DESC, sequence DESC LIMIT -1 OFFSET 10000
            )
            """, on: db)
    }

    private func execute(_ sql: String, on db: OpaquePointer) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil))
    }

    private func statement<Value>(_ sql: String, on db: OpaquePointer, _ use: (OpaquePointer) throws -> Value) throws -> Value {
        var query: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &query, nil))
        guard let query else { throw StorageError() }
        defer { sqlite3_finalize(query) }
        return try use(query)
    }

    private func check(_ code: Int32, expected: Int32 = SQLITE_OK) throws {
        guard code == expected else { throw StorageError() }
    }
}
