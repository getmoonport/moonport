// Views/BatteryPalette.swift
// BATTERY-PAGE-DESIGN D2: the Battery page's status colours (package v1 hexes, user-accepted 2026-12-09) as a
// page-local palette. No DS3 status token is edited; the app-wide token swap is its own block. Increase Contrast
// values are "Same" in the package, so there is no contrast variant.

import SwiftUI

struct BatteryPalette {
    /// Fills, main figures, lamps, the leaf.
    static let green = Color(light: Color(hex: 0x1F983F), dark: Color(hex: 0x30D158))
    /// Small text: "Normal", Low Power Mode text.
    static let greenInk = Color(light: Color(hex: 0x117331), dark: Color(hex: 0x30D158))
    static let amber = Color(light: Color(hex: 0xBE7100), dark: Color(hex: 0xFFD541))
    /// Small text: "Reduced capacity".
    static let amberInk = Color(light: Color(hex: 0x794600), dark: Color(hex: 0xFFD541))
    static let hot = Color(light: Color(hex: 0xC21924), dark: Color(hex: 0xF04438))
    /// Small text: service condition, failure text.
    static let hotInk = Color(light: Color(hex: 0x92111B), dark: Color(hex: 0xFFA097))
    /// Scale keyline and design cut.
    static let solid = Color(light: Color(hex: 0xFFFFFF), dark: Color(hex: 0x1A1A1E))

    /// Fill colour of a tone (figures, bars, lamps).
    static func fill(_ t: BatteryTone) -> Color {
        switch t {
        case .green: return green
        case .amber: return amber
        case .hot: return hot
        case .neutral: return DS3.muted
        case .accent: return DS3.accent
        }
    }

    /// Small-text colour of a tone.
    static func ink(_ t: BatteryTone) -> Color {
        switch t {
        case .green: return greenInk
        case .amber: return amberInk
        case .hot: return hotInk
        case .neutral: return DS3.inkSoft
        case .accent: return DS3.accentInk
        }
    }
}

// MARK: - Shared surface pieces of the three cards

extension View {
    /// The page's inner surface: `DS3.row` fill with a 0.5 pt `DS3.line` ring and the `rimMid` top highlight.
    func batterySurface(radius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(shape.fill(DS3.row)).ds3InsetRims(shape, top: DS3.rimMid, ring: DS3.line)
    }

    /// A 1 pt vertical divider on the leading edge (a column after the first), `DS3.line` unless given.
    func batteryLeadingDivider(_ colour: Color = DS3.line) -> some View {
        overlay(alignment: .leading) { Rectangle().fill(colour).frame(width: 1) }
    }

    /// A 1 pt horizontal border on the top edge.
    func batteryTopBorder(_ colour: Color = DS3.line) -> some View {
        overlay(alignment: .top) { Rectangle().fill(colour).frame(height: 1) }
    }
}

/// Reads the window width in a leaf only (D11): the card above never depends on `LiveWindowWidth.value`, so a resize
/// re-evaluates just the small pieces that use a width-dependent metric.
struct BatteryMetricsReader<Content: View>: View {
    let width: LiveWindowWidth
    @ViewBuilder let content: (BatteryPageMetrics) -> Content

    var body: some View { content(BatteryPageMetrics(windowWidth: width.value)) }
}

extension BatteryTone {
    /// The capsule tone of the page bar (`DS3StatusTag`).
    var tagTone: DS3Tag.Tone {
        switch self {
        case .green: return .green
        case .amber: return .amber
        case .hot: return .hot
        case .neutral: return .neutral
        case .accent: return .accent
        }
    }
}

/// R19: with Increase Contrast a 1 pt outline in `colour` is added around an action or the capacity scale.
private struct BatteryContrastOutline<S: InsettableShape>: ViewModifier {
    let shape: S
    let colour: Color
    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.ds3ContrastOverride) private var contrastOverride

    func body(content: Content) -> some View {
        content.overlay {
            if (contrastOverride ?? systemContrast) == .increased {
                shape.strokeBorder(colour, lineWidth: 1).allowsHitTesting(false)
            }
        }
    }
}

extension View {
    func batteryContrastOutline<S: InsettableShape>(_ shape: S, colour: Color = DS3.ink) -> some View {
        modifier(BatteryContrastOutline(shape: shape, colour: colour))
    }
}
