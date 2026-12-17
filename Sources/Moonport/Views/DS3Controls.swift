// Views/DS3Controls.swift
// IPHONE-DESIGN: DS v3 controls (buttons, tag, card, bar, phone glyph). Used by iPhone mode;
// APP-REDESIGN will reuse them later.

import SwiftUI

// MARK: - Buttons

struct DS3ButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, danger, dangerSolid, text, outline }

    var kind: Kind
    var height: CGFloat
    var hPad: CGFloat
    var fontSize: CGFloat = 13
    var glow = false
    var topRim: Double = 0.6
    var disabledOpacity: Double = 0.45
    /// REDESIGN-SYSTEM: a secondary button whose label and ring turn red under the pointer (row «Delete»).
    var dangerOnHover = false
    /// Moonport Welcome "Move to Trash": `hotInk` label always, hover fill hot 12 %.
    var dangerInk = false
    /// BATTERY-PAGE-DESIGN: a press scale other than `DS3Motion.pressScale`; also switches the press animation to
    /// a 0.15 s `tick` curve.
    var pressScale: CGFloat? = nil
    var storageStyle = false

    func makeBody(configuration: Configuration) -> some View {
        DS3ButtonBody(configuration: configuration, style: self)
    }
}

private struct DS3ButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let style: DS3ButtonStyle
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.batteryMotion) private var batteryMotion
    @Environment(\.batteryScoped) private var batteryScoped
    @State private var hover = false

    /// A custom `pressScale` (Battery page) and every button inside the Battery page follow the page's motion scope:
    /// no press animation or hover fade when frozen or paused.
    private var pressAllowed: Bool { !reduceMotion && ((style.pressScale == nil && !batteryScoped) || batteryMotion) }
    /// The hover colour transition; none while the Battery page's motion is off.
    private func hoverFade(_ duration: Double) -> Animation? { batteryScoped && !batteryMotion ? nil : .easeOut(duration: duration) }

    var body: some View {
        base
            .scaleEffect(configuration.isPressed && pressAllowed ? (style.pressScale ?? DS3Motion.pressScale) : 1)
            .animation(pressAllowed ? (style.pressScale == nil ? DS3Motion.press : CubicBezierCurve.tick.animation(0.15)) : nil,
                       value: configuration.isPressed)
            .opacity(isEnabled ? 1 : style.disabledOpacity)
    }

    @ViewBuilder private var base: some View {
        switch style.kind {
        case .primary:
            if style.glow {
                primary.ds3Elevation(.primaryGlow, in: Capsule())
            } else {
                primary
            }
        case .secondary:
            if style.dangerInk {
                label(DS3.hotInk)
                    .background(Capsule().fill(hover ? DS3.hot.opacity(0.12) : DS3.chip))
                    .ds3InsetRims(Capsule(), top: style.topRim > 0 ? DS3.rimMid : nil, ring: DS3.lineStrong)
                    .contentShape(Capsule())
                    .onHover { hover = $0 }
                    .animation(hoverFade(reduceMotion ? 0.12 : 0.14), value: hover)
            } else if style.dangerOnHover {
                // Colour only, 0.12 s under Reduce Motion (`reduce-motion`).
                let hot = hover
                secondary(ink: hot ? DS3.hotInk : DS3.ink, ring: hot ? DS3.hot.opacity(0.45) : DS3.lineStrong)
                    .onHover { hover = $0 }
                    .animation(hoverFade(reduceMotion ? 0.12 : 0.14), value: hover)
            } else {
                secondary(ink: DS3.ink, ring: DS3.lineStrong)
            }
        case .danger:
            label(DS3.hotInk)
                .background(Capsule().fill(DS3.hot.opacity(0.14)))
                .ds3InsetRims(Capsule(), ring: DS3.hot.opacity(0.45))
                .contentShape(Capsule())
        case .dangerSolid:
            label(.white)
                .background(Capsule().fill(style.storageStyle ? StorageColors.danger : DS3.hot))
                .ds3InsetRims(Capsule(), top: style.topRim > 0 ? .white.opacity(0.35) : nil)
                .contentShape(Capsule())
        case .outline:
            // Transparent capsule with a .5 pt strong hairline and accent text (System › «Reset to defaults»).
            label(DS3.accentInk)
                .ds3InsetRims(Capsule(), ring: DS3.lineStrong)
                .contentShape(Capsule())
        case .text:
            label(DS3.accentInk)
                .background(Capsule().fill(hover ? DS3.chip : Color.clear))
                .contentShape(Capsule())
                .onHover { hover = $0 }
                .animation(hoverFade(0.12), value: hover)
        }
    }

    private func secondary(ink: Color, ring: Color) -> some View {
        label(ink)
            .background(Capsule().fill(DS3.chip))
            .ds3InsetRims(Capsule(), top: style.topRim > 0 ? DS3.rimMid : nil, ring: ring)
            .contentShape(Capsule())
    }

    private var primary: some View {
        label(.white)
            .background(
                Capsule().fill(
                    LinearGradient(
                        stops: style.storageStyle ? StorageColors.primary : [.init(color: DS3.primaryTop, location: 0), .init(color: DS3.accentSolid, location: 0.62)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            )
            .ds3InsetRims(Capsule(), top: .white.opacity(style.topRim))
            .contentShape(Capsule())
    }

    private func label(_ ink: Color) -> some View {
        configuration.label
            .font(.system(size: style.fontSize, weight: .semibold))
            .foregroundStyle(ink)
            .lineLimit(1)
            .padding(.horizontal, style.hPad)
            .frame(height: style.height)
    }
}

/// 32 x 19 switch of the mockup (System › Energy table): `track` off, `accentSolid` on, a 15 pt white knob that
/// springs between 2 and 15 pt. `dirty` (value differs from the saved one) fills amber and adds a 1.5 pt amber ring
/// outside the capsule. Drawn rather than the system switch, whose on-colour follows window focus and the
/// accessibility tint and cannot carry the dirty ring.
struct DS3Switch: View {
    /// Geometry: `energy` is the System › Energy table switch (32 × 19), `settings` the Settings window rows
    /// (`Settings.dc.html:95-96`: 34 × 21, knob 17 at left 2, translateX 13).
    enum Metrics {
        case energy, settings
        var width: CGFloat { self == .energy ? 32 : 34 }
        var height: CGFloat { self == .energy ? 19 : 21 }
        var knob: CGFloat { self == .energy ? 15 : 17 }
        var onX: CGFloat { 15 }
    }

    @Binding var isOn: Bool
    var dirty = false
    var label: String
    var metrics: Metrics = .energy
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button { isOn.toggle() } label: {
            ZStack(alignment: .leading) {
                Capsule(style: .circular).fill(isOn ? (dirty ? DS3.amber : DS3.accentSolid) : DS3.track)
                Circle()
                    .fill(Color.white)
                    .frame(width: metrics.knob, height: metrics.knob)
                    .shadow(color: .black.opacity(0.25), radius: 1.5, y: 1)
                    .offset(x: isOn ? metrics.onX : 2)
                if dirty {
                    // CSS `0 0 0 1.5px` outside the capsule: a 1.5 pt stroke on a capsule 3 pt larger each way.
                    Capsule(style: .circular).stroke(DS3.amber, lineWidth: 1.5)
                        .frame(width: metrics.width + 1.5, height: metrics.height + 1.5)
                        .frame(width: metrics.width, height: metrics.height)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: metrics.width, height: metrics.height)
            .contentShape(Capsule(style: .circular))
            .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.3, dampingFraction: 0.62), value: isOn)
            .animation(.easeOut(duration: reduceMotion ? 0.01 : 0.18), value: dirty)
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.45)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(isOn ? "1" : "0")
        .accessibilityAddTraits(.isToggle)
    }
}

struct DS3CircleButtonStyle: ButtonStyle {
    var diameter: CGFloat
    var disabledOpacity: Double = 0.45
    var ring: Color = DS3.line
    var topRim: Color? = nil
    var fill: Color = DS3.chip
    /// BATTERY-PAGE-DESIGN: same meaning as `DS3ButtonStyle.pressScale`.
    var pressScale: CGFloat? = nil

    func makeBody(configuration: Configuration) -> some View {
        DS3CircleButtonBody(configuration: configuration, style: self)
    }
}

private struct DS3CircleButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let style: DS3CircleButtonStyle
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.batteryMotion) private var batteryMotion
    @Environment(\.batteryScoped) private var batteryScoped

    private var pressAllowed: Bool { !reduceMotion && ((style.pressScale == nil && !batteryScoped) || batteryMotion) }

    var body: some View {
        configuration.label
            .frame(width: style.diameter, height: style.diameter)
            .background(Circle().fill(style.fill))
            .ds3InsetRims(Circle(), top: style.topRim, ring: style.ring)
            .contentShape(Circle())
            .scaleEffect(configuration.isPressed && pressAllowed ? (style.pressScale ?? DS3Motion.pressScale) : 1)
            .animation(pressAllowed ? (style.pressScale == nil ? DS3Motion.press : CubicBezierCurve.tick.animation(0.15)) : nil,
                       value: configuration.isPressed)
            .opacity(isEnabled ? 1 : style.disabledOpacity)
    }
}

/// Big device tile: lifts under the pointer, presses in on click. Hover probe stays on the resting frame
/// (`hover-offset-hit-test`): the outer wrapper owns `contentShape`/`onHover`, the inner content is offset.
/// `pinned` holds the hover pose while the tile's menu panel is open (IPHONE-UNLINK); Reduce Motion still drops it.
struct DS3TileButtonStyle: ButtonStyle {
    var pinned = false

    func makeBody(configuration: Configuration) -> some View {
        DS3TileButtonBody(configuration: configuration, pinned: pinned)
    }
}

private struct DS3TileButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let pinned: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hover = false

    var body: some View {
        let lifted = hover || pinned
        return ZStack {
            configuration.label
                .geometryGroup()
                .scaleEffect(reduceMotion ? 1 : (configuration.isPressed ? DS3Motion.tilePressScale : (lifted ? DS3Motion.tileHoverScale : 1)))
                .offset(y: (!reduceMotion && lifted && !configuration.isPressed) ? DS3Motion.tileHoverLift : 0)
        }
        .contentShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
        .onHover { hover = $0 }
        .animation(reduceMotion ? nil : DS3Motion.tile, value: lifted)
        .animation(reduceMotion ? nil : DS3Motion.tile, value: configuration.isPressed)
    }
}

// MARK: - Width probe

/// Ideal width of a small label, measured once per key through an offscreen hosting controller (same technique as
/// `attnTipContentWidth`, HoverTip.swift). Static per string + font, never read from live layout, so a slot framed
/// to it is not measured-size feedback (RESIZE-MOTION §3.3). Key = the text (or symbol name) + font description.
@MainActor
func ds3IdealWidth<V: View>(key: String, @ViewBuilder _ content: () -> V) -> CGFloat {
    if let w = DS3WidthProbeCache.widths[key] { return w }
    let probe = NSHostingController(rootView: content())
    let w = ceil(probe.sizeThatFits(in: CGSize(width: CGFloat.greatestFiniteMagnitude,
                                               height: CGFloat.greatestFiniteMagnitude)).width)
    DS3WidthProbeCache.widths[key] = w
    return w
}

@MainActor
enum DS3WidthProbeCache { static var widths: [String: CGFloat] = [:] }

// MARK: - Tag

struct DS3Tag: View {
    enum Tone { case accent, neutral, amber, hot, green }

    let tone: Tone
    let text: String
    var pulse = false
    var vPad: CGFloat = 4
    var hPad: CGFloat = 11

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Pulse {
        var scale: CGFloat = 1
        var opacity: Double = DS3Motion.pulseOpacityFrom
    }

    var body: some View {
        HStack(spacing: 7) {
            dot
            Text(text)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(tone.ink)
                .lineLimit(1)
        }
        .padding(.vertical, vPad)
        .padding(.horizontal, hPad)
        .ds3TagSurface(tone)
    }

    private var dot: some View {
        Circle()
            .fill(tone.dot)
            .frame(width: 7, height: 7)
            .background {
                if pulse && !reduceMotion && !DS3Motion.isFrozen {
                    KeyframeAnimator(initialValue: Pulse(), repeating: true) { v in
                        Circle().fill(DS3.accent).scaleEffect(v.scale).opacity(v.opacity)
                    } keyframes: { _ in
                        KeyframeTrack(\.scale) {
                            CubicKeyframe(DS3Motion.pulseScale, duration: DS3Motion.pulseRise)
                            LinearKeyframe(DS3Motion.pulseScale, duration: DS3Motion.pulseHold)
                        }
                        KeyframeTrack(\.opacity) {
                            CubicKeyframe(0, duration: DS3Motion.pulseRise)
                            LinearKeyframe(0, duration: DS3Motion.pulseHold)
                        }
                    }
                }
            }
    }
}

extension DS3Tag.Tone {
    var ink: Color {
        switch self {
        case .accent: return DS3.accentInk
        case .neutral: return DS3.inkSoft
        case .amber: return DS3.amberInk
        case .hot: return DS3.hotInk
        case .green: return DS3.greenInk
        }
    }

    var dot: Color {
        switch self {
        case .accent: return DS3.accent
        case .neutral: return DS3.muted
        case .amber: return DS3.amber
        case .hot: return DS3.hot
        case .green: return DS3.green
        }
    }
}

extension View {
    /// The `DS3Tag` capsule surface. `tint` replaces the tone's own fill colour for the tinted tones (`DS3StatusTag`).
    @ViewBuilder func ds3TagSurface(_ tone: DS3Tag.Tone, tint: Color? = nil) -> some View {
        switch tone {
        case .accent:
            ds3TintPanel(tint ?? DS3.accent, from: 0.26, to: 0.11, ring: 0.45, cornerRadius: 999, top: .white.opacity(0.45))
        case .neutral:
            background(Capsule().fill(DS3.chip))
                .ds3InsetRims(Capsule(), top: DS3.rimMid, ring: DS3.lineStrong)
        case .amber:
            ds3TintPanel(tint ?? DS3.amber, from: 0.26, to: 0.11, ring: 0.45, cornerRadius: 999, top: .white.opacity(0.40))
        case .hot:
            ds3TintPanel(tint ?? DS3.hot, from: 0.26, to: 0.11, ring: 0.45, cornerRadius: 999, top: .white.opacity(0.40))
        case .green:
            ds3TintPanel(tint ?? DS3.green, from: 0.26, to: 0.11, ring: 0.45, cornerRadius: 999, top: .white.opacity(0.40))
        }
    }
}

// MARK: - Status tag

/// Reveals its one subview from the leading edge: width `open × ideal width`, ideal height. Animatable, so a SwiftUI
/// animation of `open` grows the label while its content keeps its natural size (clipped by the caller).
struct DS3RevealLayout: Layout {
    var open: CGFloat

    var animatableData: CGFloat {
        get { open }
        set { open = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let s = subviews.first else { return .zero }
        let ideal = s.sizeThatFits(.unspecified)
        return CGSize(width: ideal.width * min(max(open, 0), 1), height: ideal.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let s = subviews.first else { return }
        let ideal = s.sizeThatFits(.unspecified)
        s.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(ideal))
    }
}

/// Opt-in status capsule (MEMORY-PAGE-DESIGN): dot + text that shrinks to the dot alone, as a button or a plain span.
/// Green, amber and hot take the v34 status colours (dot, tinted surface); their text uses the package's light-theme ink
/// variants in the light theme (BATTERY-PAGE-DESIGN D25). `DS3Tag` elsewhere keeps its tones. The text shows when the page
/// asks for it (`form`), on hover, on keyboard focus and with Increase Contrast; the change animates (S3 table).
struct DS3StatusTag: View {
    enum Form { case expanded, compact }

    let tone: DS3Tag.Tone
    let text: String
    var form: Form = .expanded
    var action: (() -> Void)? = nil
    /// False while the page is not visible (`model.isPaused`): a tone change then snaps instead of fading.
    var animated = true
    /// VoiceOver label when it differs from the visible text (a capsule that also says where it goes); `.help` stays `text`.
    var a11yLabel: String? = nil
    var storageStyle = false
    var showFocus = false
    var inert = false

    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.ds3ContrastOverride) private var contrastOverride
    @State private var hovering = false
    @FocusState private var focused: Bool

    private var increased: Bool { (contrastOverride ?? systemContrast) == .increased }

    /// A span (no action) is always expanded: a compact dot has no text to read and no hit area of its own.
    private var expanded: Bool { action == nil || increased || form == .expanded || hovering || focused || showFocus }

    private var tag: some View {
        DS3StatusTagBody(tone: tone, text: text, expanded: expanded, increased: increased, animated: animated, storageStyle: storageStyle)
    }

    /// Keyboard focus ring: the capsule outline, 2 pt outside the tag, in both forms. An overlay takes no hits.
    private var focusRing: some View {
        Capsule()
            .strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: storageStyle ? 2 : 3)
            .padding(storageStyle ? -3 : -2)
            .opacity(focused || showFocus ? 1 : 0)
            .allowsHitTesting(false)
    }

    /// One subtree whether or not there is an action (`action` nil <-> non-nil must not re-create the tag body, or the
    /// 0.12 s tone feedback is lost): without an action the button is disabled and gets no pointer events (no press, no
    /// no-op activation, no default accessibility action), is unfocusable and not announced as a button.
    var body: some View {
        let interactive = action != nil && !inert
        Button(action: action ?? {}) {
            tag
                .overlay { focusRing }
                .frame(minWidth: action != nil ? 31 : nil, minHeight: action != nil ? 31 : nil)
                .contentShape(Rectangle())
        }
        .buttonStyle(DS3StatusTagButtonStyle())
        .allowsHitTesting(interactive)
        .disabled(!interactive)   // no default accessibility action either: nothing to activate
        // `.activate`: a mouse click never gives focus (the default `.automatic` takes it on click on macOS, and
        // `focused` would hold the tag expanded with a rectangular system ring). Tab under Full Keyboard Access
        // still focuses it. The system ring is replaced by `focusRing`, which follows the capsule.
        .focusable(interactive, interactions: .activate)
        .focusEffectDisabled()
        .focused($focused)
        .onHover { hovering = $0 }
        .accessibilityRemoveTraits(interactive ? [] : .isButton)
        .accessibilityLabel(a11yLabel ?? text)
        .help(text)
    }
}

/// The label as it is. `.plain` dims a disabled button's label, and the tag without an action is disabled (so it
/// offers no accessibility action) but must look exactly like the one with an action.
private struct DS3StatusTagButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

/// One view tree for both forms: the label's width, the spacing and the label's opacity and shift are animated
/// `@State` values, so nothing is re-created when the form changes. Starts in the state `expanded` says.
private struct DS3StatusTagBody: View {
    let tone: DS3Tag.Tone
    let text: String
    let expanded: Bool
    let increased: Bool
    let animated: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var reveal: CGFloat
    @State private var spacing: CGFloat
    @State private var labelOpacity: CGFloat
    @State private var labelShift: CGFloat
    /// Tone before the last change, and a counter that triggers its 0.12 s fade-out over the new surface.
    @State private var previousTone: DS3Tag.Tone
    @State private var toneChanges = 0
    /// Counts form changes: a Reduce Motion collapse snaps its geometry after the fade, unless a newer change came first.
    @State private var moveSerial = 0
    @State private var delayedReveal: Task<Void, Never>?

    let storageStyle: Bool

    init(tone: DS3Tag.Tone, text: String, expanded: Bool, increased: Bool, animated: Bool, storageStyle: Bool) {
        self.storageStyle = storageStyle
        self.tone = tone
        self.text = text
        self.expanded = expanded
        self.increased = increased
        self.animated = animated
        _reveal = State(initialValue: expanded ? 1 : 0)
        _spacing = State(initialValue: expanded ? 1 : 0)
        _labelOpacity = State(initialValue: expanded ? 1 : 0)
        _labelShift = State(initialValue: expanded ? 0 : 6)
        _previousTone = State(initialValue: tone)
    }

    private func colour(_ t: DS3Tag.Tone) -> Color {
        let p = MemoryPalette(increased: false)
        switch t {
        case .green: return p.pressure(.low)
        case .amber: return p.pressure(.medium)
        case .hot: return p.pressure(.high)
        case .accent, .neutral: return t.dot
        }
    }

    /// D25: light-theme text of the tinted tones is the package's ink variant; dark keeps the status fill (hot is #FFA097).
    private var ink: Color {
        switch tone {
        case .green: return Color(light: Color(hex: 0x117331), dark: Color(hex: 0x30D158))
        case .amber: return Color(light: Color(hex: 0x794600), dark: Color(hex: 0xFFD541))
        case .hot: return Color(light: Color(hex: 0x92111B), dark: Color(hex: 0xFFA097))
        case .accent, .neutral: return tone.ink
        }
    }

    private var dot: some View {
        Circle().fill(colour(tone)).frame(width: 7, height: 7)
            .overlay {
                // D25: the light green dot gets a thin darker edge so it holds on the pale green surface.
                if tone == .green && colorScheme == .light && !increased {
                    Circle().strokeBorder(Color(hex: 0x117331), lineWidth: 0.75)
                }
            }
            .animation(animated ? .easeOut(duration: 0.12) : nil, value: tone)
    }

    private var label: some View {
        HStack(spacing: 7 * spacing) {
            dot
            DS3RevealLayout(open: reveal) {
                Text(text)
                    .baselineOffset(storageStyle ? 0.45 : 0)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(increased ? DS3.ink : ink)
                    .lineLimit(1)
                    .fixedSize()
            }
            .clipped()
            .opacity(labelOpacity)
            .offset(x: labelShift)
            .accessibilityHidden(true)
        }
        .padding(.horizontal, 8 + 3 * spacing)
        .frame(height: 23)
    }

    var body: some View {
        // The label sits outside every branch (contrast, tone): a branch swap would re-create the dot that owns the
        // 0.12 s colour animation. The branches live in the background only.
        label
            .background { surfaceFill }
            .overlay {
                if increased { Capsule().strokeBorder(MemoryPalette(increased: true).lineStrong, lineWidth: 1) }
            }
            // One observer outside the contrast branches: a branch swap (Increase Contrast toggled while compact)
            // must not drop the observer that is about to fire for the `expanded` change it causes.
            .onChange(of: expanded) { _, now in move(now) }
            .onChange(of: reduceMotion) { _, reduced in
                if storageStyle && reduced { move(expanded) }
            }
            .onDisappear { delayedReveal?.cancel() }
            .onChange(of: tone) { old, _ in
                previousTone = old
                if animated { toneChanges += 1 }
            }
    }

    @ViewBuilder private var surfaceFill: some View {
        if increased {
            Capsule().fill(Color(light: .white, dark: Color(hex: 0x1A1A1E)))
        } else {
            ZStack {
                tagSurface(tone)
                // The previous tone's panel fades out over the new one (the dot and pips change colour the same way).
                tagSurface(previousTone)
                    .keyframeAnimator(initialValue: 0.0, trigger: toneChanges) { content, value in
                        content.opacity(value)
                    } keyframes: { _ in
                        LinearKeyframe(1, duration: 0)
                        CubicKeyframe(0, duration: 0.12)
                    }
            }
        }
    }

    /// The tone's capsule surface. D25: the light green surface is a green 12 % to 6 % tint over `DS3.chip` with the
    /// neutral rims and a 0.6 pt green ring; every other tone and the dark theme use `ds3TagSurface`.
    @ViewBuilder private func tagSurface(_ t: DS3Tag.Tone) -> some View {
        if storageStyle {
            let tint = colour(t)
            Capsule().fill(LinearGradient(colors: [tint.opacity(0.26), tint.opacity(0.11)],
                                          startPoint: .top, endPoint: .bottom))
                .ds3InsetRims(Capsule(), top: DS3.rimMid, ring: tint.opacity(0.45), ringWidth: 0.6)
        } else if t == .green && colorScheme == .light {
            let green = colour(.green)
            Color.clear
                .background {
                    ZStack {
                        Capsule().fill(DS3.chip)
                        Capsule().fill(LinearGradient(colors: [green.opacity(0.12), green.opacity(0.06)],
                                                      startPoint: .top, endPoint: .bottom))
                    }
                }
                .ds3InsetRims(Capsule(), top: DS3.rimMid, ring: green.opacity(0.45), ringWidth: 0.6)
        } else {
            Color.clear.ds3TagSurface(t, tint: colour(t))
        }
    }

    /// The S3 table's tag rows. Reduce Motion snaps the geometry and keeps a 0.12 s fade of the label.
    private func move(_ now: Bool) {
        delayedReveal?.cancel()
        if storageStyle && (!animated || reduceMotion || DS3Motion.isFrozen) {
            reveal = now ? 1 : 0
            spacing = reveal
            labelOpacity = reveal
            labelShift = now ? 0 : 6
            return
        }
        moveSerial += 1
        if reduceMotion || DS3Motion.isFrozen {
            let snapGeometry = {
                withAnimation(nil) {
                    reveal = now ? 1 : 0
                    spacing = now ? 1 : 0
                    labelShift = now ? 0 : 6
                }
            }
            withAnimation(DS3Motion.isFrozen ? nil : .easeOut(duration: 0.12)) { labelOpacity = now ? 1 : 0 }
            if now || DS3Motion.isFrozen {
                snapGeometry()
            } else {
                // Collapsing: the label fades first, then the width goes (a clipped width would hide the fade at once).
                let serial = moveSerial
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(120))
                    if serial == moveSerial { snapGeometry() }
                }
            }
        } else if now {
            withAnimation(CubicBezierCurve.tick.animation(0.38)) { reveal = 1 }
            withAnimation(.easeOut(duration: 0.19)) { spacing = 1 }
            if storageStyle {
                delayedReveal = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeOut(duration: 0.24)) {
                        labelOpacity = 1
                        labelShift = 0
                    }
                }
                return
            }
            withAnimation(.easeOut(duration: 0.24).delay(0.15)) {
                labelOpacity = 1
                labelShift = 0
            }
        } else {
            withAnimation(CubicBezierCurve.tick.animation(0.38)) { reveal = 0 }
            withAnimation(.easeOut(duration: 0.19)) {
                spacing = 0
                labelShift = 6
            }
            withAnimation(.easeOut(duration: 0.12)) { labelOpacity = 0 }
        }
    }
}

// MARK: - Card

struct DS3Card<Trailing: View, Content: View>: View {
    let title: String
    var caption: String? = nil
    var spacing: CGFloat = 16
    var fillsHeight = false
    @ViewBuilder var trailing: () -> Trailing
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            HStack(alignment: .center, spacing: 10) {
                Text(title)
                    .font(.system(size: 18, weight: .bold))
                    .tracking(-0.22)
                    .foregroundStyle(DS3.ink)
                    .lineLimit(1)
                if let caption {
                    Text(caption)
                        .font(.system(size: 13))
                        .foregroundStyle(DS3.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                trailing().layoutPriority(1)
            }
            .frame(minHeight: 32)
            content()
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: fillsHeight ? .infinity : nil, alignment: fillsHeight ? .topLeading : .leading)
        .ds3GlassCard(cornerRadius: 30)
    }
}

extension DS3Card where Trailing == EmptyView {
    init(title: String, caption: String? = nil, spacing: CGFloat = 16, fillsHeight: Bool = false, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, caption: caption, spacing: spacing, fillsHeight: fillsHeight, trailing: { EmptyView() }, content: content)
    }
}

// MARK: - Bar

/// Proportional bar. The fill is an `.overlay` with its own `GeometryReader`, so the bar never feeds
/// its measured size back into layout (`no-measured-size-feedback`).
struct DS3Bar: View {
    let fraction: Double
    var height: CGFloat = 5
    var fill: AnyShapeStyle
    var recessed = false

    var body: some View {
        Capsule().fill(DS3.track)
            .frame(height: height)
            .overlay(alignment: .leading) {
                GeometryReader { g in
                    Capsule().fill(fill).frame(width: g.size.width * min(max(fraction, 0), 1))
                }
            }
            .overlay {
                if recessed {
                    Capsule().stroke(Color.black.opacity(0.1), lineWidth: 2).blur(radius: 1).offset(y: 1).mask(Capsule())
                }
            }
    }
}

// MARK: - Phone glyph

/// The design's phone picture drawn from shapes; draws its own rounded box.
struct IPhoneGlyph: View {
    enum Size { case tile, header, notice }

    let size: Size
    let tint: Color
    var tinted: Bool

    private var box: CGFloat {
        switch size {
        case .tile: return 52
        case .header: return 44
        case .notice: return 72
        }
    }

    private var boxRadius: CGFloat {
        switch size {
        case .tile: return 18
        case .header: return 16
        case .notice: return 24
        }
    }

    private var outline: (w: CGFloat, h: CGFloat, radius: CGFloat, border: CGFloat) {
        switch size {
        case .tile: return (20, 32, 6, 2)
        case .header: return (17, 27, 5, 2)
        case .notice: return (28, 44, 8, 2.5)
        }
    }

    private var notch: (w: CGFloat, h: CGFloat, top: CGFloat) {
        switch size {
        case .tile: return (7, 2.5, 3)
        case .header: return (6, 2, 2.5)
        case .notice: return (9, 3, 4)
        }
    }

    private var boxFill: AnyShapeStyle {
        tinted
            ? AnyShapeStyle(LinearGradient(colors: [DS3.accent.opacity(0.22), DS3.accent.opacity(0.08)], startPoint: .top, endPoint: .bottom))
            : AnyShapeStyle(DS3.chip)
    }

    var body: some View {
        let o = outline
        let n = notch
        let shape = RoundedRectangle(cornerRadius: boxRadius, style: .continuous)
        ZStack {
            Color.clear
                .background(shape.fill(boxFill))
                .ds3InsetRims(shape, top: DS3.rimHi, ring: DS3.lineStrong)
            RoundedRectangle(cornerRadius: o.radius, style: .continuous)
                .strokeBorder(tint, lineWidth: o.border)
                .frame(width: o.w, height: o.h)
                .overlay(alignment: .top) {
                    Capsule().fill(tint).frame(width: n.w, height: n.h).padding(.top, n.top)
                }
        }
        .frame(width: box, height: box)
        .accessibilityHidden(true)
    }
}
