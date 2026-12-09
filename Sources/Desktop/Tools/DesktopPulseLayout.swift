import SwiftUI

/// Groups cards using the space offered by the workspace, which is already measured in points.
/// One layout keeps the same subviews alive when a window crosses a width or display boundary.
struct DesktopPulseGrid: Layout {
    let minimumColumnWidth: CGFloat
    let columnOptions: [Int]
    var spacing: CGFloat = 12

    private func columns(for width: CGFloat) -> Int {
        columnOptions.last {
            CGFloat($0) * minimumColumnWidth + CGFloat($0 - 1) * spacing <= width
        } ?? 1
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maximumColumns = columnOptions.last ?? 1
        let width = proposal.width.flatMap { $0.isFinite ? max(0, $0) : nil }
            ?? minimumColumnWidth * CGFloat(maximumColumns) + spacing * CGFloat(maximumColumns - 1)
        let grid = measure(width: width, subviews: subviews)
        return .init(width: width, height: grid.rowHeights.reduce(0, +) + spacing * CGFloat(max(0, grid.rowHeights.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let grid = measure(width: bounds.width, subviews: subviews)
        var y = bounds.minY
        for (row, height) in grid.rowHeights.enumerated() {
            for column in 0..<grid.columns {
                let index = row * grid.columns + column
                guard index < subviews.count else { break }
                let x = bounds.minX + CGFloat(column) * (grid.columnWidth + spacing)
                subviews[index].place(at: .init(x: x, y: y), anchor: .topLeading,
                                      proposal: .init(width: grid.columnWidth, height: nil))
            }
            y += height + spacing
        }
    }

    private func measure(width: CGFloat, subviews: Subviews) -> (columns: Int, columnWidth: CGFloat, rowHeights: [CGFloat]) {
        let count = min(columns(for: width), max(1, subviews.count))
        let columnWidth = max(0, (width - CGFloat(count - 1) * spacing) / CGFloat(count))
        let proposal = ProposedViewSize(width: columnWidth, height: nil)
        var heights = Array(repeating: CGFloat.zero, count: (subviews.count + count - 1) / count)
        for (index, subview) in subviews.enumerated() {
            heights[index / count] = max(heights[index / count], subview.sizeThatFits(proposal).height)
        }
        return (count, columnWidth, heights)
    }
}

struct DesktopPulsePanel<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    var fill: Color?
    @ViewBuilder var content: Content

    var body: some View {
        let palette = WorkbenchPalette(scheme: scheme)
        VStack(alignment: .leading, spacing: 8) { content }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(fill ?? palette.surface, in: .rect(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(palette.border).allowsHitTesting(false) }
    }
}
