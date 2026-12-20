import AppKit
import SwiftUI

extension DesktopScopeColor {
    var tint: NSColor {
        NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let rgb: UInt32 = switch self {
            case .red: dark ? 0xFF7885 : 0xB31C37
            case .green: dark ? 0x73C89A : 0x21694A
            case .amber: dark ? 0xF0BE6D : 0x8C5007
            case .blue: dark ? 0x8FBBFF : 0x245CA8
            case .purple: dark ? 0xC9ADFF : 0x6943A0
            }
            return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
    }

    var foreground: Color { Color(nsColor: tint) }
}

extension NSMenuItem {
    func setScopeAppearance(_ appearance: DesktopScopeAppearance, defaultIcon: DesktopScopeIcon) {
        let symbol = (appearance.icon ?? defaultIcon).rawValue
        let configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        let style = appearance.color.map { configuration.applying(NSImage.SymbolConfiguration(paletteColors: [$0.tint])) } ?? configuration
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: appearance.color?.title)?.withSymbolConfiguration(style)
        image?.isTemplate = appearance.color == nil
        #if compiler(>=6.4)
        if #available(macOS 27, *) { preferredImageVisibility = .visible }
        #endif
    }
}

struct DesktopScopeLabel: View {
    let title: String
    let appearance: DesktopScopeAppearance
    let defaultIcon: DesktopScopeIcon

    var body: some View {
        Label {
            Text(verbatim: title)
        } icon: {
            Image(systemName: (appearance.icon ?? defaultIcon).rawValue)
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(appearance.color?.foreground ?? .secondary)
                .accessibilityHidden(true)
        }
        .accessibilityHint(appearance.color?.title ?? "")
    }
}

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

struct DesktopResourceIdentityIcon: View {
    let symbol: String
    let tint: Color
    var compact = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .medium)).foregroundStyle(tint)
            .frame(width: compact ? 19 : 24, height: compact ? 19 : 24)
            .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityHidden(true)
    }
}

extension DesktopPodState {
    var symbol: String {
        switch self {
        case .ready: "checkmark.circle"
        case .waiting: "clock"
        case .unready: "exclamationmark.triangle"
        case .failure: "exclamationmark.octagon"
        case .completed: "flag"
        case .terminating: "minus.circle"
        case .unknown: "questionmark.circle"
        }
    }

    func color(_ palette: WorkbenchPalette) -> Color {
        switch self {
        case .ready: palette.positive
        case .waiting: palette.reference
        case .unready: palette.warning
        case .failure: palette.critical
        case .completed: palette.configuration
        case .terminating, .unknown: palette.muted
        }
    }
}

struct DesktopPodStatusMark: View {
    let state: DesktopPodState
    var detail: String? = nil
    var count: Int? = nil
    var showsLabel = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let label = detail.flatMap { $0.isEmpty || $0 == state.title ? nil : state.title + " · " + $0 } ?? state.title
        let description = count.map { label + " · " + $0.formatted() } ?? label
        HStack(spacing: 3) {
            Image(systemName: state.symbol).accessibilityHidden(true)
            if let count { Text(count.formatted()).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7) }
            if showsLabel { Text(detail ?? state.title).lineLimit(1).truncationMode(.middle) }
        }
        .foregroundStyle(state.color(palette))
        .help(description)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(description)
    }
}

extension DesktopWorkloadStatus {
    var symbol: String {
        switch self {
        case .healthy: "checkmark.circle"
        case .rolling: "arrow.trianglehead.clockwise.rotate.90"
        case .adjusting: "arrow.up.arrow.down"
        case .paused: "pause.circle"
        case .attention: "exclamationmark.triangle"
        case .failed: "xmark.octagon"
        case .idle: "minus.circle"
        case .unknown: "questionmark.circle"
        }
    }

    func color(_ palette: WorkbenchPalette) -> Color {
        switch self {
        case .rolling, .adjusting: palette.reference
        case .paused: palette.warning
        default: palette.color(for: severity)
        }
    }
}

struct DesktopWorkloadStatusMark: View {
    let status: DesktopWorkloadStatus
    var reason: String? = nil
    var showsTitle = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let tint = status.color(.init(scheme: scheme))
        let description = [status.title, reason].compactMap { $0 }.joined(separator: " · ")
        HStack(spacing: 4) {
            Image(systemName: status.symbol)
            if showsTitle { Text(status.title).lineLimit(1) }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(tint)
        .padding(.horizontal, showsTitle ? 6 : 0)
        .frame(minWidth: 24, minHeight: 24)
        .background(tint.opacity(0.12), in: .rect(cornerRadius: 6))
        .help(description)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(description)
    }
}

struct DesktopWorkloadReadinessTrack: View {
    let progress: DesktopWorkloadProgress
    var height: CGFloat = 4
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        GeometryReader { geometry in
            if let segments = progress.readinessSegments {
                HStack(spacing: 0) {
                    palette.positive.frame(width: geometry.size.width * segments.available)
                    palette.reference.frame(width: geometry.size.width * segments.readyOnly)
                }
            }
        }
        .frame(height: height)
        .background(palette.muted.opacity(progress.readinessSegments == nil ? 0.12 : 0.23))
        .clipShape(Capsule())
        .accessibilityHidden(true)
    }
}

extension DesktopBatchStatus {
    var symbol: String {
        switch self {
        case .enabled: "calendar.badge.checkmark"
        case .paused, .suspended: "pause.fill"
        case .running: "waveform.path"
        case .succeeded: "checkmark.circle"
        case .failed: "xmark.octagon"
        case .waiting: "hourglass"
        case .finishing: "timer"
        }
    }

    func color(_ palette: WorkbenchPalette) -> Color {
        switch self {
        case .enabled: palette.configuration
        case .paused, .suspended, .finishing: palette.warning
        case .running: palette.reference
        case .succeeded: palette.positive
        case .failed: palette.critical
        case .waiting: palette.muted
        }
    }
}

struct DesktopBatchStatusGlyph: View {
    let status: DesktopBatchStatus
    var showsTitle = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let tint = status.color(.init(scheme: scheme))
        HStack(spacing: 5) {
            Image(systemName: status.symbol).accessibilityHidden(true)
            if showsTitle { Text(status.title) }
        }
        .font(.caption.weight(.semibold)).foregroundStyle(tint)
        .padding(.horizontal, showsTitle ? 7 : 0)
        .frame(minWidth: 25, minHeight: 25)
        .background(tint.opacity(0.12), in: .rect(cornerRadius: 6))
        .help(status.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.title)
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

struct DesktopSessionStatusMark: View {
    let title: String
    let tint: Color
    var symbol: String?
    var icon: ImageResource?
    var count: Int?
    var compact = false

    var body: some View {
        HStack(spacing: 3) {
            if let icon {
                Image(icon).resizable().frame(width: compact ? 12 : 16, height: compact ? 12 : 16)
            } else if let symbol {
                Image(systemName: symbol)
            }
            if let count { Text(count, format: .number).monospacedDigit() }
        }
        .font(.system(size: compact ? 10 : 13, weight: .semibold))
        .foregroundStyle(tint)
        .padding(.horizontal, count == nil ? 2 : 5)
        .frame(minWidth: compact ? 16 : 24, minHeight: compact ? 16 : 24)
        .background(tint.opacity(0.12), in: .rect(cornerRadius: 5))
        .fixedSize()
        .help(title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }
}

struct DesktopSessionStatusNotice: View {
    let title: String
    let symbol: String
    let tint: Color
    var detail: String?
    @State private var showingDetails = false

    var body: some View {
        Button { showingDetails.toggle() } label: {
            DesktopSessionStatusMark(title: title, tint: tint, symbol: symbol)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(title)
        .accessibilityHint(studioText("查看详情"))
        .popover(isPresented: $showingDetails, arrowEdge: .bottom) {
            DesktopSessionIssueDetails(title: title, detail: detail, tint: tint, maxDetailHeight: 220)
                .frame(width: 360, alignment: .leading)
                .padding(12)
        }
    }
}

struct DesktopSessionIssueDetails: View {
    let title: String
    let detail: String?
    let tint: Color
    var maxDetailHeight: CGFloat = 70
    var dismiss: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top) {
                Text(title).font(.callout.weight(.semibold)).foregroundStyle(tint).textSelection(.enabled)
                Spacer(minLength: 0)
                if let dismiss {
                    Button(action: dismiss) {
                        Label(studioText("收起异常详情"), systemImage: "xmark").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .help(studioText("收起异常详情"))
                }
            }
            if let detail, !detail.isEmpty, detail != title {
                let output = Text(detail).font(.caption.monospaced()).textSelection(.enabled)
                ViewThatFits(in: .vertical) {
                    output.fixedSize(horizontal: false, vertical: true)
                    ScrollView { output.frame(maxWidth: .infinity, alignment: .leading) }
                }
                .frame(maxHeight: maxDetailHeight)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("desktopSessionIssueDetails")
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
    var badge: ((Item) -> Int)? = nil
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
                        if let count = badge?(item), count > 0 {
                            Text(count.formatted())
                                .font(.system(size: 10, weight: .semibold)).monospacedDigit()
                                .foregroundStyle(.white).padding(.horizontal, 4)
                                .frame(minWidth: 15, minHeight: 15)
                                .background(.red, in: Capsule())
                        }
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
