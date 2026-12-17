// Tests/MoonportTests/CPUPageModelTests.swift
// REDESIGN-CPU: high-load tracker, CPU page state/texts/tones, Processes card texts and widths.
import Foundation
import Testing
@testable import Moonport

private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

private func cpuInput(cpu: CPUUsage? = CPUUsage(user: 18, sys: 7.7, idle: 74.3),
                      chip: String? = "Apple M3",
                      block: BlockPhase? = nil, highSince: Date? = nil, ncpu: Int = 8,
                      gpu: Int? = 23, compactSub: Bool = false) -> CPUPageModel.Input {
    CPUPageModel.Input(cpu: cpu, ncpu: ncpu, chip: chip,
                       block: block ?? .ok(at: t0), highSince: highSince, now: t0, intervalSeconds: 2, gpuUtil: gpu,
                       compactSub: compactSub)
}

@MainActor private func withLanguage(_ lang: AppLanguage, _ body: @MainActor () -> Void) {
    let saved = L10nStore.shared.language
    defer { L10nStore.shared.language = saved }
    L10nStore.shared.language = lang
    body()
}

extension SerialTests {
    @MainActor struct CPUPageModelTests {
        // MARK: high-load tracker

        @Test func nextHighSince() {
            let now = t0
            #expect(CPULoad.nextHighSince(previous: now.addingTimeInterval(-10), previousSampleAt: now.addingTimeInterval(-2), usage: 84.9, at: now) == nil, "below 85 ends the run")
            #expect(CPULoad.nextHighSince(previous: nil, previousSampleAt: now.addingTimeInterval(-2), usage: 90, at: now) == now, "first high sample starts the run")
            let prev = now.addingTimeInterval(-120)
            #expect(CPULoad.nextHighSince(previous: prev, previousSampleAt: now.addingTimeInterval(-2), usage: 90, at: now) == prev, "continuing keeps the start")
            #expect(CPULoad.nextHighSince(previous: prev, previousSampleAt: now.addingTimeInterval(-30), usage: 90, at: now) == prev, "30 s gap still continues")
            #expect(CPULoad.nextHighSince(previous: prev, previousSampleAt: now.addingTimeInterval(-31), usage: 90, at: now) == now, "31 s gap restarts")
            #expect(CPULoad.nextHighSince(previous: prev, previousSampleAt: nil, usage: 90, at: now) == now, "no previous sample restarts")
            #expect(CPULoad.nextHighSince(previous: nil, previousSampleAt: nil, usage: 85.0, at: now) == now, "exactly 85 is high")
        }

        @Test func highMinutes() {
            #expect(CPULoad.highMinutes(since: nil, now: t0) == nil)
            #expect(CPULoad.highMinutes(since: t0.addingTimeInterval(-59), now: t0) == nil)
            #expect(CPULoad.highMinutes(since: t0.addingTimeInterval(-60), now: t0) == 1)
            #expect(CPULoad.highMinutes(since: t0.addingTimeInterval(-299), now: t0) == 4)
            #expect(CPULoad.highMinutes(since: t0.addingTimeInterval(-3600), now: t0) == 60, "counts beyond the 2-minute history")
        }

        // MARK: make

        @Test func warningUsesOnlySuccessfulSampleTime() {
            let high = CPUUsage(user: 80, sys: 5, idle: 15)
            let low = CPUUsage(user: 79.99, sys: 5, idle: 15.01)
            for (elapsed, minute) in [(59.0, nil), (60.0, 1), (119.0, 1), (120.0, 2)] {
                let at = t0.addingTimeInterval(elapsed)
                #expect(SocWarning.resolve(phase: .ok(at: at), cpu: high, since: t0, sampleAt: at) == minute)
                #expect(SocWarning.resolve(phase: .ok(at: at), cpu: low, since: t0, sampleAt: at) == nil)
                #expect(SocWarning.resolve(phase: .failed(.noReading, lastGoodAt: at), cpu: high, since: t0, sampleAt: at) == nil)
                #expect(SocWarning.resolve(phase: .loading(since: at), cpu: high, since: t0, sampleAt: at) == nil)
            }
        }

        @Test func rankUsesHiddenMaximumAndPositiveSampledCount() {
            let rows = (2...6).map { pid in
                ProcEntry(name: "App", cpu: Double(pid * 25), memBytes: Int64(pid), pid: Int32(pid))
            }
            var rank = SocRankState()
            _ = rank.reduce(.update(cpu: rows, memory: rows, sampledCount: 125))
            #expect(rank.visibleRows.count == 4 && rank.hasMore && rank.scale == 150)
            #expect(rank.processCount == 125)
            _ = rank.reduce(.update(cpu: [], memory: [], sampledCount: 0))
            #expect(rank.processCount == 125 && rank.scale == nil)
            #expect(SocRankState.retainedCount(nil, sampled: 0) == nil)
            let mb = SocProcessMetrics.memoryParts(1023 * 1_048_576)
            let gb = SocProcessMetrics.memoryParts(1024 * 1_048_576)
            #expect(mb?.value == 1023 && mb?.decimals == 0 && mb?.unit == .megabytes)
            #expect(gb?.value == 1 && gb?.decimals == 1 && gb?.unit == .gigabytes)
            #expect(SocProcessMetrics.memoryParts(104_857)?.decimals == 1)
            #expect(SocProcessMetrics.fraction(ProcEntry(name: "Idle", cpu: 0, memBytes: 0), metric: .cpu, scale: 0) == nil)
        }

        @Test func rankHoldsLiveRowsAndRejectsStaleActionCompletion() {
            func entry(_ pid: Int32, _ usec: Int32 = 0, _ cpu: Double = 20) -> ProcEntry {
                ProcEntry(name: "App", cpu: cpu, memBytes: 10, pid: pid,
                          instance: SocProcessID(pid: pid, startSeconds: 10, startMicroseconds: usec))
            }
            let a = entry(2), b = entry(3), c = entry(4)
            var rank = SocRankState()
            _ = rank.reduce(.update(cpu: [a, b], memory: [b, a], sampledCount: 20))
            let id = rank.rows[0].id
            let instance = a.instance!
            #expect(rank.reduce(.open(id)) == [.inspect(id, instance, rank.requestGeneration)])
            _ = rank.reduce(.update(cpu: [b, c, entry(2, 0, 150)], memory: [a, b, c], sampledCount: 21))
            #expect(rank.rows.map(\.entry.pid) == [2, 3, 4])
            #expect(rank.rows.first?.entry.cpu == 150)
            let info = SocProcessInspection(
                id: instance, detail: ProcDetail(path: "/examples/app", owner: "501"), verifiedPath: "/examples/app",
                generation: SocProcessGeneration(id: instance, realUID: 501, effectiveUID: 501, isSystem: false),
                capabilities: SocActionCapabilities(canForce: true), target: .fixture(UUID()))
            _ = rank.reduce(.inspected(id, rank.requestGeneration, info))
            #expect(rank.reduce(.action(.quit)).isEmpty)
            #expect(rank.reduce(.action(.force)) == [.focus(.cancel)])
            #expect(rank.reduce(.action(.force)).isEmpty)
            #expect(rank.reduce(.escape) == [.focus(.action(.force))])
            _ = rank.reduce(.action(.force))
            let effects = rank.reduce(.confirm)
            guard case let .request(token, captured, confirmed)? = effects.first else {
                Issue.record("confirmed force did not produce a request")
                return
            }
            #expect(captured == info && confirmed)
            #expect(rank.reduce(.confirm).isEmpty)
            var live = rank
            #expect(live.reduce(.update(cpu: [b, c, a], memory: [a, b, c], sampledCount: 22)).isEmpty)
            #expect(live.request == token && live.processCount == 22 && live.rows.first?.entry.cpu == a.cpu)
            #expect(live.reduce(.update(cpu: [b, c], memory: [a, b, c], sampledCount: 23)) ==
                    [.cancelWork, .retire(id), .focus(.sort(.cpu))])
            #expect(live.reduce(.completion(token, .exited)).isEmpty)
            #expect(live.request == nil && live.result == nil && live.processCount == 23)
            #expect(rank.reduce(.sort(.mem)) == [.cancelWork, .focus(.sort(.mem))])
            _ = rank.reduce(.completion(token, .exited))
            #expect(rank.result == nil && rank.inspectedID == nil && rank.frozenIdentities.isEmpty)
            _ = rank.reduce(.open(id))
            let replaced = entry(2, 1)
            #expect(rank.reduce(.update(cpu: [replaced, b], memory: [replaced, b], sampledCount: 21))
                    == [.cancelWork, .retire(id), .focus(.sort(.mem))])
            #expect(rank.reduce(.retirement(id)).isEmpty)
        }

        @Test func rankTransfersAndRestoresVerifiedHeldOrder() {
            let rows = (2...7).map { number in
                let pid = Int32(number)
                return ProcEntry(name: "App", cpu: Double(number), memBytes: 10, pid: pid,
                                 instance: SocProcessID(pid: pid, startSeconds: 10, startMicroseconds: 0))
            }
            var state = SocRankState()
            _ = state.reduce(.update(cpu: rows, memory: rows, sampledCount: 20))
            let first = state.rows[0].id, second = state.rows[1].id
            _ = state.reduce(.open(first))
            let reranked = [rows[0], rows[2], rows[3], rows[4], rows[5], rows[1]]
            _ = state.reduce(.update(cpu: reranked, memory: rows, sampledCount: 22))
            _ = state.reduce(.open(second))
            #expect(state.inspectedID == second && state.visibleRows[1].id == second)
            let held = state.rows.compactMap(\.entry.instance)
            var restored = SocRankState()
            _ = restored.reduce(.update(cpu: reranked, memory: rows, sampledCount: 22))
            let instance = rows[1].instance!
            #expect(restored.reduce(.restore(instance, held: held)) ==
                    [.inspect(second, instance, restored.requestGeneration)])
            #expect(restored.visibleRows[1].id == second)
            #expect(restored.reduce(.close) == [.cancelWork, .focus(.more)])
            #expect(restored.reduce(.escape).isEmpty)
            #expect(restored.focusAfterUpdate(for: first) == .row(first))
        }

        @Test func rankInputLossDisarmsConfirmationAndRevokesOnlyUnsentActions() throws {
            let instance = SocProcessID(pid: 42, startSeconds: 10, startMicroseconds: 0)
            let id = SocRankState.RowID.verified(instance)
            let row = ProcEntry(name: "App", cpu: 10, memBytes: 10, pid: instance.pid, instance: instance)
            let info = SocProcessInspection(
                id: instance, detail: ProcDetail(path: "/examples/app", owner: "501"), verifiedPath: "/examples/app",
                generation: SocProcessGeneration(id: instance, realUID: 501, effectiveUID: 501, isSystem: false),
                capabilities: .init(canQuit: true, canForce: true), target: .fixture(UUID()))
            var rank = SocRankState()
            _ = rank.reduce(.update(cpu: [row], memory: [], sampledCount: 1))
            _ = rank.reduce(.open(id))
            _ = rank.reduce(.inspected(id, rank.requestGeneration, info))

            #expect(rank.reduce(.action(.force)) == [.focus(.cancel)])
            #expect(rank.reduce(.inputLost).isEmpty && !rank.confirmsForce)
            #expect(rank.reduce(.confirm).isEmpty && rank.request == nil)
            for action in [SocAction.quit, .force] {
                _ = rank.reduce(.action(action))
                if action == .force { _ = rank.reduce(.confirm) }
                let pending = try #require(rank.request)
                #expect(rank.reduce(.inputLost) == [.cancelWork])
                #expect(pending.dispatch.commit { Issue.record("Revoked fixture action reached sender"); return .sent } == .cancelled)
                _ = rank.reduce(.completion(pending, .sent))
                #expect(rank.request == nil && rank.result == nil && rank.inspectedID == id)
            }

            _ = rank.reduce(.action(.quit))
            let sent = try #require(rank.request)
            #expect(sent.dispatch.commit { .sent } == .sent)
            #expect(rank.reduce(.inputLost).isEmpty && rank.request == sent)
            _ = rank.reduce(.completion(sent, .exited))
            #expect(rank.request == nil && rank.result == .exited)
        }

        @Test func eligibleNativeInspectionOffersBothRequestPaths() {
            struct VerifiedApplication: SocNativeApplicationHandle {
                func matches(_ other: any SocNativeApplicationHandle) -> Bool { other is Self }
            }
            let instance = SocProcessID(pid: 42, startSeconds: 10, startMicroseconds: 0)
            let generation = SocProcessGeneration(id: instance, realUID: 501, effectiveUID: 501, isSystem: false)
            let info = SocActionPolicy.nativeInspection(
                sample: instance, current: generation, caller: .init(pid: 99, realUID: 501, effectiveUID: 501),
                detail: ProcDetail(path: "/examples/app", owner: "fixture"), application: VerifiedApplication())
            let entry = ProcEntry(name: "App", cpu: 10, memBytes: 100, pid: instance.pid, instance: instance)
            var ready = SocRankState()
            _ = ready.reduce(.update(cpu: [entry], memory: [entry], sampledCount: 10))
            let row = SocRankState.RowID.verified(instance)
            _ = ready.reduce(.open(row))
            _ = ready.reduce(.inspected(row, ready.requestGeneration, info))
            #expect(ready.inspection?.canQuit == true && ready.inspection?.canForce == true)
            let quit = ready.reduce(.action(.quit))
            #expect(quit == [.request(.init(generation: ready.requestGeneration, row: row, action: .quit),
                                     info, confirmed: false)])
            _ = ready.reduce(.completion(.init(generation: ready.requestGeneration, row: row, action: .quit), .refused))
            #expect(ready.reduce(.confirm).isEmpty)
            #expect(ready.reduce(.action(.force)) == [.focus(.cancel)])
            #expect(ready.reduce(.cancel) == [.focus(.action(.force))])
            #expect(ready.reduce(.confirm).isEmpty)
            _ = ready.reduce(.action(.force))
            let force = ready.reduce(.confirm)
            #expect(force == [.request(.init(generation: ready.requestGeneration, row: row, action: .force),
                                      info, confirmed: true)])
        }

        @Test func loadingBlock() {
            withLanguage(.en) {
                let m = CPUPageModel.make(cpuInput(block: .loading(since: t0)))
                #expect(m.tag == .loading)
                #expect(m.tagText == "Collecting data…")
                #expect(m.sub.contains("collecting data…"))
                #expect(m.sub == "Apple M3 · collecting data…")
                #expect(m.hero.value == "—" && m.hero.dimmed)
                #expect(m.hero.note == "collecting data…", "D17: the not-yet state is the hero's own note")
                #expect(m.split == SocSplit.make(cpu: nil) && m.split.idle == "—")
                #expect(m.failureNote == nil)
            }
            withLanguage(.en) {
                let m = CPUPageModel.make(cpuInput(cpu: nil))
                #expect(m.tag == .loading, "cpu == nil in an ok block reads as loading")
            }
        }

        @Test func liveReading() {
            withLanguage(.en) {
                let m = CPUPageModel.make(cpuInput())
                #expect(m.tag == .ok && m.tagText == "OK")
                #expect(m.hero.value == "25.7%")
                #expect(abs(m.hero.fraction - 0.257) < 1e-9)
                #expect(m.hero.note == "8 cores", "D18: the load average left the note")
                #expect(!m.hero.high && !m.hero.dimmed)
                #expect(m.sub == "Apple M3 · 8 cores · updates every 2 s")
                #expect(m.caption == "live snapshot")
                #expect(!m.subIsFailure && m.failureNote == nil)
                #expect(m.split.user == "18.0%" && m.split.system == "7.7%" && m.split.idle == "74.3%", "3.3 adds Idle")
                #expect(abs(m.split.idleFraction - 0.743) < 1e-9)
            }
            withLanguage(.ru) {
                let m = CPUPageModel.make(cpuInput())
                #expect(m.hero.value == "25,7 %")
                #expect(m.tagText == "в норме")
                #expect(m.hero.note == "8 ядер")
                #expect(m.sub == "Apple M3 · 8 ядер · обновляется каждые 2 с")
                #expect(m.split.idle == "74,3 %")
            }
        }

        @Test func highLoad() {
            withLanguage(.en) {
                let cpu = CPUUsage(user: 71, sys: 20, idle: 9)
                var m = CPUPageModel.make(cpuInput(cpu: cpu, highSince: t0.addingTimeInterval(-4 * 60)))
                #expect(m.tag == .high && m.tagText == "High load")
                #expect(m.hero.high)
                #expect(m.hero.note == "High load for 4 min")
                m = CPUPageModel.make(cpuInput(cpu: cpu, highSince: t0.addingTimeInterval(-30)))
                #expect(m.tag == .ok, "D4: under 60 s is not high yet")
                #expect(m.hero.note == "8 cores", "below 60 s keeps the core count")
                m = CPUPageModel.make(cpuInput(cpu: CPUUsage(user: 80, sys: 5, idle: 15), highSince: t0.addingTimeInterval(-4 * 60)))
                #expect(m.tag == .high, "exactly 85 is high")
                m = CPUPageModel.make(cpuInput(cpu: CPUUsage(user: 80, sys: 5, idle: 15)))
                #expect(m.tag == .ok, "85 with no run start is live")
                m = CPUPageModel.make(cpuInput(cpu: CPUUsage(user: 80, sys: 5, idle: 15), highSince: t0.addingTimeInterval(-60)))
                #expect(m.tag == .high, "exactly 60 s is high")
                m = CPUPageModel.make(cpuInput(cpu: CPUUsage(user: 80, sys: 4.9, idle: 15.1)))
                #expect(m.tag == .ok, "84.9 is live")
            }
            withLanguage(.ru) {
                let m = CPUPageModel.make(cpuInput(cpu: CPUUsage(user: 71, sys: 20, idle: 9), highSince: t0.addingTimeInterval(-4 * 60)))
                #expect(m.hero.note == "Высокая нагрузка уже 4 мин")
                #expect(m.tagText == "Высокая нагрузка")
            }
        }

        @Test func compactSub() {
            withLanguage(.en) {
                #expect(CPUPageModel.make(cpuInput(compactSub: true)).sub == "Apple M3 · 8 cores")
                #expect(CPUPageModel.make(cpuInput(chip: nil, compactSub: true)).sub == "8 cores")
                let high = CPUPageModel.make(cpuInput(cpu: CPUUsage(user: 71, sys: 20, idle: 9), highSince: t0.addingTimeInterval(-4 * 60), compactSub: true))
                #expect(high.sub == "Apple M3 · 8 cores")
                #expect(CPUPageModel.make(cpuInput(block: .loading(since: t0), compactSub: true)).sub == "Apple M3 · collecting data…")
                #expect(CPUPageModel.make(cpuInput(compactSub: false)).sub == "Apple M3 · 8 cores · updates every 2 s")
            }
            withLanguage(.ru) {
                #expect(CPUPageModel.make(cpuInput(compactSub: true)).sub == "Apple M3 · 8 ядер")
                #expect(CPUPageModel.make(cpuInput(chip: nil, ncpu: 2, compactSub: true)).sub == "2 ядра")
            }
        }

        @Test func splitStates() {
            withLanguage(.en) {
                let m = CPUPageModel.make(cpuInput(cpu: CPUUsage(user: 16.0, sys: 2.4, idle: 81.5)))
                #expect(m.split.user == "16.0%" && m.split.system == "2.4%" && m.split.idle == "81.5%", "the sum is not forced to 100")
                let f = CPUPageModel.make(cpuInput(cpu: nil, block: .failed(.noReading, lastGoodAt: nil)))
                #expect([f.split.user, f.split.system, f.split.idle] == ["—", "—", "—"])
                #expect(f.split.userFraction == 0 && f.split.systemFraction == 0 && f.split.idleFraction == 0)
                // A stale cpu value in a failed block is not shown as a reading.
                let stale = CPUPageModel.make(cpuInput(block: .failed(.timedOut, lastGoodAt: t0)))
                #expect(stale.split.idle == "—" && stale.hero.value == "—")
            }
        }

        @Test func gpuHero() {
            withLanguage(.en) {
                let g = CPUPageModel.make(cpuInput(gpu: 23)).gpu
                #expect(g.value == "23%" && g.fraction == 0.23 && !g.dimmed && g.note == "Whole Mac, including what macOS draws")
                let n = CPUPageModel.make(cpuInput(gpu: nil)).gpu
                #expect(n.value == "—" && n.fraction == 0 && n.dimmed && n.note == "Not available on this Mac")
                #expect(CPUPageModel.make(cpuInput(gpu: 100)).gpu.fraction == 1)
                let f = CPUPageModel.make(cpuInput(cpu: nil, block: .failed(.noReading, lastGoodAt: nil), gpu: 23))
                #expect(f.gpu.value == "23%", "a CPU failure does not dim the GPU figure")
            }
            withLanguage(.ru) {
                #expect(CPUPageModel.make(cpuInput(gpu: nil)).gpu.note == "Недоступно на этом Mac")
            }
        }

        @Test func thermalLevelMapping() {
            #expect(ThermalLevel(.nominal) == .nominal && ThermalLevel(.fair) == .fair)
            #expect(ThermalLevel(.serious) == .serious && ThermalLevel(.critical) == .critical)
        }

        @Test func coreTypeNamesAreTranslated() {
            withLanguage(.ru) {
                #expect(SocCoresCardModel.typeName("Performance") == "Производительные")
                #expect(SocCoresCardModel.typeName("Efficiency") == "Энергоэффективные")
                #expect(SocCoresCardModel.typeName("Super") == "Super", "an unfamiliar name is shown as the system gives it")
                #expect(SocCoresCardModel.typeName(nil) == "Ядра")
            }
            withLanguage(.en) {
                #expect(SocCoresCardModel.typeName("Performance") == "Performance")
                #expect(SocCoresCardModel.typeName(nil) == "Cores")
            }
        }

        @Test func socLevelBoundaries() {
            #expect(CPULoad.socLevel(99, thermal: .nominal) == .normal && CPULoad.socLevel(100, thermal: .nominal) == .warm)
            #expect(CPULoad.socLevel(120, thermal: .nominal) == .warm, "temperature alone never gives hot")
            #expect(CPULoad.socLevel(120, thermal: nil) == .warm && CPULoad.socLevel(99, thermal: nil) == .normal,
                    "a missing thermal state never gives hot")
            for th in [ThermalLevel.fair, .serious, .critical] {
                #expect(CPULoad.socLevel(40, thermal: th) == .hot && CPULoad.socLevel(105, thermal: th) == .hot, "hot from \(th)")
            }
        }

        @Test func failedWithLastGood() {
            withLanguage(.en) {
                let good = Date(timeIntervalSinceReferenceDate: 800_000_000 - 3600)
                let hms = CPUPageModel.hhmmss(good)
                let m = CPUPageModel.make(cpuInput(block: .failed(.timedOut, lastGoodAt: good)))
                #expect(m.tag == .failed && m.tagText == "Read error" && m.subIsFailure)
                #expect(m.caption == "last data — \(hms)")
                #expect(m.sub == "Apple M3 · last data — \(hms)")
                #expect(m.failureNote == "Couldn’t read CPU counters: no response within 5 s. The app keeps trying automatically.")
                #expect(m.hero.value == "—" && m.hero.note == "No current reading" && m.hero.dimmed && !m.hero.high)
                #expect([m.split.user, m.split.system, m.split.idle] == ["—", "—", "—"])
                #expect(m.failureNote != nil, "the note outside the pair appears in .failed only")
            }
        }

        @Test func failedHhmmssPattern() {
            var comps = DateComponents(); comps.year = 2026; comps.month = 1; comps.day = 15
            comps.hour = 10; comps.minute = 29; comps.second = 52
            let d = Calendar.current.date(from: comps)!
            #expect(CPUPageModel.hhmmss(d) == "10:29:52")
            withLanguage(.en) {
                let m = CPUPageModel.make(cpuInput(block: .failed(.timedOut, lastGoodAt: d)))
                #expect(m.caption == "last data — 10:29:52")
                #expect(m.sub == "Apple M3 · last data — 10:29:52")
            }
        }

        @Test func failedNeverGood() {
            withLanguage(.en) {
                let m = CPUPageModel.make(cpuInput(cpu: nil, block: .failed(.noReading, lastGoodAt: nil)))
                #expect(m.sub == "Apple M3 · 8 cores")
                #expect(m.caption == "live snapshot")
                #expect(m.failureNote == "Couldn’t read CPU counters: the system returned no data. The app keeps trying automatically.")
            }
            withLanguage(.ru) {
                let m = CPUPageModel.make(cpuInput(cpu: nil, block: .failed(.noReading, lastGoodAt: nil)))
                #expect(m.failureNote == "Не удалось прочитать счётчики CPU: система не вернула данных. Приложение повторяет попытки автоматически.")
            }
        }

        @Test func chipPrefix() {
            withLanguage(.en) {
                #expect(CPUPageModel.make(cpuInput(chip: nil)).sub == "8 cores · updates every 2 s")
                #expect(CPUPageModel.make(cpuInput(chip: "")).sub == "8 cores · updates every 2 s")
                #expect(CPUPageModel.make(cpuInput(chip: "  ")).sub == "8 cores · updates every 2 s")
            }
        }

        @Test func russianCorePlurals() {
            withLanguage(.ru) {
                #expect(CPUPageModel.make(cpuInput(chip: nil, ncpu: 1)).sub == "1 ядро · обновляется каждые 2 с")
                #expect(CPUPageModel.make(cpuInput(chip: nil, ncpu: 2)).sub == "2 ядра · обновляется каждые 2 с")
                #expect(CPUPageModel.make(cpuInput(chip: nil, ncpu: 5)).sub == "5 ядер · обновляется каждые 2 с")
                #expect(CPUPageModel.make(cpuInput(chip: nil, ncpu: 8)).sub == "8 ядер · обновляется каждые 2 с")
                #expect(CPUPageModel.make(cpuInput(chip: nil, ncpu: 1)).hero.note == "1 ядро")
                #expect(CPUPageModel.make(cpuInput(chip: nil, ncpu: 5)).hero.note == "5 ядер")
            }
        }

        // MARK: Processes card

        @Test func foldRejectsCompletionAfterReversalOrTeardown() {
            var fold = SocFoldState()
            let opening = fold.begin()
            let closing = fold.begin()
            let acceptedOpening = fold.settle(opening)
            #expect(!acceptedOpening && !fold.isSettled)
            let acceptedClosing = fold.settle(closing)
            #expect(acceptedClosing && fold.isSettled)
            let acceptedDuplicate = fold.settle(closing)
            #expect(!acceptedDuplicate)

            let interrupted = fold.begin()
            fold.cancel()
            let resumed = fold.begin()
            let acceptedInterrupted = fold.settle(interrupted)
            #expect(!acceptedInterrupted && !fold.isSettled)
            let acceptedResumed = fold.settle(resumed)
            #expect(acceptedResumed && fold.isSettled)
        }

        @Test func procsCaption() {
            withLanguage(.en) {
                #expect(CPUPageModel.procsCaption(metric: .cpu, processCount: 412) == "top by CPU · 412 processes")
                #expect(CPUPageModel.procsCaption(metric: .mem, processCount: 1) == "top by memory · 1 process")
                #expect(CPUPageModel.procsCaption(metric: .cpu, processCount: nil) == "top by CPU")
            }
            withLanguage(.ru) {
                #expect(CPUPageModel.procsCaption(metric: .cpu, processCount: 412) == "топ по CPU · 412 процессов")
                #expect(CPUPageModel.procsCaption(metric: .mem, processCount: 1) == "топ по памяти · 1 процесс")
                #expect(CPUPageModel.procsCaption(metric: .mem, processCount: 2) == "топ по памяти · 2 процесса")
                #expect(CPUPageModel.procsCaption(metric: .mem, processCount: nil) == "топ по памяти")
            }
        }

        @Test func procBar() {
            func row(_ cpu: Double?) -> ProcEntry { ProcEntry(name: "x", cpu: cpu, memBytes: 1, pid: 5) }
            #expect(CPUPageModel.procBar(row(15.1), metric: .cpu) == .green)
            #expect(CPUPageModel.procBar(row(90), metric: .cpu) == .green)
            #expect(CPUPageModel.procBar(row(15.0), metric: .cpu) == .green)
            #expect(CPUPageModel.procBar(row(8.1), metric: .cpu) == .green)
            #expect(CPUPageModel.procBar(row(8.0), metric: .cpu) == .accent)
            #expect(CPUPageModel.procBar(row(nil), metric: .cpu) == .accent)
            #expect(CPUPageModel.procBar(row(50), metric: .mem) == .series)
            #expect(CPUPageModel.procBarOpacity(.cpu) == 0.20)
            #expect(CPUPageModel.procBarOpacity(.mem) == 0.18)
        }

        @Test func procTexts() {
            withLanguage(.en) {
                let r = ProcEntry(name: "Xcode", cpu: 18.44, memBytes: 3 * 1024 * 1024 * 1024, pid: 103)
                let cpuMode = CPUPageModel.procTexts(r, metric: .cpu)
                #expect(cpuMode.value == "18.4%" && cpuMode.secondary == fmtBytes(r.memBytes))
                let memMode = CPUPageModel.procTexts(r, metric: .mem)
                #expect(memMode.value == fmtBytes(r.memBytes) && memMode.secondary == "18.4%")
                let none = ProcEntry(name: "y", cpu: nil, memBytes: nil, pid: nil)
                #expect(CPUPageModel.procTexts(none, metric: .cpu).value == "—")
                #expect(CPUPageModel.procTexts(none, metric: .cpu).secondary == "—")
                #expect(CPUPageModel.procTexts(none, metric: .mem).value == "—")
                #expect(CPUPageModel.procTexts(none, metric: .mem).secondary == "—")
            }
            withLanguage(.ru) {
                let r = ProcEntry(name: "Xcode", cpu: 18.44, memBytes: 1024, pid: 103)
                #expect(CPUPageModel.procTexts(r, metric: .cpu).value == "18,4 %")
            }
        }

        @Test func showsActions() {
            #expect(!CPUPageModel.showsActions(pid: nil))
            #expect(!CPUPageModel.showsActions(pid: 0))
            #expect(!CPUPageModel.showsActions(pid: 1))
            #expect(CPUPageModel.showsActions(pid: 2))
        }

        @Test func heroWidths() {
            let a = CPUPageModel.heroWidths(total: 900)
            #expect(abs(a.hero - 254.857142857) < 0.001 && abs(a.tiles - 637.142857143) < 0.001)
            let b = CPUPageModel.heroWidths(total: 500)
            #expect(b.hero == 200 && b.tiles == 292)
            let c = CPUPageModel.heroWidths(total: 4)
            #expect(c.hero == 0 && c.tiles == 0)
            let d = CPUPageModel.heroWidths(total: 100)
            #expect(d.hero == 92 && d.tiles == 0, "hero clamps to total − 8")
        }
    }
}
