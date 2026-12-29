// Views/BatteryUseCard.swift
// BATTERY-PAGE-DESIGN: the Battery in use card: the monthly capacity history (change, small line chart, link to the
// History page) and the Technical details disclosure (charging-controller current, lifetime readings, passport).
// The disclosure body is mounted only while open (`no-unseen-work`); opening it grows the card on purpose (D14).

import SwiftUI

@MainActor
struct BatteryUseCard: View {
    let model: AppModel
    let router: NavigationRouter
    let width: LiveWindowWidth
    private let page: BatteryPageModel?
    private let inspectionOverride: Int?

    @State private var open: Bool
    @State private var inspecting: Bool
    @State private var serialShown: Bool
    /// R11: the controller-current row was shown while the disclosure is open; it keeps its slot («—») until it closes.
    @State private var chargerLatched = false
    private let serialInitiallyCopied: Bool
    /// Tells the page whether the latched row is showing, so the page keeps this card mounted (the latch lives in its state).
    private let onLatchChange: (Bool) -> Void

    /// The overrides exist for the snapshots; the page passes none.
    init(model: AppModel, router: NavigationRouter, width: LiveWindowWidth, page: BatteryPageModel? = nil, initiallyOpen: Bool = false,
         inspectionOverride: Int? = nil, serialInitiallyShown: Bool = false, serialInitiallyCopied: Bool = false,
         onLatchChange: @escaping (Bool) -> Void = { _ in }) {
        self.onLatchChange = onLatchChange
        self.model = model
        self.router = router
        self.width = width
        self.page = page
        self.inspectionOverride = inspectionOverride
        _open = State(initialValue: initiallyOpen)
        _inspecting = State(initialValue: inspectionOverride != nil)
        _serialShown = State(initialValue: serialInitiallyShown)
        self.serialInitiallyCopied = serialInitiallyCopied
    }

    var body: some View {
        let m = page ?? BatteryPageModel.make(batteryPageInput(model))
        // With the row latched the disclosure stays even when nothing else is left in it, so the slot survives.
        let details = m.details ?? (chargerLatched ? BatteryDetailsModel() : nil)
        if m.history != nil || details != nil {
            DS3Card(title: L.batUseTitle, spacing: 10) {
                if let h = m.history { historyBlock(h) }
                if let d = details {
                    BatteryTechnicalDetails(details: d, keepsChargerSlot: chargerLatched, width: width, open: $open,
                                            serialShown: $serialShown, serialInitiallyCopied: serialInitiallyCopied)
                }
            }
            .batteryMotionScope(paused: model.isPaused)
            .onAppear { updateLatch(m) }
            .onChange(of: open) { updateLatch(m) }
            .onChange(of: m.details?.chargerCurrent) { updateLatch(m) }
        }
    }

    /// R11/R16: the latch is set while the disclosure is open and the row has a value, and cleared when it closes.
    nonisolated static func latchDecision(open: Bool, latched: Bool, chargerPresent: Bool) -> Bool {
        !open ? false : (chargerPresent ? true : latched)
    }

    private func updateLatch(_ m: BatteryPageModel) {
        let next = Self.latchDecision(open: open, latched: chargerLatched, chargerPresent: m.details?.chargerCurrent != nil)
        if next != chargerLatched { chargerLatched = next }
        onLatchChange(next)
    }

    // MARK: History block

    private static let split: [BatteryColumns.Column] = [.fraction(weight: 0.55, min: 168), .fraction(weight: 1.6, min: 0)]

    private func historyBlock(_ h: BatteryHistoryModel) -> some View {
        BatteryColumnsLayout(columns: Self.split, spacing: 18, alignment: .center) {
            info(h)
            plot(h)
        }
        .padding(.top, 13).padding(.horizontal, 15).padding(.bottom, 10)
        // Behind the content: the surface's ring and top highlight are overlays, which would draw over the chart's tooltip
        // where the box reaches the surface edge (the hover layer is part of this content).
        .background { Color.clear.batterySurface(radius: 18) }
    }

    private func info(_ h: BatteryHistoryModel) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(L.batCapacityHistory).font(.system(size: 13, weight: .semibold)).foregroundStyle(DS3.ink)
            Group {
                if let delta = h.delta, let period = h.period {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 7) { deltaText(delta); periodText(period) }
                        VStack(alignment: .leading, spacing: 0) { deltaText(delta); periodText(period) }
                    }
                    .accessibilityElement(children: .combine)
                } else if let n = h.notEnough {
                    Text(n).font(.system(size: 12)).foregroundStyle(DS3.muted)
                }
            }
            .padding(.top, 5)
            Button {
                router.navigate(to: Destination(.history, focus: .hist, historyMetric: .battery))
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath").font(.system(size: 15, weight: .bold))
                    Text(L.batOpenHistory)
                }
            }
            .buttonStyle(DS3ButtonStyle(kind: .text, height: 30, hPad: 11, fontSize: 12.5, pressScale: 0.97))
            .batteryContrastOutline(Capsule(), colour: DS3.accentInk)
            .accessibilityLabel(L.batHistoryFootA11y)
            .accessibilityIdentifier("battery-history-link")
            .padding(.top, 5).padding(.leading, -8)
        }
    }

    private func deltaText(_ delta: String) -> some View {
        Text("\(Text(delta).font(.system(size: 34, weight: .bold)).tracking(-1))\(Text(" " + L.batPP).font(.system(size: 16, weight: .semibold)))")
            .foregroundStyle(DS3.ink).lineLimit(1)
    }

    private func periodText(_ period: String) -> some View {
        Text(period).font(.system(size: 12)).foregroundStyle(DS3.muted).lineLimit(1)
    }

    private func plot(_ h: BatteryHistoryModel) -> some View {
        let inspectingBinding = $inspecting
        return VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(L.batMonthlyAverages).font(.system(size: 12)).foregroundStyle(DS3.muted)
                Spacer(minLength: 8)
                if let last = h.points.last {
                    Text("\(Text(last.fullMonth).foregroundStyle(DS3.muted))  \(Text(last.valueText).fontWeight(.semibold).foregroundStyle(DS3.ink))")
                        .font(.system(size: 12)).lineLimit(1)
                        .opacity(inspecting ? 0 : 1)
                        .accessibilityHidden(true)
                }
            }
            BatteryHistoryChart(model: h, inspectionOverride: inspectionOverride) { inspectingBinding.wrappedValue = $0 }
        }
    }
}

// MARK: - Technical details

private struct BatteryTechnicalDetails: View {
    let details: BatteryDetailsModel
    let keepsChargerSlot: Bool
    let width: LiveWindowWidth
    @Binding var open: Bool
    @Binding var serialShown: Bool
    let serialInitiallyCopied: Bool

    @State private var hovering = false
    @FocusState private var focused: Bool
    @Environment(\.batteryMotion) private var motion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            summary
            if open {
                BatteryDetailsBody {
                    VStack(spacing: 10) {
                        if let c = details.chargerCurrent ?? (keepsChargerSlot ? BatteryPageModel.dash : nil) { charger(c) }
                        if let l = details.lifetime { BatteryLifetimeSurface(lifetime: l, width: width) }
                        if let p = details.passport {
                            BatteryPassportRow(passport: p, width: width, shown: $serialShown, initiallyCopied: serialInitiallyCopied)
                        }
                    }
                    .padding(.top, 8)
                }
            }
        }
    }

    private var summary: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Button { open.toggle() } label: {
            HStack {
                Text(L.batTechnicalDetails).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(hovering ? DS3.ink : DS3.inkSoft)
                Spacer(minLength: 8)
                Image(systemName: "chevron.left").font(.system(size: 11, weight: .bold)).foregroundStyle(DS3.muted)
                    .frame(width: 14, height: 14)
                    .rotationEffect(.degrees(open ? 90 : -90))
                    // Only the chevron animates: the toggle is not in `withAnimation`, the card height jumps (D14).
                    .animation(motion ? CubicBezierCurve.tick.animation(0.18) : nil, value: open)
            }
            .padding(.horizontal, 4)
            .frame(minHeight: 32)
            .background(shape.fill(hovering ? DS3.row : Color.clear))
            .overlay {
                shape.strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 3).padding(-2)
                    .opacity(focused ? 1 : 0).allowsHitTesting(false)
            }
            .batteryContrastOutline(shape, colour: DS3.inkSoft)
            .contentShape(Rectangle())
            .animation(motion ? .easeOut(duration: 0.12) : nil, value: hovering)
        }
        .buttonStyle(.plain)
        // `.activate`: a mouse click never takes focus (no stuck ring); Tab under Full Keyboard Access still focuses it.
        .focusable(true, interactions: .activate)
        .focusEffectDisabled()
        .focused($focused)
        .onHover { hovering = $0 }
        .accessibilityLabel(L.batTechnicalDetails)
        .accessibilityValue(open ? L.batExpanded : L.batCollapsed)
        .accessibilityIdentifier("battery-details-toggle")
    }

    private func charger(_ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(L.batControllerCurrent).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(DS3.inkSoft)
            Spacer(minLength: 8)
            Text(value).font(.system(size: 13, weight: .semibold)).foregroundStyle(DS3.ink).batteryLive(value)
        }
        .padding(.top, 7).padding(.horizontal, 4).padding(.bottom, 9)
        .overlay(alignment: .bottom) { Rectangle().fill(DS3.line).frame(height: 1) }
        .accessibilityElement(children: .combine)
    }
}

/// The open disclosure body: mounted only while open; its content fades in once (0.16 s). Closing unmounts it at once.
private struct BatteryDetailsBody<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @Environment(\.batteryMotion) private var motion
    @State private var appeared = false

    var body: some View {
        content()
            .opacity(appeared ? 1 : 0)
            .onAppear {
                if motion { withAnimation(.easeOut(duration: 0.16)) { appeared = true } } else { appeared = true }
            }
    }
}

// MARK: Lifetime readings

private struct BatteryLifetimeSurface: View {
    let lifetime: BatteryLifetimeModel
    let width: LiveWindowWidth

    private static let columns: [BatteryColumns.Column] = [.fraction(weight: 1, min: 0), .fraction(weight: 1.19, min: 0),
                                                          .fraction(weight: 0.65, min: 0)]

    private func dash(_ v: String?) -> String { v ?? BatteryPageModel.dash }

    var body: some View {
        VStack(spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(L.batLifetimeReadings).font(.system(size: 13, weight: .semibold)).foregroundStyle(DS3.ink)
                Spacer(minLength: 8)
                Text(L.batBatteryController).font(.system(size: 12)).foregroundStyle(DS3.muted).lineLimit(1)
            }
            BatteryMetricsReader(width: width) { metrics in
                BatteryColumnsLayout(columns: Self.columns, spacing: 0, alignment: .top) {
                    temperature.padding(.trailing, metrics.lifeInset)
                    middle.padding(.leading, metrics.lifeInset).padding(.trailing, metrics.lifeInset)
                    hours.padding(.leading, metrics.lifeInset)
                }
                .batteryColumnDividers(Self.columns, spacing: 0, at: [1, 2], colour: DS3.lineStrong)
            }
        }
        .padding(.top, 13).padding(.horizontal, 15).padding(.bottom, 13)
        .batterySurface(radius: 18)
    }

    private func title(_ s: String) -> some View {
        Text(s).font(.system(size: 12, weight: .semibold)).foregroundStyle(DS3.inkSoft).frame(height: 16).lineLimit(1)
    }

    private var temperature: some View {
        VStack(alignment: .leading, spacing: 0) {
            title(L.batRecordedTemp)
            if let f = lifetime.avgFraction, let mn = lifetime.tempMin, let av = lifetime.tempAvg, let mx = lifetime.tempMax {
                BatteryTempTrack(marks: [(mn, L.batLifeMin, 0, false), (av, L.batLifeAvg, f, true), (mx, L.batLifeMax, 1, false)])
            } else if let t = lifetime.tempsText {
                Text(t).font(.system(size: 14, weight: .bold)).foregroundStyle(DS3.ink).batteryLive(t).padding(.top, 8)
            } else {
                Text(BatteryPageModel.dash).font(.system(size: 14, weight: .bold)).foregroundStyle(DS3.muted).padding(.top, 8)
            }
        }
    }

    private var middle: some View {
        VStack(alignment: .leading, spacing: 0) {
            title(L.batPeakCurrent)
            HStack(alignment: .top, spacing: 8) {
                peak(lifetime.peakCharge, L.batLifeCharge)
                peak(lifetime.peakDischarge, L.batLifeDischarge)
            }
            .padding(.top, 4)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(L.batRecordedVoltage).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(DS3.inkSoft)
                Text(dash(lifetime.voltageRange)).font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(lifetime.voltageRange == nil ? DS3.muted : DS3.ink)
                    .batteryLive(dash(lifetime.voltageRange))
            }
            .lineLimit(1)
            .padding(.top, 5)
            .batteryTopBorder()
            .padding(.top, 6)
        }
    }

    private func peak(_ value: String?, _ caption: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(dash(value)).font(.system(size: 17, weight: .bold)).foregroundStyle(value == nil ? DS3.muted : DS3.ink)
                .frame(height: 20).lineLimit(1)
                .batteryLive(dash(value))
            Text(caption).font(.system(size: 11.5)).foregroundStyle(DS3.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var hours: some View {
        VStack(alignment: .leading, spacing: 0) {
            title(L.batOperatingHours)
            Text(dash(lifetime.hours)).font(.system(size: 21, weight: .bold)).tracking(-0.3)
                .foregroundStyle(lifetime.hours == nil ? DS3.muted : DS3.ink)
                .frame(height: 25).lineLimit(1)
                .batteryLive(dash(lifetime.hours))
                .padding(.top, 5).padding(.bottom, 2)
            Text(L.batEstimateWord).font(.system(size: 11.5)).foregroundStyle(DS3.muted)
        }
    }
}

/// The recorded-temperature track: a 5 pt line with min, mean and max dots, their values above and labels below.
private struct BatteryTempTrack: View {
    let marks: [(value: String, label: String, fraction: Double, mean: Bool)]
    @State private var hovered: Int?
    @Environment(\.batteryMotion) private var motion

    var body: some View {
        Color.clear.frame(height: 11)
            .padding(.top, 24).padding(.bottom, 18).padding(.horizontal, 9)
            .overlay {
                GeometryReader { g in
                    ZStack(alignment: .topLeading) {
                        Capsule().fill(DS3.lineStrong).frame(width: max(g.size.width - 18, 0), height: 5).offset(x: 9, y: 3 + 24)
                        ForEach(Array(marks.enumerated()), id: \.offset) { i, m in
                            mark(m, index: i, width: g.size.width - 18)
                        }
                    }
                    // The guides shift children out of the stack's union box; pin the origin to the track area.
                    .frame(width: g.size.width, height: g.size.height, alignment: .topLeading)
                }
            }
    }

    /// Three siblings of the track's stack (no nested stack: a nested `ZStack` would merge their alignment guides).
    @ViewBuilder private func mark(_ m: (value: String, label: String, fraction: Double, mean: Bool), index: Int, width: CGFloat) -> some View {
        let x0 = 9 + CGFloat(m.fraction) * width
        let last = index == marks.count - 1
        let dotTop: CGFloat = 24 + 0.5
        let hot = hovered == index
        let centre = labelCentre(index, last, x0, width: width)
        Circle().fill(m.mean || hot ? DS3.accentInk : DS3.muted).frame(width: 10, height: 10)
            .overlay { Circle().strokeBorder(DS3.overlaySolid, lineWidth: 2) }
            // Colour fade and scale both follow the page's motion scope (Reduce Motion, frozen, paused).
            .animation(motion ? .easeOut(duration: 0.12) : nil, value: hot)
            .scaleEffect(hot && motion ? 1.2 : 1)
            .animation(motion ? .easeOut(duration: 0.13) : nil, value: hot)
            .onHover { hovered = $0 ? index : (hovered == index ? nil : hovered) }
            .alignmentGuide(.leading) { _ in 5 - x0 }
            .alignmentGuide(.top) { _ in -dotTop }
            .accessibilityHidden(true)
        Text(m.value).font(.system(size: 14, weight: .bold)).foregroundStyle(hot ? DS3.accentInk : DS3.ink)
            .animation(motion ? .easeOut(duration: 0.12) : nil, value: hot)
            .batteryLive(m.value)
            .frame(height: 15).fixedSize()
            .onHover { hovered = $0 ? index : (hovered == index ? nil : hovered) }
            .alignmentGuide(.leading) { d in anchor(index, last, d.width, x0, centre) }
            .alignmentGuide(.top) { _ in -(dotTop - 19) }
            .accessibilityLabel(m.label + " " + m.value)
        Text(m.label).font(.system(size: 11)).foregroundStyle(DS3.muted).fixedSize()
            .alignmentGuide(.leading) { d in anchor(index, last, d.width, x0, centre) }
            .alignmentGuide(.top) { _ in -(dotTop + 10 + 3) }
            .accessibilityHidden(true)
    }

    /// Ideal width of a mark's label column (the wider of its value and its caption), probed once per string.
    private func labelWidth(_ m: (value: String, label: String, fraction: Double, mean: Bool)) -> CGFloat {
        let v = ds3IdealWidth(key: "battery-temp-v|" + m.value) { Text(m.value).font(.system(size: 14, weight: .bold)) }
        let l = ds3IdealWidth(key: "battery-temp-l|" + m.label) { Text(m.label).font(.system(size: 11)) }
        return max(v, l)
    }

    /// Where the middle label column is centred: on its dot, moved only as far as keeps `gap` between it and the first
    /// and the last label columns. The dot stays at its true position.
    private func labelCentre(_ index: Int, _ last: Bool, _ x0: CGFloat, width: CGFloat) -> CGFloat {
        guard marks.count == 3, index == 1 else { return x0 }
        let gap: CGFloat = 8
        let w0 = labelWidth(marks[0]), w1 = labelWidth(marks[1]), w2 = labelWidth(marks[2])
        let lowest = 9 + w0 + gap + w1 / 2                    // first column starts at its dot centre (x = 9)
        let highest = 9 + width - w2 - gap - w1 / 2           // last column ends at its dot centre
        guard lowest <= highest else { return lowest }
        return min(max(x0, lowest), highest)
    }

    /// First mark leading-aligned to its dot centre, last trailing-aligned, the middle one centred on `centre`.
    private nonisolated func anchor(_ index: Int, _ last: Bool, _ w: CGFloat, _ x0: CGFloat, _ centre: CGFloat) -> CGFloat {
        index == 0 ? -x0 : (last ? w - x0 : w / 2 - centre)
    }
}

// MARK: Passport

private struct BatteryPassportRow: View {
    let passport: BatteryPassportModel
    let width: LiveWindowWidth
    @Binding var shown: Bool
    let initiallyCopied: Bool

    private func field(_ label: String, _ value: String?, code: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let value {
                Text(label).font(.system(size: 11.5, weight: .medium)).foregroundStyle(DS3.muted).frame(height: 15).lineLimit(1)
                Text("\(Text(value).font(.system(size: 15, weight: .semibold)).foregroundStyle(DS3.ink))\(Text(code.map { " · " + $0 } ?? "").font(.system(size: 11.5, weight: .medium)).foregroundStyle(DS3.muted))")
                    .lineLimit(1).padding(.top, 5)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    var body: some View {
        BatteryMetricsReader(width: width) { metrics in
            let narrow = metrics.passportNarrow
            BatteryColumnsLayout(
                columns: [.intrinsic(ideal: 0), .fraction(weight: narrow ? 0.7 : 0.75, min: 0),
                          .fraction(weight: narrow ? 0.8 : 0.85, min: 0), .fraction(weight: narrow ? 1.7 : 1.45, min: 0)],
                spacing: narrow ? 10 : 14, alignment: .center, stretch: true) {
                Text(L.batPassport).font(.system(size: 13, weight: .semibold)).foregroundStyle(DS3.ink)
                    .padding(.trailing, metrics.passportTitlePad)
                    .frame(maxHeight: .infinity, alignment: .center)
                    .overlay(alignment: .trailing) { Rectangle().fill(DS3.lineStrong).frame(width: 1) }
                    .batteryColumnAlign(.top)
                field(L.batManufacturer, passport.manufacturer).batteryColumnAlign(.center)
                field(L.batteryDetailMfgDate, passport.date, code: passport.code).batteryColumnAlign(.center)
                serial.batteryColumnAlign(.center)
            }
        }
        .padding(.top, 10).padding(.horizontal, 4)
        .batteryTopBorder(DS3.lineStrong)
        .padding(.top, 1)
    }

    @ViewBuilder private var serial: some View {
        if let masked = passport.serialMasked, let full = passport.serialFull {
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(L.batteryDetailSerial).font(.system(size: 11.5, weight: .medium)).foregroundStyle(DS3.muted)
                        .frame(height: 15).lineLimit(1)
                    Text(shown ? full : masked).font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(DS3.ink).textSelection(.enabled).lineLimit(1).padding(.top, 5)
                }
                Spacer(minLength: 4)
                IdentifierRevealControls(label: L.batteryDetailSerial, fullValue: full, shown: shown,
                                         initiallyCopied: initiallyCopied,
                                         onCopyFailed: {
                                             shown = true
                                             AccessibilityNotification.Announcement(L.batCopyError).post()
                                         }, outlined: true, pressScale: 0.97) { shown.toggle() }
            }
        } else {
            Color.clear.frame(height: 1)
        }
    }
}
