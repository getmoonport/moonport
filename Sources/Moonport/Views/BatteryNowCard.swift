// Views/BatteryNowCard.swift
// BATTERY-PAGE-DESIGN: the Now card: the indicator board (charge, time, battery power, adapter profile and lamps) over
// the telemetry strip (cells, pack readings, Low Power Mode), or its reading and failure states. Texts, tones and
// formats come from `BatteryLiveModel`; this file only places them. CSS font weights map to the nearest SwiftUI weight
// (550 medium, 590-680 semibold, 740-750 bold).

import SwiftUI

@MainActor
struct BatteryNowCard: View {
    let model: AppModel
    let width: LiveWindowWidth
    /// The page builds the model once per input change and passes it; nil (fixtures) builds it here.
    var page: BatteryPageModel? = nil

    var body: some View {
        let m = page ?? BatteryPageModel.make(batteryPageInput(model))
        DS3Card(title: L.batterySectionNow, caption: m.nowCaption) {
            switch m.phase {
            case .reading: Color.clear.frame(maxWidth: .infinity, minHeight: 120)
            case .failed: BatteryFailedNow(snapshot: m.snapshot, failure: m.failure)
            case .live:
                if let live = m.live { BatteryLiveNow(live: live, width: width, paused: model.isPaused) }
            }
        }
        .overlay { if case .reading = m.phase { readingStatus } }
        .batteryMotionScope(paused: model.isPaused)
    }

    /// The mockup's `.wait-status` is positioned against the whole card, so the spinner row is centred in the card (head
    /// included), not in the body under the head.
    private var readingStatus: some View {
        HStack(spacing: 10) {
            DS3Spinner(role: .track, size: 14)
            Text(L.batteryLoadingText).font(.system(size: 13.5)).foregroundStyle(DS3.muted)
        }
        .accessibilityElement(children: .combine)
        .allowsHitTesting(false)
    }
}

// MARK: - Failure

private struct BatteryFailedNow: View {
    let snapshot: [BatteryReadout]
    let failure: BatteryFailureModel?

    var body: some View {
        if let failure, !(failure.hasSaved) {
            errorLine(failure, stacked: true)
                .padding(.bottom, 8)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                if !snapshot.isEmpty { strip }
                if let failure { errorLine(failure) }
            }
        }
    }

    private var columns: [BatteryColumns.Column] { snapshot.map { _ in .fraction(weight: 1, min: 0) } }

    private var strip: some View {
        BatteryColumnsLayout(columns: columns, spacing: 14, alignment: .top) {
            ForEach(Array(snapshot.enumerated()), id: \.element.id) { i, r in
                VStack(alignment: .leading, spacing: 4) {
                    Text(r.label).font(.system(size: 13.5, weight: .medium)).foregroundStyle(DS3.inkSoft)
                        .frame(height: 18).lineLimit(1)
                    BatteryValueLine(font: 32, lineHeight: 32) {
                        Text(r.value)
                            .font(.system(size: r.id == "charge" ? 32 : 20, weight: .bold)).tracking(-0.35)
                            .foregroundStyle(DS3.ink).lineLimit(1).minimumScaleFactor(0.8)
                            .batteryLive(r.value)
                    }
                }
                .padding(.leading, i == 0 ? 0 : 14)
                .accessibilityElement(children: .combine)
            }
        }
        .batteryColumnDividers(columns, spacing: 14, at: Array(snapshot.indices.dropFirst()))
        .padding(.vertical, 12).padding(.horizontal, 16)
        .batterySurface(radius: 16)
    }

    /// The mockup's `.now-read-error`: dot, then the title and the detail as two spans. With saved data they flow on one
    /// line with a gap between them (wrapping under the title's left edge); without, they are stacked and the title is 13.5 pt.
    @ViewBuilder private func errorLine(_ f: BatteryFailureModel, stacked: Bool = false) -> some View {
        let title = Text(f.title).font(.system(size: stacked ? 13.5 : 12.5, weight: .semibold))
            .foregroundStyle(BatteryPalette.hotInk)
        let detail = Text(f.detail).font(.system(size: 12.5)).foregroundStyle(DS3.muted)
        HStack(alignment: .top, spacing: 8) {
            Circle().fill(BatteryPalette.hot).frame(width: 7, height: 7).padding(.top, 5.5)
            Group {
                if stacked {
                    VStack(alignment: .leading, spacing: 2) { title; detail }
                } else {
                    Text("\(title)\u{2002}\u{2009}\(detail)")
                }
            }
            .lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Live

private struct BatteryLiveNow: View {
    let live: BatteryLiveModel
    let width: LiveWindowWidth
    let paused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            BatteryIndicatorBoard(live: live, width: width)
            BatteryTelemetryStrip(live: live)
        }
    }
}

/// A value line as tall as the board's charge line (the mockup's `dd` carries the charge font, the smaller `span` inside it
/// shares its baseline): every label stays on the row's top line while every value, the charge included, sits on the
/// baseline of a hidden "0" at the charge font. That "0" alone sizes the line, and the content is an overlay aligned to its
/// baseline, so neither the size nor the baseline depends on the content. The content gets its ideal height (`fixedSize`):
/// proposed less than its line height (`lineHeight` is 0.95 of the font), a Text would shrink its glyphs under
/// `minimumScaleFactor`. The "0" takes the proposed width so the overlay is proposed the column's width, not the glyph's.
private struct BatteryValueLine<Content: View>: View {
    let font: CGFloat
    let lineHeight: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        Text("0").font(.system(size: font, weight: .bold)).hidden()
            .frame(height: lineHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: Alignment(horizontal: .leading, vertical: .firstTextBaseline)) {
                content.fixedSize(horizontal: false, vertical: true)
            }
    }
}

private enum BatteryBoard {
    static let spacing: CGFloat = 16
    /// Leading pad of the right column (also part of the USB PD budget below).
    static let rightPad: CGFloat = 15

    /// Uniform USB PD slot: the bar plus the widest voltage (12 pt bold, the selected weight) or current (10.5 pt) line
    /// among the profiles. Static per string (probe cache), not a measured feedback.
    @MainActor static func pdSlot(_ profiles: [BatteryPDMark]) -> CGFloat {
        let widest = profiles.reduce(CGFloat(0)) { w, p in
            max(w,
                ds3IdealWidth(key: "battery-pd-v|" + p.voltage) { Text(p.voltage).font(.system(size: 12, weight: .bold)) },
                ds3IdealWidth(key: "battery-pd-a|" + p.current) { Text(p.current).font(.system(size: 10.5)) })
        }
        return BatteryPDRow.slot(widestText: widest)
    }

    /// The right column's minimum is its content budget: the "USB PD" label and every profile the Mac reports, in one
    /// row, must fit beside each other at the narrowest window, scrollbar included (BATTERY-PD-ROW replaces B12's
    /// second row). Beyond the minimum the column keeps its weight. Static per string, not a measured feedback.
    @MainActor static func columns(live: BatteryLiveModel, metrics: BatteryPageMetrics) -> [BatteryColumns.Column] {
        var third: CGFloat = 220
        if let a = live.adapter, !a.profiles.isEmpty {
            let label = ds3IdealWidth(key: "battery-usb-pd|" + L.batUsbPD) { Text(L.batUsbPD).font(.system(size: 11, weight: .semibold)) }
            third = max(third, BatteryPDRow.columnMinimum(count: a.profiles.count, slot: pdSlot(a.profiles), label: label,
                                                          spacing: metrics.pdSpacing, columnPad: rightPad))
        }
        return [.fraction(weight: 1.1, min: 250), .fraction(weight: 0.7, min: 145), .fraction(weight: 1, min: third)]
    }
}

private struct BatteryIndicatorBoard: View {
    let live: BatteryLiveModel
    let width: LiveWindowWidth

    private func label(_ s: String) -> some View {
        Text(s).font(.system(size: 13.5, weight: .medium)).foregroundStyle(DS3.inkSoft).frame(height: 18).lineLimit(1)
            .batteryLive(s)
    }

    var body: some View {
        BatteryMetricsReader(width: width) { metrics in
            let columns = BatteryBoard.columns(live: live, metrics: metrics)
            BatteryColumnsLayout(columns: columns, spacing: BatteryBoard.spacing, alignment: .top, stretch: true) {
                readouts(chargeFont: metrics.chargeFont)
                    .padding(.top, live.adapter == nil ? 0 : 5)
                power(chargeFont: metrics.chargeFont)
                    .padding(.top, live.adapter == nil ? 0 : 5)
                    .padding(.leading, 15)
                rightColumn
                    .padding(.leading, BatteryBoard.rightPad)
                    .frame(maxHeight: .infinity, alignment: .center)
                    .batteryColumnAlign(.top)
            }
            .batteryColumnDividers(columns, spacing: BatteryBoard.spacing, at: [1, 2])
        }
        .padding(.vertical, 13).padding(.horizontal, 16)
        .batterySurface(radius: 20)
    }

    // Column 1: charge and time estimate, labels on one top line, values on one baseline.
    private func readouts(chargeFont: CGFloat) -> some View {
        BatteryColumnsLayout(columns: [.fraction(weight: 0.82, min: 118), .fraction(weight: 1, min: 139)], spacing: 12,
                             alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                label(live.charge.label)
                BatteryValueLine(font: chargeFont, lineHeight: chargeFont * 0.95) {
                    Text(live.charge.value)
                        .font(.system(size: chargeFont, weight: .bold)).tracking(-1.4)
                        .batteryColour(live.charge.missing ? DS3.muted : BatteryPalette.fill(live.charge.tone ?? .neutral))
                        .lineLimit(1).minimumScaleFactor(0.7)
                        .batteryLive(live.charge.value)
                }
            }
            .accessibilityElement(children: .combine)
            VStack(alignment: .leading, spacing: 4) {
                label(live.eta.label)
                BatteryValueLine(font: chargeFont, lineHeight: chargeFont * 0.95) {
                    Text(live.eta.value)
                        .font(.system(size: live.eta.missing ? 17 : 24, weight: .bold))
                        .tracking(live.eta.missing ? 0 : -0.55)
                        .foregroundStyle(live.eta.missing ? DS3.muted : DS3.ink)
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .batteryLive(live.eta.value)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    // Column 2: battery power with its direction and a context line.
    private func power(chargeFont: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            label(live.power.label)
            BatteryValueLine(font: chargeFont, lineHeight: chargeFont * 0.95) {
                Text(live.power.value)
                    .font(.system(size: 30, weight: .bold)).tracking(-0.35)
                    .batteryColour(live.power.missing ? DS3.muted : (live.power.tone.map { BatteryPalette.fill($0) } ?? DS3.ink))
                    .lineLimit(1).minimumScaleFactor(0.7)
                    .batteryLive(live.power.value)
            }
            .padding(.top, 4)
            Text(live.powerContext).font(.system(size: 12.5)).foregroundStyle(DS3.muted).lineLimit(1)
                .batteryLive(live.powerContext)
                .padding(.top, 1)
        }
        .accessibilityElement(children: .combine)
    }

    // Column 3: adapter block (when the Mac reports one) and the lamps.
    private var rightColumn: some View {
        VStack(spacing: 5) {
            if let a = live.adapter {
                BatteryAdapterBlock(adapter: a, width: width)
            }
            VStack(spacing: 7) {
                ForEach(live.signals.filter { live.adapter == nil || $0.id == "charge" }, id: \.id) { s in
                    BatterySignalRow(signal: s)
                }
            }
            .padding(.top, live.adapter == nil ? 0 : 4)
            .batteryTopBorderIf(live.adapter != nil)
        }
    }
}

private extension View {
    @ViewBuilder func batteryTopBorderIf(_ on: Bool) -> some View {
        if on { batteryTopBorder() } else { self }
    }
}

// MARK: Adapter

private struct BatteryAdapterBlock: View {
    let adapter: BatteryAdapterModel
    let width: LiveWindowWidth
    @Environment(\.batteryMotion) private var motion
    @State private var shown = false

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                BatteryLamp(lit: true, colour: DS3.accent)
                Text(adapter.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(DS3.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if let r = adapter.rating {
                    Text(r).font(.system(size: 13)).foregroundStyle(DS3.inkSoft).lineLimit(1).layoutPriority(1)
                }
            }
            if !adapter.profiles.isEmpty {
                HStack(alignment: .center, spacing: BatteryPDRow.gap) {
                    Text(L.batUsbPD).font(.system(size: 11, weight: .semibold)).foregroundStyle(DS3.inkSoft).padding(.leading, BatteryPDRow.labelPad)
                        .fixedSize()
                    Spacer(minLength: 0)
                    BatteryMetricsReader(width: width) { metrics in
                        // Every profile in one row, each mark in the same slot with its bar on the slot's leading edge.
                        // The column budget (BatteryBoard.columns) reserves this row's width at the narrowest window.
                        let slot = BatteryBoard.pdSlot(adapter.profiles)
                        HStack(spacing: metrics.pdSpacing) {
                            ForEach(Array(adapter.profiles.enumerated()), id: \.offset) { _, p in
                                BatteryPDMarkView(mark: p).frame(width: slot, alignment: .leading)
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel(L.batPDProfiles)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L.batAdapterPanel)
        // Absent -> present: the block fades in (0.19 s). Its removal is a plain unmount.
        .opacity(shown ? 1 : 0)
        .onAppear {
            if motion { withAnimation(.easeOut(duration: 0.19)) { shown = true } } else { shown = true }
        }
    }
}

private struct BatteryPDMarkView: View {
    let mark: BatteryPDMark
    @Environment(\.batteryMotion) private var motion
    @State private var apertureIn = false
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .center, spacing: 5) {
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(mark.selected ? DS3.accentInk : (hovering ? DS3.muted : DS3.muted.opacity(0.40)))
                .overlay(alignment: .top) {
                    if !mark.selected { Rectangle().fill(DS3.lineStrong).frame(height: 1) }
                }
                .clipShape(RoundedRectangle(cornerRadius: 1, style: .continuous))
                .shadow(color: mark.selected ? DS3.accent.opacity(hovering ? 0.60 : 0.38) : .clear, radius: mark.selected && hovering ? 6 : 2.5)
                .opacity(mark.selected && !apertureIn ? 0.42 : 1)
                .frame(width: 4, height: 12)
            VStack(alignment: .leading, spacing: 0) {
                Text(mark.voltage).font(.system(size: 12, weight: mark.selected ? .bold : .semibold))
                    .foregroundStyle(mark.selected ? DS3.accentInk : DS3.ink).frame(height: 14).lineLimit(1)
                Text(mark.current).font(.system(size: 10.5))
                    .foregroundStyle(mark.selected ? DS3.inkSoft : (hovering ? DS3.ink : DS3.muted))
                    .frame(height: 13).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(motion ? .easeOut(duration: 0.12) : nil, value: hovering)
        .onAppear {
            if motion { withAnimation(CubicBezierCurve.tick.animation(0.27)) { apertureIn = true } } else { apertureIn = true }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(mark.selected ? mark.voltage + ", " + mark.current + ", " + L.batPDSelected
                                           : mark.voltage + ", " + mark.current)
    }
}

// MARK: Lamps

private struct BatterySignalRow: View {
    let signal: BatterySignal

    var body: some View {
        BatteryColumnsLayout(columns: [.fraction(weight: 1, min: 90), .intrinsic(ideal: 0)], spacing: 8, alignment: .center) {
            HStack(spacing: 8) {
                BatteryLamp(lit: signal.lit, colour: signal.id == "adapter" ? DS3.accent : BatteryPalette.green)
                Text(signal.label).font(.system(size: 13)).foregroundStyle(DS3.inkSoft).lineLimit(1)
            }
            Text(signal.state).font(.system(size: 13, weight: .semibold)).foregroundStyle(DS3.ink)
                .frame(height: 20).lineLimit(1)
                .batteryLive(signal.state)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A 14 x 8 lamp. Increase Contrast: off is an ink outline over clear, lit an ink fill.
struct BatteryLamp: View {
    let lit: Bool
    let colour: Color
    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.ds3ContrastOverride) private var contrastOverride
    @Environment(\.batteryMotion) private var motion

    /// One structure for lit and off, so the lit state changes colours and opacities (0.12 s) instead of swapping views.
    var body: some View {
        let increased = (contrastOverride ?? systemContrast) == .increased
        Color.clear.frame(width: 14, height: 8)
            .animation(motion ? .easeInOut(duration: 0.12) : nil) {
                $0.background {
                    if increased {
                        Capsule().fill(lit ? DS3.ink : Color.clear)
                            .overlay { Capsule().strokeBorder(DS3.ink, lineWidth: 1) }
                    } else {
                        Capsule().fill(lit ? colour : DS3.track)
                            .overlay(alignment: .top) {
                                Rectangle().fill(Color.white.opacity(lit ? 0.25 : 0)).frame(height: 1)
                            }
                            .overlay { Capsule().strokeBorder(lit ? Color.clear : DS3.line, lineWidth: 1) }
                            .clipShape(Capsule())
                            .shadow(color: lit ? colour.opacity(0.38) : Color.clear, radius: 2.5)
                    }
                }
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Telemetry strip

private struct BatteryTelemetryStrip: View {
    let live: BatteryLiveModel
    /// R16: the footer row is reserved from the first arrival while cell readings exist, and once it has shown it keeps its
    /// height when its readings go away during live updates (the divider shows only while it has content).
    @State private var footerSeen = false

    private var hasFooter: Bool { live.lowPowerMode != nil || live.showsNoCells }
    private var reservesFooter: Bool { hasFooter || footerSeen || !live.cells.isEmpty }

    /// D3: the fill colour is for text of 19 pt bold or larger only. At full size the value keeps its fill colour; when it
    /// does not fit and shrinks, the shrunk form uses the ink colour (ViewThatFits: no measured size feeds back).
    @ViewBuilder private func packValue(_ r: BatteryReadout) -> some View {
        let base = Text(r.value).font(.system(size: 19, weight: .bold)).tracking(-0.35).lineLimit(1)
        if r.missing || r.tone == nil {
            base.batteryColour(r.missing ? DS3.muted : DS3.ink).minimumScaleFactor(0.7)
        } else {
            ViewThatFits(in: .horizontal) {
                base.batteryColour(r.tone.map { BatteryPalette.fill($0) } ?? DS3.ink).fixedSize(horizontal: true, vertical: false)
                base.batteryColour(DS3.ink).minimumScaleFactor(0.7)
            }
        }
    }

    private func group(_ items: [BatteryReadout]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .topLeading), count: max(items.count, 1)),
                  alignment: .leading, spacing: 8) {
            ForEach(items, id: \.id) { r in
                VStack(alignment: .leading, spacing: 3) {
                    Text(r.label).font(.system(size: 12, weight: .medium)).foregroundStyle(DS3.inkSoft).frame(height: 16).lineLimit(1)
                    packValue(r)
                        .frame(height: 20)
                        .batteryLive(r.value)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private static let split: [BatteryColumns.Column] = [.fraction(weight: 1, min: 0), .fraction(weight: 1, min: 0)]

    @ViewBuilder private var readouts: some View {
        if live.cells.isEmpty {
            group(live.pack)
        } else {
            BatteryColumnsLayout(columns: Self.split, spacing: 14, alignment: .top) {
                group(live.cells)
                group(live.pack).padding(.leading, 14)
            }
            .batteryColumnDividers(Self.split, spacing: 14, at: [1])
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            readouts
            if reservesFooter {
                HStack(spacing: 14) {
                    if let lpm = live.lowPowerMode { lowPower(lpm) }
                    else if !live.showsNoCells {
                        // Reserved slot: laid out, drawn nowhere and hidden from accessibility.
                        lowPower(false).hidden().accessibilityHidden(true)
                    }
                    if live.showsNoCells {
                        Text(L.batNoCells).font(.system(size: 12.5)).foregroundStyle(DS3.muted).frame(height: 23).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 3)
                .batteryTopBorder(hasFooter ? DS3.line : .clear)
                .padding(.top, 7)
            }
        }
        .padding(.top, 10).padding(.horizontal, 14).padding(.bottom, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .batterySurface(radius: 16)
        .onChange(of: hasFooter, initial: true) { _, now in if now { footerSeen = true } }
    }

    private func lowPower(_ on: Bool) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "leaf.fill").font(.system(size: 15))
                .batteryColour(on ? BatteryPalette.green : DS3.muted)
            Text(L.batLowPowerMode).font(.system(size: 12.5)).batteryColour(on ? BatteryPalette.greenInk : DS3.muted)
            Text(on ? L.batModeOn : L.batModeOff).font(.system(size: 12.5, weight: .semibold))
                .batteryColour(on ? BatteryPalette.greenInk : DS3.muted)
                .batteryLive(on ? L.batModeOn : L.batModeOff)
        }
        .frame(minHeight: 23)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Motion (dispatch 2)

private struct BatteryMotionKey: EnvironmentKey { static let defaultValue = false }
private struct BatteryScopedKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// True while the Battery page may animate: not Reduce Motion, not frozen for the visual fixture, not paused.
    var batteryMotion: Bool {
        get { self[BatteryMotionKey.self] }
        set { self[BatteryMotionKey.self] = newValue }
    }
    /// True inside the Battery page's motion scope (controls there follow `batteryMotion`).
    var batteryScoped: Bool {
        get { self[BatteryScopedKey.self] }
        set { self[BatteryScopedKey.self] = newValue }
    }
}

private struct BatteryMotionScope: ViewModifier {
    let paused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.environment(\.batteryMotion, !reduceMotion && !DS3Motion.isFrozen && !paused)
            .environment(\.batteryScoped, true)
    }
}

/// Where a live text's fade stands: a reference kept outside view state (nothing observes it), updated once per text
/// change from the body that sees the change. A change during a running fade starts from the opacity that fade reached.
private final class BatteryFadeClock {
    private var text: String?
    private var start = Date.distantPast
    private var from = 1.0
    static let duration = 0.15

    /// Opacity the fade for `text` starts from (1 = no fade). Stable across re-evaluations with the same text.
    func startOpacity(for new: String, now: Date = Date()) -> Double {
        guard let old = text else { text = new; return 1 }
        if old != new {
            let t = min(max(now.timeIntervalSince(start) / Self.duration, 0), 1)
            let current = from + (1 - from) * (1 - (1 - t) * (1 - t))
            // An idle fade begins at 0.68; a running one continues from the opacity it reached.
            from = current >= 1 ? 0.68 : current
            start = now
            text = new
        }
        return from
    }
}

/// The 0.15 s fade of a live text: when `text` changes, its opacity drops to 0.68 (or continues from the current
/// opacity of a running fade) and eases to 1. Opacity only, so nothing is re-rasterised per frame (`gpu-per-frame`); it
/// runs only on a value change (not on first appearance) and never repeats. Without `batteryMotion` the change is direct.
private struct BatteryLiveText: ViewModifier {
    let text: String
    @Environment(\.batteryMotion) private var motion
    @State private var clock = BatteryFadeClock()

    func body(content: Content) -> some View {
        let started = clock.startOpacity(for: text)
        let from = motion ? started : 1
        content.keyframeAnimator(initialValue: 1.0, trigger: text) { view, value in
            view.opacity(value)
        } keyframes: { _ in
            if motion && from < 1 {
                LinearKeyframe(from, duration: 0)
                LinearKeyframe(1, duration: BatteryFadeClock.duration, timingCurve: .easeOut)
            } else {
                LinearKeyframe(1, duration: 0)
            }
        }
    }
}

/// Text or symbol colour that changes over 0.12 s. The scoped form animates only the foreground style, so a size
/// change of the text is never animated (`animation-value-size-coupling`).
private struct BatteryColourFade: ViewModifier {
    let colour: Color
    @Environment(\.batteryMotion) private var motion

    func body(content: Content) -> some View {
        content.animation(motion ? .easeInOut(duration: 0.12) : nil) { $0.foregroundStyle(colour) }
    }
}

extension View {
    func batteryMotionScope(paused: Bool) -> some View { modifier(BatteryMotionScope(paused: paused)) }
    func batteryLive(_ text: String) -> some View { modifier(BatteryLiveText(text: text)) }
    func batteryColour(_ colour: Color) -> some View { modifier(BatteryColourFade(colour: colour)) }
}
