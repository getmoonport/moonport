// Views/MemoryOverviewCard.swift
// MEMORY-PAGE-DESIGN S2/S3: the Memory page's single v34 overview card: pressure | used, the composition chart
// (Ring or Spectrum) with its inspector footer, and the four additional readings. S3 adds the inspection (hover, focus,
// pin), the Ring <-> Spectrum transition and the glides of the rails. Amounts come from `MemoryOverviewProjection`,
// captions and the failure note from `MemoryPageModel`.

import SwiftUI

@MainActor
struct MemoryOverviewCard: View {
    let model: AppModel
    /// Snapshot-only: shows a graph mode without writing the process-wide preference
    /// (the old composition card had the same harness-only parameter).
    var graphModeOverride: MemoryGraphMode? = nil

    /// The page's router, for `isInlineConfirmOpen` while a pin owns Esc; nil in the snapshots.
    var router: NavigationRouter? = nil
    /// Bottom of the page bar in the page's named space, for the pressure reading's visibility (the bar's status tag).
    var barBottom: CGFloat = 0
    var onPressureHidden: ((Bool) -> Void)? = nil
    /// Incremented by the status tag's action: moves VoiceOver focus to the pressure reading.
    var pressureFocusRequest = 0

    static let pressureAnchor = "memory-pressure"

    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.ds3ContrastOverride) private var contrastOverride
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var inspection: MemoryInspection
    @FocusState private var focusKey: MemorySegmentKey?
    /// The graph on screen and the transition leading to it. Changed only through `MemoryGraphSwitch.switchTo`.
    @State private var graphSwitch: MemoryGraphSwitch
    @State private var probe = MemoryGraphViewportProbe()
    @AccessibilityFocusState private var pressureA11yFocus: Bool

    /// `inspectionOverride` is the snapshot-only initial inspection (a pinned type).
    init(model: AppModel, graphModeOverride: MemoryGraphMode? = nil, router: NavigationRouter? = nil,
         barBottom: CGFloat = 0, onPressureHidden: ((Bool) -> Void)? = nil, pressureFocusRequest: Int = 0,
         inspectionOverride: MemoryInspection? = nil) {
        self.model = model
        self.graphModeOverride = graphModeOverride
        self.router = router
        self.barBottom = barBottom
        self.onPressureHidden = onPressureHidden
        self.pressureFocusRequest = pressureFocusRequest
        _inspection = State(initialValue: inspectionOverride ?? MemoryInspection())
        _graphSwitch = State(initialValue: MemoryGraphSwitch(shown: graphModeOverride ?? model.settings.memoryGraphMode))
    }

    /// Reduce Motion, the frozen snapshot fixture and a hidden window or background app (`model.isPaused`, where the
    /// background tick still publishes samples) all snap everything.
    private var animated: Bool { !reduceMotion && !DS3Motion.isFrozen && !model.isPaused }

    /// The 120 ms status-colour feedback of the pressure pips stays on under Reduce Motion (the status dot keeps it too);
    /// only a frozen fixture and a hidden window or background app (`model.isPaused`) snap it.
    private var feedbackAnimated: Bool { !DS3Motion.isFrozen && !model.isPaused }

    var body: some View {
        let input = memoryPageInput(model, narrow: false)
        let p = MemoryOverviewProjection.make(mem: input.mem, swap: input.swap, pressure: input.pressure,
                                              installedBytes: input.installedBytes, block: input.block)
        let page = MemoryPageModel.header(input, projection: p)
        let mode = graphModeOverride ?? model.settings.memoryGraphMode
        // The graph follows `graphSwitch.shown`, which `onChange(of: mode)` moves together with the transition: the pass
        // that first sees a new `mode` still draws the old graph, never the incoming one alone.
        let shown = graphSwitch.shown
        let pal = MemoryPalette(increased: (contrastOverride ?? systemContrast) == .increased)
        let interactive = p.phase == .live && p.readings?.partition == .valid
        DS3Card(title: L.memOverviewTitle, caption: page.usageCaption) {
            VStack(alignment: .leading, spacing: 16) {
                if let note = page.failureNote {
                    SectionNote(tone: DS3.hot, text: note)
                }
                if p.phase != .loading {
                    MemoryTracksLayout(tracks: .heading) {
                        pressureBlock(p, pal)
                        usedBlock(p, pal)
                    }
                    divider(pal)
                }
                composition(p, mode, shown, pal)
                if p.phase != .loading {
                    divider(pal)
                    auxSection(p, pal)
                }
            }
        }
        .background {
            // Esc unpins while a pin exists (`router.isInlineConfirmOpen` removes the window's Back shortcut).
            if inspection.pin != nil {
                Button("") { clearPin(p.readings?.parts) }
                    .keyboardShortcut(.cancelAction)
                    .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
            }
        }
        .onChange(of: inspection.pin != nil, initial: true) { _, pinned in router?.isInlineConfirmOpen = pinned }
        .onChange(of: interactive) { _, now in
            if !now {
                inspection.reset()
                graphSwitch.transition = nil   // the viewport goes with the graph, which cancels the task that clears it
            }
        }
        // `navigate(to:)` clears the flag even when the open page stays mounted: a pin still owns Esc.
        .onChange(of: router?.navigationSerial) { router?.isInlineConfirmOpen = inspection.pin != nil }
        .onChange(of: focusKey) { _, key in inspection.focus = key }
        .onChange(of: animated) { _, now in if !now { graphSwitch.transition = nil } }
        // Every change of the shown graph starts the transition, the control's own and a write from another window.
        .onChange(of: mode) { _, new in beginTransition(to: new, p) }
        .onDisappear {
            if inspection.pin != nil { router?.isInlineConfirmOpen = false }
            inspection.reset()
            graphSwitch.transition = nil
        }
        .onChange(of: pressureFocusRequest) { pressureA11yFocus = true }
    }

    private func divider(_ pal: MemoryPalette) -> some View {
        Color.clear.frame(height: 1).background(pal.line)
    }

    private func isLive(_ p: MemoryOverviewProjection) -> Bool { p.phase == .live }

    // MARK: Pressure | used

    private func pressureBlock(_ p: MemoryOverviewProjection, _ pal: MemoryPalette) -> some View {
        let live = isLive(p)
        let tone: MemoryPressureTone? = live ? p.pressure : nil
        let word: String
        let wordInk: Color
        let note: String
        switch (live, p.pressure) {
        case (true, let t?):
            switch t {
            case .low: word = L.memPressureLow; note = L.memPressureNoteLow
            case .medium: word = L.memPressureMedium; note = L.memPressureNoteMedium
            case .high: word = L.memPressureHigh; note = L.memPressureNoteHigh
            }
            wordInk = pal.increased ? DS3.ink : pal.pressure(t)
        case (true, nil):
            word = L.memPressureUnknown; note = L.memPressureNoteUnknown; wordInk = pal.inkSoft
        default:
            word = "—"; note = L.cpuNoReading; wordInk = pal.inkSoft
        }
        let steps: [MemoryPressureTone] = [.low, .medium, .high]
        return VStack(alignment: .leading, spacing: 8) {
            Text(L.memPressureTitle).font(.system(size: 13, weight: .semibold)).foregroundStyle(pal.inkSoft)
            MemoryTracksLayout(tracks: .pressureRow) {
                Text(word).font(.system(size: 40, weight: .bold)).tracking(-1.2).monospacedDigit()
                    .foregroundStyle(wordInk).lineLimit(1)
                HStack(spacing: 4) {
                    ForEach(steps, id: \.self) { step in
                        Color.clear.frame(width: 32, height: 8)
                            .background {
                                Capsule().fill(tone == step ? pal.pressure(step) : DS3.track)
                                    .animation(feedbackAnimated ? .easeOut(duration: 0.12) : nil, value: tone == step)
                            }
                    }
                }
                .offset(y: 4)
                .accessibilityHidden(true)
            }
            Text(note).font(.system(size: 12.5)).foregroundStyle(pal.muted)
        }
        .background(alignment: .top) { Color.clear.frame(height: 1).offset(y: -12).id(Self.pressureAnchor) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L.memPressureA11y(word))
        .accessibilityFocused($pressureA11yFocus)
        .modifier(MemoryPressureVisibilityReader(barBottom: barBottom, onChange: onPressureHidden))
    }

    private func usedBlock(_ p: MemoryOverviewProjection, _ pal: MemoryPalette) -> some View {
        let live = isLive(p)
        let used = p.readings?.used ?? .unavailable
        let pct = MemoryOverviewProjection.percentText(used.fraction)
        return VStack(alignment: .leading, spacing: 8) {
            Text(L.memUsed).font(.system(size: 13, weight: .semibold)).foregroundStyle(pal.inkSoft)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(fmtBytes(used.bytes)).font(.system(size: 34, weight: .heavy)).tracking(-1.02).monospacedDigit()
                    .foregroundStyle(DS3.ink)
                Text(live ? L.memHeroNote(fmtBytes(p.readings?.total), pct) : L.cpuNoReading)
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(pal.muted)
            }
            .frame(minHeight: 40, alignment: .leading)
            MemoryRail(fraction: used.fraction, tone: DS3.accent, track: DS3.track, solid: true, outline: nil,
                       animated: animated)
                .frame(height: 8)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(L.memUsedA11y(pct))
        }
    }

    // MARK: Composition

    private func composition(_ p: MemoryOverviewProjection, _ mode: MemoryGraphMode, _ shown: MemoryGraphMode,
                             _ pal: MemoryPalette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(L.memCompTitle).font(.system(size: 14, weight: .semibold)).foregroundStyle(DS3.ink)
                Text(shown == .ring ? L.memRingOrder : L.memSpectrumCaption)
                    .font(.system(size: 12.5)).foregroundStyle(pal.muted).lineLimit(1)
                Spacer(minLength: 8)
                // Outside every phase and mode branch: the control keeps its identity (`control-identity-branch`).
                DSSlidingSegmented(options: MemoryGraphMode.allCases,
                                   selection: Binding(get: { mode }, set: { model.settings.memoryGraphMode = $0 }),
                                   size: .section, groupLabel: L.memGraphModeA11y,
                                   identifier: { "memory-graph-mode-\($0.rawValue)" }, kinetic: true) {
                    $0 == .ring ? L.memGraphRing : L.memGraphSpectrum
                }
            }
            if p.phase == .loading {
                SectionWait(text: L.commonCollectingData)
            } else {
                field(p, shown, pal)
            }
        }
        .id(CardID.comp)
    }

    private var emptyParts: [MemoryPart] {
        MemorySegmentKey.allCases.map { MemoryPart(key: $0, reading: .unavailable) }
    }

    private func unavailable(_ text: String, _ pal: MemoryPalette) -> some View {
        Text(text).font(.system(size: 13, weight: .medium)).foregroundStyle(pal.muted)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .frame(height: 208)
    }

    private func field(_ p: MemoryOverviewProjection, _ mode: MemoryGraphMode, _ pal: MemoryPalette) -> some View {
        let live = isLive(p)
        let readings = p.readings
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        let invalid: Bool = { if let r = readings, r.partition != .valid { return true } else { return false } }()
        return MemoryFieldPadding {
            VStack(spacing: 8) {
                if let r = readings, !invalid {
                    viewport(r, mode, pal)
                    inspector(live: live, total: r.total, mode: mode, pal: pal, parts: r.parts)
                } else if let r = readings {
                    VStack(spacing: 8) {
                        unavailable(L.memCompInvalid, pal)
                        MemoryLegend(parts: r.parts, columns: 3, pal: pal)
                    }
                } else {
                    VStack(spacing: 8) {
                        unavailable(L.cpuNoReading, pal)
                        MemoryLegend(parts: emptyParts, columns: 3, pal: pal)
                    }
                    inspector(live: false, total: nil, mode: mode, pal: pal, parts: [])
                }
            }
        }
        .background(shape.fill(pal.field))
        .overlay(shape.strokeBorder(pal.fieldEdge, lineWidth: pal.increased ? 1 : 0.5))
        .ds3InsetRims(shape, top: DS3.rimLo, ring: .clear)
    }

    private func inspector(live: Bool, total: Int64?, mode: MemoryGraphMode, pal: MemoryPalette,
                           parts: [MemoryPart]) -> some View {
        let part = inspection.active.flatMap { k in parts.first { $0.key == k } }
        return MemoryTracksLayout(tracks: mode == .ring ? .ringInspector : .spectrumInspector) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(part.map { pal.category($0.key) } ?? pal.muted).frame(width: 9, height: 9)
                    Text(part?.key.label ?? L.memInspectDefault).font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DS3.ink)
                        .frame(minHeight: 16.9)   // line-height 1.3
                }
                Text(valueLine(part, live: live, total: total))
                    .font(.system(size: 12.5)).monospacedDigit().foregroundStyle(pal.muted)
                    .frame(minHeight: 18)
                    .padding(.leading, 16)
            }
            Text(part?.key.note ?? (live ? L.memExploreHint : L.cpuNoReading))
                .font(.system(size: 12.5)).foregroundStyle(pal.muted)
                .lineLimit(part == nil ? nil : 2)
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        }
        // CSS: 8 pt top padding, min-height 52 (border-box), the row centred in the remaining 44 pt.
        .frame(minHeight: 44)
        .padding(.top, 8)
        .overlay(alignment: .top) { pal.line.frame(height: 1) }
    }

    private func valueLine(_ part: MemoryPart?, live: Bool, total: Int64?) -> String {
        guard let part else { return live ? L.memTypesCount(fmtBytes(total)) : L.cpuNoReading }
        let base = "\(fmtBytes(part.reading.bytes)) · \(MemoryOverviewProjection.percentText(part.reading.fraction))"
        return inspection.pin == part.key ? base + " · " + L.memPinned : base
    }

    // MARK: Inspection

    private func hover(_ entered: MemorySegmentKey?, _ left: MemorySegmentKey?) {
        var i = inspection
        if let left { i.hoverLeft(left) }
        if let entered { i.hoverEntered(entered) }
        if i != inspection { inspection = i }
    }

    private func toggle(_ key: MemorySegmentKey, _ parts: [MemoryPart]) {
        var i = inspection
        let change = i.togglePin(key)
        inspection = i
        announce(change, parts)
    }

    private func clearPin(_ parts: [MemoryPart]?) {
        var i = inspection
        guard let change = i.clearPin() else { return }
        inspection = i
        announce(change, parts ?? [])
    }

    /// One VoiceOver announcement per committed change (hover and ticks announce nothing).
    private func announce(_ change: MemoryInspection.Change, _ parts: [MemoryPart]) {
        switch change {
        case .selected(let k):
            let reading = parts.first { $0.key == k }?.reading
            let text = L.memSelectedA11y(k.label, fmtBytes(reading?.bytes),
                                         MemoryOverviewProjection.percentText(reading?.fraction), k.note)
            AccessibilityNotification.Announcement(text).post()
        case .cleared:
            AccessibilityNotification.Announcement(L.memSelectionCleared).post()
        }
    }

    // MARK: Ring <-> Spectrum

    private struct GraphLayer: Identifiable {
        var mode: MemoryGraphMode
        var outgoing: Bool
        var opacity: Double
        var offset: CGFloat
        var id: MemoryGraphMode { mode }
    }

    private func graph(_ mode: MemoryGraphMode, total: Int64?, parts: [MemoryPart], interactive: Bool,
                       _ pal: MemoryPalette) -> some View {
        // The outgoing graph of a transition is a frozen picture: no live hover or pin, no glides.
        let inputs = MemoryInspectionInputs(inspection: interactive ? inspection : MemoryInspection(),
                                            interactive: interactive, animated: interactive && animated,
                                            onHover: { hover($0, $1) }, onToggle: { toggle($0, parts) },
                                            focus: $focusKey)
        return Group {
            switch mode {
            case .ring: MemoryRingBody(parts: parts, total: total, pal: pal, inputs: inputs)
            case .spectrum: MemorySpectrumView(parts: parts, pal: pal, inputs: inputs)
            }
        }
    }

    private func grows(_ t: MemoryGraphTransition) -> Bool {
        probe.grow.flatMap { $0.generation == t.generation ? $0.value : nil } ?? false
    }

    private func timing(_ t: MemoryGraphTransition) -> MemoryGraphTransitionMotion.Timing {
        MemoryGraphTransitionMotion.timing(grow: grows(t), returning: t.returning, outgoingVisible: t.outgoing != nil)
    }

    /// The graph on screen: one graph when settled, or the fading outgoing graph and the rising incoming one inside a
    /// viewport whose height follows the transition. The timeline runs only while a transition is in flight.
    private func viewport(_ r: MemoryReadings, _ mode: MemoryGraphMode, _ pal: MemoryPalette) -> some View {
        TimelineView(.animation(minimumInterval: nil, paused: graphSwitch.transition == nil)) { ctx in
            let t = graphSwitch.transition.flatMap { $0.incoming.mode == mode ? $0 : nil }
            let layers: [GraphLayer] = {
                guard let t else { return [GraphLayer(mode: mode, outgoing: false, opacity: 1, offset: 0)] }
                let tm = timing(t)
                let elapsed = ctx.date.timeIntervalSince(t.start)
                var out: [GraphLayer] = []
                if let o = t.outgoing {
                    let v = MemoryGraphTransitionMotion.outgoing(o, elapsed: elapsed, tm)
                    out.append(GraphLayer(mode: o.mode, outgoing: true, opacity: v.opacity, offset: v.offset))
                }
                let v = MemoryGraphTransitionMotion.incoming(t.incoming, elapsed: elapsed, tm)
                out.append(GraphLayer(mode: mode, outgoing: false, opacity: v.opacity, offset: v.offset))
                return out
            }()
            MemoryGraphViewportLayout(generation: t?.generation,
                                      fromHeight: t?.fromHeight ?? 0, outgoingVisible: t?.outgoing != nil,
                                      elapsed: t.map { ctx.date.timeIntervalSince($0.start) } ?? 0, probe: probe) {
                ForEach(layers) { l in
                    graph(l.mode, total: l.outgoing ? (t?.outgoingTotal ?? r.total) : r.total,
                          parts: l.outgoing ? (t?.outgoingParts ?? r.parts) : r.parts,
                          interactive: !l.outgoing, pal)
                        .opacity(l.opacity)
                        .offset(y: l.offset)
                        .allowsHitTesting(!l.outgoing)
                        .accessibilityHidden(l.outgoing)
                }
            }
        }
        .task(id: graphSwitch.transition?.generation) {
            guard let t = graphSwitch.transition else { return }
            try? await Task.sleep(for: .seconds(timing(t).total))
            if !Task.isCancelled, graphSwitch.transition?.generation == t.generation { graphSwitch.transition = nil }
        }
    }

    /// Starts the transition for a Ring <-> Spectrum switch, in the same mutation that moves the shown graph. The pin
    /// stays, the hover goes. Reduce Motion, or no valid graph on screen, swaps at once.
    private func beginTransition(to new: MemoryGraphMode, _ p: MemoryOverviewProjection) {
        inspection.hover = nil
        let valid = p.readings.flatMap { $0.partition == .valid ? $0 : nil }
        var next = graphSwitch
        next.switchTo(new, animated: animated, frozen: valid.map { ($0.parts, $0.total) }, now: Date(),
                      currentGrow: next.transition.map(grows) ?? false, fromHeight: probe.lastHeight)
        graphSwitch = next
    }

    // MARK: Additional readings

    private struct Lane {
        var label: String
        var value: String
        var fraction: Double?
        var base: String
        var colour: Color
        var note: String?
    }

    private func lanes(_ p: MemoryOverviewProjection, _ pal: MemoryPalette) -> [Lane] {
        let r = p.readings
        let total = fmtBytes(r?.total)
        let swap = r?.swap
        return [
            Lane(label: L.commonCompressed, value: fmtBytes(r?.compressed.bytes), fraction: r?.compressed.fraction,
                 base: total, colour: pal.category(.other)),
            Lane(label: L.memPurgeable, value: fmtBytes(r?.purgeable.bytes), fraction: r?.purgeable.fraction,
                 base: total, colour: pal.category(.free)),
            Lane(label: L.memSwap, value: fmtBytes(swap?.used), fraction: swap?.fraction,
                 base: fmtBytes(swap?.capacity), colour: DS3.accent,
                 note: swap?.fraction == nil ? nil
                     : L.memSwapOf(MemoryOverviewProjection.percentText(swap?.fraction), fmtBytes(swap?.capacity))),
            Lane(label: L.memFileCache, value: fmtBytes(r?.fileCache.bytes), fraction: r?.fileCache.fraction,
                 base: total, colour: pal.category(.free)),
        ]
    }

    private func auxSection(_ p: MemoryOverviewProjection, _ pal: MemoryPalette) -> some View {
        let total = fmtBytes(p.readings?.total)
        let cap = p.readings?.swap.capacity
        let scale = (cap ?? 0) > 0 ? L.memAuxScale(total, fmtBytes(cap)) : L.memAuxScaleRAMOnly(total)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(L.memAuxTitle).font(.system(size: 14, weight: .semibold)).foregroundStyle(DS3.ink)
                    .frame(minHeight: 19)
                Spacer(minLength: 8)
                Text(scale).font(.system(size: 12.5)).foregroundStyle(pal.muted).lineLimit(1)
                    .frame(minHeight: 18)
                    .help(L.memAuxNote)
            }
            MemoryTracksLayout(tracks: .aux) {
                ForEach(Array(lanes(p, pal).enumerated()), id: \.offset) { _, lane in auxLane(lane, pal) }
            }
            Text(L.memAuxNote).font(.system(size: 12.5)).foregroundStyle(pal.muted)
                .frame(minHeight: 18)
        }
    }

    private func auxLane(_ lane: Lane, _ pal: MemoryPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(lane.label).font(.system(size: 13, weight: .medium)).foregroundStyle(pal.inkSoft)
                .frame(minHeight: 19)
            Text(lane.value).font(.system(size: 17, weight: .bold)).monospacedDigit().foregroundStyle(DS3.ink)
                .lineLimit(1)
                .frame(height: 25, alignment: .leading)   // line-height 25
            MemoryRail(fraction: lane.fraction, tone: lane.colour, track: DS3.track, solid: true, outline: nil,
                       animated: animated)
                .frame(height: 6)
            if let note = lane.note {
                Text(note).font(.system(size: 12.5)).foregroundStyle(pal.muted).frame(minHeight: 18)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L.memAuxRailA11y(lane.label, lane.value, lane.base))
    }
}

/// Reports whether less than half of the pressure reading is visible below the page bar. Applied only when the page
/// passed a callback (the snapshots have no named space); the branch depends on the call site, never on runtime state.
private struct MemoryPressureVisibilityReader: ViewModifier {
    let barBottom: CGFloat
    let onChange: ((Bool) -> Void)?

    func body(content: Content) -> some View {
        if let onChange {
            content.onGeometryChange(for: Bool.self, of: { proxy in
                let f = proxy.frame(in: .named(MemoryPage.space))
                return MemoryPressureVisibility.isHidden(minY: f.minY, maxY: f.maxY, barBottom: barBottom)
            }) { onChange($0) }
        } else {
            content
        }
    }
}
