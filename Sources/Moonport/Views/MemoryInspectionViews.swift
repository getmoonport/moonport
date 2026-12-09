// Views/MemoryInspectionViews.swift
// MEMORY-PAGE-DESIGN S3: pointer plumbing and the legend surface of the Memory overview's inspection (hover and pin).
// The hit areas are transparent and hidden from accessibility: the legend items and lane labels are the focus stops.

import SwiftUI

/// Hover scrub angle goes straight from the hit area to the ring host, never through SwiftUI state: a pointer move
/// would otherwise re-render the card (D10). Not observable by design. It also keeps the last pointer position, so a
/// data change can name the category under a resting pointer again.
@MainActor
final class MemoryRingDriver {
    weak var view: MemoryRingLayerView?
    /// The pointer inside the hit area (local to the ring frame of side `side`); nil while it is outside.
    var pointer: (local: CGPoint, side: CGFloat)?

    /// `p` is local to the ring frame of side `side`; `slots` are the wedge slots of the data the ring shows now (its
    /// target, not a mid-glide frame), so hover, needle and click name the same category as the footer.
    nonisolated static func hit(local p: CGPoint, side: CGFloat, slots: [Double]) -> (key: MemorySegmentKey, angle: Double)? {
        guard side > 0 else { return nil }
        let scale = MemoryRingGeometry.size / side
        let wedges = MemoryRingGeometry.wedges(slots: slots)
        guard let h = MemoryRingGeometry.hit(CGPoint(x: p.x * scale, y: p.y * scale), wedges: wedges),
              MemorySegmentKey.allCases.indices.contains(h.index) else { return nil }
        return (MemorySegmentKey.allCases[h.index], h.angle)
    }

    /// The category under the resting pointer for new `slots`; nil when the pointer is outside the hit area (the
    /// caller leaves the hover alone) or over no wedge (`.some(nil)`).
    func rehit(slots: [Double]) -> (key: MemorySegmentKey, angle: Double)?? {
        guard let pointer else { return nil }
        return .some(Self.hit(local: pointer.local, side: pointer.side, slots: slots))
    }

    func scrub(_ angle: Double?) { view?.setScrub(angle) }
}

struct MemoryRingHitArea: View {
    let side: CGFloat
    let driver: MemoryRingDriver
    /// Slots of the data the ring shows now.
    let slots: [Double]
    let onHover: (MemorySegmentKey?) -> Void
    let onTap: (MemorySegmentKey) -> Void

    var body: some View {
        Color.clear
            .frame(width: side, height: side)
            .contentShape(Rectangle())
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active(let p):
                    driver.pointer = (p, side)
                    let h = MemoryRingDriver.hit(local: p, side: side, slots: slots)
                    driver.scrub(h?.angle)
                    onHover(h?.key)
                case .ended:
                    driver.pointer = nil
                    driver.scrub(nil)
                    onHover(nil)
                }
            }
            .onTapGesture(coordinateSpace: .local) { p in
                if let h = MemoryRingDriver.hit(local: p, side: side, slots: slots) { onTap(h.key) }
            }
            .accessibilityHidden(true)
    }
}

struct MemorySpectrumHitArea: View {
    let geometry: MemorySpectrumGeometry
    let onHover: (MemorySegmentKey?) -> Void
    let onTap: (MemorySegmentKey) -> Void

    /// Host-local point to geometry coordinates (the host's baseline is at its bottom, y `plotHeight + 24`, the geometry's at `top + plotHeight`).
    private func key(_ p: CGPoint) -> MemorySegmentKey? {
        let local = CGPoint(x: p.x, y: p.y - (MemorySpectrumGeometry.hostInset - geometry.top))
        guard let i = geometry.column(at: local), MemorySegmentKey.allCases.indices.contains(i) else { return nil }
        return MemorySegmentKey.allCases[i]
    }

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active(let p): onHover(key(p))
                case .ended: onHover(nil)
                }
            }
            .onTapGesture(coordinateSpace: .local) { p in
                if let k = key(p) { onTap(k) }
            }
            .accessibilityHidden(true)
    }
}

/// The legend item's hover / pin surface: a rounded rectangle with squircle corners (v34 legend path).
struct MemoryLegendSurface: Shape {
    func path(in rect: CGRect) -> Path {
        let r0 = rect.insetBy(dx: 0.5, dy: 0.5)
        let r = max(0, min(18, (r0.width) / 2, (r0.height) / 2))
        var p = Path()
        // Corner curve in normalised coordinates, origin at the rect's corner: (1,0) -> (.26,.26) -> (0,1).
        func corner(_ map: (CGFloat, CGFloat) -> CGPoint, reversed: Bool) {
            let pts: [(CGFloat, CGFloat)] = reversed
                ? [(0, 1), (0, 0.72), (0, 0.52), (0.26, 0.26), (0.52, 0), (0.72, 0), (1, 0)]
                : [(1, 0), (0.72, 0), (0.52, 0), (0.26, 0.26), (0, 0.52), (0, 0.72), (0, 1)]
            p.addCurve(to: map(pts[3].0, pts[3].1), control1: map(pts[1].0, pts[1].1), control2: map(pts[2].0, pts[2].1))
            p.addCurve(to: map(pts[6].0, pts[6].1), control1: map(pts[4].0, pts[4].1), control2: map(pts[5].0, pts[5].1))
        }
        p.move(to: CGPoint(x: r0.minX + r, y: r0.minY))
        p.addLine(to: CGPoint(x: r0.maxX - r, y: r0.minY))
        corner({ CGPoint(x: r0.maxX - $0 * r, y: r0.minY + $1 * r) }, reversed: false)            // top right
        p.addLine(to: CGPoint(x: r0.maxX, y: r0.maxY - r))
        corner({ CGPoint(x: r0.maxX - $0 * r, y: r0.maxY - $1 * r) }, reversed: true)             // bottom right
        p.addLine(to: CGPoint(x: r0.minX + r, y: r0.maxY))
        corner({ CGPoint(x: r0.minX + $0 * r, y: r0.maxY - $1 * r) }, reversed: false)            // bottom left
        p.addLine(to: CGPoint(x: r0.minX, y: r0.minY + r))
        corner({ CGPoint(x: r0.minX + $0 * r, y: r0.minY + $1 * r) }, reversed: true)             // top left
        p.closeSubpath()
        return p
    }
}

/// Legend surface opacities of the tone colour per appearance and Increase Contrast.
struct MemoryLegendTint {
    let increased: Bool
    let dark: Bool

    var hover: Double { increased ? (dark ? 0.14 : 0.13) : (dark ? 0.19 : 0.14) }
    var pin: Double { increased ? 0.19 : (dark ? 0.27 : 0.22) }
    var edge: Double { increased ? 0.80 : (dark ? 0.46 : 0.42) }
    var hoverContour: Double { 0.28 }
}
