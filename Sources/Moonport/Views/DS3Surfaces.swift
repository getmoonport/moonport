// Views/DS3Surfaces.swift
// IPHONE-DESIGN: DS v3 surfaces (hand-drawn shadows, inset rims, glass card, pointer-light rim sprite,
// static orbs, entrance motion). Used by iPhone mode; APP-REDESIGN will reuse them later.

import SwiftUI
import AppKit
import Observation

// MARK: - Pointer tracker

@MainActor @Observable final class DS3PointerAccess {
    var session: UInt64? = nil
}

/// The root's native input view feeds the pointer in `DS3.windowSpace`. Rims are re-aimed imperatively (D6)
/// while the window owns an input session, with one re-aim 0.15 s after the last local scroll event.
@MainActor
final class DS3PointerTracker {
    /// Window-space pointer location, nil outside the window.
    private(set) var location: CGPoint?

    private var rims: [ObjectIdentifier: DS3RimModel] = [:]
    private var isScrolling = false
    private var scrollEnd: DispatchWorkItem?
    private var monitor: Any?
    let access = DS3PointerAccess()
    private(set) weak var source: DS3PointerInputView?
    private(set) var session: UInt64?
    private(set) var sessionStartedAt: TimeInterval?
    private(set) var pending: UInt64?
    private(set) var installs: UInt64 = 0
    private(set) var aims: UInt64 = 0
    private var serial: UInt64 = 0
    private var publication: Task<Void, Never>?

    var hasMonitor: Bool { monitor != nil }
    var hasSettle: Bool { scrollEnd != nil }
    var scrolling: Bool { isScrolling }

    private func publish() {
        publication?.cancel()
        let id = session
        publication = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self, self.session == id else { return }
            if self.access.session != id { self.access.session = id }
            self.publication = nil
        }
    }

    func start(in view: DS3PointerInputView) {
        guard let window = view.window, view.isAttached(to: window), source !== view else { return }
        stop()
        serial &+= 1
        let id = serial
        guard let token = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.scrolled(in: event.window, session: id) }
            return event
        }) else { return }
        monitor = token
        source = view
        sessionStartedAt = ProcessInfo.processInfo.systemUptime
        session = id
        installs += 1
        view.installHover()
        publish()
    }

    func stop() {
        guard session != nil else { return }
        session = nil
        sessionStartedAt = nil
        source?.removeHover()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        source = nil
        scrollEnd?.cancel()
        scrollEnd = nil
        pending = nil
        isScrolling = false
        location = nil
        rims.removeAll()
        publish()
    }

    func beginCover(_ commit: () -> Void) {
        let view = source
        let attachment = view?.attachment
        stop()
        commit()
        if let view, let attachment {
            Task { @MainActor [weak self, weak view] in
                guard let self, self.session == nil, let view, view.tracker === self, view.attachment == attachment,
                      let window = view.window, view.isAttached(to: window) else { return }
                view.refresh()
            }
        }
    }

    func register(_ m: DS3RimModel, session id: UInt64) {
        let key = ObjectIdentifier(m)
        guard session == id, rims[key] == nil else { return }
        rims[key] = m
        if !isScrolling {
            aims += 1
            m.aim(at: location)
        }
    }

    func unregister(_ m: DS3RimModel, session id: UInt64) {
        guard session == id else { return }
        rims[ObjectIdentifier(m)] = nil
    }

    /// Rims currently registered (HiddenContentTests: only the shown page's rims may be here).
    var registeredCount: Int { rims.count }

    /// Reports the pointer; re-aims only when the location actually changed (D7) and no scroll is in flight.
    func pointer(_ p: CGPoint?) {
        guard session != nil, p != location else { return }
        location = p
        guard !isScrolling else { return }
        aimAll()
    }

    func scrolled(in window: NSWindow?, session id: UInt64) {
        guard session == id, let window, window === source?.window else { return }
        scrollEnd?.cancel()
        serial &+= 1
        let job = serial
        pending = job
        isScrolling = true
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.scrollEnded(job) }
        }
        scrollEnd = work
        DispatchQueue.main.asyncAfter(deadline: .now() + DS3Motion.rimScrollSettle, execute: work)
    }

    func scrollEnded(_ job: UInt64) {
        guard session != nil, let source, let window = source.window, source.isAttached(to: window),
              pending == job, scrollEnd?.isCancelled == false else { return }
        pending = nil
        scrollEnd = nil
        isScrolling = false
        aimAll()
    }

    private func aimAll() {
        for m in rims.values {
            aims += 1
            m.aim(at: location)
        }
    }
}

/// One rim's window-space frame and its layer view; the tracker calls `aim(at:)` directly.
@MainActor
final class DS3RimModel {
    var rect = CGRect.zero
    weak var view: DS3RimView?

    func aim(at p: CGPoint?) {
        guard let view else { return }
        view.aim(to: p.map { RimLight.localPoint($0, in: rect) })
    }
}

struct DS3PointerFacts: Equatable {
    let active, visible, minimized, exposed, key: Bool

    var eligible: Bool { active && visible && !minimized && exposed && key }

    @MainActor static func read(_ window: NSWindow) -> DS3PointerFacts {
        DS3PointerFacts(active: NSApp.isActive, visible: window.isVisible, minimized: window.isMiniaturized,
                        exposed: window.occlusionState.contains(.visible), key: window.isKeyWindow)
    }
}

@MainActor final class DS3PointerInputView: NSView {
    weak var tracker: DS3PointerTracker?
    private weak var owner: NSWindow?
    private weak var closedWindow: NSWindow?
    private var enabled = false
    private var facts: (@MainActor (NSWindow) -> DS3PointerFacts)?
    private var observations: [NSObjectProtocol] = []
    private(set) var area: NSTrackingArea?
    private(set) var attachment: UInt64 = 0
    private var losses: Set<Notification.Name> = []

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(_ tracker: DS3PointerTracker, enabled: Bool, facts: (@MainActor (NSWindow) -> DS3PointerFacts)?) {
        if self.tracker !== tracker, self.tracker?.source === self { self.tracker?.stop() }
        self.tracker = tracker
        self.enabled = enabled
        self.facts = facts
        guard let window, window !== closedWindow else { return }
        if owner === window { refresh() }
        else { attach(to: window) }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window !== newWindow { detach() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, window !== closedWindow, owner !== window else { return }
        attach(to: window)
    }

    fileprivate func isAttached(to window: NSWindow) -> Bool {
        owner === window && self.window === window && closedWindow !== window
    }

    private func attach(to window: NSWindow) {
        detach()
        owner = window
        let id = attachment
        let center = NotificationCenter.default
        let windowEvents = [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                            NSWindow.didDeminiaturizeNotification, NSWindow.didBecomeKeyNotification,
                            NSWindow.didResignKeyNotification, NSWindow.willCloseNotification]
        let appEvents = [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification]
        for (events, object) in [(windowEvents, window as AnyObject), (appEvents, NSApplication.shared as AnyObject)] {
            for name in events {
                observations.append(center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.attachment == id else { return }
                        self.refresh(name)
                    }
                })
            }
        }
        refresh()
    }

    func detach() {
        attachment &+= 1
        losses.removeAll()
        for observation in observations { NotificationCenter.default.removeObserver(observation) }
        observations.removeAll()
        if tracker?.source === self { tracker?.stop() }
        owner = nil
    }

    fileprivate func dismantle() {
        detach()
        tracker = nil
        facts = nil
    }

    func refresh(_ event: Notification.Name? = nil) {
        guard let owner, isAttached(to: owner) else { return }
        if event == NSWindow.willCloseNotification {
            closedWindow = owner
            detach()
            return
        }
        if facts != nil {
            switch event {
            case NSWindow.didResignKeyNotification, NSWindow.didMiniaturizeNotification,
                 NSApplication.didResignActiveNotification:
                if let event { losses.insert(event) }
            case NSWindow.didBecomeKeyNotification:
                losses.remove(NSWindow.didResignKeyNotification)
            case NSWindow.didDeminiaturizeNotification:
                losses.remove(NSWindow.didMiniaturizeNotification)
            case NSApplication.didBecomeActiveNotification:
                losses.remove(NSApplication.didResignActiveNotification)
            default:
                break
            }
        }
        let eligible = facts?(owner).eligible ?? true
        if enabled && eligible && losses.isEmpty {
            tracker?.start(in: self)
        } else if tracker?.source === self {
            tracker?.stop()
        }
    }

    func installHover() {
        guard area == nil else { return }
        let tracking = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow,
                                     .mouseEnteredAndExited, .mouseMoved, .enabledDuringMouseDrag],
                                     owner: self, userInfo: nil)
        addTrackingArea(tracking)
        area = tracking
    }

    func removeHover() {
        guard let area else { return }
        removeTrackingArea(area)
        self.area = nil
    }

    override func mouseEntered(with event: NSEvent) {
        guard let area, event.trackingArea === area else { return }
        mouseMoved(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        guard let tracker, tracker.source === self, let owner, event.window === owner, area != nil,
              let startedAt = tracker.sessionStartedAt, event.timestamp >= startedAt else { return }
        let point = convert(event.locationInWindow, from: nil)
        tracker.pointer(bounds.contains(point) ? point : nil)
    }

    override func mouseExited(with event: NSEvent) {
        guard let tracker, tracker.source === self, let owner, event.window === owner,
              let area, event.trackingArea === area else { return }
        tracker.pointer(nil)
    }
}

private struct DS3PointerTrackerKey: EnvironmentKey {
    static let defaultValue: DS3PointerTracker? = nil
}

@MainActor struct DS3PointerBridge: NSViewRepresentable {
    let tracker: DS3PointerTracker
    let enabled: Bool
    let facts: (@MainActor (NSWindow) -> DS3PointerFacts)?

    func makeNSView(context: Context) -> DS3PointerInputView {
        let view = DS3PointerInputView(frame: .zero)
        view.configure(tracker, enabled: enabled, facts: facts)
        return view
    }

    func updateNSView(_ view: DS3PointerInputView, context: Context) {
        view.configure(tracker, enabled: enabled, facts: facts)
    }

    static func dismantleNSView(_ view: DS3PointerInputView, coordinator: ()) {
        view.dismantle()
    }
}

@MainActor struct DS3PointerTrackingModifier: ViewModifier {
    let t: DS3PointerTracker
    let enabled: Bool
    let facts: (@MainActor (NSWindow) -> DS3PointerFacts)?

    func body(content: Content) -> some View {
        content.coordinateSpace(.named(DS3.windowSpace))
            .background {
                DS3PointerBridge(tracker: t, enabled: enabled, facts: facts)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .environment(\.ds3PointerTracker, enabled && t.access.session != nil ? t : nil)
    }
}

extension EnvironmentValues {
    var ds3PointerTracker: DS3PointerTracker? {
        get { self[DS3PointerTrackerKey.self] }
        set { self[DS3PointerTrackerKey.self] = newValue }
    }
}

// MARK: - View modifiers

extension View {
    /// Hand-drawn layered shadow (D5): each layer is a blurred copy of `shape` inset by the CSS spread,
    /// and the shape itself is punched out so nothing shows through a translucent fill.
    /// HISTORY-HOVER-COST: `resolve` maps each shadow colour before use (ImageRenderer needs appearance-resolved colours, D5).
    func ds3Elevation<S: InsettableShape>(_ s: DS3Shadow, in shape: S, resolve: ((Color) -> Color)? = nil) -> some View {
        let layers = s.layers
        return background {
            ZStack {
                ForEach(Array(layers.enumerated()), id: \.offset) { _, l in
                    shape.inset(by: l.inset).fill(resolve?(l.color) ?? l.color).blur(radius: l.radius).offset(y: l.y)
                }
                shape.fill(Color.black).blendMode(.destinationOut)
            }
            .compositingGroup()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    /// IPHONE-UNLINK: the mockup's overlay panel surface (tile menu, restart confirm). See `DS3PopPanel`.
    func ds3PopPanel(cornerRadius: CGFloat) -> some View { modifier(DS3PopPanel(cornerRadius: cornerRadius)) }

    /// RESIZE-FRAME-COST: the `ds3Elevation` stack rendered once into a nine-slice layer; for static card/header shadows only.
    func ds3ElevationSprite(_ s: DS3Shadow, cornerRadius: CGFloat) -> some View {
        background { DS3ShadowSpriteLayer(kind: s, cornerRadius: cornerRadius).allowsHitTesting(false).accessibilityHidden(true) }
    }

    /// CSS `inset 0 1px 0 X` is `top: X`; `inset 0 0 0 .5px X` is `ring: X`; `inset 0 0 0 1px X` is `ring: X, ringWidth: 1`.
    /// The `top:` highlight is a stretched sprite (`DS3StretchSprite`, RESIZE-FRAME-COST).
    func ds3InsetRims<S: InsettableShape>(_ shape: S, top: Color? = nil, ring: Color? = nil, ringWidth: CGFloat = 0.5) -> some View {
        overlay {
            if let ring {
                shape.strokeBorder(ring, lineWidth: ringWidth).allowsHitTesting(false)
            }
        }
        .overlay(alignment: .top) {
            if let top {
                // Top-edge-only highlight: a stretched sprite (`DS3StretchSprite`, RESIZE-FRAME-COST).
                DS3StretchSprite(
                    shape: shape,
                    content: .topRim(
                        stops: RimAmbient.ramp(alpha: 0.55, ground: DS3.rimGroundDark)
                            .map { Gradient.Stop(color: top.opacity($0.multiplier), location: 0.18 * $0.location) },
                        lineWidth: 1
                    )
                )
            }
        }
    }

    /// Quiet inner panel: `DS3.row` fill with a 1 pt `DS3.line` ring.
    func ds3RowPanel(cornerRadius r: CGFloat) -> some View {
        background(RoundedRectangle(cornerRadius: r, style: .continuous).fill(DS3.row))
            .ds3InsetRims(RoundedRectangle(cornerRadius: r, style: .continuous), ring: DS3.line, ringWidth: 1)
    }

    /// Tinted panel: vertical `tone` gradient a -> b, optional 0.5 pt ring in `tone` and top highlight.
    /// For capsules pass `cornerRadius: 999`.
    func ds3TintPanel(_ tone: Color, from a: Double, to b: Double, ring: Double?, cornerRadius r: CGFloat, top: Color? = nil) -> some View {
        background(
            RoundedRectangle(cornerRadius: r, style: .continuous).fill(
                LinearGradient(colors: [tone.opacity(a), tone.opacity(b)], startPoint: .top, endPoint: .bottom)
            )
        )
        .ds3InsetRims(RoundedRectangle(cornerRadius: r, style: .continuous), top: top, ring: ring.map { tone.opacity($0) })
    }

    /// Glass card: material + `glassStrong` tint, pointer rim, card shadow (D4). No `.clipped()` on ancestors:
    /// the shadow bleeds 36 pt below and about 18 pt sideways.
    /// The fill follows the system Liquid Glass slider and Reduce Transparency through GlassSettings (CARD-GLASS-BACKDROP).
    func ds3GlassCard(cornerRadius r: CGFloat) -> some View {
        modifier(DS3GlassCard(cornerRadius: r))
    }

    /// Settings group (`Settings.dc.html:74`): `DS3GlassCard`'s fill with an inset 1 pt `DS3.line` border and no rim or shadow.
    func ds3GlassGroup(cornerRadius r: CGFloat) -> some View {
        modifier(DS3GlassGroup(cornerRadius: r))
    }

    /// The stable root attachment owns native hover and eligibility. Only its active session is passed to rims.
    @MainActor func ds3PointerTracking(_ t: DS3PointerTracker, enabled: Bool = true, facts: (@MainActor (NSWindow) -> DS3PointerFacts)? = nil) -> some View {
        modifier(DS3PointerTrackingModifier(t: t, enabled: enabled, facts: facts))
    }

    /// State-driven entrance (D23): a transition would not fire for content present at first render.
    func ds3Appear(
        delay: Double = 0,
        offset: CGSize = CGSize(width: 0, height: DS3Motion.appearOffsetY),
        scale: CGFloat = DS3Motion.appearScale,
        animation: Animation = DS3Motion.appear
    ) -> some View {
        modifier(DS3Appear(delay: delay, offset: offset, scale: scale, animation: animation))
    }
}

struct DS3Appear: ViewModifier {
    let delay: Double
    let offset: CGSize
    let scale: CGFloat
    let animation: Animation
    /// Test probe (APPEAR-COST R3/R8): entrances started in this process, counted in both branches below so the check
    /// holds on a host with Reduce Motion on (the GitHub runner has it on).
    @MainActor static var entranceStarts = 0
    @State private var shown = false
    /// ENTRANCE-GPU-COST A2: true once the entrance was decided (first geometry callback, the 0.1 s fallback, or Reduce
    /// Motion / harness in `onAppear`); later callbacks change nothing, so a resize after mount has no effect.
    @State private var started = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .scaleEffect(shown ? 1 : scale)
            .offset(shown ? .zero : offset)
            // After the transforms: reads the resting layout frame in one unscaled space (D3).
            .onGeometryChange(for: Bool.self, of: { [started] proxy in
                // Decided once: later scroll and resize updates do no coordinate work.
                started ? false : EntranceFold.startsBelowFold(minY: proxy.frame(in: .scrollView).minY,
                                                               visibleHeight: proxy.bounds(of: .scrollView)?.height)
            }) { below in
                decide(belowFold: below)
            }
            .onAppear {
                Self.entranceStarts += 1
                if reduceMotion || DS3Motion.isFrozen {
                    started = true
                    shown = true
                }
            }
            .task {
                guard !started else { return }
                // No geometry callback within 0.1 s: animate as before (D4).
                guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return }
                decide(belowFold: false)
            }
    }

    /// Cards starting below the fold are shown at once without animation (nobody sees them); every other card animates.
    private func decide(belowFold: Bool) {
        guard !started else { return }
        started = true
        if reduceMotion || DS3Motion.isFrozen {
            shown = true
        } else if belowFold {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { shown = true }
        } else {
            withAnimation(animation.delay(delay)) { shown = true }
        }
    }
}

/// CARD-GLASS-BACKDROP: `ds3GlassCard`'s surface. Reads the one injected `GlassSettings` (nil in offscreen harness
/// renders → the default look). Under Reduce Transparency there is no material and the tint is opaque. Shadow and rim
/// are unchanged; no `.drawingGroup()` here (it would flatten the material's backdrop sample, findings R2-C4).
private struct DS3GlassCard: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(GlassSettings.self) private var glass: GlassSettings?

    func body(content: Content) -> some View {
        let fill = glass?.fill ?? .standard
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return content
            .background {
                ZStack {
                    if fill.usesMaterial { shape.fill(.regularMaterial) }
                    shape.fill(DS3.glassTint(fill))
                }
            }
            .overlay(DS3Rim(cornerRadius: cornerRadius))
            .ds3ElevationSprite(.card, cornerRadius: cornerRadius)
    }
}

/// IPHONE-UNLINK: `--overlay` over a backdrop blur, inset .5 `line-strong` ring, inset 1-pt `rim-mid` top,
/// `--shadow-pop`. Material or solid follows `GlassSettings` exactly as `DS3GlassCard` (Reduce Transparency and the
/// Tinted stop give a solid fill). No `.drawingGroup()` or `.compositingGroup()` around it: `.drawingGroup()` flattens a
/// material's backdrop sample (CARD-GLASS-BACKDROP finding R2-C4), and a compositing group is not needed.
private struct DS3PopPanel: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(GlassSettings.self) private var glass: GlassSettings?

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let fill = glass?.fill ?? .standard
        content
            .background {
                ZStack {
                    if fill.usesMaterial { shape.fill(.regularMaterial) }
                    shape.fill(DS3.overlay)
                }
            }
            .ds3InsetRims(shape, top: DS3.rimMid, ring: DS3.lineStrong)
            .ds3Elevation(.pop, in: shape)
            .contentShape(shape)
    }
}

/// REDESIGN-SETTINGS: the Settings window's grouped-rows surface. Same fill as `DS3GlassCard` (material + tint through
/// `GlassSettings`), 1 pt inset `DS3.line` border, no rim and no shadow.
private struct DS3GlassGroup: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(GlassSettings.self) private var glass: GlassSettings?

    func body(content: Content) -> some View {
        let fill = glass?.fill ?? .standard
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return content
            .background {
                ZStack {
                    if fill.usesMaterial { shape.fill(.regularMaterial) }
                    shape.fill(DS3.glassTint(fill))
                }
            }
            .overlay(shape.strokeBorder(DS3.line, lineWidth: 1))
    }
}

/// CARD-GLASS-LEFTOVERS: the frosted bar surface (main header, `SectionPageBar`, `IPhoneDeviceView.header`): material
/// plus `DS3.bar`, following the Liquid Glass slider and Reduce Transparency through the same `GlassSettings` as
/// `DS3GlassCard` (bar stops `GlassTint.barDark` / `barLight`). Under Reduce Transparency: no material, opaque bar
/// colour. A View, not a modifier: the header stacks its own rim, line and shadow on it, and those stay at the call sites.
struct DS3GlassBar: View {
    @Environment(GlassSettings.self) private var glass: GlassSettings?

    var body: some View {
        let fill = glass?.fill ?? .standard
        ZStack {
            if fill.usesMaterial { Rectangle().fill(.regularMaterial) }
            Rectangle().fill(DS3.barTint(fill))
        }
    }
}

// MARK: - Rim

/// Pointer light on the card edge (RIM-GLOW-OPTICS): a point light at height h over the glass. One pre-rendered
/// sprite layer per card (`DS3RimLayer`) is moved by the tracker imperatively, only when the pointer location
/// changes (D7) and once after a scroll ends; a static sublayer holds the ambient light from above. No body here
/// reads the pointer (D6). Without a tracker (offscreen harness renders) it is the static ambient stroke.
@MainActor
struct DS3Rim: View {
    let cornerRadius: CGFloat

    @Environment(\.ds3PointerTracker) private var tracker
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var model = DS3RimModel()

    var body: some View {
        Group {
            if let tracker, let id = tracker.access.session {
                DS3RimLayer(cornerRadius: cornerRadius, model: model, isStatic: reduceMotion || DS3Motion.isFrozen)
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(DS3.windowSpace)) }) { model.rect = $0 }
                    .onAppear { tracker.register(model, session: id) }
                    .onDisappear { tracker.unregister(model, session: id) }
                    .id(id)
            } else if colorScheme == .dark || RimLight.lightMode != .none {
                DS3RimStroke(cornerRadius: cornerRadius)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The static ambient-only stroke: top light fading over the corner radius (spec §3.3, D7).
struct DS3RimStroke: View {
    let cornerRadius: CGFloat

    var body: some View {
        GeometryReader { g in
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(
                LinearGradient(
                    stops: RimAmbient.ramp(alpha: 0.2 /* rimMid dark */, ground: DS3.rimGroundDark)
                        .map { .init(color: DS3.rimMid.opacity($0.multiplier), location: $0.location) },
                    startPoint: .top,
                    endPoint: UnitPoint(x: 0.5, y: min(1, cornerRadius / max(1, g.size.height)))
                ),
                lineWidth: 1.2
            )
        }
    }
}

// MARK: - Orbs

/// Three soft static colour glows (`DS3OrbLayer`). Static since HOME-D; REDESIGN-ORBS kept them static
/// after its drift A/B (WindowServer 2.3 → 10.8 %; a cheaper drift is ORB-DRIFT-CHEAP).
/// Hidden when Settings › Background orbs is off or Reduce Motion is on (REDESIGN-SETTINGS).
struct DS3OrbField: View {
    var orbs: [DS3OrbSpec] = DS3OrbSpec.window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if AppSettings.shared.orbsEnabled && !reduceMotion {
            DS3OrbLayer(orbs: orbs)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
