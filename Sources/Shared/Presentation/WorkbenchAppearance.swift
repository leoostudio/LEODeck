import AppKit
import SwiftUI

extension NSMenu {
    func addNamespaceHeader(_ current: NamespacePresentation, hasRealName: Bool = true) {
        if let source = current.source { addItem(Self.namespaceHeaderRow(source.menuTitle)) }
        addItem(Self.namespaceHeaderRow(hasRealName ? current.menuName : current.name))
        addItem(.separator())
    }

    private static func namespaceHeaderRow(_ title: String) -> NSMenuItem {
        let label = NSTextField(labelWithString: title)
        label.font = .menuFont(ofSize: 0)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        let size = label.intrinsicContentSize
        let container = NSView(frame: NSRect(x: 0, y: 0, width: size.width + 48, height: max(24, size.height + 6)))
        container.autoresizingMask = .width
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 30),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),
            label.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.view = container
        return item
    }
}

final class NativeMenuActionItem: NSMenuItem {
    private let perform: () -> Void

    init(_ title: String, checked: Bool = false, enabled: Bool = true, perform: @escaping () -> Void) {
        self.perform = perform
        super.init(title: title, action: nil, keyEquivalent: "")
        target = self
        action = #selector(invoke)
        state = checked ? .on : .off
        isEnabled = enabled
    }

    required init(coder: NSCoder) { fatalError("NativeMenuActionItem is created in code") }

    @objc private func invoke() { perform() }
}

struct NativeMenuButton<Label: View>: View {
    let makeMenu: () -> NSMenu
    let accessibilityLabel: String
    var accessibilityIdentifier: String? = nil
    var help: String? = nil
    @ViewBuilder let label: () -> Label

    var body: some View {
        HStack(spacing: 4) {
            label()
            Image(systemName: "chevron.down")
                .font(.system(size: 8, weight: .semibold))
        }
        .accessibilityHidden(true)
        .overlay {
            MenuTrigger(makeMenu: makeMenu, accessibilityLabel: accessibilityLabel,
                        accessibilityIdentifier: accessibilityIdentifier, help: help)
        }
    }

    private struct MenuTrigger: NSViewRepresentable {
        let makeMenu: () -> NSMenu
        let accessibilityLabel: String
        let accessibilityIdentifier: String?
        let help: String?

        func makeNSView(context: Context) -> TriggerButton {
            let button = TriggerButton()
            button.title = ""
            button.isBordered = false
            button.isTransparent = true
            button.target = button
            button.action = #selector(TriggerButton.openMenu)
            button.setAccessibilityRole(.popUpButton)
            return button
        }

        func updateNSView(_ button: TriggerButton, context: Context) {
            button.makeMenu = makeMenu
            button.isEnabled = context.environment.isEnabled
            button.toolTip = help
            button.setAccessibilityLabel(accessibilityLabel)
            button.setAccessibilityIdentifier(accessibilityIdentifier)
            button.setAccessibilityHelp(help)
        }
    }

    private final class TriggerButton: NSButton {
        var makeMenu: (() -> NSMenu)?

        @objc func openMenu() {
            guard let menu = makeMenu?(), window != nil else { return }
            setAccessibilityExpanded(true)
            defer { setAccessibilityExpanded(false) }
            menu.popUp(positioning: nil, at: NSPoint(x: bounds.minX, y: bounds.minY - 4), in: self)
        }
    }
}

extension WorkbenchTheme {
    var appearance: NSAppearance? { NSAppearance(named: self == .dark ? .darkAqua : .aqua) }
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
