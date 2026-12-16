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

/// The SoC ranking mounts only the inspected detail. The old Memory card
/// below retains its existing API and presentation.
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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

/// Single entry point (REDESIGN-CPU, §8 Proc block): one DS3 card, `CPU | Memory` sliding
/// segmented control in the header's trailing slot. Rows are
/// read live off `model.topCPU`/`model.topMem` inside the body every tick —
/// never snapshotted into `@State` — so whichever metric is selected keeps
/// ticking live.
struct ProcessListCard: View {
    let model: AppModel

    @State private var procMetric: Metric
    private let rowFixture: ProcessRowFixture?
    private let onConfirmShown: (Bool) -> Void

    /// `initialMetric` is default-valued only for the visual baseline's offscreen
    /// content render (VISUAL-COVERAGE): the CPU page and every other
    /// call site use the implicit `.cpu` default. `rowFixture` is the visual fixture's seeded open row.
    /// `onConfirmShown` reports the inline force-quit confirm to the page (it owns Esc while open).
    init(model: AppModel, initialMetric: Metric = .cpu, rowFixture: ProcessRowFixture? = nil,
         onConfirmShown: @escaping (Bool) -> Void = { _ in }) {
        self.model = model
        self.rowFixture = rowFixture
        self.onConfirmShown = onConfirmShown
        _procMetric = State(initialValue: initialMetric)
        _expandedPID = State(initialValue: rowFixture?.pid)
    }

    // Single-expansion accordion: expanding one row collapses any other.
    // Switching metric also collapses it — the accordion never carries a PID
    // from the other list.
    @State private var expandedPID: Int32? = nil
    // V2-FIX-ROWID Step 2: while a detail panel is open, freeze row ORDER (values
    // keep updating in place) so a live-tick re-sort can't land under the user
    // mid-drilldown. Captured/released in `onTap` below, not `.onChange`, so the
    // snapshot is exactly the one the user just clicked.
    @State private var frozenOrder: [Int32] = []

    private var rows: [ProcEntry] {
        let base = procMetric == .cpu ? model.topCPU : model.topMem
        return frozenOrder.isEmpty ? base : base.stableOrdered(matching: frozenOrder)
    }

    /// Since IDLE-WORK-TRIM no animation is keyed on it; `.onChange(of: rowOrder)` (the stuck-freeze guard) still reads it, and it stays as the definition of a re-sort and for its history below.
    ///
    /// V2-FIX-PROCESS-ROWS wave 2: the ONLY thing `:144`'s reorder animation
    /// needs to react to is the row SEQUENCE changing — `rows` itself changes
    /// on every live tick (CPU%/mem values drift a little each sample even
    /// when nobody's rank changes), so keying `.animation(value:)` off the
    /// full array made that ambient reorder-curve transaction open on
    /// virtually every tick, not just on an actual re-sort. Keying off just
    /// the row IDENTITY sequence instead makes the animated transaction open
    /// only on a true re-sort (rarer), leaving per-tick value-only updates
    /// alone — a real, verified improvement (fewer ambient-transaction opens
    /// overall) and worth keeping regardless of the note below.
    ///
    /// NEEDS-HUMAN — does NOT fully fix the reported catastrophic
    /// double-exposure glitch. Live rapid-screenshot repro (`swift run` app,
    /// non-fullscreen window, ~180 screenshots/burst at ~60ms intervals while
    /// clicking a row repeatedly across several live-tick boundaries) still
    /// catches the same one-frame double-exposure (stale + fresh row content
    /// composited together, occasionally bleeding past the card into the
    /// SYSTEM section below) after this change, on genuine re-sort ticks —
    /// just less often than before, since fewer ticks now qualify as a
    /// "true" re-sort. A follow-up ABLATION (temporarily setting
    /// `.animation(nil, value: rowOrder)` — reorder fully UNANIMATED)
    /// disproved the original leading hypothesis: the glitch still
    /// reproduced with no reorder animation running at all, so this is not
    /// "two competing `Animation` curves fighting over a CATransaction" as
    /// theorized. The defect appears to be in `ForEach(rows)`'s reorder-diff
    /// itself (or how SwiftUI/AppKit commits the resulting frame) racing
    /// SOME per-row content update — possibly the always-mounted
    /// `ProcessDetailView`'s own `.onGeometryChange` writes now firing for
    /// all ~10 rows instead of one, but not confirmed. Needs a fresh
    /// `hunter`-style investigation (not a repeat of this reasoning) before
    /// another fix attempt; do not re-scope `.animation(value:)` again
    /// without new evidence.
    private var rowOrder: [String] { rows.map(\.id) }

    /// Row gauges are proportional to the LARGEST value currently in `rows` for
    /// `procMetric`, which is the first row's value only when the list is not
    /// frozen (V2-FIX-ROWID Step 2). While a detail panel is open, `rows` holds
    /// its ORDER but values keep updating, so a row above the frozen leader can
    /// legitimately exceed it — trusting `rows.first` in that state would scale
    /// every gauge against the wrong reference and produce fill fractions > 1.
    private var maxValue: Double {
        switch procMetric {
        case .cpu: return rows.map { $0.cpu ?? 0 }.max() ?? 0
        case .mem: return rows.map { Double($0.memBytes ?? 0) }.max() ?? 0
        }
    }

    // `DS3Card`/`metricControl` must sit OUTSIDE the rows.isEmpty branch
    // (V2-FIX-PROCESS-SEGMENT): branching the whole card gave the CPU|Memory
    // segmented control a fresh identity on every state flip, so
    // `DSSlidingSegmented`'s thumb spring never animated — the new instance
    // just mounted pre-selected. Only the row content varies.
    var body: some View {
        DS3Card(
            title: L.processesTitle,
            caption: CPUPageModel.procsCaption(metric: procMetric, processCount: model.processCount),
            trailing: { metricControl }
        ) {
            VStack(alignment: .leading, spacing: 8) {
                content
                if !rows.isEmpty {
                    Text(L.procsFoot)
                        .font(.system(size: 12.5))
                        .foregroundStyle(DS3.muted)
                        .padding(.leading, 6)
                }
            }
        }
        .onChange(of: procMetric) { expandedPID = nil; frozenOrder = [] }
        // V2-FIX-ROWID Step 2 follow-up: release the freeze if the expanded process
        // itself disappears from the snapshot (dies, or falls out of the top-N —
        // including via a process-limit shrink). Without this, `isOpen` goes false
        // for every row (no panel visible) while `frozenOrder` stays non-empty, so
        // the list stays frozen indefinitely with nothing open to justify it — a
        // stuck state invisible to the user and unrecoverable without an unrelated
        // tap. `rowOrder` (row IDENTITY sequence) changes the moment the expanded
        // pid's row drops out, so it is the right hook; checked here, not during
        // body evaluation, so it's a state write in response to a change, not a
        // side effect of rendering.
        .onChange(of: rowOrder) {
            guard let pid = expandedPID, !rows.contains(where: { $0.pid == pid }) else { return }
            expandedPID = nil
            frozenOrder = []
        }
    }

    @ViewBuilder
    private var content: some View {
        if rows.isEmpty {
            SectionWait(text: L.commonCollectingData)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(rows) { row in
                    let isOpen = row.pid != nil && expandedPID == row.pid
                    VStack(alignment: .leading, spacing: 0) {
                        ProcessRowView(
                            row: row, primary: procMetric, maxValue: maxValue,
                            expanded: isOpen,
                            onTap: {
                                guard let pid = row.pid else { return }
                                if expandedPID == pid {
                                    expandedPID = nil
                                    frozenOrder = []
                                } else {
                                    expandedPID = pid
                                    // Re-capturing from an already-frozen `rows` when
                                    // switching directly between two open rows is
                                    // correct — the order keeps holding still.
                                    frozenOrder = rows.compactMap(\.pid)
                                }
                            }
                        )
                        // Always mounted (never `if`-gated) — see
                        // `ProcessDetailView.openAmount`'s doc comment for why:
                        // its own `openAmount`/`.onGeometryChange`/single
                        // `withAnimation` disclosure replaces the old
                        // `.transition` + this container's `.animation(value:
                        // expandedPID)`, matching the former QuietStripRow (removed in DEAD-CODE-SWEEP, see 66ce72b).
                        ProcessDetailView(
                            model: model, row: row, isOpen: isOpen,
                            fixture: rowFixture?.pid == row.pid ? rowFixture : nil,
                            onConfirmShown: onConfirmShown,
                            onSignalSent: { model.refreshProcessesNow() }
                        )
                            // IDLE-WORK-TRIM removed the reorder animation, so the
                            // ambient reorder transaction described below no longer
                            // exists; the note is history.
                            // V2-FIX-PROCESS-ROWS wave 2 (`rowOrder` doc comment
                            // above has the full writeup, INCLUDING the NEEDS-HUMAN
                            // note — this does not fully resolve the defect either):
                            // even keyed on row IDENTITY, `rowOrder`'s ambient
                            // reorder transaction still reaches every row's
                            // permanently-mounted panel, including the 9 COLLAPSED,
                            // fully invisible (`opacity(0)`, height 0) ones. A
                            // collapsed panel has nothing worth animating, so it has
                            // no business sharing a CATransaction with 9 siblings'
                            // worth of `.onGeometryChange` writes during a reorder —
                            // only the row actually mid-disclosure (which drives
                            // itself off its own explicit
                            // `withAnimation(disclosureCurve)` regardless of ambient
                            // context) needs to. Stripping the ambient animation
                            // here for every OTHER row is a no-op for anything
                            // visible and removes 9/10 panels from the shared
                            // transaction — a defensible improvement kept for that
                            // reason, but live re-repro after this change still
                            // caught the same class of glitch, so it is NOT the
                            // fix; see `rowOrder`'s NEEDS-HUMAN note.
                            .transaction { t in
                                if !isOpen { t.animation = nil }
                            }
                    }
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(DS3.lens)
                            .ds3Elevation(.lens, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .opacity(isOpen ? 1 : 0)
                            .animation(.easeOut(duration: 0.25), value: isOpen)
                    )
                }
            }
            // IDLE-WORK-TRIM (user decision B, 2026-11-10): no reorder animation. The 0.45 s SwiftUI
            // frame animation cost 1766 to 3509 ms of CPU per 60 s on the CPU page in two bench runs:
            // 29-34 frames of graph update, hosting-view layout and glyph re-raster per re-sort. No CA
            // route kept the look
            // (GPU-RENDER-AUDIT C7b, APPEAR-CA-ENTRANCE). Rows take their new slot at once; the bars
            // still glide (BarFillLayer).
            // A metric switch replaces `rows` wholesale. A fresh identity per metric drops the old
            // subtree instead of interpolating into the new one, so the switch is instant.
            // The list length is folded into the same identity via `rows.count`: the list is
            // fixed at `LiveCollector.topProcessCount` rows, but it is shorter while the
            // first samples arrive or processes exit. Keying off the count remounts exactly
            // when the array actually changes length.
            .id("\(procMetric)-\(rows.count)")
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(DS3.row))
        }
    }

    private var metricControl: some View {
        DSSlidingSegmented(options: [Metric.cpu, .mem], selection: $procMetric, size: .section,
                           groupLabel: L.processesMetricA11y) { m in
            m == .cpu ? L.processSegCPU : L.processSegMem
        }
    }
}

// MARK: - Row (compact, gauge behind content)

private struct ProcessRowView: View {
    let row: ProcEntry
    let primary: Metric
    let maxValue: Double
    let expanded: Bool
    let onTap: () -> Void

    @State private var hovering = false
    // The gauge plate + bar live in a `.background` (see `body`), never as a
    // sibling inside the row's own layout — a `.background` sizes to its parent
    // and can't feed anything back into it, which is what breaks the one-way
    // measurement ratchet (row width -> bar width -> ZStack width -> row width,
    // never shrinking) that used to inflate the whole card on live-drag window
    // resize (V2-FIX-RATCHET). The fill's width must also never come from a
    // `GeometryReader` inside this subtree: on a fresh mount / `ForEach` reorder
    // its first pass is 0-width and the 0 -> real settle shows as a thin
    // mis-placed sliver (V2-FIX-BARFLY).
    // V2-RELAYOUT-COREANIM: the fill is now a `BarFillLayer` (CALayer driven by
    // CoreAnimation, BarFillLayer.swift) with no SwiftUI animation on it at all —
    // ~10 of these rows animating through SwiftUI cost up to ~47% of one core.
    // Do not reintroduce `.frame(width:)`, a GeometryReader, or an
    // `.animation(_:value:)` on the gauge.

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var primaryValue: Double {
        switch primary {
        case .cpu: return row.cpu ?? 0
        case .mem: return Double(row.memBytes ?? 0)
        }
    }
    /// Bar colour per `CPUPageModel.procBar` (D9): CPU mode green / blue by share, memory one blue-grey.
    private var gaugeColor: Color {
        switch CPUPageModel.procBar(row, metric: primary) {
        case .green: return DS3.green
        case .accent: return DS3.accent
        case .series: return DS3.s1
        }
    }
    private var isExpandable: Bool { row.pid != nil }

    private var texts: (value: String, secondary: String) { CPUPageModel.procTexts(row, metric: primary) }

    var body: some View {
        Button(action: onTap) { rowContent }
            .buttonStyle(.plain)
            .animation(.easeOut(duration: 0.12), value: hovering)
            .pointingHandOnHover(isEnabled: isExpandable, hovering: $hovering)
            .accessibilityLabel("\(row.name), \(texts.value)")
            .accessibilityAddTraits(isExpandable ? [] : .isStaticText)
    }

    private var rowContent: some View {
        HStack(spacing: 10) {
            chevron
            Text(row.name)
                .font(.system(size: 14))
                .foregroundStyle(DS3.ink)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            Text(texts.secondary)
                .font(.system(size: 12.5))
                .foregroundStyle(DS3.muted)
                .lineLimit(1)
                .layoutPriority(1)
            Text(texts.value)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(DS3.ink)
                .lineLimit(1)
                .frame(minWidth: 64, alignment: .trailing)
                .layoutPriority(1)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
        .background(alignment: .leading) {
            ZStack(alignment: .leading) {
                // Flat text row hover class (`hover-surface-classes`): the container carries `row`, so hover is `row`.
                RoundedRectangle(cornerRadius: 16).fill(isExpandable && hovering ? DS3.row : Color.clear)
                if maxValue > 0 {
                    BarFillLayer(spans: [BarSpan(key: "gauge",
                                                 fraction: CGFloat(min(primaryValue / maxValue, 1)),
                                                 alpha: CPUPageModel.procBarOpacity(primary),
                                                 color: gaugeColor)],
                                 layout: .single(minWidth: 0, cornerRadius: 0),
                                 animated: !reduceMotion)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .contentShape(Rectangle())
    }

    /// Always laid out (space kept for rows without a PID), only drawn when the row can open.
    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(DS3.muted)
            .rotationEffect(.degrees(expanded ? 90 : 0))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: expanded)
            .frame(width: 12)
            .opacity(isExpandable ? 1 : 0)
    }
}

// MARK: - Expanded detail panel

private struct ProcessDetailView: View {
    let model: AppModel
    let row: ProcEntry
    let isOpen: Bool
    /// Visual fixture only: a fixed detail and phase, no fetch (`ProcessRowFixture`).
    let fixture: ProcessRowFixture?
    /// Reports the inline force-quit confirm to the page, which owns Esc while it is open (D17/D18).
    let onConfirmShown: (Bool) -> Void
    /// A signal was delivered: the card re-samples the process list.
    let onSignalSent: () -> Void

    init(model: AppModel, row: ProcEntry, isOpen: Bool, fixture: ProcessRowFixture?,
         onConfirmShown: @escaping (Bool) -> Void, onSignalSent: @escaping () -> Void) {
        self.model = model
        self.row = row
        self.isOpen = isOpen
        self.fixture = fixture
        self.onConfirmShown = onConfirmShown
        self.onSignalSent = onSignalSent
        _detail = State(initialValue: fixture?.detail)
        _loading = State(initialValue: fixture == nil)
        _showForceQuitConfirm = State(initialValue: fixture?.phase == .confirm)
        _quitting = State(initialValue: fixture?.phase == .quitting)
        // Seeds `openAmount` from the CURRENT `isOpen` (never true on first
        // mount here — a row is only ever mounted collapsed — but mirrors the
        // seeding idiom of the former QuietStripRow so this stays
        // correct if that assumption ever changes) instead of defaulting to 0
        // and animating in on the next tick.
        _openAmount = State(initialValue: isOpen ? 1 : 0)
    }

    @State private var detail: ProcDetail?
    @State private var loading = true
    @State private var showForceQuitConfirm = false
    @State private var signalError: String? = nil
    /// SIGTERM / SIGKILL was sent (or is being sent): «Quitting…» until the row leaves the list or 5 s pass.
    @State private var quitting = false

    /// True once the CURRENT open/close disclosure transaction (driven by
    /// `.onChange(of: isOpen)` below) has actually finished animating — set
    /// false the instant the transaction starts, true only from that
    /// `withAnimation`'s own `completion:` callback. Deliberately NOT derived
    /// from `openAmount == 1`: `openAmount` is a plain `@State` value and
    /// reads back as its target immediately when the withAnimation block
    /// runs, well before the animation has visually finished — so gating on
    /// it would let the fetch-completion write below land mid-disclosure-
    /// transaction, which is the root cause this state fixes (see
    /// V2-FIX-PROCESS-GHOST). Starts `true`: a row is only ever mounted
    /// collapsed and at rest.
    @State private var disclosureSettled = true
    /// Fetch result buffered here (instead of committed straight to
    /// `detail`/`loading`) when it resolves while `disclosureSettled` is
    /// still false — see `.task(id:)` below.
    @State private var pendingDetail: ProcDetail?
    @State private var hasPendingFetch = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Single source of truth for the disclosure's progress, 0 = fully
    /// closed, 1 = fully open — same recipe as the former QuietStripRow.openAmount:
    /// permanently mounted, height/opacity/offset are pure functions of this
    /// one value, committed by a single explicit `withAnimation` in
    /// `.onChange(of: isOpen)` below — replaces the old `if expandedPID ==
    /// pid { … }.transition(...)` + the row list's competing
    /// `.animation(value: expandedPID)` (V2-FIX-PROCESS-ROWS).
    @State private var openAmount: Double
    /// Natural (fully-expanded) height of the panel, captured via
    /// `.onGeometryChange` — see the former QuietStripRow.measuredHeight for the full
    /// root-cause writeup.
    @State private var measuredHeight: CGFloat?

    private var pid: Int32 { row.pid ?? 0 }

    /// Shared with `.onChange(of: isOpen)` below AND the `.task` fetch's own
    /// state writes — the fetch's loading→loaded content swap (spinner →
    /// Grid + action row) is a SEPARATE, unrelated resize from the
    /// open/close disclosure itself, but it still changes this view's
    /// natural height (re-measured by the same `.onGeometryChange` below),
    /// so it needs the identical curve or the two resizes visibly disagree.
    private var disclosureCurve: Animation {
        reduceMotion
            ? .easeInOut(duration: DSMotion.reduceMotionFallback)
            : DSMotion.expand
    }

    private func kv(_ label: String, _ value: String, mono: Bool = false) -> some View {
        HStack(spacing: 6) {
            Text(label).font(.system(size: 12.5)).foregroundStyle(DS3.muted)
            Text(value)
                .font(.system(size: 12.5, design: mono ? .monospaced : .default))
                .foregroundStyle(DS3.ink)
                .lineLimit(1)
        }
    }

    /// Quit (SIGTERM) and Force quit… (opens the inline confirm). Quit swaps its label for «Quitting…»
    /// with an opacity ZStack, so the button keeps its width (`swap-in-place`).
    private var actionRow: some View {
        HStack(spacing: 8) {
            Button { quit(SIGTERM) } label: {
                // Not `dsSwapInPlace`: «Quitting…» is wider than «Quit». A hidden copy of the busy
                // row sets the width in both states (`swap-in-place`); the spinner itself is mounted
                // only while quitting, so no animation or "In progress" element exists when idle.
                ZStack {
                    HStack(spacing: 6) {
                        Color.clear.frame(width: 13, height: 13)
                        Text(L.processQuitting)
                    }
                    .hidden()
                    if quitting {
                        HStack(spacing: 6) {
                            DS3Spinner(role: .track, size: 13)
                            Text(L.processQuitting)
                        }
                    } else {
                        Text(L.processQuit)
                    }
                }
            }
            .buttonStyle(DS3ButtonStyle(kind: .secondary, height: 30, hPad: 13, fontSize: 12.5))
            .disabled(quitting)
            .accessibilityLabel(quitting ? L.processQuitting : L.processTerminateA11y(row.name))
            .ds3BusyValue(quitting)

            Button(L.processForceQuit) { showForceQuitConfirm = true }
                .buttonStyle(DS3ButtonStyle(kind: .danger, height: 30, hPad: 13, fontSize: 12.5))
                .disabled(quitting)
                .accessibilityLabel(L.processKillA11y(row.name))
            Spacer(minLength: 0)
        }
    }

    /// Inline force-quit confirm (D24: `overlay` fill, no popover shadow — it sits inside the `BleedRect` clips below).
    /// Cancel owns Esc (`.cancelAction`); there is no default action, so Return does nothing.
    private var confirmPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L.processForceQuitQuestion(row.name))
                .font(.system(size: 13.5))
                .foregroundStyle(DS3.ink)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(L.commonCancel) { showForceQuitConfirm = false }
                    .buttonStyle(DS3ButtonStyle(kind: .secondary, height: 30, hPad: 13, fontSize: 12.5))
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel(L.commonCancel)
                Button(L.processForceQuitConfirm) {
                    showForceQuitConfirm = false
                    quit(SIGKILL)
                }
                .buttonStyle(DS3ButtonStyle(kind: .dangerSolid, height: 30, hPad: 13, fontSize: 12.5))
                .accessibilityLabel(L.processKillA11y(row.name))
            }
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 16)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(DS3.overlay))
        .ds3InsetRims(RoundedRectangle(cornerRadius: 20, style: .continuous), top: DS3.rimMid, ring: DS3.lineStrong)
    }

    /// D8/D15/D16: the signal runs off the main actor (a privileged retry blocks on the administrator
    /// dialog). After a send, the list re-samples 1 s later; «Quitting…» ends when the row leaves the list
    /// (the card closes the panel) or after 5 s when the process ignored SIGTERM — no message either way.
    private func quit(_ sig: Int32) {
        quitting = true
        signalError = nil
        let expected = detail?.path
        let p = pid
        Task { @MainActor in
            let outcome = await model.signalProcess(sig, pid: p, expectedPath: expected)
            switch outcome {
            case .sent, .gone:
                try? await Task.sleep(for: .seconds(1))
                onSignalSent()
                try? await Task.sleep(for: .seconds(4))
                quitting = false
            case .cancelled:
                quitting = false
            case .failed:
                quitting = false
                withAnimation(disclosureCurve) { signalError = L.processSignalFailed(row.name) }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if loading {
                HStack(spacing: 6) {
                    // Spinner only while the panel is open or still closing (rule no-unseen-work, PULSE-COST): a collapsed
                    // panel is height 0 / opacity 0 and keeps `loading` true, because the fetch runs only while open.
                    // The clear 13 pt slot keeps the measured height identical either way.
                    if isOpen || !disclosureSettled {
                        DS3Spinner(role: .track, size: 13)
                    } else {
                        Color.clear.frame(width: 13, height: 13)
                    }
                    Text(L.processLoadingDetails).font(.system(size: 12.5)).foregroundStyle(DS3.muted)
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    FlowLayout(spacing: 18) {
                        kv("PID", String(pid), mono: true)
                        kv(L.processOwner, detail?.owner ?? "—")
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(L.processDetailPath).font(.system(size: 12.5)).foregroundStyle(DS3.muted)
                        // `.frame(maxWidth: .infinity)` gives the text a width CEILING — without
                        // it a long path proposes its full ideal width and pushes the whole
                        // panel/card wider than the window instead of truncating in place.
                        Text(detail?.path ?? "—")
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(DS3.ink)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .help(detail?.path ?? "")
                    }

                    // Force-quit confirmation is INLINE (not a `.confirmationDialog` system
                    // sheet): a single boolean gates whether the action row or the confirm
                    // panel renders (the same "click destructive action → inline line appears
                    // in its place" shape as the System page's startup-item delete confirm).
                    // No action buttons for pid <= 1 (kernel_task, launchd).
                    if CPUPageModel.showsActions(pid: row.pid) {
                        if showForceQuitConfirm {
                            confirmPanel
                        } else {
                            actionRow
                        }
                    }

                    if let signalError {
                        Text(signalError).font(.system(size: 12.5)).foregroundStyle(DS3.hotInk)
                    }
                }
            }
        }
        .padding(EdgeInsets(top: 4, leading: 35, bottom: 12, trailing: 14))
        // Width tracked its widest child (long path → wide panel, short path →
        // narrow panel) before this — the background stopped short of the
        // card's right edge on short-path rows. Mirrors `ProcessRowView`'s own
        // `.frame(maxWidth: .infinity, alignment: .leading)`.
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { newHeight in
            measuredHeight = newHeight
        }
        .frame(height: measuredHeight.map { $0 * openAmount } ?? (openAmount == 0 ? 0 : nil), alignment: .top)
        .clipShape(BleedRect(top: 8, leading: 8, trailing: 8))
        .opacity(openAmount)
        .offset(y: reduceMotion ? 0 : DSMotion.discloseRiseY * (1 - openAmount))
        // Outer backstop clip — same rationale as the former QuietStripRow's (see its
        // comment above its own second `.clipShape(BleedRect(leading:trailing:))`):
        // the inner clip above is itself offset upward by up to
        // `DSMotion.discloseRiseY` while collapsing/collapsed, so an
        // already-clipped-to-zero-height panel can still poke a sliver above
        // its row without this outer re-clip.
        .clipShape(BleedRect(leading: 8, trailing: 8))
        .onChange(of: isOpen) { _, new in
            disclosureSettled = false
            withAnimation(disclosureCurve) {
                openAmount = new ? 1 : 0
            } completion: {
                disclosureSettled = true
                // The panel is permanently mounted (see `.task(id:)` below), so its
                // @State outlives a collapse — without this, reopening a row showed the
                // force-quit confirmation still armed and the previous attempt's error
                // still up (V2-POLISH B2). Reset in the CLOSE transaction's completion,
                // not at its start: at that point `openAmount` is already 0, so swapping
                // the confirm row back to the action row is invisible and cannot disturb
                // the collapse's own height interpolation.
                if !new {
                    showForceQuitConfirm = false
                    signalError = nil
                    quitting = false
                }
                // The fetch completion below buffers instead of writing
                // straight to `detail`/`loading` while this transaction is
                // open — flush it now that the disclosure has actually
                // settled. Re-checks `isOpen` (not just `hasPendingFetch`):
                // if the row was closed again before this open transaction's
                // completion fired, the buffered result belongs to a panel
                // that's no longer open and must be dropped, not applied.
                guard new, hasPendingFetch else { return }
                hasPendingFetch = false
                let result = pendingDetail
                pendingDetail = nil
                withAnimation(disclosureCurve) {
                    detail = result
                    loading = false
                }
            }
        }
        .onChange(of: showForceQuitConfirm) { _, new in onConfirmShown(new) }
        .onDisappear { if showForceQuitConfirm { onConfirmShown(false) } }
        // Keyed on (pid, isOpen), NOT just pid — the panel is now permanently
        // mounted for every row (see the always-mounted `ProcessDetailView`
        // call site above), so fetching on mount alone would fire path/thread
        // lookups for every visible row instead of staying on-demand. Only a
        // row actually being opened (or the expanded pid changing while open)
        // triggers a fetch; re-opening a row refetches, same as the old
        // expandedPID-keyed behavior.
        .task(id: "\(row.pid ?? -1)-\(isOpen)") {
            guard isOpen, let pid = row.pid, fixture == nil else { return }
            // Animated, not a bare assignment: this swaps the panel's rendered
            // content between the small "loading" spinner and the much taller
            // Grid + action row, which re-measures via `.onGeometryChange`
            // above and resizes this view's `.frame(height:)` — completely
            // independent of `openAmount`'s own open/close progress. `expand`
            // (0.18s) can finish well before this fetch resolves (real
            // syscalls on a busy Mac), so
            // WITHOUT this `withAnimation` the loading→loaded swap lands as a
            // plain, unanimated state write after the disclosure has already
            // settled at `openAmount == 1` (opacity already 1, no offset) —
            // the taller content pops in whole and instantly and the sudden
            // height jump shoves the row below it, reading as the panel
            // jittering/overlapping neighbours before "settling" downward.
            withAnimation(disclosureCurve) {
                loading = true
                detail = nil
            }
            // Discards any buffer left over from a previous open/fetch cycle
            // on this same row (e.g. closed again before its own transaction
            // settled, see `.onChange(of: isOpen)` above) — this cycle's own
            // result, once it arrives, is what gets buffered/committed below.
            hasPendingFetch = false
            pendingDetail = nil
            // Off the main actor: proc_pidpath and the owner sysctl are cheap syscalls, but
            // nothing here may ever block the UI.
            let fetched = await model.processDetail(pid: pid)
            // `.task(id:)` cancels the previous task the instant `isOpen`
            // flips (id includes it) — but the detached work inside `model.processDetail` is
            // unstructured and keeps running regardless, so without this
            // check a row closed mid-fetch would still land its result here
            // once the detached work finishes.
            guard !Task.isCancelled else { return }
            // THE FIX (V2-FIX-PROCESS-GHOST): this fetch-completion write is
            // the second writer into the shared height/opacity/offset
            // pipeline above (see :539-545) — `disclosureSettled` (set only
            // by the disclosure's own `withAnimation` completion, above) is
            // the gate that stops it from landing while the first writer's
            // (the disclosure) transaction is still open. When the fetch
            // resolves before the disclosure has settled (the common case:
            // `expand` is 0.18s, the fetch typically takes longer, but a
            // cached/very-fast fetch can still beat it), buffer the result
            // instead of committing it — the disclosure's completion
            // callback above applies it once `openAmount` has actually
            // finished animating to 1. If the disclosure is already settled
            // by the time the fetch resolves (the fetch was slow, or Reduce
            // Motion made the disclosure's own short animation finish
            // first), commit immediately — there is no open transaction left
            // to collide with.
            if disclosureSettled {
                withAnimation(disclosureCurve) {
                    detail = fetched
                    loading = false
                }
            } else {
                pendingDetail = fetched
                hasPendingFetch = true
            }
        }
    }
}
