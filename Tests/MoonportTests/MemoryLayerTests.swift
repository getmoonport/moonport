// Tests/MoonportTests/MemoryLayerTests.swift
// MEMORY-PAGE-DESIGN S2/S3: the CoreAnimation hosts of the Memory overview marks. Read from the layers' properties and
// animation keys; no window, no run-loop spin (a presentation layer does not exist here, so a glide starts from the
// model values).
import AppKit
import SwiftUI
import Testing
@testable import Moonport

extension SerialTests {
    /// In `SerialTests` because it touches `NSApplication.shared` (process-wide), as `BarFillLayerTests` does.
    @MainActor struct MemoryLayerTests {
        private func fractions(_ c: VisualFixture.MemoryCanvas.Composition) -> [Double] {
            MemoryReadings.make(mem: VisualFixture.MemoryCanvas.composition(c), swap: nil).parts.map { $0.reading.fraction ?? 0 }
        }

        /// A second composition, 3 points of share moved from Active to Free (well over 1 pt of arc).
        private func shifted() -> [Double] {
            var f = fractions(.normal)
            f[0] -= 0.03; f[5] += 0.03
            return f
        }

        private func colours(_ pal: MemoryPalette) -> [Color] { MemorySegmentKey.allCases.map { pal.category($0) } }

        private func configure(_ v: MemoryRingLayerView, _ f: [Double], active: MemorySegmentKey? = nil,
                               dim: Bool = false, animated: Bool = true) {
            let pal = MemoryPalette(increased: false)
            v.configure(fractions: f, colours: colours(pal), leaderColour: pal.inkSoft, showLeaders: false,
                        active: active, dim: dim, markerColour: pal.category(.active), animated: animated)
        }

        private func ring(_ f: [Double], size: CGFloat = 248, animated: Bool = true) -> MemoryRingLayerView {
            _ = NSApplication.shared
            let v = MemoryRingLayerView(frame: NSRect(x: 0, y: 0, width: size, height: size))
            configure(v, f, animated: animated)
            v.layoutSubtreeIfNeeded()
            return v
        }

        private func configure(_ v: MemorySpectrumLayerView, _ f: [Double], active: MemorySegmentKey? = nil,
                               animated: Bool = true) {
            v.configure(fractions: f, ceiling: MemorySpectrumGeometry.ceiling(f),
                        colours: colours(MemoryPalette(increased: false)), solid: false, guideColour: .gray,
                        active: active, markerColour: .blue, animated: animated)
        }

        private func spectrum(_ f: [Double], animated: Bool = true) -> MemorySpectrumLayerView {
            _ = NSApplication.shared
            let v = MemorySpectrumLayerView(frame: NSRect(x: 0, y: 0, width: 776, height: 168))
            configure(v, f, animated: animated)
            v.layoutSubtreeIfNeeded()
            return v
        }

        private func rail(_ f: Double?, solid: Bool = false, animated: Bool = true) -> MemoryRailView {
            _ = NSApplication.shared
            let v = MemoryRailView(frame: NSRect(x: 0, y: 0, width: 200, height: 14))
            v.configure(fraction: f, tone: .blue, track: .gray, solid: solid, outline: nil, animated: animated)
            v.layoutSubtreeIfNeeded()
            return v
        }

        private func animationKeys(_ host: NSView) -> [String] {
            var keys: [String] = []
            var stack: [CALayer] = [host.layer].compactMap { $0 }
            while let l = stack.popLast() {
                keys += l.animationKeys() ?? []
                stack.append(contentsOf: l.sublayers ?? [])
            }
            return keys
        }

        private func pathAnimation(_ s: CAShapeLayer) -> CAKeyframeAnimation? { s.animation(forKey: "path") as? CAKeyframeAnimation }

        // MARK: Static look (S2)

        @Test func ringDrawsSixWedgesAndSkipsZero() {
            let normal = ring(fractions(.normal))
            #expect(normal.wedgeLayers.count == 6)
            #expect(normal.wedgeLayers.allSatisfy { !$0.isHidden && $0.path != nil })
            let edge = ring(fractions(.zeroAndHalf))
            #expect(edge.wedgeLayers[4].isHidden && edge.wedgeLayers[4].path == nil)
            #expect(edge.wedgeLayers.enumerated().allSatisfy { $0.offset == 4 || !$0.element.isHidden })
        }

        @Test func ringScalesByOneContainerTransform() {
            let v = MemoryRingLayerView(frame: NSRect(x: 0, y: 0, width: 124, height: 124))
            configure(v, fractions(.normal))
            v.layoutSubtreeIfNeeded()
            #expect(abs(v.container.affineTransform().a - 0.5) < 1e-9)
        }

        @Test func ringColoursFollowAppearance() throws {
            let pal = MemoryPalette(increased: false)
            for name in [NSAppearance.Name.aqua, .darkAqua] {
                let v = MemoryRingLayerView(frame: NSRect(x: 0, y: 0, width: 248, height: 248))
                v.appearance = NSAppearance(named: name)
                configure(v, fractions(.normal))
                let appearance = try #require(NSAppearance(named: name))
                for (i, k) in MemorySegmentKey.allCases.enumerated() {
                    #expect(v.wedgeLayers[i].fillColor == ds3Resolve(pal.category(k), in: appearance), "\(name) \(k)")
                }
            }
        }

        @Test func spectrumBarsMatchGeometry() {
            let f = fractions(.zeroAndHalf)
            let v = spectrum(f)
            let geo = MemorySpectrumGeometry(width: 776, fractions: f, ceiling: 1)
            let dy = 24 - geo.top
            #expect(v.bars.filter { !$0.isHidden }.count == f.filter { $0 > 0 }.count)
            for (i, bar) in v.bars.enumerated() {
                if let r = geo.bars[i] {
                    let frame = bar.frame
                    #expect(!bar.isHidden)
                    #expect(abs(frame.minX - r.minX) < 1e-9 && abs(frame.width - r.width) < 1e-9)
                    #expect(abs(frame.minY - (r.minY + dy)) < 1e-9 && abs(frame.height - r.height) < 1e-9)
                } else {
                    #expect(bar.isHidden)
                }
            }
            #expect(v.guideLayers.map { $0.frame.minY } == [24, 96, 168])
        }

        @Test func railFillFollowsFraction() {
            #expect(rail(nil).fillLayer.isHidden)
            #expect(rail(0).fillLayer.isHidden)
            let half = rail(0.5)
            #expect(!half.fillLayer.isHidden && abs(half.fillLayer.frame.width - 100) < 1e-9)
            #expect(rail(2).fillLayer.frame.width == 200)
            let solid = rail(0.5, solid: true)
            let colors = solid.fillLayer.colors as? [CGColor]
            #expect(colors?.count == 2 && colors?[0] == colors?[1])
            let soft = rail(0.5).fillLayer.colors as? [CGColor]
            #expect(soft?[0] != soft?[1])
        }

        // MARK: Glides (S3)

        @Test func firstApplyNeverGlides() {
            for host in [ring(fractions(.normal)), spectrum(fractions(.normal)), rail(0.5)] as [NSView] {
                #expect(animationKeys(host).isEmpty, "\(type(of: host))")
            }
        }

        @Test func ringTickGlides() throws {
            let v = ring(fractions(.normal))
            configure(v, shifted())
            for s in v.wedgeLayers {
                let a = try #require(pathAnimation(s))
                #expect(a.values?.count == 31 && a.duration == 0.45)
                #expect(s.path == (a.values?.last as! CGPath))
                #expect(a.calculationMode == .linear)
                #expect(!s.isHidden)
            }
        }

        @Test func ringSubPointSnaps() {
            let v = ring(fractions(.normal))
            var f = fractions(.normal)
            f[0] -= 0.0005; f[4] += 0.0005
            configure(v, f)
            #expect(v.wedgeLayers.allSatisfy { pathAnimation($0) == nil && $0.path != nil })
        }

        @Test func ringZeroPartCollapsesInsteadOfJumping() throws {
            let v = ring(fractions(.normal))
            configure(v, fractions(.zeroAndHalf))
            let speculative = v.wedgeLayers[4]   // .zeroAndHalf has 0 speculative; normal has 0.3 GiB
            let a = try #require(pathAnimation(speculative))
            #expect(a.values?.count == 31)
            #expect(!speculative.isHidden)   // collapsed path stays until the next snap
        }

        /// B1.2: a retarget mid-glide starts from the presented slot angles and glides on.
        @Test func ringRetargetStartsFromPresentedSlots() throws {
            var clock = 100.0
            _ = NSApplication.shared
            let v = MemoryRingLayerView(frame: NSRect(x: 0, y: 0, width: 248, height: 248))
            v.now = { clock }
            configure(v, fractions(.normal))
            let start = MemoryRingGeometry.slots(fractions: fractions(.normal))
            #expect(v.presentedSlots() == start)
            configure(v, shifted())
            let target = MemoryRingGeometry.slots(fractions: shifted())
            #expect(v.presentedSlots() == start)   // elapsed 0
            clock += 0.2
            let mid = v.presentedSlots()
            #expect(mid != start && mid != target)
            #expect(abs(mid.reduce(0, +) - 2 * Double.pi) < 1e-9)
            // Retarget: the new glide's first keyframe is the presented slot vector (path of wedge 0 = mid-state wedge).
            var next = shifted()
            next[1] += 0.02; next[0] -= 0.02
            configure(v, next)
            let first = try #require(pathAnimation(v.wedgeLayers[0])?.values?.first)
            let expected = try #require(MemoryRingGeometry.wedges(slots: mid)[0])
            #expect(first as! CGPath == MemoryRingGeometry.path(expected))
            #expect(v.presentedSlots() == mid)   // same clock: the new glide starts from where it was
        }

        /// C1 item 25: a data change that snaps (under one point) leaves no hot-wedge or needle animation behind.
        @Test func ringSnappedTickLeavesNoHotOrNeedleGlide() {
            let v = ring(fractions(.normal))
            configure(v, fractions(.normal), active: .active)
            v.removeAllGlides()
            var tiny = fractions(.normal)
            tiny[0] += 0.0004; tiny[5] -= 0.0004   // far under one display point
            configure(v, tiny, active: .active)
            #expect(pathAnimation(v.wedgeLayers[0]) == nil)
            #expect(animationKeys(v).isEmpty, "\(animationKeys(v))")
        }

        @Test func ringZeroToTinyGlidesFromZeroAngle() throws {
            let v = ring(fractions(.zeroAndHalf))
            configure(v, fractions(.normal))   // speculative 0 -> 0.3 GiB
            let a = try #require(pathAnimation(v.wedgeLayers[4]))
            let first = try #require(a.values?.first)
            #expect(first as! CGPath == MemoryRingGeometry.collapsedPath(angle: MemoryRingGeometry.boundaries(
                fractions: fractions(.zeroAndHalf))[4]))
        }

        @Test func ringResizeKeepsGlide() throws {
            let v = ring(fractions(.normal))
            configure(v, shifted())
            let before = try #require(pathAnimation(v.wedgeLayers[0]))
            v.frame = NSRect(x: 0, y: 0, width: 124, height: 124)
            v.layoutSubtreeIfNeeded()
            let after = try #require(pathAnimation(v.wedgeLayers[0]))
            #expect(after.beginTime == before.beginTime && after.values?.count == before.values?.count)
        }

        /// A tick mid-glide retargets from the height on screen (the first glide's analytic value at that time), not from
        /// the first glide's target and not from the height before it.
        @Test func spectrumGlideFromPresented() throws {
            var clock = 100.0
            _ = NSApplication.shared
            let v = MemorySpectrumLayerView(frame: NSRect(x: 0, y: 0, width: 776, height: 168))
            v.now = { clock }
            configure(v, fractions(.normal))
            v.layoutSubtreeIfNeeded()
            let h0 = v.bars[0].bounds.height
            let tick1 = shifted()
            configure(v, tick1)
            let first = try #require(v.bars[0].animation(forKey: "bounds.size.height") as? CABasicAnimation)
            let h1 = v.bars[0].bounds.height
            #expect(abs((first.fromValue as! CGFloat) - h0) < 1e-9)
            #expect(abs((first.toValue as! CGFloat) - h1) < 1e-9)
            #expect(first.duration == 0.45)
            #expect(abs(v.presentedHeights()[0] - h0) < 1e-9)   // elapsed 0

            clock += 0.2
            let u = CubicBezierCurve.tick.value(at: 0.2 / 0.45)
            let presented = h0 + (h1 - h0) * CGFloat(u)
            #expect(abs(v.presentedHeights()[0] - presented) < 1e-9)
            #expect(abs(presented - h0) > 1 && abs(presented - h1) > 1)

            var tick2 = tick1
            tick2[0] -= 0.03; tick2[5] += 0.03
            configure(v, tick2)
            let second = try #require(v.bars[0].animation(forKey: "bounds.size.height") as? CABasicAnimation)
            #expect(abs((second.fromValue as! CGFloat) - presented) < 1e-9)
            #expect(abs((second.fromValue as! CGFloat) - h1) > 1)
        }

        /// C1 item 13: a resize replaces a running marker glide instead of leaving one that ends at the old x.
        @Test func spectrumResizeReplacesMarkerGlide() {
            let v = spectrum(fractions(.normal))
            configure(v, fractions(.normal), active: .active)
            configure(v, fractions(.normal), active: .wired)   // marker glides to the next lane
            #expect(v.focusLayer.animation(forKey: "position.x") != nil)
            v.frame = NSRect(x: 0, y: 0, width: 600, height: 168)
            v.layoutSubtreeIfNeeded()
            #expect(v.focusLayer.animation(forKey: "position.x") == nil)
        }

        /// C1 item 14: hover and pin updates keep the six mask paths; a width change rebuilds them.
        @Test func spectrumMaskPathsRebuildOnlyOnWidthChange() {
            let v = spectrum(fractions(.normal))
            let before = v.masks.map { $0.path }
            configure(v, fractions(.normal), active: .wired)
            #expect(zip(before, v.masks).allSatisfy { $0.0 === $0.1.path })   // the same CGPath objects, not equal rebuilt ones
            v.frame = NSRect(x: 0, y: 0, width: 600, height: 168)
            v.layoutSubtreeIfNeeded()
            #expect(zip(before, v.masks).allSatisfy { $0.0 !== $0.1.path })
        }

        @Test func spectrumResizeKeepsHeightGlide() {
            let v = spectrum(fractions(.normal))
            configure(v, shifted())
            #expect(v.bars[0].animation(forKey: "bounds.size.height") != nil)
            v.frame = NSRect(x: 0, y: 0, width: 600, height: 168)
            v.layoutSubtreeIfNeeded()
            #expect(v.bars[0].animation(forKey: "bounds.size.height") != nil)
        }

        @Test func spectrumZeroBarGlidesFromAndToNothing() throws {
            var clock = 100.0
            let v = spectrum(fractions(.zeroAndHalf))
            v.now = { clock }
            #expect(v.bars[4].isHidden)
            configure(v, fractions(.normal))
            let up = try #require(v.bars[4].animation(forKey: "bounds.size.height") as? CABasicAnimation)
            #expect(!v.bars[4].isHidden && (up.fromValue as! CGFloat) == 0)
            clock += 0.2   // mid-glide: the bar is on its way up, so going back to zero is a real glide
            configure(v, fractions(.zeroAndHalf))
            let down = try #require(v.bars[4].animation(forKey: "bounds.size.height") as? CABasicAnimation)
            #expect(!v.bars[4].isHidden && (down.toValue as! CGFloat) == 0)
        }

        @Test func railGlidesAndRemapsOnResize() throws {
            let v = rail(0.2)
            v.configure(fraction: 0.6, tone: .blue, track: .gray, solid: false, outline: nil, animated: true)
            let a = try #require(v.fillLayer.animation(forKey: "bounds.size.width") as? CABasicAnimation)
            #expect(abs((a.fromValue as! CGFloat) - 40) < 1e-9 && abs((a.toValue as! CGFloat) - 120) < 1e-9)
            v.frame = NSRect(x: 0, y: 0, width: 100, height: 14)
            v.layoutSubtreeIfNeeded()
            let b = try #require(v.fillLayer.animation(forKey: "bounds.size.width") as? CABasicAnimation)
            #expect(abs((b.fromValue as! CGFloat) - 20) < 1e-9 && abs((b.toValue as! CGFloat) - 60) < 1e-9)
            #expect(b.beginTime == a.beginTime)
            #expect(abs(v.fillLayer.bounds.width - 60) < 1e-9)
        }

        /// C3 item 9: a second update before Core Animation supplies a presentation layer starts from the width the first
        /// glide has reached by its stored start time, not from that glide's destination.
        @Test func railSecondUpdateStartsFromTheAnalyticPresentedWidth() throws {
            let v = rail(0.2)
            var clock: CFTimeInterval = 100
            v.now = { clock }
            v.configure(fraction: 0.6, tone: .blue, track: .gray, solid: false, outline: nil, animated: true)
            clock += 0.2
            v.configure(fraction: 0.3, tone: .blue, track: .gray, solid: false, outline: nil, animated: true)
            let b = try #require(v.fillLayer.animation(forKey: "bounds.size.width") as? CABasicAnimation)
            let expected = MemoryRailView.presentedNorm(from: 0.2, to: 0.6, elapsed: 0.2) * 200
            let from = b.fromValue as! CGFloat
            #expect(abs(from - expected) < 1e-9)
            #expect(from > 40 && from < 120, "from \(from)")
            #expect(abs((b.toValue as! CGFloat) - 60) < 1e-9)
        }

        /// C3 item 20: the outline sits above the fill, so an opaque fill never covers it.
        @Test func railOutlineIsDrawnAboveTheFill() throws {
            _ = NSApplication.shared
            let v = MemoryRailView(frame: NSRect(x: 0, y: 0, width: 200, height: 14))
            v.configure(fraction: 1, tone: .blue, track: .gray, solid: true, outline: .black, animated: false)
            v.layoutSubtreeIfNeeded()
            let layers = try #require(v.layer?.sublayers)
            let fill = try #require(layers.firstIndex(of: v.fillLayer))
            let outline = try #require(layers.firstIndex(of: v.outlineLayer))
            #expect(outline > fill)
            #expect(v.outlineLayer.borderWidth == 1 && v.outlineLayer.borderColor != nil)
            #expect(v.trackLayer.borderWidth == 0)
            v.configure(fraction: 1, tone: .blue, track: .gray, solid: true, outline: nil, animated: false)
            #expect(v.outlineLayer.borderWidth == 0)
        }

        @Test func railNilSnaps() {
            let v = rail(0.5)
            v.configure(fraction: nil, tone: .blue, track: .gray, solid: false, outline: nil, animated: true)
            #expect(v.fillLayer.isHidden && v.fillLayer.animationKeys() == nil)
        }

        @Test func railZeroGlidesToZeroAndStaysVisible() throws {
            let v = rail(0.5)
            v.configure(fraction: 0, tone: .blue, track: .gray, solid: false, outline: nil, animated: true)
            #expect(v.fillLayer.animation(forKey: "bounds.size.width") != nil && !v.fillLayer.isHidden)
        }

        @Test func reduceMotionSnaps() {
            let r = ring(fractions(.normal))
            configure(r, shifted())
            #expect(!animationKeys(r).isEmpty)
            configure(r, fractions(.normal), animated: false)
            #expect(animationKeys(r).isEmpty)
            let s = spectrum(fractions(.normal))
            configure(s, shifted())
            #expect(!animationKeys(s).isEmpty)
            configure(s, fractions(.normal), animated: false)
            #expect(animationKeys(s).isEmpty)
            let l = rail(0.2)
            l.configure(fraction: 0.6, tone: .blue, track: .gray, solid: false, outline: nil, animated: true)
            #expect(!animationKeys(l).isEmpty)
            l.configure(fraction: 0.1, tone: .blue, track: .gray, solid: false, outline: nil, animated: false)
            #expect(animationKeys(l).isEmpty)
        }

        // MARK: Hot wedge and needle

        @Test func hotWedgeShiftsAlongItsBisector() throws {
            let v = ring(fractions(.normal))
            configure(v, fractions(.normal), active: .wired, dim: true)
            let wedges = MemoryRingGeometry.wedges(fractions: fractions(.normal))
            let w = try #require(wedges[1])
            let bis = w.start + w.span / 2
            let t = v.wedgeLayers[1].transform
            #expect(abs(t.m41 - 2.2 * sin(bis)) < 1e-9 && abs(t.m42 + 2.2 * cos(bis)) < 1e-9)
            #expect(v.wedgeLayers[1].animation(forKey: "transform") != nil)
            #expect(CATransform3DIsIdentity(v.wedgeLayers[0].transform))
            #expect(v.wedgeLayers[0].opacity == 0.68 && v.wedgeLayers[1].opacity == 1)
        }

        @Test func needleShortestPath() throws {
            let v = ring(fractions(.normal))
            configure(v, fractions(.normal), active: .active)
            let deg = Double.pi / 180
            v.setScrub(350 * deg)
            v.setScrub(10 * deg)
            let a = try #require(v.needleHolder.animation(forKey: "transform.rotation.z") as? CABasicAnimation)
            let delta = (a.toValue as! Double) - (a.fromValue as! Double)
            #expect(abs(delta - 20 * deg) < 1e-9)
            #expect(a.duration == 0.19)
        }

        @Test func needlePosition() {
            let v = ring(fractions(.normal))
            configure(v, fractions(.normal), active: .active)
            for theta in [0.0, 0.7, 2.1, 4.0] {
                v.setScrub(theta)
                let m = CATransform3DGetAffineTransform(v.needleHolder.transform)
                let local = CGPoint(x: 124 - 124, y: 11 - 124).applying(m)
                let p = CGPoint(x: local.x + 124, y: local.y + 124)
                let expected = MemoryRingGeometry.point(radius: 113, angle: theta)
                #expect(abs(p.x - expected.x) < 1e-6 && abs(p.y - expected.y) < 1e-6, "theta \(theta)")
            }
        }

        @Test func needleHiddenWithoutAnActiveWedge() {
            let v = ring(fractions(.zeroAndHalf))
            configure(v, fractions(.zeroAndHalf), active: .speculative)   // 0 in this composition
            #expect(v.needleHolder.opacity == 0)
            configure(v, fractions(.zeroAndHalf), active: .active)
            #expect(v.needleHolder.opacity == 1)
        }

        @Test func spectrumMarkerFollowsTheActiveColumn() throws {
            let f = fractions(.normal)
            let v = spectrum(f)
            let pal = MemoryPalette(increased: false)
            func configure(_ k: MemorySegmentKey?) {
                v.configure(fractions: f, ceiling: MemorySpectrumGeometry.ceiling(f), colours: colours(pal), solid: false,
                            guideColour: .gray, active: k, dim: k != nil, markerColour: pal.category(.active),
                            animated: true)
            }
            configure(.wired)
            let geo = MemorySpectrumGeometry(width: 776, fractions: f, ceiling: MemorySpectrumGeometry.ceiling(f))
            #expect(abs(v.focusLayer.position.x - (geo.laneX(1) + geo.laneWidth / 2)) < 1e-9)
            #expect(v.focusLayer.opacity == 1 && v.bars[0].opacity == 0.65 && v.bars[1].opacity == 1)
            configure(.free)
            let a = try #require(v.focusLayer.animation(forKey: "position.x") as? CABasicAnimation)
            #expect(a.duration == 0.19)
        }

        // MARK: Unseen work

        /// `noUnseenWork`: settled hosts own no animation, no tracking area and no hit target, and every glide is
        /// finite and removes itself.
        @Test func noUnseenWork() {
            let settled: [MemoryLayerHostView] = [
                ring(fractions(.normal)), spectrum(fractions(.normal)), rail(0.5),
                ring(fractions(.normal), animated: false), spectrum(fractions(.normal), animated: false),
                rail(0.5, animated: false),
            ]
            for host in settled {
                #expect(host.hitTest(.zero) == nil)
                #expect(host.trackingAreas.isEmpty)
                #expect(animationKeys(host).isEmpty, "\(type(of: host)) holds an animation")
            }
            let r = ring(fractions(.normal))
            configure(r, shifted(), active: .wired, dim: true)
            r.setScrub(1.0)
            let s = spectrum(fractions(.normal))
            configure(s, shifted())
            let l = rail(0.2)
            l.configure(fraction: 0.6, tone: .blue, track: .gray, solid: false, outline: nil, animated: true)
            for host in [r, s, l] as [MemoryLayerHostView] {
                #expect(host.hitTest(.zero) == nil && host.trackingAreas.isEmpty)
                var stack: [CALayer] = [host.layer].compactMap { $0 }
                while let layer = stack.popLast() {
                    for key in layer.animationKeys() ?? [] {
                        let a = layer.animation(forKey: key)
                        #expect(a?.isRemovedOnCompletion == true && a?.repeatCount == 0 && (a?.duration ?? 9) <= 0.62,
                                "\(type(of: host)) \(key)")
                    }
                    stack.append(contentsOf: layer.sublayers ?? [])
                }
            }
        }
    }
}
