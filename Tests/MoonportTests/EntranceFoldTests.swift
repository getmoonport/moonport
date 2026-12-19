// EntranceFoldTests.swift
// ENTRANCE-GPU-COST A2: the pure fold rule.

import CoreGraphics
import Testing
@testable import Moonport

struct EntranceFoldTests {
    @Test func belowWhenTopAtOrPastVisibleHeight() {
        #expect(EntranceFold.startsBelowFold(minY: 800, visibleHeight: 733))
        #expect(EntranceFold.startsBelowFold(minY: 733, visibleHeight: 733))
    }

    @Test func notBelowWhenTopInsideViewport() {
        #expect(!EntranceFold.startsBelowFold(minY: 732.5, visibleHeight: 733))
        #expect(!EntranceFold.startsBelowFold(minY: 0, visibleHeight: 733))
        #expect(!EntranceFold.startsBelowFold(minY: -50, visibleHeight: 733))
    }

    @Test func notBelowOutsideAScrollView() {
        #expect(!EntranceFold.startsBelowFold(minY: 800, visibleHeight: nil))
    }

    @Test func notBelowForDegenerateHeights() {
        #expect(!EntranceFold.startsBelowFold(minY: 10, visibleHeight: 0))
        #expect(!EntranceFold.startsBelowFold(minY: 10, visibleHeight: -1))
        #expect(!EntranceFold.startsBelowFold(minY: 10, visibleHeight: .infinity))
        #expect(!EntranceFold.startsBelowFold(minY: 10, visibleHeight: .nan))
        #expect(!EntranceFold.startsBelowFold(minY: .nan, visibleHeight: 733))
        #expect(!EntranceFold.startsBelowFold(minY: .infinity, visibleHeight: 733))
    }
}
