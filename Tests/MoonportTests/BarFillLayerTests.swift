// Tests/MoonportTests/BarFillLayerTests.swift
// FIX-LEFTOVERS (GPU-RENDER-AUDIT m1): a segment bar makes ONE snap/glide decision per update, so neighbouring
// segments never take different paths. Reads the layers' animation dictionaries; no window, no run-loop spin.
import AppKit
import SwiftUI
import Testing
@testable import Moonport

extension SerialTests {
    /// In `SerialTests` because it touches `NSApplication.shared` (process-wide), as `SocLiveSamplerTests` does.
    @MainActor struct BarFillLayerTests {
        /// The SoC CPU split bar's layout. 206 pt wide, gap 2: 202 pt for three segments.
        private static let layout = BarFillLayout.segments(gap: 2, minWidth: 0, cornerRadius: 4)

        private func spans(_ f: [CGFloat]) -> [BarSpan] {
            zip(["a", "b", "c"], f).map { BarSpan(key: $0, fraction: $1, color: .blue) }
        }

        /// a 101, b 50.5 at x 103, c 50.5 at x 155.5. The first apply is never animated.
        private func makeView(storage: Bool = false) -> BarFillLayerView {
            _ = NSApplication.shared
            let v = BarFillLayerView(frame: NSRect(x: 0, y: 0, width: 206, height: 8))
            v.storageStyle = storage
            v.apply(spans: spans([0.5, 0.25, 0.25]), layout: Self.layout, animated: true)
            return v
        }

        /// Per segment layer, in span order: does it carry a bounds AND a position glide?
        private func gliding(_ v: BarFillLayerView) -> [Bool] {
            (v.layer?.sublayers ?? []).map { $0.animation(forKey: "bounds") != nil && $0.animation(forKey: "position") != nil }
        }

        @Test func firstApplyNeverGlides() {
            #expect(gliding(makeView()) == [false, false, false])
        }

        /// a shrinks 1.2 pt, b moves 1.2 pt, c moves and grows 0.6 pt: decided per segment, c alone snapped and its gap
        /// to b changed during the glide; one decision makes all three glide.
        @Test func mixedMoveGlidesEverySegment() {
            let v = makeView()
            v.apply(spans: spans([0.494, 0.253, 0.253]), layout: Self.layout, animated: true)
            #expect(gliding(v) == [true, true, true])
        }

        @Test func storageGlidesOnlyChangedPropertiesWithOneBarDecision() throws {
            let v = makeView(storage: true)
            let sublayers = try #require(v.layer?.sublayers)
            let changed = spans([0.494, 0.253, 0.253])
            v.apply(spans: changed, layout: Self.layout, animated: true)

            #expect(sublayers[0].animationKeys() == ["bounds"])
            for layer in sublayers.dropFirst() {
                #expect(Set(layer.animationKeys() ?? []) == ["bounds", "position"])
                #expect(layer.animation(forKey: "position")?.duration == 0.45)
            }
            let first = try #require(sublayers[0].animation(forKey: "bounds") as? CABasicAnimation)
            #expect(first.duration == 0.45)

            // The same target and a layout pass keep a legitimate flight.
            v.apply(spans: changed, layout: Self.layout, animated: true)
            v.layout()
            let retained = try #require(sublayers[0].animation(forKey: "bounds") as? CABasicAnimation)
            #expect(retained.fromValue as? NSValue == first.fromValue as? NSValue)
            #expect(retained.toValue as? NSValue == first.toValue as? NSValue)

            let shown = (sublayers[0].presentation() ?? sublayers[0]).bounds
            v.apply(spans: spans([0.45, 0.28, 0.27]), layout: Self.layout, animated: true)
            let retargeted = try #require(sublayers[0].animation(forKey: "bounds") as? CABasicAnimation)
            #expect((retargeted.fromValue as? NSValue)?.rectValue == shown)
            #expect((retargeted.toValue as? NSValue)?.rectValue == sublayers[0].bounds)
            v.viewDidChangeBackingProperties()
            #expect(sublayers.allSatisfy { $0.animationKeys()?.isEmpty ?? true })
        }

        @Test func storageGlidesAGenuineRadiusChange() throws {
            _ = NSApplication.shared
            let v = BarFillLayerView(frame: CGRect(x: 0, y: 0, width: 100, height: 8))
            v.storageStyle = true
            func apply(_ fraction: CGFloat) {
                v.apply(spans: [BarSpan(key: "rail", fraction: fraction, color: .blue)],
                        layout: .single(minWidth: 0, cornerRadius: nil), animated: true)
            }
            apply(0.02)
            let layer = try #require(v.layer?.sublayers?.first)
            #expect(layer.cornerRadius == 1)
            apply(0.5)
            #expect(Set(layer.animationKeys() ?? []) == ["bounds", "cornerRadius"])
            #expect(layer.cornerRadius == 4)
            #expect(layer.animation(forKey: "cornerRadius")?.duration == 0.45)
            apply(0.6)
            #expect(Set(layer.animationKeys() ?? []) == ["bounds", "cornerRadius"])
        }

        @Test func storageResolvesColorIncludingAlphaAndEffectiveAppearance() throws {
            _ = NSApplication.shared
            let v = BarFillLayerView(frame: CGRect(x: 0, y: 0, width: 100, height: 8))
            v.storageStyle = true
            v.appearance = NSAppearance(named: .aqua)
            let layout = BarFillLayout.single(minWidth: 0, cornerRadius: nil)
            func color() -> Color { Color(light: .blue, dark: .red) }
            let initial = color()
            let same = color()
            #expect(initial != same, "the two provider inputs resolve to the same color")
            func apply(_ color: Color, share: CGFloat = 0.5, alpha: Double = 1) {
                v.apply(spans: [BarSpan(key: "rail", fraction: share, alpha: alpha, color: color)],
                        layout: layout, animated: true)
            }
            apply(initial)
            let rail = try #require(v.layer?.sublayers?.first)
            let blue = try #require(rail.backgroundColor)
            apply(same)
            #expect(rail.animationKeys()?.isEmpty ?? true)
            #expect(rail.backgroundColor == blue)
            apply(color(), share: 0.7)
            #expect(rail.animationKeys() == ["bounds"])
            apply(color(), share: 0.7, alpha: 0.5)
            let fade = try #require(rail.animation(forKey: "backgroundColor") as? CABasicAnimation)
            #expect(fade.duration == 0.12)
            #expect(rail.bounds.width == 70 && rail.backgroundColor?.alpha == 0.5)
            apply(color(), share: 0.7, alpha: 0.5)
            let retained = try #require(rail.animation(forKey: "backgroundColor") as? CABasicAnimation)
            #expect((retained.fromValue as? NSObject) == (fade.fromValue as? NSObject))

            let before = rail.backgroundColor
            v.appearance = NSAppearance(named: .darkAqua)
            v.viewDidChangeEffectiveAppearance()
            #expect(rail.backgroundColor != before && rail.backgroundColor?.alpha == 0.5)
            #expect(rail.animationKeys()?.isEmpty ?? true)
        }

        @Test(arguments: [CGSize.zero, CGSize(width: 0, height: 8), CGSize(width: 100, height: 0)])
        func storageSnapsUntilNativeBoundsArePositive(_ size: CGSize) throws {
            _ = NSApplication.shared
            let view = BarFillLayerView(frame: CGRect(origin: .zero, size: size))
            view.storageStyle = true
            let layout = BarFillLayout.single(minWidth: 0, cornerRadius: nil)
            func apply(_ color: Color, fraction: CGFloat, dim: Double, animated: Bool) {
                view.apply(spans: [BarSpan(key: "rail", fraction: fraction, color: color, dim: dim)],
                           layout: layout, animated: animated)
            }
            apply(.blue, fraction: 0.4, dim: 1, animated: false)
            let layer = try #require(view.layer?.sublayers?.first)
            let blue = layer.backgroundColor
            #expect(layer.animationKeys()?.isEmpty ?? true)

            apply(.red, fraction: 0.7, dim: 0.6, animated: true)
            let red = layer.backgroundColor
            #expect(red != blue && layer.opacity == 0.6)
            #expect(layer.animationKeys()?.isEmpty ?? true, "Either zero native dimension prevents submissions")

            view.setFrameSize(CGSize(width: 100, height: 8))
            view.layout()
            #expect(layer.bounds.size == CGSize(width: 70, height: 8) && layer.cornerRadius == 4)
            #expect(layer.backgroundColor == red && layer.opacity == 0.6)
            #expect(layer.animationKeys()?.isEmpty ?? true, "The first positive layout snaps to the latest values")

            apply(.blue, fraction: 0.6, dim: 1, animated: true)
            #expect(layer.bounds.width == 60 && layer.backgroundColor == blue && layer.opacity == 1)
            #expect(Set(layer.animationKeys() ?? []) == ["bounds", "backgroundColor", "opacity"])
            #expect(layer.animation(forKey: "bounds")?.duration == 0.45)
            #expect(layer.animation(forKey: "backgroundColor")?.duration == 0.12)
            #expect(layer.animation(forKey: "opacity")?.duration == 0.12)
        }

        @Test func otherClientsKeepTheirColorCadence() throws {
            let v = makeView()
            let first = try #require(v.layer?.sublayers?.first)
            var next = spans([0.5, 0.25, 0.25])
            next[0].color = .red
            next[0].dim = 0.45
            v.apply(spans: next, layout: Self.layout, animated: true)
            #expect(first.animation(forKey: "backgroundColor")?.duration == 0.45)
            #expect(first.animation(forKey: "opacity")?.duration == 0.12)
            #expect(first.animation(forKey: "bounds") == nil)
        }

        /// Every segment moves 0.6 pt: the whole bar snaps (GPU-RENDER-AUDIT C6).
        @Test func subPointMoveSnapsEverySegment() {
            let v = makeView()
            v.apply(spans: spans([0.497, 0.25, 0.253]), layout: Self.layout, animated: true)
            #expect(gliding(v) == [false, false, false])
        }

        /// Reduce Motion (`animated: false`): nothing glides, even for a large move.
        @Test func unanimatedApplyNeverGlides() {
            let v = makeView()
            v.apply(spans: spans([0.3, 0.4, 0.3]), layout: Self.layout, animated: false)
            #expect(gliding(v) == [false, false, false])
        }
    }
}
