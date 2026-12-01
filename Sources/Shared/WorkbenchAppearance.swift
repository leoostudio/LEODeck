import SwiftUI

extension WorkbenchTheme {
    var colorScheme: ColorScheme { self == .dark ? .dark : .light }
}

struct WorkbenchPalette {
    let scheme: ColorScheme

    private var dark: Bool { scheme == .dark }

    var background: Color { gray(0.97, 0.09) }
    var surface: Color { gray(1, 0.125) }
    var well: Color { gray(0.934, 0.16) }
    var ink: Color { gray(0.12, 0.94) }
    var muted: Color { gray(0.35, 0.68) }
    var border: Color { gray(0.87, 0.235) }
    var filledText: Color { gray(1, 0.12) }
    var positive: Color { dark ? Color(red: 0.61, green: 0.8, blue: 0.67) : Color(red: 0.19, green: 0.43, blue: 0.29) }
    var warning: Color { dark ? Color(red: 1, green: 0.73, blue: 0.47) : Color(red: 0.59, green: 0.32, blue: 0.12) }
    var critical: Color { dark ? Color(red: 1, green: 0.62, blue: 0.66) : Color(red: 0.65, green: 0.13, blue: 0.22) }
    var reference: Color { dark ? Color(red: 0.62, green: 0.78, blue: 1) : Color(red: 0.14, green: 0.36, blue: 0.63) }
    var network: Color { dark ? Color(red: 0.51, green: 0.84, blue: 0.82) : Color(red: 0.09, green: 0.40, blue: 0.41) }
    var configuration: Color { dark ? Color(red: 0.83, green: 0.72, blue: 1) : Color(red: 0.41, green: 0.27, blue: 0.63) }

    func color(for severity: StudioStatusSeverity) -> Color {
        switch severity {
        case .neutral: muted
        case .healthy: positive
        case .attention: warning
        case .failure: critical
        }
    }

    private func gray(_ light: Double, _ dark: Double) -> Color {
        Color(white: self.dark ? dark : light)
    }
}

struct StudioStatusLabel: View {
    let status: StudioStatus
    let prominent: Bool
    let icon: String?
    @Environment(\.colorScheme) private var scheme

    init(_ status: StudioStatus, prominent: Bool = false, icon: String? = nil) {
        self.status = status
        self.prominent = prominent
        self.icon = icon
    }

    private var symbol: String {
        if let icon { return icon }
        switch status.severity {
        case .neutral: return "info.circle"
        case .healthy: return "checkmark.circle"
        case .attention: return "exclamationmark.triangle"
        case .failure: return "exclamationmark.octagon"
        }
    }

    var body: some View {
        let color = WorkbenchPalette(scheme: scheme).color(for: status.severity)
        Label {
            Text(status.title)
        } icon: {
            Image(systemName: symbol).accessibilityHidden(true)
        }
        .font(prominent ? .callout.weight(.semibold) : .caption.weight(.medium))
        .foregroundStyle(color)
        .padding(.horizontal, prominent ? 0 : 5)
        .padding(.vertical, prominent ? 0 : 2)
        .background(color.opacity(prominent ? 0 : 0.09), in: RoundedRectangle(cornerRadius: 4))
    }
}

enum PanelMotion {
    static func page(_ reduced: Bool) -> Animation? {
        reduced ? nil : .easeInOut(duration: 0.2)
    }

    static func feedback(_ reduced: Bool) -> Animation? {
        reduced ? nil : .easeOut(duration: 0.14)
    }

    static func transition(_ reduced: Bool) -> AnyTransition {
        reduced ? .identity : .asymmetric(insertion: .opacity.combined(with: .offset(y: 5)), removal: .opacity)
    }
}

struct PanelTabs<Item: Identifiable & Equatable>: View {
    let items: [Item]
    let active: Item
    let title: (Item) -> String
    let icon: ((Item) -> String)?
    var prominent = true
    let select: (Item) -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var highlight

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    var body: some View {
        HStack(spacing: 3) {
            ForEach(items) { item in
                let selected = active == item
                Button {
                    select(item)
                } label: {
                    HStack(spacing: 6) {
                        if let icon { Image(systemName: icon(item)) }
                        Text(title(item))
                    }
                    .font(.system(size: prominent ? 12 : 11, weight: .medium))
                    .foregroundStyle(selected ? (prominent ? palette.filledText : palette.ink) : palette.muted)
                    .frame(maxWidth: .infinity)
                    .frame(height: prominent ? 29 : 26)
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 7)
                                .fill(prominent ? palette.ink : palette.surface)
                                .matchedGeometryEffect(id: "active", in: highlight)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(palette.well, in: RoundedRectangle(cornerRadius: 10))
        .animation(PanelMotion.page(reduceMotion), value: active)
    }
}

struct PanelCard<Content: View>: View {
    @ViewBuilder let content: () -> Content

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 11)
        let palette = WorkbenchPalette(scheme: scheme)
        VStack(alignment: .leading, spacing: 0, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.surface, in: shape)
            .overlay { shape.strokeBorder(palette.border).allowsHitTesting(false) }
    }
}

struct PanelPressStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let palette = WorkbenchPalette(scheme: scheme)
        configuration.label
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .fill(palette.ink.opacity(hovering && enabled ? 0.07 : 0))
                    .allowsHitTesting(false)
            }
            .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.73 : 1)
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.98 : 1)
            .animation(PanelMotion.feedback(reduceMotion), value: hovering)
            .animation(PanelMotion.feedback(reduceMotion), value: configuration.isPressed)
            .onHover { hovering = $0 }
    }
}
