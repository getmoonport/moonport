// Engine/MemoryChartGeometry.swift
// MEMORY-PAGE-DESIGN S2: exact ring and spectrum geometry of the Memory composition chart (v34 handoff §3.3, §3.4).
// Pure CoreGraphics; the layer hosts draw these paths and the future hit testing (S3) reads the same ones.
import CoreGraphics
import Foundation

enum MemoryRingGeometry {
    /// Reference frame; drawn at `frame / size` through one container transform.
    static let size: CGFloat = 248
    static let outer = 105.0, inner = 81.0, mid = 93.0
    private static let centre = 124.0
    /// Keys of spans under this angle sit outside the ring on a leader.
    private static let tinySpan = 9 * Double.pi / 180

    struct Wedge: Equatable {
        var start, span, drawStart, drawEnd, corner, outerInset, innerInset: Double
    }

    /// θ = 0 at 12 o'clock, clockwise, y down.
    static func point(radius: Double, angle: Double) -> CGPoint {
        CGPoint(x: centre + radius * sin(angle), y: centre - radius * cos(angle))
    }

    /// A nonzero part is never drawn narrower than this chord at the mid radius, at the smallest supported ring frame
    /// (A1.1, user decision 2026-12-07; a deliberate departure from v34 §3.4 "true angular shares"). Points on screen.
    static let minChord = 6.0
    /// The smallest ring frame the page lays out (`MemoryOverviewMetrics.ringFrame`'s lower clamp).
    static let smallestFrame = 223.0
    /// `minChord` in reference units: the container transform scales the drawing by `frame / size`, so the reference
    /// chord is larger by `size / smallestFrame` to still measure `minChord` points at the smallest frame.
    static let minChordReference = minChord * Double(size) / smallestFrame
    /// Smallest slot (span including both gaps) whose drawn span `s - 2g` has the chord `minChordReference` at the mid
    /// radius: the gap is `0.1 s` at this size (`0.1 s < 1 / mid`), so `0.8 s = 2 asin(chord / (2 mid))`.
    private static let minSlot = 2 * asin(minChordReference / (2 * mid)) / 0.8

    /// Slot angles in radians, index-aligned; 0 for f <= 0 or non-finite. A slot under `minSlot` grows to it and the
    /// growth is taken from the largest part, so the ring still closes. That holds for the fixed six-category ring:
    /// five tiny parts need at most 5 × `minSlot` (≈ 26°), and the largest of six parts is at least 60°. A ring with
    /// many parts all under `minSlot` would overlap; it does not exist here.
    static func slots(fractions: [Double]) -> [Double] {
        var s = fractions.map { f in f.isFinite && f > 0 ? 2 * Double.pi * f : 0 }
        var extra = 0.0
        for i in s.indices where s[i] > 0 && s[i] < minSlot {
            extra += minSlot - s[i]
            s[i] = minSlot
        }
        if extra > 0, let big = s.indices.max(by: { s[$0] < s[$1] }) { s[big] = max(minSlot, s[big] - extra) }
        return s
    }

    /// Index-aligned; nil for f <= 0 or non-finite.
    static func wedges(fractions: [Double]) -> [Wedge?] { wedges(slots: slots(fractions: fractions)) }

    /// The wedges of an already computed slot vector (a tick glide interpolates slots, B1.2).
    static func wedges(slots: [Double]) -> [Wedge?] {
        var prefix = 0.0
        return slots.map { s in
            guard s > 0 else { return nil }
            let a = prefix
            prefix += s
            let g = min(1 / mid, 0.1 * s)
            let b = a + s - g
            let q = s - 2 * g
            let k = sin(min(0.45 * q, Double.pi / 2 - 0.001))
            let c = max(0, min(7, (outer - inner) / 2 - 0.001, outer * k / (1 + k), inner * k / (1 - k)))
            return Wedge(start: a, span: s, drawStart: a + g, drawEnd: b, corner: c,
                         outerInset: asin(c / (outer - c)), innerInset: asin(c / (inner + c)))
        }
    }

    private static func phi(_ theta: Double) -> Double { theta - Double.pi / 2 }

    /// Appends `segments` cubic curves along a circular arc from angle `from` to `to` (radians in the `phi` frame, the
    /// sweep keeps its sign, no implicit line). A fixed curve count keeps the path topology identical for every wedge, so
    /// Core Animation can interpolate between two wedge paths (S3 D2); `CGPath.addArc` emits a span-dependent number.
    private static func appendArc(_ p: CGMutablePath, centre: CGPoint, radius: Double, from: Double, to: Double,
                                  segments: Int) {
        let step = (to - from) / Double(segments)
        let handle = 4.0 / 3.0 * tan(step / 4) * radius
        func at(_ a: Double) -> CGPoint { CGPoint(x: Double(centre.x) + radius * cos(a), y: Double(centre.y) + radius * sin(a)) }
        func tangent(_ a: Double) -> CGPoint { CGPoint(x: -sin(a) * handle, y: cos(a) * handle) }
        for i in 0..<segments {
            let a = from + step * Double(i), b = a + step
            let p0 = at(a), p3 = at(b), t0 = tangent(a), t3 = tangent(b)
            p.addCurve(to: p3, control1: CGPoint(x: p0.x + t0.x, y: p0.y + t0.y),
                       control2: CGPoint(x: p3.x - t3.x, y: p3.y - t3.y))
        }
    }

    /// Always 20 elements: move, 4 curves, 2, line, 2, 4, 2, line, 2, close.
    static func path(_ w: Wedge) -> CGPath {
        let R = outer, r = inner, c = w.corner
        let A = w.drawStart, b = w.drawEnd
        let dO = w.outerInset, dI = w.innerInset
        let ro = ((R - c) * (R - c) - c * c).squareRoot()
        let ri = ((r + c) * (r + c) - c * c).squareRoot()
        let o = CGPoint(x: centre, y: centre)
        let p = CGMutablePath()
        p.move(to: point(radius: R, angle: A + dO))
        appendArc(p, centre: o, radius: R, from: phi(A + dO), to: phi(b - dO), segments: 4)
        appendArc(p, centre: point(radius: R - c, angle: b - dO), radius: c, from: phi(b - dO),
                  to: phi(b) + Double.pi / 2, segments: 2)
        p.addLine(to: point(radius: ri, angle: b))
        appendArc(p, centre: point(radius: r + c, angle: b - dI), radius: c, from: phi(b) + Double.pi / 2,
                  to: phi(b - dI) + Double.pi, segments: 2)
        appendArc(p, centre: o, radius: r, from: phi(b - dI), to: phi(A + dI), segments: 4)
        appendArc(p, centre: point(radius: r + c, angle: A + dI), radius: c, from: phi(A + dI) + Double.pi,
                  to: phi(A) + 3 * Double.pi / 2, segments: 2)
        p.addLine(to: point(radius: ro, angle: A))
        appendArc(p, centre: point(radius: R - c, angle: A + dO), radius: c, from: phi(A) + 3 * Double.pi / 2,
                  to: phi(A + dO) + 2 * Double.pi, segments: 2)
        p.closeSubpath()
        return p
    }

    /// A zero wedge inside a path animation: the same 20 elements with every point at the mid radius on `angle`.
    static func collapsedPath(angle: Double) -> CGPath {
        let q = point(radius: mid, angle: angle)
        let p = CGMutablePath()
        p.move(to: q)
        func curves(_ n: Int) { for _ in 0..<n { p.addCurve(to: q, control1: q, control2: q) } }
        curves(4); curves(2); p.addLine(to: q); curves(2); curves(4); curves(2); p.addLine(to: q); curves(2)
        p.closeSubpath()
        return p
    }

    /// Start angle of each index: the prefix sum of the slots (a zero part sits at the boundary of its neighbours).
    static func boundaries(fractions: [Double]) -> [Double] { boundaries(slots: slots(fractions: fractions)) }

    static func boundaries(slots: [Double]) -> [Double] {
        var prefix = 0.0
        return slots.map { s in
            defer { prefix += s }
            return prefix
        }
    }

    /// Ring hit test in the reference frame: the wedge slot under `p` when `p` is in the ring band 72...118 from the
    /// centre, with the pointer's angle (0 at 12 o'clock, clockwise).
    static func hit(_ p: CGPoint, wedges: [Wedge?]) -> (index: Int, angle: Double)? {
        let dx = Double(p.x) - centre, dy = centre - Double(p.y)
        let rho = (dx * dx + dy * dy).squareRoot()
        guard rho >= 72, rho <= 118 else { return nil }
        var theta = atan2(dx, dy)
        if theta < 0 { theta += 2 * Double.pi }
        for (i, w) in wedges.enumerated() {
            if let w, theta >= w.start, theta < w.start + w.span { return (i, theta) }
        }
        return nil
    }

    /// Key position: span < 9° → radius 118 on the bisector (outside, with a leader), else radius 93.
    static func key(_ w: Wedge) -> (center: CGPoint, outside: Bool) {
        let bis = w.start + w.span / 2
        let outside = w.span < tinySpan
        return (point(radius: outside ? 118 : mid, angle: bis), outside)
    }

    static func leader(_ w: Wedge) -> (from: CGPoint, to: CGPoint) {
        let bis = w.start + w.span / 2
        return (point(radius: outer, angle: bis), point(radius: 112, angle: bis))
    }
}

struct MemorySpectrumGeometry: Equatable {
    var top, baseline, laneWidth, barWidth: CGFloat
    /// Vertical extent of the plot (guide to guide). 144 unless the viewport stretches the Spectrum to the Ring's height.
    var plotHeight: CGFloat
    /// nil for a zero (or non-finite) part.
    var bars: [CGRect?]
    /// Guide lines at the levels ceiling, ceiling / 2 and 0.
    var guideY: [CGFloat]

    /// The plot's top margin, the same at both ceilings: the card height never depends on the scale (C1, user 2026-12-08).
    /// A value label above a tall bar may rise into the card's own padding.
    static let plotTop: CGFloat = 7

    /// Shortest drawn bar (the top cap is 7 pt).
    static let minBarHeight: CGFloat = 7

    /// The plot's height when nothing stretches it, and its lower bound.
    static let basePlotHeight: CGFloat = 144

    /// Space between the host's top and the plot's top margin line: the value label of a tall bar rises into it.
    static let hostInset: CGFloat = 24

    /// Height of a bar whose part fills `unit` of the plot (`min(f, ceiling) / ceiling`, 0 = no bar): at least the cap.
    static func barHeight(unit: CGFloat, plotHeight: CGFloat) -> CGFloat {
        unit > 0 ? max(plotHeight * unit, minBarHeight) : 0
    }

    /// The share of the plot a part fills; 0 for a zero or non-finite part (no bar).
    static func unit(fraction f: Double, ceiling: Double) -> CGFloat {
        guard f.isFinite, f > 0, ceiling > 0 else { return 0 }
        return CGFloat(min(f, ceiling) / ceiling)
    }

    /// 100 % when any part is above one half, else 50 %.
    static func ceiling(_ fractions: [Double]) -> Double {
        fractions.contains { $0 > 0.5 } ? 1.0 : 0.5
    }

    init(width: CGFloat, fractions: [Double], ceiling: Double, plotHeight: CGFloat = MemorySpectrumGeometry.basePlotHeight) {
        let w = width.isFinite ? max(width, 0) : 0
        let P = plotHeight.isFinite ? max(plotHeight, Self.basePlotHeight) : Self.basePlotHeight
        self.plotHeight = P
        top = Self.plotTop
        baseline = top + P
        laneWidth = max(0, (w - 78) / 6)
        barWidth = min(0.58 * laneWidth, 64)
        guideY = [top, top + P / 2, top + P]
        let L = laneWidth, bw = barWidth, base = baseline
        bars = fractions.enumerated().map { i, f in
            guard f.isFinite, f > 0 else { return nil }
            // A1.1: a nonzero bar is at least `minBarHeight` tall so its full top cap shows; guides keep the true scale.
            let h = Self.barHeight(unit: Self.unit(fraction: f, ceiling: ceiling), plotHeight: P)
            return CGRect(x: 38 + CGFloat(i) * (L + 8) + (L - bw) / 2, y: base - h, width: bw, height: h)
        }
    }

    /// A mounted plot keeps the 100 % scale once it has gone there (the handoff: "leave the extended scale in place for
    /// the mounted plot"): the scale after a tick is the larger of the current one and the new sample's.
    static func latchedCeiling(current: Double, fractions: [Double]) -> Double {
        max(current, ceiling(fractions))
    }

    /// True when going from one set of fractions to another moves the scale or any bar by at least a point (the
    /// bars snap below that, R1), so the SwiftUI layout glide runs only when the bars' glide runs.
    static func heightsMove(fromFractions a: [Double], fromCeiling ac: Double,
                            toFractions b: [Double], toCeiling bc: Double) -> Bool {
        let g = MemorySpectrumGeometry(width: 0, fractions: a, ceiling: ac)
        let h = MemorySpectrumGeometry(width: 0, fractions: b, ceiling: bc)
        if abs(g.top - h.top) >= 1 { return true }
        func height(_ geo: MemorySpectrumGeometry, _ i: Int) -> CGFloat { i < geo.bars.count ? (geo.bars[i]?.height ?? 0) : 0 }
        return (0..<max(g.bars.count, h.bars.count)).contains { abs(height(g, $0) - height(h, $0)) >= 1 }
    }

    func laneX(_ i: Int) -> CGFloat { 38 + CGFloat(i) * (laneWidth + 8) }

    /// Column under `p` (geometry coordinates, y 0 at the plot's top margin): inside the bar area (`plotHeight` tall) and between
    /// the first and last bar edges; the lane whose centre is nearest.
    func column(at p: CGPoint) -> Int? {
        guard p.y >= top, p.y <= baseline,
              p.x >= laneX(0) + (laneWidth - barWidth) / 2, p.x <= laneX(5) + (laneWidth + barWidth) / 2 else { return nil }
        return (0..<6).min { abs(laneX($0) + laneWidth / 2 - p.x) < abs(laneX($1) + laneWidth / 2 - p.x) }
    }

    /// Bar contour in bar-local coordinates: squircle top corners (cap = min(7, bw / 2)), flat base. The path is
    /// `max(height, cap)` tall; the host clips it to the real height, so a short bar shows the true top outline.
    static func barPath(width bw: CGFloat, height: CGFloat) -> CGPath {
        let cap = min(7, bw / 2), u = cap / 7
        let H = max(height, cap)
        let p = CGMutablePath()
        p.move(to: CGPoint(x: cap, y: 0))
        p.addLine(to: CGPoint(x: bw - cap, y: 0))
        p.addCurve(to: CGPoint(x: bw - 1.82 * u, y: 1.82 * u), control1: CGPoint(x: bw - 5.04 * u, y: 0),
                   control2: CGPoint(x: bw - 3.64 * u, y: 0))
        p.addCurve(to: CGPoint(x: bw, y: cap), control1: CGPoint(x: bw, y: 3.64 * u),
                   control2: CGPoint(x: bw, y: 5.04 * u))
        p.addLine(to: CGPoint(x: bw, y: H))
        p.addLine(to: CGPoint(x: 0, y: H))
        p.addLine(to: CGPoint(x: 0, y: cap))
        p.addCurve(to: CGPoint(x: 1.82 * u, y: 1.82 * u), control1: CGPoint(x: 0, y: 5.04 * u),
                   control2: CGPoint(x: 0, y: 3.64 * u))
        p.addCurve(to: CGPoint(x: cap, y: 0), control1: CGPoint(x: 3.64 * u, y: 0),
                   control2: CGPoint(x: 5.04 * u, y: 0))
        p.closeSubpath()
        return p
    }
}

/// What a mounted Spectrum shows: the fractions and the scale, which only ever goes up while the plot is mounted. A new
/// plot (page left, mode switched to Ring) starts from `init`, which takes the scale of its current sample.
struct MemorySpectrumScale: Equatable {
    private(set) var fractions: [Double]
    private(set) var ceiling: Double

    init(fractions: [Double]) {
        self.fractions = fractions
        ceiling = MemorySpectrumGeometry.ceiling(fractions)
    }

    /// Takes a new sample; returns whether any bar or the scale moves by a point or more (otherwise it snaps).
    @discardableResult
    mutating func update(to new: [Double]) -> Bool {
        let next = MemorySpectrumGeometry.latchedCeiling(current: ceiling, fractions: new)
        let moves = MemorySpectrumGeometry.heightsMove(fromFractions: fractions, fromCeiling: ceiling,
                                                       toFractions: new, toCeiling: next)
        fractions = new
        ceiling = next
        return moves
    }
}
