import Foundation

struct CommandEnvironmentOverrides: Hashable, Sendable {
    var variables: [String: String] = [:]
    var unset: [String] = []
    var executableDirectory: String?

    func applying(to base: [String: String]) -> [String: String] {
        var environment = base
        for name in unset { environment[name] = nil }
        environment.merge(variables) { _, value in value }
        if let executableDirectory {
            environment["PATH"] = [executableDirectory, base["PATH"]].compactMap { $0 }.joined(separator: ":")
        }
        return environment
    }

    var assignments: [String] {
        variables.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
    }

    var shellAssignments: [String] {
        unset.sorted().flatMap { ["-u", Shell.quote($0)] } + assignments.map(Shell.quote)
    }
}

struct KubernetesConnection: Hashable, Sendable {
    let context: KubernetesContext
    let executable: String
    let environment: [String: String]
    var environmentOverrides = CommandEnvironmentOverrides()
    var kubeconfigSnapshot: URL? = nil
    var readOnlyPolicyTarget: String? = nil
    var preferenceScope: DesktopContextKey? = nil

    var environmentScope: DesktopContextKey {
        preferenceScope ?? DesktopContextKey(context, kubeconfig: environment["KUBECONFIG"])
    }

    /// Use the captured effective config for subprocesses.
    var commandEnvironment: [String: String] {
        guard let kubeconfigSnapshot else { return environment }
        var captured = environment
        captured["KUBECONFIG"] = kubeconfigSnapshot.path
        return captured
    }

    /// Builds kubectl arguments using the selected context and the authentication environment captured for it.
    func command(_ arguments: [String], namespace: [String] = [], requestTimeout: String = "12s",
                 historyScope: CommandHistory.Scope? = nil, historyResource: String? = nil,
                 historyCategory: CommandHistory.Category? = nil,
                 historySource: CommandHistory.Source? = nil) -> Command {
        // Command previews can be copied without their environment, so bind the same snapshot in their arguments.
        let binding = kubeconfigSnapshot.map { ["--kubeconfig", $0.path] } ?? []
        let history = CommandHistory.Metadata.kubectl(arguments, context: context.name,
            scope: historyScope ?? .from(arguments: namespace + arguments), resource: historyResource,
            category: historyCategory, source: historySource)
        return Command(executable: executable,
                       arguments: ["--context", context.name, "--request-timeout=\(requestTimeout)"] + binding + namespace + arguments,
                       environment: commandEnvironment, history: history)
    }

    func terminalCommand(_ arguments: [String], namespace: String) -> String {
        terminalInvocation([executable, "--context", context.name, "--namespace", namespace] + arguments)
    }

    func terminalInvocation(_ arguments: [String]) -> String {
        var parts = ["/usr/bin/env"] + environmentOverrides.shellAssignments
        parts.append("KUBECONFIG=" + Shell.quote(commandEnvironment["KUBECONFIG"] ?? EnvironmentFiles.defaultKubeconfig))
        if let path = environment["PATH"], !path.isEmpty { parts.append("PATH=" + Shell.quote(path) + ":\"$PATH\"") }
        return (parts + arguments.map(Shell.quote)).joined(separator: " ")
    }
}

typealias DesktopConnection = KubernetesConnection

func commandDiagnosis(_ result: CommandResult, authenticationMessage: String? = nil) -> String {
    if result.timedOut { return studioText("命令超时，请检查连接后重试") }
    let stderr = result.errorText.lowercased()
    if stderr.contains("forbidden") { return studioText("当前身份没有执行此操作的权限") }
    if stderr.contains("exec: executable"), stderr.contains("not found") {
        return studioText("找不到 kubeconfig 的凭据插件。请检查插件安装和 PATH。")
    }
    if stderr.contains("expiredtoken") || stderr.contains("token has expired") || stderr.contains("unauthorized")
        || stderr.contains("provide credentials") || stderr.contains("getting credentials") {
        return authenticationMessage ?? studioText("认证失败，请检查 kubeconfig 和凭据，或重新登录凭据插件。")
    }
    if stderr.contains("unable to connect") || stderr.contains("connection refused") || stderr.contains("x509:") {
        return studioText("无法连接 Kubernetes API，请检查地址、网络和 TLS 配置。")
    }
    if stderr.contains("notfound") || stderr.contains("not found") { return studioText("找不到目标资源或依赖，请查看诊断信息") }
    return studioText("命令执行失败，请查看诊断信息")
}
