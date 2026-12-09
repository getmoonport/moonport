// Views/MotionCurveBridge.swift
// MEMORY-PAGE-DESIGN S3: the engine's `CubicBezierCurve` as a Core Animation timing function and a SwiftUI animation.
import QuartzCore
import SwiftUI

extension CubicBezierCurve {
    var timingFunction: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: Float(x1), Float(y1), Float(x2), Float(y2))
    }

    func animation(_ duration: Double) -> Animation {
        .timingCurve(x1, y1, x2, y2, duration: duration)
    }
}
