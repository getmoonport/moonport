// Engine/MotionCurve.swift
// MEMORY-PAGE-DESIGN S3: the cubic-bezier timing curves of the Memory lab (v34 handoff §3), evaluated in pure Foundation
// so the same curve drives Core Animation (`MotionCurveBridge.swift`), SwiftUI and the analytic "presented" values.
import Foundation

struct CubicBezierCurve: Equatable {
    let x1, y1, x2, y2: Double

    init(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double) {
        self.x1 = x1; self.y1 = y1; self.x2 = x2; self.y2 = y2
    }

    static let tick = CubicBezierCurve(0.22, 0.61, 0.36, 1)
    static let canvasOut = CubicBezierCurve(0.2, 0.7, 0.2, 1)
    static let viewport = CubicBezierCurve(0.22, 0.7, 0.22, 1)
    /// Overshoots: the control point y is 1.56, the curve itself peaks near 1.10.
    static let pressSpring = CubicBezierCurve(0.34, 1.56, 0.64, 1)
    static let lift = CubicBezierCurve(0.22, 0.68, 0.25, 1.2)

    private func bezier(_ t: Double, _ p1: Double, _ p2: Double) -> Double {
        let u = 1 - t
        return 3 * u * u * t * p1 + 3 * u * t * t * p2 + t * t * t
    }

    private func slope(_ t: Double, _ p1: Double, _ p2: Double) -> Double {
        let u = 1 - t
        return 3 * u * u * p1 + 6 * u * t * (p2 - p1) + 3 * t * t * (1 - p2)
    }

    /// y at progress x (clamped to 0...1): solves x(t) = x by Newton (8 steps), bisection when the slope is flat or
    /// Newton does not converge.
    func value(at x: Double) -> Double {
        let x = min(max(x, 0), 1)
        if x == 0 || x == 1 { return x }
        var t = x
        var converged = false
        for _ in 0..<8 {
            let err = bezier(t, x1, x2) - x
            if abs(err) < 1e-7 { converged = true; break }
            let d = slope(t, x1, x2)
            if abs(d) < 1e-6 { break }
            t -= err / d
            if t < 0 || t > 1 { break }
        }
        if !converged {
            var lo = 0.0, hi = 1.0
            t = x
            for _ in 0..<40 {
                let v = bezier(t, x1, x2)
                if abs(v - x) < 1e-9 { break }
                if v < x { lo = t } else { hi = t }
                t = (lo + hi) / 2
            }
        }
        return bezier(t, y1, y2)
    }
}
