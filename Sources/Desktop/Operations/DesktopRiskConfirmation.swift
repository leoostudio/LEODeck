import SwiftUI

struct DesktopRiskConfirmation: View {
    let expected: String
    @Binding var input: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(studioText("操作保护 · 输入以下名称以确认"), systemImage: "exclamationmark.shield")
                .font(.callout.weight(.medium)).foregroundStyle(.orange)
            Text(verbatim: expected).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
            TextField(studioText("确认名称"), text: $input)
                .textFieldStyle(.roundedBorder).accessibilityIdentifier("operationRiskConfirmation")
#if DESKTOP_GUI_REGRESSION
                .background { DesktopGUIRegression.probe(.riskName, message: expected) }
#endif
        }
    }
}

struct DesktopImpactPreview: View {
    let impact: ResourceOperationImpact

    var body: some View {
        if !impact.messages.isEmpty {
            ScrollView {
                Text(verbatim: impact.messages.joined(separator: "\n"))
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            .frame(height: min(130, CGFloat(impact.messages.count) * 21 + 6))
            .font(.caption).foregroundStyle(.orange)
            .accessibilityIdentifier("operationImpact")
        }
    }
}

struct DesktopTerminalRiskWarning: View {
    var body: some View {
        Label(studioText("应用无法限制外部终端中的命令。执行前请再次核对 Context 和资源名称。"),
              systemImage: "terminal")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("operationExternalTerminalWarning")
    }
}
