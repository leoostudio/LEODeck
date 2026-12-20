import Foundation

enum AICodexIssue: String, LocalizedError, Equatable {
    case missing, directory, installationID, temporary, keychain, proxy, pac, certificate, transfer, dns, refresh, architecture, loginFlow
    case rejected, writeDenied, standalone
    case serviceAuth, wire, serviceURL, serviceModel, serviceKey, serviceChanged, unsupportedService
    case terminalKey, unbound, followChanged, dynamicAuth, rotated, conflict

    static var httpNotice: String {
        studioText("CDX-323 · HTTP 未加密，密钥和请求内容可能被截获或篡改。建议使用 HTTPS。")
    }

    var errorDescription: String? {
        switch self {
        case .terminalKey: studioText("应用无法使用该变量。请在已配置密钥的 iTerm2 中运行一次性授权命令，或授权当前环境变量。")
        case .unbound: studioText("无法确认密钥归属。请核对服务地址，仅在确认密钥属于该服务时授权。官方登录令牌不能用于自定义服务。")
        case .followChanged: studioText("Codex 服务或认证来源已变化。请重新选择“跟随 Codex 配置”，核对地址后再测试。")
        case .dynamicAuth: studioText("此服务使用动态认证。为保护本机，应用不会运行认证脚本。请选择手动配置并授权服务专用密钥。")
        case .rotated: studioText("密钥已变化或格式无效。请检查终端配置，重新选择跟随并授权。")
        case .conflict: studioText("检测到多个地址或认证来源。请核对当前提供商和 OPENAI_BASE_URL，或手动选择已保存的服务。")
        case .serviceAuth: studioText("自定义服务拒绝认证。请更新该服务的 API Key，官方登录不适用于此连接。")
        case .wire: studioText("请核对接口协议。Codex CLI 需要 Responses，Chat Completions 请使用模型 API。")
        case .serviceURL: studioText("请核对 HTTP 或 HTTPS 地址与路径。Codex 使用基础地址，模型 API 需要完整接口地址。")
        case .serviceModel: studioText("请填写服务支持的模型名称并确认账号权限。")
        case .serviceKey: studioText("请为当前地址填写 API Key，或在已配置密钥的终端授权导入。")
        case .serviceChanged: studioText("服务地址已改变。请重新核对目标地址并授权密钥。")
        case .unsupportedService: studioText("该配置需要其他认证方式或协议。请手动核对模型 API，或选择官方服务。")
        case .rejected: studioText("模型服务拒绝了认证。")
        case .writeDenied: studioText("Codex 无法写回登录凭据。")
        case .standalone: studioText("无法启动 Standalone 程序。")
        case .missing: studioText("找不到登录凭据。请在终端运行 codex login status，或选择其他认证目录。")
        case .directory: studioText("认证路径不可用或包含符号链接。请选择原始 Codex 目录。")
        case .installationID: studioText("无法安全打开 Codex 安装标识。请先在终端启动一次 Codex，或使用独立登录。")
        case .temporary: studioText("当前凭据模式无法复用。请使用持久登录或独立登录。")
        case .keychain: studioText("无法读取 Codex 钥匙串记录。请解锁钥匙串并检查访问授权。")
        case .proxy: studioText("代理不可用。请检查协议、地址和端口，不要在地址中填写密码。")
        case .pac: studioText("检测到自动代理脚本。请向管理员确认可用的固定代理地址。")
        case .certificate: studioText("证书不可用或已变化。请重新选择可信的 PEM 证书包。")
        case .transfer: studioText("导入已过期或内容无效。请重新生成命令，检查路径和代理格式。")
        case .dns: studioText("域名解析失败。请检查 DNS、VPN 和代理地址。")
        case .refresh: studioText("登录令牌刷新失败。请在终端更新登录后重试。")
        case .architecture: studioText("程序架构不兼容。请选择适用于这台 Mac 的官方版本。")
        case .loginFlow: studioText("设备登录未完成。请检查设备码权限，或在终端运行 codex login。")
        }
    }
}

/// Closed categories only. Never include stderr, endpoint, shell output, model text, account or local paths.
struct AICodexDiagnostics {
    let code: String
    let advice: String

    init(_ error: AIModelError) {
        let result: (Int, String)
        switch error {
        case .agentCLIUnsupported: result = (102, studioText("请选择官方原生程序，检查 codex exec --help 的参数，或切换安装版本。"))
        case .agentCLIChanged: result = (104, studioText("重新检测并验证更新后的 CLI，原接入会保留。"))
        case .agentCLIUntrusted: result = (201, studioText("请改选官方签名的 Codex，不要关闭签名验证。"))
        case .codex(.architecture): result = (202, error.localizedDescription)
        case .agentSchemaUnavailable: result = (203, studioText("更新 Codex 或改选支持 --output-schema 的版本。"))
        case .cliIsolationUnavailable: result = (204, studioText("请检查 macOS、临时目录权限及设备管理限制。无需删除凭据。"))
        case .agentCLILogin, .codex(.missing), .codex(.temporary), .codex(.loginFlow):
            result = (301, studioText("运行 codex login status。已登录时请导入终端配置并核对认证方式，否则请登录。"))
        case .redirect: result = (314, error.localizedDescription)
        case .missingKey: result = (316, AIModelError.codex(.serviceKey).localizedDescription)
        case .keychain: result = (316, error.localizedDescription)
        case .invalidKey: result = (312, error.localizedDescription)
        case .codex(.serviceAuth): result = (312, error.localizedDescription)
        case .codex(.wire): result = (313, error.localizedDescription)
        case .codex(.serviceURL): result = (314, error.localizedDescription)
        case .codex(.serviceModel): result = (315, error.localizedDescription)
        case .codex(.serviceKey): result = (316, error.localizedDescription)
        case .codex(.serviceChanged): result = (317, error.localizedDescription)
        case .codex(.unsupportedService): result = (318, error.localizedDescription)
        case .codex(.terminalKey): result = (319, error.localizedDescription)
        case .codex(.unbound): result = (320, error.localizedDescription)
        case .codex(.followChanged): result = (321, error.localizedDescription)
        case .codex(.dynamicAuth): result = (322, error.localizedDescription)
        case .codex(.rotated): result = (324, error.localizedDescription)
        case .codex(.conflict): result = (325, error.localizedDescription)
        case .codex(.rejected): result = (302, studioText("在 iTerm2 用同一 CLI 和认证目录实际发起一次请求。若也失败，请运行 codex login 更新登录。若成功，请导入终端配置，核对凭据来源和服务地址，或使用独立登录。"))
        case .codex(.writeDenied): result = (308, studioText("终端凭据文件仅供读取。请在 iTerm2 运行 codex login 更新登录，或使用独立登录。无需修改文件权限。"))
        case .codex(.standalone): result = (311, studioText("请重新检测并选择当前版本的 bin/codex，确认文件仍存在且签名有效。"))
        case .codex(.keychain): result = (303, error.localizedDescription)
        case .codex(.installationID): result = (307, error.localizedDescription)
        case .codex(.directory): result = (304, error.localizedDescription)
        case .codex(.refresh): result = (305, error.localizedDescription)
        case .codex(.transfer): result = (306, error.localizedDescription)
        case .codex(.dns): result = (401, error.localizedDescription)
        case .codex(.proxy), .codex(.pac): result = (402, error.localizedDescription)
        case .agentTimeout(let seconds) where seconds <= 8:
            result = (205, studioText("CLI 启动超时。请检查钥匙串授权提示和当前安装，或切换版本。"))
        case .agentTimeout, .connectionFailed: result = (403, studioText("请检查系统代理和 VPN。若仅在终端配置了代理，请导入后复测。"))
        case .agentTLS, .codex(.certificate): result = (404, studioText("请核对系统时间及企业 CA 证书。不要关闭 TLS 验证。"))
        case .serverUnavailable: result = (405, studioText("服务暂时不可用。请稍后重试，无需重新安装。"))
        case .agentAccess, .invalidModel: result = (406, studioText("核对工作区权限，清空自定义模型后重试。"))
        case .rateLimited: result = (407, studioText("请检查用量和额度，等待限流解除后再试。"))
        case .agentOutput, .agentProtocolError, .agentVolume: result = (501, studioText("检查 CLI 与模型的结构化输出支持，然后重试诊断。"))
        case .invalidDiagnosis: result = (502, studioText("模型已响应。请重试诊断或切换模型，无需重新登录。"))
        case .agentToolUse: result = (503, studioText("已拒绝工具调用。请检查模型和版本，保留安全隔离。"))
        case .agentInterrupted: result = (504, studioText("响应中断，请检查网络后重试。"))
        case .agentSave: result = (601, studioText("检查设置目录权限后重试保存，不会再次请求模型。"))
        default: result = (900, studioText("原因尚未确定。请运行环境检查并复制脱敏报告。"))
        }
        code = "CDX-\(result.0)"
        advice = result.1
    }

    static func report(_ options: AICodexEnvironment, version: String?, steps: [String],
                       error: AIModelError?, elapsed: Int) -> String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let safeVersion = version.flatMap { $0.range(of: #"^\d+\.\d+\.\d+([-+.][a-zA-Z0-9.-]{1,32})?$"#,
                                                       options: .regularExpression) == nil ? nil : $0 }
        let app = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        return ["LEO Deck \(app) · macOS \(os.majorVersion).\(os.minorVersion) · \(arch)",
                "Codex CLI \(safeVersion ?? "—")", "Store: \(options.service == nil ? options.store.rawValue : "service key") · Custom home: \(!options.home.isEmpty)",
                "Source: \(options.follow?.source.rawValue ?? "manual") · HTTP: \(options.service?.address.hasPrefix("http://") == true)",
                "Route: \(options.route.rawValue) · Custom CA: \(!options.certificate.isEmpty)",
                "Passed: \(steps.joined(separator: ", "))", "Elapsed: \(elapsed)s",
                error.map { AICodexDiagnostics($0).code + " · " + AICodexDiagnostics($0).advice } ?? "—"].joined(separator: "\n")
    }
}
