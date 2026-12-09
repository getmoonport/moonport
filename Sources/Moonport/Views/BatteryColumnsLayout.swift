// Views/BatteryColumnsLayout.swift
// BATTERY-PAGE-DESIGN D12: weighted column rows (the mockup's CSS `fr` grids with minimums) as one Layout, instead of
// an `HStack` + `.frame(maxWidth: .infinity)` (`hstack-frame-priority-trap`). One subview per column.

import SwiftUI

/// Vertical placement of one column in its row.
enum BatteryColumnAlign: Equatable { case top, center, bottom }

private struct BatteryColumnAlignKey: LayoutValueKey {
    static let defaultValue: BatteryColumnAlign? = nil
}

extension View {
    /// Overrides the row's vertical alignment for this column.
    func batteryColumnAlign(_ a: BatteryColumnAlign) -> some View { layoutValue(key: BatteryColumnAlignKey.self, value: a) }
}

struct BatteryColumnsLayout: Layout {
    var columns: [BatteryColumns.Column]
    var spacing: CGFloat = 0
    var alignment: BatteryColumnAlign = .top
    /// Propose the row's tallest child height to every child (CSS `align-items: stretch`).
    var stretch = false

    /// `min` of this value on a `.fraction` column means "the subview's ideal width" (CSS `minmax(max-content, 1fr)`).
    static let idealMinimum: CGFloat = -1

    private func columnsFor(_ subviews: Subviews) -> [BatteryColumns.Column] {
        columns.enumerated().map { i, c in
            guard i < subviews.count else { return c }
            switch c {
            case .intrinsic(let ideal) where ideal <= 0:
                return .intrinsic(ideal: subviews[i].sizeThatFits(.unspecified).width)
            case .fraction(let w, let m) where m == Self.idealMinimum:
                return .fraction(weight: w, min: subviews[i].sizeThatFits(.unspecified).width)
            default: return c
            }
        }
    }

    private static func floor(of c: BatteryColumns.Column) -> CGFloat {
        switch c {
        case .intrinsic(let ideal): return ideal
        case .fraction(_, let m): return max(m, 0)
        }
    }

    private struct Row {
        var widths: [CGFloat]
        var sizes: [CGSize]
        var height: CGFloat
    }

    private func solve(width: CGFloat, subviews: Subviews) -> Row {
        let widths = BatteryColumns.widths(available: width, spacing: spacing, columns: columnsFor(subviews))
        var sizes: [CGSize] = []
        for (i, s) in subviews.enumerated() {
            let w = i < widths.count ? widths[i] : 0
            sizes.append(s.sizeThatFits(ProposedViewSize(width: w, height: nil)))
        }
        let height = sizes.map(\.height).max() ?? 0
        return Row(widths: widths, sizes: sizes, height: height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let cols = columnsFor(subviews)
        let ideal = cols.reduce(CGFloat(0)) { $0 + Self.floor(of: $1) } + spacing * CGFloat(max(cols.count - 1, 0))
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? ideal
        return CGSize(width: width, height: solve(width: width, subviews: subviews).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let row = solve(width: bounds.width, subviews: subviews)
        let rowHeight = max(row.height, bounds.height)
        var x = bounds.minX
        for (i, s) in subviews.enumerated() where i < row.widths.count {
            let size = row.sizes[i]
            let mode = s[BatteryColumnAlignKey.self] ?? alignment
            let h = stretch ? rowHeight : size.height
            var y = bounds.minY
            switch mode {
            case .top: break
            case .center: y += (rowHeight - size.height) / 2
            case .bottom: y += rowHeight - size.height
            }
            s.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(width: row.widths[i], height: h))
            x += row.widths[i] + spacing
        }
    }
}

extension View {
    /// 1 pt vertical dividers drawn over a `BatteryColumnsLayout` row at the start of the listed columns, full row height.
    /// The positions come from the same pure solver the layout uses; an overlay never feeds a size back into layout
    /// (`no-measured-size-feedback`). Fraction columns only: an intrinsic column's width is not known here.
    func batteryColumnDividers(_ columns: [BatteryColumns.Column], spacing: CGFloat, at indexes: [Int],
                               colour: Color = DS3.line) -> some View {
        overlay {
            GeometryReader { g in
                let widths = BatteryColumns.widths(available: g.size.width, spacing: spacing, columns: columns)
                ForEach(indexes, id: \.self) { i in
                    let x = widths.prefix(i).reduce(CGFloat(0), +) + spacing * CGFloat(i)
                    Rectangle().fill(colour).frame(width: 1, height: g.size.height)
                        .position(x: x + 0.5, y: g.size.height / 2)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}
