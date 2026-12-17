// Views/HomeView.swift
// REDESIGN-HOME (stage B): the Home page of This Mac — scan banner, attention slot, Now slot,
// Sections grid. Each slot is its own struct that reads only what it renders (the observation
// split the old KPI row used), so a live tick re-runs the slot it affects and not the whole page.

import SwiftUI

extension HomeTone {
    var ds3Tag: DS3Tag.Tone {
        switch self {
        case .green: return .green
        case .neutral: return .neutral
        case .amber: return .amber
        case .hot: return .hot
        }
    }

    /// Text colour in the tone (the `-ink` variants: `light-theme-ink-variants`).
    var ink: Color {
        switch self {
        case .green: return DS3.greenInk
        case .neutral: return DS3.muted
        case .amber: return DS3.amberInk
        case .hot: return DS3.hotInk
        }
    }

    /// Dot / fill colour in the tone.
    var base: Color {
        switch self {
        case .green: return DS3.green
        case .neutral: return DS3.muted
        case .amber: return DS3.amber
        case .hot: return DS3.hot
        }
    }
}

extension HomeInput {
    /// Everything the tiles and the page bars derive from. Reads the live fields, so only the views
    /// that render tiles may call it.
    @MainActor
    static func make(_ model: AppModel, includeSoc: Bool = true) -> HomeInput {
        let sp = PerfSignposts.begin(PerfSignposts.homeInput)
        defer { sp.end() }
        let report = model.homeReport
        let battery = model.battery ?? report.battery
        return HomeInput(assessment: model.assessment, report: report, scan: model.blockState(.scan),
                         load: includeSoc ? model.load : nil, ncpu: includeSoc ? model.socActiveCPUCount : 0,
                         processCount: includeSoc ? model.processCount : nil,
                         mem: model.mem, swap: model.swap, disk: model.disk,
                         hasBattery: battery != nil, battery: model.battery,
                         batteryMaxMAh: model.batteryDetail?.maxCapacityMAh,
                         batteryRawPercent: model.batteryDetail?.rawHealthOneDecimal, batteryPrefersRaw: model.settings.batteryShowsRawMac,
                         system: model.headerSystem, claudeBackup: model.claudeBackup,
                         backupStaleHours: model.settings.backupStaleHours, lowSpacePercent: model.settings.lowSpacePercent,
                         history: [], now: model.now(),
                         historyDigest: model.history.homeDigest,
                         socTempC: includeSoc ? model.socTempC : nil, thermal: includeSoc ? model.thermal : nil,
                         cpu: includeSoc ? model.socCurrentCPU : nil, cpuHighSince: includeSoc ? model.cpuHighSince : nil,
                         socPhase: includeSoc ? model.cpuBlock.phase : nil,
                         socWarningMinutes: includeSoc ? model.socWarningMinutes : nil,
                         socChipName: includeSoc ? model.socChipName : nil)
    }

    /// What the attention slot needs (tasks and chips): the assessment, the report, the scan state and
    /// the two live values the task wording uses. The Now/tile-only live fields (`load`, `mem`, `swap`,
    /// `processCount`) are left empty so a 2 s tick does not re-run the attention card.
    @MainActor
    static func attention(_ model: AppModel) -> HomeInput {
        let report = model.homeReport
        return HomeInput(assessment: model.assessment, report: report, scan: model.blockState(.scan),
                         load: nil, ncpu: model.ncpu, processCount: nil, mem: nil, swap: nil, disk: model.disk,
                         hasBattery: false, battery: model.battery, system: nil, claudeBackup: nil,
                         backupStaleHours: model.settings.backupStaleHours, lowSpacePercent: model.settings.lowSpacePercent,
                         history: [], now: model.now())
    }

    /// The eight section tiles (seven without a battery) for the current model state.
    @MainActor
    static func tiles(_ model: AppModel, narrow: Bool = false, includeSoc: Bool = true) -> [HomeTile] {
        let sp = PerfSignposts.begin(PerfSignposts.homeTiles)
        defer { sp.end() }
        let input = make(model, includeSoc: includeSoc)
        let scan = HomeModel.scan(input.scan)
        let tasks = HomeModel.tasks(input.assessment, report: input.report, disk: input.disk, battery: model.battery)
        return HomeModel.tiles(input, tasks: tasks, scan: scan, narrow: narrow)
    }
}

extension View {
    /// Home's staggered entrance. The offscreen visual harness has no window, so `onAppear` never fires there
    /// and an animated entrance would stay at opacity 0: it renders its states with `enabled: false`; `MacContentView` also passes `false` for every Home mount after the first per window (APPEAR-COST).
    @ViewBuilder
    func homeEntrance(delay: Double, enabled: Bool) -> some View {
        if enabled { ds3Appear(delay: delay) } else { self }
    }
}

@MainActor
struct HomeView: View {
    let model: AppModel
    let router: NavigationRouter
    let width: LiveWindowWidth
    let tier: WidthTier
    /// `false` in the offscreen visual harness and on every Home mount after the first per window (APPEAR-COST D3: Back
    /// to Home shows the cards in place under the crossfade `MacContentView` already runs).
    var animatesEntrance = true
    var returnDuration: Double? = nil
    var resumesHome = false
    var socEntriesActive = true
    var socReadingsVisible = true
    var layoutEligible = true
    var canFocus = true
    var batteryEligible = true
    var canReadBattery: () -> Bool = { true }
    var onLayoutReady: () -> Void = {}
    var placementGeneration = 0
    var canPlace: @MainActor () -> Bool = { true }
    var coverOffset: CGFloat? = nil
    var coverShowAll: Bool? = nil
    @State private var position = ScrollPosition(edge: .top)
    @State private var pendingFocus: PendingFocus?
    @State private var returnRevealed = false
    @State private var initialReturn: Double?
    @State private var initialLayout = true
    @State private var placedGeneration: Int?
    @Environment(\.macDisplay) private var macDisplay
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.socFrozen) private var frozen
    @FocusState private var focus: SocHomeReturn.Origin?
    @AccessibilityFocusState private var accessibilityFocus: SocHomeReturn.Origin?

    var body: some View {
        Group {
            if let coverOffset {
                pageStack
                    .fixedSize(horizontal: false, vertical: true)
                    .offset(y: -coverOffset)
                    .environment(\.socInScrollViewport, false)
            } else {
                livePage
            }
        }
        .environment(\.socReducedMotion, fixtureReducedMotion)
    }

    private var fixtureReducedMotion: Bool {
        macDisplay.held ? macDisplay.values?.reduced == true : model.socFixtureReducedMotion
    }

    private var fixtureSections: Bool {
        macDisplay.held ? macDisplay.values?.sections == true : model.socFixtureRevealSections
    }

    private var needsInitialPlacement: Bool {
        initialLayout || placedGeneration != placementGeneration
    }

    private var targetsSections: Bool {
        needsInitialPlacement && layoutEligible && router.socHomeReturn == nil && !resumesHome && fixtureSections
    }

    private var pageStack: some View {
        VStack(alignment: .leading, spacing: 18) {
            HomeScanBannerSlot(model: model)
            HomeAttentionSlot(model: model, router: router, width: width, animatesEntrance: animatesEntrance,
                              coverShowAll: coverOffset == nil ? nil : (coverShowAll ?? false))
            nowSlot
            HomeSectionsHeader(model: model)
            HomeSectionsGrid(model: model, router: router, tier: tier, animatesEntrance: animatesEntrance,
                             socFocus: $focus, socAccessibilityFocus: $accessibilityFocus, socActive: socEntriesActive,
                             socReadingsVisible: socReadingsVisible)
                .id(SocHomeReturn.Origin.sections)
                .anchorPreference(key: MacTargetBounds.self, value: .bounds) { targetsSections ? $0 : nil }
        }
        .scrollTargetLayout()
        .padding(.top, 26)
        .padding(.horizontal, 28)
        .padding(.bottom, 36)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var livePage: some View {
        let serial = router.navigationSerial
        let generation = placementGeneration
        let held = macDisplay.held
        let returning = router.socHomeReturn
        let duration = initialReturn ?? returnDuration
        let seedSections = targetsSections
        return ScrollView {
            pageStack
                .macLanding(enabled: layoutEligible && (needsInitialPlacement || returning != nil),
                            generation: generation, serial: serial, needsTarget: seedSections) { landing in
                    guard canPlace(), serial == router.navigationSerial, router.mode == .mac,
                          router.destination.page == .home, router.socHomeReturn == returning,
                          needsInitialPlacement || returning != nil else { return }
                    let desired = returning?.scrollY ?? (resumesHome ? router.homeScrollY : landing.top ?? 0)
                    let target = min(max(0, desired), landing.limit)
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = held
                    withTransaction(transaction) {
                        if abs(landing.y - target) >= 1 {
                            position.scrollTo(y: target)
                            return
                        }
                        let entry = router.consumeSocHomeReturn(serial: serial)
                        router.homeScrollY = max(0, landing.y)
                        initialLayout = false
                        placedGeneration = generation
                        if let entry {
                            if held {
                                pendingFocus = PendingFocus(entry: entry, serial: serial, generation: generation)
                            } else if canFocus {
                                accessibilityFocus = entry.origin
                                if entry.keyboard { focus = entry.origin }
                            }
                        }
                        onLayoutReady()
                        if held || duration == nil || reduceMotion || fixtureReducedMotion || frozen {
                            returnRevealed = true
                        }
                    }
                    if !returnRevealed, let duration, duration > 0 {
                        withAnimation(.easeOut(duration: duration)) { returnRevealed = true }
                    }
                }
                .background {
                    if !held && layoutEligible {
                        Color.clear.onGeometryChange(for: CGFloat?.self) { geometry in
                            let content = geometry.frame(in: .scrollView)
                            guard let viewport = geometry.bounds(of: .scrollView),
                                  content.height.isFinite, content.minY.isFinite, viewport.height.isFinite,
                                  content.height > 0, viewport.height > 0 else { return nil }
                            return -content.minY
                        } action: { y in
                            guard let y, !held, !needsInitialPlacement, canPlace(), serial == router.navigationSerial,
                                  router.socHomeReturn == nil else { return }
                            router.homeScrollY = max(0, y)
                        }
                        .id([generation, serial])
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
                .environment(\.socInScrollViewport, true)
        }
        .scrollPosition($position)
        .scrollDisabled(!canFocus)
        .opacity(!held && (duration ?? 0) > 0 && !reduceMotion && !fixtureReducedMotion
                 && !frozen && !returnRevealed ? 0.5 : 1)
        .onAppear { if !held { initialReturn = returnDuration } }
        .onChange(of: held) { _, held in
            if !held, let pendingFocus {
                if pendingFocus.serial == router.navigationSerial, pendingFocus.generation == generation,
                   canFocus, canReadBattery() {
                    accessibilityFocus = pendingFocus.entry.origin
                    if pendingFocus.entry.keyboard { focus = pendingFocus.entry.origin }
                }
                self.pendingFocus = nil
            }
        }
        .onChange(of: serial) { pendingFocus = nil }
        .onChange(of: generation) { pendingFocus = nil }
        .task(id: !held && batteryEligible ? generation : nil) {
            guard !Task.isCancelled, !held, layoutEligible, batteryEligible, canReadBattery(),
                  serial == router.navigationSerial, !router.isReportShown, router.mode == .mac,
                  router.destination.page == .home else { return }
            macDisplay.access?("battery", false)
            await model.readBatteryOnceForHome()
        }
    }

    private var nowSlot: some View {
        HomeNowCard(model: model, router: router, tier: tier, animatesEntrance: animatesEntrance,
                    socFocus: $focus, socAccessibilityFocus: $accessibilityFocus, socActive: socEntriesActive,
                    socReadingsVisible: socReadingsVisible)
            .id(SocHomeReturn.Origin.now)
    }
}

private struct PendingFocus {
    let entry: SocHomeReturn
    let serial: Int
    let generation: Int
}

extension View {
    @ViewBuilder
    func homeEntryPress(soc: Bool) -> some View {
        if soc { buttonStyle(SocPressStyle(home: true)) }
        else { buttonStyle(DS3TileButtonStyle()) }
    }

    @ViewBuilder
    func homeSocFocus(_ origin: SocHomeReturn.Origin, focus: FocusState<SocHomeReturn.Origin?>.Binding?,
                      accessibility: AccessibilityFocusState<SocHomeReturn.Origin?>.Binding?) -> some View {
        if let focus, let accessibility {
            self.focused(focus, equals: origin).accessibilityFocused(accessibility, equals: origin)
        } else {
            self
        }
    }
}
