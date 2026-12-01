import AppKit

enum DeckBrand {
    static let name = "LEO Deck"
    static let credit = "Powered by LEO CN WANG"

    @MainActor static let statusIcon = NSImage(named: "MenuBarIconTemplate")
        ?? NSImage(systemSymbolName: "switch.2", accessibilityDescription: nil)
        ?? NSImage()
}
