// FocusRingLayerTests.swift
// ENTRANCE-GPU-COST A3: the deep-link focus ring layer view.

import AppKit
import QuartzCore
import Testing
@testable import Moonport

@MainActor struct FocusRingLayerTests {
    @Test func restsVisibleAndInert() throws {
        let v = DS3FocusRingView(cornerRadius: 30)
        #expect(v.ring.opacity == 1)
        #expect(!v.isFading)
        #expect(v.hitTest(.zero) == nil)
        #expect(v.layerContentsRedrawPolicy == .never)
        #expect(v.ring.actions?["opacity"] is NSNull)
        let host = try #require(v.layer)
        #expect(v.ring.superlayer === host)
    }

    @Test func pathIsTheStrokeBorderOutline() {
        let p = DS3FocusRingView.ringPath(CGSize(width: 200, height: 100), 30)
        let b = p.boundingBoxOfPath
        #expect(abs(b.origin.x) < 0.01 && abs(b.origin.y) < 0.01)
        #expect(abs(b.width - 200) < 0.01 && abs(b.height - 100) < 0.01)
        #expect(p.contains(CGPoint(x: 100, y: 1.5)))
        #expect(!p.contains(CGPoint(x: 100, y: 50)))
    }

    @Test func fadeIsOneEaseOutCAAnimation() throws {
        let v = DS3FocusRingView(cornerRadius: 30)
        v.fadeOut()
        #expect(v.ring.opacity == 0)
        #expect(v.isFading)
        #expect(v.ring.animationKeys() == ["fade"])
        let a = try #require(v.ring.animation(forKey: "fade") as? CABasicAnimation)
        #expect(a.keyPath == "opacity")
        #expect(a.duration == 0.9)
        #expect((a.toValue as? Float) == 0)
        #expect((a.fromValue as? Float) == 1)
        let f = try #require(a.timingFunction)
        var c1 = [Float](repeating: 0, count: 2)
        var c2 = [Float](repeating: 0, count: 2)
        f.getControlPoint(at: 1, values: &c1)
        f.getControlPoint(at: 2, values: &c2)
        #expect(abs(c1[0]) < 0.001 && abs(c1[1]) < 0.001)
        #expect(abs(c2[0] - 0.58) < 0.001 && abs(c2[1] - 1) < 0.001)
    }

    @Test func fadeOutIsIdempotent() {
        let v = DS3FocusRingView(cornerRadius: 30)
        v.fadeOut()
        v.ring.removeAnimation(forKey: "fade")
        v.fadeOut()
        #expect(v.ring.animation(forKey: "fade") == nil)
    }
}
