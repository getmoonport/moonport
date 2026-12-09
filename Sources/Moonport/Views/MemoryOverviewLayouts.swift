// Views/MemoryOverviewLayouts.swift
// MEMORY-PAGE-DESIGN S2: the lanes of the Memory overview and ranking as custom `Layout`s. Each reads only the width
// its parent proposes (`no-measured-size-feedback`) and derives every lane from `MemoryOverviewMetrics` (D2, D3).

import SwiftUI

private func proposedWidth(_ p: ProposedViewSize, fallback: CGFloat) -> CGFloat {
    guard let w = p.width, w.isFinite else { return fallback }
    return max(w, 0)
}

struct MemoryTracksLayout: Layout {
    enum Tracks { case heading, aux, pressureRow, ringBody, ringInspector, spectrumInspector }
    let tracks: Tracks

    private func fallbackWidth() -> CGFloat {
        switch tracks {
        case .heading, .aux: return 1050
        case .pressureRow: return 437.8
        default: return 1018
        }
    }

    private func metrics(_ width: CGFloat) -> MemoryOverviewMetrics {
        switch tracks {
        case .heading, .aux: return .forContent(width)
        case .pressureRow: return .forHeadingLeft(width)
        case .ringBody, .ringInspector, .spectrumInspector: return .forFieldInner(width)
        }
    }

    /// Column widths for a column track set; empty for the pressure row.
    private func columns(_ m: MemoryOverviewMetrics, width: CGFloat) -> [CGFloat] {
        // A zero or tiny proposal makes the lane formulas negative: no lane is ever proposed a negative width.
        rawColumns(m, width: width).map { max(0, $0) }
    }

    private func rawColumns(_ m: MemoryOverviewMetrics, width: CGFloat) -> [CGFloat] {
        switch tracks {
        case .heading: return [m.headLeft, m.headRight]
        case .aux: return Array(repeating: m.auxLane, count: 4)
        case .pressureRow: return []
        case .ringBody, .ringInspector: return [m.ringLane, m.legendLane]
        case .spectrumInspector: return [m.spectrumInspectorLeft, max(0, width - m.spectrumInspectorLeft - m.gap)]
        }
    }

    private var topAligned: Bool { tracks == .heading || tracks == .aux }

    private func heights(_ subviews: Subviews, _ cols: [CGFloat], _ m: MemoryOverviewMetrics) -> [CGFloat] {
        subviews.enumerated().map { i, s in
            if tracks == .ringBody, i == 0 { return m.ringFrame }
            guard i < cols.count else { return s.sizeThatFits(.unspecified).height }
            return s.sizeThatFits(ProposedViewSize(width: cols[i], height: nil)).height
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposedWidth(proposal, fallback: fallbackWidth())
        let m = metrics(w)
        if tracks == .pressureRow {
            let word = subviews.first?.sizeThatFits(.unspecified).height ?? 0
            return CGSize(width: w, height: max(40, word))
        }
        let h = heights(subviews, columns(m, width: w), m).max() ?? 0
        return CGSize(width: w, height: h)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let w = bounds.width
        let m = metrics(w)
        if tracks == .pressureRow {
            guard subviews.count >= 2 else { return }
            let wordSize = subviews[0].sizeThatFits(.unspecified)
            let pips = subviews[1].sizeThatFits(.unspecified)
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                              proposal: ProposedViewSize(wordSize))
            subviews[1].place(at: CGPoint(x: bounds.minX + wordSize.width + m.gap, y: bounds.midY), anchor: .leading,
                              proposal: ProposedViewSize(pips))
            return
        }
        let cols = columns(m, width: w)
        var x = bounds.minX
        for (i, s) in subviews.enumerated() where i < cols.count {
            let cw = cols[i]
            if tracks == .ringBody, i == 0 {
                let f = m.ringFrame
                s.place(at: CGPoint(x: x + cw / 2, y: bounds.midY), anchor: .center,
                        proposal: ProposedViewSize(width: f, height: f))
            } else if topAligned {
                s.place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading,
                        proposal: ProposedViewSize(width: cw, height: nil))
            } else {
                s.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                        proposal: ProposedViewSize(width: cw, height: nil))
            }
            x += cw + m.gap
        }
    }
}

/// One subview inset on all sides by the overview gap. The proposal is the card's content width.
struct MemoryFieldPadding: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposedWidth(proposal, fallback: 1050)
        let gap = MemoryOverviewMetrics.forContent(w).gap
        let h = subviews.first?.sizeThatFits(ProposedViewSize(width: max(0, w - 2 * gap), height: nil)).height ?? 0
        return CGSize(width: w, height: h + 2 * gap)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let gap = MemoryOverviewMetrics.forContent(bounds.width).gap
        subviews.first?.place(at: CGPoint(x: bounds.minX + gap, y: bounds.minY + gap), anchor: .topLeading,
                              proposal: ProposedViewSize(width: max(0, bounds.width - 2 * gap), height: nil))
    }
}

/// Height of the spectrum plot host for a plot `plotHeight` tall: the baseline sits at y `plotHeight + 24`, the guides
/// at 24, 24 + plotHeight / 2 and 24 + plotHeight (168 for the 144 pt plot).
func memorySpectrumHostHeight(plotHeight: CGFloat = MemorySpectrumGeometry.basePlotHeight) -> CGFloat {
    plotHeight + MemorySpectrumGeometry.hostInset
}

/// Six bar heights as a vector the layout can animate.
struct MemoryBarHeights: VectorArithmetic {
    var values: [Double]

    /// Six lanes of zero, so `a - a == .zero` (the additive identity SwiftUI's animation deltas rely on).
    static var zero: MemoryBarHeights { MemoryBarHeights(values: Array(repeating: 0, count: 6)) }

    private static func combine(_ a: MemoryBarHeights, _ b: MemoryBarHeights, _ f: (Double, Double) -> Double) -> MemoryBarHeights {
        MemoryBarHeights(values: (0..<max(a.values.count, b.values.count)).map { i in
            f(i < a.values.count ? a.values[i] : 0, i < b.values.count ? b.values[i] : 0)
        })
    }

    static func + (a: MemoryBarHeights, b: MemoryBarHeights) -> MemoryBarHeights { combine(a, b, +) }
    static func - (a: MemoryBarHeights, b: MemoryBarHeights) -> MemoryBarHeights { combine(a, b, -) }
    mutating func scale(by rhs: Double) { values = values.map { $0 * rhs } }
    var magnitudeSquared: Double { values.reduce(0) { $0 + $1 * $1 } }
}

/// Subviews in order: plot host, 3 guide labels, 6 value labels, 6 lane labels (D6). The host is `plotHeight + 24` tall
/// with its baseline at its bottom, so it is placed at `top - 24`. The plot is 144 pt tall unless the proposal gives
/// the layout more height (the viewport proposes the Ring's height, C4.2): then the plot stretches by the extra, and
/// only its vertical extent scales. The layout is animatable over the plot's top margin and
/// the six bar units: a scale change then moves the labels, the host and the card height in one SwiftUI animation
/// while the bars glide in Core Animation (R3). Units (the share of the plot a bar fills), not fractions, are
/// interpolated, so the labels follow the bars' linear glide whatever the plot's height.
struct MemorySpectrumLayout: Layout {
    var top: CGFloat
    /// Six bar units (`MemorySpectrumGeometry.unit`), 0 for a part without a bar.
    var units: [CGFloat]

    init(fractions: [Double], ceiling: Double) {
        top = MemorySpectrumGeometry.plotTop
        units = (0..<6).map { $0 < fractions.count ? MemorySpectrumGeometry.unit(fraction: fractions[$0], ceiling: ceiling) : 0 }
    }

    var animatableData: AnimatablePair<CGFloat, MemoryBarHeights> {
        get { AnimatablePair(top, MemoryBarHeights(values: units.map { Double($0) })) }
        set {
            top = newValue.first
            units = newValue.second.values.map { CGFloat($0) }
        }
    }

    /// Lane x positions only depend on the width.
    private func lanes(_ width: CGFloat) -> MemorySpectrumGeometry {
        MemorySpectrumGeometry(width: width, fractions: [], ceiling: 1)
    }

    /// Space the plot leaves below its baseline: the gap to the lane labels and their band (32 pt, or the tallest label).
    private func labelBand(_ subviews: Subviews, _ g: MemorySpectrumGeometry) -> CGFloat {
        var tallest: CGFloat = 0
        if subviews.count >= 16 {
            for i in 0..<6 {
                let h = subviews[10 + i].sizeThatFits(ProposedViewSize(width: max(0, g.laneWidth - 6), height: nil)).height
                tallest = max(tallest, h)
            }
        }
        return 8 + max(32, tallest)
    }

    /// The plot height for a layout `height` tall: what is left above the label band, never below 144.
    private func plotHeight(forHeight height: CGFloat?, band: CGFloat) -> CGFloat {
        guard let height, height.isFinite else { return MemorySpectrumGeometry.basePlotHeight }
        return max(MemorySpectrumGeometry.basePlotHeight, height - top - band)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposedWidth(proposal, fallback: 776)
        let band = labelBand(subviews, lanes(w))
        return CGSize(width: w, height: top + plotHeight(forHeight: proposal.height, band: band) + band)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count >= 16 else { return }
        let g = lanes(bounds.width)
        let band = labelBand(subviews, g)
        let plot = plotHeight(forHeight: bounds.height, band: band)
        let baseline = top + plot
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY + top - MemorySpectrumGeometry.hostInset),
                          anchor: .topLeading,
                          proposal: ProposedViewSize(width: bounds.width, height: memorySpectrumHostHeight(plotHeight: plot)))
        for k in 0..<3 {
            subviews[1 + k].place(at: CGPoint(x: bounds.minX + 30, y: bounds.minY + top + plot / 2 * CGFloat(k)),
                                  anchor: .trailing, proposal: .unspecified)
        }
        for i in 0..<6 {
            let cx = bounds.minX + g.laneX(i) + g.laneWidth / 2
            let h = MemorySpectrumGeometry.barHeight(unit: i < units.count ? units[i] : 0, plotHeight: plot)
            subviews[4 + i].place(at: CGPoint(x: cx, y: bounds.minY + baseline - h - 5), anchor: .bottom,
                                  proposal: .unspecified)
            subviews[10 + i].place(at: CGPoint(x: cx, y: bounds.minY + baseline + 8), anchor: .top,
                                   proposal: ProposedViewSize(width: max(0, g.laneWidth - 6), height: nil))
        }
    }
}

/// The ranking's four columns (process, relative bar, CPU, memory). Widths come from the proposed width only.
struct MemoryRankGridLayout: Layout {
    private func widths(_ width: CGFloat) -> [CGFloat] {
        MemoryRankColumns.widths(available: width - 3 * MemoryRankColumns.gap)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposedWidth(proposal, fallback: 760)
        let cols = widths(w)
        let h = subviews.enumerated().map { i, s in
            i < cols.count ? s.sizeThatFits(ProposedViewSize(width: cols[i], height: nil)).height : 0
        }.max() ?? 0
        return CGSize(width: w, height: h)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let cols = widths(bounds.width)
        var x = bounds.minX
        for (i, s) in subviews.enumerated() where i < cols.count {
            let cw = cols[i]
            if i >= 2 {
                s.place(at: CGPoint(x: x + cw, y: bounds.midY), anchor: .trailing,
                        proposal: ProposedViewSize(width: cw, height: nil))
            } else {
                s.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                        proposal: ProposedViewSize(width: cw, height: nil))
            }
            x += cw + MemoryRankColumns.gap
        }
    }
}
