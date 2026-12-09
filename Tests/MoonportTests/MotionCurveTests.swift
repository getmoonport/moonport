// Tests/MoonportTests/MotionCurveTests.swift
// MEMORY-PAGE-DESIGN S3: the cubic-bezier timing curves.
import Foundation
import Testing
@testable import Moonport

struct MotionCurveTests {
    private let curves: [(String, CubicBezierCurve)] = [
        ("tick", .tick), ("canvasOut", .canvasOut), ("viewport", .viewport),
        ("pressSpring", .pressSpring), ("lift", .lift),
    ]

    @Test func endpointsAreFixed() {
        for (name, c) in curves {
            #expect(c.value(at: 0) == 0, "\(name)")
            #expect(c.value(at: 1) == 1, "\(name)")
            #expect(c.value(at: -0.5) == 0, "\(name) clamps below")
            #expect(c.value(at: 1.5) == 1, "\(name) clamps above")
        }
    }

    @Test func valueMatchesTheParametricCurve() {
        for c in [CubicBezierCurve.tick, .canvasOut, .pressSpring] {
            for step in 0...20 {
                let t = Double(step) * 0.05
                let u = 1 - t
                let x = 3 * u * u * t * c.x1 + 3 * u * t * t * c.x2 + t * t * t
                let y = 3 * u * u * t * c.y1 + 3 * u * t * t * c.y2 + t * t * t
                #expect(abs(c.value(at: x) - y) < 1e-6, "\(c) t \(t)")
            }
        }
    }

    @Test func linearCurveIsTheIdentity() {
        let c = CubicBezierCurve(0, 0, 1, 1)
        for step in 0...10 { #expect(abs(c.value(at: Double(step) / 10) - Double(step) / 10) < 1e-6) }
    }

    @Test func pressSpringOvershoots() {
        let peak = stride(from: 0.0, through: 1.0, by: 0.01).map { CubicBezierCurve.pressSpring.value(at: $0) }.max() ?? 0
        #expect(peak > 1.05)
    }
}
