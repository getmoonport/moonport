// Engine/ProcessSampler.swift
// Live process-list sampler: TWO subprocesses per call, each supplying only the columns
// it alone can — one non-sleeping `/bin/ps` snapshot for pids, names and cumulative CPU
// time (turned into per-process CPU% by a measured delta against the previous snapshot,
// Block V2-PROC-NATIVE), and one `/usr/bin/top` snapshot for the memory footprint of
// every process (re-review 2 [M1]; see `memoryFootprintsReporting()` for why it takes both).
// NOT thread-safe — keeps mutable per-instance state (the previous snapshot and its
// timestamp), so use one instance per background context, the same contract
// `LiveCollector` itself follows. `sample()` is async; one instance must not be
// sampled by two tasks at once. Descendants of the app's own pid (du/ps/top/brew
// children) are excluded from the returned entries (SIZES-BACKGROUND).
import Foundation

struct AppMemory: Equatable { var name: String; var bytes: Int64 }

final class ProcessSampler {
    private var baseline: CPUBaseline?
    /// Monotonic (awake-time) timestamp of the previous snapshot; nil until primed.
    private var previousAt: TimeInterval?
    /// Window used for the FIRST sample of an instance only (see the file header).
    static let primingWindow: TimeInterval = 0.6
    /// Failures seen during the most recent `sample()` (R3-FIXTURES).
    private(set) var lastParseFailures: [ParseFailure] = []
    /// Top apps by summed footprint, from the most recent `sample()` (TIPS-MEMORY).
    private(set) var lastTopApps: [AppMemory] = []

    /// SAMPLER-OCCLUSION-GATE D6a: the next sample() primes again (two ps runs, primingWindow apart) instead of
    /// reporting a delta over however long the sampler was parked.
    func resetBaseline() { baseline = nil; previousAt = nil }

    /// A single unambiguous row must agree with both generation maps before it can
    /// carry an actionable instance. Missing snapshots leave the readings view-only.
    static func matchedGenerations(pids: [Int32], before: [Int32: SocProcessGeneration]?,
                                   after: [Int32: SocProcessGeneration]?) -> [Int32: SocProcessGeneration] {
        guard let before, let after else { return [:] }
        var seen: Set<Int32> = []
        var result: [Int32: SocProcessGeneration] = [:]
        for pid in pids {
            if seen.insert(pid).inserted, let expected = before[pid], expected == after[pid] {
                result[pid] = expected
            } else {
                result[pid] = nil
            }
        }
        return result
    }

    static func replaced(_ before: SocProcessGeneration?, _ after: SocProcessGeneration?) -> Bool {
        guard let before, let after else { return false }
        return before.id != after.id
    }

    struct CPUBaseline {
        let generations: [Int32: SocProcessGeneration]
        private let seconds: [Int32: Double]

        init(rows: [Parsers.PSRow], before: [Int32: SocProcessGeneration]?, after: [Int32: SocProcessGeneration]?) {
            generations = ProcessSampler.matchedGenerations(pids: rows.map(\.pid), before: before, after: after)
            var seen: Set<Int32> = []
            var seconds: [Int32: Double] = [:]
            for row in rows {
                let pid = row.pid
                if seen.insert(pid).inserted, !ProcessSampler.replaced(before?[pid], after?[pid]) {
                    seconds[pid] = row.cpuSeconds
                } else {
                    seconds[pid] = nil
                }
            }
            self.seconds = seconds
        }

        func percent(for row: Parsers.PSRow, before: SocProcessGeneration?, after: SocProcessGeneration?,
                     elapsed: TimeInterval) -> Double? {
            let previous = generations[row.pid]
            guard !ProcessSampler.replaced(before, after), !ProcessSampler.replaced(previous, before),
                  !ProcessSampler.replaced(previous, after) else { return nil }
            return ProcessSampler.cpuPercent(previousSeconds: seconds[row.pid], currentSeconds: row.cpuSeconds,
                                             elapsed: elapsed)
        }
    }

    /// One `/bin/ps` invocation, parsed. No sleep, and no per-pid work of any kind: the
    /// memory footprints come from ONE separate `/usr/bin/top` snapshot per tick
    /// (`memoryFootprintsReporting()`), never from a call per process.
    private func snapshot() async -> [Parsers.PSRow] {
        guard let out = await ParsedCommand.ps.run().text else { return [] }
        let rows = Parsers.psProcesses(out)
        if rows.isEmpty, !lastParseFailures.contains(where: { $0.command == .ps }),
           let f = ParseFailure(.ps, stdout: out) {
            lastParseFailures.append(f)
        }
        return rows
    }

    /// Pure CPU% math: percent of ONE core (the same per-core convention `top` used),
    /// computed as Δ(cumulative CPU seconds) / Δt over the caller-measured elapsed
    /// window. No hard-coded window length here — the caller supplies `elapsed`.
    static func cpuPercent(previousSeconds: Double?, currentSeconds: Double, elapsed: TimeInterval) -> Double? {
        guard let previous = previousSeconds else { return nil }
        guard elapsed > 0.05 else { return nil }
        guard currentSeconds >= previous else { return nil }
        return (currentSeconds - previous) / elapsed * 100
    }

    /// Footprints by pid from `top`, plus the parse failure (if any) for the caller to record.
    ///
    /// pid -> physical memory footprint in bytes for EVERY process on the machine, from ONE
    /// `/usr/bin/top` snapshot. This is the metric Activity Monitor's "Memory" column shows.
    /// `ps -o rss` (what `Parsers.PSRow.memBytes` carries) is a different quantity: it counts
    /// shared framework pages in every process that maps them and ignores compressed memory,
    /// which on this machine put WindowServer at 178 M against top's 760 M and produced a
    /// different top-5 entirely (V2-RELEASE re-review [M2]).
    ///
    /// Why a subprocess and not libproc: `proc_pid_rusage` (the first attempt at [M2]) and
    /// every in-process alternative — `proc_pidinfo(PROC_PIDTASKINFO)`, `task_for_pid` —
    /// apply a same-uid-or-root check to an unentitled binary like this one. Measured: 285
    /// of 384 pids refused with EPERM, WindowServer among them, so the Memory column silently
    /// mixed footprint for our own processes with RSS for everyone else and `rankedByMem`
    /// sorted across the mix (re-review 2 [M1]). `/usr/bin/top` is an Apple-signed platform
    /// binary carrying the task-port entitlement we cannot have, so it reads every process;
    /// one invocation for the whole table costs one fork/exec per tick, not one per pid.
    ///
    /// Why `ps` is still run alongside it: top's COMMAND column is hard-truncated to 16
    /// characters (the truncation this sampler exists to escape — see `Parsers.psCommandName`),
    /// and in `-l 1` logging mode its %CPU is a since-boot average, not a delta over our
    /// measured window. So top supplies exactly one column: MEM.
    ///
    /// Total: `[:]` when top cannot be launched or times out, and a pid is simply absent when
    /// its row did not parse. Either way the caller keeps that row's RSS — a failure here must
    /// never drop a row or fail a sample.
    static func memoryFootprintsReporting() async -> (footprints: [Int32: Int64], failure: ParseFailure?) {
        guard let out = await ParsedCommand.top.run().text else { return ([:], nil) }
        let footprints = Parsers.topMemoryFootprints(out)
        let failure = footprints.isEmpty ? ParseFailure(.top, stdout: out) : nil
        return (footprints, failure)
    }

    /// First call on an instance primes itself (two `ps` runs, `primingWindow`
    /// seconds apart) so it never returns an all-nil-CPU list, including on the
    /// one-shot manual refresh path which builds a fresh `LiveCollector` (and
    /// therefore a fresh sampler) per press.
    func sample() async -> [ProcEntry] {
        lastParseFailures = []
        lastTopApps = []
        if previousAt == nil {
            let before = ProcessInspector.bulkGenerations()
            let base = await snapshot()
            guard !base.isEmpty else { return [] }
            let at = ProcessInfo.processInfo.systemUptime
            baseline = CPUBaseline(rows: base, before: before, after: ProcessInspector.bulkGenerations())
            previousAt = at
            try? await Task.sleep(for: .seconds(Self.primingWindow))
        }

        let ownBefore = Self.descendantPIDs(of: getpid())
        let before = ProcessInspector.bulkGenerations()
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - (previousAt ?? now)
        let rows = await snapshot()
        let own = ownBefore.union(Self.descendantPIDs(of: getpid()))
        guard !rows.isEmpty else { return [] }

        // AFTER the ps snapshot on purpose: `now` and `rows` are both captured before this
        // call, so top's runtime shifts neither end of the CPU-delta window. One call for the
        // whole table — the per-pid syscall this replaced could not see foreign uids at all.
        let (footprints, topFailure) = await Self.memoryFootprintsReporting()
        if let topFailure { lastParseFailures.append(topFailure) }
        let after = ProcessInspector.bulkGenerations()
        let current = CPUBaseline(rows: rows, before: before, after: after)

        let entries = rows.enumerated().map { index, r in
            let first = before?[r.pid], last = after?[r.pid]
            let replacedDuringSample = Self.replaced(first, last)
            return ProcEntry(rank: index, name: r.name,
                             cpu: baseline?.percent(for: r, before: first, after: last, elapsed: elapsed),
                             // Use RSS when top missed the process or the PID changed between reads.
                             memBytes: replacedDuringSample ? r.memBytes : footprints[r.pid] ?? r.memBytes,
                             pid: r.pid, instance: current.generations[r.pid]?.id)
        }

        let excluded = own.union([getpid()])   // our own app is not advice material
        lastTopApps = Self.rankApps(rows.compactMap { r in
            guard !excluded.contains(r.pid), let app = r.appName else { return nil }
            return (app: app, bytes: footprints[r.pid] ?? r.memBytes)
        }, limit: 3)

        baseline = current
        previousAt = now

        return entries.filter { !own.contains($0.pid ?? -1) }
    }

    /// Every live descendant of `root` (children, grandchildren, …), excluding `root`
    /// itself (SIZES-BACKGROUND): the app's own du/ps/top/brew children are not what the
    /// user is looking for in «top processes». Breadth-first over PROC_PPID_ONLY.
    static func descendantPIDs(of root: pid_t) -> Set<Int32> {
        var found = Set<Int32>()
        var queue: [pid_t] = [root]
        var buf = [pid_t](repeating: 0, count: 2048)
        while let parent = queue.popLast() {
            let bytes = buf.withUnsafeMutableBytes {
                proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(parent), $0.baseAddress, Int32($0.count))
            }
            guard bytes > 0 else { continue }
            for pid in buf.prefix(Int(bytes) / MemoryLayout<pid_t>.stride) where pid > 0 && pid != root {
                if found.insert(pid).inserted { queue.append(pid) }
            }
        }
        return found
    }

    /// Sums footprints per app, largest first (ties by name), first `limit`.
    static func rankApps(_ samples: [(app: String, bytes: Int64)], limit: Int) -> [AppMemory] {
        var totals: [String: Int64] = [:]
        for s in samples { totals[s.app, default: 0] += s.bytes }
        return Array(totals.map { AppMemory(name: $0.key, bytes: $0.value) }
            .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.name < $1.name }
            .prefix(limit))
    }
}
