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
    @State private var position = ScrollPosition(edge: .top)
    @State private var pendingFocus: PendingFocus?
    @State private var returnRevealed = false
    @State private var initialReturn: Double?
    @State private var initialLayout = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.socFrozen) private var frozen
    @FocusState private var focus: SocHomeReturn.Origin?
    @AccessibilityFocusState private var accessibilityFocus: SocHomeReturn.Origin?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HomeScanBannerSlot(model: model)
                HomeAttentionSlot(model: model, router: router, width: width, animatesEntrance: animatesEntrance)
                nowSlot
                HomeSectionsHeader(model: model)
                HomeSectionsGrid(model: model, router: router, tier: tier, animatesEntrance: animatesEntrance,
                                 socFocus: $focus, socAccessibilityFocus: $accessibilityFocus, socActive: socEntriesActive)
                    .id(SocHomeReturn.Origin.sections)
            }
            .scrollTargetLayout()
            .padding(.top, 26)
            .padding(.horizontal, 28)
            .padding(.bottom, 36)
            .frame(maxWidth: .infinity, alignment: .leading)
            .environment(\.socInScrollViewport, true)
        }
        .scrollPosition($position)
        .opacity((initialReturn ?? returnDuration ?? 0) > 0 && !reduceMotion && !model.socFixtureReducedMotion
                 && !frozen && !returnRevealed ? 0.5 : 1)
        .onAppear { initialReturn = returnDuration }
        .onScrollGeometryChange(for: HomeScrollGeometry?.self) { geometry in
            guard socEntriesActive, geometry.containerSize.height > 0, geometry.contentSize.height > 0 else { return nil }
            return HomeScrollGeometry(y: geometry.contentOffset.y + geometry.contentInsets.top,
                                      limit: max(0, geometry.contentSize.height + geometry.contentInsets.top
                                                 + geometry.contentInsets.bottom - geometry.containerSize.height))
        } action: { _, geometry in
            guard let geometry, socEntriesActive else { return }
            let previousY = router.homeScrollY
            router.homeScrollY = max(0, geometry.y)
            if let returning = router.consumeSocHomeReturn(serial: router.navigationSerial) {
                let target = min(max(0, returning.scrollY), geometry.limit)
                pendingFocus = PendingFocus(entry: returning, y: target)
                if abs(geometry.y - target) >= 1 { position.scrollTo(y: target) }
            } else if initialLayout, resumesHome {
                let target = min(max(0, previousY), geometry.limit)
                if abs(geometry.y - target) >= 1 { position.scrollTo(y: target) }
            }
            initialLayout = false
            if let pendingFocus, abs(geometry.y - pendingFocus.y) < 1 {
                accessibilityFocus = pendingFocus.entry.origin
                if pendingFocus.entry.keyboard { focus = pendingFocus.entry.origin }
                self.pendingFocus = nil
            }
            if !returnRevealed, pendingFocus == nil {
                if let duration = initialReturn ?? returnDuration, duration > 0,
                   !reduceMotion, !model.socFixtureReducedMotion, !frozen {
                    withAnimation(.easeOut(duration: duration)) { returnRevealed = true }
                } else {
                    returnRevealed = true
                }
            }
        }
        .task {
            if socEntriesActive && model.socFixtureRevealSections {
                position.scrollTo(id: SocHomeReturn.Origin.sections, anchor: .top)
            }
            await model.readBatteryOnceForHome()
        }
        .environment(\.socReducedMotion, model.socFixtureReducedMotion)
    }

    private var nowSlot: some View {
        HomeNowCard(model: model, router: router, tier: tier, animatesEntrance: animatesEntrance,
                    socFocus: $focus, socAccessibilityFocus: $accessibilityFocus, socActive: socEntriesActive)
            .id(SocHomeReturn.Origin.now)
    }
}

private struct PendingFocus {
    let entry: SocHomeReturn
    let y: CGFloat
}

private struct HomeScrollGeometry: Equatable {
    let y: CGFloat
    let limit: CGFloat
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
