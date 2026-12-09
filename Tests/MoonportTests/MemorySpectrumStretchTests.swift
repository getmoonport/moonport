// Tests/MoonportTests/MemorySpectrumStretchTests.swift
// MEMORY-PAGE-DESIGN C4.2: the Spectrum plot stretches to the Ring's height, so the card keeps its height on a switch.
import AppKit
import SwiftUI
import Testing
@testable import Moonport

struct MemorySpectrumPlotHeightTests {
    private let f = [0.37, 0.2, 0.2, 0.1, 0.05, 0.08]

    /// Every value derived from the plot is a function of its height `P`; 144 keeps today's numbers.
    @Test(arguments: [144, 190, 217] as [CGFloat])
    func geometryScalesWithThePlotHeight(_ P: CGFloat) throws {
        let g = MemorySpectrumGeometry(width: 776, fractions: f, ceiling: 1, plotHeight: P)
        #expect(g.plotHeight == P && g.top == 7 && g.baseline == 7 + P)
        #expect(g.guideY == [7, 7 + P / 2, 7 + P])
        #expect(abs(try #require(g.bars[0]).height - P * 0.37) < 1e-9)
        #expect(g.bars.compactMap { $0 }.allSatisfy { abs($0.maxY - g.baseline) < 1e-9 })
        let x = g.laneX(2) + g.laneWidth / 2
        #expect(g.column(at: CGPoint(x: x, y: g.baseline - 1)) == 2)
        #expect(g.column(at: CGPoint(x: x, y: g.baseline + 1)) == nil)
        #expect(g.column(at: CGPoint(x: x, y: 6)) == nil)
    }

    @Test func defaultAndSmallerPlotHeightsKeepTheCurrentNumbers() throws {
        let base = MemorySpectrumGeometry(width: 776, fractions: f, ceiling: 1)
        #expect(base.plotHeight == 144 && base.baseline == 151 && base.guideY == [7, 79, 151])
        #expect(MemorySpectrumGeometry(width: 776, fractions: f, ceiling: 1, plotHeight: 100) == base)
        #expect(memorySpectrumHostHeight() == 168 && memorySpectrumHostHeight(plotHeight: 190) == 214)
    }

    @Test func theMinimumBarStaysSevenPointsAtAnyPlotHeight() throws {
        let tiny = [0.5 / 144 * 0.5, 0.2, 0.2, 0.1, 0, 0]
        for P: CGFloat in [144, 190] {
            let g = MemorySpectrumGeometry(width: 776, fractions: tiny, ceiling: 0.5, plotHeight: P)
            #expect(abs(try #require(g.bars[0]).height - 7) < 1e-9)
            #expect(abs(try #require(g.bars[1]).height - P * 0.4) < 1e-9)
            #expect(g.bars[4] == nil)
        }
    }
}

extension SerialTests {
    @MainActor struct MemorySpectrumStretchTests {
        private let widths: [CGFloat] = [776, 872.8, 1018, 1148]   // field inner width at windows 900 / 1000 / 1150 / 1280

        private var parts: [MemoryPart] {
            MemoryReadings.make(mem: VisualFixture.MemoryCanvas.composition(.normal), swap: nil).parts
        }

        private func ring() -> some View {
            MemoryRingBody(parts: parts, total: 16 << 30, pal: MemoryPalette(increased: false))
        }

        private func spectrum() -> some View {
            MemorySpectrumView(parts: parts, pal: MemoryPalette(increased: false))
        }

        /// A graph as the card wraps it in the viewport: the layout value comes from the graph's own root.
        private func wrapped<V: View>(_ v: V) -> some View {
            Group { v }.opacity(1).offset(y: 0).allowsHitTesting(true).accessibilityHidden(false)
        }

        private func size<V: View>(_ v: V, width: CGFloat) -> NSSize {
            _ = NSApplication.shared
            let host = NSHostingView(rootView: v.frame(width: width))
            host.layoutSubtreeIfNeeded()
            return host.fittingSize
        }

        private func viewport(width: CGFloat, generation: Int? = nil, fromHeight: CGFloat = 0, elapsed: Double = 0,
                              ring withRing: Bool, spectrum withSpectrum: Bool) -> NSSize {
            size(MemoryGraphViewportLayout(generation: generation, fromHeight: fromHeight,
                                           outgoingVisible: withRing && withSpectrum, elapsed: elapsed,
                                           probe: MemoryGraphViewportProbe()) {
                if withRing { wrapped(ring()) }
                if withSpectrum { wrapped(spectrum()) }
            }, width: width)
        }

        /// The Spectrum under the Ring's proposal is exactly as tall as the Ring, at every supported width.
        @Test func spectrumTakesTheRingsHeight() {
            for w in widths {
                let ringHeight = size(ring(), width: w).height
                let both = viewport(width: w, ring: true, spectrum: true).height   // settled: the last subview's height
                #expect(abs(both - ringHeight) < 0.5, "ring + spectrum at \(w): \(both) vs \(ringHeight)")
                // A settled Spectrum has no Ring subview to measure: it takes the ring frame, which is the Ring's height.
                let alone = viewport(width: w, ring: false, spectrum: true).height
                #expect(abs(alone - ringHeight) < 0.5, "spectrum alone at \(w): \(alone) vs \(ringHeight)")
                #expect(abs(alone - MemoryOverviewMetrics.forFieldInner(w).ringFrame) < 1e-9)
            }
        }

        /// Same comparison in Russian (longer legend labels) at every width, 776 pt being the 900 pt window minimum.
        /// A legend wrap would make the Ring taller than the ring frame, so the alone-case equality catches it.
        @Test func spectrumTakesTheRingsHeightInRussian() {
            let saved = L10nStore.shared.language
            L10nStore.shared.language = .ru
            defer { L10nStore.shared.language = saved }
            for w in widths {
                let ringHeight = size(ring(), width: w).height
                let both = viewport(width: w, ring: true, spectrum: true).height
                let alone = viewport(width: w, ring: false, spectrum: true).height
                let frame = MemoryOverviewMetrics.forFieldInner(w).ringFrame
                #expect(abs(both - ringHeight) < 0.5, "ru ring + spectrum at \(w): \(both) vs \(ringHeight)")
                #expect(abs(alone - ringHeight) < 0.5, "ru spectrum alone at \(w): \(alone) vs \(ringHeight)")
                #expect(abs(ringHeight - frame) < 1e-9, "ru ring natural height at \(w): \(ringHeight) vs ring frame \(frame)")
            }
        }

        /// Without a height proposal the Spectrum is as tall as before (144 pt plot, 8, label band of at least 32).
        @Test func spectrumKeepsItsNaturalHeightWithoutAProposal() {
            for w in widths {
                let h = size(spectrum(), width: w).height
                #expect(h >= 191 && h < 200, "\(w): \(h)")
            }
        }

        /// A mode switch changes no height: with equal naturals the viewport height stays constant through the transition.
        @Test func switchHasNoHeightAnimation() {
            for w in widths {
                let ringHeight = size(ring(), width: w).height
                for elapsed in [0.0, 0.1, 0.25, 0.4, 0.7] {
                    let h = viewport(width: w, generation: 1, fromHeight: ringHeight, elapsed: elapsed,
                                     ring: true, spectrum: true).height
                    #expect(abs(h - ringHeight) < 0.5, "\(w) at \(elapsed) s: \(h) vs \(ringHeight)")
                }
            }
        }

        /// The host the layout builds for the stretched plot: guides, masks, marker and bars follow its height.
        @Test func layerHostFollowsItsHeight() {
            _ = NSApplication.shared
            let P: CGFloat = 190
            let v = MemorySpectrumLayerView(frame: NSRect(x: 0, y: 0, width: 776, height: P + 24))
            let f = [0.37, 0.2, 0.2, 0.1, 0.05, 0.08]
            v.configure(fractions: f, ceiling: 1, colours: MemorySegmentKey.allCases.map { _ in .blue }, solid: false,
                        guideColour: .gray, active: .active, markerColour: .blue, animated: false)
            v.layoutSubtreeIfNeeded()
            #expect(v.guideLayers.map { $0.frame.minY } == [24, 24 + P / 2, 24 + P])
            #expect(v.focusLayer.bounds.height == P + 24)
            #expect(v.focusLine.frame.minY == 24 && v.focusLine.frame.height == P)
            #expect(v.bars.map { $0.position.y }.allSatisfy { $0 == P + 24 })
            #expect(v.masks.allSatisfy { $0.frame.height == 7 + P })
            #expect(abs(v.bars[0].bounds.height - P * 0.37) < 1e-6)
            #expect(v.presentedHeights().map { $0 / P }.map { ($0 * 1000).rounded() } == [370, 200, 200, 100, 50, 80])
            // The host resized (the card width moved the Ring's height): the bars jump to their heights for it.
            v.frame = NSRect(x: 0, y: 0, width: 776, height: 144 + 24)
            v.layoutSubtreeIfNeeded()
            #expect(abs(v.bars[0].bounds.height - 144 * 0.37) < 1e-6)
            #expect(v.guideLayers.map { $0.frame.minY } == [24, 96, 168])
            #expect(v.focusLine.frame.height == 144)
        }

        /// The host a viewport builds really is stretched: its bounds are `plot + 24` tall with the plot above 144.
        @Test func stretchedHostIsBuiltInTheViewport() throws {
            _ = NSApplication.shared
            let w: CGFloat = 1018
            let host = NSHostingView(rootView: viewport0(width: w))
            host.frame = NSRect(x: 0, y: 0, width: w, height: host.fittingSize.height)
            host.layoutSubtreeIfNeeded()
            let layer = try #require(find(MemorySpectrumLayerView.self, in: host))
            // Ring 248 pt: plot = 248 - 7 - 8 - 32 = 201 for one-line lane labels (more when a label wraps taller).
            #expect(layer.bounds.height >= 201 + 24 - 0.5 && layer.bounds.height <= 201 + 24 + 20)
        }

        private func viewport0(width: CGFloat) -> some View {
            MemoryGraphViewportLayout(generation: nil, fromHeight: 0, outgoingVisible: false, elapsed: 0,
                                      probe: MemoryGraphViewportProbe()) { wrapped(spectrum()) }
                .frame(width: width)
        }

        private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            if let t = view as? T { return t }
            for s in view.subviews { if let t = find(type, in: s) { return t } }
            return nil
        }
    }
}
