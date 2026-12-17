// Tests/MoonportTests/SocChartLayoutTests.swift
// CPU-CHART-LEAK: the plot rectangle and the hover view's size must hold across a resize sequence, widen then narrow.

import Testing
import SwiftUI
import AppKit
@testable import Moonport

extension SerialTests {
    @MainActor struct SocChartLayoutTests {
        private func hoverView(in v: NSView) -> SocChartHoverView? {
            if let h = v as? SocChartHoverView { return h }
            for s in v.subviews { if let h = hoverView(in: s) { return h } }
            return nil
        }

        @Test func markedPointsRetainIsolatedSamplesAndEndAtLatestReading() {
            let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
            let readings: [(t: Date, v: Double?)] = [
                (now.addingTimeInterval(-14), 15), (now.addingTimeInterval(-12), 18),
                (now.addingTimeInterval(-10), nil), (now.addingTimeInterval(-8), 20),
                (now.addingTimeInterval(-6), nil), (now.addingTimeInterval(-4), 22),
                (now.addingTimeInterval(-2), 24), (now, nil)
            ]
            let segments = SocChartModel.segments(readings, maxGap: 5, prefix: "cpu")
            #expect(SocLoadChart.markedPoints(in: segments).map(\.v) == [20, 24])
            #expect(SocLoadChart.markedPoints(in: []).isEmpty)
        }

        @Test(arguments: [0.0, 0.4, 1.0, 0.2] as [CGFloat])
        func foldOccupiesItsProgressOfTheIntrinsicHeight(progress: CGFloat) {
            let host = NSHostingView(rootView: VStack(spacing: 0) {
                SocFoldLayout(progress: progress) { Color.clear.frame(width: 80, height: 100) }
                Color.clear.frame(width: 80, height: 40)
            })
            #expect(host.fittingSize == CGSize(width: 80, height: 40 + 100 * progress))
        }

        @Test func plotAndHoverViewHoldAcrossAResizeSequence() throws {
            _ = NSApplication.shared
            let hoverHeight: CGFloat = SocLoadChart.plotHeight
            let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
            let times = stride(from: 118.0, through: 0, by: -2).map { now.addingTimeInterval(-$0) }
            let series = SocChartModel.series(cpu: times.map { ($0, 40.0) }, gpu: times.map { ($0, Optional(20)) },
                                              now: now, interval: 2)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1094, height: SocLoadChart.bodyHeight),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: SocLoadChart(series: series))
            hosting.sizingOptions = []
            window.contentView = hosting
            defer { window.contentView = nil; window.close() }
            var originalOverlay: SocChartHoverView?
            let pinned = try #require(series.hoverSamples.last)

            for (index, width) in ([1094.0, 844, 1744, 844, 1094] as [CGFloat]).enumerated() {
                hosting.rootView = SocLoadChart(series: series, mode: index.isMultiple(of: 2) ? .separate : .together)
                window.setContentSize(NSSize(width: width, height: SocLoadChart.bodyHeight))
                hosting.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.4))
                hosting.layoutSubtreeIfNeeded()

                let h = try #require(hoverView(in: hosting), "hover view mounted at width \(width)")
                if let originalOverlay {
                    #expect(h === originalOverlay, "mode changes reuse the overlay")
                } else {
                    originalOverlay = h
                    #expect(h.accessibilityPerformPress())
                }
                #expect(h.pinnedSample == pinned, "mode and resize preserve the inspected timestamp")
                let plot = try #require(h.plotRect, "plot rect known at width \(width)")
                #expect(abs(plot.minX) < 0.5, "plot starts at the leading edge, width \(width)")
                #expect(abs(plot.maxX - (width - SocLoadChart.gutter)) < 0.5, "plot ends at the gutter, width \(width)")
                #expect(abs(plot.minY) < 0.5, "plot starts at the top, width \(width)")
                #expect(abs(plot.height - SocLoadChart.plotHeight) < 0.5, "plot height, width \(width)")
                #expect(abs(h.frame.height - hoverHeight) < 0.5, "hover view height, width \(width)")
                #expect(abs(h.visibleRect.intersection(h.bounds).height - hoverHeight) < 0.5,
                        "inspection stays inside the plot at width \(width)")
            }
        }
    }
}
