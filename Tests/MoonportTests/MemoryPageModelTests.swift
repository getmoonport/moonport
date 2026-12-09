// Tests/MoonportTests/MemoryPageModelTests.swift
// REDESIGN-MEMORY: swap-high rule, pressure mapping, Memory page state/texts/tones, Processes card texts.
import Foundation
import Testing
@testable import Moonport

private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
private let GiB: Int64 = 1 << 30

private func gib(_ x: Double) -> Int64 { Int64(x * Double(GiB)) }

private func memSnap(total: Int64 = 16 * GiB, active: Double = 6, wired: Double = 2.5, inactive: Double = 4.5,
                     speculative: Double = 0.3, free: Double = 1.2, compressor: Double = 1.0,
                     purgeable: Double = 0.2, fileBacked: Double = 3.0) -> MemSnapshot {
    MemSnapshot(total: total, pageSize: 16384, free: gib(free), active: gib(active), inactive: gib(inactive),
                speculative: gib(speculative), wired: gib(wired), compressor: gib(compressor),
                purgeable: gib(purgeable), fileBacked: gib(fileBacked))
}

private func memInput(mem: MemSnapshot? = memSnap(),
                      swap: SwapInfo? = SwapInfo(total: 2 * GiB, used: 512 << 20, free: 2 * GiB - (512 << 20)),
                      pressure: MemoryPressureLevel? = .normal, installed: Int64? = 16 * GiB,
                      block: BlockPhase? = nil, narrow: Bool = false) -> MemoryPageModel.Input {
    MemoryPageModel.Input(mem: mem, swap: swap, pressure: pressure, installedBytes: installed,
                          block: block ?? .ok(at: t0), intervalSeconds: 2, narrow: narrow)
}

@MainActor private func withLanguage(_ lang: AppLanguage, _ body: @MainActor () -> Void) {
    let saved = L10nStore.shared.language
    defer { L10nStore.shared.language = saved }
    L10nStore.shared.language = lang
    body()
}

extension SerialTests {
    @MainActor struct MemoryPageModelTests {
        /// C3 item 17: the page bar and the card read the header only; `make` carries the same texts.
        @Test func headerMatchesTheFullModel() {
            let failed = BlockPhase.failed(.timedOut, lastGoodAt: t0)
            let inputs: [MemoryPageModel.Input] = [memInput(), memInput(pressure: nil),
                                                   memInput(mem: nil, block: .loading(since: t0)), memInput(block: failed)]
            for input in inputs {
                let h = MemoryPageModel.header(input)
                let m = MemoryPageModel.make(input)
                #expect(h.phase == m.phase)
                #expect(h.tag == m.tag)
                #expect(h.tagText == m.tagText)
                #expect(h.sub == m.sub)
                #expect(h.subIsFailure == m.subIsFailure)
                #expect(h.usageCaption == m.usageCaption)
                #expect(h.compCaption == m.compCaption)
                #expect(h.failureNote == m.failureNote)
            }
        }

        @Test func pressureTone() {
            #expect(MemoryLoad.pressureTone(.normal) == .low)
            #expect(MemoryLoad.pressureTone(.warn) == .medium)
            #expect(MemoryLoad.pressureTone(.critical) == .high)
            #expect(MemoryLoad.pressureTone(nil) == nil)
        }

        @Test func otherBytes() {
            let m = MemoryPageModel.make(memInput())
            #expect(abs(m.segments[2].bytes - gib(1.5)) <= 1)
            let over = memSnap(total: 8 * GiB)   // six fields sum to 15.5 GiB > 8
            #expect(over.otherBytes == over.compressor)
        }

        @Test func live() {
            withLanguage(.en) {
                let m = MemoryPageModel.make(memInput())
                #expect(m.tag == .low)
                #expect(m.tagText == "Pressure: low")
                #expect(m.sub == "16 GB · updates every 2 s")
                #expect(m.usageCaption == "16 GB total · live snapshot")
                #expect(m.compCaption == "16 GB · by page type")
                #expect(m.heroValue == "9.5 GB")
                #expect(m.heroNote == "of 16 GB · 59%")
                #expect(m.heroTone == .accent)
                #expect(m.tiles.map(\.value) == ["1 GB", "204.8 MB", "512 MB", "3 GB"])
                #expect(m.tiles[2].note == "25% of 2 GB")
                #expect(m.tiles[2].amber == false)
                #expect(m.segments.map(\.value) == ["6 GB", "2.5 GB", "1.5 GB", "4.5 GB", "307.2 MB", "1.2 GB"])
                #expect(m.segments[0].share == "38%")
                #expect(m.segments[0].listFraction == 1)
                #expect(!m.showsWait)
                #expect(m.failureNote == nil)
            }
        }

        @Test func pressureLevels() {
            withLanguage(.en) {
                let w = MemoryPageModel.make(memInput(pressure: .warn))
                #expect(w.tag == .medium && w.heroTone == .amber)
                let c = MemoryPageModel.make(memInput(pressure: .critical))
                #expect(c.tag == .high && c.heroTone == .hot)
                let n = MemoryPageModel.make(memInput(pressure: nil))
                #expect(n.tag == .unknown && n.tagText == "Pressure: unknown" && n.heroTone == .accent)
            }
        }

        @Test func swapTileNeverAmber() {
            withLanguage(.en) {
                let s = SwapInfo(total: 8 * GiB, used: gib(5.2), free: 8 * GiB - gib(5.2))
                let t = MemoryPageModel.make(memInput(swap: s)).tiles[2]
                #expect(t.value == "5.2 GB")
                #expect(t.note == "65% of 8 GB")
                #expect(!t.amber, "D3: the swap tile is never amber")
            }
        }

        @Test func swapEdge() {
            withLanguage(.en) {
                let none = MemoryPageModel.make(memInput(swap: nil)).tiles[2]
                #expect(none.value == "—" && none.dimmed)
                let zero = MemoryPageModel.make(memInput(swap: SwapInfo(total: 0, used: 0, free: 0))).tiles[2]
                #expect(zero.value == "0 B" && zero.note == nil)
            }
        }

        /// C1 items 1 + 7: synthetic samples that used to trap (unchecked sums, `Int(Double)` out of range) now give the
        /// `.invalid(.overflow)` projection and dashes, and the bar's phase follows the projection.
        @Test func overflowingSamplesDoNotTrap() {
            withLanguage(.en) {
                let huge = Int64.max
                let overflowing = MemSnapshot(total: 16 * GiB, pageSize: 16384, free: huge, active: huge, inactive: huge,
                                              speculative: huge, wired: huge, compressor: huge, purgeable: huge,
                                              fileBacked: huge)
                let p = MemoryOverviewProjection.make(mem: overflowing, swap: nil, pressure: .normal,
                                                      installedBytes: 16 * GiB, block: .ok(at: t0))
                #expect(p.readings?.partition == .invalid(.overflow))
                let m = MemoryPageModel.make(memInput(mem: overflowing, swap: SwapInfo(total: 1, used: huge, free: 0)))
                #expect(m.tag == .low)
                #expect(m.heroValue == "—" && m.heroNote == "of 16 GB · —")
                #expect(m.tiles[2].note?.contains("—") == true)
                // total 1 with 2^62 used: the percent is out of Int range.
                let tiny = MemSnapshot(total: 1, pageSize: 16384, free: 0, active: 1 << 62, inactive: 0, speculative: 0,
                                       wired: 0, compressor: 0, purgeable: 0, fileBacked: 0)
                let t = MemoryPageModel.make(memInput(mem: tiny))
                #expect(t.heroNote.hasSuffix("—") && t.segments[0].share == "—")
                #expect(MemoryOverviewProjection.make(mem: tiny, swap: nil, pressure: .normal, installedBytes: nil,
                                                      block: .ok(at: t0)).readings?.partition == .invalid(.exceedsTotal))
            }
        }

        /// C1 item 7: a sample with total <= 0 is `.live` in the projection, so the bar shows the pressure tag too.
        @Test func nonpositiveTotalIsLiveLikeTheProjection() {
            let m = MemoryPageModel.make(memInput(mem: memSnap(total: 0)))
            #expect(m.phase == .live && m.tag == .low && !m.showsWait)
            #expect(m.heroValue == "—")
        }

        @Test func loading() {
            withLanguage(.en) {
                let m = MemoryPageModel.make(memInput(block: .loading(since: t0)))
                #expect(m.showsWait && m.tag == .loading)
                #expect(m.tagText == "Collecting data…")
                #expect(m.sub == "16 GB · collecting data…")
                let n = MemoryPageModel.make(memInput(mem: nil))
                #expect(n.showsWait && n.tag == .loading)
            }
        }

        @Test func failed() {
            withLanguage(.en) {
                let stale = L.commonLastData(CPUPageModel.hhmmss(t0))
                let m = MemoryPageModel.make(memInput(block: .failed(.timedOut, lastGoodAt: t0)))
                #expect(m.tag == .failed && m.tagText == "Read failed" && m.subIsFailure)
                #expect(m.sub == "16 GB · last data — " + CPUPageModel.hhmmss(t0))
                #expect(m.usageCaption == stale && m.compCaption == stale)
                #expect(m.failureNote == "Couldn’t read memory statistics: no response within 5 s. The app keeps trying automatically.")
                #expect(m.heroValue == "—" && m.heroNote == "No current reading" && m.heroTone == .neutral)
                #expect(m.tiles.allSatisfy { $0.value == "—" && $0.dimmed })
                #expect(m.segments.allSatisfy { $0.value == "—" && $0.share == "" && $0.barFraction == 0 && $0.listFraction == 0 })
                let n = MemoryPageModel.make(memInput(block: .failed(.noReading, lastGoodAt: nil)))
                #expect(n.failureNote == "Couldn’t read memory statistics: the system returned no data. The app keeps trying automatically.")
                #expect(n.sub == "16 GB")
                #expect(n.usageCaption == "16 GB total · live snapshot" && n.compCaption == "16 GB · by page type")
                for text in [m.failureNote, n.failureNote, m.sub, n.sub] { #expect(!(text ?? "").contains("vm_stat")) }
            }
        }

        @Test func narrowLabel() {
            withLanguage(.en) {
                #expect(MemoryPageModel.make(memInput(narrow: true)).segments[2].label == "Other")
                #expect(MemoryPageModel.make(memInput(narrow: false)).segments[2].label == "Other (incl. compressed)")
            }
        }

        @Test func russian() {
            withLanguage(.ru) {
                let m = MemoryPageModel.make(memInput())
                #expect(m.sub == "16 ГБ · обновляется каждые 2 с")
                #expect(m.heroNote == "из 16 ГБ · 59 %")
                #expect(m.segments[1].value == "2,5 ГБ")
                #expect(m.tagText == "Давление: низкое")
                #expect(m.tiles[2].note == "25 % из 2 ГБ")
                #expect(MemoryPageModel.procsCaption(processCount: 412) == "топ-8 · 412 процессов")
            }
        }

        @Test func procs() {
            withLanguage(.en) {
                #expect(MemoryPageModel.procsCaption(processCount: 412) == "top 8 · 412 processes")
                #expect(MemoryPageModel.procsCaption(processCount: 1) == "top 8 · 1 process")
                #expect(MemoryPageModel.procsCaption(processCount: nil) == "top 8")
            }
        }
    }
}
