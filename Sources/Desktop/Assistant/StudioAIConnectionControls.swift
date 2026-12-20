import SwiftUI

extension AIProviderConfiguration {
    /// Display only the destination and source category. Never echo arguments, URLs with paths or secret values.
    var connectionSummary: String {
        switch self {
        case .api(let api):
            return [mode.title, api.origin, api.model, api.credentialID == nil ? "API Key" : studioText("钥匙串")].joined(separator: " · ")
        case .cli(let cli):
            return mode.title + " · " + (cli.modelFile ?? cli.executable).lastPathComponent
        case .agentCLI(let cli):
            let options = cli.options
            let origin = options.service?.origin ?? (cli.tool == .codex ? "OpenAI" : "Anthropic")
            let source = options.follow?.source.title ?? (options.service != nil ? "API Key" :
                (cli.tool == .codex ? options.store.rawValue : studioText("官方登录")))
            return [cli.tool.title, origin, options.model.isEmpty ? studioText("默认模型") : options.model, source]
                .joined(separator: " · ")
        }
    }
}

struct StudioAIConnectionSummary: View {
    let cluster: String?
    let override: Bool
    let enabled: Bool
    let effective: AIProviderConfiguration?
    let verified: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(verbatim: cluster ?? studioText("未选集群")).fontWeight(.medium).truncationMode(.middle)
                Text(override ? studioText("集群覆盖") : studioText("全局默认")).foregroundStyle(.secondary)
                if !enabled { Text(studioText("未启用")).foregroundStyle(.secondary) }
                Spacer(minLength: 0)
                if let verified {
                    Text(verified, format: .dateTime.month().day().hour().minute())
                        .help(studioText("上次完整验证") + " · " + verified.formatted())
                        .accessibilityLabel(studioText("上次完整验证") + " · " + verified.formatted())
                }
            }.lineLimit(1)
            let summary = effective?.connectionSummary ?? studioText("暂无可用接入")
            Text(verbatim: summary)
                .lineLimit(2).truncationMode(.middle)
                .help(summary)
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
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
        HStack(spacing: 6) {
            if mode == .agentCLI {
                Button(studioText("仅测试"), action: testOnly)
                    .accessibilityIdentifier("aiTestOnlyCLI")
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.aiOnlyTest, action: testOnly) }
                    #endif
            } else {
                Button(studioText("仅测试"), action: testOnly)
                    .accessibilityIdentifier("aiTestConnection")
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.draftTest, message: mode.rawValue, action: testOnly) }
                    #endif
            }
            if canApply, let cluster {
                Button(studioText("应用到当前集群"), action: applyCluster)
                    .help(cluster)
                    .accessibilityIdentifier("aiApplyCluster")
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.aiApplyCluster, message: cluster, action: applyCluster) }
                    #endif
            }
            if mode == .agentCLI {
                if canApply {
                    Button(studioText("设为全局默认"), action: applyDefault)
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("aiApplyDefault")
                        #if DESKTOP_GUI_REGRESSION
                        .background { DesktopGUIRegression.probe(.aiApplyDefault, action: applyDefault) }
                        #endif
                } else {
                    Button(primaryTitle, action: testAndEnable)
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("aiTestAndEnableCLI")
                        #if DESKTOP_GUI_REGRESSION
                        .background { DesktopGUIRegression.probe(.agentStart, message: agentPath, action: testAndEnable) }
                        #endif
                }
            } else {
                if !canApply {
                    Button(studioText("测试并启用"), action: testAndEnable)
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("aiEnableDraft")
                        #if DESKTOP_GUI_REGRESSION
                        .background { DesktopGUIRegression.probe(.aiEnableDraft, action: testAndEnable) }
                        #endif
                }
                Button(studioText("设为全局默认"), action: applyDefault)
                    .disabled(!canApply)
                    .accessibilityIdentifier("aiSaveConfiguration")
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.draftSave, message: mode.rawValue, action: applyDefault) }
                    #endif
            }
        }
        .disabled(!canTest)
        .controlSize(.small)
        .fixedSize()
    }
}
