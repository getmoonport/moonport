// Views/CPUPage.swift
// SOC-PAGE-DESIGN: the SoC route and its local readout. Sampling and ranking
// are independent of the window's report state.
import SwiftUI
import Observation
import AppKit

extension EnvironmentValues {
    @Entry var socSolidMaterial = false
    @Entry var socReducedMotion = false
    @Entry var socReduceMotionOverride: Bool? = nil
    var socEffectiveReduceMotion: Bool { socReduceMotionOverride ?? accessibilityReduceMotion }
    @Entry var socEffectsVisible = true
    @Entry var socFrozen = DS3Motion.isFrozen
    @Entry var socInScrollViewport = false
}

/// Retains the last value for intrinsic layout and reads live inputs only in the viewport.
@MainActor
struct SocViewportContent<Value: Equatable, Content: View>: View {
    var enabled = true
    var retained: Value? = nil
    var onRead: (Value) -> Void = { _ in }
    let read: () -> Value
    @ViewBuilder let content: (Value?, Bool) -> Content
    @Environment(\.socInScrollViewport) private var scrollViewport
    @Environment(\.macDisplay) private var macDisplay
    @State private var onscreen = false
    @State private var last: Value?

    var body: some View {
        if macDisplay.held { content(retained, false) }
        else { liveContent }
    }

    private var liveContent: some View {
        let active = enabled && (!scrollViewport || onscreen)
        let current = active ? read() : nil
        return content(current ?? last ?? retained, active)
            .onScrollVisibilityChange(threshold: 0.001) { onscreen = $0 }
            .onChange(of: current, initial: true) { _, value in
                if let value {
                    last = value
                    onRead(value)
                }
            }
    }
}

extension View {
    @ViewBuilder
    func socHelp(_ text: String, active: Bool) -> some View {
        if active { help(text) }
        else { self }
    }
}

@MainActor
@Observable
final class SocPageInput {
    let id = UUID()
    private(set) var pulse: CardID?
    var pulseUserActed = false
    var warningFocus = SocWarningFocus()
    @ObservationIgnored var expansionScroll: UUID?
    @ObservationIgnored private(set) var pulseMonitor: Any?
    @ObservationIgnored private(set) var warningInputMonitor: Any?
    @ObservationIgnored private(set) var pulseTask: Task<Void, Never>?
    @ObservationIgnored fileprivate var resetBindings: (@MainActor (CGFloat?) -> Void)?

    func clearPulse() {
        pulseTask?.cancel()
        pulseTask = nil
        pulse = nil
        removePulseMonitor()
    }

    func removePulseMonitor() {
        let monitor = pulseMonitor
        pulseMonitor = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        pulseUserActed = false
    }

    func beginPulse(_ card: CardID, interactions: SocPageInteractions, loss: Int) {
        guard interactions.accepts(self, loss: loss) else { return }
        clearPulse()
        pulse = card
        pulseTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(3))
            } catch {
                return
            }
            guard !Task.isCancelled, let self, pulse == card else { return }
            clearPulse()
        }
    }

    func monitorPulse(_ focus: CardID?, interactions: SocPageInteractions, loss: Int,
                      eligible: @escaping @MainActor () -> Bool) {
        guard interactions.accepts(self, loss: loss) else { return }
        removePulseMonitor()
        guard let focus, focus != .cpu, pulse == focus, eligible() else { return }
        pulseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown,
                                                                 .otherMouseDown, .keyDown]) { [weak self, weak interactions] event in
            if let self, let interactions, interactions.accepts(self, loss: loss), pulse == focus, eligible() {
                pulseUserActed = true
            }
            return event
        }
    }

    func requestWarning(serial: Int, since: Date, interactions: SocPageInteractions, loss: Int) {
        guard interactions.accepts(self, loss: loss) else { return }
        warningFocus.activate(serial: serial, since: since)
        if warningInputMonitor == nil {
            warningInputMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown,
                                                                             .otherMouseDown, .keyDown]) { [weak self, weak interactions] event in
                if let self, let interactions, interactions.accepts(self, loss: loss) {
                    cancelWarning()
                }
                return event
            }
        }
    }

    func cancelWarning() {
        warningFocus.cancel()
        let monitor = warningInputMonitor
        warningInputMonitor = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
    }
}

@MainActor
@Observable
final class SocPageInteractions {
    @ObservationIgnored var chartEscape: (() -> Bool)?
    @ObservationIgnored var coresEscape: (() -> Bool)?
    @ObservationIgnored var processEscape: (() -> Bool)?
    @ObservationIgnored var processDisclosure: ((Bool) -> Void)?
    @ObservationIgnored var processCancelExpansion: (() -> Void)?
    @ObservationIgnored var processDispatch: SocActionDispatch?
    @ObservationIgnored private(set) weak var pageInput: SocPageInput?
    var scrollOwner: UUID? { pageInput?.id }
    @ObservationIgnored var scrollAnimation: UUID?
    @ObservationIgnored var scrollGeometry: SocPageScroll?
    @ObservationIgnored var scrollY: CGFloat = 0
    private(set) var inputLoss = 0
    var scrolling = false
    var userScrolling = false

    func accepts(_ input: SocPageInput, loss: Int) -> Bool {
        pageInput === input && inputLoss == loss
    }

    func attach(_ input: SocPageInput, resetBindings: @escaping @MainActor (CGFloat?) -> Void) {
        if pageInput === input {
            input.resetBindings = resetBindings
            return
        }
        if let pageInput { detach(pageInput) }
        pageInput = input
        input.resetBindings = resetBindings
        scrollAnimation = nil
        scrolling = false
        userScrolling = false
    }

    func endInput(_ input: SocPageInput) {
        guard pageInput === input else { return }
        let expansion = input.expansionScroll
        input.expansionScroll = nil
        scrollAnimation = nil
        scrolling = userScrolling
        input.clearPulse()
        input.cancelWarning()
        input.resetBindings?(expansion != nil && !userScrolling ? max(0, scrollY) : nil)
    }

    func detach(_ input: SocPageInput) {
        input.resetBindings = nil
        input.expansionScroll = nil
        input.clearPulse()
        input.cancelWarning()
        if pageInput === input {
            pageInput = nil
            scrollAnimation = nil
            scrollGeometry = nil
            scrolling = false
            userScrolling = false
        }
    }

    func revokeInput() {
        processDispatch?.cancel()
        inputLoss &+= 1
        if let pageInput { endInput(pageInput) }
    }

    func escape() -> Bool {
        chartEscape?() == true || coresEscape?() == true || processEscape?() == true
    }
}

@MainActor final class SocLiveScrollPhaseView: NSView {
    private(set) weak var observedScroll: NSScrollView?
    fileprivate var phase: (@MainActor (ScrollPhase) -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        bind()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        bind()
    }

    fileprivate func bind() {
        guard phase != nil, window != nil, let scroll = enclosingScrollView else {
            detach()
            return
        }
        guard observedScroll !== scroll else { return }
        detach()
        observedScroll = scroll
        let center = NotificationCenter.default
        for name in [NSScrollView.willStartLiveScrollNotification, NSScrollView.didLiveScrollNotification,
                     NSScrollView.didEndLiveScrollNotification] {
            center.addObserver(self, selector: #selector(changed(_:)), name: name, object: scroll)
        }
    }

    @objc private func changed(_ note: Notification) {
        guard let scroll = observedScroll, window != nil, enclosingScrollView === scroll,
              (note.object as? NSScrollView) === scroll else { return }
        switch note.name {
        case NSScrollView.willStartLiveScrollNotification: phase?(.tracking)
        case NSScrollView.didLiveScrollNotification: phase?(.interacting)
        case NSScrollView.didEndLiveScrollNotification: phase?(.idle)
        default: break
        }
    }

    fileprivate func detach() {
        NotificationCenter.default.removeObserver(self)
        observedScroll = nil
    }
}

@MainActor private struct SocLiveScrollPhase: NSViewRepresentable {
    let phase: @MainActor (ScrollPhase) -> Void

    func makeNSView(context: Context) -> SocLiveScrollPhaseView {
        let view = SocLiveScrollPhaseView(frame: .zero)
        view.phase = phase
        return view
    }

    func updateNSView(_ nsView: SocLiveScrollPhaseView, context: Context) {
        nsView.phase = phase
        nsView.bind()
    }

    static func dismantleNSView(_ nsView: SocLiveScrollPhaseView, coordinator: ()) {
        nsView.phase = nil
        nsView.detach()
    }
}

enum SocMotion {
    static let data = Animation.timingCurve(0.22, 0.61, 0.36, 1, duration: 0.45)
    static let hover = Animation.timingCurve(0.25, 0.1, 0.25, 1, duration: 0.12)
    static let release = Animation.timingCurve(0.34, 1.56, 0.64, 1, duration: 0.45)

    static func tier(_ duration: Double) -> Animation {
        .timingCurve(0.22, 0.7, 0.22, 1, duration: duration)
    }
}

/// Reversals and teardown invalidate an earlier completion immediately.
struct SocFoldState: Equatable {
    private(set) var generation = 0
    private(set) var isSettled = true

    mutating func begin() -> Int {
        generation &+= 1
        isSettled = false
        return generation
    }

    mutating func settle(_ token: Int) -> Bool {
        guard token == generation, !isSettled else { return false }
        isSettled = true
        return true
    }

    mutating func cancel() {
        generation &+= 1
        isSettled = true
    }
}

/// The detail is laid out at its intrinsic proposal throughout a fold.
struct SocFoldLayout: Layout {
    let progress: CGFloat

    struct Cache {
        var width: CGFloat?
        var size: CGSize?
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }
    func updateCache(_ cache: inout Cache, subviews: Subviews) { cache = Cache() }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        if cache.size == nil || cache.width != proposal.width {
            cache.width = proposal.width
            cache.size = subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        }
        let intrinsic = cache.size ?? .zero
        return CGSize(width: intrinsic.width, height: intrinsic.height * progress)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading,
                              proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}

private struct SocFoldExtent: ViewModifier, Animatable {
    nonisolated var progress: CGFloat

    nonisolated var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        SocFoldLayout(progress: progress) { content.geometryGroup() }
            .clipped()
    }
}

extension AnyTransition {
    static func socFold(entrance: Double, delay: Double, exit: Double, lift: CGFloat = 0) -> Self {
        let extent = modifier(active: SocFoldExtent(progress: 0), identity: SocFoldExtent(progress: 1))
        let fade = AnyTransition.offset(x: 0, y: lift).combined(with: .opacity)
        return extent.combined(with: .asymmetric(
            insertion: fade.animation(.easeOut(duration: entrance).delay(delay)),
            removal: fade.animation(.easeOut(duration: exit))))
    }
}

/// The outer content shape stays at rest while the visible label lifts or presses.
struct SocPressStyle: ButtonStyle {
    var home = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.socReducedMotion) private var fixtureMotion
    @Environment(\.socFrozen) private var frozen
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let moves = !reduceMotion && !fixtureMotion && !frozen
        let lifted = moves && home && hovering && !configuration.isPressed
        let press: Animation = .easeOut(duration: home ? 0.095 : 0.085)
        let lift = Animation.timingCurve(0.25, 1.15, 0.4, 1, duration: 0.50)
        ZStack {
            configuration.label.geometryGroup()
                .scaleEffect(moves && configuration.isPressed ? (home ? 0.97 : DS3Motion.pressScale) : lifted ? 1.01 : 1)
                .offset(y: lifted ? -3 : 0)
        }
        .contentShape(Rectangle())
        .onHover { hovering = home && $0 }
        .animation(moves ? lift : nil, value: hovering)
        .animation(moves ? (configuration.isPressed ? press : home ? lift : SocMotion.release) : nil,
                   value: configuration.isPressed)
    }
}

enum SocPageLayout {
    static let inset: CGFloat = 28
    static let cardGap: CGFloat = 16

    static func readingWidth(_ width: CGFloat) -> CGFloat {
        min(218, max(160, width * 0.18))
    }
}

enum SocPalette {
    static let gpuStroke = Color(light: Color(hex: 0x568216), dark: Color(hex: 0xA3E635))
    static let ranking = Color(light: Color(hex: 0x0D75DC), dark: Color(hex: 0x4394EC))
    static let rankingContrast = Color(light: Color(hex: 0x1B6FB7), dark: Color(hex: 0x4B97E2))
    static let confirmation = Color(light: Color(hex: 0xE4E2DE), dark: Color(hex: 0x1E1D1B))
    static let confirmationContrast = Color(light: Color(hex: 0xDDDBD7), dark: Color(hex: 0x1E1D1B))
    static let danger = Color(light: Color(hex: 0xC21924), dark: Color(hex: 0xD12E35))
    static let solidCard = Color(light: Color.white, dark: Color(hex: 0x1A1A1E))
    static let solidBar = Color(light: Color.white, dark: Color(hex: 0x1E1E22))
    static let cardMaterial = Color(light: Color(hex: 0x1C1A17).opacity(0.065),
                                    dark: Color(hex: 0x3A3732).opacity(0.16))
}

/// The local card uses the same spacing and title as the shared card, with
/// a solid surface when the SoC fixture or Reduce Transparency requests it.
struct SocCard<Trailing: View, Content: View>: View {
    let title: String
    var caption: String? = nil
    var spacing: CGFloat = 16
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let content: () -> Content
    @Environment(\.socSolidMaterial) private var solid
    @Environment(GlassSettings.self) private var glass: GlassSettings?
    @Environment(\.ds3PointerTracker) private var tracker
    @Environment(\.socInScrollViewport) private var scrollViewport
    @Environment(\.socEffectsVisible) private var parentEffectsVisible
    @State private var onScreen: Bool?

    var body: some View {
        let effectsVisible = parentEffectsVisible && (onScreen ?? !scrollViewport)
        surface
            .environment(\.socEffectsVisible, effectsVisible)
            .environment(\.ds3PointerTracker, effectsVisible ? tracker : nil)
            .onScrollVisibilityChange(threshold: 0.001) { onScreen = $0 }
    }

    @ViewBuilder private var surface: some View {
        if solid || glass?.usesMaterial == false {
            let shape = RoundedRectangle(cornerRadius: 30, style: .continuous)
            VStack(alignment: .leading, spacing: spacing) {
                HStack(spacing: 10) {
                    Text(title).font(.system(size: 18, weight: .bold)).tracking(-0.22)
                        .foregroundStyle(DS3.ink).lineLimit(1)
                    if let caption {
                        Text(caption).font(.system(size: 13)).foregroundStyle(DS3.muted).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    trailing().layoutPriority(1)
                }
                .frame(minHeight: 32)
                content()
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SocPalette.solidCard, in: shape)
            .overlay(shape.strokeBorder(DS3.lineStrong, lineWidth: 1).allowsHitTesting(false))
            .ds3ElevationSprite(.card, cornerRadius: 30)
        } else {
            DS3Card(title: title, caption: caption, spacing: spacing, trailing: trailing, content: content)
                .background(SocPalette.cardMaterial, in: RoundedRectangle(cornerRadius: 30, style: .continuous))
        }
    }
}

extension SocCard where Trailing == EmptyView {
    init(title: String, caption: String? = nil, spacing: CGFloat = 16, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, caption: caption, spacing: spacing, trailing: { EmptyView() }, content: content)
    }
}

struct SocBarMaterial: View {
    @Environment(\.socSolidMaterial) private var solid
    @Environment(GlassSettings.self) private var glass: GlassSettings?

    var body: some View {
        if solid || glass?.usesMaterial == false { SocPalette.solidBar }
        else { DS3GlassBar().background(DS3.ground) }
    }
}

/// An inset rail whose fill and contour share the same measured length.
struct SocRail: View {
    let fraction: Double?
    let color: Color
    let height: CGFloat
    var dashedWhenMissing = false
    var outlined = false
    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.ds3ContrastOverride) private var contrastOverride
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.socReducedMotion) private var fixtureMotion
    @Environment(\.socEffectsVisible) private var effectsVisible
    @Environment(\.socFrozen) private var frozen
    private var contrast: ColorSchemeContrast { contrastOverride ?? systemContrast }

    var body: some View {
        Capsule().fill(fraction == nil && dashedWhenMissing ? Color.clear : DS3.track)
            .frame(height: height)
            .overlay {
                if fraction == nil, dashedWhenMissing {
                    Capsule().strokeBorder(DS3.lineStrong, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                }
            }
            .overlay {
                let moves = effectsVisible && !reduceMotion && !fixtureMotion && !frozen
                if outlined || contrast == .increased {
                    SocOutlinedFill(fraction: fraction ?? 0, fill: color,
                                    line: DS3.ink.opacity(contrast == .increased ? 1 : 0.42),
                                    lineWidth: contrast == .increased ? 1 : 0.85, moves: moves)
                } else {
                    BarFillLayer(spans: [BarSpan(key: "fill", fraction: fraction ?? 0, color: color)],
                                 layout: .single(minWidth: 0, cornerRadius: nil), animated: moves, storageStyle: true)
                }
            }
            .accessibilityHidden(true)
    }
}

/// The border and both end caps follow the same composited bounds as the fill.
private struct SocOutlinedFill: NSViewRepresentable {
    let fraction: Double
    let fill: Color
    let line: Color
    let lineWidth: CGFloat
    let moves: Bool

    func makeNSView(context: Context) -> Surface { Surface() }

    func updateNSView(_ view: Surface, context: Context) { view.update(self) }

    static func dismantleNSView(_ view: Surface, coordinator: ()) { view.rail.removeAllAnimations() }

    final class Surface: NSView {
        let rail = CALayer()
        private var input: SocOutlinedFill?
        private var lastSize: CGSize?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layerContentsRedrawPolicy = .never
            layer?.addSublayer(rail)
            rail.anchorPoint = .zero
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            guard lastSize != bounds.size, let input else { return }
            lastSize = bounds.size
            place(input.fraction, moves: false)
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            if let input { color(input) }
        }

        func update(_ next: SocOutlinedFill) {
            let previous = input
            input = next
            if previous?.fill != next.fill || previous?.line != next.line || previous?.lineWidth != next.lineWidth {
                color(next)
            }
            if previous?.moves != next.moves || previous?.fraction != next.fraction {
                place(next.fraction, moves: next.moves && previous != nil && lastSize == bounds.size)
            }
        }

        private func color(_ input: SocOutlinedFill) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            effectiveAppearance.performAsCurrentDrawingAppearance {
                rail.backgroundColor = NSColor(input.fill).cgColor
                rail.borderColor = NSColor(input.line).cgColor
                rail.borderWidth = input.lineWidth
            }
            CATransaction.commit()
        }

        private func place(_ fraction: Double, moves: Bool) {
            let width = bounds.width * min(1, max(0, fraction))
            let target = CGRect(x: 0, y: 0, width: width, height: bounds.height)
            let radius = min(width, bounds.height) / 2
            let shown = rail.presentation() ?? rail
            let startBounds = shown.bounds
            let startRadius = shown.cornerRadius
            rail.removeAllAnimations()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            rail.bounds = target
            rail.cornerRadius = radius
            CATransaction.commit()
            guard moves, startBounds != target else { return }
            let resize = CABasicAnimation(keyPath: "bounds")
            resize.fromValue = NSValue(rect: startBounds)
            resize.toValue = NSValue(rect: target)
            resize.duration = 0.45
            let corners = CABasicAnimation(keyPath: "cornerRadius")
            corners.fromValue = startRadius
            corners.toValue = radius
            corners.duration = 0.45
            let animation = CAAnimationGroup()
            animation.animations = [resize, corners]
            animation.duration = 0.45
            animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.61, 0.36, 1)
            rail.add(animation, forKey: "reading")
        }
    }
}

struct SocWait: View {
    var text: String = L.commonCollectingData
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.socReducedMotion) private var fixtureMotion
    @Environment(\.socEffectsVisible) private var effectsVisible
    @Environment(\.socFrozen) private var frozen

    var body: some View {
        HStack(spacing: 9) {
            if reduceMotion || fixtureMotion || !effectsVisible {
                Circle().trim(from: 0.06, to: 0.80).stroke(DS3.accent, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                    .frame(width: 14, height: 14)
                    .accessibilityHidden(true)
            } else {
                DS3SpinnerLayer(role: .track, size: 14, spins: !frozen, label: L.commonInProgress)
                    .frame(width: 14, height: 14)
            }
            Text(text).font(.system(size: 13)).foregroundStyle(DS3.muted).offset(y: -0.45)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private enum SocUsageAnchor { case warning }

enum SocNoteVisibility: Int, Equatable { case obscured, compact, full }

enum SocWarningNoteEvent: Equatable {
    case visibility(SocNoteVisibility, Date?)
    case keyboardFocusAssigned(Date)
    case accessibilityFocusAssigned(Date)
}

@MainActor
struct CPUPage: View {
    let model: AppModel
    let router: NavigationRouter
    var narrow = false
    var width: CGFloat = 1150
    var animatesRoute = false
    var layoutEligible = true
    var inputEligible = true
    var windowInteractions: SocPageInteractions? = nil
    var canUseInput: () -> Bool = { true }
    var onLayoutReady: () -> Void = {}
    var placementGeneration = 0
    var canPlace: @MainActor () -> Bool = { true }
    var onWarningNoteEvent: ((SocWarningNoteEvent) -> Void)? = nil
    var coverOffset: CGFloat? = nil
    var processCover: SocProcessCover? = nil

    @State private var pageInput = SocPageInput()
    @State private var routeEntered = false
    @State private var routeOpaque = false
    @State private var noteVisibility = SocNoteVisibility.obscured
    @State private var warningGroupVisible = false
    @State private var observedNote = false
    @State private var revealedWarning: Date?
    @State private var localInteractions = SocPageInteractions()
    @State private var position = ScrollPosition(edge: .top)
    @State private var scrollReady = false
    @State private var scrollRestore = SocScrollRestore()
    @State private var restoreLanded = false
    @State private var restoreLayoutReady = false
    @State private var placedFocus: PlacedFocus?
    @State private var placedGeneration: Int?
    @State private var provisionalFocus: PlacedFocus?
    @State private var usageApplied = false
    @State private var showedLiveLayout = false
    @State private var seededAlertFocus = false
    @FocusState private var noteFocused: Bool
    @AccessibilityFocusState private var noteAccessibilityFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.socFrozen) private var frozen
    @Environment(\.macDisplay) private var macDisplay

    private var interactions: SocPageInteractions { windowInteractions ?? localInteractions }
    private var scrollOwner: UUID { pageInput.id }

    private struct PlacedFocus: Equatable {
        let serial: Int
        let card: CardID
    }

    private var routeMoves: Bool {
        !macDisplay.held && animatesRoute && inputEligible && !reduceMotion && !model.socFixtureReducedMotion && !frozen
            && !router.socRouteRestoration.appeared
    }

    private var warningSince: Date? {
        guard !macDisplay.held else { return nil }
        return model.socWarningMinutes == nil ? nil : model.cpuHighSince
    }

    private var awaitingPlacement: Bool {
        !scrollReady || placedGeneration != placementGeneration
    }

    var body: some View {
        Group {
            if let coverOffset {
                let restoration = router.socRouteRestoration
                VStack(spacing: 0) {
                    CPUPageBar(model: model, narrow: narrow || width < 1040,
                               compactWarning: !macDisplay.held && !restoration.appeared && model.socInitialCompactWarning, onBack: {})
                    cardStack(proxy: nil, restoration: restoration, resumed: true, serial: router.navigationSerial,
                              link: nil, readsEnabled: !macDisplay.held)
                        .fixedSize(horizontal: false, vertical: true)
                        .offset(y: -coverOffset)
                        .frame(minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
                        .clipped()
                        .environment(\.socInScrollViewport, false)
                }
            } else {
                livePage
            }
        }
        .environment(\.socSolidMaterial, macDisplay.held ? macDisplay.values?.solid == true : model.socFixtureSolid)
        .environment(\.socReducedMotion, macDisplay.held ? macDisplay.values?.reduced == true : model.socFixtureReducedMotion)
        .environment(\.ds3ContrastOverride,
                     (macDisplay.held ? macDisplay.values?.increased == true : model.socFixtureIncreasedContrast)
                        ? .increased : nil)
    }

    private var livePage: some View {
        let restoration = router.socRouteRestoration
        let resumed = restoration.appeared
        let serial = router.navigationSerial
        let generation = placementGeneration
        let link = restoration.pendingFocus(in: router.destination, serial: serial)
        let displayed = !macDisplay.held
        let readsEnabled = displayed && layoutEligible
        let interactions = interactions
        let owner = scrollOwner
        let loss = displayed ? interactions.inputLoss : 0
        let currentFocus = placedFocus
        let effectiveFocus = inputEligible && pageInput.pulse != .cpu ? pageInput.pulse : nil
        let provisional = link.map { provisionalFocus == PlacedFocus(serial: serial, card: $0) } ?? false
        let places = layoutEligible && (awaitingPlacement || link != nil)
        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                CPUPageBar(model: model, narrow: narrow || width < 1040,
                           compactWarning: displayed
                               && (observedNote ? noteVisibility != .obscured : !resumed && model.socInitialCompactWarning),
                           onWarning: {
                    guard displayed, inputEligible, canUseInput(), interactions.accepts(pageInput, loss: loss),
                          serial == router.navigationSerial, router.socRouteRestoration === restoration else { return }
                    activateWarning(serial: serial, loss: loss) {
                        if reduceMotion || model.socFixtureReducedMotion {
                            withAnimation(nil) { proxy.scrollTo(SocUsageAnchor.warning, anchor: .top) }
                        } else {
                            guard interactions.scrollOwner == owner else { return }
                            let token = UUID()
                            interactions.scrollAnimation = token
                            interactions.scrolling = true
                            withAnimation(.smooth, completionCriteria: .removed) {
                                proxy.scrollTo(SocUsageAnchor.warning, anchor: .top)
                            } completion: {
                                if interactions.scrollOwner == owner, interactions.scrollAnimation == token {
                                    interactions.scrollAnimation = nil
                                    interactions.scrolling = interactions.userScrolling
                                }
                            }
                        }
                    }
                }, onBack: { if displayed && inputEligible && canUseInput() { _ = router.back() } })
                .opacity(routeMoves && !routeOpaque ? 0.38 : 1)
                ScrollView {
                    cardStack(proxy: proxy, restoration: restoration, resumed: resumed, serial: serial,
                              link: link, readsEnabled: readsEnabled)
                        .macLanding(enabled: places && !provisional, generation: generation, serial: serial,
                                    needsTarget: link != nil) {
                            place($0, restoration: restoration, serial: serial, link: link, provisional: false, loss: loss)
                        }
                        .macLanding(enabled: places && provisional, generation: generation, serial: serial, needsTarget: true) {
                            place($0, restoration: restoration, serial: serial, link: link, provisional: true, loss: loss)
                        }
                        .background { liveRestoreLayout(serial: serial) }
                        .background {
                            if displayed {
                                Color.clear
                                    .background {
                                        SocLiveScrollPhase { phase in
                                            guard displayed, canPlace(), serial == router.navigationSerial,
                                                  router.socRouteRestoration === restoration,
                                                  interactions.scrollOwner == owner else { return }
                                            if phase == .interacting || phase == .decelerating, !pageInput.pulseUserActed {
                                                pageInput.pulseUserActed = true
                                            }
                                            let active = phase == .tracking || phase == .interacting || phase == .decelerating
                                            guard interactions.userScrolling != active else { return }
                                            interactions.userScrolling = active
                                            if active {
                                                interactions.scrollAnimation = nil
                                                interactions.scrolling = true
                                                if inputEligible && canUseInput() {
                                                    cancelWarningFocus()
                                                    if !restoreLanded || scrollRestore.target != nil {
                                                        cancelScrollRestore()
                                                        if interactions.scrollGeometry != nil {
                                                            restoration.scrollY = max(0, interactions.scrollY)
                                                        }
                                                    }
                                                }
                                            } else {
                                                interactions.scrolling = interactions.scrollAnimation != nil
                                            }
                                        }
                                    }
                                    .overlay {
                                        if layoutEligible && !awaitingPlacement {
                                            Color.clear.onGeometryChange(for: SocPageScroll?.self) { geometry in
                                                let content = geometry.frame(in: .scrollView)
                                                guard let viewport = geometry.bounds(of: .scrollView),
                                                      content.height.isFinite, content.minY.isFinite, viewport.height.isFinite,
                                                      content.height > 0, viewport.height > 0 else { return nil }
                                                return SocPageScroll(y: -content.minY,
                                                                     limit: max(0, content.height - viewport.height), laidOut: true)
                                            } action: { scroll in
                                                guard let scroll, displayed, !awaitingPlacement, canPlace(),
                                                      serial == router.navigationSerial,
                                                      router.socRouteRestoration === restoration else { return }
                                                interactions.scrollGeometry = scroll
                                                interactions.scrollY = scroll.y
                                                updateScroll(scroll, serial: serial)
                                            }
                                            .id([generation, serial])
                                        }
                                    }
                                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { old, height in
                                        guard old != height, height.isFinite, height > 0,
                                              interactions.accepts(pageInput, loss: loss),
                                              let focus = effectiveFocus, pageInput.pulse == focus, !pageInput.pulseUserActed,
                                              !router.isInlineConfirmOpen, canPlace(), canUseInput(),
                                              serial == router.navigationSerial, router.socRouteRestoration === restoration,
                                              !awaitingPlacement,
                                              restoration.pendingFocus(in: router.destination, serial: serial) == nil else { return }
                                        proxy.scrollTo(focus, anchor: .top)
                                    }
                                    .onChange(of: PlacedFocus(serial: serial, card: effectiveFocus ?? .cpu), initial: true) { _, _ in
                                        pageInput.monitorPulse(effectiveFocus, interactions: interactions, loss: loss) {
                                            [canPlace, canUseInput, serial, weak router = router,
                                             weak restoration = restoration] in
                                            guard let router, let restoration else { return false }
                                            return canPlace() && canUseInput() && serial == router.navigationSerial
                                                && router.socRouteRestoration === restoration
                                        }
                                    }
                                    .onAppear {
                                        interactions.attach(pageInput) {
                                            [pending = $placedFocus, keyboard = $noteFocused,
                                             accessibility = $noteAccessibilityFocused, scroll = $position] y in
                                            pending.wrappedValue = nil
                                            keyboard.wrappedValue = false
                                            accessibility.wrappedValue = false
                                            if let y {
                                                withTransaction(Transaction(animation: nil)) {
                                                    scroll.wrappedValue.scrollTo(y: y)
                                                }
                                            }
                                        }
                                    }
                                    .onDisappear {
                                        interactions.detach(pageInput)
                                    }
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                        .environment(\.socInScrollViewport, true)
                }
                .scrollPosition($position)
                .scrollDisabled(!inputEligible)
                .offset(x: routeMoves && !routeEntered ? 28 : 0)
                .opacity(routeMoves && !routeOpaque ? 0.38 : 1)
            }
            .onChange(of: displayed && inputEligible, initial: true) { _, active in
                if active {
                    router.socEscape = { [canUseInput, weak handlers = interactions, weak pageRouter = router] in
                        guard canUseInput() else { return false }
                        if pageRouter?.isInlineConfirmOpen == true { return handlers?.processEscape?() ?? false }
                        return handlers?.escape() ?? false
                    }
                } else if showedLiveLayout && router.socRouteRestoration === restoration {
                    interactions.endInput(pageInput)
                    router.socEscape = nil
                    router.isInlineConfirmOpen = false
                }
            }
            .task(id: displayed && scrollReady && inputEligible && link == nil ? serial : nil) {
                guard !Task.isCancelled, displayed, link == nil, scrollReady, inputEligible, canUseInput(),
                      !router.isReportShown, router.mode == .mac,
                      serial == router.navigationSerial, router.destination.page == .cpu,
                      interactions.accepts(pageInput, loss: loss), router.socRouteRestoration === restoration,
                      currentFocus == placedFocus else { return }
                pageInput.clearPulse()
                let focus = currentFocus.flatMap { $0.serial == serial ? $0.card : nil }
                if !resumed && !seededAlertFocus && model.socInitialAlertFocus && focus != .procs {
                    seededAlertFocus = true
                    activateWarning(serial: serial, loss: loss, forceReveal: true) {
                        proxy.scrollTo(SocUsageAnchor.warning, anchor: .top)
                    }
                }
                guard let focus else { return }
                placedFocus = nil
                pageInput.beginPulse(focus, interactions: interactions, loss: loss)
            }
        }
        .onChange(of: serial) { _, serial in
            guard displayed, serial == router.navigationSerial else { return }
            if provisionalFocus?.serial != serial { provisionalFocus = nil }
            if link != nil { cancelScrollRestore() }
            guard interactions.accepts(pageInput, loss: loss) else { return }
            interactions.processCancelExpansion?()
            cancelProcessExpansionReveal()
            if interactions.scrollOwner == owner {
                interactions.scrollAnimation = nil
                interactions.scrolling = interactions.userScrolling
            }
            if let request = pageInput.warningFocus.request, request.serial != serial { cancelWarningFocus() }
        }
        .onChange(of: displayed ? pageInput.warningFocus.request.flatMap { _ in warningSince } : nil) { _, since in
            guard loss == interactions.inputLoss else { return }
            if let request = pageInput.warningFocus.request, request.since != since { cancelWarningFocus() }
        }
        .onChange(of: displayed, initial: true) { _, displayed in
            if displayed { showedLiveLayout = true }
        }
        .onDisappear {
            guard showedLiveLayout else { return }
            pageInput.expansionScroll = nil
            cancelWarningFocus()
            restoration.appeared = true
            if router.socRouteRestoration === restoration {
                router.socEscape = nil
                router.isInlineConfirmOpen = false
            }
        }
        .onAppear {
            if routeMoves {
                withAnimation(DS3Motion.page) { routeEntered = true }
                withAnimation(.easeOut(duration: 0.25)) { routeOpaque = true }
            } else {
                routeEntered = true
                routeOpaque = true
            }
        }
    }

    private func place(_ landing: MacLanding, restoration: SocRouteRestoration, serial: Int, link: CardID?,
                       provisional: Bool, loss: Int) {
        guard canPlace(), serial == router.navigationSerial, router.mode == .mac,
              router.socRouteRestoration === restoration,
              restoration.pendingFocus(in: router.destination, serial: serial) == link,
              awaitingPlacement || link != nil else { return }
        let focus = link.map { PlacedFocus(serial: serial, card: $0) }
        guard (focus != nil && provisionalFocus == focus) == provisional else { return }
        let saved = link == nil ? restoration.scrollY : nil
        let target = min(max(0, landing.top ?? saved ?? 0), landing.limit)
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = macDisplay.held
        withTransaction(transaction) {
            if abs(landing.y - target) >= 1 {
                position.scrollTo(y: target)
                return
            }
            if let focus {
                if !macDisplay.held && !provisional {
                    provisionalFocus = focus
                    restoreLanded = true
                    return
                }
                if !macDisplay.held && loss == interactions.inputLoss { cancelWarningFocus() }
                cancelScrollRestore()
                _ = restoration.consumeFocus(in: router.destination, serial: serial)
                if !macDisplay.held && inputEligible && canUseInput() && loss == interactions.inputLoss {
                    placedFocus = focus
                }
            } else if macDisplay.held {
                scrollRestore = SocScrollRestore(target: saved)
                usageApplied = false
                restoreLanded = true
                restoreLayoutReady = saved == nil
            }
            restoration.scrollY = max(0, landing.y)
            placedGeneration = placementGeneration
            scrollReady = true
            onLayoutReady()
        }
    }

    private func cardStack(proxy: ScrollViewProxy?, restoration: SocRouteRestoration, resumed: Bool, serial: Int,
                           link: CardID?, readsEnabled: Bool) -> some View {
        let held = macDisplay.held
        let live = !held && coverOffset == nil
        let loss = live ? interactions.inputLoss : 0
        let capturedProcesses = coverOffset == nil ? nil : processCover
        let displayedProcesses = capturedProcesses ?? (held ? macDisplay.values?.processes : processCover)
        return VStack(alignment: .leading, spacing: SocPageLayout.cardGap) {
            SoCCards(model: model, width: width, interactions: held ? nil : interactions, restoration: restoration,
                     seedInspection: !held && !resumed, enabled: readsEnabled, canUseInput: canUseInput,
                     noteFocus: live && inputEligible ? $noteFocused : nil,
                     noteAccessibilityFocus: live && inputEligible ? $noteAccessibilityFocused : nil,
                     onNoteVisibility: { visibility, since in
                         guard live, inputEligible, canUseInput(), serial == router.navigationSerial, proxy != nil,
                               loss == interactions.inputLoss, router.socRouteRestoration === restoration else { return }
                         noteVisibility = visibility
                         observedNote = true
                         revealedWarning = visibility == .full ? since : nil
                         onWarningNoteEvent?(.visibility(visibility, since))
                         applyWarningFocus()
                     },
                     onWarningGroupVisibility: {
                         guard live, inputEligible, canUseInput(), serial == router.navigationSerial, proxy != nil,
                               loss == interactions.inputLoss, router.socRouteRestoration === restoration else { return }
                         warningGroupVisible = $0
                         applyWarningFocus()
                     }, rendersCover: coverOffset != nil,
                     usageReady: live && !usageApplied && scrollRestore.target != nil ? {
                         guard canPlace(), serial == router.navigationSerial else { return }
                         usageApplied = true
                     } : nil)
                .id(CardID.cpu)
                .anchorPreference(key: MacTargetBounds.self, value: .bounds) { link == .cpu ? $0 : nil }
                .geometryGroup()
                .sectionFocusPulse(live && pageInput.pulse == .cpu)
            SocCoresCard(model: model, width: width, interactions: held ? nil : interactions, restoration: restoration,
                         enabled: readsEnabled)
                .geometryGroup()
            SocSensorsCard(model: model, width: width)
                .geometryGroup()
            SocProcessCard(model: model,
                           transport: live ? (model.socUsesFixture ? model.socFixtureTransport : SocNativeActions.transport) : nil,
                           interactions: live ? interactions : nil,
                           restoration: restoration, seedFixtureInspection: live && !resumed,
                           router: live ? router : nil,
                           inputEligible: live && inputEligible,
                           canUseInput: live ? canUseInput : { false },
                           onConfirmShown: { if live, proxy != nil { router.isInlineConfirmOpen = $0 } },
                           reveal: { id in
                               guard live, inputEligible, canUseInput() else { return }
                               cancelWarningFocus()
                               cancelScrollRestore()
                               proxy?.scrollTo(id, anchor: nil)
                           }, revealExpansion: { _, delta in
                               if live, proxy != nil { revealProcessExpansion(by: delta) }
                           }, cancelExpansionReveal: {
                               if live, proxy != nil { cancelProcessExpansionReveal() }
                           }, cover: displayedProcesses, rendersCover: held || coverOffset != nil)
                .id(CardID.procs)
                .anchorPreference(key: MacTargetBounds.self, value: .bounds) { link == .procs ? $0 : nil }
                .geometryGroup()
                .sectionFocusPulse(live && pageInput.pulse == .procs)
        }
        .padding(.top, 16)
        .padding(.horizontal, SocPageLayout.inset)
        .padding(.bottom, 36)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func revealProcessExpansion(by delta: CGFloat) {
        guard inputEligible, canUseInput(), !interactions.userScrolling else { return }
        cancelWarningFocus()
        cancelScrollRestore()
        let target = max(0, interactions.scrollY + delta)
        if reduceMotion || model.socFixtureReducedMotion || frozen {
            position.scrollTo(y: target)
        } else {
            let interactions = interactions
            let owner = scrollOwner
            guard interactions.scrollOwner == owner else { return }
            let token = UUID()
            pageInput.expansionScroll = token
            interactions.scrollAnimation = token
            interactions.scrolling = true
            withAnimation(SocMotion.tier(0.45), completionCriteria: .removed) {
                position.scrollTo(y: target)
            } completion: {
                if pageInput.expansionScroll == token { pageInput.expansionScroll = nil }
                if interactions.scrollOwner == owner, interactions.scrollAnimation == token {
                    interactions.scrollAnimation = nil
                    interactions.scrolling = interactions.userScrolling
                }
            }
        }
    }

    private func cancelProcessExpansionReveal() {
        guard let token = pageInput.expansionScroll else { return }
        pageInput.expansionScroll = nil
        if interactions.scrollOwner == scrollOwner, interactions.scrollAnimation == token {
            interactions.scrollAnimation = nil
            interactions.scrolling = interactions.userScrolling
        }
        // The native gesture already supersedes a programmatic scroll.
        guard !interactions.userScrolling else { return }
        withTransaction(Transaction(animation: nil)) {
            position.scrollTo(y: max(0, interactions.scrollY))
        }
    }

    @ViewBuilder private func liveRestoreLayout(serial: Int) -> some View {
        if !macDisplay.held && usageApplied && restoreLanded && !restoreLayoutReady && scrollRestore.target != nil {
            Color.clear.onGeometryChange(for: SocPageScroll?.self) { geometry in
                let content = geometry.frame(in: .scrollView)
                guard let viewport = geometry.bounds(of: .scrollView),
                      content.height.isFinite, content.minY.isFinite, viewport.height.isFinite,
                      content.height > 0, viewport.height > 0 else { return nil }
                return SocPageScroll(y: -content.minY, limit: max(0, content.height - viewport.height), laidOut: true)
            } action: { scroll in
                if let scroll { updateScroll(scroll, serial: serial, liveLayout: true) }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func updateScroll(_ scroll: SocPageScroll, serial: Int, liveLayout: Bool = false) {
        guard !macDisplay.held, canPlace(), !awaitingPlacement, scroll.laidOut, scroll.y.isFinite,
              scroll.limit.isFinite, serial == router.navigationSerial, router.destination.page == .cpu else { return }
        let restoration = router.socRouteRestoration
        guard restoration.pendingFocus(in: router.destination, serial: serial) == nil else { return }
        if liveLayout {
            guard usageApplied, restoreLanded, !restoreLayoutReady, scrollRestore.target != nil else { return }
            restoreLayoutReady = true
        }
        guard scrollRestore.target == nil || restoreLayoutReady else { return }
        if let y = scrollRestore.update(y: scroll.y, limit: scroll.limit, settled: true) {
            withTransaction(Transaction(animation: nil)) { position.scrollTo(y: y) }
        } else if scrollRestore.target == nil {
            restoration.scrollY = max(0, scroll.y)
        }
    }

    private func cancelScrollRestore() {
        scrollRestore.cancel()
        restoreLanded = true
        restoreLayoutReady = true
    }

    private func activateWarning(serial: Int, loss: Int, forceReveal: Bool = false, reveal: () -> Void) {
        guard interactions.accepts(pageInput, loss: loss), let since = warningSince else { return }
        interactions.processCancelExpansion?()
        cancelProcessExpansionReveal()
        cancelScrollRestore()
        pageInput.requestWarning(serial: serial, since: since, interactions: interactions, loss: loss)
        if forceReveal || !warningGroupVisible { reveal() }
        applyWarningFocus()
    }

    private func applyWarningFocus() {
        guard let request = pageInput.warningFocus.request else { return }
        let visible = inputEligible && canUseInput() && !router.isReportShown && router.mode == .mac && router.destination.page == .cpu
        if pageInput.warningFocus.take(serial: router.navigationSerial, since: warningSince,
                                       revealed: warningGroupVisible ? revealedWarning : nil, visible: visible) {
            noteFocused = true
            onWarningNoteEvent?(.keyboardFocusAssigned(request.since))
            noteAccessibilityFocused = true
            onWarningNoteEvent?(.accessibilityFocusAssigned(request.since))
        }
        if pageInput.warningFocus.request == nil { cancelWarningFocus() }
    }

    private func cancelWarningFocus() {
        pageInput.cancelWarning()
    }
}

struct SocPageScroll: Equatable {
    let y: CGFloat
    let limit: CGFloat
    let laidOut: Bool
}

@MainActor
struct CPUPageBar: View {
    let model: AppModel
    let narrow: Bool
    var compactWarning = false
    var onWarning: () -> Void = {}
    let onBack: () -> Void

    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.ds3ContrastOverride) private var contrastOverride
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.socReducedMotion) private var fixtureMotion
    @Environment(\.socFrozen) private var frozen
    @Environment(\.macDisplay) private var macDisplay
    @Environment(\.socEffectsVisible) private var effectsVisible
    @State private var warningHover = false
    @FocusState private var warningFocused: Bool

    @MainActor static func readings(_ model: AppModel, compact: Bool)
        -> (state: CPUPageModel, chip: String, cores: Int, cadence: Int?, warning: Int?, compact: Bool) {
        let input = cpuPageInput(model)
        return (CPUPageModel.make(input), input.chip?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                input.ncpu, model.socUsesFixture ? nil : input.intervalSeconds, model.socWarningMinutes, compact)
    }

    private var currentReadings: (state: CPUPageModel, chip: String, cores: Int, cadence: Int?, warning: Int?, compact: Bool)? {
        macDisplay.access?("bar", macDisplay.held)
        if macDisplay.held { return macDisplay.values?.bar }
        let readings = Self.readings(model, compact: compactWarning)
        macDisplay.values?.bar = readings
        return readings
    }

    var body: some View {
        let readings = currentReadings
        let state = readings?.state
        HStack(spacing: 14) {
            if macDisplay.held {
                backLabel
            } else {
                backButton
            }
            HomeIconTile(symbol: Page.cpu.symbol)
            identity(state, chip: readings?.chip ?? "", count: readings?.cores ?? 0, cadence: readings?.cadence)
            if let minutes = readings?.warning {
                warning(minutes, isCompact: readings?.compact == true).layoutPriority(1)
            } else if let state, state.tag == .failed || state.tag == .loading {
                DS3Tag(tone: state.tag == .failed ? .hot : .neutral, text: state.tagText)
                    .socHelp(state.failureNote ?? state.tagText, active: !macDisplay.held)
                    .layoutPriority(1)
            }
            SocReadoutChip(model: model, narrow: narrow, tagVisible: state?.tag == .high).layoutPriority(1)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 14)
        .frame(minHeight: 72)
        .background { SocBarMaterial() }
        .overlay(alignment: .bottom) { Rectangle().fill(DS3.line).frame(height: 1) }
    }

    private var backButton: some View {
        Button(action: onBack) { backLabel }
            .buttonStyle(SocPressStyle())
            .accessibilityLabel(L.homeBackA11y)
            .accessibilityIdentifier("page-back")
            .layoutPriority(1)
    }

    private var backLabel: some View {
        HStack(spacing: 6) {
            Image(systemName: "chevron.left").font(.system(size: 12, weight: .bold)).frame(width: 12)
            Text(L.commonThisMac).offset(y: -0.75)
        }
        .padding(.leading, 10).padding(.trailing, 13)
        .font(.system(size: 13, weight: .semibold)).foregroundStyle(DS3.ink)
        .lineLimit(1).frame(height: 32)
        .background(Capsule().fill(DS3.chip))
        .ds3InsetRims(Capsule(), top: DS3.rimMid, ring: DS3.lineStrong)
    }

    private func identity(_ state: CPUPageModel?, chip: String, count: Int, cadence: Int?) -> some View {
        let reduced = [chip.isEmpty ? nil : chip, L.socCPUCoreCount(count)].compactMap { $0 }.joined(separator: " · ")
        let full = cadence.map { cadence in
            [chip.isEmpty ? nil : chip, L.socCPUUpdates(count, cadence)].compactMap { $0 }.joined(separator: " · ")
        }
        let shortChip = chip.hasPrefix("Apple M") ? String(chip.dropFirst(6)) : ""
        let short = [shortChip.isEmpty ? nil : shortChip, L.socCoreCount(count)].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 1) {
            Text(Page.cpu.title)
                .font(.system(size: 22, weight: .heavy)).tracking(-0.4)
                .frame(minHeight: 26.4)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Group {
                if let state, state.subIsFailure {
                    Text(state.sub).foregroundStyle(DS3.hotInk)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ViewThatFits(in: .horizontal) {
                        if let full { Text(full).frame(minWidth: 330, alignment: .leading) }
                        Text(reduced).frame(minWidth: 190, alignment: .leading)
                        Text(short)
                    }
                    .foregroundStyle(DS3.muted)
                    .lineLimit(1)
                }
            }
            .font(.system(size: 13)).monospacedDigit()
            .frame(minHeight: 19)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .socHelp(full ?? reduced, active: !macDisplay.held)
    }

    @ViewBuilder private func warning(_ minutes: Int, isCompact: Bool) -> some View {
        let label = L.socWarningNote(minutes)
        let active = !macDisplay.held && effectsVisible
        let compact = isCompact && (!active || (!warningHover && !warningFocused))
            && (contrastOverride ?? systemContrast) != .increased
        let moves = active && !reduceMotion && !fixtureMotion && !frozen
        let content = HStack(spacing: 0) {
                Circle().fill(DS3.amber).frame(width: 7, height: 7)
                Color.clear.frame(width: compact ? 0 : 7, height: 1)
                    .animation(moves ? .easeOut(duration: 0.19) : nil, value: compact)
                SocWarningLabelLayout(progress: compact ? 0 : 1) {
                    Text(L.socHighAlert)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(DS3.amberInk)
                        .fixedSize()
                        .offset(x: moves && compact ? 6 : 0, y: -1.45)
                        .animation(moves ? .easeOut(duration: compact ? 0.19 : 0.24)
                            .delay(compact ? 0 : 0.15) : nil, value: compact)
                        .opacity(compact ? 0 : 1)
                        .animation(frozen ? nil : .easeOut(duration: moves && !compact ? 0.24 : 0.12)
                            .delay(moves && !compact ? 0.15 : 0), value: compact)
                        .accessibilityHidden(true)
                }
                .clipped()
                .animation(moves ? .timingCurve(0.22, 0.61, 0.36, 1, duration: 0.38) : nil, value: compact)
            }
            .padding(.horizontal, compact ? 8 : 11)
            .animation(moves ? .easeOut(duration: 0.19) : nil, value: compact)
            .frame(height: 23)
            .ds3TintPanel(DS3.amber, from: 0.26, to: 0.11, ring: 0.45, cornerRadius: 99)
            .padding(3)
            .contentShape(Rectangle())
        if active {
            Button(action: onWarning) { content }
                .buttonStyle(.plain)
                .focused($warningFocused)
                .onHover { warningHover = $0 }
                .accessibilityLabel(L.socHighAlert)
                .accessibilityValue(label)
                .accessibilityIdentifier("soc-high-alert")
                .help(label)
        } else {
            content
        }
    }
}

private struct SocWarningLabelLayout: Layout {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(.unspecified) ?? .zero
        return CGSize(width: progress * size.width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.minX, y: bounds.midY),
                              anchor: .leading, proposal: .unspecified)
    }
}

@MainActor
struct SoCCards: View {
    let model: AppModel
    var width: CGFloat = 1150
    var interactions: SocPageInteractions? = nil
    var restoration: SocRouteRestoration? = nil
    var seedInspection = true
    var enabled = true
    var canUseInput: () -> Bool = { true }
    var noteFocus: FocusState<Bool>.Binding? = nil
    var noteAccessibilityFocus: AccessibilityFocusState<Bool>.Binding? = nil
    var onNoteVisibility: (SocNoteVisibility, Date?) -> Void = { _, _ in }
    var onWarningGroupVisibility: (Bool) -> Void = { _ in }
    var rendersCover = false
    var usageReady: (() -> Void)? = nil
    @State private var selectedMode: SocChartMode?
    @State private var lastLayout: SocUsageLayout?
    @Environment(\.socEffectsVisible) private var effectsVisible
    @Environment(\.macDisplay) private var macDisplay

    private var chartMode: SocChartMode {
        if macDisplay.held {
            return (restoration?.chartTogether ?? macDisplay.values?.together ?? false) ? .together : .separate
        }
        return selectedMode ?? ((restoration?.chartTogether ?? model.socInitialChartTogether) ? .together : .separate)
    }

    var body: some View {
        let retained = restoration?.usageLayout ?? SocUsageLayout()
        if macDisplay.held {
            let _ = macDisplay.access?("usage", true)
            usageCard(retained)
        } else {
            usageCard(lastLayout ?? restoration?.usageLayout ?? (rendersCover ? usageLayout() : retained))
        }
    }

    private func usageLayout() -> SocUsageLayout {
        macDisplay.access?("usage", false)
        let readiness = model.socChartReadiness
        let hasGPU = model.gpuUtil != nil || readiness.hasGPU
        let loading: Bool
        switch model.cpuBlock.phase {
        case .loading: loading = true
        case .failed: loading = false
        case .ok: loading = model.socCurrentCPU == nil
        }
        let layout = SocUsageLayout(hasGPU: hasGPU, waiting: loading && readiness.collecting && !hasGPU,
                                    showsSelector: hasGPU && !readiness.collecting)
        if rendersCover && macDisplay.values != nil { restoration?.usageLayout = layout }
        return layout
    }

    private func usageCard(_ layout: SocUsageLayout) -> some View {
        SocCard(title: L.cpuUsage, caption: L.socChartWindow, spacing: 15, trailing: {
            if layout.showsSelector {
                SocViewportContent(enabled: enabled, read: { chartMode }) { _, active in
                    DSSlidingSegmented(options: SocChartMode.allCases,
                                       selection: Binding(get: { chartMode }, set: {
                                           guard canUseInput() else { return }
                                           selectedMode = $0
                                           restoration?.chartTogether = $0 == .together
                                       }),
                                       size: .section, groupLabel: L.socChartLayout,
                                       identifier: { $0 == .separate ? "soc-chart-separate" : "soc-chart-together" },
                                       kinetic: true, socActive: active && effectsVisible, socCanUseInput: canUseInput) {
                        $0.title
                    }
                }
            }
        }) {
            SocViewportContent(enabled: enabled, retained: layout, onRead: {
                lastLayout = $0
                restoration?.usageLayout = $0
                usageReady?()
            }, read: usageLayout) { current, active in
                upperUsage(current ?? layout, active: active)
            }
            .background { usageVisibility }
            if !layout.waiting {
                SocUsageRegister(model: model, fallbackHasGPU: layout.hasGPU, restoration: restoration, enabled: enabled)
            }
        }
    }

    @ViewBuilder private var usageVisibility: some View {
        if !macDisplay.held, let usageReady {
            Color.clear.onGeometryChange(for: Bool?.self) { geometry in
                let frame = geometry.frame(in: .scrollView)
                guard let bounds = geometry.bounds(of: .scrollView), frame.height.isFinite,
                      frame.height > 0, bounds.height.isFinite, bounds.height > 0 else { return nil }
                let viewport = CGRect(origin: .zero, size: bounds.size)
                return frame.intersection(viewport).height >= frame.height * 0.001
            } action: { visible in
                if visible == false { usageReady() }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func upperUsage(_ layout: SocUsageLayout, active: Bool) -> some View {
        if layout.waiting {
            Group {
                if active || macDisplay.held { SocWait() }
                else { Color.clear.accessibilityHidden(true) }
            }
            .frame(height: 459)
            .overlay(alignment: .topLeading) { warningAnchor }
        } else {
            HStack(alignment: .top, spacing: 20) {
                SocViewportContent(enabled: active, retained: restoration?.usageReadings,
                                   onRead: { restoration?.usageReadings = $0 }, read: currentReadings) { current, visible in
                    let _ = macDisplay.held ? macDisplay.access?("figures", true) : nil
                    readings(current, hasGPU: layout.hasGPU, active: visible && effectsVisible)
                }
                .frame(width: SocPageLayout.readingWidth(width), alignment: .leading)
                SocChartRegion(model: model, seedTopCPU: !macDisplay.held && seedInspection && model.socInitialChartSample,
                               pinInitialHover: !macDisplay.held && model.socInitialChartPin, mode: chartMode, includeGPU: layout.hasGPU,
                               interactions: interactions, enabled: active)
            }
        }
    }

    private func currentReadings() -> SocUsageReadings {
        macDisplay.access?("figures", false)
        let input = cpuPageInput(model)
        let state = CPUPageModel.make(input)
        let value = SocUsageReadings(cpu: state.hero.value, gpu: state.gpu.value, activeCores: input.ncpu,
                                     gpuCores: model.socLive.gpuCoreCount, warningMinutes: model.socWarningMinutes,
                                     warningSince: model.cpuHighSince, failure: state.failureNote)
        if rendersCover && macDisplay.values != nil { restoration?.usageReadings = value }
        return value
    }

    private var warningAnchor: some View {
        Color.clear.frame(width: 1, height: 1).offset(y: -12)
            .id(SocUsageAnchor.warning).allowsHitTesting(false).accessibilityHidden(true)
    }

    private func readings(_ state: SocUsageReadings?, hasGPU: Bool, active: Bool) -> some View {
        let activeCores = state?.activeCores ?? 0
        let warningMinutes = state?.warningMinutes
        return VStack(alignment: .leading, spacing: 18) {
            let cpu = VStack(alignment: .leading, spacing: 3) {
                figure(L.socCPU, value: state?.cpu ?? "—", color: DS3.s1,
                       count: activeCores > 0 ? L.socCoreCount(activeCores) : nil, active: active)
                if let minutes = warningMinutes, let since = state?.warningSince {
                    warningNote(L.socWarningNote(minutes), since: since, active: active)
                }
                if let failure = state?.failure {
                    Text(failure).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(DS3.hotInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Group {
                if active {
                    cpu.onGeometryChange(for: Bool.self) { geometry in
                        let group = geometry.frame(in: .scrollView)
                        guard let bounds = geometry.bounds(of: .scrollView), group.height > 0 else { return false }
                        let viewport = CGRect(origin: .zero, size: bounds.size)
                        return group.intersection(viewport).height >= group.height * 0.999
                    } action: { onWarningGroupVisibility($0) }
                    .onDisappear { onWarningGroupVisibility(false) }
                } else {
                    cpu
                }
            }
            .overlay(alignment: .topLeading) { warningAnchor }
            .frame(minHeight: hasGPU ? 87 : 135, alignment: warningMinutes == nil ? .leading : .topLeading)
            if hasGPU {
                figure(L.socGPU, value: state?.gpu ?? "—", color: SocPalette.gpuStroke,
                       count: state?.gpuCores.flatMap { $0 > 0 ? L.socCoreCount($0) : nil },
                       dashed: chartMode == .together, active: active)
                    .frame(minHeight: 87, alignment: .leading)
            } else {
                Text(L.socGPUUnavailable).font(.system(size: 12.5)).foregroundStyle(DS3.muted)
            }
        }
    }

    private func figure(_ name: String, value: String, color: Color,
                        count: String? = nil, dashed: Bool = false, active: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Group {
                    if dashed {
                        Path { path in path.move(to: CGPoint(x: 0, y: 2)); path.addLine(to: CGPoint(x: 18, y: 2)) }
                            .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [5, 4]))
                    } else { Capsule().fill(color) }
                }
                .frame(width: 18, height: 4).accessibilityHidden(true)
                Text(name).font(.system(size: 17, weight: .bold))
                if let count {
                    Text(count).font(.system(size: 13, weight: .medium)).foregroundStyle(DS3.muted)
                        .lineLimit(1).monospacedDigit().socHelp(count, active: active)
                }
            }
            .frame(minHeight: 25)
            usageValue(value).monospacedDigit().lineLimit(1)
                .padding(.trailing, 3)
                .minimumScaleFactor(0.8)
        }
        .accessibilityElement(children: .combine)
    }

    private func usageValue(_ value: String) -> Text {
        if value.hasSuffix("%") {
            let number = Text(value.dropLast().trimmingCharacters(in: .whitespaces))
                .font(.system(size: 40, weight: .bold)).tracking(-1.2)
            let percent = Text("%").font(.system(size: 29, weight: .semibold)).tracking(-0.7)
            return Text("\(number)\(percent)")
        }
        return Text(value).font(.system(size: 40, weight: .bold)).foregroundStyle(DS3.muted)
    }

    @ViewBuilder
    private func warningNote(_ label: String, since: Date, active: Bool) -> some View {
        let text = Text(label).font(.system(size: 12, weight: .semibold)).monospacedDigit()
            .foregroundStyle(DS3.amberInk)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("cpu-load-note")
        if active {
            Group {
                if let noteFocus, let noteAccessibilityFocus {
                    text.focusable().focused(noteFocus).accessibilityFocused(noteAccessibilityFocus)
                } else {
                    text
                }
            }
            .onGeometryChange(for: SocWarningNoteGeometry.self) { geometry in
                let note = geometry.frame(in: .scrollView)
                guard let bounds = geometry.bounds(of: .scrollView), note.height > 0 else {
                    return SocWarningNoteGeometry(since: since, visibility: .obscured)
                }
                let viewport = CGRect(origin: .zero, size: bounds.size)
                let fraction = note.intersection(viewport).height / note.height
                let visibility: SocNoteVisibility = fraction >= 0.999 ? .full : fraction >= 0.5 ? .compact : .obscured
                return SocWarningNoteGeometry(since: since, visibility: visibility)
            } action: { onNoteVisibility($0.visibility, $0.since) }
            .onDisappear { onNoteVisibility(.obscured, nil) }
        } else {
            text
        }
    }
}

private struct SocWarningNoteGeometry: Equatable {
    let since: Date
    let visibility: SocNoteVisibility
}

@MainActor
func cpuPageInput(_ model: AppModel, compactSub: Bool = false) -> CPUPageModel.Input {
    CPUPageModel.Input(cpu: model.socCurrentCPU, ncpu: model.socActiveCPUCount, chip: model.socChipName,
                       block: model.cpuBlock.phase, highSince: model.cpuHighSince,
                       now: model.socReadingAt, intervalSeconds: model.settings.fastIntervalSeconds,
                       gpuUtil: model.gpuUtil, compactSub: compactSub)
}
