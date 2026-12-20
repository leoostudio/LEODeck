import SwiftUI

extension AIProviderBrand {
    var assetName: String { "AI-" + rawValue }

    var usesTemplate: Bool {
        switch self {
        case .openAI, .openRouter, .zai, .openCode, .copilot, .cursor: true
        default: false
        }
    }

    var nativeTint: NSColor {
        NSColor(srgbRed: Double(color >> 16) / 255,
                green: Double((color >> 8) & 255) / 255,
                blue: Double(color & 255) / 255, alpha: 1)
    }

    var tint: Color { Color(nsColor: nativeTint) }
}

struct AIProviderMark: View {
    let brand: AIProviderBrand?
    var fallback = "sparkles"
    var size: CGFloat = 15
    @Environment(\.colorScheme) private var scheme

    private func markColor(_ brand: AIProviderBrand) -> Color {
        switch brand {
        case .openAI, .openRouter, .cursor, .openCode, .copilot: .primary
        case .kimi: scheme == .dark ? .primary : brand.tint
        case .zai: scheme == .dark ? WorkbenchPalette(scheme: scheme).configuration : brand.tint
        default: brand.tint
        }
    }

    var body: some View {
        Group {
            if let brand {
                let template = brand.usesTemplate || (brand == .kimi && scheme == .dark)
                Image(brand.assetName)
                    .renderingMode(template ? .template : .original)
                    .resizable().scaledToFit().foregroundStyle(markColor(brand))
                    .brightness(scheme == .dark && (brand == .siliconFlow || brand == .qwen) ? 0.22 : 0)
            } else {
                Image(systemName: fallback)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct AIProviderLabel: View {
    let title: String
    let brand: AIProviderBrand?
    var fallback = "sparkles"

    var body: some View {
        Label {
            Text(title)
        } icon: {
            AIProviderMark(brand: brand, fallback: fallback)
        }
    }
}
