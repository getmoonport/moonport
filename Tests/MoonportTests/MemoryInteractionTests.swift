// Tests/MoonportTests/MemoryInteractionTests.swift
// MEMORY-PAGE-DESIGN S3: inspection state, pressure visibility and the pure motion math of the Memory overview.
import CoreGraphics
import Foundation
import Testing
@testable import Moonport

struct MemoryInteractionTests {
    // MARK: Inspection

    @Test func togglePinPinsUnpinsAndSwitches() {
        var i = MemoryInspection()
        #expect(i.togglePin(.wired) == .selected(.wired))
        #expect(i.pin == .wired)
        #expect(i.togglePin(.wired) == .cleared)
        #expect(i.pin == nil)
        _ = i.togglePin(.wired)
        #expect(i.togglePin(.free) == .selected(.free))
        #expect(i.pin == .free)
    }

    @Test func activePrefersHoverThenFocusThenPin() {
        var i = MemoryInspection(pin: .wired, hover: nil, focus: nil)
        #expect(i.active == .wired)
        i.focus = .free
        #expect(i.active == .free)
        i.hoverEntered(.active)
        #expect(i.active == .active)
        i.hoverLeft(.active)
        #expect(i.active == .free)
    }

    @Test func staleHoverLeaveIsIgnored() {
        var i = MemoryInspection()
        i.hoverEntered(.wired)
        i.hoverEntered(.free)
        i.hoverLeft(.wired)
        #expect(i.hover == .free)
        i.hoverLeft(.free)
        #expect(i.hover == nil)
    }

    @Test func clearPinIsNilWithoutAPin() {
        var i = MemoryInspection()
        #expect(i.clearPin() == nil)
        _ = i.togglePin(.other)
        #expect(i.clearPin() == .cleared)
        #expect(i.pin == nil)
        i.hover = .wired; i.focus = .free; i.pin = .other
        i.reset()
        #expect(i == MemoryInspection())
    }

    // MARK: Pressure visibility

    @Test func pressureVisibility() {
        // Block 100...200, bar bottom 50: fully below the bar.
        #expect(MemoryPressureVisibility.visibleFraction(minY: 100, maxY: 200, barBottom: 50) == 1)
        #expect(!MemoryPressureVisibility.isHidden(minY: 100, maxY: 200, barBottom: 50))
        // Half under the bar: 0.5 is not hidden.
        #expect(MemoryPressureVisibility.visibleFraction(minY: 100, maxY: 200, barBottom: 150) == 0.5)
        #expect(!MemoryPressureVisibility.isHidden(minY: 100, maxY: 200, barBottom: 150))
        #expect(MemoryPressureVisibility.isHidden(minY: 100, maxY: 200, barBottom: 151))
        // Wholly above the bar's bottom edge.
        #expect(MemoryPressureVisibility.visibleFraction(minY: 0, maxY: 40, barBottom: 90) == 0)
        // Zero height counts as hidden.
        #expect(MemoryPressureVisibility.isHidden(minY: 100, maxY: 100, barBottom: 50))
    }

    // MARK: Ring tick

    private typealias Ring = MemoryRingGeometry
    private func slots(_ f: [Double]) -> [Double] { Ring.slots(fractions: f) }

    @Test func displayDeltaScalesWithFrame() {
        let a = slots([0.5, 0.2, 0.1, 0.1, 0.05, 0.05])
        var f = [0.5, 0.2, 0.1, 0.1, 0.05, 0.05]
        f[0] += 0.01; f[5] -= 0.01
        let b = slots(f)
        #expect(abs(MemoryRingMotion.displayDelta(from: a, to: b, frameWidth: 248) - 5.84) < 0.01)
        #expect(MemoryRingMotion.displayDelta(from: a, to: a, frameWidth: 248) == 0)
        #expect(abs(MemoryRingMotion.displayDelta(from: a, to: b, frameWidth: 124) - 2.92) < 0.01)
    }

    /// B1.2: the gate reads the drawn slots, so a 9 MB part going to zero (0.64 pt of raw fraction, 7.5 pt of slot)
    /// glides instead of snapping.
    @Test func displayDeltaSeesTheMinimumSlot() {
        let tiny = [0.4, 0.3, 0.2, 0.0989, 0.0011, 0], zero = [0.4, 0.3, 0.2, 0.1, 0, 0]
        #expect(MemoryRingMotion.displayDelta(from: slots(tiny), to: slots(zero), frameWidth: 248) >= 1)
    }

    @Test func presentedRunsFromStartToTarget() {
        let from = slots([0.5, 0.5, 0, 0, 0, 0]), to = slots([0.25, 0.25, 0.5, 0, 0, 0])
        #expect(MemoryRingMotion.presented(from: from, to: to, elapsed: 0) == from)
        let end = MemoryRingMotion.presented(from: from, to: to, elapsed: 0.45)
        for i in 0..<6 { #expect(abs(end[i] - to[i]) < 1e-12) }
        let mid = MemoryRingMotion.presented(from: from, to: to, elapsed: 0.2)
        #expect(mid[0] < from[0] && mid[0] > to[0])
    }

    @Test func keyframeSlotsSpanFromToTarget() {
        let from = slots([0.5, 0.5, 0, 0, 0, 0]), to = slots([0.25, 0.25, 0.5, 0, 0, 0])
        let k = MemoryRingMotion.keyframeSlots(from: from, to: to)
        #expect(k.count == 31)
        #expect(k.first == from)
        #expect(k.last == to)
        #expect(k.allSatisfy { abs($0.reduce(0, +) - 2 * Double.pi) < 1e-9 })
    }

    /// Largest boundary step between adjacent keyframes, in points at the mid radius of the 248 frame.
    private func maxBoundaryStep(_ from: [Double], _ to: [Double]) -> Double {
        let sets = MemoryRingMotion.keyframeSlots(from: slots(from), to: slots(to))
        var worst = 0.0
        for k in 1..<sets.count {
            let a = Ring.boundaries(slots: sets[k - 1]), b = Ring.boundaries(slots: sets[k])
            for i in a.indices { worst = max(worst, abs(b[i] - a[i]) * Ring.mid) }
        }
        return worst
    }

    @Test func ringTickIsContinuousAtMinimumSlotEvents() {
        let tiny = [0.4, 0.3, 0.2, 0.0989, 0.0011, 0]
        let zero = [0.4, 0.3, 0.2, 0.1, 0, 0]
        // 0 -> tiny, tiny -> 0 (the raw fractions barely move; the old per-keyframe slots jumped 5-7.5 pt).
        #expect(maxBoundaryStep(zero, tiny) < 1)
        #expect(maxBoundaryStep(tiny, zero) < 1)
        // The largest part changes inside the glide while a tiny part keeps its minimum slot.
        let a = [0.2900, 0.2910, 0.2, 0.2, 0.0189, 0.0001], b = [0.2910, 0.2900, 0.2, 0.2, 0.0189, 0.0001]
        #expect(maxBoundaryStep(a, b) < 1)
        for (x, y) in [(zero, tiny), (tiny, zero), (a, b)] {
            for set in MemoryRingMotion.keyframeSlots(from: slots(x), to: slots(y)) {
                #expect(abs(set.reduce(0, +) - 2 * Double.pi) < 1e-9)   // the ring closes at every keyframe
            }
        }
    }

    @Test func slotsStayContinuousWhereTheFractionRuleJumps() {
        // Interpolating fractions then taking slots jumps at the first keyframe; interpolating slots does not.
        let zero = [0.4, 0.3, 0.2, 0.1, 0, 0], tiny = [0.4, 0.3, 0.2, 0.0989, 0.0011, 0]
        let u = 0.01
        let byFraction = slots(zip(zero, tiny).map { $0 + ($1 - $0) * u })
        let bySlot = zip(slots(zero), slots(tiny)).map { $0 + ($1 - $0) * u }
        #expect(abs(byFraction[4] - slots(zero)[4]) * Ring.mid > 5)
        #expect(abs(bySlot[4] - slots(zero)[4]) * Ring.mid < 0.5)
    }

    // MARK: Graph transition

    @Test func timingTable() {
        let grow = MemoryGraphTransitionMotion.timing(grow: true, returning: false, outgoingVisible: true)
        #expect(grow.exitDelay == 0.085 && grow.entryDelay == 0.13 && grow.entryDuration == 0.32)
        #expect(abs(grow.release - 0.26) < 1e-12)
        let back = MemoryGraphTransitionMotion.timing(grow: false, returning: true, outgoingVisible: true)
        #expect(back.exitDelay == 0 && back.entryDelay == 0 && back.entryDuration == 0.33)
        let plain = MemoryGraphTransitionMotion.timing(grow: false, returning: false, outgoingVisible: false)
        #expect(plain.exitDelay == 0 && plain.entryDelay == 0.04 && plain.entryDuration == 0.33 && plain.release == 0)
        for t in [grow, back, plain] { #expect(t.total >= 0.45) }
    }

    @Test func viewportHeightFollowsTheKeyframes() {
        typealias M = MemoryGraphTransitionMotion
        // Grow 200 -> 240: from, then room at 0.13, then hold.
        #expect(M.viewportHeight(from: 200, room: 240, to: 240, grow: true, release: 0.26, elapsed: 0) == 200)
        #expect(abs(M.viewportHeight(from: 200, room: 240, to: 240, grow: true, release: 0.26, elapsed: 0.13) - 240) < 1e-9)
        #expect(M.viewportHeight(from: 200, room: 240, to: 240, grow: true, release: 0.26, elapsed: 0.45) == 240)
        // Shrink 240 -> 200: hold 240 until the release at 0.175, then settle at 0.45.
        #expect(M.viewportHeight(from: 240, room: 240, to: 200, grow: false, release: 0.175, elapsed: 0.1) == 240)
        #expect(M.viewportHeight(from: 240, room: 240, to: 200, grow: false, release: 0.175, elapsed: 0.45) == 200)
        let mid = M.viewportHeight(from: 240, room: 240, to: 200, grow: false, release: 0.175, elapsed: 0.3)
        #expect(mid > 200 && mid < 240)
        // Equal heights: no motion.
        #expect(M.viewportHeight(from: 220, room: 220, to: 220, grow: false, release: 0.175, elapsed: 0.2) == 220)
    }

    @Test func outgoingFadesAndRises() {
        typealias M = MemoryGraphTransitionMotion
        let t = M.timing(grow: true, returning: false, outgoingVisible: true)
        let start = MemoryGraphLayerState(mode: .ring, opacity: 1, offset: 0)
        let before = M.outgoing(start, elapsed: t.exitDelay / 2, t)
        #expect(before.opacity == 1 && before.offset == 0)
        let end = M.outgoing(start, elapsed: t.exitDelay + 0.175, t)
        #expect(abs(end.opacity) < 1e-9 && abs(end.offset + 4) < 1e-9)
        let incoming = M.incoming(MemoryGraphLayerState(mode: .spectrum, opacity: 0, offset: 4),
                                  elapsed: t.entryDelay + t.entryDuration, t)
        #expect(abs(incoming.opacity - 1) < 1e-9 && abs(incoming.offset) < 1e-9)
    }

    // MARK: C3 fix wave

    private let frozen: (parts: [MemoryPart], total: Int64?) = (
        MemorySegmentKey.allCases.map { MemoryPart(key: $0, reading: .unavailable) }, 1 << 30)

    /// C3 item 1: a mode change replaces the shown graph and the transition in one mutation. The outgoing graph, its
    /// start height and the incoming graph are all there right after `switchTo`, so no pass can draw the incoming
    /// graph alone.
    @Test func modeChangeInstallsTheTransitionInOneStep() throws {
        var s = MemoryGraphSwitch(shown: .ring)
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        s.switchTo(.spectrum, animated: true, frozen: frozen, now: now, currentGrow: false, fromHeight: 231)
        #expect(s.shown == .spectrum)
        let t = try #require(s.transition)
        #expect(t.incoming == MemoryGraphLayerState(mode: .spectrum, opacity: 0, offset: 4))
        #expect(t.outgoing == MemoryGraphLayerState(mode: .ring, opacity: 1, offset: 0))
        #expect(t.fromHeight == 231 && t.start == now && !t.returning && t.generation == 1)
        #expect(t.outgoingTotal == frozen.total && t.outgoingParts.count == 6)
    }

    @Test func switchWithoutMotionOrGraphSwapsAtOnce() {
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        var reduced = MemoryGraphSwitch(shown: .ring)
        reduced.switchTo(.spectrum, animated: false, frozen: frozen, now: now, currentGrow: false, fromHeight: 200)
        #expect(reduced.shown == .spectrum && reduced.transition == nil)
        var noGraph = MemoryGraphSwitch(shown: .ring)
        noGraph.switchTo(.spectrum, animated: true, frozen: nil, now: now, currentGrow: false, fromHeight: 200)
        #expect(noGraph.shown == .spectrum && noGraph.transition == nil)
        var same = MemoryGraphSwitch(shown: .ring)
        same.switchTo(.ring, animated: true, frozen: frozen, now: now, currentGrow: false, fromHeight: 200)
        #expect(same.transition == nil)
    }

    /// C3 item 1: Ring -> Spectrum -> Ring inside one transition. The reversal continues from the presented values and
    /// keeps the identity of the graph that is coming back.
    @Test func reversalMidTransitionContinuesFromPresentedValues() throws {
        var s = MemoryGraphSwitch(shown: .ring)
        let t0 = Date(timeIntervalSinceReferenceDate: 1000)
        s.switchTo(.spectrum, animated: true, frozen: frozen, now: t0, currentGrow: false, fromHeight: 231)
        let first = try #require(s.transition)
        let at = t0.addingTimeInterval(0.1)
        s.switchTo(.ring, animated: true, frozen: frozen, now: at, currentGrow: false, fromHeight: 215)
        #expect(s.shown == .ring)
        let t = try #require(s.transition)
        #expect(t.generation == 2 && t.returning && t.fromHeight == 215)
        let tm = MemoryGraphTransitionMotion.timing(grow: false, returning: false, outgoingVisible: true)
        let leaving = MemoryGraphTransitionMotion.incoming(first.incoming, elapsed: 0.1, tm)
        let back = MemoryGraphTransitionMotion.outgoing(try #require(first.outgoing), elapsed: 0.1, tm)
        let incoming = t.incoming, outgoing = try #require(t.outgoing)
        #expect(incoming.mode == .ring && abs(incoming.opacity - back.opacity) < 1e-9)
        #expect(abs(incoming.offset - back.offset) < 1e-9)
        #expect(outgoing.mode == .spectrum && abs(outgoing.opacity - leaving.opacity) < 1e-9)
        #expect(abs(outgoing.offset - leaving.offset) < 1e-9)
        #expect(back.opacity > 0 && back.opacity < 1)
    }

    /// C3 item 2: a wedge boundary moves past a stationary pointer on a tick; the same local point names the new
    /// category in the new layout.
    @Test func restingPointerNamesTheCategoryOfTheNewLayout() throws {
        let side = MemoryRingGeometry.size
        // On the ring band at 3 o'clock plus a little: angle ~ 92 degrees.
        let angle = 92.0 * Double.pi / 180
        let p = MemoryRingGeometry.point(radius: MemoryRingGeometry.mid, angle: angle)
        // Layout A: category 0 spans 0..100 degrees. Layout B: it shrank to 60 degrees, category 1 starts there.
        func layout(_ first: Double, _ second: Double) -> [Double] {
            let rest = 1 - first - second - 0.3
            return MemoryRingGeometry.slots(fractions: [first, second, 0.1, 0.1, 0.1, rest])
        }
        let a = layout(100.0 / 360, 0.2), b = layout(60.0 / 360, 0.4)
        #expect(try #require(MemoryRingDriver.hit(local: p, side: side, slots: a)).key == MemorySegmentKey.allCases[0])
        #expect(try #require(MemoryRingDriver.hit(local: p, side: side, slots: b)).key == MemorySegmentKey.allCases[1])
        // The point is local to a smaller frame: scaled the same way.
        let half = CGPoint(x: p.x / 2, y: p.y / 2)
        #expect(try #require(MemoryRingDriver.hit(local: half, side: side / 2, slots: b)).key == MemorySegmentKey.allCases[1])
    }

    @MainActor @Test func rehitNeedsAPointer() throws {
        let driver = MemoryRingDriver()
        let slots = MemoryRingGeometry.slots(fractions: [0.5, 0.5, 0, 0, 0, 0])
        #expect(driver.rehit(slots: slots) == nil)   // pointer outside: the hover is left alone
        driver.pointer = (MemoryRingGeometry.point(radius: 93, angle: 0.2), MemoryRingGeometry.size)
        let hit = try #require(driver.rehit(slots: slots))
        #expect(hit?.key == .active)
        driver.pointer = (CGPoint(x: 124, y: 124), MemoryRingGeometry.size)   // the hole: no wedge
        #expect(try #require(driver.rehit(slots: slots)) == nil)
    }

    /// C3 item 5: a tick that glides restarts the bars' 450 ms, so the window moves with it and a later tick inside the
    /// bars' glide does not snap the labels.
    @Test func glideWindowFollowsRetargetedGlides() {
        var w = MemoryGlideWindow()
        let t0 = Date(timeIntervalSinceReferenceDate: 1000)
        func tick(_ w: inout MemoryGlideWindow, moves: Bool, animated: Bool = true, at s: Double) -> Bool {
            w.tick(moves: moves, animated: animated, now: t0.addingTimeInterval(s))
        }
        #expect(tick(&w, moves: true, at: 0))
        #expect(!tick(&w, moves: false, at: 0.5))   // glide over: a sub-point change snaps
        #expect(tick(&w, moves: true, at: 1.0))
        // Retarget by under a point while the glide runs: it glides on, and its window now ends at 1.3 + 0.45.
        #expect(tick(&w, moves: false, at: 1.3))
        #expect(w.isRunning(at: t0.addingTimeInterval(1.7)))
        #expect(tick(&w, moves: false, at: 1.7))
        #expect(!w.isRunning(at: t0.addingTimeInterval(2.2)))
        // Reduce Motion: never glides, never opens a window.
        var still = MemoryGlideWindow()
        #expect(!tick(&still, moves: true, animated: false, at: 0))
        #expect(!still.isRunning(at: t0))
        w.end()
        #expect(!w.isRunning(at: t0.addingTimeInterval(1.8)))
    }

    /// C3 item 19: the additive identity SwiftUI's animation deltas rely on.
    @Test func barHeightsZeroIsTheAdditiveIdentity() {
        let h = MemoryBarHeights(values: [10, 0, 24, 7, 0, 3])
        #expect(h - h == MemoryBarHeights.zero)
        #expect(h + MemoryBarHeights.zero == h)
        #expect(MemoryBarHeights.zero.values.count == 6 && MemoryBarHeights.zero.magnitudeSquared == 0)
    }
}
