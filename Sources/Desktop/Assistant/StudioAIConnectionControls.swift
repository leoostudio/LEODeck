import SwiftUI

extension AIProviderConfiguration {
    /// Display only the destination and source category. Never echo arguments, URLs with paths or secret values.
    var connectionSummary: String {
        let title = if case .agentCLI(let cli) = self { cli.tool.title } else { mode.title }
        return title + " · " + connectionDetail
    }

    fileprivate var connectionDetail: String {
        switch self {
        case .api(let api):
            return [api.origin, api.model, api.credentialID == nil ? "API Key" : studioText("钥匙串")].joined(separator: " · ")
        case .cli(let cli):
            return (cli.modelFile ?? cli.executable).lastPathComponent
        case .agentCLI(let cli):
            let options = cli.options
            let origin = options.service?.origin ?? (cli.tool == .codex ? "OpenAI" : "Anthropic")
            let source = options.follow?.source.title ?? (options.service != nil ? "API Key" :
                (cli.tool == .codex ? options.store.title : studioText("官方登录")))
            return [origin, options.model.isEmpty ? studioText("默认模型") : options.model, source]
                .joined(separator: " · ")
        }
    }
}

extension AICodexEnvironment.Store {
    var title: String {
        switch self {
        case .automatic: studioText("跟随 Codex 配置")
        case .file: "auth.json"
        case .keyring: "Keychain"
        case .auto: "auto · Keychain / auth.json"
        case .dedicated: studioText("独立登录")
        }
    }
}

struct StudioAIConnectionSummary: View {
    let cluster: String?
    let override: Bool
    let enabled: Bool
    let effective: AIProviderConfiguration?
    let verified: Date?
    @Environment(\.colorScheme) private var scheme

    private var fallback: String {
        guard let effective else { return "sparkles" }
        return effective.mode == .api ? "network" : "terminal"
    }

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        let title = effective?.shortTitle ?? studioText("暂无可用接入")
        let context = cluster ?? studioText("未选集群")
        HStack(spacing: 11) {
            AIProviderMark(brand: effective?.brand, fallback: fallback, size: 30)
                .font(.title2).foregroundStyle(palette.muted)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(verbatim: title).font(.headline).truncationMode(.middle).help(title)
                    if !enabled {
                        Text(studioText("未启用")).foregroundStyle(palette.muted).fixedSize()
                    } else if let effective {
                        let ready = effective.isReady
                        HStack(spacing: 4) {
                            Circle().frame(width: 6, height: 6).accessibilityHidden(true)
                            Text(ready ? studioText("当前使用") : studioText("未就绪"))
                        }
                        .foregroundStyle(ready ? palette.positive : palette.warning)
                        .fixedSize()
                    }
                }.lineLimit(1)
                if let effective {
                    Text(verbatim: effective.connectionDetail)
                        .lineLimit(2).truncationMode(.middle)
                        .foregroundStyle(palette.muted)
                        .help(effective.connectionSummary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 3) {
                HStack(spacing: 5) {
                    Text(verbatim: context).truncationMode(.middle).help(context)
                    Text(override ? studioText("集群覆盖") : studioText("全局默认"))
                        .foregroundStyle(palette.muted).fixedSize()
                }
                if let verified {
                    let description = studioText("上次完整验证") + " · " + verified.formatted()
                    Label {
                        Text(verified, format: .dateTime.month().day().hour().minute())
                    } icon: {
                        Image(systemName: "checkmark.circle")
                    }
                    .foregroundStyle(palette.muted)
                    .help(description).accessibilityLabel(description)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: 190, alignment: .trailing)
        }
        .font(.caption)
        .padding(.horizontal, 13).padding(.vertical, 10)
        .background(palette.surface, in: shape)
        .overlay { shape.strokeBorder(palette.border) }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("aiEffectiveProvider")
        #if DESKTOP_GUI_REGRESSION
        .background { DesktopGUIRegression.probe(.aiEffectiveProvider, message: override ? "cluster" : "default") }
        #endif
    }
}

/// A verified draft can be applied without another billable model request.
struct StudioAIConnectionActions: View {
    let mode: AIConnectionMode
    let canTest: Bool
    let canApply: Bool
    let cluster: String?
    let primaryTitle: String
    let agentPath: String?
    let testOnly: () -> Void
    let testAndEnable: () -> Void
    let applyDefault: () -> Void
    let applyCluster: () -> Void

    var body: some View {
        WorkloadFilterLayout {
            Button(studioText("仅测试"), action: testOnly)
                .help(studioText("仅测试不会切换接入。"))
                .accessibilityIdentifier(mode == .agentCLI ? "aiTestOnlyCLI" : "aiTestConnection")
                #if DESKTOP_GUI_REGRESSION
                .background {
                    DesktopGUIRegression.probe(mode == .agentCLI ? .aiOnlyTest : .draftTest,
                                               message: mode.rawValue, action: testOnly)
                }
                #endif
            if canApply, let cluster {
                Button(studioText("应用到当前集群"), action: applyCluster)
                    .help(cluster)
                    .accessibilityIdentifier("aiApplyCluster")
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.aiApplyCluster, message: cluster, action: applyCluster) }
                    #endif
            }
            if canApply {
                Button(studioText("设为全局默认"), action: applyDefault)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier(mode == .agentCLI ? "aiApplyDefault" : "aiSaveConfiguration")
                    #if DESKTOP_GUI_REGRESSION
                    .background {
                        DesktopGUIRegression.probe(mode == .agentCLI ? .aiApplyDefault : .draftSave,
                                                   message: mode.rawValue, action: applyDefault)
                    }
                    #endif
            } else {
                Button(mode == .agentCLI ? primaryTitle : studioText("测试并设为全局默认"), action: testAndEnable)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier(mode == .agentCLI ? "aiTestAndEnableCLI" : "aiEnableDraft")
                    #if DESKTOP_GUI_REGRESSION
                    .background {
                        DesktopGUIRegression.probe(mode == .agentCLI ? .agentStart : .aiEnableDraft,
                                                   message: agentPath, action: testAndEnable)
                    }
                    #endif
            }
        }
        .disabled(!canTest)
        .controlSize(.small)
        .fixedSize(horizontal: false, vertical: true)
    }
}
