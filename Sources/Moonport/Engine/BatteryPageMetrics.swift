// Engine/BatteryPageMetrics.swift
// BATTERY-PAGE-DESIGN D11/D12: the Battery page's width-dependent values (the mockup's `clamp(…cqw…)` in window
// width) and the pure column solver behind `BatteryColumnsLayout` (the mockup's CSS `fr` grids).
import Foundation

struct BatteryPageMetrics: Equatable {
    var chargeFont: CGFloat
    var capacityColumnGap: CGFloat
    var pdSpacing: CGFloat
    var lifeInset: CGFloat
    var passportTitlePad: CGFloat
    var passportNarrow: Bool

    init(windowWidth w: CGFloat) {
        chargeFont = Self.clamp(39, 0.044 * w, 44)
        capacityColumnGap = Self.clamp(16, 0.023 * w, 28)
        pdSpacing = Self.clamp(2, 0.028 * w - 23.2, 12)
        lifeInset = Self.clamp(13, 0.02 * w, 24)
        passportTitlePad = Self.clamp(11, 0.0165 * w, 20)
        passportNarrow = w < 1000
    }

    static func clamp(_ lo: CGFloat, _ v: CGFloat, _ hi: CGFloat) -> CGFloat { min(max(v, lo), hi) }
}

/// BATTERY-PD-ROW: the adapter's USB PD row. Every profile sits in one row (no wrap), each mark in a slot of the
/// same width with its bar on the slot's leading edge. Widths come from the profile strings only, never from layout.
enum BatteryPDRow {
    /// The "USB PD" label's leading pad, the gap on each side of the spacer between label and row, the design's mark
    /// width (the slot never gets narrower) and the mark's bar plus its spacing to the text.
    static let labelPad: CGFloat = 22, gap: CGFloat = 6, markFloor: CGFloat = 42, barAndSpacing: CGFloat = 9

    /// Slot width that holds the widest mark: the bar plus the widest text line among the profiles.
    static func slot(widestText: CGFloat) -> CGFloat { max(markFloor, barAndSpacing + widestText) }

    /// Width of `count` slots with `spacing` between them.
    static func rowWidth(count: Int, slot: CGFloat, spacing: CGFloat) -> CGFloat {
        count > 0 ? CGFloat(count) * slot + CGFloat(count - 1) * spacing : 0
    }

    /// The right column's minimum: its leading pad, the label with its pad, both gaps, all `count` slots and 2 pt slack.
    static func columnMinimum(count: Int, slot: CGFloat, label: CGFloat, spacing: CGFloat, columnPad: CGFloat) -> CGFloat {
        columnPad + labelPad + label + 2 * gap + rowWidth(count: count, slot: slot, spacing: spacing) + 2
    }
}

/// Column widths of one weighted row: `.intrinsic` is CSS `max-content`, `.fraction` is `minmax(min, weight fr)`.
enum BatteryColumns {
    enum Column: Equatable {
        case intrinsic(ideal: CGFloat)
        case fraction(weight: CGFloat, min: CGFloat)
    }

    static func widths(available: CGFloat, spacing: CGFloat, columns: [Column]) -> [CGFloat] {
        let n = columns.count
        guard n > 0 else { return [] }
        var out = [CGFloat](repeating: 0, count: n)
        var rest = available - spacing * CGFloat(n - 1)
        var pinned = [Bool](repeating: false, count: n)
        for (i, c) in columns.enumerated() {
            if case .intrinsic(let ideal) = c { out[i] = ideal; pinned[i] = true; rest -= ideal }
        }
        while true {
            var weights: CGFloat = 0
            for (i, c) in columns.enumerated() where !pinned[i] {
                if case .fraction(let w, _) = c { weights += w }
            }
            guard weights > 0 else { break }
            let fr = max(rest, 0) / weights
            var pinnedNow = false
            for (i, c) in columns.enumerated() where !pinned[i] {
                if case .fraction(let w, let minimum) = c, w * fr < minimum {
                    out[i] = minimum; pinned[i] = true; rest -= minimum; pinnedNow = true
                }
            }
            if !pinnedNow {
                for (i, c) in columns.enumerated() where !pinned[i] {
                    if case .fraction(let w, _) = c { out[i] = w * fr }
                }
                break
            }
        }
        return out
    }
}
