// Engine/VisualFixture+Memory.swift
// MEMORY-PAGE-DESIGN S1: canvas inputs of the v34 Memory lab (compositions and process ticks) for tests and S2.
import Foundation

extension VisualFixture {
    /// MEMORY-PAGE-DESIGN canvas inputs (v34 lab). Not applied by applyVisualFixture in S1.
    enum MemoryCanvas {
        enum Composition: CaseIterable { case normal, zeroAndHalf, mismatch }

        private static let GiB: Int64 = 1 << 30
        private static func bytes(_ x: Double) -> Int64 { Int64(x * Double(GiB)) }

        /// GiB values: active, wired, inactive, speculative, free, compressor. Mismatch uses compressor 1.4 (not the
        /// HTML's 1.0) because the native `other` is derived: with 1.0 the residual absorbs the gap and the sample is valid.
        static func composition(_ c: Composition) -> MemSnapshot {
            let v: (Double, Double, Double, Double, Double, Double)
            switch c {
            case .normal: v = (6, 2.5, 4.5, 0.3, 1.2, 1.0)
            case .zeroAndHalf: v = (8.8, 2.2, 2.8, 0, 0.8, 1.0)
            case .mismatch: v = (8.8, 2.2, 2.8, 0, 1.2, 1.4)
            }
            return MemSnapshot(
                total: 16 * GiB, pageSize: 16384,
                free: bytes(v.4), active: bytes(v.0),
                inactive: bytes(v.2), speculative: bytes(v.3),
                wired: bytes(v.1), compressor: bytes(v.5),
                purgeable: bytes(0.2), fileBacked: bytes(3.0)
            )
        }

        /// Names with the pids `VisualFixture.make()` assigns.
        private static let pids: [String: Int32] = [
            "WindowServer": 101, "Safari": 102, "Xcode": 103, "Mail": 104,
            "Finder": 105, "Music": 106, "Notes": 107, "Terminal": 108,
        ]
        private static let names = ["Xcode", "Safari", "WindowServer", "Mail", "Music", "Notes", "Finder", "Terminal"]
        /// (GiB, CPU %) per name in `names` order.
        private static let tickData: [[(Double, Double)]] = [
            [(3.2, 7.5), (2.4, 9.8), (1.1, 14.2), (0.6, 3.1), (0.5, 1.9), (0.4, 1.2), (0.3, 2.4), (0.2, 0.8)],
            [(2.8, 10.6), (2.9, 8.2), (1.25, 16.1), (0.58, 2.7), (0.53, 3.2), (0.42, 1.6), (0.32, 2.1), (0.24, 1.3)],
            [(3.6, 12.4), (2.1, 5.1), (1.08, 11.8), (0.64, 4.2), (0.72, 2.9), (0.38, 0.7), (0.33, 1.9), (0.25, 1.1)],
            [(2.9, 6.8), (2.55, 11.2), (1.4, 18.3), (0.75, 2.3), (0.51, 2.1), (0.46, 1.5), (0.38, 2.7), (0.27, 0.9)],
        ]

        /// Four ticks, each ordered by memory with rank = index + 1.
        static var processTicks: [[ProcEntry]] {
            tickData.map { tick in
                let entries = zip(names, tick).map { name, d in
                    ProcEntry(name: name, cpu: d.1, memBytes: bytes(d.0), pid: pids[name])
                }
                return entries.rankedByMem().enumerated().map { i, e in
                    var e2 = e; e2.rank = i + 1; return e2
                }
            }
        }

        /// Tick 0 with WindowServer cpu unknown and Terminal memory and cpu unknown.
        static var partial: [ProcEntry] {
            processTicks[0].map { e in
                var e2 = e
                if e.name == "WindowServer" { e2.cpu = nil }
                if e.name == "Terminal" { e2.memBytes = nil; e2.cpu = nil }
                return e2
            }
        }

        /// First three rows of tick 0.
        static var short: [ProcEntry] { Array(processTicks[0].prefix(3)) }
    }
}
