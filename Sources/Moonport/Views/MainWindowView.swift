// Views/MainWindowView.swift
// One window chrome for both modes (REDESIGN-HOME, 01-window-chrome.md): the header (title block, mode switch,
// per-mode actions) and the single background (`DS3.ground` + `DS3OrbField`). Under the header the This Mac
// content is the Home page (HomeView.swift) or one section page in place of it (the real CPU, Memory,
// Storage, Battery, Security, Backups, System and History pages); only the shown page is mounted
// (HIDDEN-CONTENT-WORK). The Report
// sheet is presented over both while `router.isReportShown`.

import SwiftUI
import AppKit
import Charts
import Observation

/// Vertical band the window's traffic-light buttons occupy, measured from the window's
/// top edge. `.windowStyle(.hiddenTitleBar)` (MoonportApp.swift) keeps AppKit's
/// standard titlebar and lets it draw those buttons over our content — they are not
/// SwiftUI views, so nothing in `toolbar`'s layout knows they are there. The header's
/// `.padding(.leading, 20)` leaves the buttons their own column above the title block;
/// this constant is the vertical counterpart: the title block is padded down by it
/// (01-window-chrome: «pushed down 21 pt under the traffic lights») instead of being left to
/// centre itself against the window edge. Calibrated once from a screenshot — the
/// acceptance test is equal INK gaps above and below the title block, not this literal.
private let headerTrafficLightBand: CGFloat = 21

@MainActor struct MainWindowPointerInput: ViewModifier {
    let tracker: DS3PointerTracker
    let router: NavigationRouter
    let notice: Binding<Bool>
    let viewport: Binding<MacViewport?>
    var facts: @MainActor (NSWindow) -> DS3PointerFacts = DS3PointerFacts.read

    var enabled: Bool {
        guard !router.isReportShown, !notice.wrappedValue else { return false }
        let page = router.destination.page
        guard router.mode == .mac, MacViewport.retains(page) else { return true }
        guard let viewport = viewport.wrappedValue, viewport.page == page else { return false }
        return !viewport.closed && viewport.windowVisible && viewport.windowKey && viewport.presenting
            && viewport.mountsPage && !viewport.waitingForCapture && !viewport.restoring
    }

    func body(content: Content) -> some View {
        content.ds3PointerTracking(tracker, enabled: enabled, facts: { window in
            guard enabled else {
                return DS3PointerFacts(active: false, visible: false, minimized: false, exposed: false, key: false)
            }
            return facts(window)
        })
    }
}

@MainActor
struct MainWindowView: View {
    var model: AppModel
    var iphone: IPhoneModel = .shared
    /// Tests: shows this notice instead of asking `LegacyNotice.atLaunch` (the presence check of V16).
    var legacyNoticeOverride: LegacyNotice? = nil
    /// The Welcome pending file: the real one in the app, a temp file in tests.
    var pendingURL: URL = WelcomePending.defaultURL

    /// REDESIGN-FOUNDATION: mode, report tab and (later) pages go through the router.
    @State private var router = NavigationRouter()
    @State private var macCoveredPage: Page?
    @State private var socInteractions = SocPageInteractions()
    @State private var socFixtureRouteSeeded = false
    @State private var pointer = DS3PointerTracker()
    @State private var pointerViewport: MacViewport?
    /// Window width, measured once at the window root (REDESIGN-HOME D18). RESIZE-WIDTH-STATE: the body never reads
    /// the raw width (it changes every drag frame). It goes to `liveWidth` (read only by the Home attention slot) and to
    /// `breakpoints` (written only when a page breakpoint flips). Safe under `no-measured-size-feedback`: column counts
    /// and the hero column cannot change the window's own width.
    @State private var liveWidth = LiveWindowWidth(1150)
    @State private var breakpoints = PageBreakpoints(width: 1150)
    /// RESIZE-MOTION: the width tier (`WidthTier`), committed once per boundary crossing from the same measurement.
    /// Everything tier-shaped (Home tiles, Now cells) reads this, never the raw width; seeded by the first callback.
    @State private var tier = WidthTier.initial(width: 1150)
    @State private var tierSeeded = false
    /// RESIZE-MOTION C2: the committed form of each header action row (`HeaderActionsForm`), decided here with the
    /// tier from the window width so the change is inside the animation transaction — never by layout.
    @State private var macActionsCompact = false
    @State private var iphoneActionsCompact = false
    /// IPHONE-UNLINK Stage C: the restart confirm panel is shown (root overlay below). View state, memory only.
    @State private var iphoneRestartConfirmShown = false
    /// RESIZE-MOTION C2: the subtitle form the content-fit probe chose last (`subtitleView`); drives opacity only.
    @State private var subtitleLevel = SubtitleLevel.full
    @State private var subtitleLevelSeeded = false
    /// MOONPORT-RENAME D7: the one-time Moonport Welcome panel. nil = nothing to say or already dismissed; the
    /// overlay is mounted only while it is set (`no-unseen-work`). Seeded once in `.onAppear`, set after a 0.6 s delay.
    @State private var legacyNotice: LegacyNotice?
    @State private var legacyNoticeSeeded = false
    @State private var legacyNoticeTask: Task<Void, Never>?
    /// Toolbar geometry shared by the layout and the header-form fit formula (RESIZE-MOTION C2): keep them equal.
    private static let toolbarSpacing: CGFloat = 12
    private static let actionsTrailingPad: CGFloat = 18
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                toolbar

                // Only the content branches; the mode switch lives in `toolbar` outside this branch
                // (control-identity-branch).
                ZStack(alignment: .topLeading) {
                    if router.mode == .mac {
                        MacContentView(model: model, router: router, width: liveWidth, tier: tier, breakpoints: breakpoints,
                                       tracksWindow: true, noticeCovers: legacyNotice != nil,
                                       noticeNow: { legacyNotice != nil },
                                       windowInteractions: socInteractions,
                                       pointerViewport: $pointerViewport,
                                       coverReady: { ready in macCoveredPage = ready ? router.destination.page : nil })
                            .transition(.identity)
                    } else {
                        IPhoneModeView(model: iphone, onAskRestart: openRestartConfirm)
                            .transition(.identity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .onChange(of: L10nStore.shared.language) {
                model.relocalize()
                commitWidthState(liveWidth.value, seeding: false, animated: false)
            }
            // REDESIGN-NOTIFY: a notification click navigates through the view-owned router (R5, D15).
            .onChange(of: model.externalDestinationSerial) { if let d = model.consumeExternalDestination() { router.navigate(to: d) } }
            .onAppear {
                if let d = model.consumeExternalDestination() {
                    router.navigate(to: d)
                } else if !socFixtureRouteSeeded, let route = model.socFixtureDestination {
                    if model.socFixtureReturnsHome {
                        router.openSocFromHome(.now, keyboard: true)
                        _ = router.back()
                    } else {
                        router.navigate(to: route)
                    }
                }
                socFixtureRouteSeeded = true
            }
            .background {
                if router.mode == .mac {
                    if router.canGoBack && (!router.isInlineConfirmOpen || router.destination.page == .cpu) {
                        BackShortcuts(action: { _ = router.keyboardBack(escape: false) },
                                      escape: { _ = router.keyboardBack(escape: true) })
                    }
                } else if iphone.selectedDeviceKey != nil, !iphoneRestartConfirmShown {
                    BackShortcuts(action: { iphone.selectedDeviceKey = nil })
                }
            }
        }
        .accessibilityHidden(legacyNotice != nil)
        .allowsHitTesting(legacyNotice == nil)
        // One background owner for both modes (REDESIGN-HOME D13): nothing here depends on `router.mode`.
        .onChange(of: router.mode) {
            iphoneRestartConfirmShown = false
            macCoveredPage = nil
        }
        // IPHONE-UNLINK Stage C: the restart confirm, drawn above the toolbar and the page (mockup :56, :68).
        .overlayPreferenceValue(IPhoneActionsAnchorKey.self) { anchor in
            GeometryReader { proxy in
                if iphoneRestartConfirmShown, router.mode == .iphone, let anchor {
                    restartLayer(row: proxy[anchor], size: proxy.size)
                }
            }
        }
        .ds3Backdrop(orbs: model.socFixtureSolid || model.socFixtureReducedMotion ? [] : DS3OrbSpec.window)
        .preferredColorScheme(model.socFixtureIsDark.map { $0 ? .dark : .light })
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { w in
            liveWidth.value = w
            let nextBreakpoints = PageBreakpoints(width: w)
            if nextBreakpoints != breakpoints { breakpoints = nextBreakpoints }
            let seeding = !tierSeeded
            tierSeeded = true
            commitWidthState(w, seeding: seeding, animated: !seeding)
        }
        .ignoresSafeArea()
        .sheet(isPresented: Binding(get: { router.isReportShown && coverCanPresent },
                                    set: { shown in
            if shown { pointer.beginCover { router.isReportShown = true } }
            else { router.isReportShown = false }
        })) {
            ReportSheet(model: model) { router.isReportShown = false }
        }
        // MOONPORT-RENAME D7 (amendment 3): the Welcome panel as a centred overlay, mounted only while the notice exists. The window beneath
        // is hidden from accessibility and takes no clicks meanwhile.
        .overlay {
            if let notice = legacyNotice, coverCanPresent {
                LegacyNoticeOverlay(notice: notice, settings: model.settings, actions: .live(notice: notice),
                                    onFinished: { finishLegacyNotice() })
            }
        }
        .onAppear { seedLegacyNotice() }
        // A window seeded while another held the claim asks again once it is released (first window closed, no user close).
        .onChange(of: WelcomeClaim.shared.claimed) { _, claimed in
            guard !claimed, legacyNoticeOverride == nil, legacyNoticeSeeded, legacyNotice == nil, legacyNoticeTask == nil else { return }
            legacyNoticeSeeded = false
            seedLegacyNotice()
        }
        .onDisappear {
            pointer.stop()
            // The window went away without the user closing the panel (Cmd-W, red button): not a user close. Nothing is
            // written, the pending file stays, the claim goes back and the next window presents the panel again. The
            // launch gate stays held until a user close in some window.
            guard legacyNoticeTask != nil || legacyNotice != nil else { return }
            legacyNoticeTask?.cancel()
            legacyNoticeTask = nil
            legacyNotice = nil
            if legacyNoticeOverride == nil { LegacyNotice.releaseClaim() }
            legacyNoticeSeeded = false
        }
        .modifier(MainWindowPointerInput(tracker: pointer, router: router,
                                         notice: Binding(get: { legacyNotice != nil }, set: { _ in }),
                                         viewport: $pointerViewport))
        .background {
            if model.socFixtureSteppingAvailable {
                Button(L.commonSoC) { model.advanceSocFixture() }
                    .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                    .accessibilityLabel(L.commonSoC)
                    .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
            }
        }
    }

    private var coverCanPresent: Bool {
        router.mode != .mac || !MacViewport.retains(router.destination.page) || macCoveredPage == router.destination.page
    }

    /// Once per window (D7); the decision lives in `LegacyNotice.atLaunch` (views never read the fixture flag).
    private func seedLegacyNotice() {
        guard !legacyNoticeSeeded else { return }
        legacyNoticeSeeded = true
        guard let notice = legacyNoticeOverride ?? LegacyNotice.atLaunch(settings: model.settings, pendingURL: pendingURL) else { return }
        // Present once, 0.6 s after the window first appears, so the page's own entrance has finished. Amendment 4: the
        // shown flag is written when the user closes the panel (`finishLegacyNotice`), not here.
        // Cancelled when the window goes away first: nothing is written, and the notice goes back to the next window.
        legacyNoticeTask = Task {
            try? await Task.sleep(for: .seconds(0.6))
            guard !Task.isCancelled else { return }
            socInteractions.processDispatch?.cancel()
            pointer.beginCover { legacyNotice = notice }
            legacyNoticeTask = nil
        }
    }

    /// After the panel's exit animation (Later, Done, Esc). Writes the shown flag and deletes the pending file, except for the
    /// test override (it is not the launch's panel). Then unmounts the panel and opens the launch gate.
    private func finishLegacyNotice() {
        if legacyNoticeOverride == nil { LegacyNotice.markShown(settings: model.settings, pendingURL: pendingURL) }
        legacyNotice = nil
        model.welcome.release()
    }

    // MARK: Toolbar (single row: title block · mode switch · flexible gap · per-mode actions)

    private var toolbar: some View {
        // Custom layout instead of an HStack + centred overlay: the switch is centred in the window, and the
        // actions are proposed only the width that is really left beside it. The actions' form is committed at the
        // root from the same width (RESIZE-MOTION C2); the layout still proposes the real room, which the actions'
        // last-resort ViewThatFits uses.
        // The horizontal paddings (leading 20 / trailing 18) sit on the sides, not on the layout, so the
        // layout's centre is the window's centre.
        CentredToolbarLayout(spacing: Self.toolbarSpacing) {
            // Pushes the title/subtitle clear of the traffic lights, so the toolbar's own `.padding(.top, 14)`
            // reads as the gap between the buttons and the title. Padding, not `.offset`: the header has to
            // actually grow, or the subtitle would ride into the bottom hairline. `titleBlock` is the tallest
            // child, so the mode switch and the actions stay centred in the taller header.
            titleBlock
                .frame(maxWidth: 460, alignment: .leading)
                .padding(.top, headerTrafficLightBand)
                .padding(.leading, 20)
            // Centred in the window, outside the mode branch (control-identity-branch): the same x in both modes
            // at every width.
            DSSlidingSegmented(options: [AppMode.mac, .iphone], selection: $router.mode, size: .header, identifier: { m in
                m == .mac ? "main-mode-mac" : "main-mode-iphone"
            }, onReselect: { m in
                // The selected segment clicked again: This Mac → Home, Devices → the device list.
                if m == .mac && router.canGoBack { router.navigate(to: .home) }
                if m == .iphone && iphone.selectedDeviceKey != nil { iphone.selectedDeviceKey = nil }
            }) { m in
                m == .mac ? L.mainModeMac : L.mainModeDevices
            }
            Group {
                if router.mode == .mac {
                    MacHeaderActions(model: model, router: router, compact: macActionsCompact, pointer: pointer)
                } else {
                    IPhoneHeaderActions(model: iphone, compact: iphoneActionsCompact, onAskRestart: openRestartConfirm)
                }
            }
            .animation(nil, value: router.mode)
            .padding(.trailing, Self.actionsTrailingPad)
        }
        .padding(.top, 14)
        .padding(.bottom, 14)
        .background(toolbarChrome)
    }

    /// `DS3GlassBar` (material + `DS3.bar`, following Liquid Glass / Reduce Transparency), a 1 pt inner top rim (`rimMid`, the same
    /// fade-to-clear stroke the card sheen uses), a 1 pt bottom `line` and the `.header` shadow stack.
    private var toolbarChrome: some View {
        Group {
            if model.socFixtureSolid { SocPalette.solidBar }
            else { DS3GlassBar() }
        }
        .overlay(alignment: .top) {
            DS3StretchSprite(shape: Rectangle(), content: .topRim(stops: [.init(color: DS3.rimMid, location: 0), .init(color: .clear, location: 0.15)], lineWidth: 1))
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(DS3.line).frame(height: 1)
        }
        .ds3ElevationSprite(.header, cornerRadius: 0)
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(AppInfo.name)
                .font(.system(size: 19, weight: .bold))
                .tracking(-0.285) // 19 pt · −0.015em
                .lineSpacing(1.9) // 19 pt · 1.1 line-height
                .lineLimit(1)
                .truncationMode(.tail)
            subtitleView
        }
    }

    /// One line, form picked by the space the leading side is actually offered (`ViewThatFits`): the richest form
    /// that fits wins. Recorded departure from handoff 00 §3 «tier from the window width» (user 2026-10-25): the mode
    /// switch takes the centre, so the window width does not say how much room is left. RESIZE-MOTION C2: the
    /// `ViewThatFits` stays the laid-out element but is invisible; the child it picks commits `subtitleLevel` through
    /// `withAnimation`, and the visible texts are overlay layers that only cross-fade — the layout decision drives
    /// opacity, never layout (no-measured-size-feedback). `.help` carries the full form.
    private var subtitleView: some View {
        let tiers = subtitleTiers
        return ViewThatFits(in: .horizontal) {
            subtitleText(tiers.full).onAppear { commitSubtitleLevel(.full) }
            subtitleText(tiers.mid).onAppear { commitSubtitleLevel(.mid) }
            subtitleText(tiers.short).truncationMode(.tail).onAppear { commitSubtitleLevel(.short) }
        }
        .opacity(0)
        .overlay(alignment: .leading) {
            // Proposed the chosen child's width: an outgoing wider text truncates with `…` while it fades (one layout
            // per level change, none per frame); the common prefix of two forms renders on the same pixels.
            ZStack(alignment: .leading) {
                subtitleText(tiers.full).opacity(subtitleLevel == .full ? 1 : 0)
                subtitleText(tiers.mid).opacity(subtitleLevel == .mid ? 1 : 0)
                subtitleText(tiers.short).truncationMode(.tail).opacity(subtitleLevel == .short ? 1 : 0)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tiers.full)
        .help(tiers.full)
    }

    private func openRestartConfirm() {
        withAnimation(reduceMotion || DS3Motion.isFrozen ? .easeOut(duration: 0.12) : DS3Motion.popIn) {
            iphoneRestartConfirmShown = true
        }
    }

    /// Instant close (the mockup unmounts); the catcher covers the whole window, header included (mockup :68).
    @ViewBuilder
    private func restartLayer(row: CGRect, size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            Color.clear
                .frame(width: size.width, height: size.height)
                .contentShape(Rectangle())
                .onTapGesture { iphoneRestartConfirmShown = false }
                .accessibilityHidden(true)
            IPhoneRestartConfirm(
                onCancel: { iphoneRestartConfirmShown = false },
                onConfirm: {
                    iphoneRestartConfirmShown = false
                    Task { await iphone.restartConnectionService() }
                })
                .frame(width: row.maxX, alignment: .topTrailing)   // trailing edge on the row's trailing edge (mockup right:0)
                .padding(.top, row.minY + 44)                        // mockup top:44px
                .transition(.asymmetric(
                    insertion: reduceMotion || DS3Motion.isFrozen ? .opacity : DS3Motion.popPanelIn(anchor: .topTrailing),
                    removal: .identity))
        }
    }

    /// The content-fit probe's choice, committed as the visible form. The first write (launch) and Reduce Motion /
    /// the fixture are instant; every later change cross-fades with the tier spring.
    private func commitSubtitleLevel(_ level: SubtitleLevel) {
        let animated = subtitleLevelSeeded && !reduceMotion && !DS3Motion.isFrozen
        subtitleLevelSeeded = true
        guard level != subtitleLevel else { return }
        withAnimation(animated ? DS3Motion.tierChange : nil) { subtitleLevel = level }
    }

    private func subtitleText(_ s: String) -> some View {
        Text(s)
            .font(.system(size: 12))
            .foregroundStyle(DS3.muted)
            .monospacedDigit()
            .lineLimit(1)
    }

    /// full: model · chip · RAM · macOS ver (build) · uptime; mid drops the build; short keeps model · chip · uptime.
    /// Missing parts drop out; uptime is never dropped. No system yet → `mainCollectingInfo` in all three.
    private var subtitleTiers: (full: String, mid: String, short: String) {
        let none = L.mainCollectingInfo
        guard let sys = model.headerSystem else { return (none, none, none) }
        let ram = sys.memBytes.map { tight(fmtBytesParts($0)) }
        let osFull: String? = sys.osVersion.map { ver in
            let build = sys.osBuild.map { " (\($0))" } ?? ""
            return "macOS \(ver)\(build)"
        }
        let osShort: String? = sys.osVersion.map { "macOS \($0)" }
        let uptime = sys.uptimeSeconds.map { L.headerUptimeChip(fmtUptime(seconds: $0)) }

        func join(_ parts: [String?]) -> String {
            let present = parts.compactMap { $0 }
            return present.isEmpty ? none : present.joined(separator: " · ")
        }

        return (join([sys.modelName, sys.chip, ram, osFull, uptime]),
                join([sys.modelName, sys.chip, ram, osShort, uptime]),
                join([sys.modelName, sys.chip, uptime]))
    }

    /// Everything the window width decides — the tier and the two header forms — committed in ONE transaction
    /// (RESIZE-MOTION §3.1, C2). `seeding`: exact thresholds, no previous state (launch). `animated` is false for the
    /// seed and for a language switch (the strings swap instantly anyway); Reduce Motion and the fixture never animate.
    private func commitWidthState(_ w: CGFloat, seeding: Bool, animated: Bool) {
        let nextTier = seeding ? WidthTier.initial(width: w) : WidthTier.next(width: w, previous: tier)
        let macNext = HeaderActionsForm.compact(
            width: w, tier: nextTier, fitWidth: Self.fitWindowWidth(rowWidth: MacHeaderActions.fullRowIdealWidth()),
            previousCompact: seeding ? nil : macActionsCompact)
        let iphoneNext = HeaderActionsForm.compact(
            width: w, tier: nextTier, fitWidth: Self.fitWindowWidth(rowWidth: IPhoneHeaderActions.fullRowIdealWidth()),
            previousCompact: seeding ? nil : iphoneActionsCompact)
        guard nextTier != tier || macNext != macActionsCompact || iphoneNext != iphoneActionsCompact else { return }
        withAnimation((animated && !reduceMotion && !DS3Motion.isFrozen) ? DS3Motion.tierChange : nil) {
            tier = nextTier
            macActionsCompact = macNext
            iphoneActionsCompact = iphoneNext
        }
    }

    /// Smallest window width at which a header row of `rowWidth` pt shows its full form: the inverse of what
    /// `CentredToolbarLayout` proposes the trailing side, minus the actions' trailing padding (RESIZE-MOTION C2).
    @MainActor
    static func fitWindowWidth(rowWidth: CGFloat) -> CGFloat {
        CentredToolbarLayout.containerWidth(side: rowWidth + actionsTrailingPad, centreWidth: modeSwitchIdealWidth(),
                                            spacing: toolbarSpacing)
    }

    /// Ideal width of the header mode switch (the layout's centre), hosted once per language like the button labels.
    @MainActor
    private static func modeSwitchIdealWidth() -> CGFloat {
        ds3IdealWidth(key: "mode-switch|\(L.mainModeMac)|\(L.mainModeDevices)|header") {
            DSSlidingSegmented(options: [AppMode.mac, .iphone], selection: .constant(.mac), size: .header) { m in
                m == .mac ? L.mainModeMac : L.mainModeDevices
            }
        }
    }
}

/// This Mac content (HIDDEN-CONTENT-WORK): exactly one page is in the hierarchy — Home or the open section page.
/// Hidden content does no work (user rule 2026-10-28), so Home is unmounted while a page is open and rebuilt on
/// Back without its staggered entrance (APPEAR-COST D3: `homeEntrancePlayed`, set when Home is left, so a mounted Home never changes branch). Home owns no loader: a rebuild re-renders model state, and the attention card's
/// action state lives on the model (`AppModel.homeAdviceDispatch`). `body` reads no live model field:
/// `HomeView` and its slots do the reading. Internal (not private) so HiddenContentTests can host it.
@MainActor
struct MacContentView: View {
    let model: AppModel
    let router: NavigationRouter
    let width: LiveWindowWidth
    let tier: WidthTier
    let breakpoints: PageBreakpoints
    var socVisible = true
    var tracksWindow = false
    var noticeCovers = false
    var noticeNow: (@MainActor () -> Bool)? = nil
    var windowInteractions: SocPageInteractions? = nil
    var pointerViewport: Binding<MacViewport?> = .constant(nil)
    var cacheViewportBitmap: (NSView, NSRect) -> NSBitmapImageRep? = { $0.bitmapImageRepForCachingDisplay(in: $1) }
    var allocateBacking: @MainActor (NSView, NSRect) -> NSBitmapImageRep? = MacViewport.backingScaleBitmap
    var fillCache: @MainActor (NSView, NSRect, NSBitmapImageRep) -> NSBitmapImageRep? = MacViewport.fillCache
    var layerBitmap: @MainActor (NSView, NSRect) -> NSBitmapImageRep? = MacViewport.layerBitmap
    var coverReady: (Bool) -> Void = { _ in }
    var onPageAccess: (@MainActor @Sendable (String, Bool) -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.socFrozen) private var socFrozen
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    /// APPEAR-COST D3: Home's staggered entrance plays once per window. Flipped when Home is left (never while it is
    /// mounted: `homeEntrance` is a `@ViewBuilder` branch, and switching it would remount every card).
    @State private var homeEntrancePlayed = false
    @State private var socRouteMotion = SocRouteMotion()
    @State private var viewport = MacViewport()
    @State private var localInteractions = SocPageInteractions()
    @Environment(\.ds3PointerTracker) private var tracker

    private var interactions: SocPageInteractions { windowInteractions ?? localInteractions }
    private var page: Page { router.destination.page }
    private var covered: Bool { router.isReportShown || noticeCovers }
    private var visible: Bool { tracksWindow ? viewport.windowVisible : socVisible }
    private var eligible: Bool { visible && !covered }
    private var canInteract: Bool { eligible && (!tracksWindow || viewport.windowKey) }
    private var collectionAllowed: Bool { eligible && (!tracksWindow || viewport.allowsCollection) }

    func staticCover(_ size: NSSize?) -> NSImage? {
        guard MacViewport.retains(page) else { return nil }
        let liveWidth = width.value
        let renderWidth = size?.width ?? (liveWidth.isFinite && liveWidth > 0 ? liveWidth : 1150)
        let homeDisclosure = page == .home ? (router.homeCoverDisclosure?() ?? false) : nil
        let processes = page == .cpu ? router.socRouteRestoration.processCover?() : nil
        let recording = !viewport.presenting
        let display = MacPageDisplay(values: viewport.values, held: !recording)
        if page == .home, let homeDisclosure { viewport.values?.expanded = homeDisclosure }
        let content = Group {
            if page == .home {
                HomeView(model: model, router: router, width: width, tier: tier, animatesEntrance: false,
                         socEntriesActive: false, socReadingsVisible: true, layoutEligible: false,
                         canFocus: false, batteryEligible: false, canReadBattery: { false },
                         coverOffset: router.homeScrollY, coverShowAll: homeDisclosure)
            } else {
                CPUPage(model: model, router: router, narrow: breakpoints.narrow, width: renderWidth,
                        layoutEligible: false, inputEligible: false, canUseInput: { false },
                        coverOffset: router.socRouteRestoration.scrollY ?? 0, processCover: processes)
            }
        }
        .frame(width: renderWidth, height: size?.height, alignment: .topLeading)
        .clipped()
        .environment(\.colorScheme, colorScheme)
        .environment(\.displayScale, displayScale)
        .environment(\.ds3PointerTracker, nil)
        .environment(\.socFrozen, true)
        .environment(\.socEffectsVisible, false)
        .environment(\.macDisplay, display)
        let renderer = ImageRenderer(content: content)
        renderer.proposedSize = ProposedViewSize(width: renderWidth, height: size?.height)
        renderer.scale = displayScale
        if let raster = renderer.cgImage {
            let pointSize = size ?? NSSize(width: renderWidth, height: CGFloat(raster.height) / displayScale)
            if let image = MacViewport.image(NSBitmapImageRep(cgImage: raster), size: pointSize) { return image }
        }

        var image: NSImage?
        renderer.render(rasterizationScale: displayScale) { pointSize, draw in
            guard pointSize.width.isFinite, pointSize.height.isFinite, pointSize.width > 0, pointSize.height > 0 else { return }
            let data = NSMutableData()
            var mediaBox = CGRect(origin: .zero, size: pointSize)
            guard let consumer = CGDataConsumer(data: data as CFMutableData),
                  let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else { return }
            context.beginPDFPage(nil)
            draw(context)
            context.endPDFPage()
            context.closePDF()
            image = NSImage(data: Data(bytes: data.bytes, count: data.length))
        }
        return image
    }

    var body: some View {
        let selected = page
        let matched = viewport.page == selected
        let still = matched ? viewport.still : nil
        let mountsPage = !viewport.closed && (!matched || viewport.mountsPage)
            && (!covered || (matched && viewport.presenting))
        let restoring = matched && viewport.restoring
        let layout = matched && viewport.presenting && collectionAllowed && !viewport.interrupted
        // Keep the presentation intact until synchronous capture has finished.
        let held = restoring || (matched && !viewport.presenting) || (!matched && !collectionAllowed)
        let serial = router.navigationSerial
        let token = viewport.generation
        let values = mountsPage && MacViewport.retains(selected)
            ? viewport.prepareValues(for: selected, model: model, inactive: !collectionAllowed) : nil
        let display = MacPageDisplay(values: values, held: held, access: onPageAccess)
        let input = canInteract && !held && (!tracksWindow || viewport.allowsInput)
        let frozen = !input || (socFrozen && !(tracksWindow && values?.interactive == true))
        let canPlace: @MainActor @Sendable () -> Bool = {
            viewport.canPlace(selected, token: token, serial: serial, restoring: restoring,
                              router: router, visible: visible, notice: noticeNow?() ?? noticeCovers, tracked: tracksWindow)
        }
        let revealed = {
            viewport.canPlace(selected, token: token, serial: serial, restoring: false,
                              router: router, visible: visible, notice: noticeNow?() ?? noticeCovers, tracked: tracksWindow)
        }
        ZStack(alignment: .topLeading) {
            if selected == .home && mountsPage {
                HomeView(model: model, router: router, width: width, tier: tier,
                         animatesEntrance: input && !homeEntrancePlayed,
                         returnDuration: held ? nil : socRouteMotion.returnDuration(serial: serial),
                         resumesHome: socRouteMotion.shownHomeSerial == serial,
                         socEntriesActive: input, socReadingsVisible: true, layoutEligible: layout,
                         canFocus: input, batteryEligible: layout && !held,
                         canReadBattery: revealed,
                         onLayoutReady: {
                             guard canPlace() else { return }
                             _ = revealViewport(.home, token: token, serial: serial)
                         }, placementGeneration: token, canPlace: canPlace)
                    .environment(\.macDisplay, display)
                    .environment(\.ds3PointerTracker, input ? tracker : nil)
                    .environment(\.socFrozen, frozen)
                    .disabled(!input)
                    .opacity(restoring ? 0 : 1)
                    .allowsHitTesting(input)
                    .accessibilityHidden(!input)
                    .onAppear {
                        if !input { homeEntrancePlayed = true }
                        socRouteMotion.clear()
                    }
                    .onDisappear { homeEntrancePlayed = true }
                    .zIndex(0)
            }
            if selected == .cpu {
                if mountsPage {
                    CPUPage(model: model, router: router, narrow: breakpoints.narrow, width: width.value,
                            animatesRoute: !held, layoutEligible: layout, inputEligible: input,
                            windowInteractions: interactions, canUseInput: {
                                revealed() && (!tracksWindow || (viewport.windowKey && viewport.allowsInput))
                            }, onLayoutReady: {
                                guard canPlace() else { return }
                                _ = revealViewport(.cpu, token: token, serial: serial)
                            }, placementGeneration: token, canPlace: canPlace)
                        .environment(\.macDisplay, display)
                        .environment(\.ds3PointerTracker, input ? tracker : nil)
                        .disabled(!input)
                        .opacity(restoring ? 0 : 1)
                        .allowsHitTesting(input)
                        .accessibilityHidden(!input)
                        .environment(\.socEffectsVisible, input)
                        .environment(\.socFrozen, frozen)
                        .transition(.identity)
                        .onAppear {
                            socRouteMotion.enter(serial: serial, resumes: router.socRouteRestoration.appeared || held)
                        }
                        .onChange(of: router.navigationSerial) { _, serial in
                            if router.destination.page == .cpu { socRouteMotion.updateSerial(serial) }
                        }
                        .zIndex(1)
                }
            } else if router.destination.page == .memory {
                MemoryPage(model: model, router: router)
                    .id(router.destination.page)
                    .transition(.identity)
                    .zIndex(1)
            } else if router.destination.page == .storage {
                StoragePage(model: model, router: router, breakpoints: breakpoints)
                    .id(router.destination.page)
                    .transition(.identity)
                    .zIndex(1)
            } else if router.destination.page == .battery {
                BatteryPage(model: model, router: router, width: width)
                    .id(router.destination.page)
                    .transition(.identity)
                    .zIndex(1)
            } else if router.destination.page == .security {
                SecurityPage(model: model, router: router, narrow: breakpoints.narrow)
                    .id(router.destination.page)
                    .transition(.identity)
                    .zIndex(1)
            } else if router.destination.page == .backups {
                BackupsPage(model: model, router: router, narrow: breakpoints.narrow)
                    .id(router.destination.page)
                    .transition(.identity)
                    .zIndex(1)
            } else if router.destination.page == .system {
                SystemPage(model: model, router: router)
                    .id(router.destination.page)
                    .transition(.identity)
                    .zIndex(1)
            } else if router.destination.page == .history {
                HistoryPage(model: model, router: router, narrow: breakpoints.narrow)
                    .id(router.destination.page)
                    .transition(.identity)
                    .zIndex(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            if MacViewport.retains(page) {
                MacViewportAnchor(viewport: viewport, tracksWindow: tracksWindow,
                                  invalidate: { visible, key, closing in
                    let lostVisibility = viewport.allowsCollection && !visible
                    if lostVisibility || closing { viewport.interrupted = true }
                    let lostInput = viewport.allowsInput && (!visible || !key || closing)
                    if lostInput { interactions.processDispatch?.cancel() }
                    viewport.allowsCollection = visible && !closing
                    viewport.allowsInput = visible && key && !closing
                    if closing {
                        model.detachSocPage(viewport.owner)
                    } else if lostVisibility {
                        model.setSocPageActive(viewport.owner, active: false)
                        if viewport.page == page, router.mode == .mac {
                            viewport.captureIfMounted(native: viewport.presenting, using: cacheViewportBitmap,
                                                      allocateBacking: allocateBacking, fillCache: fillCache,
                                                      layerBitmap: layerBitmap, fallback: staticCover)
                        }
                    }
                    if lostInput { interactions.revokeInput() }
                }, changed: { visible, key, closing in
                    viewport.windowVisible = visible
                    viewport.windowKey = key
                    if closing { viewport.close() }
                    else { reconcileViewport(published: true) }
                }, laidOut: { reconcileViewport() })
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .topLeading) {
            if let still {
                MacViewportStill(image: still)
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
                    .clipped()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.identity)
            }
        }
        .onAppear { pointerViewport.wrappedValue = viewport }
        .onChange(of: page, initial: true) { reconcileViewport() }
        .onChange(of: covered, initial: true) { reconcileViewport() }
        .onChange(of: socVisible) { reconcileViewport() }
        .onDisappear {
            if pointerViewport.wrappedValue === viewport { pointerViewport.wrappedValue = nil }
            interactions.revokeInput()
            model.detachSocPage(viewport.owner)
            viewport.close()
        }
        .onChange(of: router.destination.page == .home) { _, isHome in
            if !isHome { homeEntrancePlayed = true }
        }
        // The transaction form this file used before; nil under Reduce Motion / frozen = instant swap.
        .animation((reduceMotion || DS3Motion.isFrozen || router.destination.page == .cpu || router.socHomeReturn != nil
                    || socRouteMotion.returnDuration(serial: router.navigationSerial) != nil)
                    ? nil : .easeOut(duration: 0.25),
                   value: router.destination.page == .home)
    }

    private func reconcileViewport() {
        reconcileViewport(published: false)
    }

    private func reconcileViewport(published: Bool) {
        guard router.mode == .mac, !viewport.closed, !viewport.capturing else { return }
        if viewport.interrupted {
            guard published else { return }
            if viewport.mountsPage && (viewport.presenting || covered) {
                viewport.park()
            }
            viewport.interrupted = false
        }
        if viewport.page != page {
            interactions.revokeInput()
            model.detachSocPage(viewport.owner)
            viewport.select(page)
            if MacViewport.retains(page) {
                _ = viewport.prepareValues(for: page, model: model, inactive: !collectionAllowed)
            }
        }
        guard MacViewport.retains(page) else {
            coverReady(false)
            return
        }
        if !canInteract || !collectionAllowed { interactions.processDispatch?.cancel() }
        if collectionAllowed {
            viewport.resume()
        } else if covered || viewport.presenting {
            model.setSocPageActive(viewport.owner, active: false)
            if viewport.mountsPage {
                let selected = page
                let generation = viewport.generation
                viewport.captureIfMounted(native: viewport.presenting, using: cacheViewportBitmap,
                                          allocateBacking: allocateBacking, fillCache: fillCache,
                                          layerBitmap: layerBitmap, fallback: staticCover)
                guard router.mode == .mac, !viewport.closed else { return }
                guard page == selected, viewport.page == selected, viewport.generation == generation,
                      !collectionAllowed, covered || viewport.presenting else {
                    reconcileViewport()
                    return
                }
                if covered || !tracksWindow { interactions.revokeInput() }
                viewport.park()
            }
        }
        updateSampling()
        coverReady(covered && !viewport.mountsPage)
    }

    private func updateSampling() {
        guard router.mode == .mac, page == .cpu, viewport.page == .cpu, !viewport.closed else { return }
        let active = collectionAllowed && viewport.mountsPage && viewport.presenting
            && !viewport.restoring && !viewport.interrupted
        model.attachSocPage(viewport.owner, active: active)
        model.setSocPageActive(viewport.owner, active: active)
    }

    private func revealViewport(_ page: Page, token: Int, serial: Int) -> Bool {
        let restoring = viewport.restoring
        guard viewport.canPlace(page, token: token, serial: serial, restoring: restoring,
                                router: router, visible: visible, notice: noticeNow?() ?? noticeCovers,
                                tracked: tracksWindow) else { return false }
        if page == .home { socRouteMotion.shownHomeSerial = serial }
        if restoring {
            viewport.finishRestore()
            onPageAccess?("commit", false)
            updateSampling()
        }
        return true
    }
}

struct MacLanding: Equatable {
    let y: CGFloat
    let limit: CGFloat
    let viewport: CGSize
    let content: CGSize
    let top: CGFloat?
}

struct MacTargetBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        if let next = nextValue() { value = next }
    }
}

extension View {
    @MainActor
    func macLanding(enabled: Bool, generation: Int, serial: Int, needsTarget: Bool,
                    action: @escaping @MainActor (MacLanding) -> Void) -> some View {
        backgroundPreferenceValue(MacTargetBounds.self) { target in
            if enabled {
                Color.clear
                    .onGeometryChange(for: MacLanding?.self) { geometry in
                        let content = geometry.size
                        let y = -geometry.frame(in: .scrollView).minY
                        guard let viewport = geometry.bounds(of: .scrollView)?.size,
                              content.width.isFinite, content.height.isFinite, viewport.width.isFinite,
                              viewport.height.isFinite, y.isFinite, content.width > 0, content.height > 0,
                              viewport.width > 0, viewport.height > 0 else { return nil }
                        let bounds = target.map { geometry[$0] }
                        if needsTarget {
                            guard let bounds, bounds.minY.isFinite, bounds.minX.isFinite,
                                  bounds.width.isFinite, bounds.height.isFinite, bounds.height > 0 else { return nil }
                        }
                        return MacLanding(y: y, limit: max(0, content.height - viewport.height),
                                          viewport: viewport, content: content, top: bounds?.minY)
                    } action: { landing in
                        if let landing { action(landing) }
                    }
                    .id([generation, serial])
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

@MainActor
private final class SocRouteMotion {
    var shownHomeSerial: Int?
    private var serial: Int?
    private var start: CFTimeInterval?

    func enter(serial: Int, resumes: Bool) {
        self.serial = serial
        start = resumes ? nil : CACurrentMediaTime()
    }

    func updateSerial(_ serial: Int) { self.serial = serial }

    func returnDuration(serial: Int) -> Double? {
        guard serial - 1 == self.serial else { return nil }
        guard let start else { return 0.25 }
        return Self.duration(elapsed: CACurrentMediaTime() - start)
    }

    nonisolated static func duration(elapsed: Double) -> Double {
        let damping = 0.75
        let frequency = 2 * Double.pi / 0.50
        let damped = frequency * (1 - damping * damping).squareRoot()
        let residual = exp(-damping * frequency * elapsed)
            * (cos(damped * elapsed) + damping * frequency / damped * sin(damped * elapsed))
        let distance = min(1, max(0, 1 - residual))
        return distance < 0.04 ? 0 : 0.25 * distance
    }

    func clear() {
        serial = nil
        start = nil
    }
}

/// The subtitle form the content-fit probe chose (RESIZE-MOTION C2).
private enum SubtitleLevel { case full, mid, short }

/// Esc and ⌘[ = Back (handoff 00 §5), installed only while a section page, the report or an iPhone device page is shown
/// (REDESIGN-FOUNDATION D8). Zero-size and hidden from accessibility: the visible Back chip
/// (REDESIGN-HOME) carries the label.
private struct BackShortcuts: View {
    let action: () -> Void
    var escape: (() -> Void)? = nil
    var body: some View {
        ZStack {
            Button(L.homeBackA11y, action: escape ?? action).keyboardShortcut(.escape, modifiers: [])
                .accessibilityLabel(L.homeBackA11y)
            Button(L.homeBackA11y, action: action).keyboardShortcut("[", modifiers: .command)
                .accessibilityLabel(L.homeBackA11y)
        }
        .buttonStyle(.plain)
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }
}

@MainActor final class MacPageValues {
    let page: Page
    var home: (input: HomeInput, pressure: MemoryPressureLevel?, gpu: Int?, interval: Int)?
    var errors: (advice: String?, brew: String?)?
    var chips: [HomeChip] = []
    var expanded = false
    var bar: (state: CPUPageModel, chip: String, cores: Int, cadence: Int?, warning: Int?, compact: Bool)?
    var chip: (temperature: Int?, thermal: ThermalLevel?, watts: Double?, battery: BatteryChargeState?)?
    var chart: SocChartSeries?
    var register: SocUsageRegister.Readings?
    var gpu: (shape: SocGPUListShape, scale: Double?)?
    var rows: [Int32: GPUProcessRow] = [:]
    var headings: [[Int]: (mean: Double?, frequency: FrequencyState)] = [:]
    var loads: [Int: Int] = [:]
    var sensors: (state: SensorsState, tiers: SocSensorsModel.PresentationRows?, superGroup: Bool)?
    var processes: SocProcessCover?
    var interactive = false
    var reduced = false
    var solid = false
    var increased = false
    var sections = false
    var expandedCores = false
    var together = false

    init(page: Page) { self.page = page }

    func seed(_ model: AppModel, page: Page, inactive: Bool) {
        interactive = model.socR18Fixture?.interactive == true
        reduced = model.socFixtureReducedMotion
        solid = model.socFixtureSolid
        increased = model.socFixtureIncreasedContrast
        sections = model.socFixtureRevealSections
        expandedCores = model.socInitialCoreDisclosure
        together = model.socInitialChartTogether
        guard inactive else { return }
        if page == .home {
            home = HomeNowCard.readings(model)
            errors = (model.security.adviceError, model.brew.upgradeError)
            chips = HomeModel.chips(HomeInput.attention(model))
        } else if page == .cpu {
            bar = CPUPageBar.readings(model, compact: model.socInitialCompactWarning)
            chip = (model.socTempC, model.thermal, model.socLive.powerW, model.battery?.state)
            sensors = SocSensorsCard.readings(model)
            processes = SocProcessCard.initialCover(model)
        }
    }
}

struct MacPageDisplay: Sendable {
    var values: MacPageValues? = nil
    var held = false
    var access: (@MainActor @Sendable (String, Bool) -> Void)? = nil
}

extension EnvironmentValues {
    @Entry var macDisplay = MacPageDisplay()
}

/// Presentation lifetime for one selected window route. The sampler has a
/// separate app-wide gate and retains readings independently of this image.
@MainActor @Observable
final class MacViewport {
    private(set) var owner = UUID()
    private(set) var page: Page?
    private(set) var generation = 0
    private(set) var mountsPage = true
    private(set) var presenting = false
    private(set) var restoring = false
    var waitingForCapture: Bool { false }
    private(set) var closed = false
    var windowVisible = false
    var windowKey = false
    private(set) var still: NSImage?
    @ObservationIgnored private(set) var values: MacPageValues?
    @ObservationIgnored var interrupted = false
    @ObservationIgnored var allowsCollection = false
    @ObservationIgnored var allowsInput = false
    @ObservationIgnored weak var anchor: NSView?
    @ObservationIgnored private var pendingStill: NSImage?
    @ObservationIgnored private(set) var capturing = false
    @ObservationIgnored private var lastViewportRect: NSRect?

    static func retains(_ page: Page) -> Bool { page == .home || page == .cpu }

    func prepareValues(for page: Page, model: AppModel, inactive: Bool) -> MacPageValues {
        if let values, values.page == page { return values }
        let values = MacPageValues(page: page)
        values.seed(model, page: page, inactive: inactive)
        self.values = values
        return values
    }

    func canPlace(_ page: Page, token: Int, serial: Int, restoring expected: Bool,
                  router: NavigationRouter, visible: Bool, notice: Bool, tracked: Bool) -> Bool {
        restoring == expected && router.mode == .mac && router.destination.page == page
            && router.navigationSerial == serial && self.page == page && generation == token
            && !closed && mountsPage && presenting && !capturing && !interrupted && visible
            && (!tracked || allowsCollection) && !router.isReportShown && !notice
    }

    func select(_ page: Page) {
        if !Self.retains(page) || values?.page != page { values = nil }
        interrupted = false
        self.page = page
        if page == .cpu { owner = UUID() }
        generation &+= 1
        mountsPage = true
        presenting = false
        restoring = false
        lastViewportRect = nil
        pendingStill = nil
        still = nil
    }

    @discardableResult
    func noteLayout() -> Bool {
        guard let anchor, let host = anchor.window?.contentView else { return false }
        let rect = anchor.convert(anchor.bounds, to: host).intersection(host.bounds)
        guard rect.width.isFinite, rect.height.isFinite, rect.width > 0, rect.height > 0 else { return false }
        let scaled = host.convertToBacking(rect)
        guard scaled.width.isFinite, scaled.height.isFinite, scaled.width >= 2, scaled.height >= 2 else { return false }
        lastViewportRect = rect
        return true
    }

    func captureIfMounted(native: Bool = true,
                          using makeBitmap: (NSView, NSRect) -> NSBitmapImageRep? = { $0.bitmapImageRepForCachingDisplay(in: $1) },
                          allocateBacking: @MainActor (NSView, NSRect) -> NSBitmapImageRep? = MacViewport.backingScaleBitmap,
                          fillCache: @MainActor (NSView, NSRect, NSBitmapImageRep) -> NSBitmapImageRep? = MacViewport.fillCache,
                          layerBitmap: @MainActor (NSView, NSRect) -> NSBitmapImageRep? = MacViewport.layerBitmap,
                          fallback: (NSSize?) -> NSImage? = { _ in nil }) {
        guard let page, !closed, mountsPage, !restoring, still == nil, pendingStill == nil, !capturing else { return }
        let generation = generation
        capturing = true
        defer { capturing = false }
        if native { noteLayout() }
        let image: NSImage?
        if native, let host = anchor?.window?.contentView, let lastViewportRect {
            let rect = lastViewportRect.intersection(host.bounds)
            let backing = host.convertToBacking(rect)
            if rect.width.isFinite, rect.height.isFinite, rect.width > 0, rect.height > 0,
               backing.width.isFinite, backing.height.isFinite, backing.width >= 2, backing.height >= 2 {
                func cachedImage(_ allocation: NSBitmapImageRep?) -> NSImage? {
                    guard let allocation, let bitmap = fillCache(host, rect, allocation) else { return nil }
                    return Self.image(bitmap, size: rect.size)
                }
                image = cachedImage(makeBitmap(host, rect))
                    ?? cachedImage(allocateBacking(host, rect))
                    ?? layerBitmap(host, rect).flatMap { Self.image($0, size: rect.size) }
                    ?? fallback(rect.size)
            } else {
                image = fallback(lastViewportRect.size)
            }
        } else {
            image = fallback(lastViewportRect?.size)
        }
        guard self.page == page, self.generation == generation, !closed, mountsPage, !restoring else { return }
        pendingStill = image
    }

    static func backingScaleBitmap(_ host: NSView, rect: NSRect) -> NSBitmapImageRep? {
        let backing = host.convertToBacking(rect)
        guard backing.width.isFinite, backing.height.isFinite, backing.width >= 2, backing.height >= 2,
              ceil(backing.width) < CGFloat(Int.max), ceil(backing.height) < CGFloat(Int.max) else { return nil }
        return NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(ceil(backing.width)),
                                pixelsHigh: Int(ceil(backing.height)), bitsPerSample: 8, samplesPerPixel: 4,
                                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                                bitsPerPixel: 0)
    }

    static func fillCache(_ host: NSView, _ rect: NSRect, _ bitmap: NSBitmapImageRep) -> NSBitmapImageRep? {
        bitmap.size = rect.size
        host.cacheDisplay(in: rect, to: bitmap)
        return bitmap
    }

    static func layerBitmap(_ host: NSView, _ rect: NSRect) -> NSBitmapImageRep? {
        let backing = host.convertToBacking(rect)
        guard let model = host.layer, rect.width > 0, rect.height > 0,
              backing.width.isFinite, backing.height.isFinite, backing.width >= 2, backing.height >= 2,
              ceil(backing.width) < CGFloat(Int.max), ceil(backing.height) < CGFloat(Int.max) else { return nil }
        let width = Int(ceil(backing.width))
        let height = Int(ceil(backing.height))
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: format) else { return nil }
        let layer = model.presentation() ?? model
        let y = host.isFlipped == layer.isGeometryFlipped ? rect.minY - host.bounds.minY : host.bounds.maxY - rect.maxY
        let crop = CGRect(x: layer.bounds.minX + rect.minX - host.bounds.minX,
                          y: layer.bounds.minY + y, width: rect.width, height: rect.height)
        let sx = CGFloat(width) / crop.width
        let sy = CGFloat(height) / crop.height
        if layer.isGeometryFlipped { context.translateBy(x: 0, y: CGFloat(height)) }
        context.scaleBy(x: sx, y: layer.isGeometryFlipped ? -sy : sy)
        context.translateBy(x: -crop.minX, y: -crop.minY)
        context.clip(to: crop)
        layer.render(in: context)
        return context.makeImage().map { NSBitmapImageRep(cgImage: $0) }
    }

    static func image(_ bitmap: NSBitmapImageRep, size: NSSize) -> NSImage? {
        bitmap.size = size
        // A mounted Home or SoC viewport contains multiple colors even in a
        // frozen fixture. Reject an empty or flat cache before parking it.
        guard bitmap.pixelsWide > 0, bitmap.pixelsHigh > 0,
              let first = bitmap.colorAt(x: 0, y: 0) else { return nil }
        for row in 0..<12 {
            let y = (bitmap.pixelsHigh - 1) * row / 11
            for column in 0..<16 {
                let x = (bitmap.pixelsWide - 1) * column / 15
                if let color = bitmap.colorAt(x: x, y: y), color.alphaComponent > 0, color != first {
                    let image = NSImage(size: size)
                    image.addRepresentation(bitmap)
                    return image
                }
            }
        }
        return nil
    }

    func park() {
        guard !closed, !capturing, mountsPage else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            generation &+= 1
            still = still ?? pendingStill
            pendingStill = nil
            mountsPage = false
            presenting = false
            restoring = false
        }
    }

    func resume() {
        pendingStill = nil
        guard !presenting else { return }
        withTransaction(Transaction(animation: nil)) {
            if !mountsPage {
                generation &+= 1
                restoring = true
            }
            mountsPage = true
            presenting = true
        }
    }

    func finishRestore() {
        withTransaction(Transaction(animation: nil)) {
            still = nil
            restoring = false
        }
    }

    func close() {
        values = nil
        interrupted = false
        allowsCollection = false
        allowsInput = false
        closed = true
        generation &+= 1
        pendingStill = nil
        still = nil
        lastViewportRect = nil
    }
}

/// Native viewport bounds and window facts. The anchor never draws or takes input.
private struct MacViewportAnchor: NSViewRepresentable {
    let viewport: MacViewport
    var tracksWindow: Bool
    var invalidate: (Bool, Bool, Bool) -> Void
    var changed: (Bool, Bool, Bool) -> Void
    var laidOut: () -> Void

    func makeNSView(context: Context) -> Observer {
        let observer = Observer()
        observer.tracksWindow = tracksWindow
        configure(observer)
        return observer
    }

    private func configure(_ observer: Observer) {
        viewport.anchor = observer
        observer.viewport = viewport
        observer.invalidate = invalidate
        observer.changed = changed
        observer.laidOut = laidOut
    }

    func updateNSView(_ observer: Observer, context: Context) { configure(observer) }
    static func dismantleNSView(_ observer: Observer, coordinator: ()) { observer.stop() }

    final class Observer: NSView {
        var tracksWindow = false
        weak var viewport: MacViewport?
        var invalidate: ((Bool, Bool, Bool) -> Void)?
        var changed: ((Bool, Bool, Bool) -> Void)?
        var laidOut: (() -> Void)?
        private var notifications: [NSObjectProtocol] = []
        private var facts: (visible: Bool, key: Bool, closed: Bool)?
        private var publish: Task<Void, Never>?
        private var layoutNotice: Task<Void, Never>?
        private var reportedLayout = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if tracksWindow, let window, window !== newWindow { invalidate?(false, false, false) }
            super.viewWillMove(toWindow: newWindow)
        }

        override func layout() {
            super.layout()
            reportLayout()
        }

        private func reportLayout() {
            guard let viewport, viewport.noteLayout() else { return }
            guard !reportedLayout else { return }
            reportedLayout = true
            layoutNotice?.cancel()
            layoutNotice = Task { @MainActor [weak self] in
                guard !Task.isCancelled, let self, self.window != nil else { return }
                self.laidOut?()
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            reportLayout()
            guard tracksWindow, let window else { return }
            let names: [NSNotification.Name] = [NSWindow.didChangeOcclusionStateNotification,
                                                NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                                                NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                                                NSWindow.willCloseNotification]
            let center = NotificationCenter.default
            notifications = names.map { name in
                center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.refresh(closing: name == NSWindow.willCloseNotification,
                                      resigningKey: name == NSWindow.didResignKeyNotification)
                    }
                }
            }
            for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
                notifications.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refresh() }
                })
            }
            refresh()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            reportLayout()
        }

        private func refresh(closing: Bool = false, resigningKey: Bool = false) {
            guard facts?.closed != true else { return }
            let visible = !closing && NSApp.isActive && window?.isVisible == true && window?.isMiniaturized == false
                && window?.occlusionState.contains(.visible) == true
            let key = visible && !resigningKey && window?.isKeyWindow == true
            guard facts?.visible != visible || facts?.key != key || closing else { return }
            invalidate?(visible, key, closing)
            facts = (visible, key, closing)
            publish?.cancel()
            publish = Task { @MainActor [weak self] in
                guard !Task.isCancelled else { return }
                self?.changed?(visible, key, closing)
            }
        }

        func stop() {
            for observer in notifications { NotificationCenter.default.removeObserver(observer) }
            notifications.removeAll()
            facts = nil
            publish?.cancel()
            publish = nil
            layoutNotice?.cancel()
            layoutNotice = nil
            reportedLayout = false
        }
    }
}

private struct MacViewportStill: NSViewRepresentable {
    let image: NSImage

    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.identifier = NSUserInterfaceItemIdentifier("mac-viewport-still")
        view.imageScaling = .scaleNone
        view.imageAlignment = .alignTopLeft
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ view: NSImageView, context: Context) { view.image = image }
}

// MARK: - This Mac header actions

// Extracted from MainWindowView so that only this small subtree re-executes on live ticks / assessment
// changes — it is the only place in the header that reads the model's assessment and report state, so
// MainWindowView.body itself does not depend on them.

/// Status pill · Report · Refresh report (01-window-chrome, «This Mac actions»).
@MainActor
struct MacHeaderActions: View {
    let model: AppModel
    let router: NavigationRouter
    /// The committed form (RESIZE-MOTION C2, `HeaderActionsForm`): compact below the tier boundary and whenever the
    /// full row would not fit with the margin to spare, decided at the window root inside the tier transaction so
    /// Report and Refresh animate between their two forms (one identity each).
    let compact: Bool
    let pointer: DS3PointerTracker

    var body: some View {
        let tasks = HomeModel.tasks(model.assessment, report: model.homeReport, disk: model.disk, battery: model.battery)
        let status = HomeModel.status(scan: HomeModel.scan(model.blockState(.scan)), tasks: tasks)
        let busy = model.isCollectingReport
        // Last resort only: the committed form leaves `HeaderActionsForm.margin` to spare, so this fallback fires
        // only when one layout pass loses more than that (programmatic resize, fullscreen exit, a flick) and then
        // snaps to compact rather than overlapping the mode switch. A status change never changes the form.
        ViewThatFits(in: .horizontal) {
            row(status: status, busy: busy, compact: compact)
            row(status: status, busy: busy, compact: true)
        }
    }

    private func row(status: HomeStatus, busy: Bool, compact: Bool) -> MacActionsRow {
        MacActionsRow(status: status, busy: busy, compact: compact,
                      onReport: showReport,
                      onRefresh: { model.refreshReport(trigger: .button) })
    }

    func showReport() {
        pointer.beginCover { router.isReportShown = true }
    }

    /// Ideal width of the full row with the WIDEST of the four status texts, so the committed form never depends on
    /// the live status. Hosted once per language and status by `ds3IdealWidth` (RESIZE-MOTION C2).
    @MainActor
    static func fullRowIdealWidth() -> CGFloat {
        let statuses: [HomeStatus] = [.checking, .good, .attention, .critical]
        return statuses.map { status in
            ds3IdealWidth(key: "mac-actions-full|\(L10nStore.shared.language.rawValue)|\(status)") {
                MacActionsRow(status: status, busy: false, compact: false, onReport: {}, onRefresh: {})
            }
        }.max() ?? 0
    }
}

/// One row at one form, built from values only (no model) so the width probe can host it with any status.
private struct MacActionsRow: View {
    let status: HomeStatus
    let busy: Bool
    let compact: Bool
    let onReport: () -> Void
    let onRefresh: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            HeaderStatusPill(status: status)
            reportButton
            refreshButton
        }
    }

    /// One button in both forms (RESIZE-MOTION §3.3): the label slot and the padding animate with the tier, the text
    /// keeps a constant frame and only fades, so the capsule shrinks into the mockup's 34 pt circle (D4).
    private var reportButton: some View {
        let font = Font.system(size: 13, weight: .semibold)
        let labelW = ds3IdealWidth(key: "report|\(L.commonReport)|13s") { Text(L.commonReport).font(font).lineLimit(1) }
        let iconW = ds3IdealWidth(key: "report|doc.text|13") { Image(systemName: "doc.text").font(.system(size: 13)) }
        return Button { onReport() } label: {
            HStack(spacing: compact ? 0 : 7) {
                Image(systemName: "doc.text").font(.system(size: 13))
                Color.clear
                    .frame(width: compact ? 0 : labelW)
                    .overlay(alignment: .leading) { Text(L.commonReport).frame(width: labelW, alignment: .leading) }
                    .clipped()
                    .opacity(compact ? 0 : 1)
            }
        }
        .buttonStyle(DS3ButtonStyle(kind: .secondary, height: 34, hPad: compact ? (34 - iconW) / 2 : 15, topRim: 1,
                                    disabledOpacity: 0.5))
        .reportActionTraits(busy: busy)
    }

    private var refreshButton: some View {
        let font = Font.system(size: 13, weight: .semibold)
        let longW = ds3IdealWidth(key: "refresh|\(L.commonRefreshReport)|13s") { Text(L.commonRefreshReport).font(font).lineLimit(1) }
        let shortW = ds3IdealWidth(key: "refresh|\(L.commonRefresh)|13s") { Text(L.commonRefresh).font(font).lineLimit(1) }
        return Button { onRefresh() } label: {
            // The slot keeps the width while the spinner shows (swap-in-place); the two texts cross-fade in it.
            Color.clear
                .frame(width: compact ? shortW : longW)
                .overlay { Text(L.commonRefreshReport).frame(width: longW).opacity(compact ? 0 : 1) }
                .overlay { Text(L.commonRefresh).frame(width: shortW).opacity(compact ? 1 : 0) }
                .clipped()
                .dsSwapInPlace(busy) { DS3Spinner(role: .onSolidRing, size: 13) }
        }
        .buttonStyle(DS3ButtonStyle(kind: .primary, height: 34, hPad: 16, disabledOpacity: 0.5))
        .disabled(busy)
        .accessibilityLabel(busy ? L.commonRefreshing : L.commonRefreshReport)
        .ds3BusyValue(busy)
        .accessibilityIdentifier("main-refresh")
        .layoutPriority(2)
    }
}

/// The header status pill: not a button. The status is computed by `MacHeaderActions` (the same task list as the
/// Attention card, so the two never disagree) so the width probe can host the pill with any status. No
/// `.animation(_:value:)` (animation-value-size-coupling); the full text shows unless even the compact row of
/// `MacHeaderActions` does not fit.
private struct HeaderStatusPill: View {
    let status: HomeStatus

    var body: some View {
        let (colour, ink, text) = look(status)
        HStack(spacing: 8) {
            Circle().fill(colour).frame(width: 7, height: 7)
            Text(text).font(.system(size: 13, weight: .semibold)).foregroundStyle(ink).lineLimit(1)
        }
        .padding(.horizontal, 14)
        .frame(height: 34)
        .ds3TintPanel(colour, from: 0.14, to: 0.14, ring: 0.45, cornerRadius: 999)
        .accessibilityElement(children: .combine)
    }

    private func look(_ status: HomeStatus) -> (Color, Color, String) {
        switch status {
        case .checking: return (DS3.muted, DS3.inkSoft, L.commonChecking)
        case .good: return (DS3.green, DS3.greenInk, L.commonAllGood)
        case .attention: return (DS3.amber, DS3.amberInk, L.commonNeedsAttention)
        case .critical: return (DS3.hot, DS3.hotInk, L.commonCritical)
        }
    }
}

private extension View {
    /// What both Report button forms share: tooltip, busy-disabled, label and identifier (the button opens a
    /// modal sheet, so it has no selected state).
    func reportActionTraits(busy: Bool) -> some View {
        self.help(L.commonReport)
            .disabled(busy)
            .accessibilityLabel(L.commonReport)
            .accessibilityIdentifier("main-report")
            .layoutPriority(1)
    }
}

/// Three subviews in order: leading, centre, trailing. The centre sits at the container's horizontal midpoint at its
/// ideal size; the sides are proposed only the width left on their side of it (minus `spacing`), so a side that
/// adapts to its proposal (`ViewThatFits`) picks its form from the real room. A side that reports more than it was
/// proposed keeps its size and stays flush at its own edge; the centre does not move.
struct CentredToolbarLayout: Layout {
    var spacing: CGFloat = 12

    /// Room one side is proposed in a container of `container` pt: the layout's rule, also used by
    /// `MainWindowView.fitWindowWidth` through its inverse `containerWidth` (RESIZE-MOTION C2).
    static func sideWidth(container: CGFloat, centreWidth: CGFloat, spacing: CGFloat) -> CGFloat {
        max(0, container / 2 - centreWidth / 2 - spacing)
    }

    /// Inverse of `sideWidth`: the smallest container width that proposes `side` pt to each side.
    static func containerWidth(side: CGFloat, centreWidth: CGFloat, spacing: CGFloat) -> CGFloat {
        2 * (side + spacing) + centreWidth
    }

    private func sideProposals(width: CGFloat?, height: CGFloat?, centreWidth: CGFloat)
        -> (leading: ProposedViewSize, trailing: ProposedViewSize) {
        guard let width else {
            return (ProposedViewSize(width: nil, height: height), ProposedViewSize(width: nil, height: height))
        }
        let side = Self.sideWidth(container: width, centreWidth: centreWidth, spacing: spacing)
        return (ProposedViewSize(width: side, height: height), ProposedViewSize(width: side, height: height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 3 else { return .zero }
        let centre = subviews[1].sizeThatFits(.unspecified)
        let sides = sideProposals(width: proposal.width, height: proposal.height, centreWidth: centre.width)
        let leading = subviews[0].sizeThatFits(sides.leading)
        let trailing = subviews[2].sizeThatFits(sides.trailing)
        let width = proposal.width ?? (leading.width + spacing + centre.width + spacing + trailing.width)
        return CGSize(width: width, height: max(leading.height, centre.height, trailing.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let centre = subviews[1].sizeThatFits(.unspecified)
        let sides = sideProposals(width: bounds.width, height: proposal.height, centreWidth: centre.width)
        let midY = bounds.midY
        subviews[0].place(at: CGPoint(x: bounds.minX, y: midY), anchor: .leading, proposal: sides.leading)
        subviews[1].place(at: CGPoint(x: bounds.midX, y: midY), anchor: .center, proposal: .unspecified)
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: midY), anchor: .trailing, proposal: sides.trailing)
    }
}
