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

    @Test func tooltipRetainsItsSideAcrossTheMidpoint() {
        let start = SocChartHoverPlacement.tooltipOrigin(x: 250, markerYs: [110], plot: plot)
        #expect(start.side == .right && start.point == CGPoint(x: 262, y: 70))
        let crossed = SocChartHoverPlacement.tooltipOrigin(x: 600, markerYs: [20], plot: plot, side: start.side)
        #expect(crossed.side == .right && crossed.point == CGPoint(x: 612, y: 0))
        let edge = SocChartHoverPlacement.tooltipOrigin(x: 910, markerYs: [160], plot: plot, side: crossed.side)
        #expect(edge.side == .left && edge.point == CGPoint(x: 730, y: 80))
    }

    @Test func tooltipStaysInAPlotNarrowerThanTheBox() {
        let narrow = CGRect(x: 20, y: 10, width: 100, height: 87)
        let reading = SocChartHoverPlacement.tooltipOrigin(x: 90, markerYs: [], plot: narrow, side: .left)
        #expect(reading.point.x == narrow.minX)
        #expect((narrow.minY...(narrow.maxY - 80)).contains(reading.point.y))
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
