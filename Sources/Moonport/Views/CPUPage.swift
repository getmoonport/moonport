// Views/CPUPage.swift
// SOC-PAGE-DESIGN: the SoC route and its local readout. Sampling and ranking
// are independent of the window's report state.
import SwiftUI
import Observation
import AppKit

extension EnvironmentValues {
    @Entry var socSolidMaterial = false
    @Entry var socReducedMotion = false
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
    @State private var onscreen = false
    @State private var last: Value?

    var body: some View {
        let active = enabled && (!scrollViewport || onscreen)
        let current = active ? read() : nil
        content(current ?? last ?? retained, active)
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
final class SocPageInteractions {
    @ObservationIgnored var chartEscape: (() -> Bool)?
    @ObservationIgnored var coresEscape: (() -> Bool)?
    @ObservationIgnored var processEscape: (() -> Bool)?
    var scrolling = false

    func escape() -> Bool {
        chartEscape?() == true || coresEscape?() == true || processEscape?() == true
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
    var onWarningNoteEvent: ((SocWarningNoteEvent) -> Void)? = nil

    @State private var pulse: CardID?
    @State private var routeEntered = false
    @State private var routeOpaque = false
    @State private var noteVisibility = SocNoteVisibility.obscured
    @State private var warningGroupVisible = false
    @State private var observedNote = false
    @State private var revealedWarning: Date?
    @State private var warningFocus = SocWarningFocus()
    @State private var warningInputMonitor: Any?
    @State private var interactions = SocPageInteractions()
    @State private var position = ScrollPosition(edge: .top)
    @State private var scrollReady = false
    @State private var scrollRestore = SocScrollRestore()
    @State private var restoreLanded = false
    @State private var restoreLayoutReady = false
    @State private var seededAlertFocus = false
    @State private var samplerID = UUID()
    @FocusState private var noteFocused: Bool
    @AccessibilityFocusState private var noteAccessibilityFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.socFrozen) private var frozen

    private var routeMoves: Bool {
        animatesRoute && !reduceMotion && !model.socFixtureReducedMotion && !frozen
            && !router.socRouteRestoration.appeared
    }

    private var warningSince: Date? {
        model.socWarningMinutes == nil ? nil : model.cpuHighSince
    }

    var body: some View {
        let restoration = router.socRouteRestoration
        let resumed = restoration.appeared
        let serial = router.navigationSerial
        let readsEnabled = restoreLanded || restoration.scrollY == nil
        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                CPUPageBar(model: model, narrow: narrow || width < 1040,
                           compactWarning: observedNote ? noteVisibility != .obscured : !resumed && model.socInitialCompactWarning,
                           onWarning: {
                    activateWarning(serial: serial) {
                        withAnimation(reduceMotion || model.socFixtureReducedMotion ? nil : .smooth) {
                            proxy.scrollTo(SocUsageAnchor.warning, anchor: .top)
                        }
                    }
                }, onBack: { _ = router.back() })
                .opacity(routeMoves && !routeOpaque ? 0.38 : 1)
                ScrollView {
                    VStack(alignment: .leading, spacing: SocPageLayout.cardGap) {
                        SoCCards(model: model, width: width, interactions: interactions, restoration: restoration,
                                 seedInspection: !resumed, enabled: readsEnabled,
                                 noteFocus: $noteFocused, noteAccessibilityFocus: $noteAccessibilityFocused,
                                 onNoteVisibility: { visibility, since in
                                     noteVisibility = visibility
                                     observedNote = true
                                     revealedWarning = visibility == .full ? since : nil
                                     onWarningNoteEvent?(.visibility(visibility, since))
                                     applyWarningFocus()
                                 },
                                 onWarningGroupVisibility: {
                                     warningGroupVisible = $0
                                     applyWarningFocus()
                                 })
                            .id(CardID.cpu)
                            .geometryGroup()
                            .sectionFocusPulse(pulse == .cpu)
                        SocCoresCard(model: model, width: width, interactions: interactions, restoration: restoration,
                                     enabled: readsEnabled)
                            .geometryGroup()
                        SocSensorsCard(model: model, width: width)
                            .geometryGroup()
                        SocProcessCard(model: model, transport: model.socUsesFixture ? model.socFixtureTransport : SocNativeActions.transport,
                                       interactions: interactions, restoration: restoration, seedFixtureInspection: !resumed,
                                       onConfirmShown: { router.isInlineConfirmOpen = $0 },
                                       reveal: { id in
                                           cancelWarningFocus()
                                           cancelScrollRestore()
                                           proxy.scrollTo(id, anchor: nil)
                                       })
                            .id(CardID.procs)
                            .geometryGroup()
                            .sectionFocusPulse(pulse == .procs)
                    }
                    .padding(.top, 16)
                    .padding(.horizontal, SocPageLayout.inset)
                    .padding(.bottom, 36)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background { liveRestoreLayout(serial: serial) }
                    .environment(\.socInScrollViewport, true)
                }
                .scrollPosition($position)
                .onScrollPhaseChange { _, phase, context in
                    interactions.scrolling = phase != .idle
                    if phase == .interacting || phase == .decelerating {
                        cancelWarningFocus()
                        if !restoreLanded || scrollRestore.target != nil {
                            cancelScrollRestore()
                            restoration.scrollY = max(0, context.geometry.contentOffset.y + context.geometry.contentInsets.top)
                        }
                    }
                }
                .onScrollGeometryChange(for: SocPageScroll.self) { geometry in
                    SocPageScroll(y: geometry.contentOffset.y + geometry.contentInsets.top,
                                  limit: max(0, geometry.contentSize.height + geometry.contentInsets.top
                                             + geometry.contentInsets.bottom - geometry.containerSize.height),
                                  laidOut: geometry.containerSize.height > 0 && geometry.contentSize.height > 0)
                } action: { _, scroll in
                    updateScroll(scroll, serial: serial)
                }
                .ds3KeepFocusScroll(pulse, top: .cpu, proxy: proxy, router: router)
                .offset(x: routeMoves && !routeEntered ? 28 : 0)
                .opacity(routeMoves && !routeOpaque ? 0.38 : 1)
            }
            .onAppear {
                router.socEscape = { [weak handlers = interactions, weak pageRouter = router] in
                    if pageRouter?.isInlineConfirmOpen == true { return handlers?.processEscape?() ?? false }
                    return handlers?.escape() ?? false
                }
            }
            .task(id: scrollReady ? serial : nil) {
                guard !Task.isCancelled, scrollReady, !router.isReportShown, router.mode == .mac,
                      serial == router.navigationSerial, router.destination.page == .cpu else { return }
                pulse = nil
                let focus = restoration.consumeFocus(in: router.destination, serial: serial)
                if let focus {
                    cancelWarningFocus()
                    cancelScrollRestore()
                    restoration.scrollY = nil
                    proxy.scrollTo(focus, anchor: .top)
                }
                if !resumed && !seededAlertFocus && model.socInitialAlertFocus && focus != .procs {
                    seededAlertFocus = true
                    activateWarning(serial: serial, forceReveal: true) {
                        proxy.scrollTo(SocUsageAnchor.warning, anchor: .top)
                    }
                }
                guard let focus else { return }
                pulse = focus
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled { pulse = nil }
            }
        }
        .onChange(of: serial) { _, serial in
            if let request = warningFocus.request, request.serial != serial { cancelWarningFocus() }
        }
        .onChange(of: warningFocus.request == nil ? nil : warningSince) { _, since in
            if let request = warningFocus.request, request.since != since { cancelWarningFocus() }
        }
        .onDisappear {
            cancelWarningFocus()
            restoration.appeared = true
            router.socEscape = nil
            router.isInlineConfirmOpen = false
            model.detachSocPage(samplerID)
        }
        .onAppear {
            model.attachSocPage(samplerID)
            if routeMoves {
                withAnimation(DS3Motion.page) { routeEntered = true }
                withAnimation(.easeOut(duration: 0.25)) { routeOpaque = true }
            } else {
                routeEntered = true
                routeOpaque = true
            }
        }
        .environment(\.socSolidMaterial, model.socFixtureSolid)
        .environment(\.socReducedMotion, model.socFixtureReducedMotion)
        .environment(\.ds3ContrastOverride, model.socFixtureIncreasedContrast ? .increased : nil)
    }

    @ViewBuilder
    private func liveRestoreLayout(serial: Int) -> some View {
        if restoreLanded && !restoreLayoutReady && scrollRestore.target != nil {
            // Mount after enabling viewport content so unchanged geometry still acknowledges its layout.
            Color.clear.onGeometryChange(for: SocPageScroll?.self) { geometry in
                let content = geometry.frame(in: .scrollView)
                guard let viewport = geometry.bounds(of: .scrollView),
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
        guard scroll.laidOut, serial == router.navigationSerial, !router.isReportShown, router.mode == .mac,
              router.destination.page == .cpu else { return }
        let restoration = router.socRouteRestoration
        let link = restoration.pendingFocus(in: router.destination, serial: serial)
        if !scrollReady {
            scrollReady = true
            if link == nil && !restoreLanded { scrollRestore = SocScrollRestore(target: restoration.scrollY) }
        }
        guard link == nil else { return }
        if liveLayout {
            guard restoreLanded, !restoreLayoutReady, scrollRestore.target != nil else { return }
            restoreLayoutReady = true
        }
        // The retained layout reached its provisional offset. Wait for one layout with live viewport content.
        guard !restoreLanded || restoreLayoutReady else { return }
        if let y = scrollRestore.update(y: scroll.y, limit: scroll.limit, settled: restoreLayoutReady) {
            position.scrollTo(y: y)
        } else if let target = scrollRestore.target {
            if abs(scroll.y - min(target, scroll.limit)) < 1 { restoreLanded = true }
        } else {
            restoreLanded = true
            restoreLayoutReady = true
            restoration.scrollY = max(0, scroll.y)
        }
    }

    private func cancelScrollRestore() {
        scrollRestore.cancel()
        restoreLanded = true
        restoreLayoutReady = true
    }

    private func activateWarning(serial: Int, forceReveal: Bool = false, reveal: () -> Void) {
        guard let since = warningSince else { return }
        cancelScrollRestore()
        warningFocus.activate(serial: serial, since: since)
        if warningInputMonitor == nil {
            warningInputMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]) { event in
                cancelWarningFocus()
                return event
            }
        }
        if forceReveal || !warningGroupVisible { reveal() }
        applyWarningFocus()
    }

    private func applyWarningFocus() {
        guard let request = warningFocus.request else { return }
        let visible = !router.isReportShown && router.mode == .mac && router.destination.page == .cpu
        if warningFocus.take(serial: router.navigationSerial, since: warningSince,
                             revealed: warningGroupVisible ? revealedWarning : nil, visible: visible) {
            noteFocused = true
            onWarningNoteEvent?(.keyboardFocusAssigned(request.since))
            noteAccessibilityFocused = true
            onWarningNoteEvent?(.accessibilityFocusAssigned(request.since))
        }
        if warningFocus.request == nil { cancelWarningFocus() }
    }

    private func cancelWarningFocus() {
        warningFocus.cancel()
        if let warningInputMonitor {
            NSEvent.removeMonitor(warningInputMonitor)
            self.warningInputMonitor = nil
        }
    }
}

private struct SocPageScroll: Equatable {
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
    @State private var warningHover = false
    @FocusState private var warningFocused: Bool

    var body: some View {
        let state = CPUPageModel.make(cpuPageInput(model))
        let chip = model.socChipName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        HStack(spacing: 14) {
            Button(action: onBack) {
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
            .buttonStyle(SocPressStyle())
            .accessibilityLabel(L.homeBackA11y)
            .accessibilityIdentifier("page-back")
            .layoutPriority(1)
            HomeIconTile(symbol: Page.cpu.symbol)
            identity(state, chip: chip)
            if let minutes = model.socWarningMinutes {
                warning(minutes).layoutPriority(1)
            } else if state.tag == .failed || state.tag == .loading {
                DS3Tag(tone: state.tag == .failed ? .hot : .neutral, text: state.tagText)
                    .help(state.failureNote ?? state.tagText)
                    .layoutPriority(1)
            }
            SocReadoutChip(model: model, narrow: narrow, tagVisible: state.tag == .high).layoutPriority(1)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 14)
        .frame(minHeight: 72)
        .background { SocBarMaterial() }
        .overlay(alignment: .bottom) { Rectangle().fill(DS3.line).frame(height: 1) }
    }

    private func identity(_ state: CPUPageModel, chip: String) -> some View {
        let count = model.socActiveCPUCount
        let reduced = [chip.isEmpty ? nil : chip, L.socCPUCoreCount(count)].compactMap { $0 }.joined(separator: " · ")
        let full = model.socUsesFixture ? nil : [chip.isEmpty ? nil : chip, L.socCPUUpdates(count, model.settings.fastIntervalSeconds)]
            .compactMap { $0 }.joined(separator: " · ")
        let shortChip = chip.hasPrefix("Apple M") ? String(chip.dropFirst(6)) : ""
        let short = [shortChip.isEmpty ? nil : shortChip, L.socCoreCount(count)].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 1) {
            Text(Page.cpu.title)
                .font(.system(size: 22, weight: .heavy)).tracking(-0.4)
                .frame(minHeight: 26.4)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Group {
                if state.subIsFailure {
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
        .help(full ?? reduced)
    }

    private func warning(_ minutes: Int) -> some View {
        let label = L.socWarningNote(minutes)
        let compact = compactWarning && !warningHover && !warningFocused && (contrastOverride ?? systemContrast) != .increased
        let moves = !reduceMotion && !fixtureMotion && !frozen
        return Button(action: onWarning) {
            HStack(spacing: 0) {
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
        }
        .buttonStyle(.plain)
        .focused($warningFocused)
        .onHover { warningHover = $0 }
        .accessibilityLabel(L.socHighAlert)
        .accessibilityValue(label)
        .accessibilityIdentifier("soc-high-alert")
        .help(label)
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
    var noteFocus: FocusState<Bool>.Binding? = nil
    var noteAccessibilityFocus: AccessibilityFocusState<Bool>.Binding? = nil
    var onNoteVisibility: (SocNoteVisibility, Date?) -> Void = { _, _ in }
    var onWarningGroupVisibility: (Bool) -> Void = { _ in }
    @State private var selectedMode: SocChartMode?
    @State private var lastLayout: SocUsageLayout?

    private var chartMode: SocChartMode {
        selectedMode ?? ((restoration?.chartTogether ?? model.socInitialChartTogether) ? .together : .separate)
    }

    var body: some View {
        usageCard(lastLayout ?? restoration?.usageLayout ?? SocUsageLayout())
    }

    private func usageLayout() -> SocUsageLayout {
        let readiness = model.socChartReadiness
        let hasGPU = model.gpuUtil != nil || readiness.hasGPU
        let loading: Bool
        switch model.cpuBlock.phase {
        case .loading: loading = true
        case .failed: loading = false
        case .ok: loading = model.socCurrentCPU == nil
        }
        return SocUsageLayout(hasGPU: hasGPU, waiting: loading && readiness.collecting && !hasGPU,
                              showsSelector: hasGPU && !readiness.collecting)
    }

    private func usageCard(_ layout: SocUsageLayout) -> some View {
        SocCard(title: L.cpuUsage, caption: L.socChartWindow, spacing: 15, trailing: {
            if layout.showsSelector {
                SocViewportContent(enabled: enabled, read: { chartMode }) { _, active in
                    if active {
                        SocSegmented(options: SocChartMode.allCases,
                                     selection: Binding(get: { chartMode }, set: {
                                         selectedMode = $0
                                         restoration?.chartTogether = $0 == .together
                                     }),
                                     label: L.socChartLayout) { $0.title }
                    } else {
                        let metrics = DSSegmentedSize.section
                        HStack(spacing: metrics.gap) {
                            ForEach(SocChartMode.allCases, id: \.self) { mode in
                                Text(mode.title).font(metrics.font).lineLimit(1)
                                    .padding(.horizontal, metrics.hPad).padding(.vertical, metrics.vPad)
                            }
                        }
                        .padding(3).accessibilityHidden(true)
                    }
                }
            }
        }) {
            SocViewportContent(enabled: enabled, retained: layout, onRead: {
                lastLayout = $0
                restoration?.usageLayout = $0
            }, read: usageLayout) { current, active in
                upperUsage(current ?? layout, active: active)
            }
            if !layout.waiting {
                SocUsageRegister(model: model, fallbackHasGPU: layout.hasGPU, restoration: restoration, enabled: enabled)
            }
        }
    }

    @ViewBuilder
    private func upperUsage(_ layout: SocUsageLayout, active: Bool) -> some View {
        if layout.waiting {
            Group {
                if active { SocWait() }
                else { Color.clear.accessibilityHidden(true) }
            }
            .frame(height: 459)
            .overlay(alignment: .topLeading) { warningAnchor }
        } else {
            HStack(alignment: .top, spacing: 20) {
                SocViewportContent(enabled: active, retained: restoration?.usageReadings,
                                   onRead: { restoration?.usageReadings = $0 }, read: currentReadings) { current, visible in
                    readings(current, hasGPU: layout.hasGPU, active: visible)
                }
                .frame(width: SocPageLayout.readingWidth(width), alignment: .leading)
                SocChartRegion(model: model, seedTopCPU: seedInspection && model.socInitialChartSample,
                               pinInitialHover: model.socInitialChartPin, mode: chartMode, includeGPU: layout.hasGPU,
                               interactions: interactions, enabled: active)
            }
        }
    }

    private func currentReadings() -> SocUsageReadings {
        let input = cpuPageInput(model)
        let state = CPUPageModel.make(input)
        return SocUsageReadings(cpu: state.hero.value, gpu: state.gpu.value, activeCores: input.ncpu,
                                gpuCores: model.socLive.gpuCoreCount, warningMinutes: model.socWarningMinutes,
                                warningSince: model.cpuHighSince, failure: state.failureNote)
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
