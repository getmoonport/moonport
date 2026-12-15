// Tests/MoonportTests/SocLiveSamplerTests.swift
// SOC-DETAILS 1.8 (no-unseen-work, parts 1-3): the page tick reads only while it runs and the app is not paused, and
// stops on cancellation (the page unmounting). Virtual clock, counting fake readers. Part 4 (Stage 3) walks the hosted
// window: the chart hover and the core bars exist only while the SoC page is shown.
import AppKit
import Foundation
import Observation
import SwiftUI
import Testing
@testable import Moonport

/// Counting fake readers. Called from a background queue, so every counter sits behind a lock.
private final class FakeSocReaders: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String: Int] = [:]
    private var tickValue: UInt64 = 0
    var tickSequence: [[CoreTicks]?] = []
    var ticksResult = true
    var clients: [GPUClientSample]? = []
    var power: Double? = 6.8
    var sensors: [SensorReading] = [SensorReading(kind: .pCores, celsius: 58)]
    var frequency: [CoreGroupKey: FrequencyReading?]? = [.performance: FrequencyReading(mhz: 3950, activeShare: 0.99),
                                                         .efficiency: FrequencyReading(mhz: 1270, activeShare: 0.03)]
    var groups = [CoreGroup(name: "Performance", count: 2, coreIndices: [2, 3]),
                  CoreGroup(name: "Efficiency", count: 2, coreIndices: [0, 1])]
    var clientTime: UInt64 = 0
    /// GPU time every client accumulates per read (default: 100 ms).
    var clientStep: UInt64 = 100_000_000

    func count(_ name: String) -> Int { lock.lock(); defer { lock.unlock() }; return _calls[name] ?? 0 }
    var total: Int { lock.lock(); defer { lock.unlock() }; return _calls.values.reduce(0, +) }
    private func hit(_ name: String) { lock.lock(); _calls[name, default: 0] += 1; lock.unlock() }

    var readers: SocReaders {
        SocReaders(
            topology: { self.hit("topology"); return self.groups },
            ticks: {
                self.hit("ticks")
                guard self.ticksResult else { return nil }
                self.lock.lock()
                defer { self.lock.unlock() }
                if !self.tickSequence.isEmpty { return self.tickSequence.removeFirst() }
                self.tickValue += 50
                let v = self.tickValue
                return Array(repeating: CoreTicks(user: v, system: 0, idle: v, nice: 0), count: 4)   // 50 % busy per window
            },
            frequency: { self.hit("frequency"); return self.frequency },
            gpuClients: {
                self.hit("gpuClients")
                self.lock.lock(); self.clientTime += self.clientStep; let t = self.clientTime; self.lock.unlock()
                return self.clients.map { $0.map { GPUClientSample(pid: $0.pid, name16: $0.name16, gpuTimeNs: t) } }
            },
            gpuCoreCount: { self.hit("gpuCoreCount"); return 8 },
            power: { self.hit("power"); return self.power },
            processName: { _ in nil },
            sensors: { self.hit("sensors"); return self.sensors })
    }
}

/// A window hosting one view, as `HiddenContentTests` does: the view tree is walked.
@MainActor
private final class SocHost {
    let window: NSWindow
    init<V: View>(_ view: V, height: CGFloat = 700) {
        _ = NSApplication.shared
        let bounds = NSRect(x: 0, y: 0, width: 1150, height: height)
        window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: view.frame(width: 1150, height: height))
        hosting.frame = bounds
        window.contentView = hosting
        settle()
    }
    func settle(_ s: TimeInterval = 0.6) {
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: s))
        window.contentView?.layoutSubtreeIfNeeded()
    }
    private func count(_ v: NSView, _ match: (NSView) -> Bool) -> Int {
        (match(v) ? 1 : 0) + v.subviews.reduce(0) { $0 + count($1, match) }
    }
    var hoverViews: Int { window.contentView.map { count($0) { $0 is SocChartHoverView } } ?? 0 }
    /// Every `BarFillLayer` view in the window. The core bars carry `soc-core-bar`, but SwiftUI identifiers are not
    /// reachable through the accessibility tree of a test window (no AX client), so the bars are counted by type.
    var barViews: Int { window.contentView.map { count($0) { $0 is BarFillLayerView } } ?? 0 }

    private func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews {
            if let scroll = scrollView(in: child) { return scroll }
        }
        return nil
    }

    func scroll(to y: CGFloat) throws {
        let scroll = try #require(window.contentView.flatMap { scrollView(in: $0) })
        var bounds = scroll.contentView.bounds
        bounds.origin.y = y
        scroll.contentView.scroll(to: scroll.contentView.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(scroll.contentView)
        settle()
    }

    var scrollY: CGFloat? { window.contentView.flatMap { scrollView(in: $0)?.contentView.bounds.minY } }

    var barFillWidths: [CGFloat] {
        func widths(in view: NSView) -> [CGFloat] {
            let fills = view is BarFillLayerView ? view.layer?.sublayers?.map(\.bounds.width) ?? [] : []
            return fills + view.subviews.flatMap { widths(in: $0) }
        }
        return window.contentView.map { widths(in: $0).sorted() } ?? []
    }

    func close() { window.contentView = nil; window.close(); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1)) }
}

@MainActor @Observable
private final class SocViewportProbe {
    enum Target { case usage, cores, end }
    var target: Target = .usage
    var value = 10
    var viewportHeight: CGFloat = 420
    @ObservationIgnored var reads = 0
    @ObservationIgnored var presented: Int?
    @ObservationIgnored var contentHeight: CGFloat?

    func read() -> Int {
        reads += 1
        return value
    }
}

private struct SocViewportFrame<Content: View>: View {
    let probe: SocViewportProbe
    @ViewBuilder let content: () -> Content

    var body: some View { content().frame(height: probe.viewportHeight) }
}

extension SerialTests {
    @MainActor struct SocLiveSamplerTests {
        private func make(_ fake: FakeSocReaders, clock: VirtualClock, paused: @escaping @MainActor () -> Bool = { false },
                          interval: Int = 2) -> SocLiveSampler {
            SocLiveSampler(interval: { interval }, isPaused: paused, time: clock.source, readers: fake.readers)
        }

        /// Runs `s.run()` as a task; `clock.onSleep` gets the sleep ordinal and may cancel through the returned box.
        private final class Runner { var task: Task<Void, Never>? }

        // MARK: (1) readings follow the clock

        @Test func firstReadingAfterOneSecondThenEveryInterval() async {
            let clock = VirtualClock(), fake = FakeSocReaders()
            let s = make(fake, clock: clock)
            let runner = Runner()
            var counts: [Int: Int] = [:]
            var running: [Bool] = []
            clock.onSleep = { n in
                counts[n] = s.readCount
                running.append(s.isRunning)
                if n == 4 { runner.task?.cancel() }
            }
            runner.task = Task { await s.run() }
            await runner.task?.value
            #expect(clock.sleeps == [.seconds(1), .seconds(2), .seconds(2), .seconds(2)])
            #expect(counts[1] == 0, "the baseline pass does not count")
            #expect(counts[2] == 1, "after 1 s virtual: the first reading")
            #expect(counts[3] == 2, "after + interval: the second")
            #expect(counts[4] == 3)
            #expect(s.readCount == 3, "cancelled in the sleep: no further read")
            #expect(running.allSatisfy { $0 })
            #expect(!s.isRunning)
            // One setup, one baseline pass and three readings of every per-pass reader.
            #expect(fake.count("topology") == 1 && fake.count("gpuCoreCount") == 1)
            #expect(fake.count("ticks") == 4 && fake.count("frequency") == 4 && fake.count("gpuClients") == 4 && fake.count("power") == 4
                    && fake.count("sensors") == 4)
        }

        @Test func groupMeansPublishEvenWhenRoundedCellsAreUnchanged() async {
            let clock = VirtualClock(), fake = FakeSocReaders()
            func ticks(e: UInt64, p: UInt64, total: UInt64) -> [CoreTicks] {
                [e, e, p, p].map { CoreTicks(user: $0, system: 0, idle: total - $0, nice: 0) }
            }
            fake.tickSequence = [ticks(e: 0, p: 0, total: 0), ticks(e: 499, p: 501, total: 1000),
                                 ticks(e: 1000, p: 1000, total: 2000), nil]
            let sampler = make(fake, clock: clock)
            let runner = Runner()
            var means: [[[Int]: Double]] = []
            var rounded: [[[Int?]]?] = []
            clock.onSleep = { n in
                means.append(sampler.groupMeans)
                rounded.append(sampler.cores?.map(\.loads))
                if n == 4 { runner.task?.cancel() }
            }
            runner.task = Task { await sampler.run() }
            await runner.task?.value
            #expect(means.count == 4 && means.first?.isEmpty == true && means.last?.isEmpty == true)
            #expect(rounded.dropFirst().first == rounded.dropFirst(2).first)
            #expect(abs((means[1][[2, 3]] ?? 0) - 50.1) < 1e-10)
            #expect(abs((means[2][[2, 3]] ?? 0) - 49.9) < 1e-10)
            #expect(abs((means[1][[0, 1]] ?? 0) - 49.9) < 1e-10)
            #expect(sampler.groupMeans.isEmpty)
        }

        @Test(.enabled(if: ProcessInfo.processInfo.environment["MACDASH_LIVE"] == "1"))
        func liveCanarySocReadings() async throws {
            let groups = CoreTopology.read()
            let active = ProcessInfo.processInfo.activeProcessorCount
            let start = try CoreLoadReader.readTicksResult().get()
            let collector = LiveCollector()
            let first = collector.collectFast(readsDisk: false)
            let gpuFirst = GPUStats.readDeviceUtilization()
            try await Task.sleep(for: .seconds(1))
            let end = try CoreLoadReader.readTicksResult().get()
            let second = collector.collectFast(readsDisk: false)
            let gpuSecond = GPUStats.readDeviceUtilization()
            let loads = CoreLoadReader.preciseUsage(prev: start, cur: end)
            print("SoC topology active=\(active) groups=\(groups.map(\.coreIndices)) ticksBefore=\(start) ticksAfter=\(end)")
            #expect(groups.flatMap(\.coreIndices).sorted() == Array(0..<active))
            #expect(groups.allSatisfy { $0.count == $0.coreIndices.count })
            #expect(start.count == active && end.count == active)
            let cpu = [(first.t, first.cpu), (second.t, second.cpu)].compactMap { at, value in value.map { (at, CPULoad.usage($0)) } }
            let gpu = [(first.t, gpuFirst), (second.t, gpuSecond)]
            let history = SocHistoryTimeline.points(cpu: cpu, gpu: gpu, now: second.t, interval: 2)
            print("SoC fast history \(history.map(\.sample))")
            #expect(first.t < second.t && history.map(\.sample.t) == [first.t, second.t])
            #expect(first.cpu == nil && second.cpu != nil)
            for point in history {
                if let cpu = point.sample.cpu { #expect((0...100.000001).contains(cpu)) }
                if let gpu = point.sample.gpu { #expect((0...100).contains(gpu)) }
            }
            for index in start.indices {
                let p = start[index], q = end[index]
                let increments = zip([p.user, p.system, p.nice, p.idle], [q.user, q.system, q.nice, q.idle]).map {
                    Double(UInt32(truncatingIfNeeded: $1) &- UInt32(truncatingIfNeeded: $0))
                }
                let total = increments.reduce(0, +)
                if total > 0 {
                    let percentage = try #require(loads[index])
                    print("SoC core \(index) busy=\(percentage)")
                    #expect((0...100).contains(percentage))
                    #expect(abs(percentage - 100 * increments.prefix(3).reduce(0, +) / total) < 1e-10)
                } else {
                    #expect(loads[index] == nil)
                }
            }
            for group in groups {
                let members = group.coreIndices.map { loads.indices.contains($0) ? loads[$0] : nil }
                let usable = members.compactMap { $0 }
                let mean = SocGroupSummary.mean(members)
                print("SoC group \(group.coreIndices) mean=\(String(describing: mean))")
                if usable.count == members.count, let low = usable.min(), let high = usable.max() {
                    let value = try #require(mean)
                    #expect(abs(value - usable.reduce(0, +) / Double(usable.count)) < 1e-10)
                    #expect((low - 1e-10...high + 1e-10).contains(value))
                } else {
                    #expect(mean == nil)
                }
            }
            #expect(SocGroupSummary.mean([50, nil]) == nil)
            let procs = await collector.sampleProcesses(limit: LiveCollector.topProcessCount)
            print("SoC slow report sampled=\(procs.processCount) cpuRows=\(procs.topCPU.count) memoryRows=\(procs.topMem.count)")
            #expect(procs.processCount > 0)
            #expect(procs.topCPU.count == min(8, procs.processCount))
            #expect(procs.topMem.count == min(8, procs.processCount))
        }

        @Test func intervalSettingIsReadEveryTime() async {
            let clock = VirtualClock(), fake = FakeSocReaders()
            var interval = 2
            let s = SocLiveSampler(interval: { interval }, isPaused: { false }, time: clock.source, readers: fake.readers)
            let runner = Runner()
            clock.onSleep = { n in
                if n == 2 { interval = 10 }
                if n == 3 { runner.task?.cancel() }
            }
            runner.task = Task { await s.run() }
            await runner.task?.value
            #expect(clock.sleeps == [.seconds(1), .seconds(2), .seconds(10)])
        }

        // MARK: (2) paused

        @Test func pausedReadsNothingAndResumesWithABaseline() async {
            let clock = VirtualClock(), fake = FakeSocReaders()
            var paused = false
            let s = make(fake, clock: clock, paused: { paused })
            let runner = Runner()
            var callsWhenPaused = -1, callsAfterFiveIntervals = -1
            var countAtResume = -1, ticksAtResume = -1
            var countAfterFirstReading = -1, ticksAfterBaseline = -1
            clock.onSleep = { n in
                switch n {
                case 2: paused = true; callsWhenPaused = fake.total    // read 1 done at sleep 1; sleep 2 is the interval; the pass after it is skipped
                case 7: callsAfterFiveIntervals = fake.total; countAtResume = s.readCount; ticksAtResume = fake.count("ticks"); paused = false
                case 8: ticksAfterBaseline = fake.count("ticks")
                case 9: countAfterFirstReading = s.readCount; runner.task?.cancel()
                default: break
                }
            }
            runner.task = Task { await s.run() }
            await runner.task?.value
            #expect(callsAfterFiveIntervals == callsWhenPaused, "no reader call while paused")
            #expect(countAtResume == 1)
            #expect(ticksAfterBaseline == ticksAtResume + 1, "the first pass after the pause is a baseline")
            #expect(countAfterFirstReading == 2, "baseline, 1 s, then one reading")
            // Paused iterations sleep 1 s each.
            #expect(clock.sleeps[2...6].allSatisfy { $0 == .seconds(1) })
            #expect(clock.sleeps[7] == .seconds(1), "the baseline is followed by 1 s, not the interval")
        }

        @Test func pausedFromTheStartNeverReads() async {
            let clock = VirtualClock(), fake = FakeSocReaders()
            let s = make(fake, clock: clock, paused: { true })
            let runner = Runner()
            clock.onSleep = { n in if n == 5 { runner.task?.cancel() } }
            runner.task = Task { await s.run() }
            await runner.task?.value
            #expect(s.readCount == 0)
            #expect(fake.count("ticks") == 0 && fake.count("frequency") == 0 && fake.count("gpuClients") == 0 && fake.count("power") == 0
                    && fake.count("sensors") == 0)
        }

        @Test func sensorsShowFromTheBaselineAndResetOnExit() async {
            let clock = VirtualClock(), fake = FakeSocReaders()
            let s = make(fake, clock: clock)
            let runner = Runner()
            var atBaseline: SensorsState?
            var atThird: SensorsState?
            clock.onSleep = { n in
                if n == 1 { atBaseline = s.sensors }
                if n == 2 { fake.sensors = [] }
                if n == 3 { atThird = s.sensors; runner.task?.cancel() }
            }
            runner.task = Task { await s.run() }
            await runner.task?.value
            #expect(atBaseline == .rows([SensorReading(kind: .pCores, celsius: 58)]))
            #expect(atThird == .unavailable)
            #expect(s.sensors == .notYet)
        }

        /// A1: an idle sensor (nil value) keeps the last valid value for 30 s, then shows nil; exit empties the map.
        @Test func idleSensorHoldsTheLastValueThenExpires() async {
            let clock = VirtualClock(), fake = FakeSocReaders()
            let s = make(fake, clock: clock, interval: 31)
            let runner = Runner()
            var atSecondPass: SensorsState?
            var atThirdPass: SensorsState?
            var mapAtThird = 0
            clock.onSleep = { n in
                if n == 1 { fake.sensors = [SensorReading(kind: .pCores, celsius: nil)] }
                if n == 2 { atSecondPass = s.sensors }                     // t = 1 s: held
                if n == 3 { atThirdPass = s.sensors; mapAtThird = s.lastSensorValues.count; runner.task?.cancel() }   // t = 32 s
            }
            runner.task = Task { await s.run() }
            await runner.task?.value
            #expect(atSecondPass == .rows([SensorReading(kind: .pCores, celsius: 58)]))
            #expect(atThirdPass == .rows([SensorReading(kind: .pCores, celsius: nil)]))
            #expect(mapAtThird == 1)
            #expect(s.sensors == .notYet)
            #expect(s.lastSensorValues.isEmpty)
        }

        // MARK: (3) cancellation

        @Test func cancelFreezesTheCountAndDropsTheBaseline() async {
            let clock = VirtualClock(), fake = FakeSocReaders()
            let s = make(fake, clock: clock)
            let runner = Runner()
            clock.onSleep = { n in if n == 3 { runner.task?.cancel() } }
            runner.task = Task { await s.run() }
            await runner.task?.value
            let frozen = s.readCount, calls = fake.total
            #expect(frozen == 2 && !s.isRunning)
            for _ in 0..<20 { await Task.yield() }
            #expect(s.readCount == frozen && fake.total == calls, "nothing reads after the page unmounted")

            // A reopened page starts from the not-yet state and a new baseline, never from the earlier visit.
            let second = Runner()
            var loadsAfterBaseline: [[Int?]] = []
            var ticksBefore = fake.count("ticks"), ticksAfterBaseline = -1
            clock.onSleep = { n in
                if n == 4 {                      // first sleep of the second run (3 earlier ones)
                    ticksAfterBaseline = fake.count("ticks")
                    loadsAfterBaseline = (s.cores ?? []).map(\.loads).flatMap { $0 }.map { [$0] }
                    #expect(s.gpuRows == .notYet && (s.cores ?? []).allSatisfy { $0.frequency == .notYet })
                    second.task?.cancel()
                }
            }
            ticksBefore = fake.count("ticks")
            second.task = Task { await s.run() }
            await second.task?.value
            #expect(ticksAfterBaseline == ticksBefore + 1)
            #expect(loadsAfterBaseline.allSatisfy { $0 == [nil] })
            #expect(s.readCount == frozen, "the reopened page has not read yet")
            #expect(fake.count("topology") == 1, "setup runs once per sampler")
        }

        // MARK: published values

        @Test func readingPublishesLoadsFrequencyRowsAndPower() async {
            let clock = VirtualClock(), fake = FakeSocReaders()
            fake.clients = [GPUClientSample(pid: 5, name16: "Dock", gpuTimeNs: 0)]
            let s = make(fake, clock: clock)
            let runner = Runner()
            var atBaselineSleep: (power: Double?, rows: GPURowsState, cores: Int?)?
            // The unmount resets the state (D1), so the published values are read before the cancel.
            var shown: (cores: [CoreGroupLoad], rows: GPURowsState, power: Double?, count: Int?, failed: Bool)?
            clock.onSleep = { n in
                if n == 1 { atBaselineSleep = (s.powerW, s.gpuRows, s.cores?.count) }
                if n == 2 {
                    shown = (s.cores ?? [], s.gpuRows, s.powerW, s.gpuCoreCount, s.coreLoadsFailed)
                    runner.task?.cancel()
                }
            }
            runner.task = Task { await s.run() }
            await runner.task?.value
            #expect(atBaselineSleep?.power == 6.8, "power shows from the baseline pass")
            #expect(atBaselineSleep?.rows == .notYet && atBaselineSleep?.cores == 2)
            guard let shown else { Issue.record("no reading captured"); return }
            #expect(shown.count == 8 && shown.power == 6.8 && !shown.failed)
            let cores = shown.cores
            #expect(cores.map(\.group.name) == ["Performance", "Efficiency"])
            #expect(cores[0].loads == [50, 50] && cores[1].loads == [50, 50])
            #expect(cores[0].frequency == .mhz(3950))
            #expect(cores[1].frequency == .idle, "3 % active is under the 5 % idle share")
            guard case .rows(let rows) = shown.rows else { Issue.record("expected rows, got \(shown.rows)"); return }
            #expect(rows.count == 1 && rows[0].id == 5 && rows[0].name == "Dock")
            // 100 ms of GPU time over the 1 s virtual window.
            #expect(abs((rows[0].sharePct ?? 0) - 10) < 1e-6)
        }

        // MARK: Stage 5a: writes follow the shown precision

        /// Records which tracked property changed. `withObservationTracking` fires `onChange` once, on the first change
        /// of anything it read, so each property gets its own registration.
        private final class ChangeLog: @unchecked Sendable {
            private let lock = NSLock()
            private var names: [String] = []
            func add(_ n: String) { lock.lock(); names.append(n); lock.unlock() }
            var all: Set<String> { lock.lock(); defer { lock.unlock() }; return Set(names) }
        }

        /// One GPU client (pid 5), two readings published (the share changes once, 10 % to 5 %), then one registration
        /// per property, `mutate` on the fake, one more reading. Returns the names that changed during that reading.
        private func changesDuringOneReading(mutate: @escaping (FakeSocReaders) -> Void) async -> Set<String> {
            let clock = VirtualClock(), fake = FakeSocReaders()
            fake.clients = [GPUClientSample(pid: 5, name16: "Dock", gpuTimeNs: 0)]
            let s = make(fake, clock: clock)
            let runner = Runner()
            let log = ChangeLog()
            var result: Set<String> = []
            func track(_ name: String, _ read: @escaping () -> Void) {
                withObservationTracking { read() } onChange: { log.add(name) }
            }
            clock.onSleep = { n in
                if n == 3 {
                    // Reading 2 is published: the screen is settled.
                    guard let slot = s.gpuRowSlots[5], let groups = s.coreSlots, groups.count == 2 else {
                        Issue.record("slots missing after two readings"); runner.task?.cancel(); return
                    }
                    #expect(abs((slot.row.sharePct ?? 0) - 5) < 1e-6)
                    track("gpuShape") { _ = s.gpuShape }
                    track("rowSlot") { _ = slot.row }
                    track("coreSlots") { _ = s.coreSlots }
                    for g in groups {
                        track("freq:\(g.group.name ?? "")") { _ = g.frequency }
                        for c in g.cells { track("cell:\(c.id)") { _ = c.load } }
                    }
                    track("powerW") { _ = s.powerW }
                    track("cores") { _ = s.cores }
                    track("gpuRows") { _ = s.gpuRows }
                    mutate(fake)
                }
                if n == 4 {
                    result = log.all
                    runner.task?.cancel()
                }
            }
            runner.task = Task { await s.run() }
            await runner.task?.value
            return result
        }

        @Test func unchangedScreenWritesNothing() async {
            let changed = await changesDuringOneReading { fake in
                fake.power = 6.83                                                     // 6.8 W either way
                fake.frequency = [.performance: FrequencyReading(mhz: 3951, activeShare: 0.99),   // 3.95 GHz either way
                                  .efficiency: FrequencyReading(mhz: 1270, activeShare: 0.03)]
            }
            #expect(changed.isEmpty, "nothing observed may be written, got \(changed.sorted())")
        }

        @Test func shownChangeWritesOnlyItsLeaf() async {
            let changed = await changesDuringOneReading { fake in
                fake.power = 7.0
                fake.frequency = [.performance: FrequencyReading(mhz: 4000, activeShare: 0.99),
                                  .efficiency: FrequencyReading(mhz: 1270, activeShare: 0.03)]
            }
            #expect(changed == ["powerW", "freq:Performance", "cores"], "got \(changed.sorted())")
        }

        @Test func rawGPUShareChangesWriteOnlyTheAffectedRow() async {
            let changed = await changesDuringOneReading { $0.clientStep = 100_000_100 }
            #expect(changed == ["rowSlot", "gpuRows"], "a changed marker keeps the displayed 5.0% and the row shape")
        }

        @Test(arguments: [0.0, 1.0])
        func gpuShareCrossesBoundaryWithinTheDisplayedTenth(low: Double) async throws {
            let high = low + 0.01
            let clock = VirtualClock(), fake = FakeSocReaders()
            fake.clients = [GPUClientSample(pid: 5, name16: "Reader", gpuTimeNs: 0)]
            fake.clientStep = UInt64((low * 20_000_000).rounded())
            let s = make(fake, clock: clock)
            let runner = Runner()
            var before: GPUProcessRow?
            var after: GPUProcessRow?
            var slotShare: Double?
            clock.onSleep = { n in
                if n == 3 {
                    if case .rows(let rows) = s.gpuRows { before = rows.first }
                    fake.clientStep = UInt64((high * 20_000_000).rounded())
                } else if n == 4 {
                    if case .rows(let rows) = s.gpuRows { after = rows.first }
                    slotShare = s.gpuRowSlots[5]?.row.sharePct
                    runner.task?.cancel()
                }
            }
            runner.task = Task { await s.run() }
            await runner.task?.value
            let first = try #require(before)
            let next = try #require(after)
            let firstShare = try #require(first.sharePct)
            let nextShare = try #require(next.sharePct)
            #expect(abs(firstShare - low) < 1e-9 && abs(nextShare - high) < 1e-9)
            #expect(slotShare == nextShare && SocDisplay.sameOnScreen(first, next))
            #expect(SocUsageScale.clients(shares: [firstShare]) == 1)
            #expect(SocUsageScale.clients(shares: [nextShare]) == (low == 0 ? 1 : 10))
            if low == 0 { #expect(SocUsageScale.clientMarker(share: nextShare, scale: 1) == nil) }
        }

        @Test func failedReadsPublishUnavailableNotTheLastValue() async {
            let clock = VirtualClock(), fake = FakeSocReaders()
            fake.clients = [GPUClientSample(pid: 5, name16: "Dock", gpuTimeNs: 0)]
            let s = make(fake, clock: clock)
            let runner = Runner()
            var shown: (Bool, [CoreGroupLoad]?, GPURowsState, Double?)?
            clock.onSleep = { n in
                if n == 2 {                       // after the first good reading: break every source
                    #expect(s.powerW == 6.8)
                    fake.ticksResult = false; fake.clients = nil; fake.power = nil; fake.frequency = nil
                }
                if n == 3 {
                    shown = (s.coreLoadsFailed, s.cores, s.gpuRows, s.powerW)
                    runner.task?.cancel()
                }
            }
            runner.task = Task { await s.run() }
            await runner.task?.value
            #expect(shown?.0 == true)
            #expect(shown?.1?.flatMap(\.loads).allSatisfy { $0 == nil } == true)
            #expect(shown?.1?.allSatisfy { $0.frequency == .unavailable } == true)
            #expect(shown?.2 == .unavailable)
            #expect(shown?.3 == nil)
        }

        @Test func noGpuClientAtAllIsEmptyNotUnavailable() async {
            let clock = VirtualClock(), fake = FakeSocReaders()
            fake.clients = []
            let s = make(fake, clock: clock)
            let runner = Runner()
            var rows: GPURowsState?
            clock.onSleep = { n in if n == 2 { rows = s.gpuRows; runner.task?.cancel() } }
            runner.task = Task { await s.run() }
            await runner.task?.value
            #expect(rows == .empty)
        }

        @Test func thirdCoreTypeAndTypeUnknownHaveNoFrequency() async {
            let clock = VirtualClock(), fake = FakeSocReaders()
            fake.groups = [CoreGroup(name: "Super", count: 2, coreIndices: [0, 1]),
                           CoreGroup(name: "Efficiency", count: 2, coreIndices: [2, 3])]
            let s = make(fake, clock: clock)
            let runner = Runner()
            var frequencies: [FrequencyState]?
            clock.onSleep = { n in if n == 2 { frequencies = s.cores?.map(\.frequency); runner.task?.cancel() } }
            runner.task = Task { await s.run() }
            await runner.task?.value
            #expect(frequencies == [.unavailable, .idle])
        }

        // MARK: fixture

        @Test func fixtureLocksTheSamplerAgainstThePageTask() async {
            let clock = VirtualClock(), fake = FakeSocReaders()
            let s = make(fake, clock: clock)
            s.applyFixture(SocLiveFixture(cores: nil, gpuRows: .empty, powerW: 12.5, gpuCoreCount: 10))
            await s.run()   // returns at once: a fixture build starts no tick
            #expect(fake.total == 0 && clock.sleeps.isEmpty && !s.isRunning)
            #expect(s.powerW == 12.5 && s.gpuRows == .empty && s.gpuCoreCount == 10)
        }

        // MARK: (4) the views exist only on the SoC page

        @Test func chartHoverAndBarsAreMountedOnlyOnTheSoCPage() throws {
            VisualFixture.forced = true
            defer { VisualFixture.forced = false }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("md-soc-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let model = AppModel(dataDirectory: dir)
            model.applyVisualFixture()
            let width = LiveWindowWidth(1150)
            let router = NavigationRouter()
            let host = SocHost(MacContentView(model: model, router: router, width: width,
                                            tier: .initial(width: 1150), breakpoints: PageBreakpoints(width: 1150)))
            defer { host.close() }
            let homeBars = host.barViews
            #expect(host.hoverViews == 0)
            router.isReportShown = true
            host.settle()
            #expect(host.barViews == homeBars - 2, "the two SoC tracks stop beneath Report")
            router.isReportShown = false
            host.settle()
            #expect(host.barViews == homeBars)
            router.navigate(to: Destination(.cpu))
            host.settle()
            #expect(host.hoverViews == 1)
            let collapsedBars = host.barViews
            #expect(collapsedBars > 0, "the CPU breakdown mounts without individual core tracks")
            #expect(!model.socLive.isRunning && model.socLive.readCount == 0)
            router.isReportShown = true
            host.settle()
            #expect(host.hoverViews == 0 && host.barViews == 0)
            #expect(!model.socLive.isRunning && model.socLive.readCount == 0)
            router.isReportShown = false
            host.settle()
            #expect(host.hoverViews == 1 && host.barViews == collapsedBars)
            router.back()
            host.settle()
            #expect(host.hoverViews == 0 && host.barViews == homeBars)

            model.applySocR18Fixture(try #require(SocR18Fixture(state: "per-core")))
            router.navigate(to: Destination(.cpu))
            host.settle()
            #expect(host.hoverViews == 1)
            router.back()
            host.settle()
            #expect(host.hoverViews == 0 && host.barViews == homeBars)
            #expect(!model.socLive.isRunning && model.socLive.readCount == 0)
        }

        @Test func offscreenUsageAndCoresRestoreIntrinsicallyWithoutLiveReads() throws {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("md-soc-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let model = AppModel(dataDirectory: dir)
            model.applySocR18Fixture(try #require(SocR18Fixture(state: "per-core")))
            let probe = SocViewportProbe()
            let host = SocHost(ScrollViewReader { proxy in
                ScrollView {
                    VStack {
                        SoCCards(model: model).id(SocViewportProbe.Target.usage)
                        SocCoresCard(model: model).id(SocViewportProbe.Target.cores)
                        SocViewportContent(read: probe.read) { value, _ in
                            Color.clear.frame(height: 20).onChange(of: value, initial: true) { _, value in
                                probe.presented = value
                            }
                        }
                        Color.clear.frame(height: 950).id(SocViewportProbe.Target.end)
                    }
                    .environment(\.socInScrollViewport, true)
                }
                .onChange(of: probe.target) { _, target in proxy.scrollTo(target, anchor: .top) }
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, height in
                    probe.contentHeight = height
                }
            })
            defer { host.close() }

            #expect(host.hoverViews == 1)
            probe.target = .cores
            host.settle()
            #expect(host.hoverViews == 0 && host.barViews >= 8, "visible disclosure mounts its core tracks")
            #expect(probe.presented == 10 && probe.reads > 0)

            probe.target = .end
            host.settle()
            let hiddenReads = probe.reads
            let height = try #require(probe.contentHeight)
            #expect(host.hoverViews == 0 && host.barViews == 0)
            probe.value = 20
            model.load = [80, 40, 20]
            model.gpuUtil = nil
            model.gpuHistory = []
            model.socLive.applyFixture(SocLiveFixture(cores: nil, gpuRows: .unavailable))
            host.settle()
            #expect(probe.reads == hiddenReads && probe.presented == 10)
            #expect(probe.contentHeight == height && host.hoverViews == 0 && host.barViews == 0)

            probe.target = .cores
            host.settle()
            #expect(probe.reads > hiddenReads && probe.presented == 20 && host.barViews == 0)
            probe.target = .usage
            host.settle()
            #expect(host.hoverViews == 1 && host.barViews > 0)
        }

        @Test func lowerUsageKeepsUpdatingWhileHistoryAccumulatesOffscreen() throws {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("md-soc-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let (defaults, name) = makeIsolatedDefaults()
            defer { removeIsolatedDefaults(defaults, name) }
            let settings = AppSettings(defaults: defaults)
            settings.fastIntervalSeconds = 2
            let model = AppModel(dataDirectory: dir, settings: settings)
            let restoration = SocRouteRestoration()
            model.applySocR18Fixture(try #require(SocR18Fixture(state: "first")), pinLocale: false)
            let host = SocHost(ScrollView {
                VStack {
                    SoCCards(model: model, restoration: restoration)
                    Color.clear.frame(height: 500)
                }
                .environment(\.socInScrollViewport, true)
            }, height: 175)
            defer { host.close() }
            #expect(host.hoverViews == 0 && restoration.usageLayout?.waiting == true)

            model.applySocR18Fixture(try #require(SocR18Fixture(state: "normal")), pinLocale: false)
            host.settle()
            #expect(host.hoverViews == 1)
            let initial = try #require(model.socChartCache.series)
            let layout = try #require(restoration.usageLayout)
            try host.scroll(to: SocLoadChart.bodyHeight + 100)
            #expect(host.hoverViews == 0 && host.barViews > 0)
            let originalFills = host.barFillWidths

            var expected = initial.hoverSamples
            for index in 1...3 {
                let t = initial.windowEnd.addingTimeInterval(Double(2 * index))
                let cpu = Double(40 + index)
                let gpu = 50 + index
                model.fixtureNow = t
                model.lastSampleAt = t
                model.cpu = CPUUsage(user: cpu, sys: 0, idle: 100 - cpu)
                model.load = [Double(index * 10), 4, 2]
                AppModel.appendTrimmed(&model.cpuHistory, (t, cpu))
                model.recordGPUSample(gpu, at: t)
                expected.append(SocChartSample(t: t, cpu: cpu, gpu: Double(gpu)))
                host.settle()
                #expect(host.hoverViews == 0 && restoration.usageLayout == layout)
                #expect(model.socChartCache.series == initial, "publishing fast readings must leave the hidden plot cache untouched")
            }
            #expect(host.barFillWidths != originalFills, "visible register fills follow the readings while the plot is hidden")
            #expect(model.cpuHistory.count == 61 && model.gpuHistory.count == 61)
            try host.scroll(to: 0)
            #expect(host.hoverViews == 1)
            let returned = try #require(model.socChartCache.series)
            #expect(returned.hoverSamples == Array(expected.suffix(61)))
            #expect(returned.cpu.count == 1 && returned.gpu.count == 1, "scrolling introduces no gaps")
        }

        @Test func lowerUsageRecoversGPUAndHoldsItThroughMissingReadings() throws {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("md-soc-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let (defaults, name) = makeIsolatedDefaults()
            defer { removeIsolatedDefaults(defaults, name) }
            let settings = AppSettings(defaults: defaults)
            settings.fastIntervalSeconds = 2
            let model = AppModel(dataDirectory: dir, settings: settings)
            model.applySocR18Fixture(try #require(SocR18Fixture(state: "no-gpu")), pinLocale: false)
            let restoration = SocRouteRestoration()
            let probe = SocViewportProbe()
            let host = SocHost(ScrollView {
                VStack {
                    SoCCards(model: model, restoration: restoration)
                    Color.clear.frame(height: 500)
                }
                .environment(\.socInScrollViewport, true)
            }.onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, height in
                probe.contentHeight = height
            }, height: 175)
            defer { host.close() }
            let initial = try #require(model.socChartCache.series)
            let layout = try #require(restoration.usageLayout)
            #expect(!layout.hasGPU && host.hoverViews == 1)
            try host.scroll(to: SocLoadChart.cpuOnlyHeight + SocLoadChart.stripHeight + 100)
            #expect(host.hoverViews == 0 && host.barViews > 0 && restoration.usageRegisterHasGPU == false)
            let cpuOnlyHeight = try #require(probe.contentHeight)

            func tick(after seconds: Double, gpu: Int?) -> SocChartSample {
                let time = initial.windowEnd.addingTimeInterval(seconds)
                model.fixtureNow = time
                model.lastSampleAt = time
                AppModel.appendTrimmed(&model.cpuHistory, (time, 42))
                model.recordGPUSample(gpu, at: time)
                host.settle()
                #expect(host.hoverViews == 0 && restoration.usageLayout == layout)
                #expect(model.socChartCache.series == initial)
                return SocChartSample(t: time, cpu: 42, gpu: gpu.map(Double.init))
            }

            _ = tick(after: 2, gpu: 0)
            let gpuHeight = try #require(probe.contentHeight)
            #expect(restoration.usageRegisterHasGPU == true && gpuHeight > cpuOnlyHeight)
            _ = tick(after: 4, gpu: nil)
            #expect(restoration.usageRegisterHasGPU == true && probe.contentHeight == gpuHeight)
            _ = tick(after: 122, gpu: nil)
            #expect(restoration.usageRegisterHasGPU == true, "exactly 120 seconds belongs to the window")
            let expired = tick(after: 124, gpu: nil)
            #expect(restoration.usageRegisterHasGPU == false && probe.contentHeight == cpuOnlyHeight)
            let recovery = tick(after: 126, gpu: 39)
            let gap = tick(after: 128, gpu: nil)
            let resumed = tick(after: 130, gpu: 41)
            #expect(restoration.usageRegisterHasGPU == true)

            try host.scroll(to: 0)
            #expect(host.hoverViews == 1 && restoration.usageLayout?.hasGPU == true)
            let returned = try #require(model.socChartCache.series)
            #expect(Array(returned.hoverSamples.suffix(4)) == [expired, recovery, gap, resumed])
            #expect(returned.gpu.count == 2, "the missing GPU attempt splits the resumed plot")
        }

        @Test func coverAndRevealRestoresDeepOffsetWithExpandedCores() throws {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("md-soc-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let (defaults, name) = makeIsolatedDefaults()
            defer { removeIsolatedDefaults(defaults, name) }
            let model = AppModel(dataDirectory: dir, settings: AppSettings(defaults: defaults))
            model.applySocR18Fixture(try #require(SocR18Fixture(state: "per-core")), pinLocale: false)
            let router = NavigationRouter()
            router.navigate(to: Destination(.cpu))
            let restoration = router.socRouteRestoration
            restoration.coresExpanded = true
            let probe = SocViewportProbe()
            let host = SocHost(SocViewportFrame(probe: probe) {
                MacContentView(model: model, router: router, width: LiveWindowWidth(1150),
                               tier: .initial(width: 1150), breakpoints: PageBreakpoints(width: 1150))
            }, height: 650)
            defer { host.close() }
            try host.scroll(to: 560)
            let cores = try #require(restoration.coresPresentation)
            #expect(cores.canDisclose && host.barViews >= 8)
            try host.scroll(to: 4000)
            let savedY = try #require(restoration.scrollY)
            let before = try #require(host.scrollY)
            #expect(savedY > 800 && host.hoverViews == 0)

            router.isReportShown = true
            host.settle()
            #expect(host.barViews == 0 && restoration.appeared)
            model.gpuUtil = nil
            model.gpuHistory = []
            model.load = [80, 40, 20]
            model.socLive.applyFixture(SocLiveFixture(cores: nil, gpuRows: .unavailable, sensors: model.socLive.sensors))
            router.isReportShown = false
            host.settle()
            #expect(router.socRouteRestoration === restoration && restoration.coresExpanded == true)
            #expect(restoration.coresPresentation == cores && restoration.usageLayout?.hasGPU == true)
            let restoredY = try #require(restoration.scrollY)
            let after = try #require(host.scrollY)
            #expect(abs(restoredY - savedY) < 1 && abs(after - before) < 1 && host.hoverViews == 0)

            router.isReportShown = true
            host.settle()
            probe.viewportHeight = 650
            router.isReportShown = false
            host.settle()
            let tallerViewportY = try #require(host.scrollY)
            let settledY = try #require(restoration.scrollY)
            #expect(tallerViewportY > 0 && tallerViewportY < savedY - 1 && abs(settledY - tallerViewportY) < 1)
            #expect(router.socRouteRestoration === restoration && restoration.coresExpanded == true)

            probe.viewportHeight = 420
            host.settle()
            let expandedY = try #require(host.scrollY)
            #expect(abs(expandedY - tallerViewportY) < 1, "a larger range must not retrigger the original target")

            router.navigate(to: Destination(.cpu, focus: .cpu))
            host.settle()
            let usageY = try #require(restoration.scrollY)
            #expect(usageY < 40 && host.hoverViews == 1)
            #expect(restoration.usageLayout?.hasGPU == false)
        }

        @Test func remountRecoversTheSavedOffsetWhenVisibleUsageGrows() throws {
            struct Landing: Equatable {
                let offset: CGFloat
                let limit: CGFloat
            }
            var landings: [Landing] = []
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("md-soc-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let (defaults, name) = makeIsolatedDefaults()
            defer { removeIsolatedDefaults(defaults, name) }
            let model = AppModel(dataDirectory: dir, settings: AppSettings(defaults: defaults))
            model.applySocR18Fixture(try #require(SocR18Fixture(state: "no-gpu")), pinLocale: false)
            let router = NavigationRouter()
            router.navigate(to: Destination(.cpu))
            let restoration = router.socRouteRestoration
            let probe = SocViewportProbe()
            probe.viewportHeight = 800
            let host = SocHost(SocViewportFrame(probe: probe) {
                MacContentView(model: model, router: router, width: LiveWindowWidth(1150),
                               tier: .initial(width: 1150), breakpoints: PageBreakpoints(width: 1150))
                    .onScrollGeometryChange(for: Landing.self) { geometry in
                        Landing(offset: geometry.contentOffset.y + geometry.contentInsets.top,
                                limit: geometry.contentSize.height + geometry.contentInsets.top
                                    + geometry.contentInsets.bottom - geometry.containerSize.height)
                    } action: { _, landing in
                        landings.append(landing)
                    }
            }, height: 2200)
            defer { host.close() }
            try host.scroll(to: 120)
            let target = try #require(restoration.scrollY)
            let originalLimit = try #require(landings.last?.limit)
            try #require(originalLimit > target && abs(target - 120) < 1 && restoration.usageLayout?.hasGPU == false)

            router.isReportShown = true
            host.settle()
            // The retained CPU-only layout will fall 40 pt short in the taller viewport.
            // The GPU reading becomes visible only when the page resumes reading live content.
            probe.viewportHeight += originalLimit - target + 40
            landings.removeAll()
            let time = try #require(model.gpuHistory.last?.0).addingTimeInterval(2)
            model.fixtureNow = time
            model.lastSampleAt = time
            model.recordGPUSample(27, at: time)
            router.isReportShown = false
            host.settle()
            let final = try #require(landings.last)
            #expect(landings.contains { abs($0.limit - (target - 40)) < 1 && abs($0.offset - $0.limit) < 1 })
            #expect(final.limit > target && restoration.usageLayout?.hasGPU == true)
            let visible = try #require(host.scrollY)
            let persisted = try #require(restoration.scrollY)
            #expect(abs(visible - target) < 1 && abs(persisted - target) < 1,
                    "landings \(landings), target \(target), visible \(visible), saved \(persisted)")
        }

        @Test func seededAlertRevealsTheWarningFromALink() throws {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("md-soc-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let (defaults, name) = makeIsolatedDefaults()
            defer { removeIsolatedDefaults(defaults, name) }
            let model = AppModel(dataDirectory: dir, settings: AppSettings(defaults: defaults))
            model.applySocR18Fixture(try #require(SocR18Fixture(state: "alert-target")), pinLocale: false)
            let router = NavigationRouter()
            router.navigate(to: Destination(.cpu, focus: .cpu))
            var events: [SocWarningNoteEvent] = []
            let host = SocHost(CPUPage(model: model, router: router, onWarningNoteEvent: { events.append($0) }))
            defer { host.close() }
            let restoration = router.socRouteRestoration
            let since = try #require(restoration.usageReadings?.warningSince)
            #expect(restoration.usageReadings?.warningMinutes != nil)
            #expect(restoration.pendingFocus(in: router.destination, serial: router.navigationSerial) == nil)
            let y = try #require(restoration.scrollY)
            #expect(y > 16, "seeded warning activation reveals the CPU group below the bar")
            let expected: [SocWarningNoteEvent] = [.keyboardFocusAssigned(since), .accessibilityFocusAssigned(since)]
            let revealed = try #require(events.firstIndex(of: .visibility(.full, since)))
            let firstAssignment = try #require(events.firstIndex(of: .keyboardFocusAssigned(since)))
            #expect(revealed < firstAssignment)

            try host.scroll(to: 4000)
            try host.scroll(to: y)
            #expect(events.filter { $0 == .visibility(.full, since) }.count >= 2)
            let assignments = events.filter { event in
                switch event {
                case .visibility: false
                case .keyboardFocusAssigned, .accessibilityFocusAssigned: true
                }
            }
            #expect(assignments == expected)
        }

        @Test func visiblePageSamplesAndRestartsAfterReport() async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let suite = "SocLiveSamplerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let fake = FakeSocReaders()
            let time = TimeSource(now: { Date() }, sleep: { duration in
                try? await Task.sleep(for: duration == .seconds(1) ? .milliseconds(10) : .seconds(60))
            })
            let model = AppModel(dataDirectory: directory, settings: AppSettings(defaults: defaults), time: time,
                                 socReaders: fake.readers)
            _ = model.gate.update(windows: [.init(isPanel: false, isVisible: true, isOnScreen: true)], appActive: true)
            let router = NavigationRouter()
            let host = SocHost(MacContentView(model: model, router: router, width: LiveWindowWidth(1150),
                                            tier: .initial(width: 1150), breakpoints: PageBreakpoints(width: 1150)))
            defer { host.close() }

            func settle(until reached: () -> Bool) async {
                let clock = ContinuousClock()
                let deadline = clock.now + .seconds(2)
                while !reached() && clock.now < deadline {
                    host.settle(0.01)
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }

            #expect(fake.total == 0 && !model.socLive.isRunning)
            router.navigate(to: Destination(.cpu))
            await settle { model.socLive.readCount == 1 }
            try #require(model.socLive.isRunning && model.socLive.readCount == 1 && fake.count("ticks") == 2)

            router.isReportShown = true
            await settle { !model.socLive.isRunning }
            #expect(!model.socLive.isRunning && fake.count("ticks") == 2)
            router.isReportShown = false
            await settle { model.socLive.readCount == 2 }
            try #require(model.socLive.isRunning && model.socLive.readCount == 2 && fake.count("ticks") == 4)
            #expect(fake.count("gpuCoreCount") == 1, "resume takes a fresh baseline and reuses setup")

            router.back()
            await settle { !model.socLive.isRunning }
            #expect(!model.socLive.isRunning && model.socLive.readCount == 2 && fake.count("ticks") == 4)
        }

        @Test func r18FixtureIsIsolatedAndKeepsOneRankEnvelope() async throws {
            let fixture = try #require(SocR18Fixture(state: "confirm"))
            #expect(SocR18Fixture.states.count == 79 && Set(SocR18Fixture.states).count == 79)
            #expect(SocR18Fixture.launch(["Moonport", "-fixtureSocState", "confirm"]) == nil)
            let first = try #require(fixture.processRows.first)
            let protected = try #require(fixture.processRows.dropFirst().first)
            let transport = fixture.transport
            let inspection = try #require(transport.inspect(first.id))
            #expect(fixture.count == 412 && fixture.processRows.count == 8)
            #expect(transport.mode == .fixture && inspection.target == .fixture(first.token))
            #expect(transport.inspect(protected.id)?.canForce == false)
            #expect(await transport.request(.force, original: inspection) == .cancelled)
            #expect(await transport.request(.force, original: inspection, confirmed: true) == .sent)
            #expect(transport.verifyExit(of: first.id) == .exited)
            #expect(throws: (any Error).self) {
                try SocR18Fixture.Record(["state": "confirm", "processes": [["token": "same", "name": "a"],
                                                                          ["token": "same", "name": "b"]]])
            }
        }

        @Test func r18FixtureVerifiedExitChangesBothPrefixesAndCount() async throws {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("md-soc-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let clock = VirtualClock()
            let model = AppModel(dataDirectory: dir, time: clock.source)
            model.applyVisualFixture()
            model.applySocR18Fixture(try #require(SocR18Fixture(state: "confirm")))
            let id = try #require(model.topCPU.first?.instance)
            let transport = try #require(model.socFixtureTransport)
            let request = try #require(await model.inspectSocProcess(id, transport: transport))
            #expect(await model.requestSocProcess(.force, inspection: request, transport: transport) == .cancelled)
            #expect(model.processCount == 412)
            #expect(await model.requestSocProcess(.force, inspection: request, confirmed: true, transport: transport) == .exited)
            #expect(model.processCount == 411 && model.topCPU.count == 7 && model.topMem.count == 7)
            #expect(model.topCPU.allSatisfy { $0.instance != id } && model.topMem.allSatisfy { $0.instance != id })
            model.removeExitedSocFixtureProcess(id)
            #expect(model.processCount == 411 && model.topCPU.count == 7 && model.topMem.count == 7)
            model.advanceSocFixture()
            #expect(model.processCount == 411 && model.topCPU.allSatisfy { $0.instance != id })
        }
    }
}
