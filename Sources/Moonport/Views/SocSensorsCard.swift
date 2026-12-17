// Views/SocSensorsCard.swift
// The chip sensor tier uses markers on a display scale, while the
// independent component tier shows the actual temperatures.
import SwiftUI

@MainActor
struct SocSensorsCard: View {
    let model: AppModel
    var width: CGFloat = 1150
    /// The end of the bar axis (°C): a round number for the bar axis, not a norm or warning threshold. A reading above it
    /// shows a full bar and its true figure. Bars are value / this, clamped to 0...1.
    static let scaleMaxCelsius: Double = 100
    /// label 19 + 2 + figure 25 + 8 + bar 5.
    static let cellHeight: CGFloat = 59
    /// Space above and below the hairline.
    static let rowGap: CGFloat = 16
    /// Two rows: 59 + 16 + 1 + 16 + 59 = 151.
    static let twoRowBodyHeight: CGFloat = cellHeight + rowGap + 1 + rowGap + cellHeight
    /// The body height of a state: full while collecting or unavailable and with both rows, one row otherwise.
    static func bodyHeight(for state: SensorsState) -> CGFloat {
        guard case .rows(let readings) = state else { return bodyHeight(for: nil) }
        return bodyHeight(for: SocSensorsModel.cardRows(readings))
    }
    /// `nil` = not `.rows`: full height.
    static func bodyHeight(for rows: SocSensorsModel.CardRows?) -> CGFloat {
        guard let rows else { return twoRowBodyHeight }
        return rows.chip.isEmpty || rows.other.isEmpty ? cellHeight : twoRowBodyHeight
    }
    /// Bar colour by kind, never by value: core kinds as the CPU cores card, GPU lime, the other parts the calm grey.
    static func barColor(_ kind: SensorKind) -> Color {
        if let hue = SocSensorsModel.coreHueIndex(kind) { return SocCoresCard.hue(hue) }
        return kind == .gpu ? DS3.s6 : DS3.s4
    }

    static func nextHeight(latched: Bool, isRows: Bool, target: CGFloat, committed: CGFloat?) -> (height: CGFloat?, latched: Bool) {
        if !latched && isRows { return (target, true) }
        if latched && target > (committed ?? 0) { return (target, true) }
        return (committed, latched)
    }

    @Environment(\.macDisplay) private var macDisplay

    @MainActor static func readings(_ model: AppModel)
        -> (state: SensorsState, tiers: SocSensorsModel.PresentationRows?, superGroup: Bool) {
        let state = model.socLive.sensors
        let groupNames = model.socLive.coreSlots?.map(\.group.name) ?? []
        let tiers: SocSensorsModel.PresentationRows? = if case .rows(let readings) = state {
            SocSensorsModel.presentationRows(readings, verifiedGroupNames: model.socFixtureHasCombinedCPU ? [] : groupNames,
                                             gpuIsIdle: model.socGPUIsExplicitlyIdle)
        } else { nil }
        return (state, tiers, groupNames.contains("Super"))
    }

    private var currentReadings: (state: SensorsState, tiers: SocSensorsModel.PresentationRows?, superGroup: Bool) {
        macDisplay.access?("sensors", macDisplay.held)
        if macDisplay.held { return macDisplay.values?.sensors ?? (.notYet, nil, false) }
        let readings = Self.readings(model)
        macDisplay.values?.sensors = readings
        return readings
    }

    var body: some View {
        let (state, tiers, hasSuper) = currentReadings
        let hasPrimary = tiers?.chip.isEmpty == false
        SocCard(title: L.socSensorsTitle, caption: hasPrimary ? L.socSensorPrimaryCaption : nil, trailing: {
            if hasPrimary {
                Text("0–100 °C").font(.system(size: 12.5)).foregroundStyle(DS3.muted).monospacedDigit()
                    .socHelp(L.socSensorRange, active: !macDisplay.held)
            }
        }) {
            switch state {
            case .notYet:
                SocWait().frame(height: 104)
            case .unavailable:
                Text(L.socSensorsUnavailable).font(.system(size: 13)).foregroundStyle(DS3.muted)
                    .multilineTextAlignment(.center).frame(maxWidth: .infinity, minHeight: 104)
            case .rows:
                if let tiers { readings(tiers, hasSuper: hasSuper) }
            }
        }
    }

    private func readings(_ tiers: SocSensorsModel.PresentationRows, hasSuper: Bool) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            if !tiers.chip.isEmpty {
                SocDividedColumns(count: tiers.chip.count, spacing: width < 1100 ? 30 : 44) {
                    ForEach(tiers.chip) { row in
                        SocSensorReading(row: row, primary: true, compact: width < 1040 || tiers.chip.count >= 4,
                                         stacked: tiers.chip.count >= 4 && width < 1100)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(L.socSensorChip)
                .accessibilityHint(hasSuper ? "\(L.socSensorRange) \(L.socSensorNoSuper)" : L.socSensorRange)
                .socHelp(hasSuper ? L.socSensorNoSuper : L.socSensorRange, active: !macDisplay.held)
            }
            if !tiers.other.isEmpty {
                SocDividedColumns(count: tiers.other.count, spacing: width < 925 ? 20 : width < 1100 ? 24 : 34) {
                    ForEach(tiers.other) { row in
                        SocSensorReading(row: row, primary: false, compact: width < 925)
                    }
                }
                .padding(.vertical, 11).padding(.horizontal, width < 1100 ? 12 : 15)
                .background(DS3.row, in: RoundedRectangle(cornerRadius: 16))
                .accessibilityElement(children: .contain)
                .accessibilityLabel(L.socSensorOthers)
            }
        }
    }
}

private struct SocSensorReading: View {
    let row: SocSensorsModel.PresentationRow
    let primary: Bool
    let compact: Bool
    var stacked = false
    @Environment(\.macDisplay) private var macDisplay

    var body: some View {
        let fullName = SocSensorsModel.presentationName(row.id)
        let name: String = switch row.id {
        case .performance: L.socCoreTypePerformance
        case .efficiency: L.socCoreTypeEfficiency
        default: fullName
        }
        let value = row.celsius.map(String.init) ?? (row.isIdle ? L.socSensorIdle : "—")
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: compact ? 5 : 10))
        let help: String
        if row.celsius == nil {
            if row.isIdle {
                help = L.socSensorGPUIdle
            } else {
                help = row.id == .gpu ? L.socSensorGPUUnavailable : L.socSensorNoReading
            }
        } else {
            help = primary ? "\(fullName) · 0–100 °C. \(L.socSensorRange)" : fullName
        }
        return VStack(alignment: .leading, spacing: 4) {
            layout {
                Text(name).font(.system(size: primary ? (compact ? 14 : 14.5) : (compact ? 12.5 : 13),
                                        weight: primary ? .bold : .medium))
                    .foregroundStyle(DS3.inkSoft).tracking(primary ? -0.1 : 0).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(value).font(.system(size: row.celsius == nil ? 13 : primary ? (compact ? 24 : 26) : 16,
                                             weight: row.celsius == nil ? .medium : primary ? .heavy : .bold))
                        .tracking(primary && row.celsius != nil ? -0.78 : 0).monospacedDigit()
                        .foregroundStyle(row.celsius == nil ? DS3.muted : DS3.ink)
                    if row.celsius != nil { Text("°C").font(.system(size: 14, weight: .semibold)).foregroundStyle(DS3.muted) }
                }
                .lineLimit(1).fixedSize(horizontal: true, vertical: false)
            }
            .frame(minHeight: primary ? 26 : 21)
            if primary {
                SocMarkerRail(fraction: SocSensorsModel.fraction(row.celsius, scaleMax: SocSensorsCard.scaleMaxCelsius),
                              color: color, midpoint: true)
                    .accessibilityIdentifier("soc-sensor-bar")
            }
        }
        .focusable(row.celsius == nil)
        .socHelp(help, active: !macDisplay.held)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(fullName), \(value)\(row.celsius == nil ? "" : " °C")")
        .accessibilityHint(help)
    }

    private var color: Color {
        switch row.id {
        case .performance, .cpu: return DS3.s1
        case .efficiency: return DS3.s8
        case .gpu: return DS3.s6
        default: return DS3.s4
        }
    }
}

struct SocMarkerRail: View {
    let fraction: Double?
    let color: Color
    let midpoint: Bool
    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.ds3ContrastOverride) private var contrastOverride
    private var contrast: ColorSchemeContrast { contrastOverride ?? systemContrast }
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.socReducedMotion) private var fixtureMotion
    @Environment(\.socEffectsVisible) private var effectsVisible
    @Environment(\.socFrozen) private var frozen

    var body: some View {
        Capsule().fill(DS3.track).frame(height: 5)
            .overlay {
                if midpoint { Rectangle().fill(DS3.lineStrong).frame(width: 1, height: 7) }
            }
            .overlay {
                if let fraction {
                    GeometryReader { geometry in
                        Circle().fill(color).frame(width: 8, height: 8)
                            .overlay {
                                Circle().strokeBorder(DS3.ink.opacity(contrast == .increased ? 1 : scheme == .dark ? 0.38 : 0.46),
                                                      lineWidth: contrast == .increased || scheme == .light ? 1 : 0.75)
                            }
                            .background { Circle().fill(DS3.glassStrong).frame(width: 11, height: 11) }
                            .position(x: 0, y: geometry.size.height / 2)
                            .offset(x: geometry.size.width * fraction)
                            .animation(reduceMotion || fixtureMotion || !effectsVisible || frozen ? nil : SocMotion.data,
                                       value: fraction)
                    }
                }
            }
            .frame(height: 9)
            .accessibilityHidden(true)
    }
}
