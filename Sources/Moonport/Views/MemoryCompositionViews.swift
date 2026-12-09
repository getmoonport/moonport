// Views/MemoryCompositionViews.swift
// MEMORY-PAGE-DESIGN S2/S3: the Memory composition chart bodies (Ring + legend, Spectrum) and the legend grid. Marks are
// the CA hosts of MemoryChartLayers.swift; text stays SwiftUI for localisation and accessibility. S3 adds the shared
// inspection inputs (hover, pin, keyboard focus) both bodies mirror.

import SwiftUI

func memoryFractions(_ parts: [MemoryPart]) -> [Double] {
    parts.map { $0.reading.fraction.flatMap { $0.isFinite ? $0 : nil } ?? 0 }
}

/// A category swatch: a plain square, or a numbered key when Increase Contrast is on.
private struct MemorySwatch: View {
    let key: MemorySegmentKey
    let index: Int
    let pal: MemoryPalette
    let side: CGFloat      // plain swatch side
    let radius: CGFloat
    let keySide: CGFloat   // keyed swatch side
    let keyRadius: CGFloat

    var body: some View {
        if pal.increased {
            RoundedRectangle(cornerRadius: keyRadius, style: .continuous).fill(pal.category(key))
                .frame(width: keySide, height: keySide)
                .overlay {
                    Text("\(index + 1)").font(.system(size: 11, weight: .bold)).foregroundStyle(pal.keyInk(key))
                }
        } else {
            RoundedRectangle(cornerRadius: radius, style: .continuous).fill(pal.category(key))
                .frame(width: side, height: side)
        }
    }
}

/// Inputs the Ring and Spectrum bodies share (S3). Neutral defaults render the S2 look with no interaction.
struct MemoryInspectionInputs {
    var inspection = MemoryInspection()
    var interactive = false
    var animated = false
    /// `(entered, left)`: the card applies `hoverLeft(left)` and then `hoverEntered(entered)`.
    var onHover: (MemorySegmentKey?, MemorySegmentKey?) -> Void = { _, _ in }
    var onToggle: (MemorySegmentKey) -> Void = { _ in }
    var focus: FocusState<MemorySegmentKey?>.Binding? = nil
}

/// `.focused(_:equals:)` when the call site passed a focus binding. The branch depends on the call site only.
private struct MemoryFocusModifier: ViewModifier {
    let focus: FocusState<MemorySegmentKey?>.Binding?
    let key: MemorySegmentKey
    func body(content: Content) -> some View {
        if let focus { content.focused(focus, equals: key) } else { content }
    }
}

// MARK: - Ring

struct MemoryRingBody: View {
    let parts: [MemoryPart]
    let total: Int64?
    let pal: MemoryPalette
    var inputs = MemoryInspectionInputs()

    @State private var driver = MemoryRingDriver()
    /// The wedge the pointer is over, so a move inside it reports nothing.
    @State private var overKey: MemorySegmentKey?

    var body: some View {
        MemoryTracksLayout(tracks: .ringBody) {
            ring
            MemoryLegend(parts: parts, columns: 2, pal: pal, interactive: inputs.interactive, inputs: inputs)
        }
        .onChange(of: memoryFractions(parts)) { _, new in rehover(new) }
        .memoryGraphMode(.ring)
    }

    private var activePart: MemoryPart? {
        inputs.inspection.active.flatMap { k in parts.first { $0.key == k } }
    }

    private func report(_ new: MemorySegmentKey?) {
        guard new != overKey else { return }
        let old = overKey
        overKey = new
        inputs.onHover(new, old)
    }

    /// A data change can move a wedge boundary past a resting pointer: name the category under it again, so the footer,
    /// the needle and a click keep agreeing (no pointer event arrives on its own).
    private func rehover(_ fractions: [Double]) {
        guard inputs.interactive else { driver.pointer = nil; return }
        guard let h = driver.rehit(slots: MemoryRingGeometry.slots(fractions: fractions)) else { return }
        driver.scrub(h?.angle)
        report(h?.key)
    }

    private var ring: some View {
        let fractions = memoryFractions(parts)
        let wedges = MemoryRingGeometry.wedges(fractions: fractions)
        let active = inputs.inspection.active
        return GeometryReader { g in
            let size = g.size.width
            let scale = size / MemoryRingGeometry.size
            ZStack {
                MemoryRingLayer(fractions: fractions, colours: MemorySegmentKey.allCases.map { pal.category($0) },
                                leaderColour: pal.inkSoft, showLeaders: pal.increased,
                                active: active, dim: active != nil && !pal.increased,
                                markerColour: active.map { pal.category($0) } ?? pal.muted,
                                animated: inputs.animated, driver: driver)
                centre(size: size)
                if pal.increased {
                    ForEach(Array(MemorySegmentKey.allCases.enumerated()), id: \.offset) { i, k in
                        if i < wedges.count, let w = wedges[i] {
                            let key = MemoryRingGeometry.key(w)
                            Text("\(i + 1)").font(.system(size: 11, weight: .bold))
                                .foregroundStyle(key.outside ? DS3.ink : pal.keyInk(k))
                                .position(x: key.center.x * scale, y: key.center.y * scale)
                        }
                    }
                }
                if inputs.interactive {
                    MemoryRingHitArea(side: size, driver: driver, slots: MemoryRingGeometry.slots(fractions: fractions),
                                      onHover: report, onTap: inputs.onToggle)
                }
            }
            .frame(width: size, height: g.size.height)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L.memCompTitle)
        .accessibilityValue(L.memTypesCount(fmtBytes(total)))
    }

    @ViewBuilder private func centre(size: CGFloat) -> some View {
        if let part = activePart {
            VStack(spacing: 4) {
                Text(part.key.label).font(.system(size: 12.5)).foregroundStyle(pal.muted).lineLimit(2)
                    .multilineTextAlignment(.center)
                Text(fmtBytes(part.reading.bytes)).font(.system(size: 26, weight: .heavy)).tracking(-0.78)
                    .monospacedDigit().foregroundStyle(DS3.ink).fixedSize()
                    .frame(height: 29.9)
                Text(MemoryOverviewProjection.percentText(part.reading.fraction)).font(.system(size: 12.5))
                    .foregroundStyle(pal.muted).frame(height: 18)
            }
            .padding(6)
            .frame(width: 0.54 * size, height: 0.54 * size)
        } else {
            VStack(spacing: 4) {
                // CSS line boxes: eyebrow 1.25 x 12.5, value 1.05 x 34.
                Text(L.memTotalMemory).font(.system(size: 12.5)).foregroundStyle(pal.muted)
                    .frame(height: 15.625)
                Text(fmtBytes(total)).font(.system(size: 34, weight: .heavy)).tracking(-1.02)
                    .monospacedDigit().foregroundStyle(DS3.ink).fixedSize()
                    .frame(height: 35.7)
            }
            .padding(6)
            .frame(width: 0.54 * size, height: 0.54 * size)
            .offset(y: -3)
        }
    }
}

// MARK: - Legend

struct MemoryLegend: View {
    let parts: [MemoryPart]
    let columns: Int
    let pal: MemoryPalette
    /// Items become buttons (one focus stop each) that pin on Return, Space or click.
    var interactive = false
    var inputs = MemoryInspectionInputs()

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns), spacing: 8) {
            ForEach(Array(parts.enumerated()), id: \.offset) { i, p in
                if interactive { button(i, p) } else { staticItem(i, p) }
            }
        }
    }

    private func button(_ i: Int, _ p: MemoryPart) -> some View {
        let k = p.key
        let pinned = inputs.inspection.pin == k
        let hot = inputs.inspection.active == k
        let value = fmtBytes(p.reading.bytes)
        let share = p.reading.fraction == nil ? nil : MemoryOverviewProjection.percentText(p.reading.fraction)
        let tint = MemoryLegendTint(increased: pal.increased, dark: scheme == .dark)
        let tone = pal.category(k)
        let curve = inputs.animated ? CubicBezierCurve.canvasOut.animation(0.19) : nil
        return Button { inputs.onToggle(k) } label: {
            item(i, p, hot: hot, pinned: pinned)
                .background {
                    ZStack {
                        MemoryLegendSurface().fill(tone.opacity(tint.hover))
                            .overlay(MemoryLegendSurface().stroke(tone.opacity(tint.hoverContour), lineWidth: 0.5))
                            .opacity(hot && !pinned ? 1 : 0)
                        MemoryLegendSurface().fill(tone.opacity(tint.pin))
                            .overlay(MemoryLegendSurface().stroke(tone.opacity(tint.edge), lineWidth: 1))
                            .opacity(pinned ? 1 : 0)
                    }
                    .animation(curve, value: hot)
                    .animation(curve, value: pinned)
                }
                .overlay(alignment: .trailing) {
                    if pinned {
                        Text("✓").font(.system(size: 13, weight: .semibold)).foregroundStyle(DS3.ink)
                            .padding(.trailing, 12).accessibilityHidden(true)
                    }
                }
        }
        .buttonStyle(.plain)
        .contentShape(.focusEffect, RoundedRectangle(cornerRadius: 16, style: .continuous))
        .modifier(MemoryFocusModifier(focus: inputs.focus, key: k))
        .onHover { $0 ? inputs.onHover(k, nil) : inputs.onHover(nil, k) }
        .help(k.note)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L.memPartA11y(k.label, value, share ?? "—"))
        .accessibilityAddTraits(pinned ? .isSelected : [])
        .accessibilityHint(L.memPinHintA11y)
    }

    /// The static item (S2 look); the button wraps it with the surfaces, the check and its own semantics.
    private func item(_ i: Int, _ p: MemoryPart, hot: Bool, pinned: Bool) -> some View {
        let value = fmtBytes(p.reading.bytes)
        let share = p.reading.fraction == nil ? nil : MemoryOverviewProjection.percentText(p.reading.fraction)
        let keys = pal.increased
        let lit = hot || pinned
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 7) {
                MemorySwatch(key: p.key, index: i, pal: pal, side: 9, radius: 3, keySide: 18, keyRadius: 4)
                    .scaleEffect(hot ? 1.1 : 1)
                    .animation(interactive && inputs.animated ? CubicBezierCurve.pressSpring.animation(0.45) : nil,
                               value: hot)
                    .padding(.top, keys ? 0 : 4)
                Text(p.key.label).font(.system(size: 13, weight: .medium))
                    .foregroundStyle(lit ? DS3.ink : pal.muted)
                    .frame(minHeight: 16.9, alignment: .topLeading)   // line-height 1.3
            }
            .padding(.trailing, 16)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(value).font(.system(size: 17, weight: .bold)).monospacedDigit().foregroundStyle(DS3.ink)
                    .frame(minHeight: 25)   // line-height 25
                if let share {
                    Text(share).font(.system(size: 12.5)).monospacedDigit()
                        .foregroundStyle(lit ? DS3.ink.mix(with: pal.inkSoft, by: 0.3) : pal.muted)
                }
            }
            .padding(.leading, keys ? 25 : 16)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 57, alignment: .topLeading)
    }

    /// Non-interactive item: help and one combined accessibility element, as in S2.
    private func staticItem(_ i: Int, _ p: MemoryPart) -> some View {
        let value = fmtBytes(p.reading.bytes)
        let share = p.reading.fraction == nil ? nil : MemoryOverviewProjection.percentText(p.reading.fraction)
        return item(i, p, hot: false, pinned: false)
            .help(p.key.note)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L.memPartA11y(p.key.label, value, share ?? "—"))
    }
}

// MARK: - Spectrum

/// The span in which the Spectrum's bars are gliding, so the labels and the layout glide with them. Every tick that
/// glides restarts the bars' 450 ms from where they are, so it moves the end of the window too, even when the tick
/// itself moves nothing by a point.
struct MemoryGlideWindow: Equatable {
    private(set) var until = Date.distantPast

    func isRunning(at now: Date) -> Bool { now < until }

    /// Takes a tick; returns whether the labels and the layout glide with it. A change under one point snaps in the
    /// bars (R1), so it snaps here too, unless an earlier glide is still running: its bars keep travelling.
    mutating func tick(moves: Bool, animated: Bool, now: Date) -> Bool {
        let glides = animated && (moves || isRunning(at: now))
        if glides { until = now.addingTimeInterval(MemoryRingMotion.duration) }
        return glides
    }

    mutating func end() { until = .distantPast }
}

struct MemorySpectrumView: View {
    let parts: [MemoryPart]
    let pal: MemoryPalette
    var inputs = MemoryInspectionInputs()

    /// The fractions and scale the labels and layout show: updated in one `withAnimation`, so bars (Core Animation),
    /// guide labels, value labels and the card height move together (R3).
    @State private var shown: MemorySpectrumScale
    /// The running bar glide (the bars glide for `MemoryRingMotion.duration` from the tick that moved or retargeted them).
    @State private var glide = MemoryGlideWindow()
    /// Bumped to end a running layout glide at once (see the `inputs.animated` observer).
    @State private var settleEpoch = 0

    init(parts: [MemoryPart], pal: MemoryPalette, inputs: MemoryInspectionInputs = MemoryInspectionInputs()) {
        self.parts = parts
        self.pal = pal
        self.inputs = inputs
        _shown = State(initialValue: MemorySpectrumScale(fractions: memoryFractions(parts)))
    }

    var body: some View {
        let ceiling = shown.ceiling
        let shownFractions = shown.fractions
        let active = inputs.inspection.active
        MemorySpectrumLayout(fractions: shownFractions, ceiling: ceiling) {
            // The host gets the shown fractions with the shown ceiling: both change in the same render, so a scale
            // change never glides the bars toward heights computed from new fractions at the old ceiling (C1).
            MemorySpectrumLayer(fractions: shownFractions, ceiling: ceiling,
                                colours: MemorySegmentKey.allCases.map { pal.category($0) },
                                solid: pal.increased, guideColour: pal.lineStrong,
                                active: active, dim: active != nil && !pal.increased,
                                markerColour: active.map { pal.category($0) } ?? pal.muted,
                                animated: inputs.animated)
                .overlay {
                    if inputs.interactive {
                        GeometryReader { g in
                            MemorySpectrumHitArea(geometry: MemorySpectrumGeometry(width: g.size.width,
                                                                                   fractions: shownFractions,
                                                                                   ceiling: ceiling,
                                                                                   plotHeight: g.size.height
                                                                                       - MemorySpectrumGeometry.hostInset),
                                                  onHover: report, onTap: inputs.onToggle)
                        }
                    }
                }
            // Identified by guide position: a scale change moves the values, never the three positions.
            ForEach(Array([ceiling, ceiling / 2, 0].enumerated()), id: \.offset) { _, level in
                Text(MemoryOverviewProjection.percentText(level)).font(.system(size: 11.5))
                    .foregroundStyle(pal.muted).contentTransition(.identity).accessibilityHidden(true)
            }
            ForEach(Array(parts.enumerated()), id: \.offset) { _, p in
                Text(fmtBytes(p.reading.bytes)).font(.system(size: 13, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(DS3.ink).allowsHitTesting(false).accessibilityHidden(true)
            }
            ForEach(Array(parts.enumerated()), id: \.offset) { i, p in laneLabel(i, p) }
        }
        .id(settleEpoch)
        .memoryGraphMode(.spectrum)
        .onChange(of: memoryFractions(parts)) { _, new in
            // A change under one point snaps in the bars (R1), so it snaps here too, unless an earlier glide is still
            // running: its bars keep travelling (they retarget from where they are), so the labels must keep gliding too.
            // The scale only goes up while the plot is mounted (it never returns from 100 % to 50 %).
            var next = shown
            let moves = next.update(to: new)
            var window = glide
            let glides = window.tick(moves: moves, animated: inputs.animated, now: Date())
            glide = window
            withAnimation(glides ? CubicBezierCurve.tick.animation(0.45) : nil) { shown = next }
        }
        // Reduce Motion (or a hidden window) mid-glide: re-assign the shown values without animation. The target is
        // unchanged, which would leave the running layout animation alone, so the plot's identity changes too: the layout
        // restarts at its final values and the bars host starts without a glide.
        .onChange(of: inputs.animated) { _, now in
            guard !now else { return }
            // With no glide running there is nothing to settle: replacing the plot would also drop the focused category
            // button and the keyboard user's inspection.
            let running = glide.isRunning(at: Date())
            var next = shown
            next.update(to: memoryFractions(parts))
            glide.end()
            withAnimation(nil) {
                shown = next
                if running { settleEpoch += 1 }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L.memSpectrumCaption)
    }

    @State private var overKey: MemorySegmentKey?

    private func report(_ new: MemorySegmentKey?) {
        guard new != overKey else { return }
        let old = overKey
        overKey = new
        inputs.onHover(new, old)
    }

    /// The label with a bold check mark after it.
    private func pinnedLabel(_ k: MemorySegmentKey) -> AttributedString {
        var check = AttributedString(" ✓")
        check.font = .system(size: 12.5, weight: .bold)
        return AttributedString(k.label) + check
    }

    @ViewBuilder private func laneLabel(_ i: Int, _ p: MemoryPart) -> some View {
        let k = p.key
        let value = fmtBytes(p.reading.bytes)
        let pct = MemoryOverviewProjection.percentText(p.reading.fraction)
        let pinned = inputs.inspection.pin == k
        let lit = inputs.inspection.active == k
        let label = HStack(alignment: .firstTextBaseline, spacing: 4) {
            MemorySwatch(key: k, index: i, pal: pal, side: 7, radius: 2.5, keySide: 16, keyRadius: 4)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1 }
            if pinned {
                Text(pinnedLabel(k)).font(.system(size: 12.5))
                    .foregroundStyle(DS3.ink).multilineTextAlignment(.center)
            } else {
                Text(k.label).font(.system(size: 12.5)).foregroundStyle(lit ? DS3.ink : pal.muted)
                    .multilineTextAlignment(.center)
            }
        }
        if inputs.interactive {
            Button { inputs.onToggle(k) } label: { label }
                .buttonStyle(.plain)
                .modifier(MemoryFocusModifier(focus: inputs.focus, key: k))
                .onHover { $0 ? inputs.onHover(k, nil) : inputs.onHover(nil, k) }
                .help("\(k.label) · \(value) · \(pct)")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(L.memPartA11y(k.label, value, pct))
                .accessibilityAddTraits(pinned ? .isSelected : [])
                .accessibilityHint(L.memPinHintA11y)
        } else {
            label
                .help("\(k.label) · \(value) · \(pct)")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(L.memPartA11y(k.label, value, pct))
        }
    }
}
