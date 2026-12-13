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
        socLive.applyFixture(d.socLive)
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
    }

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
        socLive.applyFixture(VisualFixture.socLive(o))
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
