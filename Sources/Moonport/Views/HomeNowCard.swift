// Views/HomeNowCard.swift
// REDESIGN-HOME (stage C): the Now card of Home — live CPU / Memory / Storage / Battery cells
// (02-home.md §2, 00-shared §4.6/§4.7). The cells come from `HomeModel.nowCells`; this file only draws them.
// Cells sit in a non-lazy `EqualColumnsLayout` so a column change keeps their identity and animates their frames
// (RESIZE-MOTION); `live-list-identity` still holds (non-lazy).

import SwiftUI
import AppKit

struct HomeNowCard: View {
    let model: AppModel
    let router: NavigationRouter
    let tier: WidthTier
    /// `false` only in the offscreen visual harness (see `homeEntrance`).
    var animatesEntrance = true
    var socFocus: FocusState<SocHomeReturn.Origin?>.Binding? = nil
    var socAccessibilityFocus: AccessibilityFocusState<SocHomeReturn.Origin?>.Binding? = nil
    var socActive = true
    var socReadingsVisible = true
    @State private var lastSoc: HomeNowCell?
    @Environment(\.macDisplay) private var macDisplay

    @MainActor static func readings(_ model: AppModel) -> (input: HomeInput, pressure: MemoryPressureLevel?, gpu: Int?, interval: Int) {
        (HomeInput.make(model), model.memPressure, model.gpuUtil, model.settings.fastIntervalSeconds)
    }

    var body: some View {
        let readings = currentReadings
        if let readings {
            now(readings.input, pressure: readings.pressure, gpu: readings.gpu, interval: readings.interval)
        }
    }

    private var currentReadings: (input: HomeInput, pressure: MemoryPressureLevel?, gpu: Int?, interval: Int)? {
        macDisplay.access?("now", macDisplay.held)
        if macDisplay.held { return macDisplay.values?.home }
        let readings = socReadingsVisible ? Self.readings(model)
            : (HomeInput.make(model, includeSoc: false), model.memPressure, nil, model.settings.fastIntervalSeconds)
        macDisplay.values?.home = readings
        return readings
    }

    private func now(_ input: HomeInput, pressure: MemoryPressureLevel?, gpu: Int?, interval: Int) -> some View {
        let hasBattery = input.hasBattery
        let short = hasBattery && tier.isMid
        let narrow = tier.isNarrow
        let columns = hasBattery ? (narrow ? 2 : 4) : 3
        let tasks = HomeModel.tasks(input.assessment, report: input.report, disk: input.disk, battery: input.battery)
        let cells = HomeModel.nowCells(input, tasks: tasks, memPressure: pressure, socTempC: input.socTempC, thermal: input.thermal,
                                       gpuUtil: gpu, cpu: input.cpu,
                                       cpuHigh: input.socWarningMinutes != nil,
                                       short: short, narrow: narrow)
        return DS3Card(title: L.commonNow, caption: L.homeEverySeconds(interval)) {
            EqualColumnsLayout(columns: columns, spacing: 8) {
                ForEach(cells) { cell in
                    if macDisplay.held {
                        HomeNowCellBody(cell: cell, compactSoc: short, socActive: false)
                    } else if cell.kind == .cpu {
                        Group {
                            if socActive {
                                HomeNowCellView(cell: cell, compactSoc: short) {
                                    router.openSocFromHome(.now, keyboard: NSApp.currentEvent?.type == .keyDown)
                                }
                                .homeSocFocus(.now, focus: socFocus, accessibility: socAccessibilityFocus)
                            } else {
                                HomeNowCellBody(cell: socReadingsVisible ? cell : lastSoc ?? cell,
                                                compactSoc: short, socActive: false)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                        .onChange(of: socReadingsVisible ? cell : nil, initial: true) { _, cell in
                            if let cell { lastSoc = cell }
                        }
                    } else {
                        HomeNowCellView(cell: cell) { router.navigate(to: cell.destination) }
                    }
                }
            }
        }
        .homeEntrance(delay: 0.12, enabled: animatesEntrance)
    }
}

struct HomeNowCellView: View {
    let cell: HomeNowCell
    var compactSoc = false
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HomeNowCellBody(cell: cell, compactSoc: compactSoc).equatable()
                .contentShape(Rectangle())
        }
        .homeEntryPress(soc: cell.kind == .cpu)
        .accessibilityLabel(cell.accessibilityText)
        .accessibilityIdentifier("home-now-\(cell.kind.rawValue)")
    }
}

private struct HomeNowCellBody: View, Equatable {
    let cell: HomeNowCell
    let compactSoc: Bool
    var socActive = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.socReducedMotion) private var fixtureMotion
    @Environment(\.socFrozen) private var frozen
    @State private var effectsVisible = true

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.cell == rhs.cell && lhs.compactSoc == rhs.compactSoc && lhs.socActive == rhs.socActive
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            labelRow
            if cell.figures.isEmpty {
                valueRow
                visual.frame(height: 40)
            } else {
                if socActive {
                    figures.frame(maxHeight: .infinity)
                        .onScrollVisibilityChange(threshold: 0.001) { effectsVisible = $0 }
                } else {
                    figures.frame(maxHeight: .infinity)
                }
            }
            if !cell.foot.isEmpty {
                Text(cell.foot)
                    .font(.system(size: 12.5))
                    .foregroundStyle(DS3.muted)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(cell.foot)
            }
        }
        .padding(.vertical, 16)
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(HomeNowTint(tone: cell.tone, kind: cell.kind, high: cell.warningMinutes != nil))
    }

    /// GPU-UTILIZATION: the SoC cell's two figures. Kicker over value over a 6 pt bar (SOC-DETAILS 4.2, design 7.13),
    /// two equal columns centered in the space below the title (the Now card's
    /// EqualColumnsLayout proposes the row height to every cell). The bar is a `BarFillLayer`, one Core Animation commit
    /// per tick (`gpu-per-frame`).
    private var figures: some View {
        EqualColumnsLayout(columns: 2, spacing: compactSoc ? 15 : 25) {
            ForEach(Array(cell.figures.enumerated()), id: \.offset) { index, f in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 3) {
                        Text(f.kicker)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(DS3.muted)
                        if index == 0, let minutes = cell.warningMinutes {
                            HStack(spacing: 1) {
                                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 15))
                                Text(L.socMinuteCue(minutes)).font(.system(size: 12.5, weight: .semibold)).monospacedDigit()
                            }
                        }
                    }
                    .foregroundStyle(DS3.amberInk)
                    .lineLimit(1)
                    Text(f.value)
                        .font(.system(size: compactSoc ? 26 : 28, weight: .heavy))
                        .tracking(-0.78)
                        .monospacedDigit()
                        .foregroundStyle(f.dimmed ? DS3.muted : DS3.ink)
                        .lineLimit(1)
                        .padding(.bottom, 2)
                    Capsule().fill(DS3.track)
                        .frame(height: 6)
                        .overlay {
                            if socActive {
                                BarFillLayer(spans: [BarSpan(key: "fill", fraction: CGFloat(f.fraction), color: homeSeriesColor(f.bar))],
                                             layout: .single(minWidth: 0, cornerRadius: nil),
                                             animated: effectsVisible && !reduceMotion && !fixtureMotion && !frozen,
                                             storageStyle: true)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            } else {
                                GeometryReader { geometry in
                                    Capsule().fill(homeSeriesColor(f.bar)).frame(width: geometry.size.width * CGFloat(f.fraction))
                                }
                            }
                        }
                        .opacity(f.dimmed ? 0.5 : 1)
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .overlay { Rectangle().fill(DS3.line).frame(width: 1).padding(.vertical, 2).accessibilityHidden(true) }
    }

    private var labelColor: Color {
        if cell.kind == .cpu { return DS3.accentInk }
        switch cell.tone {
        case .amber: return DS3.amberInk
        case .hot: return DS3.hotInk
        default: return DS3.inkSoft
        }
    }

    private var labelRow: some View {
        HStack(spacing: 8) {
            Text(cell.label)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(labelColor)
                .lineLimit(1)
                .help(cell.label)
            Spacer(minLength: 4)
            if let text = cell.chipText, let tone = cell.chipTone, cell.kind == .cpu, let gauge = cell.chipGauge {
                socChip(text, tone: tone, gauge: gauge)
            } else if cell.kind == .cpu {
                Text("—").foregroundStyle(DS3.muted).help(L.socTemperatureUnavailable)
            } else if let text = cell.chipText, let tone = cell.chipTone {
                Text(text)
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(tone.ink)
                    .lineLimit(1)
                    .padding(.vertical, 3)
                    .padding(.horizontal, 9)
                    .ds3TintPanel(tone.base, from: 0.16, to: 0.16, ring: 0.45, cornerRadius: 999)
                    .help(text)
            }
        }
        .frame(minHeight: cell.kind == .cpu ? 24 : nil)
    }

    /// SOC-DETAILS 4.2 (design 7.13): height 24, padding 0 x 10, gauge + value 13 / 700. Calm is a field well with a
    /// 1 pt line ring, warm / hot a tint panel with a 0.5 pt 45 % ring.
    @ViewBuilder
    private func socChip(_ text: String, tone: HomeTone, gauge: HomeChipGauge) -> some View {
        let attention = tone == .amber || tone == .hot
        let chip = HStack(spacing: 8) {
            SocTemperatureGauge(zone: gauge.zone, markerX: gauge.markerX, width: 30)
            Text(text)
                .font(.system(size: 13, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(attention ? tone.ink : DS3.ink)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background {
            if attention {
                Color.clear.ds3TintPanel(tone.base, from: 0.26, to: 0.11, ring: 0.45, cornerRadius: 999)
            } else {
                Capsule().fill(DS3.field).ds3InsetRims(Capsule(), ring: DS3.line, ringWidth: 1)
            }
        }
        if socActive { chip.hoverTip(L.socTemperatureHelp) } else { chip }
    }

    private var valueRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(cell.big)
                .font(.system(size: 26, weight: .heavy))
                .tracking(-0.78)
                .monospacedDigit()
                .foregroundStyle(cell.loading ? DS3.muted : DS3.ink)
                .lineLimit(1)
            Text(cell.of)
                .font(.system(size: 13))
                .foregroundStyle(DS3.muted)
                .lineLimit(1)
                .help(cell.of)
        }
    }

    @ViewBuilder
    private var visual: some View {
        if let bar = cell.batteryBar {
            HomeBatteryBarView(bar: bar)
        } else {
            VStack(alignment: .leading, spacing: 7) {
                Spacer(minLength: 0)
                HomeStackBar(segments: cell.segments)
                legend
            }
        }
    }

    private var legend: some View {
        HStack(spacing: 8) {
            ForEach(Array(cell.legend.enumerated()), id: \.offset) { _, item in
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(homeSeriesColor(item.series))
                        .frame(width: 7, height: 7)
                    Text(item.text)
                        .font(.system(size: 12.5))
                        .foregroundStyle(DS3.muted)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Cell surface by tone (00 §1.1): neutral row fill with inset rims, amber / hot tint panels.
private struct HomeNowTint: ViewModifier {
    let tone: HomeTone
    let kind: HomeNowKind
    let high: Bool

    func body(content: Content) -> some View {
        if kind == .cpu {
            content.ds3TintPanel(high ? DS3.amber : DS3.s1, from: high ? 0.15 : 0.16, to: high ? 0.05 : 0.06,
                                 ring: high ? 0.38 : 0.36, cornerRadius: 20, top: DS3.rimMid)
        } else {
            toneBody(content)
        }
    }

    @ViewBuilder
    private func toneBody(_ content: Content) -> some View {
        switch tone {
        case .amber:
            content.ds3TintPanel(DS3.amber, from: 0.13, to: 0.04, ring: 0.34, cornerRadius: 20, top: DS3.rimMid)
        case .hot:
            content.ds3TintPanel(DS3.hot, from: 0.14, to: 0.05, ring: 0.45, cornerRadius: 20, top: DS3.rimMid)
        default:
            content
                .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(DS3.row))
                .ds3InsetRims(RoundedRectangle(cornerRadius: 20, style: .continuous), top: DS3.rimLo, ring: DS3.line)
        }
    }
}

func homeSeriesColor(_ s: HomeSeries) -> Color {
    switch s {
    case .s1: return DS3.s1
    case .s2: return DS3.s2
    case .s4: return DS3.s4
    case .s5: return DS3.s5
    case .s6: return DS3.s6
    case .sfree: return DS3.sfree
    case .track: return DS3.track
    case .green: return DS3.green
    case .amber: return DS3.amber
    case .hot: return DS3.hot
    }
}

/// Proportional segmented bar (00 §4.6). Widths are drawn inside a non-sizing overlay
/// (`no-measured-size-feedback`); no animation on segment widths.
struct HomeStackBar: View {
    let segments: [HomeNowSegment]

    var body: some View {
        Color.clear.frame(height: 10)
            .overlay {
                GeometryReader { g in
                    let total = max(segments.reduce(0) { $0 + $1.value }, 0.0001)
                    let gaps = 2 * CGFloat(max(0, segments.count - 1))
                    HStack(spacing: 2) {
                        ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(homeSeriesColor(seg.series))
                                .frame(width: max(2, (g.size.width - gaps) * seg.value / total))
                        }
                    }
                }
            }
    }
}

/// The Battery cell's visual (BATTERY-BAR-DESIGN): one continuous bar, a tick at the wear threshold and the threshold's
/// value centred under the tick. Bar and label slot match the stack bar and its legend row, so bars align across the
/// row. Tick, label and tooltip target are placed in non-sizing overlays (`no-measured-size-feedback`).
struct HomeBatteryBarView: View {
    let bar: HomeBatteryBar

    /// Moves the label right of its geometric centre: the percent sign and the side bearings leave the ink off-centre
    /// at 0. Picked by eye from rendered candidates (-0.5, 0, 0.5, 1 pt) and approved by the user.
    private static let labelOpticalOffset: CGFloat = 0.5

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Spacer(minLength: 0)
            DS3Bar(fraction: bar.fraction, height: 10, fill: AnyShapeStyle(homeSeriesColor(bar.fill)))
                .overlay {
                    GeometryReader { g in
                        RoundedRectangle(cornerRadius: 1, style: .continuous)
                            .fill(DS3.ink.opacity(0.7))
                            .frame(width: 2, height: 18)
                            .position(x: g.size.width * bar.tick, y: 5)
                    }
                }
            Color.clear.frame(height: 15).overlay {
                GeometryReader { g in
                    ZStack(alignment: Alignment(horizontal: .batteryTick, vertical: .center)) {
                        Color.clear.frame(width: g.size.width, height: 15)
                            .alignmentGuide(.batteryTick) { $0.width * bar.tick }
                        Text(bar.tickLabel)
                            .alignmentGuide(.batteryTick) { $0[HorizontalAlignment.center] }
                            .offset(x: Self.labelOpticalOffset)
                    }
                    .frame(width: g.size.width, height: 15, alignment: .leading)
                    .font(.system(size: 12.5))
                    .foregroundStyle(DS3.muted)
                    .monospacedDigit()
                    .lineLimit(1)
                }
            }
        }
        .overlay {
            // One tooltip target from the tick's top (y 4 of the 40 pt area) to the label's bottom (y 40): the 2 pt tick
            // alone is too thin to hover. `.help` stays before `.position`, which would otherwise widen it to the whole area.
            GeometryReader { g in
                Color.clear
                    .frame(width: 40, height: 36)
                    .contentShape(Rectangle())
                    .help(bar.help)
                    .position(x: g.size.width * bar.tick, y: g.size.height - 18)
            }
        }
    }
}

private extension HorizontalAlignment {
    private struct BatteryTick: AlignmentID {
        static func defaultValue(in d: ViewDimensions) -> CGFloat { d[HorizontalAlignment.center] }
    }
    /// The Battery cell's tick: its value is centred on it without measuring the text.
    static let batteryTick = HorizontalAlignment(BatteryTick.self)
}
