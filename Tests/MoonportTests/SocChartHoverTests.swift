// Tests/MoonportTests/SocChartHoverTests.swift
// SOC-DETAILS Stage 3 (3.5): the pure parts of the SoC chart hover: tooltip placement and the merged hover samples
// with their texts. The layers themselves are checked by the snapshot states `content-soc-chart-hover-*`.
import Foundation
import CoreGraphics
import Testing
@testable import Moonport

private let plot = CGRect(x: 0, y: 0, width: 1000, height: 160)

@MainActor struct SocChartHoverTests {
    // MARK: box width

    @Test func boxWidthKeepsTheBaseWhenTheRowsFit() {
        #expect(SocChartHoverArt.boxWidth(labelWidths: [60, 40], valueWidths: [40, 40]) == 168)
    }

    @Test func boxWidthGrowsForTheWidestRowWithAnEightPointGap() {
        // Side padding 14 + 14, swatch 8 + gap 7 = 43, gap 8: 43 + 8 + (90 + 50) = 191.
        #expect(SocChartHoverArt.boxWidth(labelWidths: [90, 40], valueWidths: [50, 60]) == 191)
        // Fractional widths round up to a whole point.
        #expect(SocChartHoverArt.boxWidth(labelWidths: [90.2], valueWidths: [50]) == 192)
    }

    // MARK: placement

    @Test func tooltipFollowsThePointUsingHistoryPlacement() {
        #expect(SocChartHoverPlacement.tooltipOrigin(x: 0, markerYs: [110], plot: plot) == CGPoint(x: 0, y: 16))
        #expect(SocChartHoverPlacement.tooltipOrigin(x: 500, markerYs: [140, 20], plot: plot) == CGPoint(x: 416, y: 34))
        #expect(SocChartHoverPlacement.tooltipOrigin(x: 1000, markerYs: [160], plot: plot) == CGPoint(x: 832, y: 66))
        let shifted = CGRect(x: 20, y: 10, width: 800, height: 300)
        let boundary = shifted.minY + shifted.height * 0.38
        #expect(SocChartHoverPlacement.tooltipOrigin(x: 420, markerYs: [boundary], plot: shifted)
                == CGPoint(x: 336, y: boundary + 14))
        #expect(SocChartHoverPlacement.tooltipOrigin(x: 420, markerYs: [boundary + 1], plot: shifted)
                == CGPoint(x: 336, y: boundary + 1 - 94))
    }

    @Test func tooltipStaysInAPlotNarrowerThanTheBox() {
        let narrow = CGRect(x: 20, y: 10, width: 100, height: 87)
        let reading = SocChartHoverPlacement.tooltipOrigin(x: 90, markerYs: [], plot: narrow)
        #expect(reading == CGPoint(x: narrow.minX, y: narrow.minY))
        let short = CGRect(x: 20, y: 25, width: 400, height: 62)
        let overlay = CGRect(x: 0, y: 0, width: 450, height: 105)
        let adjusted = SocChartHoverPlacement.tooltipOrigin(x: 200, markerYs: [30], plot: short, overlay: overlay)
        #expect(adjusted == CGPoint(x: 116, y: 25))
    }

    @Test func pinSurvivesNewSamplesAndExpiresOnEvictionOrReplacement() {
        let first = SocChartSample(t: Self.t0.addingTimeInterval(-2), cpu: 5, gpu: nil)
        let next = SocChartSample(t: Self.t0, cpu: 10, gpu: 20)
        let replacement = SocChartSample(t: first.t, cpu: 4, gpu: nil)
        #expect(SocHistoryTimeline.retainedPin(first, in: [first, next]) == first)
        #expect(SocHistoryTimeline.retainedPin(first, in: [next]) == nil)
        #expect(SocHistoryTimeline.retainedPin(first, in: [replacement, next]) == nil)
        #expect(SocHistoryTimeline.movePin(first, .next, in: [first, next]) == next)
        #expect(SocHistoryTimeline.movePin(first, .previous, in: [first, next]) == first)
    }

    // MARK: pointer geometry

    @Test func separatePlotsSnapContinuouslyAcrossTheLaneGap() {
        let plot = CGRect(x: 0, y: 0, width: 300, height: SocLoadChart.plotHeight)
        let frame = SocChartHoverFrame(plot: plot, xs: [50, 150, 250], cpuYs: [40, 40, 40], gpuYs: [140, 140, 140])
        let bounds = CGRect(x: 0, y: 0, width: plot.width + SocLoadChart.gutter, height: plot.height)
        let gapTop = SocLoadChart.laneHeight
        let gapBottom = gapTop + SocLoadChart.laneGap
        let gapCenter = (gapTop + gapBottom) / 2
        let crossing = [gapTop - 1, gapTop, gapCenter, gapBottom, gapBottom + 1]
        for y in crossing + Array(crossing.reversed()) {
            let point = CGPoint(x: 149, y: y)
            #expect(frame.contains(point))
            #expect(frame.snapIndex(at: point, bounds: bounds, visibleRect: bounds) == 1)
        }
        for (x, index) in [(CGFloat(99), 0), (100, 0), (101, 1), (201, 2)] {
            let point = CGPoint(x: x, y: gapCenter)
            #expect(frame.snapIndex(at: point, bounds: bounds, visibleRect: bounds) == index)
        }

        let gutter = CGPoint(x: plot.maxX + 1, y: gapCenter)
        #expect(!frame.contains(gutter))
        #expect(frame.snapIndex(at: gutter, bounds: bounds, visibleRect: bounds) == nil)
        #expect(frame.snapIndex(at: CGPoint(x: plot.maxX - 1, y: gapCenter), bounds: bounds, visibleRect: bounds) == 2)
        let axis = CGPoint(x: 149, y: plot.maxY + 1)
        #expect(!frame.contains(axis))
        #expect(frame.snapIndex(at: axis, bounds: bounds, visibleRect: bounds) == nil)
        let clipped = CGRect(x: 0, y: gapBottom, width: bounds.width, height: bounds.height - gapBottom)
        #expect(frame.snapIndex(at: CGPoint(x: 149, y: gapCenter), bounds: bounds, visibleRect: clipped) == nil)
    }

    // MARK: hover samples

    private static let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func series(cpu: [(Date, Double)], gpu: [(Date, Int?)]) -> SocChartSeries {
        SocChartModel.series(cpu: cpu, gpu: gpu, now: Self.t0, interval: 2)
    }

    @Test func hoverSamplesMergeBothSeriesByInstant() {
        let t = (0..<5).map { Self.t0.addingTimeInterval(Double($0 - 4) * 2) }
        let cpu = t.map { ($0, 10.0) }
        // GPU has a value at the first three instants and nil at the last two.
        let gpu: [(Date, Int?)] = [(t[0], 1), (t[1], 2), (t[2], 3), (t[3], nil), (t[4], nil)]
        let s = series(cpu: cpu, gpu: gpu).hoverSamples
        #expect(s.map(\.t) == t)
        #expect(s.map(\.gpu) == [1, 2, 3, nil, nil])
        #expect(s.allSatisfy { $0.cpu == 10 })
    }

    @Test func anInstantWithOnlyAGPUValueIsKept() {
        let t = (0..<4).map { Self.t0.addingTimeInterval(Double($0 - 3) * 2) }
        let s = series(cpu: [(t[0], 5), (t[2], 5), (t[3], 5)], gpu: [(t[1], 40), (t[2], 41)]).hoverSamples
        #expect(s.map(\.t) == [t[0], t[1], t[2], t[3]])
        #expect(s[1].cpu == nil && s[1].gpu == 40)
    }

    @Test func noHoverWhileCollectingOrUnavailable() {
        let t = Self.t0
        #expect(series(cpu: [(t, 5)], gpu: [(t, 5)]).hoverSamples.isEmpty)
        #expect(series(cpu: [], gpu: []).hoverSamples.isEmpty)
        let two = [t.addingTimeInterval(-2), t]
        #expect(series(cpu: [], gpu: two.map { ($0, nil) }).hoverSamples.isEmpty)
    }

    @Test func topCPUIndexIsTheFirstHighestCPUValue() {
        let t = Self.t0
        func sample(_ i: Int, _ v: Double?) -> SocChartSample { SocChartSample(t: t.addingTimeInterval(Double(i)), cpu: v, gpu: 1) }
        #expect(SocChartModel.topCPUIndex([sample(0, 10), sample(1, 40), sample(2, 40), sample(3, 20)]) == 1)
        #expect(SocChartModel.topCPUIndex([sample(0, nil), sample(1, 3)]) == 1)
        #expect(SocChartModel.topCPUIndex([sample(0, nil)]) == nil)
        #expect(SocChartModel.topCPUIndex([]) == nil)
    }
}

extension SerialTests {
    @Suite(.uiLanguage(.ru)) @MainActor struct SocChartTooltipTextTests {
        private func english(_ body: () -> Void) {
            let saved = L10nStore.shared.language
            defer { L10nStore.shared.language = saved }
            L10nStore.shared.language = .en
            body()
        }

        @Test func tooltipLinesUseOneDecimalForCPUAndWholeNumbersForGPU() {
            english {
                let t = Date(timeIntervalSince1970: 1_800_000_000)
                let x = SocChartModel.tooltipText(SocChartSample(t: t, cpu: 14.24, gpu: 22.6))
                #expect(x.cpu == "14.2%" && x.gpu == "23%")
                #expect(!x.cpuAbsent && !x.gpuAbsent)
                #expect(x.time.range(of: #"^\d\d:\d\d:\d\d$"#, options: .regularExpression) != nil)
            }
        }

        @Test func anAbsentSeriesReadsAsADash() {
            english {
                let t = Date(timeIntervalSince1970: 1_800_000_000)
                let x = SocChartModel.tooltipText(SocChartSample(t: t, cpu: 3, gpu: nil))
                #expect(x.gpu == "—" && x.gpuAbsent && !x.cpuAbsent)
                let y = SocChartModel.tooltipText(SocChartSample(t: t, cpu: nil, gpu: 0))
                #expect(y.cpu == "—" && y.cpuAbsent && y.gpu == "0%")
            }
        }

        @Test func russianUsesTheSpacedPercent() {
            let t = Date(timeIntervalSince1970: 1_800_000_000)
            let x = SocChartModel.tooltipText(SocChartSample(t: t, cpu: 14.2, gpu: 23))
            #expect(x.cpu == "14,2 %" && x.gpu == "23 %")   // the struct pins .ru
        }
    }
}
