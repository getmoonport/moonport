// Views/SocSensorsCard.swift
// SENSORS-CARD-DESIGN: port of the Claude Design Sensors card. One surface: chip row, hairline, other-parts row; cells =
// label, figure, `BarFillLayer` bar on a shared 0–100 °C axis. The height comes from the state only: it shrinks at most
// once, on the first reading, and may grow later so the content never overflows (DECISIONS 2). Colours come from the CPU cores card, never by value, no orange. No tick-driven
// value-driven `animation` modifier (`BarFillLayer` header, `gpu-per-frame`); nothing measured and fed back
// (`no-measured-size-feedback`); reads only while the SoC page is shown (`no-unseen-work`).

import SwiftUI

@MainActor
struct SocSensorsCard: View {
    let model: AppModel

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

    /// The height decision: the first transition into `.rows` commits its target and latches (`.notYet` and `.unavailable`
    /// keep the full height before that). After the latch the height only grows, so content is never taller than the body.
    /// `committed` nil = not seeded yet.
    static func nextHeight(latched: Bool, isRows: Bool, target: CGFloat, committed: CGFloat?) -> (height: CGFloat?, latched: Bool) {
        if !latched && isRows { return (target, true) }
        if latched && target > (committed ?? 0) { return (target, true) }
        return (committed, latched)
    }
    private struct HeightKey: Equatable { let isRows: Bool; let target: CGFloat }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var committedHeight: CGFloat? = nil
    @State private var heightLatched = false

    var body: some View {
        let state = model.socLive.sensors
        let rows: SocSensorsModel.CardRows? = {
            if case .rows(let readings) = state { return SocSensorsModel.cardRows(readings) }
            return nil
        }()
        let target = Self.bodyHeight(for: rows)
        let key = HeightKey(isRows: rows != nil, target: target)
        DS3Card(title: L.socSensorsTitle, caption: L.socSensorsCaption) {
            content(state, rows: rows)
                .frame(maxWidth: .infinity)
                // Never shorter than the content: a grow shows at once (no animation, so taller content never
                // overlaps its neighbours mid-glide); only the first-reading shrink glides.
                .frame(height: max(committedHeight ?? target, target))   // content centred vertically
                .onAppear {
                    guard committedHeight == nil else { return }
                    committedHeight = target
                    heightLatched = key.isRows
                }
                .onChange(of: key) { _, new in
                    let next = Self.nextHeight(latched: heightLatched, isRows: new.isRows,
                                               target: new.target, committed: committedHeight)
                    heightLatched = next.latched
                    guard next.height != committedHeight else { return }
                    // A grow is already on screen through the `max` in the frame: commit it without animation.
                    if reduceMotion || (next.height ?? 0) > (committedHeight ?? 0) { committedHeight = next.height; return }
                    withAnimation(.timingCurve(0.22, 0.61, 0.36, 1, duration: 0.45)) { committedHeight = next.height }
                }
        }
    }

    @ViewBuilder private func content(_ state: SensorsState, rows: SocSensorsModel.CardRows?) -> some View {
        switch state {
        case .notYet:
            SectionWait(text: L.commonCollectingData)
        case .unavailable:
            Text(L.socSensorsUnavailable)
                .font(.system(size: 13.5)).foregroundStyle(DS3.muted)
                .multilineTextAlignment(.center).padding(.horizontal, 14)
                .frame(maxWidth: .infinity)
        case .rows:
            let rows = rows ?? SocSensorsModel.CardRows(chip: [], other: [])
            VStack(spacing: 0) {
                if !rows.chip.isEmpty { row(rows.chip, columns: rows.chipColumns) }
                if !rows.chip.isEmpty && !rows.other.isEmpty {
                    Rectangle().fill(DS3.line).frame(height: 1).padding(.vertical, Self.rowGap)
                }
                if !rows.other.isEmpty { row(rows.other, columns: SocSensorsModel.otherColumns) }
            }
        }
    }

    private func row(_ cells: [SocSensorsModel.Cell], columns: Int) -> some View {
        EqualColumnsLayout(columns: columns, spacing: 16) {
            ForEach(cells, id: \.kind) { cell in
                SocSensorCell(cell: cell, color: Self.barColor(cell.kind))
            }
        }
    }
}

/// One sensor: label, figure with a separate unit, a 5 pt bar on the shared axis. Not interactive: no hover fill; a tip
/// only when there is no value.
struct SocSensorCell: View {
    let cell: SocSensorsModel.Cell
    let color: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The last fraction shown, kept while the value is missing so the fill hides by opacity without moving (D7).
    @State private var shownFraction: Double

    init(cell: SocSensorsModel.Cell, color: Color) {
        self.cell = cell
        self.color = color
        _shownFraction = State(initialValue: SocSensorsModel.fraction(cell.celsius, scaleMax: SocSensorsCard.scaleMaxCelsius) ?? 0)
    }

    var body: some View {
        let fraction = SocSensorsModel.fraction(cell.celsius, scaleMax: SocSensorsCard.scaleMaxCelsius)
        VStack(alignment: .leading, spacing: 0) {
            Text(cell.name)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(DS3.inkSoft)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, minHeight: 19, maxHeight: 19, alignment: .bottomLeading)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(cell.figure)
                    .font(.system(size: 17, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(cell.hasValue ? DS3.ink : DS3.muted)
                if cell.hasValue {
                    Text("°C")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DS3.muted)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: 25, maxHeight: 25, alignment: .leading)
            .padding(.top, 2)
            Capsule().fill(DS3.track)
                .frame(height: 5)
                .overlay {
                    BarFillLayer(spans: [BarSpan(key: "sensor", fraction: CGFloat(fraction ?? shownFraction), color: color,
                                                 dim: cell.hasValue ? 1 : 0)],
                                 layout: .single(minWidth: 0, cornerRadius: nil),
                                 animated: !reduceMotion)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityIdentifier("soc-sensor-bar")
                }
                .padding(.top, 8)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, minHeight: SocSensorsCard.cellHeight, maxHeight: SocSensorsCard.cellHeight, alignment: .topLeading)
        .onChange(of: fraction) { _, new in if let new { shownFraction = new } }
        .hoverTip(cell.noValueHelp ?? "")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(cell.accessibilityText)
        .accessibilityAddTraits(.isStaticText)
    }
}
