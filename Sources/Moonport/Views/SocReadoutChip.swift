// Views/SocReadoutChip.swift
// SOC-DETAILS 2.3 (design 7.3, 7.12): the page-bar readout chip (chip temperature | thermal state | whole-Mac
// power) and the chip family's two scales, the temperature gauge and the thermal rail. Home reuses the two scales
// in Stage 4. All values come from `SocReadout.make` (Engine/SocPageModel.swift); this file only draws them.
//
// Nothing here is measured: every width is a parameter, so no size feeds back into layout
// (`no-measured-size-feedback`). The bolt animates only its compositor layer.

import SwiftUI
import AppKit
import QuartzCore

extension CPUNoteTone {
    /// Fill colour of the tone: gauge zones, rail steps, tint.
    var fill: Color {
        switch self {
        case .green: return DS3.green
        case .neutral: return DS3.muted
        case .amber: return DS3.amber
        case .hot: return DS3.hot
        }
    }

    /// Text colour of the tone (`-ink` variants, `light-theme-ink-variants`). Calm tones read as plain text.
    var ink: Color {
        switch self {
        case .green: return DS3.ink
        case .neutral: return DS3.inkSoft
        case .amber: return DS3.amberInk
        case .hot: return DS3.hotInk
        }
    }

    /// Amber and hot mark something that needs a look; they alone get a tinted segment.
    var isAttention: Bool { self == .amber || self == .hot }
}

// MARK: - Chip

/// Internal: the visual fixture renders it.
@MainActor
struct SocReadoutChip: View {
    let model: AppModel
    /// Window width below 1000 pt (`breakpoints.narrow`).
    let narrow: Bool
    /// The page-bar state tag is showing (it is hidden in the OK state).
    let tagVisible: Bool
    @Environment(\.socEffectsVisible) private var effectsVisible
    @Environment(\.macDisplay) private var macDisplay
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.socReducedMotion) private var fixtureMotion
    @Environment(\.socFrozen) private var frozen

    fileprivate static let charging = Color(light: Color(hex: 0xFFCC00), dark: Color(hex: 0xFFD60A))

    var body: some View {
        let inputs = readings
        let r = SocReadout.make(socTempC: inputs.temperature, thermal: inputs.thermal, powerW: inputs.watts,
                                narrow: narrow, tagVisible: tagVisible, batteryState: inputs.battery)
        let tempTone: CPUNoteTone = r.temperature.map { $0.zone == 2 ? .hot : ($0.zone == 1 ? .amber : .green) } ?? .green
        HStack(spacing: 0) {
            temperature(r.temperature, tone: tempTone)
            divider
            if let th = r.thermal {
                thermal(th)
            } else {
                HStack(spacing: narrow ? 6 : 8) {
                    SocThermalRail(step: -1, tone: DS3.muted, stepWidth: 7)
                    Text("—").foregroundStyle(DS3.muted)
                }
                .segmentText().padding(.horizontal, narrow ? 10 : 12)
                .socHelp(L.socThermalUnknown, active: !macDisplay.held && effectsVisible)
            }
            divider
            power(r.power)
        }
        .frame(height: 34)
        .background(Capsule().fill(DS3.field))
        .clipShape(Capsule())
        .ds3InsetRims(Capsule(), ring: DS3.line, ringWidth: 1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label(r))
        .accessibilityIdentifier("soc-readout-chip")
    }

    /// Lift of a lowercase word so its visual middle (x-height / 2) is level with the digits' middle
    /// (cap height / 2): `(capHeight - xHeight) / 2` of the font actually used. Home chips reuse it.
    static func wordLift(size: CGFloat, weight: NSFont.Weight) -> CGFloat {
        let f = NSFont.systemFont(ofSize: size, weight: weight)
        return (f.capHeight - f.xHeight) / 2
    }

    /// The chip's segment font is 13 / semibold (see `segmentText`).
    static let segmentWordLift = wordLift(size: 13, weight: .semibold)

    private var divider: some View {
        Rectangle().fill(DS3.lineStrong).frame(width: 1, height: 17)
    }

    /// Calm segments have no fill. An attention segment gets the status-tag tint (26 % to 11 %); only its colour
    /// is animated, on a background that cannot change the segment's size.
    private func tint(_ tone: CPUNoteTone) -> some View {
        Color.clear
            .ds3TintPanel(tone.fill, from: 0.14, to: 0.14, ring: nil, cornerRadius: 0)
            .opacity(tone.isAttention ? 1 : 0)
    }

    /// The value, then the word raised so its x-height middle is level with the digits' middle, as one Text.
    private func temperatureText(_ t: SocReadout.Temperature) -> Text {
        guard let word = t.word else { return Text(t.value) }
        return Text("\(Text(t.value))\(Text(" \(word)").baselineOffset(Self.segmentWordLift))")
    }

    private var readings: (temperature: Int?, thermal: ThermalLevel?, watts: Double?, battery: BatteryChargeState?) {
        macDisplay.access?("chip", macDisplay.held)
        if macDisplay.held { return macDisplay.values?.chip ?? (nil, nil, nil, nil) }
        let inputs = (model.socTempC, model.thermal, model.socLive.powerW, model.battery?.state)
        macDisplay.values?.chip = inputs
        return inputs
    }

    private func temperature(_ t: SocReadout.Temperature?, tone: CPUNoteTone) -> some View {
        HStack(spacing: narrow ? 6 : 8) {
            Text(L.socSensorChip).fontWeight(.medium).foregroundStyle(DS3.muted).offset(y: -0.75)
            if let t {
                SocTemperatureGauge(zone: t.zone, markerX: t.markerX, width: 30)
                temperatureText(t)
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(tone.ink).offset(y: -0.75)
            } else {
                Text("—").foregroundStyle(DS3.muted)
            }
        }
        .segmentText()
        .padding(.horizontal, narrow ? 10 : 12)
        .frame(maxHeight: .infinity)
        .background { tint(tone) }
        .modifier(SocPowerHover(active: !macDisplay.held && effectsVisible,
                                text: t == nil ? L.socTemperatureUnavailable : L.socTemperatureHelp))
    }

    private func thermal(_ th: SocReadout.Thermal) -> some View {
        HStack(spacing: narrow ? 6 : 8) {
            SocThermalRail(step: th.step, tone: th.tone.fill, stepWidth: 7)
            Text(narrow ? th.word : L.socThermalPrefix + th.word).offset(y: -1.25).foregroundStyle(th.tone.ink)
        }
        .segmentText()
        .padding(.horizontal, narrow ? 10 : 12)
        .frame(maxHeight: .infinity)
        .background { tint(th.tone) }
        .modifier(SocPowerHover(active: !macDisplay.held && effectsVisible, text: th.help))
    }

    private func power(_ p: SocReadout.Power) -> some View {
        let pulse = p.isCharging && effectsVisible && !reduceMotion && !fixtureMotion && !frozen
        return HStack(spacing: narrow ? 6 : 8) {
            Self.bolt(ink: p.isCharging ? Self.charging : DS3.muted, charging: p.isCharging)
                .opacity(pulse ? 0 : 1)
                .overlay {
                    if pulse {
                        SocPowerPulse().frame(width: SocPowerPulseView.side, height: SocPowerPulseView.side)
                    }
                }
                .accessibilityHidden(true)
            powerText(p)
        }
        .segmentText()
        .padding(.horizontal, narrow ? 10 : 12)
        .frame(maxHeight: .infinity)
        .modifier(SocPowerHover(active: !macDisplay.held && effectsVisible, text: "\(p.help) \(p.batteryStatus)"))
    }

    fileprivate static func bolt(ink: Color, charging: Bool) -> some View {
        Image(systemName: "bolt.fill")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(ink)
            .shadow(color: charging ? ink.opacity(0.6) : .clear, radius: 6)
    }

    private func powerText(_ p: SocReadout.Power) -> Text {
        let value = Text(p.value).font(.system(size: 14, weight: .semibold))
            .foregroundColor(p.available ? DS3.ink : DS3.muted)
        guard let prefix = p.prefix else { return value }
        let context = Text("\(prefix) · ").fontWeight(.medium).foregroundColor(DS3.muted)
        return Text("\(context)\(value)")
    }

    /// One spoken sentence for the three segments, in reading order.
    private func label(_ r: SocReadout) -> String {
        var parts: [String] = []
        if let t = r.temperature {
            parts.append([L.socChipTemperature, t.value, t.word].compactMap { $0 }.joined(separator: " "))
        } else {
            parts.append(L.socTemperatureUnavailable)
        }
        if let th = r.thermal { parts.append(L.socThermalPrefix + th.word) }
        else { parts.append(L.socThermalUnknown) }
        parts.append(r.power.available ? "\(L.socPowerLabel) \(r.power.value)" : L.socPowerUnavailable)
        parts.append(r.power.batteryStatus)
        return parts.joined(separator: ", ")
    }
}

private struct SocPowerPulse: NSViewRepresentable {
    func makeNSView(context: Context) -> SocPowerPulseView { SocPowerPulseView() }
    func updateNSView(_ view: SocPowerPulseView, context: Context) {}
    static func dismantleNSView(_ view: SocPowerPulseView, coordinator: ()) { view.detach() }
}

final class SocPowerPulseView: NSView {
    static let side: CGFloat = 32
    private static let key = "soc.charging"
    private let paint = CALayer()
    private var renderedAppearance: NSAppearance.Name?
    private var renderedScale: CGFloat?
    private var observers: [NSObjectProtocol] = []

    var pulseCount: Int { paint.animation(forKey: Self.key) == nil ? 0 : 1 }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.addSublayer(paint)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        paint.frame = bounds
        CATransaction.commit()
        updatePaint()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updatePaint()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updatePaint()
    }

    private func updatePaint() {
        let appearance = effectiveAppearance
        let scale = window?.backingScaleFactor ?? 2
        guard appearance.name != renderedAppearance || scale != renderedScale else { return }
        let ink = Color(cgColor: ds3Resolve(SocReadoutChip.charging, in: appearance))
        let size = CGSize(width: Self.side, height: Self.side)
        let pixels = Int((Self.side * scale).rounded())
        let glyph = SocReadoutChip.bolt(ink: ink, charging: true).frame(width: size.width, height: size.height)
        guard let image = DS3SpriteCache.render(glyph, scale: scale, size: size,
                                               pixelsWide: pixels, pixelsHigh: pixels) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        paint.contentsScale = scale
        paint.contents = image
        CATransaction.commit()
        renderedAppearance = appearance.name
        renderedScale = scale
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window !== newWindow { detach() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        detach()
        guard let window else { return }
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                     NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification,
                     NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            let application = name == NSApplication.didBecomeActiveNotification
                || name == NSApplication.didResignActiveNotification
            observers.append(center.addObserver(forName: name, object: application ? nil : window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if name == NSWindow.willCloseNotification { self.detach() }
                    else { self.updateWindowEligibility() }
                }
            })
        }
        updateWindowEligibility()
    }

    private func updateWindowEligibility() {
        setPulsing(NSApp.isActive && window?.isKeyWindow == true && window?.isVisible == true
                   && window?.isMiniaturized == false && window?.occlusionState.contains(.visible) == true)
    }

    /// One explicit group on a pre-rendered glyph. The model layer stays at full size and opacity.
    func setPulsing(_ eligible: Bool) {
        guard eligible else { paint.removeAnimation(forKey: Self.key); return }
        guard pulseCount == 0 else { return }
        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 0.6
        opacity.toValue = 1
        opacity.duration = 2
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.95
        scale.toValue = 1.05
        scale.duration = 2
        let pulse = CAAnimationGroup()
        pulse.animations = [opacity, scale]
        pulse.duration = 2
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        paint.add(pulse, forKey: Self.key)
    }

    func detach() {
        setPulsing(false)
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
    }
}

private struct SocPowerHover: ViewModifier {
    let active: Bool
    let text: String

    func body(content: Content) -> some View {
        if active { content.hoverTip(text) }
        else { content }
    }
}

private extension View {
    /// Segment text: 13 / 650 (semibold is the nearest named weight), tabular digits, one line. The chip takes its
    /// ideal width through a `layoutPriority` at the call site, never through `.fixedSize()` (`fixed-size-in-header-row`).
    func segmentText() -> some View {
        font(.system(size: 13, weight: .semibold))
            .monospacedDigit()
            .lineLimit(1)
    }
}

// MARK: - Temperature gauge (design 7.12)

/// Two zones on the shared scale (`SocReadout.gaugeLowC` to `gaugeHighC`, 30 to 110 °C): normal up to
/// `CPULoad.socWarmC` (100 °C), warm above it, gap 2, height 4. Hot is not a temperature range (it comes from
/// macOS's thermal state), so zone 2 paints the segment holding the marker in the hot colour. The segment holding the
/// marker is at full opacity, the other at 28 %. The marker is a fixed 2 x 10 shape moved by position only, placed
/// on the drawn segments (`markerCenter`) so a reading never lands in the gap or in the wrong segment, and it always
/// shows the real temperature. `width` is 30 in the page bar and 34 on Home.
struct SocTemperatureGauge: View {
    let zone: Int
    let markerX: Double
    let width: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.socReducedMotion) private var fixtureMotion
    @Environment(\.socFrozen) private var frozen

    private static let gap: CGFloat = 2
    private static let zoneColors: [Color] = [DS3.green, DS3.amber]

    /// Widths of the normal and warm segments for `width`, split at the shared scale's warm boundary.
    static func segmentWidths(width: CGFloat) -> (normal: CGFloat, warm: CGFloat) {
        let usable = max(0, width - gap)
        let normal = usable * CGFloat(SocReadout.warmMarkerX)
        return (normal, usable - normal)
    }

    /// 0 when `markerX` is below the warm boundary, else 1.
    static func segment(markerX: Double) -> Int {
        min(1, max(0, markerX)) >= SocReadout.warmMarkerX ? 1 : 0
    }

    /// Centre x of the marker: below the warm boundary the fraction maps linearly onto the normal segment, at or above
    /// it onto the warm segment (after the gap). 0 → 0, the boundary → start of the warm segment, 1 → `width`.
    static func markerCenter(markerX: Double, width: CGFloat) -> CGFloat {
        let f = min(1, max(0, markerX)), w = SocReadout.warmMarkerX
        let seg = segmentWidths(width: width)
        if f < w { return CGFloat(f / w) * seg.normal }
        return seg.normal + gap + CGFloat((f - w) / (1 - w)) * seg.warm
    }

    var body: some View {
        let seg = Self.segmentWidths(width: width)
        let lit = Self.segment(markerX: markerX)
        let moves = !reduceMotion && !fixtureMotion && !frozen
        HStack(spacing: Self.gap) {
            ForEach(0..<2, id: \.self) { i in
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(i == lit && zone == 2 ? DS3.hot : Self.zoneColors[i])
                    .opacity(i == lit ? 1 : 0.28)
                    .animation(frozen ? nil : SocMotion.hover, value: lit)
                    .animation(frozen ? nil : SocMotion.hover, value: zone)
                    .frame(width: i == 0 ? seg.normal : seg.warm, height: 4)
            }
        }
        .frame(width: width, height: 4, alignment: .leading)
        .overlay(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 1)
                .fill(DS3.ink)
                .frame(width: 2, height: 10)
                .background(RoundedRectangle(cornerRadius: 2).fill(DS3.glassStrong).frame(width: 4, height: 12))
                .offset(x: Self.markerCenter(markerX: markerX, width: width) - 1, y: -3)
                .animation(moves ? SocMotion.data : nil, value: markerX)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Thermal rail (design 7.12)

/// Four steps (normal, elevated, high, critical), 4 pt tall, gap 2. Steps up to and including `step` take `tone`,
/// the rest `DS3.track`. `stepWidth` is 7 in the page bar and 9 on Home.
struct SocThermalRail: View {
    let step: Int
    let tone: Color
    let stepWidth: CGFloat
    @Environment(\.socFrozen) private var frozen

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<4, id: \.self) { i in
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(i <= step ? tone : DS3.track)
                    .animation(frozen ? nil : SocMotion.hover, value: step)
                    .frame(width: stepWidth, height: 4)
            }
        }
        .accessibilityHidden(true)
    }
}
