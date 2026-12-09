// Tests/MoonportTests/MemoryRankingTests.swift
// MEMORY-PAGE-DESIGN S1: Memory page ranking projection, canvas process ticks, `processesSampled`.
import Foundation
import Testing
@testable import Moonport

private let GiB: Int64 = 1 << 30

private func entry(_ name: String, _ mem: Int64?, cpu: Double? = 1, pid: Int32? = nil) -> ProcEntry {
    ProcEntry(rank: 0, name: name, cpu: cpu, memBytes: mem, pid: pid)
}
private func rows(_ r: MemoryRanking) -> [MemoryRankRow] {
    if case .rows(let x) = r { return x }
    return []
}
private func rank(_ e: [ProcEntry]) -> [MemoryRankRow] { rows(MemoryRanking.make(entries: e, sampled: true)) }

@MainActor private func withLanguage(_ lang: AppLanguage, _ body: @MainActor () -> Void) {
    let saved = L10nStore.shared.language
    defer { L10nStore.shared.language = saved }
    L10nStore.shared.language = lang
    body()
}

extension SerialTests {
    @MainActor struct MemoryRankingTests {
        @Test func ordersByMemoryUnknownLast() {
            let r = rank([entry("a", GiB, pid: 1), entry("b", nil, pid: 2), entry("c", 3 * GiB, pid: 3), entry("d", 0, pid: 4)])
            #expect(r.map(\.name) == ["c", "a", "d", "b"])
            #expect(r.map(\.rank) == [1, 2, 3, 4])
        }

        @Test func tiesKeepInputOrder() {
            let x = entry("x", GiB, pid: 1), y = entry("y", GiB, pid: 2)
            #expect(rank([x, y]).map(\.name) == ["x", "y"])
            #expect(rank([y, x]).map(\.name) == ["y", "x"])
        }

        @Test func topEight() {
            let e = (0..<10).map { entry("p\($0)", Int64($0) * GiB, pid: Int32($0 + 1)) }
            let r = rank(e)
            #expect(r.count == 8)
            #expect(r.map(\.name) == (2...9).reversed().map { "p\($0)" })
        }

        @Test func railFractions() {
            let r = rank([entry("a", 4 * GiB, pid: 1), entry("b", GiB, pid: 2), entry("z", 0, pid: 3), entry("n", nil, pid: 4)])
            #expect(r.map(\.railFraction) == [1, 0.25, 0, nil])
            let zeros = rank([entry("a", 0, pid: 1), entry("b", 0, pid: 2)])
            #expect(zeros.map(\.railFraction) == [0, 0])
            let neg = rank([entry("a", GiB, pid: 1), entry("b", -5, pid: 2)])
            #expect(neg[1].memBytes == nil && neg[1].railFraction == nil)
        }

        @Test func cpuOver100() {
            let r = rank([entry("big", 5 * GiB, cpu: 1, pid: 1), entry("small", GiB, cpu: 245.5, pid: 2)])
            #expect(r.map(\.name) == ["big", "small"])
            #expect(r[1].cpu == 245.5)
            withLanguage(.en) { #expect(MemoryRanking.cpuText(245.5) == "245.5%"); #expect(MemoryRanking.cpuText(nil) == "—") }
            withLanguage(.ru) { #expect(MemoryRanking.cpuText(245.5) == "245,5 %") }
        }

        @Test func stableIDsAcrossRerank() {
            let ticks = VisualFixture.MemoryCanvas.processTicks
            let a = rank(ticks[0]), b = rank(ticks[1])
            #expect(Set(a.map(\.id)) == Set(b.map(\.id)))
            #expect(a.first { $0.name == "Xcode" }?.id == "p103" && b.first { $0.name == "Xcode" }?.id == "p103")
            #expect(a[0].name == "Xcode" && a[1].name == "Safari")
            #expect(b[0].name == "Safari" && b[1].name == "Xcode")
            let noPid = rank([entry("A", GiB, pid: nil)])
            #expect(noPid[0].id == ProcEntry(rank: 0, name: "A", cpu: 1, memBytes: GiB, pid: nil).id)
        }

        @Test func pendingEmptyPartial() {
            #expect(MemoryRanking.make(entries: [], sampled: false) == .pending)
            #expect(MemoryRanking.make(entries: [], sampled: true) == .empty)
            let r = rank(VisualFixture.MemoryCanvas.partial)
            #expect(r.last?.name == "Terminal" && r.last?.memBytes == nil)
            #expect(r.first { $0.name == "WindowServer" }?.cpu == nil)
        }

        @Test func shortList() {
            #expect(rank(VisualFixture.MemoryCanvas.short).count == 3)
        }

        @Test func longNamePassesThrough() {
            let name = String(repeating: "n", count: 200)
            #expect(rank([entry(name, GiB, pid: 1)])[0].name == name)
        }

        @Test func rankText() {
            #expect([1, 8, 12].map(MemoryRanking.rankText) == ["01", "08", "12"])
        }

        /// An `AppModel` over a temp data folder and isolated settings: never the app's real data folder.
        private func isolatedModel(_ body: (AppModel) -> Void) {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("md-memory-ranking-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)",
                                        isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            #expect(!dir.path.contains("/Library/Application Support/" + AppInfo.supportFolderName))
            let (d, name) = makeIsolatedDefaults()
            defer { removeIsolatedDefaults(d, name) }
            body(AppModel(dataDirectory: dir, settings: AppSettings(defaults: d)))
        }

        @Test func fixtureTickZeroMatchesVisualFixture() {
            isolatedModel { model in
                model.applyVisualFixture()
                let tick = VisualFixture.MemoryCanvas.processTicks[0]
                #expect(tick.map(\.id) == model.topMem.map(\.id))
                #expect(tick.map(\.memBytes) == model.topMem.map(\.memBytes))
                #expect(tick.map(\.cpu) == model.topMem.map(\.cpu))
            }
        }

        @Test func processesSampledFlag() {
            isolatedModel { model in
                #expect(model.processesSampled == false)
                model.applyVisualFixture()
                #expect(model.processesSampled == true)
            }
        }
    }
}
