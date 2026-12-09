// Engine/MemoryProjection.swift
// MEMORY-PAGE-DESIGN S1: exact, typed readings for the native Memory overview. Pure numbers; the old
// `MemoryPageModel` stays until S2 swaps the views over.
import Foundation

/// One amount of the sample. `bytes == nil` is "unavailable"; `0` is a real zero. `fraction` is the share of the
/// sample's physical total and is NOT clamped (text shows the measured value, only a drawn fill is limited).
struct MemoryReading: Equatable {
    var bytes: Int64?
    var fraction: Double?
    static let unavailable = MemoryReading(bytes: nil, fraction: nil)
}

enum MemoryPartitionIssue: Equatable { case nonpositiveTotal, negativeCounter, overflow, exceedsTotal }
enum MemoryPartition: Equatable { case valid, invalid(MemoryPartitionIssue) }
struct MemoryPart: Equatable { var key: MemorySegmentKey; var reading: MemoryReading }
struct MemorySwapReading: Equatable { var used: Int64?; var capacity: Int64?; var fraction: Double? }

struct MemoryReadings: Equatable {
    var total: Int64?                 // mem.total when > 0, else nil
    var used: MemoryReading
    /// Always 6, `MemorySegmentKey.allCases` order. Chart geometry may use the part fractions only when
    /// `partition == .valid`.
    var parts: [MemoryPart]
    var partition: MemoryPartition
    var compressed: MemoryReading, purgeable: MemoryReading, fileCache: MemoryReading
    var swap: MemorySwapReading

    static func make(mem: MemSnapshot, swap: SwapInfo?) -> MemoryReadings {
        let total: Int64? = mem.total > 0 ? mem.total : nil
        func reading(_ raw: Int64) -> MemoryReading {
            guard raw >= 0 else { return .unavailable }
            return MemoryReading(bytes: raw, fraction: total.map { Double(raw) / Double($0) })
        }
        let six = [mem.active, mem.wired, mem.inactive, mem.speculative, mem.free, mem.compressor]

        var used = MemoryReading.unavailable
        if mem.active >= 0, mem.wired >= 0, mem.compressor >= 0 {
            let (s1, o1) = mem.active.addingReportingOverflow(mem.wired)
            let (s2, o2) = s1.addingReportingOverflow(mem.compressor)
            if !o1, !o2 { used = reading(s2) }
        }

        var known: Int64?
        if six.allSatisfy({ $0 >= 0 }) {
            var sum: Int64 = 0
            var overflow = false
            for v in six {
                let (s, o) = sum.addingReportingOverflow(v)
                sum = s; overflow = overflow || o
            }
            known = overflow ? nil : sum
        }

        let partition: MemoryPartition
        if total == nil { partition = .invalid(.nonpositiveTotal) }
        else if six.contains(where: { $0 < 0 }) { partition = .invalid(.negativeCounter) }
        else if known == nil { partition = .invalid(.overflow) }
        else if known! > total! { partition = .invalid(.exceedsTotal) }
        else { partition = .valid }

        var other = MemoryReading.unavailable
        if let t = total, let k = known, mem.compressor >= 0 {
            let (s, o) = Swift.max(0, t - k).addingReportingOverflow(mem.compressor)
            if !o { other = reading(s) }
        }

        let parts: [MemoryPart] = [
            MemoryPart(key: .active, reading: reading(mem.active)),
            MemoryPart(key: .wired, reading: reading(mem.wired)),
            MemoryPart(key: .other, reading: other),
            MemoryPart(key: .inactive, reading: reading(mem.inactive)),
            MemoryPart(key: .speculative, reading: reading(mem.speculative)),
            MemoryPart(key: .free, reading: reading(mem.free)),
        ]

        var swapReading = MemorySwapReading(used: nil, capacity: nil, fraction: nil)
        if let s = swap {
            let u: Int64? = s.used >= 0 ? s.used : nil
            let c: Int64? = s.total >= 0 ? s.total : nil
            var f: Double?
            if let u, let c, c > 0 { f = Double(u) / Double(c) }
            swapReading = MemorySwapReading(used: u, capacity: c, fraction: f)
        }

        return MemoryReadings(
            total: total, used: used, parts: parts, partition: partition,
            compressed: reading(mem.compressor), purgeable: reading(mem.purgeable),
            fileCache: reading(mem.fileBacked), swap: swapReading)
    }
}

struct MemoryOverviewProjection: Equatable {
    var phase: MemoryPagePhase
    var pressure: MemoryPressureTone?   // MemoryLoad.pressureTone(pressure); categorical only
    var installedBytes: Int64?          // header capacity, passed through
    var readings: MemoryReadings?       // non-nil only when phase == .live

    static func make(mem: MemSnapshot?, swap: SwapInfo?, pressure: MemoryPressureLevel?,
                     installedBytes: Int64?, block: BlockPhase) -> MemoryOverviewProjection {
        let phase: MemoryPagePhase
        switch block {
        case .failed(let f, let g): phase = .failed(f, lastGoodAt: g)
        case .loading: phase = .loading
        case .ok: phase = mem != nil ? .live : .loading
        }
        var readings: MemoryReadings?
        if phase == .live, let mem { readings = MemoryReadings.make(mem: mem, swap: swap) }
        return MemoryOverviewProjection(
            phase: phase, pressure: MemoryLoad.pressureTone(pressure),
            installedBytes: installedBytes, readings: readings)
    }

    /// "59%" / "59 %" from a fraction. Nil, NaN or out-of-range gives "—" (no trap on a non-finite value).
    @MainActor static func percentText(_ fraction: Double?) -> String {
        guard let f = fraction, let n = Int(exactly: (f * 100).rounded()) else { return "—" }
        return L.homePercent("\(n)")
    }
}
