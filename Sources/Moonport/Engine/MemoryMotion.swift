// Engine/MemoryMotion.swift
// MEMORY-PAGE-DESIGN S3: pure motion math of the Memory overview: the ring tick (analytic presented slots and the
// keyframe samples), and the Ring <-> Spectrum transition (layer opacity/offset and the viewport height). Values are
// the Memory lab's (`ringTickDelta`, `replaceGraphLayer`).
import CoreGraphics
import Foundation

/// The ring tick works on slot vectors (`MemoryRingGeometry.slots`, radians), never on raw fractions: the slot rule
/// (minimum slot, growth taken from the largest part) is discontinuous in the fractions, so the gate, the glide and the
/// presented state all read the angles that are drawn (B1.2). Slots of two fraction sets blend linearly, so a part
/// going to or from zero grows from or shrinks to a zero angle at its position, and the ring closes at every sample.
enum MemoryRingMotion {
    static let duration = 0.45, intervals = 30   // 31 keyframe values

    /// Largest pointwise or cumulative (boundary) change of the slot angles, in display points on the ring's mid radius
    /// (reference 248 frame scaled to `frameWidth`). A tick under 1 pt snaps.
    static func displayDelta(from: [Double], to: [Double], frameWidth: CGFloat) -> CGFloat {
        var cumFrom = 0.0, cumTo = 0.0, worst = 0.0
        for i in 0..<max(from.count, to.count) {
            let a = i < from.count ? from[i] : 0, b = i < to.count ? to[i] : 0
            cumFrom += a; cumTo += b
            worst = max(worst, abs(b - a), abs(cumTo - cumFrom))
        }
        return CGFloat(worst * Double(frameWidth) / Double(MemoryRingGeometry.size) * MemoryRingGeometry.mid)
    }

    private static func blend(from: [Double], to: [Double], u: Double) -> [Double] {
        (0..<max(from.count, to.count)).map { i in
            let a = i < from.count ? from[i] : 0, b = i < to.count ? to[i] : 0
            return max(0, a + (b - a) * u)
        }
    }

    /// The slots on screen `elapsed` seconds into a tick from `from` to `to`.
    static func presented(from: [Double], to: [Double], elapsed: Double) -> [Double] {
        blend(from: from, to: to, u: CubicBezierCurve.tick.value(at: elapsed / duration))
    }

    /// 31 slot vectors sampled at uniform time from the eased tick: first == from, last == to.
    static func keyframeSlots(from: [Double], to: [Double]) -> [[Double]] {
        (0...intervals).map { k in
            switch k {
            case 0: return from
            case intervals: return to
            default: return blend(from: from, to: to, u: CubicBezierCurve.tick.value(at: Double(k) / Double(intervals)))
            }
        }
    }
}

struct MemoryGraphLayerState: Equatable {
    var mode: MemoryGraphMode
    var opacity: Double
    var offset: CGFloat
}

enum MemoryGraphTransitionMotion {
    struct Timing: Equatable { var exitDelay, entryDelay, entryDuration, release, total: Double }

    static let exitDuration = 0.175, viewportDuration = 0.45, growPoint = 0.13

    static func timing(grow: Bool, returning: Bool, outgoingVisible: Bool) -> Timing {
        let exitDelay = grow ? 0.085 : 0
        let entryDelay = grow ? growPoint : (returning ? 0 : 0.04)
        let entryDuration = grow ? 0.32 : 0.33
        let release = outgoingVisible ? exitDelay + exitDuration : 0
        let total = max(exitDelay + exitDuration, entryDelay + entryDuration, viewportDuration)
        return Timing(exitDelay: exitDelay, entryDelay: entryDelay, entryDuration: entryDuration, release: release,
                      total: total)
    }

    /// Fade the old graph from its presented values to opacity 0 and offset -4.
    static func outgoing(_ s: MemoryGraphLayerState, elapsed: Double, _ t: Timing) -> (opacity: Double, offset: CGFloat) {
        guard elapsed > t.exitDelay else { return (s.opacity, s.offset) }
        let v = CubicBezierCurve.canvasOut.value(at: (elapsed - t.exitDelay) / exitDuration)
        return (s.opacity * (1 - v), s.offset + (-4 - s.offset) * CGFloat(v))
    }

    /// Bring the new graph from its start values to opacity 1 and offset 0.
    static func incoming(_ s: MemoryGraphLayerState, elapsed: Double, _ t: Timing) -> (opacity: Double, offset: CGFloat) {
        guard elapsed > t.entryDelay else { return (s.opacity, s.offset) }
        let v = CubicBezierCurve.canvasOut.value(at: (elapsed - t.entryDelay) / t.entryDuration)
        return (s.opacity + (1 - s.opacity) * v, s.offset * CGFloat(1 - v))
    }

    /// Height of the graph viewport: from -> room (when growing, at 0.13 s) -> hold room until `release` -> to at 0.45 s,
    /// each segment eased with the viewport curve.
    static func viewportHeight(from: CGFloat, room: CGFloat, to: CGFloat, grow: Bool, release: Double,
                               elapsed: Double) -> CGFloat {
        if abs(room - from) < 1 && abs(room - to) < 1 { return to }
        if elapsed >= viewportDuration { return to }
        var keys: [(t: Double, h: CGFloat)] = [(0, from)]
        if grow { keys.append((growPoint, room)) }
        if release > (grow ? growPoint : 0) && room > to { keys.append((release, room)) }
        keys.append((viewportDuration, to))
        guard elapsed > 0 else { return from }
        for i in 1..<keys.count where elapsed <= keys[i].t {
            let a = keys[i - 1], b = keys[i]
            let u = CubicBezierCurve.viewport.value(at: (elapsed - a.t) / (b.t - a.t))
            return a.h + (b.h - a.h) * CGFloat(u)
        }
        return to
    }
}
