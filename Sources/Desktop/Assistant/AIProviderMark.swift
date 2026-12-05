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

    var body: some View {
        Group {
            if let brand {
                Image(brand.assetName)
                    .renderingMode(brand.usesTemplate ? .template : .original)
                    .resizable().scaledToFit().foregroundStyle(brand.tint)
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
