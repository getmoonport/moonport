// Tests/MoonportTests/SocPageModelTests.swift
// SOC-DETAILS 1.6: the pure view models of the SoC page: readout chip, split, load average, cores card, GPU list, chart.
import CoreGraphics
import Foundation
import Testing
@testable import Moonport

@MainActor private func withEnglish(_ body: @MainActor () -> Void) {
    let saved = L10nStore.shared.language
    defer { L10nStore.shared.language = saved }
    L10nStore.shared.language = .en
    body()
}

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private let perf = CoreGroup(name: "Performance", count: 4, coreIndices: [4, 5, 6, 7])
private let eff = CoreGroup(name: "Efficiency", count: 4, coreIndices: [0, 1, 2, 3])

extension SerialTests {
    @MainActor struct SocPageModelTests {
        private func withFixtureModel(time: TimeSource = .live,
                                      _ body: (AppModel) async throws -> Void) async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let suite = "SocPageModelTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let model = AppModel(dataDirectory: directory, settings: AppSettings(defaults: defaults), time: time)
            defer { model.stop() }
            try await body(model)
        }

        @Test func staleProcessPublicationCannotReplaceANewerReport() async throws {
            try await withFixtureModel { model in
                let scheduled = model.nextProcessSampleSequence()
                let manual = model.nextProcessSampleSequence()
                let cpu = [ProcEntry(name: "CPU", cpu: 45, memBytes: 10, pid: 12)]
                let memory = [ProcEntry(name: "Memory", cpu: 3, memBytes: 50, pid: 13)]
                model.publishProcesses((cpu, memory, [], [], 412), sequence: manual)
                model.publishProcesses(([], [], [], [], 413), sequence: scheduled)
                #expect(model.topCPU == cpu && model.topMem == memory)
                #expect(model.processCount == 412 && model.processesSampled)
                model.publishProcesses(([], [], [], [], 0), sequence: model.nextProcessSampleSequence())
                #expect(model.topCPU.isEmpty && model.topMem.isEmpty && model.processCount == 412)
            }
        }

        @Test func cpuReprimeSuppressesTheLastSuccessAndWarning() async throws {
            try await withFixtureModel { model in
                model.applySocR18Fixture(try #require(SocR18Fixture(state: "high")))
                #expect(model.socCurrentCPU != nil && model.socWarningMinutes == 2)
                model.beginFastCPUSample(priming: true)
                #expect(model.socCurrentCPU == nil && model.socWarningMinutes == nil)
                #expect(model.cpuBlock.lastGoodAt != nil && model.cpuHighSince != nil)
            }
        }

        @Test func fixturePlaybackPreservesReadingsForEveryOverlappingInstant() async throws {
            try await withFixtureModel { model in
                model.applySocR18Fixture(try #require(SocR18Fixture(state: "tiny-zero")))
                guard case .rows(let clients) = model.socLive.gpuRows else {
                    Issue.record("missing tiny and zero GPU clients")
                    return
                }
                #expect(clients.map(\.sharePct) == [0.2, 0])
                model.applySocR18Fixture(try #require(SocR18Fixture(state: "dominant")))
                #expect(model.gpuUtil == 92 && model.gpuHistory.last?.1 == 92)
                for state in ["high", "failure", "dominant"] {
                    model.applySocR18Fixture(try #require(SocR18Fixture(state: state, interactive: true)))
                    for step in 1...3 {
                        let cpu = Dictionary(uniqueKeysWithValues: model.cpuHistory)
                        let gpu = Dictionary(uniqueKeysWithValues: model.gpuHistory)
                        let previous = model.socReadingAt
                        model.advanceSocFixture()
                        for (at, value) in model.cpuHistory where at <= previous { #expect(cpu[at] == value) }
                        for (at, value) in model.gpuHistory where at <= previous { #expect(gpu[at] == .some(value)) }
                        #expect(model.gpuUtil == model.gpuHistory.last?.1)
                        if state == "failure", step == 1 { #expect(model.socCurrentCPU == nil) }
                        if state == "failure", step == 2 { #expect(model.socCurrentCPU?.idle == 100) }
                        if state == "failure", step == 3 { #expect(model.socCurrentCPU != nil) }
                    }
                }
            }
        }

        @Test(arguments: ["exit", "stale"])
        func fixtureExitCommitsAfterPresentationCancellation(state: String) async throws {
            let (sent, markSent) = AsyncStream<Void>.makeStream()
            var resume: CheckedContinuation<Void, Never>?
            let time = TimeSource(now: { t0 }, sleep: { _ in
                await withCheckedContinuation {
                    resume = $0
                    markSent.yield(())
                }
            })
            try await withFixtureModel(time: time) { model in
                let snapshot = try #require(SocR18Fixture(state: "exit"))
                model.applySocR18Fixture(snapshot)
                #expect(model.socInitialProcessResult?.1 == .exited && model.processCount == 411)
                let arguments = ["-visualFixture", "-fixtureSocState", state, "-fixtureSocInteractive"]
                let fixture = try #require(SocR18Fixture.launch(arguments))
                model.applySocR18Fixture(fixture)
                let id = try #require(fixture.processRows.first?.id)
                #expect(model.socInitialProcessResult == nil && model.processCount == 412)
                let transport = fixture.transport
                let original = try #require(transport.inspect(id))
                let request = Task {
                    await model.requestSocProcess(.quit, inspection: original, transport: transport) {
                        Issue.record("cancelled presentation received the verified departure")
                    }
                }
                var iterator = sent.makeAsyncIterator()
                _ = await iterator.next()
                if state == "stale" {
                    model.advanceSocFixture()
                    #expect(model.processCount == 412 && !model.topCPU.contains { $0.instance == id })
                }
                request.cancel()
                resume?.resume()
                #expect(await request.value == .exited)
                #expect(model.processCount == 411 && !model.topCPU.contains { $0.instance == id })
                #expect(!model.topMem.contains { $0.instance == id } && !model.removeExitedSocFixtureProcess(id))
                markSent.finish()
            }
        }

        @Test func fixtureConfirmationAndRefusalHaveDistinctInputStarts() async throws {
            try await withFixtureModel { model in
                let snapshot = try #require(SocR18Fixture(state: "confirm"))
                model.applySocR18Fixture(snapshot)
                #expect(model.socInitialConfirmation && model.socInitialProcessPID != nil)
                let interactive = try #require(SocR18Fixture(state: "confirm", result: .refused, interactive: true))
                model.applySocR18Fixture(interactive)
                #expect(!model.socInitialConfirmation && model.socInitialProcessPID != nil)
                let id = try #require(interactive.processRows.first?.id)
                let original = try #require(interactive.transport.inspect(id))
                #expect(await interactive.transport.request(.force, original: original, confirmed: true) == .refused)
                #expect(model.processCount == 412)
            }
        }

        @Test(arguments: ["retain", "replace", "sort", "leave"])
        func sentRequestOwnsItsCompletionAcrossProcessPublications(interaction: String) async throws {
            let (sending, markSending) = AsyncStream<Void>.makeStream()
            let (verifying, markVerifying) = AsyncStream<Void>.makeStream()
            let release = DispatchSemaphore(value: 0)
            var resume: CheckedContinuation<Void, Never>?
            let time = TimeSource(now: { t0 }, sleep: { _ in
                await withCheckedContinuation {
                    resume = $0
                    markVerifying.yield(())
                }
            })
            try await withFixtureModel(time: time) { model in
                let fixture = try #require(SocR18Fixture(state: "exit", interactive: true))
                model.applySocR18Fixture(fixture)
                let id = try #require(fixture.processRows.first?.id)
                let original = try #require(fixture.transport.inspect(id))
                let row = SocRankState.RowID.verified(id)
                let replacement = SocProcessID(pid: id.pid, startSeconds: id.startSeconds + 1, startMicroseconds: 0)
                let rankReplacement = ProcEntry(name: "Replacement", cpu: 40, memBytes: 90, pid: id.pid, instance: replacement)
                let unrelated = ProcEntry(name: "Other", cpu: 18, memBytes: 30, pid: 99)
                let transport = SocActionTransport(mode: .fixture, inspect: { _ in original }, send: { _, _ in
                    markSending.yield(())
                    guard release.wait(timeout: .now() + 5) == .success else {
                        Issue.record("Timed out waiting for the process publication")
                        markVerifying.finish()
                        return .refused
                    }
                    return .sent
                }, verify: { pid in
                    #expect(pid == id.pid)
                    return .known(.init(id: replacement, realUID: 501, effectiveUID: 501, isSystem: false))
                })
                var rank = SocRankState()
                @MainActor func updateRank() {
                    _ = rank.reduce(.update(cpu: model.topCPU, memory: model.topMem, sampledCount: model.processCount ?? 0))
                }
                updateRank()
                _ = rank.reduce(.open(row))
                _ = rank.reduce(.inspected(row, rank.requestGeneration, original))
                _ = rank.reduce(.action(.quit))
                let token = try #require(rank.request)
                let task = Task {
                    defer {
                        markSending.finish()
                        markVerifying.finish()
                    }
                    return await model.requestSocProcess(.quit, inspection: original, transport: transport,
                                                         dispatch: token.dispatch)
                }
                var sends = sending.makeAsyncIterator()
                _ = await sends.next()
                model.publishProcesses(([unrelated], [unrelated], [], [], 414), sequence: model.nextProcessSampleSequence())
                updateRank()
                #expect(rank.inspectedID == nil && rank.request == token && !token.dispatch.wasSent)
                #expect(rank.processCount == 414 && rank.rows.map(\.entry) == [unrelated])
                release.signal()

                var checks = verifying.makeAsyncIterator()
                _ = await checks.next()
                model.publishProcesses(([rankReplacement, unrelated], [unrelated, rankReplacement], [], [], 413),
                                       sequence: model.nextProcessSampleSequence())
                updateRank()
                #expect(rank.request == token && token.dispatch.wasSent && rank.processCount == 413)
                switch interaction {
                case "replace": _ = rank.reduce(.open(.verified(replacement)))
                case "sort": _ = rank.reduce(.sort(.mem))
                case "leave":
                    _ = rank.reduce(.hidden)
                    task.cancel()
                default: break
                }

                resume?.resume()
                let outcome = await task.value
                #expect(outcome == .exited)
                _ = rank.reduce(.completion(token, outcome))
                _ = rank.reduce(.completion(token, .stillPresent))
                #expect(rank.result == (interaction == "retain" ? .exited : nil))
                #expect(rank.request == nil)
                #expect(rank.inspectedID == (interaction == "replace" ? .verified(replacement) : nil))
            }
        }

        // MARK: columns (design 7.5)

        @Test func columnsFourPerGroupAtEveryWidth() {
            for a in [584, 834, 1484] as [CGFloat] { #expect(SocCoresCardModel.columns(count: 4, cellsArea: a) == 4, "A = \(a)") }
        }

        @Test func columnsSixteenCoresBalanceTheRows() {
            #expect(SocCoresCardModel.columns(count: 16, cellsArea: 584) == 4)    // fit 5 -> 4 rows of 4
            #expect(SocCoresCardModel.columns(count: 16, cellsArea: 834) == 6)    // fit 7 -> 6 + 6 + 4
            #expect(SocCoresCardModel.columns(count: 16, cellsArea: 1484) == 8)   // fit 13 -> 8 + 8
        }

        @Test func columnsEdges() {
            #expect(SocCoresCardModel.columns(count: 1, cellsArea: 10) == 1)
            #expect(SocCoresCardModel.columns(count: 0, cellsArea: 500) == 1)
            #expect(SocCoresCardModel.columns(count: 2, cellsArea: 0) == 1)        // fit = max(1, 0) = 1 -> 2 rows of 1
            #expect(SocCoresCardModel.columns(count: 128, cellsArea: 1484) == 13)  // fit 13 -> 10 rows, no upper limit on n
        }

        @Test func independentTaskAndClientScales() {
            #expect(SocUsageScale.tasks(values: [0, 2.34, .nan], cores: 8) == 8)
            #expect(SocUsageScale.tasks(values: [8.01], cores: 8) == 9)
            #expect(SocUsageScale.tasks(values: [0], cores: 0) == nil)
            #expect(SocUsageScale.tasks(values: [-1, .infinity], cores: 8) == nil)
            for (share, scale) in [(0.04, 1.0), (0.2, 1), (1, 1), (1.01, 10), (10, 10),
                                   (10.01, 100), (100, 100), (101, 101)] {
                #expect(SocUsageScale.clients(shares: [share, nil, .nan]) == scale)
            }
            #expect(SocUsageScale.clients(shares: [101.01, -1, .infinity, nil]) == nil)
            #expect(SocUsageScale.clientMarker(share: 0.04, scale: 1) == nil)
            #expect(SocUsageScale.clientMarker(share: 0.21, scale: 1) == 0.21)
        }

        @Test func groupMeanRoundsOnceForTheWholePercentLabel() {
            let mean = SocGroupSummary.mean([42, 32, 19, 29])
            #expect(mean == 30.5)
            #expect(mean.map(SocGroupSummary.wholePercent) == 31)
            #expect(SocGroupSummary.mean([0, 0]).map(SocGroupSummary.wholePercent) == 0)
            #expect(SocGroupSummary.mean([100, 100]).map(SocGroupSummary.wholePercent) == 100)
            for unavailable in [[50, nil], [50, .nan], [50, .infinity], [50, -1], [50, 101]] as [[Double?]] {
                #expect(SocGroupSummary.mean(unavailable).map(SocGroupSummary.wholePercent) == nil)
            }
        }

        @Test func chipIdentityQualifiesTheFullCPUCountInBothLanguages() {
            #expect(AppLanguage.en.strings.socCPUCoreCount(1) == "1 CPU core")
            #expect(AppLanguage.en.strings.socCPUCoreCount(8) == "8 CPU cores")
            #expect(AppLanguage.ru.strings.socCPUCoreCount(1) == "1 ядро CPU")
            #expect(AppLanguage.ru.strings.socCPUCoreCount(8) == "8 ядер CPU")
        }

        @Test func groupMeansUsePreciseTicksAndRequireEveryMember() {
            let previous = CoreTicks(user: 0xFFFF_FFFF, system: 1, idle: 8, nice: 5)
            let next = CoreTicks(user: 0, system: 2, idle: 12, nice: 6)
            let loads = CoreLoadReader.preciseUsage(prev: [previous, previous], cur: [next, previous])
            #expect(abs((loads[0] ?? 0) - 300.0 / 7) < 1e-10)
            #expect(loads[1] == nil)
            #expect(CoreLoadReader.preciseUsage(prev: [], cur: [next]) == [nil])
            #expect(SocGroupSummary.mean(loads) == nil)
            #expect(SocGroupSummary.mean([]) == nil)
            #expect(SocGroupSummary.mean([49.6, 49.6, 50.6])?.rounded() == 50)
            #expect(SocGroupSummary.mean([50, 50, 51]) != SocGroupSummary.mean([49.6, 49.6, 50.6]))
            let levels = [PerfLevel(name: "Performance", count: 2), PerfLevel(name: "Efficiency", count: 2)]
            let expected = [CoreGroup(name: "Performance", count: 2, coreIndices: [2, 3]),
                            CoreGroup(name: "Efficiency", count: 2, coreIndices: [0, 1])]
            #expect(CoreTopology.resolve(levels: levels, clusterLetters: ["E", "E", "P", "P"], ncpu: 4) == expected)
            #expect(CoreTopology.resolve(levels: levels, clusterLetters: ["E", "S", "P", "P"], ncpu: 4)
                    == CoreTopology.unknownGroup(ncpu: 4))
        }

        // MARK: readout chip

        @Test func readoutWideShowsFullThermalAndPrefix() {
            withEnglish {
                let r = SocReadout.make(socTempC: 58, thermal: .nominal, powerW: 6.8, narrow: false, tagVisible: false)
                #expect(r.temperature?.value == "58 °C" && r.temperature?.zone == 0 && r.temperature?.word == nil)
                #expect(r.thermal?.text == "thermal: normal" && r.thermal?.word == "normal" && r.thermal?.step == 0 && r.thermal?.tone == .green)
                #expect(r.power.text == "Whole Mac · 6.8 W" && r.power.help == "Estimated power demand of the whole Mac." && r.power.available)
            }
        }

        @Test func readoutShorteningOrder() {
            withEnglish {
                // Narrow: the thermal word only, power unchanged.
                let narrow = SocReadout.make(socTempC: 58, thermal: .fair, powerW: 6.8, narrow: true, tagVisible: false)
                #expect(narrow.thermal?.text == "elevated" && narrow.thermal?.full == "thermal: elevated")
                #expect(narrow.power.prefix == "Whole Mac")
                // Narrow with the state tag: also no prefix. The power segment stays.
                let tagged = SocReadout.make(socTempC: 58, thermal: .fair, powerW: 6.8, narrow: true, tagVisible: true)
                #expect(tagged.thermal?.text == "elevated" && tagged.power.prefix == nil && tagged.power.text == "6.8 W")
                // Wide with the tag: nothing shortened.
                let wide = SocReadout.make(socTempC: 58, thermal: .fair, powerW: 6.8, narrow: false, tagVisible: true)
                #expect(wide.thermal?.text == "thermal: elevated" && wide.power.prefix == "Whole Mac")
            }
        }

        @Test func powerScopeAndChargingAreIndependentInBothLanguages() {
            let previous = L10nStore.shared.language
            defer { L10nStore.shared.language = previous }
            for language in [AppLanguage.en, .ru] {
                L10nStore.shared.language = language
                func power(_ state: BatteryChargeState?, watts: Double? = 9.3) -> SocReadout.Power {
                    SocReadout.make(socTempC: nil, thermal: nil, powerW: watts, narrow: false,
                                    tagVisible: false, batteryState: state).power
                }
                let expected = language == .en ? "Whole Mac · 9.3 W" : "Весь Mac · 9,3 Вт"
                let states: [BatteryChargeState?] = [.charging, .charged, .discharging, .finishingCharge,
                                                     .notCharging, .other("unknown"), nil]
                for state in states {
                    let reading = power(state)
                    #expect(reading.text == expected && reading.available)
                    #expect(reading.isCharging == (state == .charging))
                }
                #expect(power(nil).batteryStatus == L.socPowerBatteryUnknown)
                #expect(power(.other("unknown")).batteryStatus == L.socPowerBatteryUnknown)
                #expect(power(.charging).batteryStatus == L.socPowerBatteryState(L.battStateCharging))
                let unavailable = power(.charging, watts: nil)
                #expect(unavailable.value == "—" && !unavailable.available && unavailable.isCharging)
            }
        }

        @Test func readoutTemperatureZonesAndMarker() {
            withEnglish {
                @MainActor func temp(_ t: Int, _ th: ThermalLevel? = nil) -> SocReadout.Temperature? {
                    SocReadout.make(socTempC: t, thermal: th, powerW: nil, narrow: false, tagVisible: false).temperature
                }
                #expect(temp(99)?.zone == 0 && temp(99)?.word == nil)
                #expect(temp(100)?.zone == 1 && temp(100)?.word == "warm")
                #expect(temp(115, .nominal)?.zone == 1, "temperature alone never gives hot")
                #expect(temp(58, .fair)?.zone == 2 && temp(58, .fair)?.word == "hot")
                #expect(temp(103, .critical)?.zone == 2)
                #expect(temp(58, .fair)?.markerX == SocReadout.markerX(celsius: 58), "hot from the thermal state keeps the marker at the reading")
                #expect(SocReadout.markerX(celsius: 30) == 0)
                #expect(SocReadout.markerX(celsius: 110) == 1)
                #expect(SocReadout.markerX(celsius: 109) < 1, "readings up to 110 °C are not clamped")
                #expect(SocReadout.markerX(celsius: 20) == 0)        // clamped
                #expect(SocReadout.markerX(celsius: 120) == 1)       // clamped
                #expect(abs(SocReadout.markerX(celsius: 70) - 40.0 / 80) < 1e-9)
                #expect(SocReadout.warmMarkerX == 0.875)
            }
        }

        /// CHIP-TEMP-THRESHOLDS: the gauge's segments and marker come from the one scale on `SocReadout`.
        @MainActor @Test func gaugeGeometrySharesScale() {
            let s30 = SocTemperatureGauge.segmentWidths(width: 30)
            #expect(abs(s30.normal - 24.5) < 1e-9 && abs(s30.warm - 3.5) < 1e-9)
            let s34 = SocTemperatureGauge.segmentWidths(width: 34)
            #expect(abs(s34.normal - 28) < 1e-9 && abs(s34.warm - 4) < 1e-9)
            func center(_ t: Int, _ w: CGFloat) -> CGFloat { SocTemperatureGauge.markerCenter(markerX: SocReadout.markerX(celsius: t), width: w) }
            #expect(center(30, 30) == 0 && abs(center(110, 30) - 30) < 1e-9)
            #expect(abs(center(65, 30) - 12.25) < 1e-9, "middle of the scale's normal part = middle of the normal segment")
            #expect(center(99, 30) < s30.normal, "99 °C lands inside the normal segment")
            #expect(abs(center(100, 30) - 26.5) < 1e-9, "100 °C = start of the warm segment, after the gap")
            #expect(abs(center(105, 34) - 32) < 1e-9)
            #expect(SocTemperatureGauge.segment(markerX: SocReadout.markerX(celsius: 99)) == 0)
            #expect(SocTemperatureGauge.segment(markerX: SocReadout.markerX(celsius: 100)) == 1)
        }

        @Test func readoutThermalToneAndStep() {
            withEnglish {
                @MainActor func th(_ l: ThermalLevel) -> SocReadout.Thermal? { SocReadout.make(socTempC: nil, thermal: l, powerW: nil, narrow: false, tagVisible: false).thermal }
                #expect(th(.nominal)?.step == 0 && th(.nominal)?.tone == .green)
                #expect(th(.fair)?.step == 1 && th(.fair)?.tone == .neutral)
                #expect(th(.serious)?.step == 2 && th(.serious)?.tone == .amber && th(.serious)?.text == "thermal: high")
                #expect(th(.critical)?.step == 3 && th(.critical)?.tone == .hot)
                #expect(th(.nominal)?.help == L.cpuThermalHelpNominal)   // the app's existing long texts are kept
            }
        }

        @Test func readoutUnavailableItems() {
            withEnglish {
                let r = SocReadout.make(socTempC: nil, thermal: nil, powerW: nil, narrow: true, tagVisible: true)
                #expect(r.temperature == nil && r.thermal == nil)
                #expect(r.power.value == "—" && !r.power.available && r.power.help == "Power, whole Mac: Not available on this Mac")
            }
        }

        // MARK: split and load average

        @Test func splitKeepsOneDecimalAndDoesNotForceHundred() {
            withEnglish {
                let s = SocSplit.make(cpu: CPUUsage(user: 16.0, sys: 2.4, idle: 81.5))
                #expect(s.user == "16.0%" && s.system == "2.4%" && s.idle == "81.5%")
                #expect(abs(s.userFraction - 0.16) < 1e-9 && abs(s.idleFraction - 0.815) < 1e-9)
                let none = SocSplit.make(cpu: nil)
                #expect(none.user == "—" && none.system == "—" && none.idle == "—" && none.userFraction == 0 && none.idleFraction == 0)
            }
        }

        @Test func loadAverageTwoDecimalsOrDashes() {
            withEnglish {
                let l = SocLoadAverage.make(load: [1.3, 1.73, 128.0])
                #expect(l.one == "1.30" && l.five == "1.73" && l.fifteen == "128.00" && l.available)
                #expect(SocLoadAverage.make(load: nil).one == "—" && !SocLoadAverage.make(load: nil).available)
                #expect(SocLoadAverage.make(load: [1, 2]).fifteen == "—")
            }
        }

        // MARK: cores card

        private func load(_ g: CoreGroup, _ loads: [Int?], _ f: FrequencyState = .notYet) -> CoreGroupLoad {
            CoreGroupLoad(group: g, loads: loads, frequency: f)
        }

        /// The cells of one group through the live per-cell helpers, as the cores card builds them.
        private func cells(_ item: CoreGroupLoad, loadFailed: Bool = false, hasReading: Bool = true) -> [SocCoresCardModel.Cell] {
            item.group.coreIndices.indices.map { n in
                let load: Int? = n < item.loads.count ? item.loads[n] : nil
                return SocCoresCardModel.cell(id: SocCoresCardModel.cellID(groupName: item.group.name, index: n), load: load,
                                              loadFailed: loadFailed, hasReading: hasReading)
            }
        }

        @Test func coresCardHeadingsCellsAndFrequency() {
            withEnglish {
                let p = load(perf, [13, 1, 2, 100], .mhz(3953)), e = load(eff, [14, 14, 9, nil], .idle)
                #expect(SocCoresCardModel.caption(loadFailed: false) == "load per core")
                #expect([perf, eff].map(SocCoresCardModel.heading) == ["Performance · 4", "Efficiency · 4"])
                #expect([perf, eff].map { SocCoresCardModel.hue(forName: $0.name) } == [0, 1])
                #expect(cells(p).map(\.id) == ["P1", "P2", "P3", "P4"])
                #expect(cells(p).map(\.valueText) == ["13%", "1%", "2%", "100%"])
                #expect(cells(p)[3].fraction == 1)
                #expect(cells(e)[3].valueText == "—" && cells(e)[3].fraction == 0)
                let f0 = SocCoresCardModel.frequency(p.frequency)
                #expect(f0.text == "3.95 GHz" && f0.help == "Average speed while the cores were active.")
                #expect(SocCoresCardModel.frequency(e.frequency).text == "idle")
            }
        }

        @Test func coresCardReadingWithAllNilLoadsShowsDash() {
            withEnglish {
                #expect(cells(load(perf, [nil, nil, nil, nil])).allSatisfy { $0.valueText == "—" && $0.fraction == 0 })
            }
        }

        @Test func coresCardNotYetKeepsHeadingsWithEmptyCells() {
            withEnglish {
                let p = load(perf, [nil, nil, nil, nil]), e = load(eff, [nil, nil, nil, nil])
                #expect([perf, eff].map(SocCoresCardModel.heading) == ["Performance · 4", "Efficiency · 4"])
                #expect((cells(p, hasReading: false) + cells(e, hasReading: false)).allSatisfy { $0.valueText == "" && $0.fraction == 0 })
                let f = SocCoresCardModel.frequency(p.frequency)
                #expect(f.text == "—" && f.help == nil)
            }
        }

        @Test func coresCardFailedCallKeepsGroupsAndChangesTheCaption() {
            withEnglish {
                let p = load(perf, [nil, nil, nil, nil], .unavailable)
                #expect(SocCoresCardModel.caption(loadFailed: true) == "Not available on this Mac")
                #expect(cells(p, loadFailed: true).allSatisfy { $0.valueText == "" })
                let f = SocCoresCardModel.frequency(p.frequency)
                #expect(f.text == "—" && f.help == "Not available on this Mac")
            }
        }

        @Test func coresCardUnknownTypeIsOneGroupCoresN() {
            withEnglish {
                let g = CoreGroup(name: nil, count: 8, coreIndices: Array(0..<8))
                let item = load(g, Array(repeating: 5, count: 8), .unavailable)
                #expect(SocCoresCardModel.heading(g) == "Cores · 8" && SocCoresCardModel.hue(forName: g.name) == 0)
                #expect(cells(item).map(\.id) == ["1", "2", "3", "4", "5", "6", "7", "8"])
                #expect(SocCoresCardModel.frequency(item.frequency).text == "—")
            }
        }

        @Test func coresCardThirdTypeAndUnfamiliarName() {
            withEnglish {
                let sup = CoreGroup(name: "Super", count: 2, coreIndices: [8, 9])
                #expect([sup, perf, eff].map(SocCoresCardModel.heading) == ["Super · 2", "Performance · 4", "Efficiency · 4"])
                #expect([sup, perf, eff].map { SocCoresCardModel.hue(forName: $0.name) } == [2, 0, 1])
                #expect(cells(load(sup, [1, 2])).map(\.id) == ["S1", "S2"])
            }
        }

        // MARK: GPU list

        @Test func gpuListCaption() {
            withEnglish {
                #expect(SocGPUListModel.caption(coreCount: 8) == "8 GPU cores · top by GPU")
                #expect(SocGPUListModel.caption(coreCount: nil) == "top by GPU")
                #expect(SocGPUListModel.caption(coreCount: 128) == "128 GPU cores · top by GPU")
            }
        }

        @Test func gpuListRows() {
            withEnglish {
                let rows = [GPUProcessRow(id: 108, name: "Terminal", sharePct: 12.34),
                            GPUProcessRow(id: 101, name: "WindowServer", sharePct: 0),
                            GPUProcessRow(id: 5, name: "Odd", sharePct: nil)]
                let list = rows.map(SocGPUListModel.row)
                #expect(list.map(\.id) == [108, 101, 5])
                #expect(list.map(\.valueText) == ["12.3%", "0.0%", "—"])
                #expect(list.map(\.muted) == [false, true, true])
                #expect(abs(list[0].fraction - 0.1234) < 1e-9 && list[2].fraction == 0)
            }
        }

        // MARK: chart

        private func cpuSamples(count: Int, step: Double, endingAt end: Date) -> [(Date, Double)] {
            (0..<count).map { i in (end.addingTimeInterval(-Double(count - 1 - i) * step), Double(i % 50)) }
        }

        @Test func chartWindowAtTwoSecondsHoldsSixtyOneSamples() {
            let s = SocChartModel.series(cpu: cpuSamples(count: 61, step: 2, endingAt: t0), gpu: [], now: t0, interval: 2)
            #expect(s.cpu.count == 1 && s.cpu[0].points.count == 61)
            #expect(s.windowStart == t0.addingTimeInterval(-120) && s.windowEnd == t0)
        }

        @Test func timelineBreaksIndependentlyAndPinRequiresTheSameSample() {
            for interval in [2, 5, 10] {
                let a = t0.addingTimeInterval(-Double(interval * 2))
                let b = t0.addingTimeInterval(-Double(interval))
                let cpu = [(a, 5.0), (t0, 40.0)]
                let gpu: [(Date, Int?)] = [(a, 3), (b, 22), (t0, nil)]
                let chart = SocChartModel.series(cpu: cpu, gpu: gpu, now: t0, interval: interval)
                #expect(chart.cpu.map { $0.points.count } == [1, 1])
                #expect(chart.gpu.map { $0.points.count } == [2])
                #expect(chart.timeline.map(\.breakCPU) == [true, true, true])
                #expect(chart.timeline.map(\.breakGPU) == [true, false, true])
                let points = chart.hoverSamples
                #expect(points.map(\.t) == [a, b, t0])
                let pin = SocHistoryTimeline.nearest(to: a.addingTimeInterval(Double(interval) / 2), in: points)
                #expect(pin?.t == a)
                #expect(SocHistoryTimeline.movePin(pin, .next, in: points)?.t == b)
                #expect(SocHistoryTimeline.retainedPin(pin, in: Array(points.dropFirst())) == nil)
                #expect(SocHistoryTimeline.retainedPin(pin, in: [SocChartSample(t: a, cpu: 15, gpu: 3)]) == nil)
            }
        }

        @Test func aFittingRegisterCanScrollWithoutTheCardTitle() {
            let card = CGRect(x: 0, y: -70, width: 600, height: 490)
            let rows = CGRect(x: 0, y: 0, width: 600, height: 410)
            #expect(SocProcessExpansionTarget.reveal(card: card, register: rows, viewportHeight: 425) == nil)
            #expect(SocProcessExpansionTarget.reveal(card: card, register: rows.offsetBy(dx: 0, dy: 20),
                                                     viewportHeight: 425) == .register)
        }

        @Test func chartWindowSampleCountsByInterval() {
            #expect(SocChartModel.series(cpu: cpuSamples(count: 61, step: 5, endingAt: t0), gpu: [], now: t0, interval: 5).cpu[0].points.count == 25)
            #expect(SocChartModel.series(cpu: cpuSamples(count: 61, step: 10, endingAt: t0), gpu: [], now: t0, interval: 10).cpu[0].points.count == 13)
        }

        @Test func chartSamplesOlderThanTwoMinutesAreDropped() {
            let s = SocChartModel.series(cpu: cpuSamples(count: 70, step: 2, endingAt: t0), gpu: [], now: t0, interval: 2)
            #expect(s.cpu[0].points.count == 61)
            #expect(s.cpu[0].points.first?.t == t0.addingTimeInterval(-120))
        }

        @Test func chartIntervalChangeKeepsRealTimestamps() {
            // 30 samples at 2 s, then the user switches to 10 s and 6 more arrive. Judged with interval 10: no gap.
            var cpu = cpuSamples(count: 30, step: 2, endingAt: t0.addingTimeInterval(-60))
            cpu += (1...6).map { (t0.addingTimeInterval(-60 + Double($0) * 10), 10.0) }
            let s = SocChartModel.series(cpu: cpu, gpu: [], now: t0, interval: 10)
            #expect(s.cpu.count == 1 && s.cpu[0].points.count == 36)
            #expect(s.cpu[0].points.map(\.t) == cpu.map(\.0))
            // The same list judged at 2 s breaks at every 10 s step (10 > 2.5 × 2): the 30 old samples, then 6 lone dots.
            #expect(SocChartModel.series(cpu: cpu, gpu: [], now: t0, interval: 2).cpu.count == 7)
        }

        @Test func chartGapBreaksTheLine() {
            let cpu: [(Date, Double)] = [(-40, 1), (-38, 2), (-36, 3), (-20, 4), (-18, 5)].map { (t0.addingTimeInterval($0.0), $0.1) }
            let s = SocChartModel.series(cpu: cpu, gpu: [], now: t0, interval: 2)   // 16 s > 2.5 × 2
            #expect(s.cpu.map { $0.points.count } == [3, 2])
            #expect(Set(s.cpu.map(\.id)).count == 2)
            // A gap above 2.5 intervals breaks, at or below it joins.
            let atLimit: [(Date, Double)] = [(-10, 1), (-5, 2), (-2.4, 3)].map { (t0.addingTimeInterval($0.0), $0.1) }
            #expect(SocChartModel.series(cpu: atLimit, gpu: [], now: t0, interval: 2).cpu.count == 1)   // 5.0 s = 2.5 × 2
            let above: [(Date, Double)] = [(-10, 1), (-4.9, 2)].map { (t0.addingTimeInterval($0.0), $0.1) }
            #expect(SocChartModel.series(cpu: above, gpu: [], now: t0, interval: 2).cpu.count == 2)     // 5.1 s
            #expect(SocChartModel.series(cpu: above, gpu: [], now: t0, interval: 3).cpu.count == 1)     // 5.1 s <= 7.5 s
        }

        @Test func chartNilGpuBreaksOnlyTheGpuSeries() {
            let cpu = cpuSamples(count: 5, step: 2, endingAt: t0)
            let gpu: [(Date, Int?)] = zip(cpu, [4, nil, 6, 7, 8] as [Int?]).map { ($0.0, $1) }
            let s = SocChartModel.series(cpu: cpu, gpu: gpu, now: t0, interval: 2)
            #expect(s.cpu.count == 1)
            #expect(s.gpu.map { $0.points.count } == [1, 3])
            #expect(s.gpu[0].isDot && !s.gpu[1].isDot)
            #expect(s.gpu[0].points[0].v == 4)
        }

        @Test func chartLoneSampleBetweenGapsIsADot() {
            let cpu: [(Date, Double)] = [(-60, 1), (-58, 2), (-40, 3), (-20, 4), (-18, 5)].map { (t0.addingTimeInterval($0.0), $0.1) }
            let s = SocChartModel.series(cpu: cpu, gpu: [], now: t0, interval: 2)
            #expect(s.cpu.map { $0.points.count } == [2, 1, 2])
            #expect(s.cpu.map(\.isDot) == [false, true, false])
        }

        @Test func chartStates() {
            withEnglish {
                let full = cpuSamples(count: 61, step: 2, endingAt: t0)
                let gpuFull: [(Date, Int?)] = full.map { ($0.0, 5) }
                #expect(SocChartModel.series(cpu: full, gpu: gpuFull, now: t0, interval: 2).state == .full)
                // Just launched: one or zero samples.
                #expect(SocChartModel.series(cpu: [], gpu: [], now: t0, interval: 2).state == .collecting)
                #expect(SocChartModel.series(cpu: [full[60]], gpu: [(full[60].0, 5)], now: t0, interval: 2).state == .collecting)
                // Less than two minutes since launch.
                let few = Array(full.suffix(20))
                #expect(SocChartModel.series(cpu: few, gpu: few.map { ($0.0, 5) }, now: t0, interval: 2).state == .partial)
                // GPU source missing: CPU line only.
                let missing = SocChartModel.series(cpu: full, gpu: full.map { ($0.0, nil) }, now: t0, interval: 2)
                #expect(missing.state == .gpuMissing && missing.gpu.isEmpty && !missing.cpu.isEmpty)
                #expect(SocChartModel.series(cpu: full, gpu: [], now: t0, interval: 2).state == .gpuMissing)
                // Both missing.
                #expect(SocChartModel.series(cpu: [], gpu: full.map { ($0.0, nil) }, now: t0, interval: 2).state == .unavailable)
                #expect(SocChartModel.series(cpu: full, gpu: [], now: t0, interval: 2).xLabels == ["−2 min", "−1 min", "now"])
            }
        }

        @Test func chartGapInsideACoveredWindowStaysFull() {
            let a = cpuSamples(count: 20, step: 2, endingAt: t0.addingTimeInterval(-80))
            let b = cpuSamples(count: 20, step: 2, endingAt: t0)
            let s = SocChartModel.series(cpu: a + b, gpu: (a + b).map { ($0.0, 3) }, now: t0, interval: 2)
            #expect(s.cpu.count == 2 && s.state == .full)   // the oldest sample sits at the left edge; the gap is drawn as a break
        }
    }
}
