// Tests/MoonportTests/BenchDisplayTests.swift
// BENCH-WINDOW-DISPLAY: -benchDisplay parsing and the window frame rule (pure), plus an opt-in live display check:
// MACDASH_LIVE=1 swift test --filter liveBenchDisplay
import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import Moonport

@Suite struct BenchDisplayTests {
    private let bench = BenchDisplay.benchBundleID

    @Test func parsesTheDisplayIDInTheBenchBundle() {
        #expect(BenchDisplay.requestedDisplayID(arguments: ["M", "-benchDisplay", "1"], bundleID: bench) == 1)
        #expect(BenchDisplay.requestedDisplayID(arguments: ["M", "-benchDisplay", "4294967295"], bundleID: bench) == UInt32.max)
    }

    @Test func ignoresOtherBundles() {
        #expect(BenchDisplay.requestedDisplayID(arguments: ["M", "-benchDisplay", "1"], bundleID: "app.moonport") == nil)
        #expect(BenchDisplay.requestedDisplayID(arguments: ["M", "-benchDisplay", "1"], bundleID: nil) == nil)
    }

    @Test func rejectsBadValues() {
        #expect(BenchDisplay.requestedDisplayID(arguments: ["M", "-benchDisplay"], bundleID: bench) == nil)
        for bad in ["0", "-3", "1x", "4294967296", ""] {
            #expect(BenchDisplay.requestedDisplayID(arguments: ["M", "-benchDisplay", bad], bundleID: bench) == nil, "value \(bad)")
        }
        #expect(BenchDisplay.requestedDisplayID(arguments: ["M", "-visualFixture", "1"], bundleID: bench) == nil)
    }

    @Test func firstFlagWins() {
        #expect(BenchDisplay.requestedDisplayID(arguments: ["M", "-benchDisplay", "2", "-benchDisplay", "3"], bundleID: bench) == 2)
    }

    @Test func frameInsetsAndClamps() {
        let size = CGSize(width: 1150, height: 780)
        #expect(BenchDisplay.frame(windowSize: size, visibleFrame: CGRect(x: 0, y: 0, width: 1280, height: 795))
                == CGRect(x: 24, y: 24, width: 1150, height: 747))
        #expect(BenchDisplay.frame(windowSize: size, visibleFrame: CGRect(x: 1280, y: -124, width: 1920, height: 1056))
                == CGRect(x: 1304, y: 128, width: 1150, height: 780))
    }

    @Test func frameFitsAtTheMinimumOnly() {
        let min = CGSize(width: 900, height: 620)
        #expect(BenchDisplay.frame(windowSize: min, visibleFrame: CGRect(x: 0, y: 0, width: 948, height: 668))
                == CGRect(x: 24, y: 24, width: 900, height: 620))
        #expect(BenchDisplay.frame(windowSize: min, visibleFrame: CGRect(x: 0, y: 0, width: 947, height: 668)) == nil)
        #expect(BenchDisplay.frame(windowSize: min, visibleFrame: CGRect(x: 0, y: 0, width: 948, height: 667)) == nil)
    }

    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACDASH_LIVE"] == "1"))
    func liveBenchDisplayScreens() {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        #expect(CGGetActiveDisplayList(16, &ids, &count) == .success)
        for id in ids.prefix(Int(count)) {
            let bounds = CGDisplayBounds(id)
            let screen = BenchDisplayPlacer.screen(for: id)
            print("liveBenchDisplay id=\(id) cgBounds=\(bounds) nsFrame=\(String(describing: screen?.frame)) visible=\(String(describing: screen?.visibleFrame)) main=\(id == CGMainDisplayID())")
            #expect(screen != nil, "a screen for display \(id)")
            guard let screen else { continue }
            #expect(screen.frame.size == bounds.size)
            if id == CGMainDisplayID() { #expect(screen.frame.origin == .zero) }
            let vis = screen.visibleFrame
            if let f = BenchDisplay.frame(windowSize: CGSize(width: 1150, height: 780), visibleFrame: vis) {
                #expect(vis.contains(f), "frame inside the visible frame")
            } else {
                #expect(vis.width < 948 || vis.height < 668, "nil only when the visible frame is under 948x668")
            }
        }
    }
}
