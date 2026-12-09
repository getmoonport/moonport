// Engine/MemoryOverviewMetrics.swift
// MEMORY-PAGE-DESIGN S2: the fluid lane widths of the Memory overview (v34 formulas) and the ranking grid columns.
// Pure arithmetic; the views feed it only the width their parent proposes (`no-measured-size-feedback`).
import CoreGraphics

struct MemoryOverviewMetrics: Equatable {
    var content, gap, headLeft, headRight, fieldInner, ringLane, legendLane, ringFrame: CGFloat
    var spectrumInspectorLeft, auxLane, spectrumLane, spectrumBarWidth: CGFloat

    private static func clamp(_ lo: CGFloat, _ v: CGFloat, _ hi: CGFloat) -> CGFloat { min(max(v, lo), hi) }
    private static func finite(_ v: CGFloat) -> CGFloat { v.isFinite ? max(v, 0) : 0 }

    /// `c` = content width = card width − 44.
    static func forContent(_ c: CGFloat) -> MemoryOverviewMetrics {
        let c = finite(c)
        let gap = clamp(12, 0.016 * c - 0.8, 16)
        let headLeft = (c - gap) * 1.25 / 2.25
        let headRight = (c - gap) / 2.25
        let inner = c - 2 * gap
        let avail = inner - gap
        let ringLane = max(195, avail * 0.85 / 2.45)
        let legendLane = avail - ringLane
        let ringFrame = min(ringLane, clamp(223, 0.1 * c + 143, 248))
        let spectrumLane = (inner - 38 - 40) / 6
        return MemoryOverviewMetrics(
            content: c, gap: gap, headLeft: headLeft, headRight: headRight, fieldInner: inner, ringLane: ringLane,
            legendLane: legendLane, ringFrame: ringFrame, spectrumInspectorLeft: (inner - gap) * 0.85 / 2.35,
            auxLane: (c - 3 * gap) / 4, spectrumLane: spectrumLane, spectrumBarWidth: min(0.58 * spectrumLane, 64))
    }

    /// From the field's inner width `i`: exact inverse of `fieldInner`.
    static func forFieldInner(_ i: CGFloat) -> MemoryOverviewMetrics {
        let i = finite(i)
        let gap = clamp(12, (0.016 * i - 0.8) / 0.968, 16)
        return forContent(i + 2 * gap)
    }

    /// From the heading's left lane hl: gap = clamp(12, (0.0288·hl − 0.8)/0.984, 16), C = 1.8·hl + gap.
    static func forHeadingLeft(_ hl: CGFloat) -> MemoryOverviewMetrics {
        let hl = finite(hl)
        let gap = clamp(12, (0.0288 * hl - 0.8) / 0.984, 16)
        return forContent(1.8 * hl + gap)
    }
}

enum MemoryRankColumns {
    static let mins: [CGFloat] = [158, 90, 55, 85]
    static let weights: [CGFloat] = [1.18, 1.96, 0.40, 0.50]
    static let gap: CGFloat = 12

    /// CSS fr algorithm: fr = free / Σweights over the unfrozen tracks; a track below its min is frozen at its min
    /// and the rest is solved again. `available` is the width of the four tracks without the three gaps.
    static func widths(available: CGFloat) -> [CGFloat] {
        let avail = available.isFinite ? max(available, 0) : 0
        var frozen = [Bool](repeating: false, count: mins.count)
        var out = mins
        while true {
            let free = avail - zip(mins, frozen).filter { $0.1 }.reduce(0) { $0 + $1.0 }
            let sum = zip(weights, frozen).filter { !$0.1 }.reduce(0) { $0 + $1.0 }
            guard sum > 0 else { return out }
            let fr = max(free, 0) / sum
            var changed = false
            for i in mins.indices where !frozen[i] {
                if fr * weights[i] < mins[i] { frozen[i] = true; changed = true }
            }
            if !changed {
                for i in mins.indices where !frozen[i] { out[i] = fr * weights[i] }
                return out
            }
        }
    }
}
