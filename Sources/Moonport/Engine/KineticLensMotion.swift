// Engine/KineticLensMotion.swift
// MEMORY-PAGE-DESIGN S3: the kinetic segmented selector's lens motion (Memory lab `graphLensFrames`): a damped spring
// with a smoothstep tail so the end is exact, plus the click pulse and the drag/throw geometry. Pure CoreGraphics.
// Rows are row-local: origin at the first segment's leading edge, y 0.
import CoreGraphics
import Foundation

enum KineticLensMotion {
    static let travel = 0.62, pulseDuration = 0.52, zeta = 0.55, omega = 12.0, tailStart = 0.50
    static let activation: CGFloat = 5, throwWindow = 0.08, maxThrow: CGFloat = 80, staleVelocity = 0.1
    static let lift = CGSize(width: 1.16, height: 1.32)

    /// Remaining fraction of the move (1 at the start, 0 at the end; it overshoots below 0 once).
    static func residual(_ elapsed: Double) -> Double {
        if elapsed <= 0 { return 1 }
        if elapsed >= travel { return 0 }
        let wd = omega * (1 - zeta * zeta).squareRoot()
        let span = log(300.0) / (zeta * omega)
        let tau = span * elapsed / travel
        let r = exp(-zeta * omega * tau) * (cos(wd * tau) + (zeta * omega / wd) * sin(wd * tau))
        let p = max(0, (elapsed - tailStart) / (travel - tailStart))
        return r * (1 - p * p * (3 - 2 * p))
    }

    static func box(from: CGRect, to: CGRect, elapsed: Double, pulse: Bool) -> CGRect {
        if elapsed >= travel { return to }
        let r = CGFloat(residual(elapsed))
        let w = max(1, to.width + (from.width - to.width) * r)
        let h = max(1, to.height + (from.height - to.height) * r)
        let e = pulse ? CGFloat(pow(sin(Double.pi * min(1, elapsed / pulseDuration)), 2)) : 0
        let dw = 0.10 * w * e, dh = 0.22 * h * e
        let delta = to.minX - from.minX
        let shift: CGFloat = delta > 0 ? dw : (delta < 0 ? 0 : dw / 2)
        let x = to.minX + (from.minX - to.minX) * r - shift
        let y = to.minY + (from.minY - to.minY) * r - dh / 2
        return CGRect(x: x, y: y, width: w + dw, height: h + dh)
    }

    static func capsulePath(in box: CGRect, inset: CGFloat = 0) -> CGPath {
        let bounds = box.insetBy(dx: inset, dy: inset)
        let radius = max(0, min(bounds.width, bounds.height) / 2)
        return CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    static func liftedBox(_ box: CGRect, compact: Bool) -> CGRect {
        let size = compact ? CGSize(width: 1.06, height: 1.14) : lift
        return box.insetBy(dx: box.width * (1 - size.width) / 2, dy: box.height * (1 - size.height) / 2)
    }

    static func centres(widths: [CGFloat], gap: CGFloat) -> [CGFloat] {
        var x: CGFloat = 0
        return widths.map { w in
            defer { x += w + gap }
            return x + w / 2
        }
    }

    static func restBox(index: Int, widths: [CGFloat], gap: CGFloat, height: CGFloat) -> CGRect {
        guard widths.indices.contains(index) else { return .zero }
        let x = widths[0..<index].reduce(0, +) + gap * CGFloat(index)
        return CGRect(x: x, y: 0, width: widths[index], height: height)
    }

    /// The lens while dragged: its centre sits at `fraction` between the first and last segment centres, its width is
    /// interpolated between the two segments whose centres bracket it.
    static func dragBox(fraction: CGFloat, widths: [CGFloat], gap: CGFloat, height: CGFloat) -> CGRect {
        let cs = centres(widths: widths, gap: gap)
        guard let first = cs.first, let last = cs.last, widths.count > 1 else {
            return restBox(index: 0, widths: widths, gap: gap, height: height)
        }
        let f = min(max(fraction, 0), 1)
        let centre = first + f * (last - first)
        var i = 0
        while i < cs.count - 2, centre > cs[i + 1] { i += 1 }
        let span = cs[i + 1] - cs[i]
        let t = span > 0 ? min(max((centre - cs[i]) / span, 0), 1) : 0
        let w = widths[i] + (widths[i + 1] - widths[i]) * t
        return CGRect(x: centre - w / 2, y: 0, width: w, height: height)
    }

    /// Segment nearest to the centre projected `velocity · 0.08 s` ahead, the throw clamped to ±80.
    static func releaseIndex(centre: CGFloat, velocity: CGFloat, centres: [CGFloat]) -> Int {
        let projected = centre + min(max(velocity * CGFloat(throwWindow), -maxThrow), maxThrow)
        var best = 0
        for i in centres.indices where abs(centres[i] - projected) < abs(centres[best] - projected) { best = i }
        return best
    }

    enum Key { case left, right, home, end }

    /// Target of a click: nil when `index` is the committed segment (a reselect). Pure, takes the control's own
    /// committed index, never a binding getter that may be stale right after a write (B1.1).
    static func clickTarget(index: Int, committed: Int) -> Int? { index == committed ? nil : index }

    /// Target of a key press among the `enabled` indices, from the committed index; nil when nothing is there to move to.
    static func keyTarget(_ key: Key, committed: Int, enabled: [Int]) -> Int? {
        switch key {
        case .left: enabled.last { $0 < committed }
        case .right: enabled.first { $0 > committed }
        case .home: enabled.first
        case .end: enabled.last
        }
    }

    /// Target of a drag release: the enabled segment nearest to the projected centre; nil when none is enabled.
    static func releaseTarget(centre: CGFloat, velocity: CGFloat, centres: [CGFloat], enabled: [Int]) -> Int? {
        guard !enabled.isEmpty else { return nil }
        return enabled[releaseIndex(centre: centre, velocity: velocity, centres: enabled.map { centres[$0] })]
    }
}

/// Storage's directional acquisition. A failed vertical sequence stays with the scroll view.
struct StorageLensDrag {
    enum Axis { case pending, horizontal, vertical }
    private(set) var axis = Axis.pending
    private(set) var velocity: CGFloat = 0
    private var lastX: CGFloat = 0
    private var lastTime: TimeInterval

    init(time: TimeInterval) { lastTime = time }

    mutating func update(dx: CGFloat, dy: CGFloat, time: TimeInterval) {
        let threshold = KineticLensMotion.activation
        if axis == .pending {
            if abs(dy) >= threshold && abs(dy) >= abs(dx) { axis = .vertical }
            else if abs(dx) >= threshold { axis = .horizontal }
        }
        guard axis != .vertical, time > lastTime, dx != lastX else { return }
        let dt = time - lastTime
        velocity = ((dt > KineticLensMotion.staleVelocity ? 0 : velocity) + (dx - lastX) / dt) / 2
        lastTime = time
        lastX = dx
    }

    func release(at time: TimeInterval) -> CGFloat {
        axis == .horizontal && time - lastTime <= KineticLensMotion.staleVelocity ? velocity : 0
    }

    static func target(centre: CGFloat, velocity: CGFloat, centres: [CGFloat]) -> Int {
        guard centres.count == 2 else { return 0 }
        let projected = centre + min(KineticLensMotion.maxThrow, max(-KineticLensMotion.maxThrow,
            velocity * KineticLensMotion.throwWindow))
        return projected >= (centres[0] + centres[1]) / 2 ? 1 : 0
    }
}
