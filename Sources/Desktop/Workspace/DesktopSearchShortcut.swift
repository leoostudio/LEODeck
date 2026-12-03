import AppKit

enum DesktopSearchShortcut: Codable, Equatable, Sendable {
    case doubleShift
    case key(Key)
    case disabled

    var title: String {
        switch self {
        case .doubleShift: studioText("连按两次 Shift")
        case .key(let key): key.title
        case .disabled: studioText("已关闭")
        }
    }

    struct Key: Codable, Equatable, Sendable {
        static let modifiers: NSEvent.ModifierFlags = [.control, .option, .shift, .command]
        let code: UInt16
        let modifierMask: UInt
        let character: String

        init?(event: NSEvent) {
            let flags = event.modifierFlags.intersection(Self.modifiers)
            guard event.type == .keyDown, !event.isARepeat,
                  !flags.intersection([.command, .control]).isEmpty,
                  let character = event.charactersIgnoringModifiers, character.count == 1 else { return nil }
            code = event.keyCode
            modifierMask = flags.rawValue
            self.character = character
        }

        private var flags: NSEvent.ModifierFlags { .init(rawValue: modifierMask) }

        var title: String {
            let prefix = [(NSEvent.ModifierFlags.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
                .filter { flags.contains($0.0) }.map(\.1).joined()
            if let function = character.unicodeScalars.first?.value, (0xF704...0xF726).contains(function) {
                return prefix + "F\(function - 0xF703)"
            }
            let labels: [UInt16: String] = [36: "↩", 48: "⇥", 49: studioText("空格"), 51: "⌫",
                                            76: "⌤", 117: "⌦", 123: "←", 124: "→", 125: "↓", 126: "↑"]
            return prefix + (labels[code] ?? character.uppercased())
        }

        func matches(_ event: NSEvent) -> Bool {
            event.type == .keyDown && code == event.keyCode && flags == event.modifierFlags.intersection(Self.modifiers)
        }

        func conflicts(with menu: NSMenu) -> Bool {
            menu.items.contains { item in
                if let submenu = item.submenu { return conflicts(with: submenu) }
                let equivalent = item.keyEquivalent
                var modifiers = item.keyEquivalentModifierMask.intersection(Self.modifiers)
                if equivalent.count == 1, equivalent != equivalent.lowercased() { modifiers.insert(.shift) }
                return equivalent.lowercased() == character.lowercased() && modifiers == flags
            }
        }
    }
}

struct DesktopDoubleShift {
    private var down: (key: UInt16, time: TimeInterval)?
    private var firstRelease: TimeInterval?

    mutating func reset() { self = Self() }

    mutating func handle(_ event: NSEvent) -> Bool {
        guard event.type == .flagsChanged, event.keyCode == 56 || event.keyCode == 60 else {
            reset()
            return false
        }

        let flags = event.modifierFlags.intersection(DesktopSearchShortcut.Key.modifiers)
        if flags == .shift, down == nil {
            if let firstRelease, event.timestamp - firstRelease > 0.5 { self.firstRelease = nil }
            down = (event.keyCode, event.timestamp)
            return false
        }

        guard flags.isEmpty, let down, down.key == event.keyCode, event.timestamp - down.time <= 0.35 else {
            reset()
            return false
        }

        self.down = nil
        if firstRelease != nil {
            reset()
            return true
        }
        firstRelease = event.timestamp
        return false
    }
}
