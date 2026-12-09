// Tests/MoonportTests/MemoryChartGeometryTests.swift
// MEMORY-PAGE-DESIGN S2: ring and spectrum geometry of the Memory composition chart (handoff §3.3, §3.4).
import CoreGraphics
import Foundation
import Testing
@testable import Moonport

struct MemoryChartGeometryTests {
    private typealias Ring = MemoryRingGeometry

    private func fractions(_ c: VisualFixture.MemoryCanvas.Composition) -> [Double] {
        MemoryReadings.make(mem: VisualFixture.MemoryCanvas.composition(c), swap: nil).parts.map { $0.reading.fraction ?? 0 }
    }

    private var normal: [Double] { fractions(.normal) }

    private func radius(_ p: CGPoint) -> Double { hypot(Double(p.x) - 124, Double(p.y) - 124) }

    @Test func wedgesSkipZero() {
        let w = Ring.wedges(fractions: fractions(.zeroAndHalf))
        #expect(w[4] == nil)
        #expect([0, 1, 2, 3, 5].allSatisfy { w[$0] != nil })
        #expect(Ring.wedges(fractions: [.nan, -1, 0, .infinity, 0.5, 0.5]).prefix(4).allSatisfy { $0 == nil })
    }

    @Test func cumulativeBoundaries() throws {
        let f = normal
        let w = Ring.wedges(fractions: f)
        var prefix = 0.0
        for (i, wedge) in w.enumerated() {
            let wd = try #require(wedge)
            #expect(abs(wd.start - 2 * Double.pi * prefix) < 1e-12)
            prefix += f[i]
        }
        let last = try #require(w.last ?? nil)
        #expect(abs(last.start + last.span - 2 * Double.pi) < 1e-12)
    }

    @Test func gapAndFillet() throws {
        for case let w? in Ring.wedges(fractions: normal) {
            let q = w.span - 2 * (w.drawStart - w.start)
            #expect(abs(w.drawStart - w.start - 1 / 93) < 1e-12)
            #expect(abs(w.start + w.span - w.drawEnd - 1 / 93) < 1e-12)
            #expect(w.corner <= 7)
            #expect(w.outerInset < q / 2 && w.innerInset < q / 2)
        }
    }

    @Test func pathInsideAnnulus() throws {
        for case let w? in Ring.wedges(fractions: normal) {
            let path = Ring.path(w)
            let box = path.boundingBoxOfPath
            #expect(box.minX >= 124 - 105.5 && box.maxX <= 124 + 105.5 && box.minY >= 124 - 105.5 && box.maxY <= 124 + 105.5)
            let mid = w.start + w.span / 2
            #expect(path.contains(Ring.point(radius: 93, angle: mid)))
            #expect(!path.contains(Ring.point(radius: 75, angle: mid)))
            #expect(!path.contains(Ring.point(radius: 111, angle: mid)))
        }
    }

    @Test func gapNotFilled() {
        let w = Ring.wedges(fractions: normal)
        let paths = w.compactMap { $0.map(Ring.path) }
        for case let wedge? in w.dropFirst() {
            let p = Ring.point(radius: 93, angle: wedge.start)
            #expect(!paths.contains { $0.contains(p) })
        }
    }

    @Test func tinySpan() throws {
        let w = try #require(Ring.wedges(fractions: [1e-4, 0, 0, 0, 0, 0])[0])
        let path = Ring.path(w)
        #expect(!path.isEmpty)
        #expect(!path.boundingBoxOfPath.isEmpty)
    }

    @Test func largeSpan() throws {
        let w = try #require(Ring.wedges(fractions: [0.9, 0.1, 0, 0, 0, 0])[0])
        let path = Ring.path(w)
        for t in stride(from: 0.1, through: 0.9, by: 0.1) {
            #expect(path.contains(Ring.point(radius: 93, angle: w.start + w.span * t)), "t \(t)")
        }
    }

    @Test func fullRing() throws {
        let all = Ring.wedges(fractions: [1, 0, 0, 0, 0, 0])
        #expect(all.compactMap { $0 }.count == 1)
        let path = Ring.path(try #require(all[0]))
        #expect(!path.contains(Ring.point(radius: 93, angle: 0)))
        #expect(path.contains(Ring.point(radius: 93, angle: Double.pi)))
        #expect(path.contains(Ring.point(radius: 93, angle: Double.pi / 2)))
    }

    @Test func keyPlacement() throws {
        let small = 8.0 / 360
        let w8 = try #require(Ring.wedges(fractions: [small, 1 - small, 0, 0, 0, 0])[0])
        let k8 = Ring.key(w8)
        #expect(k8.outside)
        #expect(abs(radius(k8.center) - 118) < 1e-9)
        let leader = Ring.leader(w8)
        #expect(abs(radius(leader.from) - 105) < 1e-9 && abs(radius(leader.to) - 112) < 1e-9)
        let big = 10.0 / 360
        let w10 = try #require(Ring.wedges(fractions: [big, 1 - big, 0, 0, 0, 0])[0])
        let k10 = Ring.key(w10)
        #expect(!k10.outside)
        #expect(abs(radius(k10.center) - 93) < 1e-9)
    }

    @Test func spectrumCeiling() {
        typealias G = MemorySpectrumGeometry
        #expect(G.ceiling([0.5, 0.25, 0.25, 0, 0, 0]) == 0.5)
        #expect(G.ceiling([0.5000001, 0.2, 0.2, 0, 0, 0]) == 1)
        #expect(G.ceiling(fractions(.zeroAndHalf)) == 1)
    }

    @Test func spectrumHeights() throws {
        let f = normal
        #expect(abs(f[0] - 0.375) < 1e-12)
        let half = MemorySpectrumGeometry(width: 776, fractions: f, ceiling: 0.5)
        #expect(abs(try #require(half.bars[0]).height - 108) < 1e-9)
        let full = MemorySpectrumGeometry(width: 776, fractions: f, ceiling: 1)
        #expect(abs(try #require(full.bars[0]).height - 54) < 1e-9)
    }

    /// C1 L2: the plot's top margin is 7 at both ceilings (constant card height). With a 95 % share the value label (13 pt
    /// text, line height 1.3 = 16.9 pt, 5 pt above its bar) rises above the plot: bar top 151 - 136.8 = 14.2, label
    /// bottom 9.2, label top -7.7. The card pads its field by at least 12 pt, so the label stays inside the card.
    @Test func spectrumTopMarginIsConstantAndALabelStaysInsideTheCard() throws {
        let f = [0.95, 0.01, 0.01, 0.01, 0.01, 0.01]
        let full = MemorySpectrumGeometry(width: 776, fractions: f, ceiling: 1)
        let half = MemorySpectrumGeometry(width: 776, fractions: normal, ceiling: 0.5)
        #expect(full.top == 7 && half.top == 7)
        #expect(full.baseline == 151 && half.baseline == 151 && full.guideY == half.guideY)
        let bar = try #require(full.bars[0])
        #expect(abs(bar.height - 136.8) < 1e-9 && abs(bar.minY - 14.2) < 1e-9)
        let labelBottom = bar.minY - 5
        let labelTop = labelBottom - 16.9
        #expect(abs(labelTop - (-7.7)) < 1e-9)
        let minPadding = MemoryOverviewMetrics.forContent(0).gap   // 12, the smallest field padding
        #expect(labelTop >= -minPadding)
    }

    /// C1 L1: a mounted plot never returns from 100 % to 50 %; a new plot takes the scale of its current sample.
    @Test func spectrumScaleLatch() {
        var mounted = MemorySpectrumScale(fractions: [0.59, 0.1, 0.1, 0.1, 0.05, 0.06])
        #expect(mounted.ceiling == 1)
        mounted.update(to: [0.37, 0.2, 0.2, 0.1, 0.05, 0.08])
        #expect(mounted.ceiling == 1 && mounted.fractions[0] == 0.37)
        #expect(MemorySpectrumScale(fractions: [0.37, 0.2, 0.2, 0.1, 0.05, 0.08]).ceiling == 0.5)
        var rising = MemorySpectrumScale(fractions: [0.37, 0.2, 0.2, 0.1, 0.05, 0.08])
        let moved = rising.update(to: [0.59, 0.1, 0.1, 0.1, 0.05, 0.06])
        #expect(moved)
        #expect(rising.ceiling == 1)
    }

    @Test func guidesAligned() {
        for c in [0.5, 1.0] {
            let f = c == 1 ? fractions(.zeroAndHalf) : normal
            let g = MemorySpectrumGeometry(width: 776, fractions: f, ceiling: c)
            #expect(g.guideY == [g.top, g.top + 72, g.baseline] && g.top == 7)
            #expect(g.bars.compactMap { $0 }.allSatisfy { abs($0.maxY - g.baseline) < 1e-9 })
        }
    }

    @Test func laneLayout() throws {
        for w in [776, 872.8, 1018, 1148] as [CGFloat] {
            let g = MemorySpectrumGeometry(width: w, fractions: normal, ceiling: 0.5)
            #expect(abs(38 + 6 * g.laneWidth + 40 - w) < 1e-9)
            #expect(abs(g.barWidth - min(0.58 * g.laneWidth, 64)) < 1e-9)
            for i in 0..<6 {
                let r = try #require(g.bars[i])
                #expect(abs(r.midX - (g.laneX(i) + g.laneWidth / 2)) < 1e-9)
            }
        }
    }

    @Test func shortBarOutline() {
        let w: CGFloat = 64
        let tall = MemorySpectrumGeometry.barPath(width: w, height: 100)
        for h in [5, 2, 0.5] as [CGFloat] {
            let short = MemorySpectrumGeometry.barPath(width: w, height: h)
            var y: CGFloat = 0.125
            while y < h {
                var x: CGFloat = 0.125
                while x < w {
                    let p = CGPoint(x: x, y: y)
                    #expect(short.contains(p) == tall.contains(p), "h \(h) at \(p)")
                    x += 0.25
                }
                y += 0.25
            }
        }
    }

    @Test func tallBarFlatBase() {
        let p = MemorySpectrumGeometry.barPath(width: 64, height: 100)
        #expect(p.contains(CGPoint(x: 0.5, y: 99.5)))
        #expect(p.contains(CGPoint(x: 63.5, y: 99.5)))
        #expect(!p.contains(CGPoint(x: 0.2, y: 0.2)))   // rounded top corner
    }

    @Test func zeroNoBar() {
        let g = MemorySpectrumGeometry(width: 776, fractions: fractions(.zeroAndHalf), ceiling: 1)
        #expect(g.bars[4] == nil)
        #expect([0, 1, 2, 3, 5].allSatisfy { g.bars[$0] != nil })
        let nan = MemorySpectrumGeometry(width: 776, fractions: [.nan, 0.5, 0, 0, 0, 0], ceiling: 1)
        #expect(nan.bars[0] == nil)
    }

    // A1.1: minimum visible size for tiny nonzero parts. The chord is measured between the wedge's two radial edges at the
    // mid radius, in points on screen at the smallest supported ring frame (223 pt, scale 223 / 248).
    private func chord(_ w: MemoryRingGeometry.Wedge, frame: Double = 223) -> Double {
        2 * 93 * sin((w.drawEnd - w.drawStart) / 2) * frame / Double(Ring.size)
    }

    @Test func tinyRingPartsGetSixPointChord() throws {
        for deg in [0.1, 0.4, 1.0] {
            let f = deg / 360
            let wedges = Ring.wedges(fractions: [f, 0, 0.3, 0, 0, 0.7 - f])
            let w = try #require(wedges[0])
            #expect(abs(chord(w) - 6) < 1e-9, "deg \(deg)")
            #expect(w.corner > 2 && w.corner < 3.5, "corner \(w.corner)")
            #expect(wedges[1] == nil)
        }
    }

    @Test func ringClosesAfterMinimumSize() throws {
        let f = [0.1 / 360, 0.4 / 360, 1.0 / 360, 0.3, 0.2, 0]
        let rest = 1 - f.reduce(0, +)
        let wedges = Ring.wedges(fractions: [f[0], f[1], f[2], f[3], f[4], rest])
        let slots = wedges.compactMap { $0?.span }
        #expect(abs(slots.reduce(0, +) - 2 * Double.pi) < 1e-12)
        let last = try #require(wedges.last ?? nil)
        #expect(abs(last.start + last.span - 2 * Double.pi) < 1e-12)
        // The largest part (index 5) gave up the extra angle.
        #expect(try #require(wedges[5]).span < 2 * Double.pi * rest)
    }

    @Test func largerRingSpanUnchanged() throws {
        let f = 6.75 / 360
        let w = try #require(Ring.wedges(fractions: [f, 1 - f, 0, 0, 0, 0])[0])
        #expect(abs(w.span - 2 * Double.pi * f) < 1e-12)
    }

    @Test func tinySpectrumBarsGetSevenPoints() throws {
        let f = [0.5 / 144 * 0.5, 2.0 / 144 * 0.5, 0.2, 0.2, 0.1, 0]
        let g = MemorySpectrumGeometry(width: 776, fractions: f, ceiling: 0.5)
        #expect(abs(try #require(g.bars[0]).height - 7) < 1e-9)
        #expect(abs(try #require(g.bars[1]).height - 7) < 1e-9)
        #expect(abs(try #require(g.bars[0]).maxY - g.baseline) < 1e-9)
        #expect(abs(try #require(g.bars[2]).height - 57.6) < 1e-9)
        #expect(g.bars[5] == nil)
    }

    // MARK: S3 path topology and hit testing

    private func elementCount(_ path: CGPath) -> Int {
        var n = 0
        path.applyWithBlock { _ in n += 1 }
        return n
    }

    @Test func pathTopologyFixed() throws {
        for f in [1e-4, 0.1, 0.5, 0.9, 1.0] {
            let w = try #require(Ring.wedges(fractions: [f, 1 - f, 0, 0, 0, 0])[0])
            #expect(elementCount(Ring.path(w)) == 20, "f \(f)")
        }
        #expect(elementCount(Ring.collapsedPath(angle: 1.2)) == 20)
    }

    @Test func collapsedPathHasNoArea() {
        let box = Ring.collapsedPath(angle: 1.2).boundingBoxOfPath
        #expect(box.width < 1e-9 && box.height < 1e-9)
        let p = Ring.point(radius: 93, angle: 1.2)
        #expect(abs(box.midX - p.x) < 1e-9 && abs(box.midY - p.y) < 1e-9)
    }

    @Test func boundariesArePrefixSumsOfSlots() {
        let f = fractions(.zeroAndHalf)
        let b = Ring.boundaries(fractions: f)
        let s = Ring.slots(fractions: f)
        #expect(b.count == f.count && b[0] == 0)
        for i in 1..<b.count { #expect(abs(b[i] - (b[i - 1] + s[i - 1])) < 1e-12) }
    }

    @Test func hitRadiusBand() throws {
        let wedges = Ring.wedges(fractions: normal)
        let angle = 0.3
        func at(_ r: Double) -> CGPoint { Ring.point(radius: r, angle: angle) }
        #expect(Ring.hit(at(71), wedges: wedges) == nil)
        #expect(Ring.hit(at(73), wedges: wedges)?.index == 0)
        #expect(Ring.hit(at(119), wedges: wedges) == nil)
        #expect(Ring.hit(at(117), wedges: wedges)?.index == 0)
    }

    @Test func hitAngle() throws {
        let wedges = Ring.wedges(fractions: normal)
        for (i, w) in wedges.enumerated() {
            let w = try #require(w)
            let bis = w.start + w.span / 2
            let h = try #require(Ring.hit(Ring.point(radius: 93, angle: bis), wedges: wedges))
            #expect(h.index == i)
            #expect(abs(h.angle - bis) < 1e-9)
        }
    }

    @Test func spectrumColumn() throws {
        let g = MemorySpectrumGeometry(width: 776, fractions: normal, ceiling: 1)
        let mid = g.top + 70
        #expect(g.column(at: CGPoint(x: g.laneX(2) + g.laneWidth / 2, y: mid)) == 2)
        #expect(g.column(at: CGPoint(x: g.laneX(2) + g.laneWidth / 2, y: g.top - 1)) == nil)
        #expect(g.column(at: CGPoint(x: g.laneX(2) + g.laneWidth / 2, y: g.baseline + 1)) == nil)
        #expect(g.column(at: CGPoint(x: g.laneX(0), y: mid)) == nil)
        #expect(g.column(at: CGPoint(x: g.laneX(5) + g.laneWidth, y: mid)) == nil)
    }

    /// C1 item 16: a tick under one point snaps (the SwiftUI layout glide is gated the same way as the bars').
    @Test func heightsMoveGate() {
        let a = [0.30, 0.20, 0.10, 0.20, 0.10, 0.10]
        var tiny = a; tiny[0] += 0.001; tiny[5] -= 0.001   // 144 x 0.001 / 0.5 = 0.29 pt
        var big = a; big[0] += 0.03; big[5] -= 0.03
        let G = MemorySpectrumGeometry.self
        #expect(!G.heightsMove(fromFractions: a, fromCeiling: 0.5, toFractions: tiny, toCeiling: 0.5))
        #expect(G.heightsMove(fromFractions: a, fromCeiling: 0.5, toFractions: big, toCeiling: 0.5))
        #expect(G.heightsMove(fromFractions: a, fromCeiling: 0.5, toFractions: a, toCeiling: 1))   // scale change
    }
}
