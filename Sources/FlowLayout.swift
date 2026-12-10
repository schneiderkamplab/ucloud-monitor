import SwiftUI

/// A wrapping flow for chip rows (chart-series legends, tags): subviews are
/// laid out in left-aligned rows that fit the proposed width, wrapping to the
/// next line instead of squeezing — an HStack would crush eight GPU chips
/// into unreadable slivers, this just takes a second row.
struct FlowLayout: Layout {
    /// Gap between chips inside a row.
    var spacing: CGFloat = 8
    /// Gap between rows.
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = Self.rows(proposalWidth: proposal.width ?? .infinity, subviews: subviews, spacing: spacing)
        var height: CGFloat = 0
        for row in rows {
            height += row.height
        }
        if rows.count > 1 {
            height += CGFloat(rows.count - 1) * lineSpacing
        }
        var width: CGFloat = 0
        for row in rows {
            width = max(width, row.width)
        }
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = Self.rows(proposalWidth: bounds.width, subviews: subviews, spacing: spacing)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX
            for slot in row.indices.indices {
                let index = row.indices[slot]
                let size = row.sizes[slot]
                let centerY = y + (row.height - size.height) / 2
                subviews[index].place(at: CGPoint(x: x, y: centerY), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var sizes: [CGSize] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private static func rows(proposalWidth: CGFloat, subviews: Subviews, spacing: CGFloat) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for (index, subview) in subviews.enumerated() {
            // Measure at the ideal size: chips must not shrink, they wrap.
            let size = subview.sizeThatFits(ProposedViewSize(width: nil, height: nil))
            if !row.indices.isEmpty {
                let needed = row.width + spacing + size.width
                if needed > proposalWidth {
                    rows.append(row)
                    row = Row()
                }
            }
            if row.indices.isEmpty {
                row.width = size.width
            } else {
                row.width = row.width + spacing + size.width
            }
            row.indices.append(index)
            row.sizes.append(size)
            row.height = max(row.height, size.height)
        }
        if !row.indices.isEmpty {
            rows.append(row)
        }
        return rows
    }
}
