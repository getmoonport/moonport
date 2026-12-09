// Views/MemoryPalette.swift
// MEMORY-PAGE-DESIGN S2: the v34 colour roles of the Memory overview per appearance and Increase Contrast.
// Category hues, key inks, status colours and the Increase Contrast surfaces come from the handoff table
// (user 2026-12-07: the v34 colours are accepted as the app's new palette).

import SwiftUI

private struct DS3ContrastOverrideKey: EnvironmentKey {
    static let defaultValue: ColorSchemeContrast? = nil
}

extension EnvironmentValues {
    /// Snapshot-only override of `colorSchemeContrast` (D9): nil = follow the system setting.
    var ds3ContrastOverride: ColorSchemeContrast? {
        get { self[DS3ContrastOverrideKey.self] }
        set { self[DS3ContrastOverrideKey.self] = newValue }
    }
}

struct MemoryPalette {
    let increased: Bool

    private func pick(_ light: UInt32, _ dark: UInt32, _ icLight: UInt32, _ icDark: UInt32) -> Color {
        increased ? Color(light: Color(hex: icLight), dark: Color(hex: icDark))
                  : Color(light: Color(hex: light), dark: Color(hex: dark))
    }

    func category(_ k: MemorySegmentKey) -> Color {
        switch k {
        case .active: return pick(0x0D75DC, 0x4394EC, 0x1B6FB7, 0x4B97E2)
        case .wired: return pick(0xAF4F21, 0xE44F27, 0x813B16, 0xE36226)
        case .other: return pick(0x27480E, 0xB8EA51, 0x1C300D, 0xB6EA4C)
        case .inactive: return pick(0x2B656F, 0x48D2CC, 0x1B4959, 0x2BD0C6)
        case .speculative: return pick(0xD26D07, 0xE1A05F, 0xA75811, 0xE0A566)
        case .free: return pick(0x8B8882, 0x87837F, 0x716C67, 0x8E8A83)
        }
    }

    /// Ink of a number drawn on a category fill (the Increase Contrast keys).
    func keyInk(_ k: MemorySegmentKey) -> Color {
        let white = Color(hex: 0xFFFFFF), black = Color(hex: 0x000000)
        if increased { return Color(light: white, dark: black) }
        switch k {
        case .active, .speculative, .free: return Color(light: black, dark: black)
        case .wired, .other, .inactive: return Color(light: white, dark: black)
        }
    }

    /// Pressure word, pips and the Memory bar's status tag: the v34 status colours, the same in Increase Contrast.
    func pressure(_ t: MemoryPressureTone) -> Color {
        switch t {
        case .low: return Color(light: Color(hex: 0x1F983F), dark: Color(hex: 0x30D158))
        case .medium: return Color(light: Color(hex: 0xBE7100), dark: Color(hex: 0xFFD541))
        case .high: return Color(light: Color(hex: 0xC21924), dark: Color(hex: 0xF04438))
        }
    }

    var muted: Color { increased ? Color(light: Color(hex: 0x49443D), dark: Color(hex: 0xD4CFCA)) : DS3.muted }
    var inkSoft: Color { increased ? Color(light: Color(hex: 0x302C26), dark: Color(hex: 0xDEDAD4)) : DS3.inkSoft }
    var line: Color {
        increased ? Color(light: Color(hex: 0x1F1A16).opacity(0.25), dark: Color(hex: 0xEEEAE3).opacity(0.30)) : DS3.line
    }
    var lineStrong: Color {
        increased ? Color(light: Color(hex: 0x1F1A16).opacity(0.42), dark: Color(hex: 0xEEEAE3).opacity(0.48))
                  : DS3.lineStrong
    }
    var field: Color { increased ? Color(light: Color(hex: 0xF1F0ED), dark: Color(hex: 0x232326)) : DS3.row }
    var fieldEdge: Color { increased ? lineStrong : DS3.line }
    var rankTone: Color { category(.active) }
}

extension MemorySegmentKey {
    @MainActor var label: String {
        switch self {
        case .active: return L.memoryLegendActive
        case .wired: return L.memoryLegendWired
        case .other: return L.memoryLegendOther
        case .inactive: return L.memoryLegendInactive
        case .speculative: return L.memoryLegendSpeculative
        case .free: return L.memoryLegendFree
        }
    }

    @MainActor var note: String {
        switch self {
        case .active: return L.memCategoryNoteActive
        case .wired: return L.memCategoryNoteWired
        case .other: return L.memCategoryNoteOther
        case .inactive: return L.memCategoryNoteInactive
        case .speculative: return L.memCategoryNoteSpeculative
        case .free: return L.memCategoryNoteFree
        }
    }
}
