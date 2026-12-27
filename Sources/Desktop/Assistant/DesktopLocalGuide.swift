import SwiftUI

extension EnvironmentValues {
    @Entry var desktopGuidanceEnabled = false
}

/// A local disclosure. It has no access to the conversation or any AI provider.
struct DesktopLocalGuide: View {
    @AppStorage(DesktopBetaFeature.aiAssistant.defaultsKey) private var enabled = false
    let label: String
    let lines: [String]
    var actionTitle: String?
    var action: (() -> Void)?
    var compact = false
    @State private var presented = false

    var body: some View {
        if enabled && !lines.isEmpty {
            Button { presented.toggle() } label: {
                ViewThatFits(in: .horizontal) {
                    if !compact { Label(label, systemImage: "checklist").labelStyle(.titleAndIcon).fixedSize() }
                    Image(systemName: "checklist").frame(minWidth: 18, minHeight: 18)
                }
            }
            .buttonStyle(.link)
            .font(.caption)
            .help(label)
            .accessibilityLabel(label)
            .popover(isPresented: $presented) {
                VStack(alignment: .leading, spacing: 10) {
                    Label(label, systemImage: "checklist").font(.headline)
                    ViewThatFits(in: .vertical) {
                        checklist.fixedSize(horizontal: false, vertical: true)
                        ScrollView { checklist }
                    }.frame(maxHeight: 280)
                    Divider()
                    HStack {
                        Label(studioText("仅在本机核对"), systemImage: "lock").foregroundStyle(.secondary)
                        Spacer()
                        if let actionTitle, let action {
                            Button(actionTitle) {
                                presented = false
                                action()
                            }.buttonStyle(.bordered)
                        }
                    }
                }
                .lineLimit(nil)
                .font(.callout)
                .labelStyle(.titleAndIcon)
                .padding(14)
                .frame(width: 322)
            }
            .onChange(of: lines.isEmpty) { if lines.isEmpty { presented = false } }
            .onDisappear { presented = false }
        }
    }

    private var checklist: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(lines.indices, id: \.self) { index in
                Text(verbatim: lines[index]).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

struct DesktopQuotaPreview: View {
    let quota: DesktopResourceQuota
    let focus: DesktopAIFocus
    @Environment(\.colorScheme) private var scheme

    private var extra: Binding<Int> {
        Binding(get: { focus.quotaPreview?.extra ?? 1 }, set: { count in
            if focus.quotaPreview?.id == quota.id { focus.quotaPreview?.extra = count }
        })
    }

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        VStack(alignment: .leading, spacing: 8) {
            if let estimate = quota.podHeadroom(adding: extra.wrappedValue) {
                Stepper(studioText("计划新增 \(extra.wrappedValue) 个 Pod"), value: extra, in: 1...10000)
                    .controlSize(.small).monospacedDigit()
                Text(studioText("已用 \(estimate.used) / \(estimate.limit) · 可用 \(estimate.left) · 缺口 \(estimate.deficit)"))
                    .monospacedDigit().fontWeight(.medium)
                    .foregroundStyle(estimate.deficit > 0 ? palette.warning : palette.positive)
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.quotaEstimate, message: String(estimate.deficit)) { extra.wrappedValue = 10 } }
                    #endif
                Text(studioText("按此配额单独估算。另查作用范围、发布额外副本和其他限制。"))
                    .font(.caption).foregroundStyle(palette.muted)
            } else { Text(studioText("缺少已用量或上限，无法估算余量。")) }
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10).background(palette.well, in: .rect(cornerRadius: 8))
    }
}
