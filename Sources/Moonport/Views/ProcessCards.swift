// Views/ProcessCards.swift
// Processes card (LIVE), DS3 §8 Proc block (REDESIGN-CPU): a compact clickable process list, switchable
// between CPU and memory ranking via a sliding segmented control, with a single-expansion accordion
// (only rows with a known PID are expandable). Expanding a row fetches on-demand detail (PID, owner,
// path) via the model and offers Quit (SIGTERM) / Force quit… (SIGKILL after an inline confirm;
// another user's process asks for administrator authentication). No energy metric anywhere — CPU/mem only.

import SwiftUI
import AppKit
import Observation

// `Metric` (cpu | mem) lives in Engine/CPUPageModel.swift.

// MARK: - Shared list card

enum SocProcessExpansionTarget: Hashable {
    case card, register, footer

    static func reveal(card: CGRect, register: CGRect, viewportHeight: CGFloat) -> Self? {
        guard viewportHeight > 0, card.height > 0, register.height > 0 else { return nil }
        let target: Self = card.height <= viewportHeight ? .card : register.height <= viewportHeight ? .register : .footer
        let bounds = target == .card ? card : register
        if bounds.minY >= 0, bounds.maxY <= viewportHeight { return nil }
        if target == .footer, abs(register.maxY - viewportHeight) < 1 { return nil }
        return target
    }

    func scrollDelta(card: CGRect, register: CGRect, viewportHeight: CGFloat) -> CGFloat {
        let bounds = self == .card ? card : register
        if self == .footer { return bounds.maxY - viewportHeight }
        return bounds.minY < 0 ? bounds.minY : bounds.maxY - viewportHeight
    }
}

private struct SocProcessViewport: Equatable {
    let frame: CGRect
    let height: CGFloat
    let request: Int

    init?(_ geometry: GeometryProxy, request: Int) {
        guard let viewport = geometry.bounds(of: .scrollView), viewport.height > 0 else { return nil }
        frame = geometry.frame(in: .scrollView)
        height = viewport.height
        self.request = request
    }
}

/// Visual fixture only (Tests/MoonportTests/ContentSnapshotTests.swift):
/// one row shown expanded with a fixed detail.
struct ProcessRowFixture {
    enum Phase { case open, confirm, quitting }
    let pid: Int32
    let detail: ProcDetail
    let phase: Phase
}

/// The SoC ranking mounts only the inspected detail.
@MainActor
struct SocProcessCard: View {
    private enum Focus: Hashable { case row(Int, SocRankState.RowID), quit, force, finalForce, cancel, more, sort }

    private struct Sample: Equatable {
        let cpu, memory: [ProcEntry]
        let count: Int
        let sampled: Bool
    }

    private struct Retirement: Equatable {
        let request: SocRankState.Request
        let name: String
    }

    private struct SortChange {
        let previous: [SocRankState.RowID]
        let direction: CGFloat
    }

    private struct Hover: Equatable {
        let slot: Int
        let row: SocRankState.RowID
        let location: CGPoint
    }

    private struct InspectionRequest {
        let row: SocRankState.RowID
        let id: SocProcessID
        let generation: UInt64
    }

    private struct PendingFocus {
        let target: Focus
        let origin: Focus?
        let sortOrigin: Bool
        let inputLoss: Int?
    }

    let model: AppModel
    var transport: SocActionTransport? = nil
    var interactions: SocPageInteractions? = nil
    var restoration: SocRouteRestoration? = nil
    var seedFixtureInspection = true
    var router: NavigationRouter? = nil
    var rowFixture: ProcessRowFixture? = nil
    var initialMetric: Metric = .cpu
    var inputEligible = true
    var canUseInput: () -> Bool = { true }
    var onConfirmShown: (Bool) -> Void = { _ in }
    var reveal: (SocRankState.RowID) -> Void = { _ in }
    var revealExpansion: (SocProcessExpansionTarget, CGFloat) -> Void = { _, _ in }
    var cancelExpansionReveal: () -> Void = {}
    var onDisclosureFocus: (() -> Void)? = nil
    var cover: SocProcessCover? = nil
    var rendersCover: Bool = false

    @State private var rank = SocRankState()
    @State private var work: Task<Void, Never>?
    @State private var deferred: Sample?
    @State private var fold = SocFoldState()
    @State private var pendingInspection: SocRankState.Event?
    @State private var deferredInspection: InspectionRequest?
    @State private var pendingFocus: PendingFocus?
    @State private var queuedFocus: PendingFocus?
    @State private var focusTask: Task<Void, Never>?
    @State private var sampled = false
    @State private var retirement: Retirement?
    @State private var closingSurface: SocRankState.RowID?
    @State private var hoverAtClose: Hover?
    @State private var pointerAtClose: CGPoint?
    @State private var openingFocusOrigin: Focus?
    @State private var sortSerial = 0
    @State private var sortChange: SortChange?
    @State private var outcome: (name: String, value: SocActionOutcome)?
    @State private var hovering: Hover?
    @State private var lastHover: Int?
    @State private var hoverQuiet = true
    @State private var pressed: [Int: SocRankState.RowID] = [:]
    @State private var livePanel: SocRankPanel = .regular
    @State private var initialized = false
    @State private var showingSeedResult = true
    @State private var seedOutcome: (name: String, value: SocActionOutcome)?
    @State private var requestedReveal: SocRankState.RowID?
    @State private var expansionRequest: Int?
    @State private var expansionRouteSerial: Int?
    @State private var expansionSerial = 0
    @State private var keyboardExpansion = false
    @State private var cardViewport: SocProcessViewport?
    @State private var registerViewport: SocProcessViewport?
    @State private var onscreen = true
    @State private var sortOnscreen = false
    @FocusState private var focus: Focus?
    @AccessibilityFocusState private var accessibilityFocus: Focus?
    @State private var sortFocused = false
    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.ds3ContrastOverride) private var contrastOverride
    @Environment(\.socEffectiveReduceMotion) private var reduceMotion
    @Environment(\.socReducedMotion) private var fixtureMotion
    @Environment(\.socFrozen) private var frozen
    @Environment(\.socInScrollViewport) private var scrollViewport
    @Environment(\.macDisplay) private var macDisplay
    private var contrast: ColorSchemeContrast { contrastOverride ?? systemContrast }
    private var panel: SocRankPanel { cover?.panel ?? livePanel }
    private var moves: Bool { inputEligible && onscreen && !reduceMotion && !fixtureMotion && !frozen }
    private var expansionReady: Int? {
        guard let request = expansionRequest, inputEligible, onscreen, rank.showsAll,
              cardViewport?.request == request, registerViewport?.request == request else { return nil }
        return request
    }
    private var sortUsable: Bool { inputEligible && (!scrollViewport || sortOnscreen) && retirement == nil }
    private var sample: Sample {
        Sample(cpu: model.topCPU, memory: model.topMem, count: model.processCount ?? 0, sampled: model.processesSampled)
    }

    static func initialCover(_ model: AppModel) -> SocProcessCover {
        var rank = SocRankState()
        _ = rank.reduce(.update(cpu: model.topCPU, memory: model.topMem, sampledCount: model.processCount ?? 0))
        if model.socInitialMemorySort { _ = rank.reduce(.sort(.mem)) }
        if model.socInitialAllProcesses { _ = rank.reduce(.more) }
        return SocProcessCover(rank: rank, sampled: model.processesSampled, panel: .regular,
                               outcome: nil, showingSeedResult: false, loading: false)
    }

    var body: some View {
        if macDisplay.held {
            let _ = macDisplay.access?("processes", true)
            card(cover?.rank ?? SocRankState(), isSampled: cover?.sampled == true,
                 displayOutcome: cover?.outcome, live: false)
        } else if rendersCover {
            let observed = cover == nil ? sample : nil
            let current = cover?.rank ?? observed.map(seeded) ?? rank
            let seed = (cover?.showingSeedResult ?? showingSeedResult)
                ? model.socInitialProcessResult.map { (name: $0.0, value: $0.1) } : nil
            let result = cover?.outcome ?? seed
            if macDisplay.values != nil {
                let _ = recordCover(current, sampled: cover?.sampled ?? observed?.sampled == true,
                                    panel: cover?.panel ?? .regular, outcome: result, loading: cover?.loading == true)
            }
            card(current, isSampled: cover?.sampled ?? observed?.sampled == true, displayOutcome: result, live: false)
        } else {
            liveCard
        }
    }

    private func card(_ current: SocRankState, isSampled: Bool,
                      displayOutcome: (name: String, value: SocActionOutcome)?, live: Bool) -> some View {
        let measuresExpansion = live ? expansionRequest : nil
        return SocCard(title: L.processesTitle, caption: caption(current), spacing: 12, trailing: {
            if live {
                sortControl(current, live: true)
                    .onScrollVisibilityChange(threshold: 0.001) { sortOnscreen = $0 }
            } else {
                sortControl(current, live: false)
            }
        }) {
            if current.rows.isEmpty {
                if isSampled {
                    Text(L.socProcessEmpty).foregroundStyle(DS3.muted).frame(maxWidth: .infinity, minHeight: 170)
                } else {
                    SocWait().frame(height: 170)
                }
            } else if live {
                ranks(current)
                    .onGeometryChange(for: SocProcessViewport?.self) { geometry in
                        measuresExpansion.flatMap { SocProcessViewport(geometry, request: $0) }
                    } action: { registerViewport = $0 }
            } else {
                ranks(current)
            }
            if let displayOutcome {
                Text(result(displayOutcome.name, displayOutcome.value))
                    .font(.system(size: 12.5)).foregroundStyle(DS3.inkSoft)
                    .accessibilityIdentifier("soc-process-result")
            }
        }
    }

    private func sortControl(_ current: SocRankState, live: Bool) -> some View {
        DSSlidingSegmented(options: [.cpu, .mem], selection: Binding(get: { current.metric }, set: {
            guard live else { return }
            apply(.sort($0), restoresFocus: NSApp.currentEvent?.type == .keyDown)
        }), size: .section, groupLabel: L.socProcessSort,
                           identifier: { $0 == .cpu ? "soc-sort-cpu" : "soc-sort-memory" },
                           kinetic: true, socActive: live && sortUsable, socFocus: live ? $sortFocused : nil,
                           socCanUseInput: live ? { sortUsable && canUseInput() } : nil) {
            $0 == .cpu ? L.socCPU : L.processSegMem
        }
        .frame(minHeight: 34)
    }

    private func ranks(_ current: SocRankState) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            register(current)
            footer(current).id(SocProcessExpansionTarget.footer)
        }
        .id(SocProcessExpansionTarget.register)
    }

    private var liveCard: some View {
        let observed: Sample? = if onscreen || !initialized || rank.request != nil {
            liveSample
        } else { nil }
        let current = initialized ? rank : observed.map(seeded) ?? rank
        let initialResult = showingSeedResult ? model.socInitialProcessResult.map { (name: $0.0, value: $0.1) } : nil
        let measuresExpansion = expansionRequest
        return card(current, isSampled: observed?.sampled ?? sampled,
                    displayOutcome: outcome ?? initialResult, live: true)
        .onGeometryChange(for: SocProcessViewport?.self) {
            let geometry = $0
            return measuresExpansion.flatMap { SocProcessViewport(geometry, request: $0) }
        } action: { cardViewport = $0 }
        .task(id: expansionReady) {
            guard !Task.isCancelled, let request = expansionReady, request == expansionRequest,
                  canUseInput(), interactions?.userScrolling != true,
                  router?.navigationSerial == expansionRouteSerial,
                  let cardViewport, let registerViewport else { return }
            let target = SocProcessExpansionTarget.reveal(card: cardViewport.frame, register: registerViewport.frame,
                                                          viewportHeight: cardViewport.height)
            expansionRequest = nil
            if let target {
                revealExpansion(target, target.scrollDelta(card: cardViewport.frame, register: registerViewport.frame,
                                                          viewportHeight: cardViewport.height))
            }
        }
        .onAppear {
            seedOutcome = initialResult
            if !initialized {
                rank = current
                sampled = observed?.sampled == true
                initialized = true
                onConfirmShown(current.confirmsForce)
                if !current.confirmsForce, inputEligible, seedFixtureInspection, model.socInitialProcessFocus,
                   let first = current.visibleRows.first {
                    focus = .row(0, first.id)
                }
                if let restored = restoration?.processResult { outcome = (restored.name, restored.outcome) }
                if !seedFixtureInspection, let restoration, let instance = restoration.inspectedProcess {
                    apply(.restore(instance, held: restoration.processOrder), restoresFocus: false, animates: false)
                }
            }
            macDisplay.values?.processes = heldProcesses()
            restoration?.processCover = { [rank = $rank, sampled = $sampled, panel = $livePanel, outcome = $outcome,
                                           seed = $showingSeedResult, seedOutcome = $seedOutcome, work = $work] in
                SocProcessCover(rank: rank.wrappedValue, sampled: sampled.wrappedValue, panel: panel.wrappedValue,
                                outcome: outcome.wrappedValue ?? (seed.wrappedValue ? seedOutcome.wrappedValue : nil),
                                showingSeedResult: false, loading: work.wrappedValue != nil)
            }
            installInteractions()
        }
        .onChange(of: observed) { _, next in
            guard let next else { return }
            if retirement != nil {
                deferred = next
            } else {
                sampled = next.sampled
                apply(.update(cpu: next.cpu, memory: next.memory, sampledCount: next.count))
            }
        }
        .onChange(of: onscreen ? interactions?.scrolling : nil) { _, scrolling in
            if scrolling == true { hoverQuiet = false }
        }
        .onChange(of: onscreen ? interactions?.userScrolling : nil) { _, scrolling in
            if scrolling == true { cancelExpansion() }
        }
        .onChange(of: inputEligible) { _, active in
            installInteractions()
            if active { startInspectionIfEligible() }
            else { loseInput() }
        }
        .onChange(of: interactions?.inputLoss) {
            loseInput()
            startInspectionIfEligible()
        }
        .task(id: onscreen ? interactions?.scrolling : nil) {
            guard onscreen, interactions?.scrolling == false, !hoverQuiet else { return }
            try? await Task.sleep(for: .seconds(0.12))
            if !Task.isCancelled, onscreen { hoverQuiet = true }
        }
        .onScrollVisibilityChange(threshold: 0.001) { visible in
            onscreen = visible
            if !visible {
                hovering = nil
                lastHover = nil
                hoverQuiet = true
                pressed.removeAll()
                discardFocus()
                requestedReveal = nil
                cancelExpansion()
            } else {
                startInspectionIfEligible()
            }
        }
        .onChange(of: moves) { _, moving in
            if !moving, let retirement { finishRetirement(retirement) }
            if !moving, !fold.isSettled { settle(fold.generation) }
        }
        .onChange(of: focus) { previous, next in
            if keyboardExpansion, previous == .more, next != .more {
                if pendingFocus?.target == .more { discardFocus() }
                cancelExpansion()
            }
            if let pendingFocus, next != pendingFocus.origin { discardFocus() }
            if let queuedFocus, next != queuedFocus.origin, next != queuedFocus.target { discardFocus() }
            confirmationFocusChanged(from: previous, to: next)
        }
        .onChange(of: accessibilityFocus) { previous, next in
            confirmationFocusChanged(from: previous, to: next)
        }
        .onChange(of: sortFocused) { previous, next in
            if previous && !next { discardFocus() }
        }
        .onDisappear {
            macDisplay.values?.processes = heldProcesses()
            restoration?.processCover = nil
            if case .verified(let id)? = rank.inspectedID, !rank.confirmsForce, rank.request == nil {
                restoration?.inspectedProcess = id
                restoration?.processOrder = rank.frozenIdentities.compactMap {
                    if case .verified(let id) = $0 { return id }
                    return nil
                }
            } else {
                restoration?.inspectedProcess = nil
                restoration?.processOrder = []
            }
            restoration?.metric = rank.metric
            restoration?.showsAllProcesses = rank.showsAll
            work?.cancel()
            work = nil
            fold.cancel()
            retirement = nil
            closingSurface = nil
            deferred = nil
            discardFocus()
            pendingInspection = nil
            deferredInspection = nil
            requestedReveal = nil
            cancelExpansion()
            _ = rank.reduce(.hidden)
            interactions?.processEscape = nil
            interactions?.processDisclosure = nil
            interactions?.processCancelExpansion = nil
            interactions?.processDispatch = nil
            onConfirmShown(false)
        }
    }

    private var liveSample: Sample {
        macDisplay.access?("processes", false)
        return sample
    }

    private func heldProcesses() -> SocProcessCover {
        SocProcessCover(rank: rank, sampled: sampled, panel: livePanel,
                        outcome: outcome ?? (showingSeedResult ? seedOutcome : nil),
                        showingSeedResult: false, loading: work != nil)
    }

    private func recordCover(_ rank: SocRankState, sampled: Bool, panel: SocRankPanel,
                             outcome: (name: String, value: SocActionOutcome)?, loading: Bool) {
        macDisplay.values?.processes = SocProcessCover(rank: rank, sampled: sampled, panel: panel, outcome: outcome,
                                                      showingSeedResult: false, loading: loading)
    }

    private func installInteractions() {
        interactions?.processCancelExpansion = cancelExpansion
        guard inputEligible else {
            interactions?.processEscape = nil
            interactions?.processDisclosure = nil
            return
        }
        interactions?.processEscape = {
            guard canUseInput() else { return false }
            if rank.inspectedID != nil { apply(.escape); return true }
            guard rank.showsAll, rank.hasMore, focus == .more || sortFocused else { return false }
            toggleDisclosure(keyboard: true)
            return true
        }
        interactions?.processDisclosure = toggleDisclosure
    }

    private func loseInput() {
        rank.request?.dispatch.cancel()
        if deferredInspection != nil {
            work?.cancel()
            work = nil
        }
        cancelExpansion()
        requestedReveal = nil
        discardFocus()
        pressed.removeAll()
        hovering = nil
        sortFocused = false
        focus = nil
        accessibilityFocus = nil
        apply(.inputLost, restoresFocus: false, animates: false)
    }

    private func confirmationFocusChanged(from previous: Focus?, to next: Focus?) {
        guard rank.confirmsForce, next != .cancel, next != .finalForce else { return }
        if previous == .force, next == openingFocusOrigin, openingFocusOrigin != nil { return }
        if previous == .cancel || previous == .finalForce
            || (previous != nil && previous == openingFocusOrigin)
            || (next != nil && next != .force) {
            apply(.blur, restoresFocus: false)
        }
    }

    private func seeded(_ sample: Sample) -> SocRankState {
        var next = SocRankState()
        _ = next.reduce(.update(cpu: sample.cpu, memory: sample.memory, sampledCount: sample.count))
        if (restoration?.metric ?? (model.socInitialMemorySort ? .mem : initialMetric)) == .mem { _ = next.reduce(.sort(.mem)) }
        if restoration?.showsAllProcesses ?? model.socInitialAllProcesses { _ = next.reduce(.more) }
        if seedFixtureInspection, let pid = rowFixture?.pid ?? model.socInitialProcessPID,
           let row = next.visibleRows.first(where: { $0.entry.pid == pid }) {
            for effect in next.reduce(.open(row.id)) {
                guard case .inspect(let id, let instance, let generation) = effect,
                      let transport, transport.mode == .fixture else { continue }
                _ = next.reduce(.inspected(id, generation, transport.inspect(instance)))
            }
            if model.socInitialConfirmation { _ = next.reduce(.action(.force)) }
        }
        return next
    }

    private func caption(_ state: SocRankState) -> String? {
        let shown = state.visibleRows.count
        guard shown > 0 else { return nil }
        return state.processCount.map { L.socProcessTop(shown, $0) } ?? L.socProcessShown(shown)
    }

    private func register(_ state: SocRankState) -> some View {
        let register = VStack(spacing: 3) {
            SocRankColumns(panel: panel) {
                Text(L.socProcessName).padding(.leading, SocRankColumns.identityInset)
                if !panel.usesStack {
                    Text(panel == .short ? L.socProcessShortMeter : relativeMetric(state.metric))
                        .socHelp(L.socProcessMeterHelp, active: !macDisplay.held)
                }
                Text(L.socCPU).frame(maxWidth: .infinity, alignment: .trailing)
                Text(L.processSegMem).frame(maxWidth: .infinity, alignment: .trailing)
            }
            .font(.system(size: 12.5)).foregroundStyle(DS3.muted).lineLimit(1)
            .frame(minHeight: 25)
            .padding(.horizontal, 8)
            .accessibilityHidden(true)

            ForEach(Array(state.visibleRows.enumerated()), id: \.offset) { slot, row in
                rankSlot(slot, row: row, state: state)
            }
        }
        .padding(.top, 8).padding([.horizontal, .bottom], 10)
        .frame(maxWidth: .infinity)
        // Keep departing ranks above the footer. The register padding gives
        // the inspection shadow (radius 4, offset 2) room inside the clip.
        .geometryGroup()
        .clipped()
        return Group {
            if macDisplay.held || rendersCover {
                register.background(DS3.row, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            } else {
                liveRegister(register, state: state)
            }
        }
    }

    private func liveRegister<Content: View>(_ register: Content, state: SocRankState) -> some View {
        register.backgroundPreferenceValue(SocRankBounds.self) { anchors in
            if onscreen, let slot = hovering?.slot ?? (seedFixtureInspection && model.socInitialProcessHover ? 0 : lastHover),
               let anchor = anchors[slot] {
                GeometryReader { geometry in
                    let pointerHover = hoverQuiet && interactions?.scrolling != true
                        && (hovering != nil || (seedFixtureInspection && model.socInitialProcessHover))
                    let frame = geometry[anchor]
                    let rowVisible = geometry.bounds(of: .scrollView).map { viewport in
                        let origin = geometry.frame(in: .scrollView).origin
                        return viewport.intersects(frame.offsetBy(dx: origin.x, dy: origin.y))
                    } ?? true
                    let handoff = closingSurface.map { closing in
                        guard let hovering, hovering.slot == slot, state.visibleRows.indices.contains(slot),
                              state.visibleRows[slot].id == hovering.row else { return false }
                        return hovering.row == closing || (hovering != hoverAtClose && hovering.location != pointerAtClose)
                    } ?? false
                    let visible = state.inspectedID == nil && (fold.isSettled || handoff) && pointerHover && rowVisible
                    RoundedRectangle(cornerRadius: 16, style: .continuous).fill(DS3.lens)
                        .shadow(color: .black.opacity(0.067), radius: 2, y: 1)
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.minX, y: frame.minY)
                        .animation(moves ? .timingCurve(0.2, 0.7, 0.2, 1, duration: 0.38) : nil, value: slot)
                        .opacity(visible ? 1 : 0)
                        .animation(moves ? SocMotion.hover : nil, value: pointerHover)
                }
                .accessibilityHidden(true).allowsHitTesting(false)
            }
        }
        .background(DS3.row, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .onGeometryChange(for: SocRankPanel.self) { SocRankPanel(width: $0.size.width) } action: {
            if !rendersCover { livePanel = $0 }
        }
    }

    private func rankSlot(_ slot: Int, row: SocRankState.Row, state: SocRankState) -> some View {
        let open = row.id == state.inspectedID
        let departing = row.id == retirement?.request.row
        let cpu = SocProcessMetrics.value(row.entry, metric: .cpu).map { "\(fmtFixed($0, decimals: 1))%" } ?? "—"
        let memory = SocProcessMetrics.memoryParts(row.entry.memBytes).map {
            "\(fmtFixed($0.value, decimals: $0.decimals)) \($0.unit == .gigabytes ? L.socProcessGB : L.socProcessMB)"
        } ?? "—"
        let meter = SocRail(fraction: SocProcessMetrics.fraction(row.entry, metric: state.metric, scale: state.scale),
                            color: contrast == .increased ? SocPalette.rankingContrast : SocPalette.ranking,
                            height: panel.usesStack ? 5 : 9)
        let contour = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let label =
        VStack(spacing: 3) {
            SocRankColumns(panel: panel) {
                HStack(spacing: SocRankColumns.identityGap) {
                    SocRankChevron(open: open, moves: moves)
                    Text(String(format: "%02d", slot + 1)).font(.system(size: 12, weight: .medium))
                        .monospacedDigit().frame(width: SocRankColumns.rankWidth)
                    Text(row.entry.name).font(.system(size: 14, weight: .semibold)).tracking(-0.08)
                        .lineLimit(1).truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .modifier(rankSwap(slot, row))
                if !panel.usesStack { meter }
                metric(cpu, selected: state.metric == .cpu).modifier(rankSwap(slot, row))
                metric(memory, selected: state.metric == .mem).modifier(rankSwap(slot, row))
            }
            if panel.usesStack { meter }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .frame(minHeight: 38)
        .contentShape(Rectangle())
        return VStack(alignment: .leading, spacing: 0) {
            if macDisplay.held {
                label
            } else {
                Button {
                guard inputEligible, canUseInput(), retirement == nil else { return }
                cancelExpansion()
                if NSApp.currentEvent?.type == .leftMouseUp {
                    guard rank.visibleRows.indices.contains(slot), pressed[slot] == row.id,
                          rank.visibleRows[slot].id == row.id else { return }
                }
                let keyboard = NSApp.currentEvent?.type == .keyDown
                if !keyboard { focus = nil }
                requestedReveal = open ? nil : row.id
                apply(.open(row.id), restoresFocus: keyboard)
            } label: {
                label
            }
            .buttonStyle(SocRankDisclosureStyle())
            .focused($focus, equals: .row(slot, row.id))
            .accessibilityFocused($accessibilityFocus, equals: .row(slot, row.id))
            .anchorPreference(key: SocRankBounds.self, value: .bounds) { onscreen ? [slot: $0] : [:] }
            .accessibilityLabel(L.socProcessRow(slot + 1, row.entry.name, cpu, memory))
            .accessibilityValue(open ? L.socCollapse : "")
            .accessibilityHint("\(L.socProcessFoot) \(relativeMetric(state.metric)). \(L.socProcessMeterHelp)")
            .accessibilityIdentifier("soc-process-rank-\(slot + 1)")
            .help(row.entry.name)
            .onHover { entered in
                guard inputEligible, onscreen else { return }
                if entered {
                    hovering = Hover(slot: slot, row: row.id, location: NSEvent.mouseLocation)
                    lastHover = slot
                } else if hovering?.slot == slot, hovering?.row == row.id { hovering = nil }
            }
            .simultaneousGesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in if pressed[slot] == nil { pressed[slot] = row.id } }
                .onEnded { _ in
                    // The Button handles release in the same event before the
                    // captured identity is discarded.
                    let released = pressed[slot]
                    Task { @MainActor in
                        if pressed[slot] == released { pressed[slot] = nil }
                    }
                })

            }
            if open && macDisplay.held {
                details(row, state: state)
            } else if open {
                details(row, state: state)
                    .opacity(departing ? 0 : 1)
                    .transition(moves ? .socFold(entrance: 0.17, delay: 0.038, exit: 0.12, lift: -5) : .identity)
                    .disabled(departing)
                    .allowsHitTesting(fold.isSettled)
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { _ in
                        if !moves { revealIfReady() }
                    }
            }
        }
        // Keep closing detail inside the row's animated bottom edge. Attach
        // the inspection surface and row focus stroke outside this clip.
        .geometryGroup()
        .clipShape(BleedRect(top: 8, leading: 8, trailing: 8))
        .opacity(departing ? 0 : 1)
        .allowsHitTesting(!departing)
        .accessibilityHidden(departing)
        // Lay out the expanded rows at their intrinsic height immediately so the reveal
        // can use the final card bounds while the rows enter. Keep the clipped removal.
        .transition(moves && slot >= 4 ? .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.17)),
                     removal: .socFold(entrance: 0.17, delay: 0, exit: 0.12)) : .identity)
        .background(alignment: .bottom) { Color.clear.frame(height: 1).id(row.id) }
        .background {
            if open || closingSurface == row.id {
                if rendersCover {
                    contour.fill(DS3.row)
                        .allowsHitTesting(false).accessibilityHidden(true)
                } else {
                    SocInspectionSurface()
                        .opacity(open ? 1 : 0)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            } else if !macDisplay.held && (pressed[slot] == row.id
                                           || (seedFixtureInspection && slot == 0 && model.socInitialProcessPress)) {
                contour.fill(DS3.accent.opacity(0.14))
            }
        }
        .overlay {
            if !macDisplay.held && (focus == .row(slot, row.id)
                                    || (seedFixtureInspection && !initialized && slot == 0 && model.socInitialProcessFocus)) {
                contour.strokeBorder(DS3.accentInk, lineWidth: 2).allowsHitTesting(false)
            }
        }
    }

    private func rankSwap(_ slot: Int, _ row: SocRankState.Row) -> SocRankSwap {
        guard !macDisplay.held else { return SocRankSwap(trigger: 0, delay: 0, offset: 0, moves: false) }
        let previous = sortChange.flatMap { $0.previous.indices.contains(slot) ? $0.previous[slot] : nil }
        return SocRankSwap(trigger: sortSerial, delay: min(0.056, 0.014 * Double(slot)),
                           offset: previous == row.id ? 0 : 7 * (sortChange?.direction ?? 0), moves: moves)
    }

    private func metric(_ text: String, selected: Bool) -> some View {
        Text(text).font(.system(size: selected ? 16 : 13, weight: selected ? .bold : .medium))
            .tracking(selected ? -0.18 : 0).monospacedDigit().lineLimit(1)
            .foregroundStyle(selected && text != "—" ? DS3.ink : DS3.muted)
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func footer(_ state: SocRankState) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { footerCopy; Spacer(minLength: 0); disclosure(state) }
            VStack(alignment: .leading, spacing: 6) { footerCopy; disclosure(state) }
        }
    }

    private var footerCopy: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L.socProcessCPUHelp)
            if panel.usesStack { Text(L.socProcessMeterHelp) }
        }
        .font(.system(size: 12.5)).foregroundStyle(DS3.muted)
        .socHelp(L.socProcessFoot, active: !macDisplay.held)
    }

    private func relativeMetric(_ metric: Metric) -> String {
        metric == .cpu ? L.socProcessRelativeCPU : L.socProcessRelativeMemory
    }

    @ViewBuilder private func disclosure(_ state: SocRankState) -> some View {
        if state.hasMore {
            let name = state.showsAll ? L.socCollapse : L.socProcessMore(state.rows.count - 4)
            let label = HStack(spacing: 6) {
                    Text(name)
                    Image(systemName: "chevron.down").font(.system(size: 12))
                        .rotationEffect(.degrees(state.showsAll ? 180 : 0))
                        .animation(moves ? .timingCurve(0.25, 1.15, 0.4, 1, duration: 0.40) : nil, value: state.showsAll)
                }
            if macDisplay.held {
                label.font(.system(size: 12.5, weight: .semibold))
                    .padding(.horizontal, 12).frame(height: 29)
                    .overlay { Capsule().strokeBorder(DS3.lineStrong, lineWidth: 1) }
            } else {
                Button { toggleDisclosure(keyboard: NSApp.currentEvent?.type == .keyDown) } label: { label }
                    .buttonStyle(DS3ButtonStyle(kind: .outline, height: 29, hPad: 12, fontSize: 12.5))
                    .focused($focus, equals: .more)
                    .accessibilityFocused($accessibilityFocus, equals: .more)
                    .accessibilityLabel(name)
                    .accessibilityIdentifier("soc-process-more")
            }
        }
    }

    private func toggleDisclosure(keyboard: Bool) {
        guard inputEligible, canUseInput(), rank.hasMore, retirement == nil else { return }
        cancelExpansion()
        keyboardExpansion = keyboard
        if !rank.showsAll, onscreen, interactions?.userScrolling != true {
            expansionSerial &+= 1
            expansionRouteSerial = router?.navigationSerial
            expansionRequest = expansionSerial
        }
        apply(.more, restoresFocus: keyboard)
    }

    private func cancelExpansion() {
        expansionRequest = nil
        cancelExpansionReveal()
    }

    @ViewBuilder private func details(_ row: SocRankState.Row, state: SocRankState) -> some View {
        let inspection = state.inspection
        let fixture = rowFixture?.pid == row.entry.pid ? rowFixture : nil
        let coverDetail = row.id == state.inspectedID ? cover?.detail : nil
        let detail = rendersCover ? coverDetail : (inspection?.detail ?? fixture?.detail)
        let path = detail?.path ?? "—"
        let showsConfirmation = !rendersCover && (state.confirmsForce || fixture?.phase == .confirm)
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(L.processDetailPath).font(.system(size: 12.5)).foregroundStyle(DS3.muted)
                    let value = Text(pathLabel(path)).font(.system(size: 13))
                        .lineSpacing(3).fixedSize(horizontal: false, vertical: true).accessibilityLabel(path)
                    if macDisplay.held { value } else { value.textSelection(.enabled) }
                }
                .frame(minHeight: 19, alignment: .leading)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: panel == .regular ? 18 : 13) {
                        metadata(row, owner: detail?.owner)
                        if !showsConfirmation {
                            Spacer(minLength: 4)
                            actions(row, state: state)
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        metadata(row, owner: detail?.owner)
                        if !showsConfirmation { actions(row, state: state) }
                    }
                }
                .frame(minHeight: panel.usesStack ? 22 : 30)
            }
            .padding(.leading, panel.detailIndent)

            if showsConfirmation {
                confirm(row).transition(moves ? .socFold(entrance: 0.20, delay: 0, exit: 0.12, lift: -4) : .identity)
            }
        }
        .padding(.top, panel.usesStack ? 4 : 3)
        .padding(.horizontal, panel.detailSidePadding)
        .padding(.bottom, panel == .regular ? 12 : 10)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("soc-process-detail")
    }

    private func pathLabel(_ path: String) -> AttributedString {
        guard let last = path.lastIndex(of: "/") else { return AttributedString(path) }
        let parent = path[...last].replacingOccurrences(of: "/", with: "/\u{200b}")
        var value = AttributedString(parent)
        var executable = AttributedString(path[path.index(after: last)...])
        executable.font = .system(size: 13, weight: .semibold)
        value.append(executable)
        return value
    }

    @ViewBuilder private func metadata(_ row: SocRankState.Row, owner: String?) -> some View {
        Text("PID \(row.entry.pid.map(String.init) ?? "—")").monospacedDigit()
            .font(.system(size: 13, weight: .semibold))
        Text("\(L.processOwner) \(owner ?? "—")")
            .font(.system(size: 13, weight: .semibold))
    }

    @ViewBuilder private func actions(_ row: SocRankState.Row, state: SocRankState) -> some View {
        if rendersCover {
            if cover?.quitting == true {
                Text(L.processQuitting).font(.system(size: 12.5)).foregroundStyle(DS3.muted)
            } else if let cover, cover.canQuit || cover.canForce {
                HStack(spacing: 7) {
                    if cover.canQuit {
                        if macDisplay.held { actionLabel(L.processQuit) }
                        else { action(L.processQuit, label: L.socProcessQuitLabel(row.entry.name), target: .quit) {} }
                    }
                    if cover.canForce {
                        if macDisplay.held { actionLabel(L.socProcessForce, forceRequest: true) }
                        else {
                            action(L.socProcessForce, label: L.socProcessForceLabel(row.entry.name), target: .force,
                                   forceRequest: true) {}
                        }
                    }
                }
                .allowsHitTesting(false)
            } else {
                Text(cover?.loading == true ? L.processLoadingDetails : L.socProcessReadOnly)
                    .font(.system(size: 12.5)).foregroundStyle(DS3.muted)
            }
        } else if state.request != nil || (rowFixture?.pid == row.entry.pid && rowFixture?.phase == .quitting) {
            Text(L.processQuitting).font(.system(size: 12.5)).foregroundStyle(DS3.muted)
        } else if let inspection = state.inspection, inspection.canQuit || inspection.canForce {
            HStack(spacing: 7) {
                if inspection.canQuit {
                    action(L.processQuit, label: L.socProcessQuitLabel(row.entry.name), target: .quit) {
                        apply(.action(.quit))
                    }
                }
                if inspection.canForce {
                    action(L.socProcessForce, label: L.socProcessForceLabel(row.entry.name), target: .force,
                           forceRequest: true) {
                        requestedReveal = row.id
                        apply(.action(.force))
                    }
                }
            }
        } else {
            Text(work == nil ? L.socProcessReadOnly : L.processLoadingDetails)
                .font(.system(size: 12.5)).foregroundStyle(DS3.muted)
        }
    }

    private func confirm(_ row: SocRankState.Row) -> some View {
        let question = L.socProcessConfirm(row.entry.name)
        let buttons = HStack(spacing: 7) {
            action(L.commonCancel, label: L.commonCancel, target: .cancel, question: question) { apply(.cancel) }
            action(L.socProcessForceFinal, label: L.socProcessForceFinal, target: .finalForce,
                   question: question, final: true) { apply(.confirm) }
        }
        let message = Text(question).font(.system(size: 13, weight: .medium)).offset(y: -1)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) { message.frame(minWidth: 195, alignment: .leading); Spacer(minLength: 0); buttons }
            VStack(alignment: .leading, spacing: 8) { message.fixedSize(horizontal: false, vertical: true); buttons }
        }
        .padding(.vertical, panel.usesStack ? 10 : 9).padding(.leading, panel.usesStack ? 11 : 14).padding(.trailing, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(contrast == .increased ? SocPalette.confirmationContrast : SocPalette.confirmation,
                    in: RoundedRectangle(cornerRadius: 17, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 17, style: .continuous).strokeBorder(DS3.lineStrong, lineWidth: 1) }
        .accessibilityIdentifier("soc-process-confirm")
        .onAppear {
            guard inputEligible, canUseInput(), rank.confirmsForce || model.socInitialConfirmation else { return }
            focus = .cancel
            accessibilityFocus = .cancel
        }
    }

    private func action(_ title: String, label: String, target: Focus, question: String? = nil,
                        forceRequest: Bool = false, final: Bool = false, perform: @escaping () -> Void) -> some View {
        Button {
            if inputEligible && canUseInput() && fold.isSettled { perform() }
        } label: {
            actionLabel(title, forceRequest: forceRequest, final: final)
        }
        .buttonStyle(SocPressStyle())
        .focused($focus, equals: target)
        .accessibilityFocused($accessibilityFocus, equals: target)
        .accessibilityLabel(label)
        .accessibilityHint(question ?? "")
    }

    private func actionLabel(_ title: String, forceRequest: Bool = false, final: Bool = false) -> some View {
        Text(title).font(.system(size: 12.5, weight: .semibold)).offset(y: -1)
            .foregroundStyle(final ? .white : forceRequest ? DS3.hotInk : DS3.ink)
            .padding(.horizontal, 13).frame(minHeight: 30)
            .background(final ? SocPalette.danger : forceRequest ? DS3.hot.opacity(0.14) : DS3.chip, in: Capsule())
            .overlay { Capsule().strokeBorder(forceRequest ? DS3.hot.opacity(0.25) : DS3.lineStrong, lineWidth: 1) }
            .contentShape(Rectangle())
    }

    private func apply(_ event: SocRankState.Event, restoresFocus: Bool = true, animates: Bool = true) {
        guard retirement == nil else { return }
        if case .sort(let metric) = event, metric == rank.metric { return }
        switch event {
        case .open, .sort, .action, .confirm:
            guard inputEligible, canUseInput() else { return }
            discardFocus()
            cancelExpansion()
            outcome = nil
            restoration?.processResult = nil
            showingSeedResult = false
        case .close, .more, .escape, .cancel, .blur, .inputLost:
            discardFocus()
        default: break
        }
        var next = rank
        let effects = next.reduce(event)
        if effects.contains(.cancelWork) {
            work?.cancel()
            work = nil
            pendingInspection = nil
            deferredInspection = nil
            interactions?.processDispatch = nil
        }
        if next.metric != rank.metric {
            sortChange = SortChange(previous: rank.visibleRows.map(\.id), direction: next.metric == .mem ? 1 : -1)
            sortSerial &+= 1
        }
        commit(next, effects: effects, restoresFocus: restoresFocus, animates: animates)
        for effect in effects {
            switch effect {
            case let .inspect(row, id, generation):
                deferredInspection = InspectionRequest(row: row, id: id, generation: generation)
                startInspectionIfEligible()
            case let .request(request, inspection, confirmed):
                guard let transport,
                      let name = rank.rows.first(where: { $0.id == request.row })?.entry.name else { continue }
                interactions?.processDispatch = request.dispatch
                if let router {
                    // Navigation revokes a pending send at the router write,
                    // before a deferred SwiftUI update can unmount this card.
                    withObservationTracking {
                        _ = router.isReportShown
                        _ = router.mode
                        _ = router.destination
                    } onChange: { [weak dispatch = request.dispatch] in
                        dispatch?.cancel()
                    }
                }
                work = Task { @MainActor in
                    guard !Task.isCancelled, canUseInput() else {
                        if rank.request == request {
                            work = nil
                            interactions?.processDispatch = nil
                            apply(.completion(request, .cancelled), restoresFocus: false, animates: false)
                        }
                        return
                    }
                    let value = await model.requestSocProcess(request.action, inspection: inspection,
                                                              confirmed: confirmed, transport: transport,
                                                              dispatch: request.dispatch) {
                        guard rank.request == request, rank.inspectedID == request.row else { return }
                        work = nil
                        retire(Retirement(request: request, name: name))
                    }
                    guard !Task.isCancelled, rank.request == request else { return }
                    work = nil
                    interactions?.processDispatch = nil
                    guard retirement?.request != request else { return }
                    apply(.completion(request, value))
                    guard rank.result == value else { return }
                    if value == .exited || value == .stale { apply(.close) }
                    showOutcome(name, value)
                }
            case .cancelWork, .retire, .focus: break
            }
        }
    }

    private func startInspectionIfEligible() {
        guard inputEligible, onscreen, canUseInput(), work == nil, let request = deferredInspection, let transport else { return }
        work = Task { @MainActor in
            guard !Task.isCancelled, canUseInput(), rank.inspectedID == request.row,
                  rank.requestGeneration == request.generation else { return }
            let detail = await model.inspectSocProcess(request.id, transport: transport)
            guard !Task.isCancelled, rank.inspectedID == request.row, rank.requestGeneration == request.generation else { return }
            deferredInspection = nil
            let reply = SocRankState.Event.inspected(request.row, request.generation, detail)
            if fold.isSettled { showInspection(reply) }
            else { pendingInspection = reply }
        }
    }

    private func commit(_ next: SocRankState, effects: [SocRankState.Effect], restoresFocus: Bool, animates: Bool = true) {
        let detailChanged = rank.inspectedID != next.inspectedID
        let moreChanged = rank.showsAll != next.showsAll
        if moreChanged && !next.showsAll { cancelExpansion() }
        let confirmationChanged = rank.confirmsForce != next.confirmsForce
        let duration: Double? = if moreChanged { next.showsAll ? 0.45 : 0.26 }
            else if confirmationChanged { next.confirmsForce ? 0.35 : 0.26 }
            else if detailChanged { next.inspectedID == nil ? 0.26 : 0.35 }
            else { nil }

        if duration != nil { discardFocus() }
        if detailChanged {
            closingSurface = next.inspectedID == nil && moves && animates ? rank.inspectedID : nil
            hoverAtClose = hovering
            pointerAtClose = closingSurface == nil ? nil : NSEvent.mouseLocation
        }
        if confirmationChanged {
            openingFocusOrigin = nil
            if next.confirmsForce, let row = next.inspectedID, let slot = next.visibleRows.firstIndex(where: { $0.id == row }) {
                // The row stays mounted when the Force button is replaced.
                // It gives both focus systems an observable departure before
                // the incoming Cancel button takes focus.
                let origin = Focus.row(slot, row)
                openingFocusOrigin = origin
                if focus == .force { focus = origin }
                if accessibilityFocus == .force { accessibilityFocus = origin }
            }
        }
        if restoresFocus && onscreen {
            var target: Focus?
            for effect in effects {
                if case .focus(let intent) = effect { target = viewFocus(intent, in: next) }
            }
            if target == nil, case let .row(slot, id)? = focus,
               !next.visibleRows.indices.contains(slot) || next.visibleRows[slot].id != id {
                target = viewFocus(next.focusAfterUpdate(for: id), in: next)
            }
            if let target, target != .cancel, (confirmationChanged || detailChanged),
               let id = rank.inspectedID, let slot = next.visibleRows.firstIndex(where: { $0.id == id }),
               let focus, [.quit, .force, .cancel, .finalForce].contains(focus) {
                // Keep focus on a mounted control while the old action row
                // leaves. A later Tab away from this row cancels the transfer.
                self.focus = .row(slot, id)
            }
            // Cancel is focused when the confirmation mounts. The shared sort
            // selector already moved focus for its own keyboard interaction.
            if let target, target != .cancel, target != .sort || !sortFocused {
                pendingFocus = PendingFocus(target: target, origin: focus, sortOrigin: sortFocused,
                                            inputLoss: interactions?.inputLoss)
            }
        }
        if detailChanged, requestedReveal != next.inspectedID { requestedReveal = nil }
        guard let duration else {
            rank = next
            if fold.isSettled { settleContent(afterLayout: moves) }
            return
        }
        let token = fold.begin()
        if moves && animates {
            withAnimation(SocMotion.tier(duration), completionCriteria: .removed) {
                rank = next
            } completion: { settle(token) }
        } else {
            rank = next
            settle(token)
        }
        if confirmationChanged { onConfirmShown(next.confirmsForce) }
    }

    private func settle(_ token: Int) {
        guard fold.settle(token) else { return }
        closingSurface = nil
        hoverAtClose = nil
        pointerAtClose = nil
        settleContent(afterLayout: moves)
    }

    private func settleContent(afterLayout: Bool) {
        if let reply = pendingInspection {
            pendingInspection = nil
            if case let .inspected(row, generation, _) = reply,
               rank.inspectedID == row, rank.requestGeneration == generation { showInspection(reply) }
        }
        if let pending = pendingFocus {
            pendingFocus = nil
            focusTask?.cancel()
            queuedFocus = pending
            focusTask = Task { @MainActor in
                guard !Task.isCancelled else { return }
                defer { queuedFocus = nil; focusTask = nil }
                guard inputEligible, onscreen, canUseInput(), pending.inputLoss == interactions?.inputLoss,
                      focus == pending.origin, sortFocused == pending.sortOrigin else { return }
                switch pending.target {
                case .row(let slot, let id):
                    guard rank.visibleRows.indices.contains(slot), rank.visibleRows[slot].id == id else { return }
                case .more:
                    guard rank.hasMore else { return }
                case .sort:
                    guard sortUsable else { return }
                default: break
                }
                if pending.target == .sort {
                    focus = nil
                    sortFocused = true
                } else {
                    focus = pending.target
                    if pending.target == .more { onDisclosureFocus?() }
                }
            }
        }
        if afterLayout { revealIfReady() }
    }

    private func discardFocus() {
        pendingFocus = nil
        queuedFocus = nil
        focusTask?.cancel()
        focusTask = nil
    }

    private func revealIfReady() {
        if inputEligible, fold.isSettled, let row = requestedReveal, rank.inspectedID == row {
            requestedReveal = nil
            reveal(row)
        }
    }

    private func showInspection(_ event: SocRankState.Event) {
        work = nil
        _ = rank.reduce(event)
    }

    private func retire(_ value: Retirement) {
        deferred = sample
        if moves {
            withAnimation(.easeOut(duration: 0.12), completionCriteria: .removed) {
                retirement = value
            } completion: { finishRetirement(value) }
        } else {
            retirement = value
            finishRetirement(value)
        }
    }

    private func finishRetirement(_ value: Retirement) {
        guard retirement == value, rank.request == value.request else { return }
        let latest = deferred ?? sample
        deferred = nil
        sampled = latest.sampled
        var next = rank
        _ = next.reduce(.completion(value.request, .exited))
        var effects = next.reduce(.update(cpu: latest.cpu, memory: latest.memory, sampledCount: latest.count))
        if next.inspectedID == value.request.row { effects += next.reduce(.retirement(value.request.row)) }
        retirement = nil
        commit(next, effects: effects, restoresFocus: true)
        showOutcome(value.name, .exited)
    }

    private func showOutcome(_ name: String, _ value: SocActionOutcome) {
        guard value != .cancelled else { return }
        outcome = (name, value)
        restoration?.processResult = (name, value)
    }

    private func viewFocus(_ target: SocRankState.Focus, in state: SocRankState) -> Focus? {
        switch target {
        case .row(let id): return state.visibleRows.firstIndex { $0.id == id }.map { .row($0, id) }
        case .action(let action): return action == .quit ? .quit : .force
        case .cancel: return .cancel
        case .more: return .more
        case .sort: return .sort
        }
    }

    private func result(_ name: String, _ value: SocActionOutcome) -> String {
        switch value {
        case .exited: return L.socProcessExited(name)
        case .stillPresent: return L.socProcessPresent(name)
        case .permissionDenied: return L.socProcessDenied(name)
        case .unreadable, .sent: return L.socProcessUnknown(name)
        case .stale: return L.socProcessStale
        case .refused: return L.socProcessFailure(name)
        case .cancelled: return ""
        }
    }
}

/// Cached paint with fixed corners and shadow extents while the row height changes.
struct SocInspectionSurface: NSViewRepresentable {
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) {}

    final class Surface: NSView {
        private let paint = CALayer()
        private let slice = DS3SliceGeometry.NineSlice(core: 18, bleed: 14)
        private var key: DS3SpriteKey?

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
            paint.frame = bounds.insetBy(dx: -slice.bleed, dy: -slice.bleed)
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
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let next = DS3SpriteKey(kind: "soc.inspection", shape: .rounded(16), heightPx: 0, widthPx: 0,
                                    scale: scale, dark: dark, stops: [], extra: 0)
            guard key != next else { return }
            let side = slice.side
            let pixels = Int((side * scale).rounded())
            let width = 2 * slice.core + 2
            let image = DS3SpriteCache.shared.image(for: next) {
                let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
                let fill = Color(cgColor: ds3Resolve(DS3.lens, in: appearance))
                let rim = Color(cgColor: ds3Resolve(DS3.rimMid, in: appearance))
                let line = Color(cgColor: ds3Resolve(DS3.lineStrong, in: appearance))
                let surface = shape.fill(fill)
                    .ds3InsetRims(shape, top: rim, ring: line, ringWidth: 0.5)
                    .frame(width: width, height: width)
                    .shadow(color: .black.opacity(0.133), radius: 4, y: 2)
                    .padding(slice.bleed)
                return DS3SpriteCache.render(surface, scale: scale, size: CGSize(width: side, height: side),
                                             pixelsWide: pixels, pixelsHigh: pixels)
            }
            guard let image else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            paint.contents = image
            paint.contentsScale = scale
            paint.contentsCenter = slice.contentsCenter(fixedWidth: false, fixedHeight: false)
            CATransaction.commit()
            key = next
        }
    }
}

private struct SocRankBounds: PreferenceKey {
    static var defaultValue: [Int: Anchor<CGRect>] { [:] }

    static func reduce(value: inout [Int: Anchor<CGRect>], nextValue: () -> [Int: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, newest in newest })
    }
}

private extension EnvironmentValues {
    @Entry var socRankPressed = false
}

private struct SocRankDisclosureStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.environment(\.socRankPressed, configuration.isPressed)
    }
}

private struct SocRankChevron: View {
    let open: Bool
    let moves: Bool
    @Environment(\.socRankPressed) private var pressed

    var body: some View {
        Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
            .frame(width: SocRankColumns.chevronWidth)
            .rotationEffect(.degrees(open ? 90 : 0))
            .animation(moves ? .timingCurve(0.25, 1.15, 0.4, 1, duration: 0.40) : nil, value: open)
            .scaleEffect(moves && pressed ? 0.82 : 1)
            .animation(moves ? (pressed ? .easeOut(duration: 0.085) : SocMotion.release) : nil, value: pressed)
    }
}

private struct SocRankSwap: ViewModifier {
    let trigger: Int
    let delay: Double
    let offset: CGFloat
    let moves: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if moves {
            content.keyframeAnimator(initialValue: 1.0, trigger: trigger) { label, progress in
                label.offset(y: offset * (1 - progress))
                    .opacity(1 - (offset == 0 ? 0.35 : 0.72) * (1 - progress))
            } keyframes: { _ in
                MoveKeyframe(0.0)
                if delay > 0 { LinearKeyframe(0.0, duration: delay) }
                else { MoveKeyframe(0.0) }
                LinearKeyframe(1.0, duration: offset == 0 ? 0.18 : 0.30, timingCurve: offset == 0 ? .easeOut :
                    .bezier(startControlPoint: UnitPoint(x: 0.22, y: 0.7), endControlPoint: UnitPoint(x: 0.22, y: 1)))
            }
        } else {
            content
        }
    }
}

private struct SocRankColumns: Layout {
    static let chevronWidth: CGFloat = 12
    static let rankWidth: CGFloat = 18
    static let identityGap: CGFloat = 8
    static let identityInset = chevronWidth + rankWidth + 2 * identityGap

    let panel: SocRankPanel
    private var gap: CGFloat { panel == .regular ? 24 : 12 }

    private func widths(_ width: CGFloat) -> [CGFloat] {
        if panel.usesStack {
            let column = min(70, width * 0.22)
            return [max(0, width - 2 * (column + gap)), column, column]
        }
        let cpu: CGFloat = panel == .regular ? 80 : 70
        let memory: CGFloat = panel == .regular ? 106 : 85
        let available = max(0, width - cpu - memory - gap * 3)
        let first = min(available, max(panel == .regular ? 185 : 124, available / 2.6))
        return [first, available - first, cpu, memory]
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 755
        let height = zip(widths(width), subviews).map { width, view in
            view.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        }.max() ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (width, view) in zip(widths(bounds.width), subviews) {
            view.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                       proposal: ProposedViewSize(width: width, height: nil))
            x += width + gap
        }
    }
}
