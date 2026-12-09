// Views/MemoryGraphViewport.swift
// MEMORY-PAGE-DESIGN S3: the Ring <-> Spectrum viewport. A custom `Layout` whose height is a pure function of the elapsed
// transition time and the subviews' natural heights, read inside the Layout (`no-measured-size-feedback`): nothing
// measured here is fed back through observable state.

import SwiftUI

/// One running Ring <-> Spectrum transition (nil on the card = settled, one graph on screen).
struct MemoryGraphTransition: Equatable {
    var generation: Int
    var start: Date
    var incoming: MemoryGraphLayerState
    /// The graph fading out, nil when it is not visible (a reversal from a graph that had not started to show).
    var outgoing: MemoryGraphLayerState?
    var returning: Bool
    /// The parts the outgoing graph was showing at the switch: it stays frozen on them.
    var outgoingParts: [MemoryPart]
    /// The total the outgoing ring showed at the switch (its centre), frozen with the parts.
    var outgoingTotal: Int64?
    var fromHeight: CGFloat
}

/// The graph the card shows and the transition leading to it. A mode change replaces both in one mutation, so no
/// render pass shows the incoming graph alone (it would discard the outgoing graph's identity and overwrite the
/// presented height the transition starts from). The card renders `shown`, never the raw mode setting.
struct MemoryGraphSwitch: Equatable {
    var shown: MemoryGraphMode
    var transition: MemoryGraphTransition?
    private(set) var generation = 0

    init(shown: MemoryGraphMode) { self.shown = shown }

    /// Switches to `new`. `frozen` is the parts and total the outgoing graph stays on (nil: no valid graph on screen).
    /// `currentGrow` is the grow decision of the transition in flight, if any. A reversal continues from the presented
    /// values; Reduce Motion (`animated` false) or no valid graph swaps at once.
    mutating func switchTo(_ new: MemoryGraphMode, animated: Bool, frozen: (parts: [MemoryPart], total: Int64?)?,
                           now: Date, currentGrow: Bool, fromHeight: CGFloat) {
        let old = shown
        shown = new
        guard animated, new != old, let frozen else {
            transition = nil
            return
        }
        var incoming = MemoryGraphLayerState(mode: new, opacity: 0, offset: 4)
        var outgoing: MemoryGraphLayerState? = MemoryGraphLayerState(mode: old, opacity: 1, offset: 0)
        var returning = false
        if let t = transition, t.incoming.mode == old {
            let tm = MemoryGraphTransitionMotion.timing(grow: currentGrow, returning: t.returning,
                                                        outgoingVisible: t.outgoing != nil)
            let elapsed = now.timeIntervalSince(t.start)
            let leaving = MemoryGraphTransitionMotion.incoming(t.incoming, elapsed: elapsed, tm)
            outgoing = MemoryGraphLayerState(mode: old, opacity: leaving.opacity, offset: leaving.offset)
            if let o = t.outgoing, o.mode == new {
                let back = MemoryGraphTransitionMotion.outgoing(o, elapsed: elapsed, tm)
                if back.opacity > 0 {
                    returning = true
                    incoming = MemoryGraphLayerState(mode: new, opacity: back.opacity, offset: back.offset)
                }
            }
        }
        if let o = outgoing, o.opacity <= 0 { outgoing = nil }
        generation += 1
        transition = MemoryGraphTransition(generation: generation, start: now, incoming: incoming, outgoing: outgoing,
                                           returning: returning, outgoingParts: frozen.parts,
                                           outgoingTotal: frozen.total, fromHeight: fromHeight)
    }
}

/// Written by the viewport Layout, read once per switch by the card. Never observed. Layout passes and the card both
/// run on the main thread; the class is not actor-isolated only because `Layout` methods are nonisolated.
final class MemoryGraphViewportProbe: @unchecked Sendable {
    /// Height the viewport laid out last (the presented height at the moment of a switch).
    var lastHeight: CGFloat = 0
    /// Whether the viewport grows for a generation, decided at its first layout.
    var grow: (generation: Int, value: Bool)?
}

/// Which graph a viewport subview is, so the layout can give the Spectrum the Ring's height (C4.2).
private struct MemoryGraphModeKey: LayoutValueKey {
    static let defaultValue: MemoryGraphMode? = nil
}

extension View {
    /// Marks a graph for `MemoryGraphViewportLayout`. The graph views apply it to their own root.
    func memoryGraphMode(_ mode: MemoryGraphMode) -> some View {
        layoutValue(key: MemoryGraphModeKey.self, value: mode)
    }
}

struct MemoryGraphViewportLayout: Layout {
    /// Subview order: the outgoing graph (when present), then the incoming one.
    let generation: Int?
    let fromHeight: CGFloat
    let outgoingVisible: Bool
    let elapsed: Double
    let probe: MemoryGraphViewportProbe

    private func width(_ p: ProposedViewSize) -> CGFloat {
        guard let w = p.width, w.isFinite else { return 1018 }
        return max(w, 0)
    }

    /// The Ring's natural height at width `w`, from the Ring's own `sizeThatFits` (the legend beside it can be taller
    /// than the ring). With no Ring subview (a settled Spectrum) it is the ring frame. Pure arithmetic inside one
    /// layout pass: nothing is stored (`no-measured-size-feedback`).
    private func ringHeight(_ subviews: Subviews, _ w: CGFloat) -> CGFloat {
        if let ring = subviews.first(where: { $0[MemoryGraphModeKey.self] == .ring }) {
            return ring.sizeThatFits(ProposedViewSize(width: w, height: nil)).height
        }
        return MemoryOverviewMetrics.forFieldInner(w).ringFrame
    }

    /// Every graph gets the width; the Spectrum also gets the Ring's height, so the card keeps its height on a switch.
    private func proposals(_ subviews: Subviews, _ w: CGFloat) -> [ProposedViewSize] {
        let ring = subviews.contains { $0[MemoryGraphModeKey.self] == .spectrum } ? ringHeight(subviews, w) : nil
        return subviews.map { ProposedViewSize(width: w, height: $0[MemoryGraphModeKey.self] == .spectrum ? ring : nil) }
    }

    private func naturals(_ subviews: Subviews, _ w: CGFloat) -> [CGFloat] {
        zip(subviews, proposals(subviews, w)).map { $0.sizeThatFits($1).height }
    }

    private func height(_ subviews: Subviews, _ w: CGFloat) -> CGFloat {
        let n = naturals(subviews, w)
        guard let incoming = n.last else { return 0 }
        guard let generation else { return incoming }
        let outgoing = outgoingVisible && n.count > 1 ? n[0] : 0
        let room = max(fromHeight, incoming, outgoing)
        let grow: Bool
        if let g = probe.grow, g.generation == generation {
            grow = g.value
        } else {
            grow = room - fromHeight >= 1
            probe.grow = (generation, grow)
        }
        let timing = MemoryGraphTransitionMotion.timing(grow: grow, returning: false, outgoingVisible: outgoingVisible)
        return MemoryGraphTransitionMotion.viewportHeight(from: fromHeight, room: room, to: incoming, grow: grow,
                                                          release: timing.release, elapsed: elapsed)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = width(proposal)
        return CGSize(width: w, height: height(subviews, w))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        probe.lastHeight = bounds.height
        for (s, p) in zip(subviews, proposals(subviews, bounds.width)) {
            s.place(at: bounds.origin, anchor: .topLeading, proposal: p)
        }
    }
}
