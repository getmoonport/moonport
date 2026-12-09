// Tests/MoonportTests/MemoryProjectionTests.swift
// MEMORY-PAGE-DESIGN S1: exact readings, partition validity, swap, phases and the v34 strings.
import Foundation
import Testing
@testable import Moonport

private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
private let GiB: Int64 = 1 << 30
private func gib(_ x: Double) -> Int64 { Int64(x * Double(GiB)) }

private func snap(total: Int64 = 16 * GiB, active: Double = 6, wired: Double = 2.5, inactive: Double = 4.5,
                  speculative: Double = 0.3, free: Double = 1.2, compressor: Double = 1.0,
                  purgeable: Double = 0.2, fileBacked: Double = 3.0) -> MemSnapshot {
    MemSnapshot(total: total, pageSize: 16384, free: gib(free), active: gib(active), inactive: gib(inactive),
                speculative: gib(speculative), wired: gib(wired), compressor: gib(compressor),
                purgeable: gib(purgeable), fileBacked: gib(fileBacked))
}

@MainActor private func withLanguage(_ lang: AppLanguage, _ body: @MainActor () -> Void) {
    let saved = L10nStore.shared.language
    defer { L10nStore.shared.language = saved }
    L10nStore.shared.language = lang
    body()
}

private func readings(_ m: MemSnapshot, swap: SwapInfo? = nil) -> MemoryReadings {
    MemoryReadings.make(mem: m, swap: swap)
}
private func part(_ r: MemoryReadings, _ k: MemorySegmentKey) -> MemoryReading {
    r.parts.first { $0.key == k }!.reading
}

extension SerialTests {
    @MainActor struct MemoryProjectionTests {
        /// C2 item 1: `free_count` includes the speculative pages (xnu host.c `vm_stats()`).
        @Test func collectorSplitsSpeculativeOutOfFree() {
            var vm = vm_statistics64_data_t()
            vm.free_count = 1000; vm.speculative_count = 300
            let c = LiveCollector.disjointFreeCounters(vm)
            #expect(c.free == 700 && c.speculative == 300)
            vm.free_count = 200; vm.speculative_count = 300
            let low = LiveCollector.disjointFreeCounters(vm)
            #expect(low.free == 0 && low.speculative == 300)
        }

        @Test func normalPartitionExact() {
            let m = VisualFixture.MemoryCanvas.composition(.normal)
            let r = readings(m)
            #expect(r.partition == .valid)
            #expect(r.parts.map(\.key) == MemorySegmentKey.allCases)
            let sum = r.parts.compactMap(\.reading.bytes).reduce(0, +)
            #expect(sum == m.total)
            #expect(part(r, .other).bytes == m.total - (m.active + m.wired + m.inactive + m.speculative + m.free))
            let fr = r.parts.compactMap(\.reading.fraction).reduce(0, +)
            #expect(abs(fr - 1) < 1e-9)
        }

        @Test func zeroAndHalfValid() {
            let r = readings(VisualFixture.MemoryCanvas.composition(.zeroAndHalf))
            #expect(r.partition == .valid)
            #expect(part(r, .speculative) == MemoryReading(bytes: 0, fraction: 0))
            #expect((part(r, .active).fraction ?? 0) > 0.5)
        }

        @Test func mismatchInvalidKeepsValues() {
            let r = readings(VisualFixture.MemoryCanvas.composition(.mismatch))
            #expect(r.partition == .invalid(.exceedsTotal))
            #expect(r.parts.allSatisfy { $0.reading.bytes != nil && $0.reading.fraction != nil })
            #expect(part(r, .other).bytes == gib(1.4))
            #expect(r.used.bytes == gib(8.8) + gib(2.2) + gib(1.4))
        }

        @Test func negativeCounter() {
            var m = snap(); m.free = -1
            var r = readings(m)
            #expect(r.partition == .invalid(.negativeCounter))
            #expect(part(r, .free) == .unavailable)
            #expect(part(r, .other) == .unavailable)
            #expect(part(r, .active).bytes != nil)
            #expect(r.used.bytes != nil)
            m = snap(); m.compressor = -1
            r = readings(m)
            #expect(r.used == .unavailable)
            #expect(r.compressed == .unavailable)
            #expect(part(r, .other) == .unavailable)
            #expect(part(r, .active).bytes != nil)
        }

        @Test func overflowUnavailable() {
            var m = snap(); m.active = Int64.max - 10; m.wired = 100
            let r = readings(m)
            #expect(r.used == .unavailable)
            #expect(r.partition == .invalid(.overflow))
            #expect(part(r, .active).bytes == Int64.max - 10)
        }

        @Test func nonpositiveTotal() {
            for total in [Int64(0), -1] {
                let p = MemoryOverviewProjection.make(mem: snap(total: total), swap: nil, pressure: .normal,
                                                      installedBytes: nil, block: .ok(at: t0))
                #expect(p.phase == .live)
                let r = p.readings!
                #expect(r.total == nil)
                #expect(r.partition == .invalid(.nonpositiveTotal))
                #expect(r.used.fraction == nil && r.used.bytes != nil)
                #expect(r.parts.allSatisfy { $0.reading.fraction == nil })
                #expect(r.compressed.fraction == nil && r.purgeable.fraction == nil && r.fileCache.fraction == nil)
                #expect(part(r, .other) == .unavailable)
                #expect(part(r, .active).bytes != nil)
            }
        }

        @Test func largeTotals() {
            for (t, text) in [(Int64(24), "24 GB"), (96, "96 GB"), (128, "128 GB")] {
                let k = Double(t) / 16
                let m = snap(total: t * GiB, active: 6 * k, wired: 2.5 * k, inactive: 4.5 * k, speculative: 0.3 * k,
                             free: 1.2 * k, compressor: 1.0 * k)
                let r = readings(m)
                #expect(r.partition == .valid)
                #expect(r.parts.compactMap(\.reading.bytes).reduce(0, +) == m.total)
                withLanguage(.en) { #expect(fmtBytes(m.total) == text) }
            }
        }

        @Test func scalarsOverlap() {
            let r = readings(snap())
            let total = Double(16 * GiB)
            #expect(r.compressed.fraction == Double(gib(1.0)) / total)
            #expect(r.purgeable.fraction == Double(gib(0.2)) / total)
            #expect(r.fileCache.fraction == Double(gib(3.0)) / total)
            let all = r.parts.compactMap(\.reading.bytes).reduce(0, +)
                + (r.compressed.bytes ?? 0) + (r.purgeable.bytes ?? 0) + (r.fileCache.bytes ?? 0)
            #expect(all > 16 * GiB)
            #expect(r.partition == .valid)
        }

        @Test func swapReadings() {
            let m = snap()
            #expect(readings(m, swap: nil).swap == MemorySwapReading(used: nil, capacity: nil, fraction: nil))
            #expect(readings(m, swap: SwapInfo(total: 2 * GiB, used: 512 << 20, free: 0)).swap.fraction == 0.25)
            #expect(readings(m, swap: SwapInfo(total: 0, used: 0, free: 0)).swap
                    == MemorySwapReading(used: 0, capacity: 0, fraction: nil))
            #expect(readings(m, swap: SwapInfo(total: 0, used: 100 << 20, free: 0)).swap
                    == MemorySwapReading(used: 100 << 20, capacity: 0, fraction: nil))
            let neg = readings(m, swap: SwapInfo(total: GiB, used: -1, free: 0)).swap
            #expect(neg.used == nil && neg.fraction == nil)
        }

        @Test func pressureIsCategorical() {
            var seen: [MemoryReadings?] = []
            for (level, tone) in [(MemoryPressureLevel.normal, MemoryPressureTone.low), (.warn, .medium), (.critical, .high)] {
                let p = MemoryOverviewProjection.make(mem: snap(), swap: nil, pressure: level, installedBytes: nil, block: .ok(at: t0))
                #expect(p.pressure == MemoryLoad.pressureTone(level) && p.pressure == tone)
                seen.append(p.readings)
            }
            let n = MemoryOverviewProjection.make(mem: snap(), swap: nil, pressure: nil, installedBytes: nil, block: .ok(at: t0))
            #expect(n.pressure == nil && n.readings != nil)
            seen.append(n.readings)
            #expect(seen.allSatisfy { $0 == seen[0] })
        }

        @Test func phases() {
            let installed: Int64? = 16 * GiB
            func make(_ mem: MemSnapshot?, _ b: BlockPhase) -> MemoryOverviewProjection {
                MemoryOverviewProjection.make(mem: mem, swap: nil, pressure: .normal, installedBytes: installed, block: b)
            }
            let a = make(snap(), .loading(since: t0))
            #expect(a.phase == .loading && a.readings == nil)
            let b = make(nil, .ok(at: t0))
            #expect(b.phase == .loading && b.readings == nil)
            let c = make(snap(), .failed(.timedOut, lastGoodAt: t0))
            #expect(c.phase == .failed(.timedOut, lastGoodAt: t0) && c.readings == nil)
            let d = make(nil, .failed(.noReading, lastGoodAt: nil))
            #expect(d.phase == .failed(.noReading, lastGoodAt: nil) && d.readings == nil)
            #expect([a, b, c, d].allSatisfy { $0.installedBytes == installed })
            #expect(make(snap(), .ok(at: t0)).phase == .live)
        }

        @Test func percentTextLocales() {
            let inputs: [Double?] = [0.59375, 0, 0.005, nil, .nan, 1e300]
            withLanguage(.en) {
                #expect(inputs.map { MemoryOverviewProjection.percentText($0) } == ["59%", "0%", "1%", "—", "—", "—"])
            }
            withLanguage(.ru) { #expect(MemoryOverviewProjection.percentText(0.59375) == "59 %") }
        }

        @Test func bytesTextLocales() {
            let r = readings(snap())
            withLanguage(.en) {
                #expect(r.parts.map { fmtBytes($0.reading.bytes ?? 0) } == ["6 GB", "2.5 GB", "1.5 GB", "4.5 GB", "307.2 MB", "1.2 GB"])
            }
            withLanguage(.ru) {
                #expect(fmtBytes(part(r, .wired).bytes ?? 0) == "2,5 ГБ")
                #expect(fmtBytes(part(r, .speculative).bytes ?? 0) == "307,2 МБ")
            }
        }

        @Test func canvasStringsNoSemicolon() {
            func all<S: MemoryStrings>(_ s: S) -> [String] {
                [s.memOverviewTitle, s.memPressureTitle, s.memPressureLow, s.memPressureMedium, s.memPressureHigh,
                 s.memPressureUnknown, s.memPressureNoteLow, s.memPressureNoteMedium, s.memPressureNoteHigh,
                 s.memPressureNoteUnknown, s.memPressureA11y("w"), s.memUsedA11y("5%"), s.memGraphModeA11y,
                 s.memGraphRing, s.memGraphSpectrum, s.memRingOrder, s.memSpectrumCaption, s.memTotalMemory,
                 s.memInspectDefault, s.memTypesCount("16 GB"), s.memExploreHint, s.memPinned,
                 s.memPartA11y("a", "b", "c"), s.memPinHintA11y, s.memSelectedA11y("a", "b", "c", "d"), s.memSelectionCleared,
                 s.memCompInvalid, s.memCategoryNoteActive, s.memCategoryNoteWired, s.memCategoryNoteOther,
                 s.memCategoryNoteInactive, s.memCategoryNoteSpeculative, s.memCategoryNoteFree, s.memAuxTitle,
                 s.memAuxScale("16 GB", "2 GB"), s.memAuxScaleRAMOnly("16 GB"), s.memAuxNote,
                 s.memAuxRailA11y("a", "b", "c"), s.memRankColProcess, s.memRankColScale, s.memRankColCPU,
                 s.memRankColMemory, s.memRankCPUA11y("1%"), s.memRankRowA11y(1, "n", "m", "c"), s.memRankEmpty]
            }
            for s in all(StringsEN()) + all(StringsRU()) {
                #expect(!s.isEmpty)
                #expect(!s.contains(";"), "\(s)")
            }
            #expect(StringsEN().memCompInvalid == "Memory categories do not reconcile with physical memory. Chart unavailable.")
            #expect(StringsRU().memCompInvalid == "Состав памяти не сходится с физическим объёмом. Диаграмма недоступна.")
            #expect(StringsEN().memRankEmpty == "No process readings available.")
            #expect(StringsRU().memRankEmpty == "Нет данных о процессах.")
            #expect(StringsEN().memCategoryNoteWired == "Held by macOS kernel and drivers. It cannot be swapped out.")
            #expect(StringsRU().memCategoryNoteWired == "Занята ядром macOS и драйверами. Не выгружается в swap.")
            #expect(StringsEN().memAuxScale("16 GB", "2 GB") == "Scales: 16 GB RAM. Swap: 2 GB currently allocated.")
            #expect(StringsRU().memAuxScale("16 ГБ", "2 ГБ") == "Шкалы от 16 ГБ RAM. Своп — от 2 ГБ выделенного объёма.")
        }
    }
}
