// Engine/MemoryInteraction.swift
// MEMORY-PAGE-DESIGN S3: the Memory overview's inspection state (hover, keyboard focus, pin) and the pressure-reading
// visibility rule of the page bar's status tag. Pure value logic; the views own the events.
import CoreGraphics
import Foundation

struct MemoryInspection: Equatable {
    var pin, hover, focus: MemorySegmentKey?

    /// What the card shows: a hovered type, else the focused one, else the pinned one.
    var active: MemorySegmentKey? { hover ?? focus ?? pin }

    enum Change: Equatable { case selected(MemorySegmentKey), cleared }

    /// Click, tap, Return or Space on `k`: pins it, or unpins it when it is the pin.
    mutating func togglePin(_ k: MemorySegmentKey) -> Change {
        if pin == k {
            pin = nil
            return .cleared
        }
        pin = k
        return .selected(k)
    }

    /// Esc: nil when nothing was pinned (the key then goes to the window's Back).
    mutating func clearPin() -> Change? {
        guard pin != nil else { return nil }
        pin = nil
        return .cleared
    }

    mutating func hoverEntered(_ k: MemorySegmentKey) { hover = k }

    /// A stale leave (another type was entered meanwhile) leaves the hover alone.
    mutating func hoverLeft(_ k: MemorySegmentKey) { if hover == k { hover = nil } }

    mutating func reset() { pin = nil; hover = nil; focus = nil }
}

enum MemoryPressureVisibility {
    /// Share of the block `[minY, maxY]` that lies below `barBottom`, 0...1; a block without height counts as hidden.
    static func visibleFraction(minY: CGFloat, maxY: CGFloat, barBottom: CGFloat) -> Double {
        let height = maxY - minY
        guard height > 0, height.isFinite else { return 0 }
        let visible = maxY - max(minY, barBottom)
        return Double(min(max(visible / height, 0), 1))
    }

    /// Under half of the pressure reading is visible below the bar: the status tag shows its text.
    static func isHidden(minY: CGFloat, maxY: CGFloat, barBottom: CGFloat) -> Bool {
        visibleFraction(minY: minY, maxY: maxY, barBottom: barBottom) < 0.5
    }
}
