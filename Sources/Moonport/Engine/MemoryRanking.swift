// Engine/MemoryRanking.swift
// MEMORY-PAGE-DESIGN S1: the Memory page's process ranking (top eight by memory) as rows only.
import Foundation

struct MemoryRankRow: Equatable, Identifiable {
    var id: String            // the source ProcEntry.id, unchanged (pid id or rank-name fallback)
    var rank: Int             // 1-based position after ordering
    var name: String
    var memBytes: Int64?      // nil = unknown (absent or negative); 0 = real zero
    var cpu: Double?          // percent, may exceed 100
    var railFraction: Double? // nil exactly when memBytes is nil
}

enum MemoryRanking: Equatable {
    case pending, empty, rows([MemoryRankRow])

    /// Unknown memory last, larger first, input order on ties. CPU never affects the order.
    static func make(entries: [ProcEntry], sampled: Bool) -> MemoryRanking {
        if entries.isEmpty { return sampled ? .empty : .pending }
        let items = entries.enumerated().map { (index: $0.offset, entry: $0.element,
                                                known: $0.element.memBytes.flatMap { $0 >= 0 ? $0 : nil }) }
        let ordered = items.sorted { a, b in
            switch (a.known, b.known) {
            case let (x?, y?): return x != y ? x > y : a.index < b.index
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a.index < b.index
            }
        }
        let kept = Array(ordered.prefix(LiveCollector.topProcessCount))
        let maxBytes: Int64 = kept.compactMap { $0.known }.filter { $0 > 0 }.max() ?? 0
        return .rows(kept.enumerated().map { i, item in
            let rail: Double? = item.known.map { (k: Int64) -> Double in maxBytes > 0 ? Double(k) / Double(maxBytes) : 0 }
            return MemoryRankRow(
                id: item.entry.id, rank: i + 1, name: item.entry.name, memBytes: item.known, cpu: item.entry.cpu,
                railFraction: rail)
        })
    }

    @MainActor static func cpuText(_ cpu: Double?) -> String {
        cpu.map { L.homePercent(fmtNum($0, decimals: 1)) } ?? "—"
    }

    static func rankText(_ rank: Int) -> String { String(format: "%02d", rank) }
}
