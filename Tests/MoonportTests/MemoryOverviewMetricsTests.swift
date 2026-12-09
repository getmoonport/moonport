// Tests/MoonportTests/MemoryOverviewMetricsTests.swift
// MEMORY-PAGE-DESIGN S2: the fluid lane widths of the Memory overview and the ranking grid columns.
import CoreGraphics
import Testing
@testable import Moonport

struct MemoryOverviewMetricsTests {
    /// Window width → content width (card width = window − 56, content = card − 44).
    private func content(_ window: CGFloat) -> CGFloat { window - 100 }

    private func near(_ a: CGFloat, _ b: CGFloat, _ tol: CGFloat) -> Bool { abs(a - b) <= tol }

    @Test func gapCurve() {
        for (c, gap) in [(800, 12.0), (900, 13.6), (1050, 16.0), (1180, 16.0), (700, 12.0), (1400, 16.0)] as [(CGFloat, CGFloat)] {
            #expect(near(MemoryOverviewMetrics.forContent(c).gap, gap, 1e-9), "C \(c)")
        }
    }

    @Test func lanesMatchV34() {
        let w900 = MemoryOverviewMetrics.forContent(content(900))
        #expect(near(w900.headLeft, 437.8, 0.1) && near(w900.headRight, 350.2, 0.1))
        let w1280 = MemoryOverviewMetrics.forContent(content(1280))
        #expect(near(w1280.headLeft, 646.7, 0.1) && near(w1280.headRight, 517.3, 0.1))
        let inner: [CGFloat] = [776, 872.8, 1018, 1148]
        let ringLane: [CGFloat] = [265, 298, 348, 393]
        let ringFrame: [CGFloat] = [223, 233, 248, 248]
        let spectrum: [CGFloat] = [116.3, 132.5, 156.7, 178.3]
        for (i, window) in ([900, 1000, 1150, 1280] as [CGFloat]).enumerated() {
            let m = MemoryOverviewMetrics.forContent(content(window))
            #expect(near(m.fieldInner, inner[i], 0.1), "inner \(window)")
            #expect(near(m.ringLane, ringLane[i], 0.5), "ringLane \(window)")      // spec values are whole numbers
            #expect(near(m.ringFrame, ringFrame[i], 0.5), "ringFrame \(window)")
            #expect(near(m.spectrumLane, spectrum[i], 0.1), "spectrum \(window)")
        }
    }

    @Test func inverseIsExact() {
        for c in stride(from: CGFloat(744), through: 1400, by: 1) {
            let m = MemoryOverviewMetrics.forContent(c)
            for other in [MemoryOverviewMetrics.forFieldInner(m.fieldInner), .forHeadingLeft(m.headLeft)] {
                #expect(near(other.content, m.content, 1e-6), "C \(c)")
                #expect(near(other.gap, m.gap, 1e-6) && near(other.ringLane, m.ringLane, 1e-6)
                        && near(other.spectrumLane, m.spectrumLane, 1e-6), "C \(c)")
            }
        }
    }

    @Test func noIntersections() {
        for window in [900, 992, 1000, 1008, 1150, 1192, 1200, 1208, 1280] as [CGFloat] {
            let c = content(window)
            let m = MemoryOverviewMetrics.forContent(c)
            #expect(near(m.headLeft + m.gap + m.headRight, c, 1e-9), "heading \(window)")
            #expect(m.ringFrame <= m.ringLane, "ring \(window)")
            #expect(m.legendLane >= 240, "legend \(window)")
            #expect(m.auxLane >= 150, "aux \(window)")
            #expect(near(m.spectrumBarWidth, 64, 1e-9), "bar \(window)")
            let rankInner = window - 140            // register inner minus the 8 pt row padding on both sides
            let widths = MemoryRankColumns.widths(available: rankInner - 36)
            #expect(near(widths.reduce(0, +) + 36, rankInner, 1e-6), "rank sum \(window)")
            for (w, min) in zip(widths, MemoryRankColumns.mins) { #expect(w >= min - 1e-9, "rank min \(window)") }
        }
    }

    @Test func rankColumns() {
        let a = MemoryRankColumns.widths(available: 760 - 36)
        for (got, want) in zip(a, [211.5, 351.2, 71.7, 89.6] as [CGFloat]) { #expect(near(got, want, 0.1)) }
        let b = MemoryRankColumns.widths(available: 1140 - 36)
        for (got, want) in zip(b, [322.4, 535.6, 109.3, 136.6] as [CGFloat]) { #expect(near(got, want, 0.1)) }
        let tight = MemoryRankColumns.widths(available: 300)
        #expect(tight == MemoryRankColumns.mins)
        #expect(MemoryRankColumns.widths(available: -5) == MemoryRankColumns.mins)
        #expect(MemoryRankColumns.widths(available: .nan) == MemoryRankColumns.mins)
    }
}
