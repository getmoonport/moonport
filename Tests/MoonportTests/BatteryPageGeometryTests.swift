// Tests/MoonportTests/BatteryPageGeometryTests.swift
// BATTERY-PAGE-DESIGN D11/D12: the width-dependent metrics of the Battery page and the weighted column solver.
import CoreGraphics
import Testing
@testable import Moonport

struct BatteryPageGeometryTests {
    private func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.01 }

    @Test func metricsAtTheFourWidths() {
        let m = [900, 1000, 1150, 1280].map { BatteryPageMetrics(windowWidth: CGFloat($0)) }
        let charge = m.map(\.chargeFont), gap = m.map(\.capacityColumnGap), pd = m.map(\.pdSpacing)
        let life = m.map(\.lifeInset), narrow = m.map(\.passportNarrow)
        #expect(zip(charge, [39.6, 44, 44, 44]).allSatisfy { near($0, CGFloat($1)) })
        #expect(zip(gap, [20.7, 23, 26.45, 28]).allSatisfy { near($0, CGFloat($1)) })
        #expect(zip(pd, [2, 4.8, 9, 12]).allSatisfy { near($0, CGFloat($1)) })
        #expect(zip(life, [18, 20, 23, 24]).allSatisfy { near($0, CGFloat($1)) })
        #expect(narrow == [true, false, false, false])
        #expect(near(m[0].passportTitlePad, 14.85) && near(m[3].passportTitlePad, 20))
    }

    @Test func staleInspectionIndexIsNoSelection() {
        #expect(BatteryHistoryChart.validIndex(nil, count: 4) == nil)
        #expect(BatteryHistoryChart.validIndex(3, count: 4) == 3)
        #expect(BatteryHistoryChart.validIndex(3, count: 2) == nil)   // history shrank under the selection
        #expect(BatteryHistoryChart.validIndex(0, count: 0) == nil)
        #expect(BatteryHistoryChart.validIndex(-1, count: 4) == nil)
    }

    @Test func weightsOnly() {
        let w = BatteryColumns.widths(available: 320, spacing: 10, columns: [.fraction(weight: 1, min: 0), .fraction(weight: 3, min: 0)])
        #expect(w.count == 2 && near(w[0], 77.5) && near(w[1], 232.5))
    }

    @Test func minimumPinsAColumn() {
        // 1:1 of 200 would give 100 each; the first needs 150, so the second takes the rest.
        let w = BatteryColumns.widths(available: 210, spacing: 10, columns: [.fraction(weight: 1, min: 150), .fraction(weight: 1, min: 0)])
        #expect(near(w[0], 150) && near(w[1], 50))
    }

    @Test func intrinsicColumnTakesItsIdealWidth() {
        let w = BatteryColumns.widths(available: 400, spacing: 20, columns: [.intrinsic(ideal: 80), .fraction(weight: 1, min: 0), .fraction(weight: 1, min: 0)])
        #expect(near(w[0], 80) && near(w[1], 140) && near(w[2], 140))
    }

    @Test func capacityRow() {
        let w = BatteryColumns.widths(available: 800, spacing: 18.4,
                                       columns: [.fraction(weight: 1, min: 120), .fraction(weight: 4.5, min: 0), .fraction(weight: 1, min: 136)])
        #expect(w.count == 3 && near(w[0], 120) && near(w[1], 507.2) && near(w[2], 136))
        #expect(near(w.reduce(0, +) + 2 * 18.4, 800))
    }

    /// BATTERY-PD-ROW: every profile in one row — the budget counts all of them, slots never go below the design width.
    @Test func pdRowBudgetCountsAllProfiles() {
        #expect(near(BatteryPDRow.slot(widestText: 20), 42))      // short strings keep the design's 42 pt
        #expect(near(BatteryPDRow.slot(widestText: 36), 45))      // a wide "3.25 A" widens every slot
        #expect(near(BatteryPDRow.rowWidth(count: 1, slot: 42, spacing: 2), 42))
        #expect(near(BatteryPDRow.columnMinimum(count: 5, slot: 42, label: 38, spacing: 2, columnPad: 15), 307))
        #expect(near(BatteryPDRow.columnMinimum(count: 6, slot: 42, label: 38, spacing: 2, columnPad: 15), 351))
        // 6 profiles with a 44 pt slot fit the 900 pt window: card 844, board padding 2 x 16, a 16 pt legacy scrollbar,
        // the two left columns' minimums 250 + 145 (BatteryBoard.columns) and two 16 pt column gaps.
        let pd = BatteryPageMetrics(windowWidth: 900).pdSpacing
        let third = BatteryPDRow.columnMinimum(count: 6, slot: 44, label: 40, spacing: pd, columnPad: 15)
        #expect(250 + 145 + 2 * 16 + third <= 844 - 32 - 16)
    }
}
