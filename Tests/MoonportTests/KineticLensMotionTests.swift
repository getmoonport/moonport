// Tests/MoonportTests/KineticLensMotionTests.swift
// MEMORY-PAGE-DESIGN S3: the kinetic selector's spring, pulse and drag geometry.
import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import Moonport

struct KineticLensMotionTests {
    private typealias Motion = KineticLensMotion

    @Test func residualEndsAtZero() {
        #expect(Motion.residual(0) == 1)
        #expect(Motion.residual(-1) == 1)
        #expect(Motion.residual(0.62) == 0)
        #expect(Motion.residual(0.7) == 0)
        for t in stride(from: 0.45, through: 0.7, by: 0.01) { #expect(abs(Motion.residual(t)) < 0.1, "t \(t)") }
    }

    @Test func boxStartsAtFromAndEndsAtTo() {
        let from = CGRect(x: 0, y: 0, width: 60, height: 20), to = CGRect(x: 80, y: 0, width: 90, height: 20)
        #expect(Motion.box(from: from, to: to, elapsed: 0, pulse: false) == from)
        #expect(Motion.box(from: from, to: to, elapsed: 0.62, pulse: true) == to)
        #expect(Motion.box(from: from, to: to, elapsed: 1, pulse: true) == to)
    }

    @Test func pulseGrowsHeightAndKeepsTheTrailingEdge() {
        let from = CGRect(x: 0, y: 0, width: 60, height: 20), to = CGRect(x: 80, y: 0, width: 60, height: 20)
        let still = Motion.box(from: from, to: to, elapsed: 0.26, pulse: false)
        let pulsed = Motion.box(from: from, to: to, elapsed: 0.26, pulse: true)
        #expect(abs(pulsed.height - 1.22 * still.height) < 0.01)
        // Moving right: the pulse widens to the left, so the right edge is the unpulsed one.
        #expect(abs(pulsed.maxX - still.maxX) < 1e-9)
        let back = Motion.box(from: to, to: from, elapsed: 0.26, pulse: true)
        let backStill = Motion.box(from: to, to: from, elapsed: 0.26, pulse: false)
        #expect(abs(back.minX - backStill.minX) < 1e-9)
    }

    @Test func capsuleEndsStayCircularThroughoutPulseTravelAndLift() {
        let home = CGRect(x: 4, y: 0, width: 60, height: 28)
        let system = CGRect(x: 65, y: 0, width: 74, height: 28)
        let boxes = [home, system, Motion.liftedBox(home, compact: false), Motion.liftedBox(system, compact: true)]
            + [0.08, 0.26, 0.41, 0.60].flatMap { time in
                [Motion.box(from: home, to: system, elapsed: time, pulse: true),
                 Motion.box(from: system, to: home, elapsed: time, pulse: true)]
            }
        for box in boxes {
            for inset in [0.0, 0.25, 0.5] {
                let path = Motion.capsulePath(in: box, inset: inset)
                let edge = box.insetBy(dx: inset, dy: inset)
                #expect(path.boundingBoxOfPath == edge)
                let radius = edge.height / 2
                let quarter = radius / sqrt(2)
                let cx = edge.minX + radius
                let cy = edge.midY
                #expect(path.contains(CGPoint(x: cx - quarter + 0.2, y: cy - quarter + 0.2)))
                #expect(!path.contains(CGPoint(x: cx - quarter - 0.2, y: cy - quarter - 0.2)))
            }
        }
        #expect(Motion.liftedBox(home, compact: false).midX == home.midX)
        #expect(Motion.liftedBox(system, compact: true).midY == system.midY)
    }

    @Test func releasePicksTheNearestProjectedSegment() {
        let centres: [CGFloat] = [40, 120]
        #expect(Motion.releaseIndex(centre: 75, velocity: 0, centres: centres) == 0)
        #expect(Motion.releaseIndex(centre: 75, velocity: 600, centres: centres) == 1)
        // 5000 pt/s would project 400 pt past -100 (nearest: segment 1); clamped to +80 it lands at -20 (segment 0).
        #expect(Motion.releaseIndex(centre: -100, velocity: 5000, centres: centres) == 0)
        #expect(Motion.releaseIndex(centre: 200, velocity: -5000, centres: centres) == 1)
    }

    @Test func dragBoxInterpolatesWidth() {
        let b = Motion.dragBox(fraction: 0.5, widths: [60, 100], gap: 4, height: 20)
        #expect(abs(b.width - 80) < 1e-9)
        let c = Motion.centres(widths: [60, 100], gap: 4)
        #expect(abs(b.midX - (c[0] + c[1]) / 2) < 1e-9)
        #expect(Motion.dragBox(fraction: 0, widths: [60, 100], gap: 4, height: 20).width == 60)
        #expect(Motion.dragBox(fraction: 1, widths: [60, 100], gap: 4, height: 20).width == 100)
    }

    @Test func restBoxSitsAfterThePrecedingWidthsAndGaps() {
        let b = Motion.restBox(index: 1, widths: [60, 100], gap: 4, height: 20)
        #expect(b == CGRect(x: 64, y: 0, width: 100, height: 20))
    }

    /// B1.1: the travel target is the explicit index. A selection binding whose getter returns the value captured at
    /// render (Memory's pattern) still reads the OLD option right after the write, so nothing may read it back.
    @Test func travelTargetsTheExplicitIndexNotTheBinding() {
        let widths: [CGFloat] = [51.5, 84], gap: CGFloat = 2, height: CGFloat = 27
        enum Mode { case ring, spectrum }
        let options: [Mode] = [.ring, .spectrum]
        final class Store: @unchecked Sendable { var mode = Mode.ring }
        let store = Store()
        let captured = store.mode   // what the card's body captured at render
        let selection = Binding(get: { captured }, set: { store.mode = $0 })
        var lens = KineticLensState()
        let now = Date()

        // Click on the other option: write, then travel to its index.
        selection.wrappedValue = .spectrum
        #expect(selection.wrappedValue == .ring)   // the stale getter
        lens.travel(from: .zero, toIndex: options.firstIndex(of: .spectrum)!, pulse: true, at: now, widths: widths,
                    gap: gap, height: height)
        #expect(store.mode == .spectrum)
        #expect(lens.to == Motion.restBox(index: 1, widths: widths, gap: gap, height: height))
        #expect(lens.start == now && lens.pulse && lens.generation == 1)

        // Drag release on the first option: same, back to index 0.
        selection.wrappedValue = .ring
        lens.travel(from: CGRect(x: 40, y: 0, width: 60, height: 27), toIndex: 0, pulse: false, at: now, widths: widths,
                    gap: gap, height: height)
        #expect(lens.to == Motion.restBox(index: 0, widths: widths, gap: gap, height: height))
        #expect(lens.from.minX == 40 && !lens.pulse && lens.generation == 2)
    }

    /// B1.1 follow-up: the control tracks its own committed index; a binding getter that keeps returning the
    /// render-time value must not change any pick.
    @Test func picksUseCommittedIndexNotStaleGetter() {
        let staleGetter = 0
        var committed = staleGetter
        // Click A -> B, then B -> A before a re-render.
        let b = KineticLensMotion.clickTarget(index: 1, committed: committed)
        #expect(b == 1)
        committed = b ?? committed
        #expect(KineticLensMotion.clickTarget(index: 1, committed: committed) == nil)
        let a = KineticLensMotion.clickTarget(index: 0, committed: committed)
        #expect(a == 0)
        committed = a ?? committed
        // Two consecutive Right presses, then Left.
        let enabled = [0, 1, 2]
        committed = KineticLensMotion.keyTarget(.right, committed: committed, enabled: enabled) ?? committed
        #expect(committed == 1)
        committed = KineticLensMotion.keyTarget(.right, committed: committed, enabled: enabled) ?? committed
        #expect(committed == 2)
        #expect(KineticLensMotion.keyTarget(.right, committed: committed, enabled: enabled) == nil)
        committed = KineticLensMotion.keyTarget(.left, committed: committed, enabled: enabled) ?? committed
        #expect(committed == 1)
        #expect(KineticLensMotion.keyTarget(.home, committed: committed, enabled: [1, 2]) == 1)
        #expect(KineticLensMotion.keyTarget(.end, committed: committed, enabled: [0, 1]) == 1)
    }

    @Test func releaseTargetSkipsDisabled() {
        let centres: [CGFloat] = [10, 50, 90]
        #expect(KineticLensMotion.releaseTarget(centre: 90, velocity: 0, centres: centres, enabled: [0, 1]) == 1)
        #expect(KineticLensMotion.releaseTarget(centre: 52, velocity: 0, centres: centres, enabled: [0, 1, 2]) == 1)
        #expect(KineticLensMotion.releaseTarget(centre: 52, velocity: 0, centres: centres, enabled: []) == nil)
    }

    /// C1 item 21: the click and drag-release handlers decide through `KineticLensState` (which calls `clickTarget` and
    /// `releaseTarget`) with the index it tracks itself. The binding's getter keeps returning the render-time option 0.
    @Test func handlersIgnoreAStaleBindingValue() {
        let staleSelected = 0   // what `selectedIndex` reads: never refreshed in this test
        var lens = KineticLensState()
        // Click on option 1, then on option 1 again, then back on option 0 before any re-render.
        #expect(lens.click(index: 1, selected: staleSelected) == 1)
        #expect(lens.click(index: 1, selected: staleSelected) == nil)
        #expect(lens.click(index: 0, selected: staleSelected) == 0)
        #expect(lens.committed == 0)
        // Release on option 1: the selection must be written (differs from the committed 0); a second release there must not.
        let centres: [CGFloat] = [40, 120]
        let r1 = lens.release(centre: 118, velocity: 0, centres: centres, enabled: [0, 1], selected: staleSelected)
        #expect(r1?.target == 1 && r1?.changed == true)
        let r2 = lens.release(centre: 118, velocity: 0, centres: centres, enabled: [0, 1], selected: staleSelected)
        #expect(r2?.target == 1 && r2?.changed == false)
        #expect(lens.committedIndex(selected: staleSelected) == 1)
        #expect(lens.release(centre: 118, velocity: 0, centres: centres, enabled: [], selected: staleSelected) == nil)
    }

    /// C1 item 24: an outside write during a travel retargets it; the control's own writes (already heading there) and
    /// an idle control do not.
    @Test func externalSelectionRetargetsARunningTravel() {
        let widths: [CGFloat] = [50, 80, 60]
        var lens = KineticLensState()
        let now = Date()
        #expect(lens.externalSelection(2) == nil)   // at rest: the rest box follows `committed`
        lens.travel(from: .zero, toIndex: 1, pulse: true, at: now, widths: widths, gap: 2, height: 27)
        #expect(lens.externalSelection(1) == nil)   // own write, same target
        #expect(lens.externalSelection(0) == 0)     // outside write to another option
        #expect(lens.committed == 0)
        lens.dragging = true
        #expect(lens.externalSelection(2) == nil)   // mid-drag: the drag decides
        #expect(lens.committed == 2)
    }

    /// C1 item 10: the drag start stores an index.
    @Test func dragStartStoresAnIndex() {
        var lens = KineticLensState()
        lens.committed = 1
        lens.committedAtDragStart = lens.committedIndex(selected: 0)
        #expect(lens.committedAtDragStart == 1)
    }

    /// C2 item 2: a click from rest starts the travel at the old option's box, not at the target's.
    @Test func clickFromRestTravelsFromTheOldBox() {
        let widths: [CGFloat] = [50, 80, 60]
        var lens = KineticLensState()
        let now = Date()
        let old = KineticLensMotion.restBox(index: 0, widths: widths, gap: 2, height: 27)
        let new = KineticLensMotion.restBox(index: 2, widths: widths, gap: 2, height: 27)
        #expect(lens.clickTravel(index: 2, selected: 0, at: now, widths: widths, gap: 2, height: 27, animates: true) == 2)
        #expect(lens.from == old && lens.to == new && lens.from != lens.to)
        #expect(lens.start == now && lens.toIndex == 2 && lens.committed == 2)
        // A reselect neither travels nor commits again.
        let gen = lens.generation
        #expect(lens.clickTravel(index: 2, selected: 0, at: now, widths: widths, gap: 2, height: 27, animates: true) == nil)
        #expect(lens.generation == gen)
        // Reduce Motion: committed, no travel.
        var snapped = KineticLensState()
        #expect(snapped.clickTravel(index: 1, selected: 0, at: now, widths: widths, gap: 2, height: 27, animates: false) == 1)
        #expect(snapped.start == nil && snapped.committed == 1)
    }

    /// C3 item 21: a release lands on option 1 while the binding's getter still returns the render-time option 0. The
    /// lens travels to option 1's box and the selection is written to 1; reverting to the stale value would fail both.
    @Test func dragReleaseTravelsToTheThrownOptionNotTheStaleGetter() {
        let widths: [CGFloat] = [50, 80], gap: CGFloat = 2, height: CGFloat = 27
        let centres = Motion.centres(widths: widths, gap: gap)
        let staleSelected = 0
        var lens = KineticLensState()
        lens.dragging = true
        lens.committedAtDragStart = 0
        let box = Motion.dragBox(fraction: 0.95, widths: widths, gap: gap, height: height)
        let now = Date()
        let write = lens.endDrag(box: box, velocity: 0, centres: centres, enabled: [0, 1], selected: staleSelected, at: now,
                                 widths: widths, gap: gap, height: height, animates: true)
        #expect(write == 1)
        #expect(lens.toIndex == 1 && lens.to == Motion.restBox(index: 1, widths: widths, gap: gap, height: height))
        #expect(lens.from == box && !lens.dragging && !lens.lifted && lens.committedAtDragStart == nil)
        #expect(lens.committed == 1)
        // A release on the committed option writes nothing; Reduce Motion only settles.
        var back = KineticLensState()
        back.dragging = true
        let none = back.endDrag(box: Motion.dragBox(fraction: 0, widths: widths, gap: gap, height: height), velocity: 0,
                                centres: centres, enabled: [0, 1], selected: 0, at: now, widths: widths, gap: gap,
                                height: height, animates: false)
        #expect(none == nil && back.start == nil && back.committedIndex(selected: 0) == 0)
    }

    /// C3 item 12: a drag cancelled by focus loss while the gesture is still running ignores the rest of that gesture.
    @Test func cancelledDragIgnoresTheRestOfARunningGesture() {
        var lens = KineticLensState()
        lens.dragging = true
        lens.lifted = true
        lens.committed = 1
        lens.committedAtDragStart = 0
        let r = lens.cancelDrag(selected: 1, optionCount: 2, gestureActive: true)
        #expect(r.target == 0 && r.restore && lens.committed == 0)
        #expect(lens.rejected && !lens.dragging && !lens.lifted && lens.committedAtDragStart == nil)
        // The gesture already ended (reset): nothing may stay rejected for the next gesture.
        var ended = KineticLensState()
        ended.dragging = true
        ended.committedAtDragStart = 0
        _ = ended.cancelDrag(selected: 0, optionCount: 2, gestureActive: false)
        #expect(!ended.rejected)
    }

    /// C3 item 13: Left and Right start from the focused segment when Tab focused one that is not selected.
    @Test func arrowKeysStartFromTheFocusedSegment() {
        var lens = KineticLensState()
        lens.committed = 0   // Ring selected
        let enabled = [0, 1]
        let origin = lens.keyOrigin(focused: 1, selected: 0, enabled: enabled)   // Spectrum focused
        #expect(origin == 1)
        #expect(Motion.keyTarget(.left, committed: origin, enabled: enabled) == 0)   // moves focus to Ring
        #expect(lens.keyOrigin(focused: nil, selected: 0, enabled: enabled) == 0)
        #expect(lens.keyOrigin(focused: 1, selected: 0, enabled: [0]) == 0)   // a disabled focus does not count
    }
}
