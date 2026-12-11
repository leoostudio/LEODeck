import SwiftUI

struct QuickActionGrid<Tile: View>: View {
    let layout: QuickActionLayout
    var showsGroupTitles = true
    @ViewBuilder let tile: (QuickActionItem) -> Tile

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            ForEach(layout.groups.filter { !$0.items.isEmpty }) { group in
                VStack(alignment: .leading, spacing: 7) {
                    if showsGroupTitles {
                        Text(group.title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader)
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 7),
                                             count: layout.columns == 1 ? 1 : 2), spacing: 7) {
                        ForEach(group.items, content: tile)
                    }
                }
            }
        }
    }
}

struct QuickActionTileLabel: View {
    let title: String
    let icon: String
    let indicator: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(palette.ink).frame(width: 15)
                .accessibilityHidden(true)
            Text(title).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 3)
            Image(systemName: indicator)
                .foregroundStyle(palette.muted).font(.system(size: 8, weight: .medium))
                .accessibilityHidden(true)
        }
        .font(.system(size: 11, weight: .medium))
        .padding(.horizontal, 9)
        .frame(height: 35)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 7))
        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(palette.border).allowsHitTesting(false) }
        .contentShape(Rectangle())
        .help(title)
    }
}

extension QuickAction {
    var indicator: String {
        switch self {
        case .query: "arrow.right"
        case .sessions: "arrow.up.right"
        default: "chevron.right"
        }
    }

    var destinations: [QuickActionDestination] {
        guard case .preset(let preset) = self else { return [] }
        if preset.showsLogs { return [.desktop, .panel] }
        if MaintenanceAction(preset) != nil { return [.desktop, .terminal] }
        return []
    }
}
