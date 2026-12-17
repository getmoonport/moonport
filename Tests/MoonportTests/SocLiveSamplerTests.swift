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

private let liveEnabled = ProcessInfo.processInfo.environment["MACDASH_LIVE"] == "1"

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

/// The page can establish each baseline, but the second pass cannot run until
/// the test releases the one-second wait.
private final class OwnedSocClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = Date(timeIntervalSince1970: 1_800_000_000)
    private var waits = 0
    private var released = 0

    var baselines: Int { lock.withLock { waits } }

    func releaseBaseline() { lock.withLock { released = waits } }
    func advanceSuspension() { lock.withLock { instant.addTimeInterval(120) } }

    var source: TimeSource {
        TimeSource(now: { self.lock.withLock { self.instant } }, sleep: { duration in
            guard duration == .seconds(1) else {
                try? await Task.sleep(for: .seconds(60))
                return
            }
            let attempt = self.lock.withLock {
                self.waits += 1
                return self.waits
            }
            while !Task.isCancelled && self.lock.withLock({ self.released < attempt }) {
                try? await Task.sleep(for: .milliseconds(2))
            }
            guard !Task.isCancelled else { return }
            self.lock.withLock { self.instant.addTimeInterval(1) }
        })
    }
}

private final class FirstSocReadHold: @unchecked Sendable {
    private let lock = NSLock()
    private let proceed = DispatchSemaphore(value: 0)
    private var count = 0

    var arrivals: Int { lock.withLock { count } }

    func enter() {
        let first = lock.withLock { count += 1; return count == 1 }
        if first { _ = proceed.wait(timeout: .now() + .seconds(10)) }
    }

    func release() { proceed.signal() }
}

private final class SocTickTimes: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [TimeInterval] = []

    func record() { lock.withLock { values.append(ProcessInfo.processInfo.systemUptime) } }
    var times: [TimeInterval] { lock.withLock { values } }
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
    var inspectionSurfaces: Int { window.contentView.map { count($0) { $0 is SocInspectionSurface.Surface } } ?? 0 }

    func firstView<V: NSView>(_ type: V.Type) -> V? {
        func find(in view: NSView) -> V? {
            if let match = view as? V { return match }
            for child in view.subviews {
                if let match = find(in: child) { return match }
            }
            return nil
        }
        return window.contentView.flatMap(find(in:))
    }
    var stillViews: Int {
        window.contentView.map { count($0) { $0.identifier?.rawValue == "mac-viewport-still" } } ?? 0
    }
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
            waitForSocView(host.settle) { host.stillViews == 1 && host.barViews == 0 }
            #expect(host.barViews == 0 && host.stillViews == 1, "Home leaves only the inert viewport beneath Report")
            router.isReportShown = false
            waitForSocView(host.settle) { host.stillViews == 0 && host.barViews == homeBars }
            #expect(host.barViews == homeBars && host.stillViews == 0)
            router.navigate(to: Destination(.cpu))
            waitForSocView(host.settle) { host.hoverViews == 1 && host.barViews > 0 }
            #expect(host.hoverViews == 1)
            let collapsedBars = host.barViews
            #expect(collapsedBars > 0, "the CPU breakdown mounts without individual core tracks")
            #expect(!model.socLive.isRunning && model.socLive.readCount == 0)
            router.isReportShown = true
            waitForSocView(host.settle) { host.stillViews == 1 && host.barViews == 0 }
            #expect(host.hoverViews == 0 && host.barViews == 0 && host.stillViews == 1)
            #expect(!model.socLive.isRunning && model.socLive.readCount == 0)
            router.isReportShown = false
            waitForSocView(host.settle) { host.hoverViews == 1 && host.barViews == collapsedBars }
            #expect(host.hoverViews == 1 && host.barViews == collapsedBars && host.stillViews == 0)
            router.back()
            waitForSocView(host.settle) { host.hoverViews == 0 && host.barViews == homeBars }
            #expect(host.hoverViews == 0 && host.barViews == homeBars)

            model.applySocR18Fixture(try #require(SocR18Fixture(state: "per-core")))
            router.navigate(to: Destination(.cpu))
            waitForSocView(host.settle) { host.hoverViews == 1 }
            #expect(host.hoverViews == 1)
            router.back()
            waitForSocView(host.settle) { host.hoverViews == 0 && host.barViews == homeBars }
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
            waitForSocView(host.settle) { host.barViews >= 8 && probe.presented == 10 }
            #expect(host.hoverViews == 0 && host.barViews >= 8, "visible disclosure mounts its core tracks")
            #expect(probe.presented == 10 && probe.reads > 0)

            probe.target = .end
            waitForSocView(host.settle) { host.hoverViews == 0 && host.barViews == 0 }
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
            waitForSocView(host.settle) { probe.presented == 20 }
            #expect(probe.reads > hiddenReads && probe.presented == 20 && host.barViews == 0)
            probe.target = .usage
            waitForSocView(host.settle) { host.hoverViews == 1 && host.barViews > 0 }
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
            waitForSocView(host.settle) { host.hoverViews == 1 }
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

        @Test func homeCoverKeepsOneStillAndRestoresItsScrollOffset() async throws {
            let fake = FakeSocReaders()
            try await withOwnedSampler(readers: fake.readers, time: .live) { model in
                model.applySocR18Fixture(try #require(SocR18Fixture(state: "per-core")), pinLocale: false)
                let router = NavigationRouter()
                let host = SocHost(MacContentView(model: model, router: router, width: LiveWindowWidth(1150),
                                                tier: .initial(width: 1150), breakpoints: PageBreakpoints(width: 1150)),
                                   height: 480)
                defer { host.close() }
                try host.scroll(to: 180)
                let before = try #require(host.scrollY)
                let saved = router.homeScrollY
                try #require(before > 0 && abs(saved - before) < 1)
                router.isReportShown = true
                waitForSocView(host.settle) { host.stillViews == 1 && host.scrollY == nil }
                #expect(host.stillViews == 1 && host.scrollY == nil && router.homeScrollY == saved)
                router.isReportShown = false
                waitForSocView(host.settle) { host.stillViews == 0 && host.scrollY != nil }
                let after = try #require(host.scrollY)
                #expect(host.stillViews == 0 && abs(after - before) < 1 && abs(router.homeScrollY - before) < 1)
                #expect(fake.total == 0)
            }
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
            waitForSocView(host.settle) { host.barViews == 0 && restoration.appeared }
            #expect(host.barViews == 0 && restoration.appeared)
            model.gpuUtil = nil
            model.gpuHistory = []
            model.load = [80, 40, 20]
            model.socLive.applyFixture(SocLiveFixture(cores: nil, gpuRows: .unavailable, sensors: model.socLive.sensors))
            router.isReportShown = false
            waitForSocView(host.settle) { host.scrollY.map { abs($0 - before) < 1 } == true }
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
            waitForSocView(host.settle) { host.hoverViews == 1 && (host.scrollY ?? .infinity) < 40 }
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
            var warningFocusedBeforePlacement = false
            let host = SocHost(CPUPage(model: model, router: router, onWarningNoteEvent: { event in
                events.append(event)
                if case .keyboardFocusAssigned = event,
                   router.socRouteRestoration.pendingFocus(in: router.destination, serial: router.navigationSerial) != nil {
                    warningFocusedBeforePlacement = true
                }
            }))
            defer { host.close() }
            let restoration = router.socRouteRestoration
            let since = try #require(restoration.usageReadings?.warningSince)
            #expect(restoration.usageReadings?.warningMinutes != nil)
            #expect(restoration.pendingFocus(in: router.destination, serial: router.navigationSerial) == nil)
            let y = try #require(restoration.scrollY)
            #expect(!warningFocusedBeforePlacement)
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

        @Test func reportRetainsReadingsAndResumesWithAFreshPair() async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let (defaults, suite) = makeIsolatedDefaults()
            defer { removeIsolatedDefaults(defaults, suite) }
            let fake = FakeSocReaders()
            fake.clients = [GPUClientSample(pid: 31005, name16: "Synthetic GPU", gpuTimeNs: 0)]
            fake.tickSequence = [(100, 100), (150, 150), (20_000, 40_000), (20_075, 40_025)].map { user, idle in
                Array(repeating: CoreTicks(user: UInt64(user), system: 0, idle: UInt64(idle), nice: 0), count: 4)
            }
            let clock = OwnedSocClock()
            let model = AppModel(dataDirectory: directory, settings: AppSettings(defaults: defaults), time: clock.source,
                                 socReaders: fake.readers)
            let router = NavigationRouter()
            let host = SocHost(MacContentView(model: model, router: router, width: LiveWindowWidth(1150),
                                            tier: .initial(width: 1150), breakpoints: PageBreakpoints(width: 1150)))
            defer { host.close() }
            let live = model.socLive

            func requireReading(_ load: Int) throws {
                let cells = (live.coreSlots ?? []).flatMap { $0.cells.map(\.load) }
                #expect(cells == Array(repeating: load, count: 4))
                #expect(live.hasCoreReading && !live.coreLoadsFailed)
                #expect(live.groupMeans.values.sorted() == [Double(load), Double(load)])
                #expect(live.coreSlots?.map(\.frequency) == [.mhz(3950), .idle])
                #expect(live.gpuShape == .rows([31005]) && live.gpuCoreCount == 8)
                guard case .rows(let rows) = live.gpuRows else { Issue.record("Expected one GPU row"); return }
                #expect(rows.map(\.id) == [31005])
                let share = try #require(live.gpuRowSlots[31005]?.row.sharePct)
                #expect(abs(share - 10) < 0.001)
                #expect(live.powerW == 6.8 && live.sensors == .rows([SensorReading(kind: .pCores, celsius: 58)]))
            }

            #expect(fake.total == 0 && !live.isRunning && !host.window.isVisible)
            router.navigate(to: Destination(.cpu))
            try await waitForOwnedSampler(host: host) { clock.baselines == 1 }
            clock.releaseBaseline()
            try await waitForOwnedSampler(host: host) { live.readCount == 1 }
            try requireReading(50)
            let coreSlot = try #require(live.coreSlots?.first)
            let gpuSlot = try #require(live.gpuRowSlots[31005])

            router.isReportShown = true
            try await waitForOwnedSampler(host: host) { !live.isRunning && host.stillViews == 1 }
            let suspendedCalls = fake.total
            #expect(fake.count("ticks") == 2 && live.readCount == 1 && host.stillViews == 1)
            clock.advanceSuspension()
            try await Task.sleep(for: .milliseconds(30))
            #expect(fake.total == suspendedCalls)
            try requireReading(50)

            router.isReportShown = false
            try await waitForOwnedSampler(host: host) { clock.baselines == 2 }
            #expect(fake.count("ticks") == 3 && live.readCount == 1)
            try requireReading(50)
            #expect(live.coreSlots?.first === coreSlot && live.gpuRowSlots[31005] === gpuSlot)
            clock.releaseBaseline()
            try await waitForOwnedSampler(host: host) { live.readCount == 2 && host.stillViews == 0 }
            try requireReading(75)
            #expect(fake.count("ticks") == 4 && fake.count("topology") == 1 && fake.count("gpuCoreCount") == 1)

            router.isReportShown = true
            try await waitForOwnedSampler(host: host) { !live.isRunning }
            try requireReading(75)
            router.back()
            router.back()
            try await waitForOwnedSampler(host: host) { live.gpuShape == .notYet }
            #expect(fake.count("ticks") == 4 && live.readCount == 2)
            #expect(!live.hasCoreReading && !live.coreLoadsFailed && live.groupMeans.isEmpty)
            #expect(live.coreSlots?.flatMap { $0.cells.map(\.load) } == [nil, nil, nil, nil])
            #expect(live.gpuRowSlots.isEmpty && live.powerW == nil && live.sensors == .notYet)
        }

        private func waitForOwnedSampler(host: SocHost? = nil, _ reached: () -> Bool) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(5)
            while !reached() && clock.now < deadline {
                host?.settle(0.01)
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(reached())
        }

        @Test func coveredDestinationUsesTheNewCardPlacementOnce() async throws {
            try await withOwnedSampler(readers: FakeSocReaders().readers, time: .live) { model in
                model.applySocR18Fixture(try #require(SocR18Fixture(state: "per-core")), pinLocale: false)
                let router = NavigationRouter()
                let destination = Destination(.cpu, focus: .procs)
                router.navigate(to: destination)
                let host = SocHost(MacContentView(model: model, router: router, width: LiveWindowWidth(1150),
                                                tier: .initial(width: 1150), breakpoints: PageBreakpoints(width: 1150)))
                defer { host.close() }
                let openOffset = try #require(host.scrollY)
                try #require(openOffset > 300)
                try host.scroll(to: 0)
                router.isReportShown = true
                waitForSocView(host.settle) { host.stillViews == 1 }
                #expect(host.stillViews == 1)
                router.navigate(to: destination)
                waitForSocView(host.settle) { host.stillViews == 0 && host.scrollY.map { abs($0 - openOffset) < 1 } == true }
                let linkedOffset = try #require(host.scrollY)
                #expect(host.stillViews == 0 && abs(linkedOffset - openOffset) < 1)
                #expect(router.socRouteRestoration.pendingFocus(in: destination, serial: router.navigationSerial) == nil)
                try host.scroll(to: 140)
                router.isReportShown = true
                waitForSocView(host.settle) { host.stillViews == 1 }
                router.isReportShown = false
                waitForSocView(host.settle) { host.stillViews == 0 && host.scrollY.map { abs($0 - 140) < 1 } == true }
                let resumedOffset = try #require(host.scrollY)
                #expect(abs(resumedOffset - 140) < 1 && host.stillViews == 0)
            }
        }

        @Test func staticHomeFixtureRevealsSectionsOnlyOnItsFirstEligibleLayout() async throws {
            try await withOwnedSampler(readers: FakeSocReaders().readers, time: .live) { model in
                model.applySocR18Fixture(try #require(SocR18Fixture(state: "home-tile")), pinLocale: false)
                let router = NavigationRouter(), probe = SocViewportProbe()
                probe.value = 0
                let host = SocHost(SocViewportFrame(probe: probe) {
                    MacContentView(model: model, router: router, width: LiveWindowWidth(1150),
                                   tier: .initial(width: 1150), breakpoints: PageBreakpoints(width: 1150),
                                   socVisible: probe.value > 0)
                })
                defer { host.close() }
                #expect(router.homeScrollY == 0)
                probe.value = 1
                waitForSocView(host.settle) { router.homeScrollY > 140 }
                #expect(router.homeScrollY > 140)
                try host.scroll(to: 120)
                probe.value = 0
                host.settle()
                probe.value = 1
                host.settle()
                let y = try #require(host.scrollY)
                #expect(abs(y - 120) < 1 && abs(router.homeScrollY - y) < 1)
            }
        }

        @Test func restoredProcessLayoutDefersFixtureInspectionUntilInputIsActive() async throws {
            try await withOwnedSampler(readers: FakeSocReaders().readers, time: .live) { model in
                let fixture = try #require(SocR18Fixture(state: "open"))
                model.applySocR18Fixture(fixture, pinLocale: false)
                let restoration = SocRouteRestoration(), probe = SocViewportProbe(), reads = SocTickTimes()
                let first = try #require(model.topCPU.first?.instance)
                restoration.inspectedProcess = first
                restoration.processOrder = model.topCPU.compactMap(\.instance)
                probe.value = 0
                let original = fixture.transport
                let synthetic = SocActionTransport(mode: .fixture, inspect: {
                    reads.record()
                    return original.inspect($0)
                }, send: { _, _ in Issue.record("Inspection sent a fixture action"); return .refused },
                    verify: { _ in .absent })
                let host = SocHost(SocViewportFrame(probe: probe) {
                    SocProcessCard(model: model, transport: synthetic, restoration: restoration, seedFixtureInspection: false,
                                   inputEligible: probe.value > 0, canUseInput: { probe.value > 0 })
                })
                defer { host.close() }
                #expect(host.inspectionSurfaces == 1 && reads.times.isEmpty)
                probe.value = 1
                try await waitForOwnedSampler(host: host) { reads.times.count == 1 }
                host.settle()
                #expect(host.inspectionSurfaces == 1 && reads.times.count == 1)
            }
        }

        @Test func owningInputLossDuringFixtureRevalidationNeverEntersSender() async throws {
            let fixture = try #require(SocR18Fixture(state: "open"))
            let first = try #require(fixture.processRows.first)
            let actions = fixture.transport
            let original = try #require(actions.inspect(first.id))
            let interactions = SocPageInteractions(), gate = FirstSocReadHold(), sends = SocTickTimes()
            let transport = SocActionTransport(mode: .fixture, inspect: {
                gate.enter()
                return actions.inspect($0)
            }, send: { _, _ in sends.record(); return .sent }, verify: { _ in .absent })
            let pending = SocActionDispatch()
            interactions.processDispatch = pending
            let request = Task { await transport.request(.quit, original: original, dispatch: pending) }
            defer { gate.release() }
            try await waitForOwnedSampler { gate.arrivals == 1 }
            interactions.revokeInput()
            gate.release()
            #expect(await request.value == .cancelled && sends.times.isEmpty)

            let eligible = SocActionDispatch()
            interactions.processDispatch = eligible
            #expect(await transport.request(.quit, original: original, dispatch: eligible) == .sent)
            interactions.revokeInput()
            #expect(eligible.wasSent && sends.times.count == 1)
        }

        @Test func hostedProcessDisclosureRevealsOnceAndRestoresOnlyKeyboardFocus() async throws {
            let fake = FakeSocReaders()
            try await withOwnedSampler(readers: fake.readers, time: .live) { model in
                model.applySocR18Fixture(try #require(SocR18Fixture(state: "per-core")), pinLocale: false)
                for (height, spacer, expected) in [(CGFloat(640), CGFloat(350), SocProcessExpansionTarget.card),
                                                   (230, 120, .footer)] {
                    let interactions = SocPageInteractions()
                    let restoration = SocRouteRestoration()
                    restoration.showsAllProcesses = false
                    var revealed: [SocProcessExpansionTarget] = []
                    var focusAssignments = 0
                    let host = SocHost(ScrollView {
                        Color.clear.frame(height: spacer)
                        SocProcessCard(model: model, interactions: interactions, restoration: restoration,
                                       seedFixtureInspection: false, revealExpansion: { target, _ in revealed.append(target) },
                                       onDisclosureFocus: { focusAssignments += 1 })
                        Color.clear.frame(height: 160)
                    }.environment(\.socInScrollViewport, true)
                        .environment(\.socReducedMotion, true), height: height)
                    defer { host.close() }
                    let toggle = try #require(interactions.processDisclosure)

                    toggle(false)
                    toggle(false)
                    host.settle(0.1)
                    #expect(revealed.isEmpty && focusAssignments == 0, "a reversal cancels the pending reveal")

                    toggle(false)
                    interactions.userScrolling = true
                    host.settle(0.1)
                    #expect(revealed.isEmpty, "user scroll supersedes the pending reveal")
                    interactions.userScrolling = false
                    toggle(false)
                    host.settle(0.1)

                    toggle(true)
                    try await waitForOwnedSampler(host: host) { !revealed.isEmpty }
                    #expect(revealed == [expected] && focusAssignments == 1)
                    #expect(!host.window.isVisible)
                }
            }
        }

        @Test func motionOnProcessExpansionRequestsTravelBeforeKeyboardSettlement() async throws {
            let fake = FakeSocReaders()
            try await withOwnedSampler(readers: fake.readers, time: .live) { model in
                model.applySocR18Fixture(try #require(SocR18Fixture(state: "per-core")), pinLocale: false)
                let interactions = SocPageInteractions()
                var events: [String] = []
                var revealDelta: CGFloat = 0
                let host = SocHost(ScrollView {
                    Color.clear.frame(height: 350)
                    SocProcessCard(model: model, interactions: interactions, seedFixtureInspection: false,
                                   revealExpansion: { target, delta in
                                       #expect(target == .card)
                                       revealDelta = delta
                                       events.append("reveal")
                                   }, onDisclosureFocus: { events.append("focus") })
                }.environment(\.socFrozen, false)
                    .environment(\.socInScrollViewport, true), height: 640)
                defer { host.close() }
                let toggle = try #require(interactions.processDisclosure)
                toggle(true)
                try await waitForOwnedSampler(host: host) { events.contains("focus") }
                #expect(events == ["reveal", "focus"] && revealDelta > 0)
                #expect(!host.window.isVisible)
            }
        }

        @Test func reducedMotionRemovesInspectionSurfaceImmediately() async throws {
            let fake = FakeSocReaders()
            try await withOwnedSampler(readers: fake.readers, time: .live) { model in
                model.applySocR18Fixture(try #require(SocR18Fixture(state: "open")), pinLocale: false)
                let interactions = SocPageInteractions()
                let host = SocHost(SocProcessCard(model: model, transport: model.socFixtureTransport,
                                                  interactions: interactions)
                    .environment(\.socFrozen, false)
                    .environment(\.socReduceMotionOverride, true))
                let surface = try #require(host.firstView(SocInspectionSurface.Surface.self))
                let escape = try #require(interactions.processEscape)
                #expect(escape())
                host.settle(0.02)
                #expect(host.inspectionSurfaces == 0 && surface.window == nil)
                host.close()
                #expect(surface.window == nil && host.inspectionSurfaces == 0 && interactions.processEscape == nil)
            }
        }

        @Test func reducedMotionOmitsChargingPulse() async throws {
            let fake = FakeSocReaders()
            try await withOwnedSampler(readers: fake.readers, time: .live) { model in
                model.applyVisualFixture()
                try #require(model.battery?.state == .charging)
                let host = SocHost(SocReadoutChip(model: model, narrow: false, tagVisible: false)
                    .environment(\.socFrozen, false)
                    .environment(\.socReduceMotionOverride, true))
                defer { host.close() }
                #expect(host.firstView(SocPowerPulseView.self) == nil)
                model.battery = nil
                host.settle()
                #expect(host.firstView(SocPowerPulseView.self) == nil)
            }
        }

        @Test func closingInspectionSurfaceIsRemovedOnTeardown() async throws {
            let fake = FakeSocReaders()
            try await withOwnedSampler(readers: fake.readers, time: .live) { model in
                model.applySocR18Fixture(try #require(SocR18Fixture(state: "open")), pinLocale: false)
                let interactions = SocPageInteractions()
                let host = SocHost(SocProcessCard(model: model, transport: model.socFixtureTransport,
                                                  interactions: interactions)
                    .environment(\.socFrozen, false)
                    .environment(\.socReduceMotionOverride, false))
                let surface = try #require(host.firstView(SocInspectionSurface.Surface.self))
                let escape = try #require(interactions.processEscape)
                #expect(escape())
                host.settle(0.02)
                #expect(host.inspectionSurfaces == 1, "the mounted surface participates in the close")
                host.close()
                #expect(surface.window == nil && host.inspectionSurfaces == 0 && interactions.processEscape == nil)
            }
        }

        @Test func chargingPulseIsRemovedWithTheReadoutEffect() async throws {
            let fake = FakeSocReaders()
            try await withOwnedSampler(readers: fake.readers, time: .live) { model in
                model.applyVisualFixture()
                try #require(model.battery?.state == .charging)
                let host = SocHost(SocReadoutChip(model: model, narrow: false, tagVisible: false)
                    .environment(\.socFrozen, false)
                    .environment(\.socReduceMotionOverride, false))
                defer { host.close() }
                let pulse = try #require(host.firstView(SocPowerPulseView.self))
                #expect(!host.window.isVisible && pulse.pulseCount == 0)
                pulse.setPulsing(true)
                pulse.setPulsing(true)
                #expect(pulse.pulseCount == 1)
                NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: host.window)
                #expect(pulse.pulseCount == 0, "loss of key removes the pulse synchronously")
                pulse.setPulsing(true)
                model.battery = nil
                host.settle()
                #expect(host.firstView(SocPowerPulseView.self) == nil && pulse.pulseCount == 0 && pulse.window == nil)
            }
        }

        @Test func chartPointerMotionAndTrackingClearOnEligibilityLoss() throws {
            let hover = SocChartHoverView(frame: NSRect(x: 0, y: 0, width: 344, height: 192))
            let host = SocHost(Color.clear)
            defer { host.close() }
            try #require(host.window.contentView).addSubview(hover)
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let samples = [SocChartSample(t: now, cpu: 41, gpu: 51),
                           SocChartSample(t: now.addingTimeInterval(2), cpu: 43, gpu: 53)]
            let frame = SocChartHoverFrame(plot: CGRect(x: 0, y: 0, width: 300, height: 192),
                                           xs: [70, 210], cpuYs: [50, 48], gpuYs: [148, 146])
            func update(tracks: Bool = true, animates: Bool = true, reduced: Bool = false) {
                hover.update(frame: frame, samples: samples, reduceMotion: reduced, initialHover: nil,
                             tracksPointer: tracks, animatesPointer: animates)
            }
            func event(at x: CGFloat) throws -> NSEvent {
                try #require(NSEvent.mouseEvent(with: .mouseMoved,
                    location: hover.convert(CGPoint(x: x, y: 96), to: nil), modifierFlags: [], timestamp: 1,
                    windowNumber: host.window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
            }
            update()
            #expect(hover.hasPointerTracking)
            hover.mouseEntered(with: try event(at: 70))
            #expect(hover.hoverAnimationCount == 2)
            hover.mouseMoved(with: try event(at: 210))
            #expect(hover.hoverAnimationCount >= 3)
            hover.mouseExited(with: try event(at: 210))
            #expect(hover.hoverAnimationCount > 0)
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: host.window)
            #expect(!hover.hasPointerTracking && hover.hoverAnimationCount == 0)
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: host.window)
            #expect(hover.hasPointerTracking)
            update(animates: false)
            hover.mouseEntered(with: try event(at: 70))
            #expect(hover.hoverAnimationCount == 0)
            hover.mouseExited(with: try event(at: 70))
            update(reduced: true)
            hover.mouseEntered(with: try event(at: 70))
            #expect(hover.hoverAnimationCount == 1, "Reduce Motion keeps only the opacity transition")
            update(tracks: false)
            #expect(!hover.hasPointerTracking && hover.hoverAnimationCount == 0 && hover.pinnedSample == nil)
        }

        private func withOwnedSampler(readers: SocReaders, time: TimeSource,
                                      _ exercise: @MainActor (AppModel) async throws -> Void) async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let (defaults, suite) = makeIsolatedDefaults()
            defer { removeIsolatedDefaults(defaults, suite) }
            let settings = AppSettings(defaults: defaults)
            settings.fastIntervalSeconds = 10
            try await exercise(AppModel(dataDirectory: directory, settings: settings, time: time, socReaders: readers))
        }

        @Test func ownerAndSharedVisibilityEdgesReprimeAndReplaceFailedReadings() async throws {
            let fake = FakeSocReaders(), clock = OwnedSocClock()
            fake.clients = [GPUClientSample(pid: 31005, name16: "Synthetic GPU", gpuTimeNs: 0)]
            let visible = [WindowFacts(isPanel: false, isVisible: true, isOnScreen: true)]
            try await withOwnedSampler(readers: fake.readers, time: clock.source) { model in
                let first = UUID(), second = UUID(), unknown = UUID()
                let live = model.socLive
                defer { model.detachSocPage(first); model.detachSocPage(second) }
                model.attachSocPage(first)
                model.attachSocPage(second, active: false)
                model.setSocPageActive(unknown, active: true)
                try await waitForOwnedSampler { clock.baselines == 1 }
                clock.releaseBaseline()
                try await waitForOwnedSampler { live.readCount == 1 }
                let cores = live.cores
                let rows = live.gpuRows
                let calls = fake.total
                model.setSocPageActive(second, active: true)
                model.setSocPageActive(first, active: false)
                model.detachSocPage(first)
                #expect(live.isRunning && fake.total == calls)

                model.gate.update(windows: [], appActive: false)
                try await waitForOwnedSampler { !live.isRunning }
                #expect(live.cores == cores && live.gpuRows == rows && live.hasCoreReading)
                clock.advanceSuspension()
                #expect(fake.total == calls)
                fake.ticksResult = false
                fake.clients = nil
                fake.power = nil
                fake.sensors = []
                model.gate.update(windows: visible, appActive: true)
                try await waitForOwnedSampler { clock.baselines == 2 }
                #expect(live.cores == cores && live.gpuRows == rows && live.powerW == nil && live.sensors == .unavailable)
                clock.releaseBaseline()
                try await waitForOwnedSampler { live.readCount == 2 }
                #expect(live.hasCoreReading && live.coreLoadsFailed && live.groupMeans.isEmpty && live.gpuShape == .unavailable)
                #expect(live.gpuRowSlots.isEmpty)

                model.setSocPageActive(second, active: false)
                try await waitForOwnedSampler { !live.isRunning }
                #expect(live.coreLoadsFailed && live.gpuShape == .unavailable)
                let beforeFixture = fake.total
                live.applyFixture(SocLiveFixture(cores: nil, gpuRows: .empty, powerW: 12.5))
                model.setSocPageActive(second, active: true)
                model.gate.update(windows: [], appActive: false)
                model.gate.update(windows: visible, appActive: true)
                model.detachSocPage(second)
                for _ in 0..<5 { await Task.yield() }
                #expect(!live.isRunning && fake.total == beforeFixture && live.gpuShape == .empty && live.powerW == 12.5)
            }
        }

        @Test func setupAndReaderDrainBeforeARapidReplacementVisit() async throws {
            let fake = FakeSocReaders(), clock = OwnedSocClock()
            let setup = FirstSocReadHold(), read = FirstSocReadHold()
            defer { setup.release(); read.release() }
            var readers = fake.readers
            let topology = readers.topology, ticks = readers.ticks
            readers.topology = { setup.enter(); return topology() }
            readers.ticks = { read.enter(); return ticks() }
            let windows = [WindowFacts(isPanel: false, isVisible: true, isOnScreen: true)]
            try await withOwnedSampler(readers: readers, time: clock.source) { model in
                let old = UUID(), replacement = UUID()
                let live = model.socLive
                defer { model.detachSocPage(old); model.detachSocPage(replacement) }
                model.attachSocPage(old)
                try await waitForOwnedSampler { setup.arrivals == 1 }
                model.gate.update(windows: [], appActive: false)
                model.gate.update(windows: windows, appActive: true)
                model.setSocPageActive(old, active: false)
                model.setSocPageActive(old, active: true)
                model.gate.update(windows: [], appActive: false)
                model.gate.update(windows: windows, appActive: true)
                #expect(read.arrivals == 0)
                setup.release()
                try await waitForOwnedSampler { read.arrivals == 1 }

                model.detachSocPage(old)
                model.attachSocPage(replacement)
                #expect(live.readCount == 0 && !live.hasCoreReading && live.powerW == nil)
                #expect(read.arrivals == 1 && clock.baselines == 0)
                read.release()
                try await waitForOwnedSampler { clock.baselines == 1 }
                #expect(read.arrivals == 2 && live.readCount == 0 && !live.hasCoreReading)
                clock.releaseBaseline()
                try await waitForOwnedSampler { live.readCount == 1 }
                #expect(read.arrivals == 3 && setup.arrivals == 1 && fake.count("gpuCoreCount") == 1)
                model.setSocPageActive(replacement, active: false)
                try await waitForOwnedSampler { !live.isRunning }
                model.detachSocPage(replacement)
                #expect(!live.hasCoreReading && live.gpuRows == .notYet && live.powerW == nil)
            }
        }

        @Test(.enabled(if: liveEnabled))
        func liveCanarySocResume() async throws {
            let stamps = SocTickTimes()
            var readers = SocReaders.live
            let ticks = readers.ticks
            readers.ticks = { stamps.record(); return ticks() }
            readers.processName = { _ in nil }
            try await withOwnedSampler(readers: readers, time: .live) { model in
                let owner = UUID(), live = model.socLive
                defer { model.detachSocPage(owner) }

                @MainActor func report(_ phase: String) {
                    let shares = live.gpuShape.pids.map { live.gpuRowSlots[$0]?.row.sharePct }
                    let gpu: String
                    switch live.gpuShape {
                    case .notYet: gpu = "not yet"
                    case .unavailable: gpu = "unavailable"
                    case .empty: gpu = "empty"
                    case .rows(let ids): gpu = "\(ids.count) rows"
                    }
                    print("liveCanary SoC resume \(phase) ticks=\(stamps.times) pairCount=\(live.readCount)"
                          + " loads=\(live.cores?.map(\.loads) ?? []) means=\(live.groupMeans.values.sorted())"
                          + " GPU=\(gpu) shares=\(shares) watts=\(live.powerW.map { String($0) } ?? "unavailable")")
                }

                @MainActor func verifyPair() throws {
                    let groups = try #require(live.cores)
                    try #require(!groups.isEmpty && live.hasCoreReading && !live.coreLoadsFailed)
                    for group in groups {
                        let loads = group.loads.compactMap { $0 }
                        try #require(!loads.isEmpty && loads.count == group.group.count)
                        #expect(loads.allSatisfy { (0...100).contains($0) })
                        let mean = try #require(live.groupMeans[group.group.coreIndices])
                        let roundedMean = Double(loads.reduce(0, +)) / Double(loads.count)
                        #expect(abs(mean - roundedMean) <= 0.500001)
                    }
                }

                model.attachSocPage(owner)
                try await waitForOwnedSampler { live.readCount == 1 }
                try verifyPair()
                let heldCores = live.cores, heldMeans = live.groupMeans, heldRows = live.gpuRows
                let heldPower = live.powerW, heldSensors = live.sensors, heldTicks = stamps.times
                let heldShape = live.gpuShape, heldFailure = live.coreLoadsFailed
                report("before")
                model.setSocPageActive(owner, active: false)
                try await waitForOwnedSampler { !live.isRunning }
                try await Task.sleep(for: .seconds(2))
                #expect(stamps.times == heldTicks && live.readCount == 1 && live.cores == heldCores)
                #expect(live.groupMeans == heldMeans && live.gpuRows == heldRows && live.powerW == heldPower && live.sensors == heldSensors)
                #expect(live.gpuShape == heldShape && live.coreLoadsFailed == heldFailure && live.hasCoreReading)
                report("suspended")
                let resumedAt = ProcessInfo.processInfo.systemUptime
                model.setSocPageActive(owner, active: true)
                try await waitForOwnedSampler { stamps.times.count > heldTicks.count }
                #expect(live.readCount == 1 && live.cores == heldCores)
                try await waitForOwnedSampler { live.readCount == 2 }
                try verifyPair()
                let resumed = Array(stamps.times.dropFirst(heldTicks.count))
                try #require(resumed.count == 2)
                #expect((0..<0.75).contains(resumed[0] - resumedAt))
                #expect((0.9..<2.5).contains(resumed[1] - resumed[0]))
                report("resumed")
            }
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
