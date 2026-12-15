// Engine/AppModel+VisualFixture.swift
// VISUAL-COVERAGE: applies the fixed VisualFixture dataset to a fresh
// AppModel instead of starting live collection. App-only (not covered by
// Tests/MoonportTests — AppModel is @MainActor/@Observable, out of scope there).

import Foundation

extension AppModel {
    /// Fills every field the live loop would normally produce, from the fixed
    /// fixture dataset, and starts no background task.
    func applyVisualFixture() {
        let d = VisualFixture.make()
        load = d.load
        cpu = d.cpu
        mem = d.mem
        swap = d.swap
        disk = d.disk
        battery = d.battery
        socTempC = d.socTempC
        gpuUtil = VisualFixture.gpuUnavailableRequested ? nil : d.gpuUtil
        topCPU = d.topCPU
        topMem = d.topMem
        cpuHistory = d.cpuHistory
        // SOC-DETAILS: GPU history of the same 61 instants and the reference page-tick state (the page's `.task` must
        // not overwrite it: `applyFixture` locks the sampler).
        gpuHistory = d.gpuHistory.map { ($0.0, VisualFixture.gpuUnavailableRequested ? nil : $0.1) }
        socLive.applyFixture(Self.withFixtureMeans(d.socLive))
        report = d.report
        assessment = d.assessment
        history.applyFixture(d.history)
        reportText = d.reportText
        lastReportRender = (d.reportInput, L10nStore.shared.language)
        claudeBackup = d.claudeBackup
        claudeRun.applyFixture(job: d.claudeJob, attempt: d.claudeAttempt, diskConnected: true, action: .idle, size: d.claudeSize)
        fixtureNow = VisualFixture.referenceDate
        reportUpdatedAt = VisualFixture.referenceDate
        lastSampleAt = VisualFixture.referenceDate
        isCollectingReport = false
        // REDESIGN-HOME: Home's CPU tile «Processes» and the scan state («checked at 10:30»).
        processCount = 412
        processesSampled = true
        applyFixturePressure(.normal)
        applyFixtureThermal(.nominal)
        applyFixtureScan({
            var s = BlockState(.scan, createdAt: VisualFixture.referenceDate)
            s.begin(at: VisualFixture.referenceDate.addingTimeInterval(-20), showsLoading: false)
            s.succeed(at: VisualFixture.referenceDate)
            return s
        }())
        // REDESIGN-CPU: an ok CPU block, so the CPU page renders live values in the fixture.
        let ref = VisualFixture.referenceDate
        applyFixtureCPU({
            var s = BlockState(.cpu, createdAt: ref.addingTimeInterval(-4))
            s.begin(at: ref.addingTimeInterval(-2), showsLoading: false)
            s.succeed(at: ref)
            return s
        }(), highSince: nil)
        // REDESIGN-STORAGE: smartmontools present (the SMART card shows its tiles) and an ok folder-count block.
        smart.applyFixture(updatedAt: ref, tools: .installed, installing: false, failure: nil)
        applyFixtureFolders(VisualFixture.folderSizes(), block: {
            var s = BlockState(.folders, createdAt: ref.addingTimeInterval(-14))
            s.begin(at: ref.addingTimeInterval(-12), showsLoading: false)
            s.succeed(at: ref)
            return s
        }())
        // REDESIGN-MEMORY: an ok memory block, so the Memory page renders live values in the fixture.
        applyFixtureMemory({
            var s = BlockState(.memory, createdAt: ref.addingTimeInterval(-4))
            s.begin(at: ref.addingTimeInterval(-2), showsLoading: false)
            s.succeed(at: ref)
            return s
        }())
        // REDESIGN-BATTERY: an ok battery block + the fixture detail, so the Battery page renders live values.
        applyFixtureBattery(VisualFixture.batteryDetail, block: {
            var s = BlockState(.battery, createdAt: ref.addingTimeInterval(-4))
            s.begin(at: ref.addingTimeInterval(-3), showsLoading: false)
            s.succeed(at: ref)
            return s
        }())
        // REDESIGN-SYSTEM: the System page — one user holder + one system holder (sampled), brew checked just now,
        // startup list never checked, no energy apply in flight.
        applyFixtureWakeHolders(user: [WakeHolder(owner: "caffeinate", requester: "Terminal", ageSeconds: 5400)],
                                system: VisualFixture.systemWakeHolders, sampled: true)
        brew.applyFixture(checkedAt: ref, upgrading: false, progress: nil, error: nil, notice: nil, stoppable: false)
        startupItems.applyFixture(checkedAt: nil, removed: 0, checking: false, deleting: [], failure: nil)
        energy.applyFixture(.idle)
        // REDESIGN-BACKUPS: destination collected at the reference time, no poll sample, no action in flight.
        timeMachine.applyFixture(updatedAt: ref, backup: nil, action: .idle)
        // SOC-DETAILS: launch-argument variants of the SoC page (`-fixtureCores`, `-fixtureTemp`, ...).
        let socOptions = VisualFixture.SocFixtureOptions.fromLaunchArguments()
        if socOptions != VisualFixture.SocFixtureOptions() { applySocFixture(socOptions) }
        // REDESIGN-INFO-RESTORE: `-fixtureTM` / `-fixtureSecurity` variants of the Backups and Security pages.
        let edge = VisualFixture.EdgeOptions.fromLaunchArguments()
        if let d = VisualFixture.edgeTMDestination(edge.tm) { report.tmDest = .some(d) }
        if edge.security == .mixed { report.security = VisualFixture.mixedSecurity }
        if let scenario = VisualFixture.storageScenario {
            applyStorageFixture(scenario)
        } else {
            installStorageFakes(state: "", sizes: VisualFixture.folderSizes())
        }
        if let fixture = SocR18Fixture.launch() { applySocR18Fixture(fixture) }
    }
    var socFixtureRevealSections: Bool { socR18Fixture?.state == "home-tile" }
    var socFixtureReturnsHome: Bool { socR18Fixture?.state == "return" }
    var socInitialProcessHover: Bool { socR18Fixture?.state == "hover" && socR18Fixture?.interactive == false }
    var socInitialProcessPress: Bool { socR18Fixture?.state == "press" && socR18Fixture?.interactive == false }
    var socInitialProcessFocus: Bool { socR18Fixture?.state == "focus" && socR18Fixture?.interactive == false }

    /// SOC-DETAILS §2.7: one SoC page variant on top of the reference fixture (`applyVisualFixture` first). Each option
    /// maps to a `socLive.applyFixture`, `applyFixtureCPU` or `applyFixtureThermal` call, so the launch arguments and
    /// the snapshot suite (`fixtureHome { $0.applySocFixture(...) }`) set the same state.
    func applySocFixture(_ o: VisualFixture.SocFixtureOptions) {
        let ref = VisualFixture.referenceDate
        socTempC = VisualFixture.socTempC(o, reference: socTempC)
        applyFixtureThermal(VisualFixture.thermal(o))
        load = VisualFixture.loadAverage(o, reference: load ?? [])
        switch o.cpu {
        case .reference: break
        case .high:
            cpu = CPUUsage(user: 78.6, sys: 12.6, idle: 8.8)
            applyFixtureCPU(Self.fixtureCPUBlock(failed: false), highSince: ref.addingTimeInterval(-190))
        case .failed:
            applyFixtureCPU(Self.fixtureCPUBlock(failed: true), highSince: nil)
        case .notYet:
            applyFixtureCPU(BlockState(.cpu, createdAt: ref), highSince: nil)
        }
        let history = VisualFixture.socHistory(o, cpu: cpuHistory, gpu: gpuHistory)
        cpuHistory = history.cpu
        gpuHistory = history.gpu
        socLive.applyFixture(Self.withFixtureMeans(VisualFixture.socLive(o)))
    }

    var socFixtureDestination: Destination? {
        guard let fixture = socR18Fixture else { return nil }
        if fixture.startsOnHome { return .home }
        let processStates = ["list", "all", "short", "long", "partial", "busy-process", "list-wait", "empty", "sort",
                             "live", "open", "view-only", "confirm", "exit", "stale", "hover", "press", "focus", "click"]
        return Destination(.cpu, focus: processStates.contains(fixture.state) ? .procs : nil)
    }

    var socFixtureTransport: SocActionTransport? { socR18Fixture?.transport }
    var socFixtureSteppingAvailable: Bool { socR18Fixture?.canStep == true }
    var socGPUIsExplicitlyIdle: Bool { socR18Fixture?.state == "idle-gpu" }
    var socFixtureHasCombinedCPU: Bool { socR18Fixture?.record?.presentsCombinedCPU == true }
    var socInitialCoreDisclosure: Bool { ["per-core", "m3", "m5", "pro", "desktop", "many", "untyped", "idle-core",
                                         "missing-core"].contains(socR18Fixture?.state ?? "") }
    var socInitialMemorySort: Bool { socR18Fixture?.state == "sort" && socR18Fixture?.interactive == false }
    var socInitialAllProcesses: Bool { socR18Fixture?.state == "all" && socR18Fixture?.interactive == false }
    var socInitialConfirmation: Bool { socR18Fixture?.state == "confirm" && socR18Fixture?.interactive == false }
    var socInitialChartTogether: Bool { socR18Fixture?.state == "together" }
    var socInitialChartSample: Bool { ["pin", "inspect"].contains(socR18Fixture?.state ?? "") }
    var socInitialChartPin: Bool { socR18Fixture?.state == "pin" }
    var socInitialCompactWarning: Bool { socR18Fixture?.state == "compact-alert" }
    var socInitialAlertFocus: Bool { socR18Fixture?.state == "alert-target" }
    var socFixtureSolid: Bool { socR18Fixture?.state == "solid" }
    var socFixtureReducedMotion: Bool { socR18Fixture?.state == "still" }
    var socFixtureIncreasedContrast: Bool { ["ic-light", "ic-dark"].contains(socR18Fixture?.state ?? "") }
    var socFixtureIsDark: Bool? {
        switch socR18Fixture?.state {
        case "dark", "ic-dark": return true
        case "light", "ic-light": return false
        default: return nil
        }
    }
    var socInitialProcessResult: (String, SocActionOutcome)? {
        guard let fixture = socR18Fixture, fixture.seedsExit else { return nil }
        let outcome: SocActionOutcome = switch fixture.result {
        case .exited: .exited
        case .present: .stillPresent
        case .denied: .permissionDenied
        case .refused: .refused
        case .unknown: .unreadable(nil)
        case .replaced: .stale
        }
        return ("Xcode", outcome)
    }

    var socInitialProcessPID: Int32? {
        guard let fixture = socR18Fixture else { return nil }
        if fixture.interactive && ["open", "stale"].contains(fixture.state) { return nil }
        switch fixture.state {
        case "exit" where fixture.interactive: return fixture.processRows.first?.id.pid
        case "long", "open", "confirm", "stale": return fixture.processRows.first?.id.pid
        case "view-only": return fixture.processRows.first(where: { !$0.capabilities.canQuit && !$0.capabilities.canForce })?.id.pid
        default: return nil
        }
    }

    func advanceSocFixture() {
        guard var fixture = socR18Fixture, fixture.canStep, fixture.step < 100_000 else { return }
        fixture.step += 1
        applySocR18Fixture(fixture, pinLocale: false)
    }

    @discardableResult
    func removeExitedSocFixtureProcess(_ id: SocProcessID) -> Bool {
        guard var fixture = socR18Fixture, fixture.recordDeparture(id) else { return false }
        publishFixtureProcesses(fixture)
        socR18Fixture = fixture
        return true
    }

    func applySocR18Fixture(_ fixture: SocR18Fixture, pinLocale: Bool = true) {
        socR18Fixture = fixture
        if pinLocale, let locale = fixture.locale { L10nStore.shared.language = locale == "ru" ? .ru : .en }
        let state = fixture.state
        let record = fixture.record
        let now = fixture.now
        fixtureNow = now
        lastSampleAt = now
        let reading = ["first", "reading", "disabled"].contains(state)
        let noGPU = state == "no-gpu" || reading
        let busyRun = fixture.high && fixture.step != 1
        let temp: Int? = switch state {
        case "warm": 102
        case "serious": 103
        case "critical": 104
        case "unknown", "first", "reading", "disabled": nil
        default: 48
        }
        var options = VisualFixture.SocFixtureOptions()
        let thermal: ThermalLevel? = switch state {
        case "elevated": .fair
        case "serious": .serious
        case "critical": .critical
        case "unknown", "first", "disabled": nil
        default: .nominal
        }
        options.sensors = switch state {
        case "first", "sensors-pending": .notYet
        case "chip": .chipOnly
        case "parts": .otherOnly
        case "few-parts": .partial
        case "no-reading": .noData
        case "no-sensors": .unavailable
        case "idle-gpu": .gpuIdle
        default: .reference
        }
        var live = VisualFixture.socLive(options)
        if fixture.desktop {
            report.battery = nil
            battery = nil
            live.powerW = nil
            if case .rows(let sensors) = live.sensors { live.sensors = .rows(sensors.filter { $0.kind != .battery }) }
        }
        if state == "unknown" || state == "first" { live.powerW = nil }
        if state == "few-parts", case .rows(let sensors) = live.sensors {
            live.sensors = .rows(sensors.filter { $0.kind == .wireless || $0.kind == .ssd })
        }
        if let record, record.has("sensors") {
            live.sensors = record.sensors.map(SensorsState.rows) ?? .unavailable
        }
        if let record, record.has("watts") { live.powerW = record.watts }
        if let record, record.has("clients") {
            live.gpuRows = record.clients.map { $0.isEmpty ? .empty : .rows($0) } ?? .unavailable
        } else {
            if noGPU { live.gpuRows = .unavailable; live.gpuCoreCount = nil }
            if state == "gpu-empty" { live.gpuRows = .empty }
            if state == "tiny-zero" {
                live.gpuRows = .rows([GPUProcessRow(id: 1, name: "Renderer", sharePct: 0.2),
                                      GPUProcessRow(id: 2, name: "WindowServer", sharePct: 0)])
            }
            if state == "dominant" {
                live.gpuRows = .rows([GPUProcessRow(id: 1, name: "Renderer", sharePct: 64.8),
                                      GPUProcessRow(id: 2, name: "WindowServer", sharePct: 8.2)])
            }
        }
        live.cores = coreFixture(fixture, fallback: live.cores ?? [], busy: busyRun)
        live.coreLoadsFailed = state == "offline"
        live.hasCoreReading = !reading
        live = Self.withFixtureMeans(live)
        if let record, record.has("groups") { live.groupMeans = record.groupMeans }
        socLive.applyFixture(live)
        socTempC = record?.has("chip") == true && record?.chip == nil ? record?.chipTemperature : temp
        applyFixtureThermal(record?.has("thermal") == true ? record?.thermal : thermal)
        load = record?.has("averages") == true ? record?.averages : reading ? nil : [1.27, 1.64, 1.08]

        func cpuFraction(at index: Int) -> Double? {
            if reading { return nil }
            if state == "failure" {
                if index == (fixture.interactive ? 1 : 0) { return nil }
                if fixture.interactive && index == 2 { return 0 }
            }
            if fixture.high && index != 1 { return 86.3 }
            if state == "normal" { return 14.3 }
            return 20 + sin(Double(index) * 0.31) * 8 + Double(abs(index % 9))
        }
        func gpuShare(at index: Int) -> Int? {
            if noGPU { return nil }
            if state == "dominant" && index >= 0 { return 92 }
            return 24 + index % 9
        }
        let total = cpuFraction(at: fixture.step)
        cpu = record?.has("cpu") == true ? record?.cpu : total.map {
            CPUUsage(user: $0 * 0.78, sys: $0 * 0.22, idle: 100 - $0)
        }
        gpuUtil = record?.has("gpu") == true ? record?.gpu : gpuShare(at: fixture.step)
        let timeline = record?.has("history") == true ? record?.history ?? [] :
            (reading ? [0] : Array(-60...0)).map { relative -> (TimeInterval, Double?, Int?) in
                let instant = fixture.step + relative
                return (Double(relative) * 2, cpuFraction(at: instant), gpuShare(at: instant))
            }
        cpuHistory = timeline.compactMap { relative, cpu, _ in cpu.map { (now.addingTimeInterval(relative), $0) } }
        gpuHistory = timeline.map { relative, _, gpu in (now.addingTimeInterval(relative), gpu) }

        var stateBlock = BlockState(.cpu, createdAt: now.addingTimeInterval(-6))
        if !reading {
            stateBlock.begin(at: now.addingTimeInterval(-3), showsLoading: true)
            if total == nil { stateBlock.fail(.noReading) }
            else { stateBlock.succeed(at: now) }
        }
        let since: Date? = busyRun ? now.addingTimeInterval(fixture.step == 0 ? -120 : -Double(fixture.step - 2) * 2) : nil
        applyFixtureCPU(stateBlock, highSince: since)
        publishFixtureProcesses(fixture)
    }

    private func coreFixture(_ fixture: SocR18Fixture, fallback: [CoreGroupLoad], busy: Bool) -> [CoreGroupLoad] {
        if let record = fixture.record, record.has("groups") { return record.groups ?? [] }
        let shapes: [(String?, Int)] = switch fixture.model {
        case "m5": [("Super", 4), ("Efficiency", 6)]
        case "pro": [("Super", 6), ("Performance", 12)]
        case "m6", "desktop": [("Super", 2), ("Performance", 4), ("Efficiency", 6)]
        case "many": [("Performance", 16), ("Efficiency", 4)]
        case "untyped", "unknown": [(nil, 8)]
        default: []
        }
        var first = 0
        let coreGroups = shapes.isEmpty ? fallback.map(\.group) : shapes.map { name, count in
            defer { first += count }
            return CoreGroup(name: name, count: count, coreIndices: Array(first..<(first + count)))
        }
        return coreGroups.enumerated().map { groupIndex, group in
            let clock: FrequencyState
            if group.name == "Super" || group.name == nil || fixture.state == "missing-clock" { clock = .unavailable }
            else if fixture.state == "idle-core" && groupIndex == 0 { clock = .idle }
            else { clock = .mhz(group.name == "Efficiency" ? 1270 : 3950) }
            let loads: [Int?] = group.coreIndices.enumerated().map { offset, core in
                if ["offline", "reading", "first", "disabled"].contains(fixture.state) { return nil }
                if fixture.state == "missing-core" && groupIndex == 0 && offset == 0 { return nil }
                if fixture.state == "idle-core" && groupIndex == 0 { return 0 }
                return busy ? 82 + (core * 7) % 16 : 3 + (core * 7 + fixture.step) % 27
            }
            return CoreGroupLoad(group: group, loads: loads, frequency: clock)
        }
    }

    private func publishFixtureProcesses(_ fixture: SocR18Fixture) {
        let rows = fixture.processRows.map(\.entry)
        func withRanks(_ ordered: [ProcEntry]) -> [ProcEntry] {
            ordered.enumerated().map { index, entry in
                var row = entry
                row.rank = index + 1
                return row
            }
        }
        topCPU = withRanks(rows.rankedByCPU())
        topMem = withRanks(rows.rankedByMem())
        processCount = fixture.count
        processesSampled = fixture.state != "first" && fixture.state != "list-wait"
    }

    private static func withFixtureMeans(_ input: SocLiveFixture) -> SocLiveFixture {
        var fixture = input
        for group in input.cores ?? [] {
            fixture.groupMeans[group.group.coreIndices] = SocGroupSummary.mean(group.loads.map { $0.map(Double.init) })
        }
        return fixture
    }

    /// A CPU block that answered at the reference time, or one that failed 8 s later than its last good reading
    /// (the mockup's "last data 10:29:52").
    private static func fixtureCPUBlock(failed: Bool) -> BlockState {
        let ref = VisualFixture.referenceDate
        var s = BlockState(.cpu, createdAt: ref.addingTimeInterval(-60))
        s.begin(at: ref.addingTimeInterval(failed ? -40 : -2), showsLoading: false)
        s.succeed(at: ref.addingTimeInterval(failed ? -8 : 0))
        if failed {
            s.begin(at: ref.addingTimeInterval(-5), showsLoading: true)
            s.fail(.noReading)
        }
        return s
    }
}

extension AppModel {
    func applyStorageFixture(_ state: String) {
        let ref = VisualFixture.referenceDate
        var options = StoragePresentation(selected: "internal", lowPercent: 20)
        var sizes: FolderSizes? = VisualFixture.folderSizes(unreadable: [])
        var block = BlockState(.folders, createdAt: ref.addingTimeInterval(-14))
        block.begin(at: ref.addingTimeInterval(-12), showsLoading: false)
        block.succeed(at: ref)
        disk = DiskInfo(size: 256_000_000_000, avail: 76_800_000_000, dataUsed: 160_000_000_000,
                        sysUsed: 18_000_000_000, purgeable: 3_100_000_000)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        storage.applyFixture(fdaDenied: [])
        switch state {
        case "low": disk?.avail = 38_400_000_000
        case "critical": disk?.avail = 17_920_000_000
        case "loading", "status-loading": disk = nil
        case "disk-missing": disk?.avail = 0; disk?.hasImportantAvailability = false; disk?.purgeable = nil
        case "disk-zero": disk?.avail = 0; disk?.purgeable = nil
        case "disk-invalid": disk?.size = 0
        case "disk-partial": disk?.sysUsed = nil
        case "disk-conflict": disk?.sysUsed = 60_000_000_000
        case "disk-tiny": disk?.dataUsed = 178_000_000_000; disk?.sysUsed = 120_000_000
        case "disk-collapsed": disk?.size = 200_000_000_000; disk?.avail = 20_000_000_000; options.lowPercent = 10
        case "disk-pin": options.pin = .data
        case "disk-preview": options.pin = .data; options.preview = .system
        case "folders-system": options.segment = .system
        case "folders-counting": sizes = nil; block = BlockState(.folders, createdAt: ref)
        case "folders-timeout", "folders-cached-timeout", "folders-cached-failed":
            if state == "folders-timeout" { sizes = nil }
            block.begin(at: ref.addingTimeInterval(-11), showsLoading: sizes == nil)
            block.fail(state == "folders-cached-failed" ? .noReading : .timedOut)
        case "folders-empty": sizes?.homeDirs = []; sizes?.homeCaches = nil
        case "folders-long":
            sizes?.homeDirs += [DirSize(path: home + "/Project media and documents for an exceptionally long production name", bytes: 67_000_000_000),
                                DirSize(path: home + "/Music", bytes: 6_900_000_000)]
        case "folders-rerank": sizes?.homeDirs[2].bytes = 72_000_000_000
        case "fda-missing": storage.applyFixture(fdaDenied: Array(ProtectedLocations.table.prefix(5)))
        case "trash-confirm": options.panel = .question(1234)
        case "trash-unknown": options.panel = .question(nil); options.unknownSize = true
        case "trash-denied": options.panel = .failed(.notPermitted)
        case "trash-error": options.panel = .failed(.failed(detail: nil))
        case "smart-many-open": options.picker = true
        case "smart-failing", "smart-unavailable": options.selected = "/dev/disk4"
        case "status-visible": options.visible = .occupancy
        case "status-focus": options.visible = .occupancy; options.focusTag = true
        default: break
        }
        storage.presentation = options
        applyFixtureFolders(sizes, block: block)
        report.smart = VisualFixture.storageDrives(state)
        let tools = state.hasPrefix("tools-") || state.hasSuffix("-tools")
        report.smartctlPresent = !tools
        let stamp = state == "smart-read-failed" ? ref.addingTimeInterval(-300) : ref
        smart.applyFixture(updatedAt: report.smart == nil ? nil : stamp,
                           tools: state == "tools-needsbrew" ? .needsHomebrew : tools ? .installable : .installed,
                           installing: state == "tools-installing", failure: state == "tools-failed" ? .exitCode(1) : nil)
        installStorageFakes(state: state, sizes: sizes)
    }

    private func installStorageFakes(state: String, sizes: FolderSizes?) {
        var phase: StorageController.TrashPhase = .idle
        switch state {
        case "trash-counting": phase = .counting(UUID())
        case "trash-busy": phase = .submitting(UUID())
        case "trash-recount": phase = .refreshing
        default: break
        }
        let actions = StorageTrashActions(count: { done in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                done(state == "trash-unknown" ? nil : 1234)
            }
        }, empty: { done in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                done(state == "trash-denied" ? .notPermitted : state == "trash-error" ? .failed(detail: nil) : .emptied)
            }
        })
        storage.applyStorageActions(actions, phase: phase, counting: state == "folders-refresh" || phase == .refreshing) {
            [weak storage] in
            try? await Task.sleep(for: .seconds(1))
            var next = sizes ?? VisualFixture.folderSizes(unreadable: [])
            if storage?.trashPhase == .refreshing { next.homeDirs.removeAll { $0.path.hasSuffix("/.Trash") } }
            else if next.homeDirs.count > 2 { next.homeDirs[2].bytes = 72_000_000_000 }
            return next
        } install: { [weak smart] in
            smart?.applyFixture(updatedAt: VisualFixture.referenceDate, tools: .installable, installing: true, failure: nil)
            Task { @MainActor [weak smart] in
                try? await Task.sleep(for: .seconds(1))
                smart?.applyFixture(updatedAt: VisualFixture.referenceDate, tools: .installable, installing: false, failure: .exitCode(1))
            }
        }
    }
}
