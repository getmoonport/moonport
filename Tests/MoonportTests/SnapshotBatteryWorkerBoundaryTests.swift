import Darwin
import Foundation
import Testing
@testable import Moonport

extension SerialTests.BatteryWorkerOfflineTests {
    private enum OperationFault {
        case readiness, write

        var phase: String { self == .readiness ? "detached" : "willWrite" }
        var removal: String { self == .readiness ? "directory" : "suite" }
        var removalError: String { "injected failure after Raw \(removal) removal" }

        func reason(at destination: URL) -> String {
            switch self {
            case .readiness:
                return "snapshot readiness stabilizing layout at 0 ns: observation failed: injected first observation (last difference: no observations yet)"
            case .write:
                return "exclusive write \(destination.path): errno \(EEXIST) (\(String(cString: strerror(EEXIST))))"
            }
        }
    }

    @MainActor
    private final class RawCleanupRecord {
        var actions: [String] = []
        var firstAtDirectoryRemoval: BatteryWorkerCause?
        var firstAtSuiteRemoval: BatteryWorkerCause?
        var closeError: Error?
        var directory: URL?
        var suite: String?

        func operations(fault: OperationFault, stage: BatteryWorkerStage,
                        temporary: URL) -> SnapshotBattery.RawOperations<AppSettings> {
            let live = SnapshotBattery.RawOperations<AppSettings>.live
            return .init(temporaryDirectory: { temporary }, domain: live.domain, openSuite: { name in
                guard let suite = live.openSuite(name) else { return nil }
                return .init(configure: suite.configure, remove: {
                    self.actions.append("suite")
                    self.firstAtSuiteRemoval = stage.failures.first
                    try suite.remove()
                    if fault == .write { throw BatteryWorkerError(fault.removalError) }
                })
            }, identity: live.identity, createDirectory: live.createDirectory, removeDirectory: { directory in
                self.actions.append("directory")
                self.firstAtDirectoryRemoval = stage.failures.first
                try live.removeDirectory(directory)
                if fault == .readiness { throw BatteryWorkerError(fault.removalError) }
            })
        }
    }

    @MainActor
    private final class InputObserver: SnapshotContentInputs.Observer {
        let stage: BatteryWorkerStage
        var enters: [String] = []
        var leaves: [String] = []
        var firstAtLeave: BatteryWorkerCause?
        var finishAttemptedAtLeave = false

        init(_ stage: BatteryWorkerStage) { self.stage = stage }

        func didEnter(_ state: String) {
            enters.append(state)
            advance("didEnter")
        }

        func didSeed(_ model: AppModel) {
            Issue.record("unexpected model seed in leave ordering test")
        }

        func didLeave(_ state: String) {
            leaves.append(state)
            firstAtLeave = stage.failures.first
            finishAttemptedAtLeave = stage.finishAttempted
            advance("didLeave")
        }

        private func advance(_ hook: String) {
            do { try stage.phase(hook) } catch { stage.failed(error) }
        }
    }

    private static func boundaryID() -> String { UUID().uuidString.lowercased() }

    @MainActor
    private func withBoundaryRoot(_ body: (BatteryWorkerDirectory) throws -> Void) throws {
        let testFence = try SnapshotTestFence()
        defer { testFence.close() }
        let temporary = testFence.path
        guard let resolved = realpath(temporary, nil) else { throw BatteryWorkerError("cannot resolve boundary temporary root") }
        defer { free(resolved) }
        let parent = try BatteryWorkerDirectory(path: String(cString: resolved))
        let root = try parent.create("worker-boundary-" + Self.boundaryID())
        defer { try? FileManager.default.removeItem(atPath: root.path) }
        try body(root)
    }

    private func boundaryPlan(in root: BatteryWorkerDirectory) throws -> BatteryWorkerPlan {
        let testID = "MoonportTests.SerialTests/liveCanaryIsolatedWorker()/SnapshotBatteryWorker.swift:100:5"
        let selector = "^" + NSRegularExpression.escapedPattern(for: testID) + "$"
        let bundle = root.path + "/fixture-bundle"
        let argv = ["swiftpm-testing-helper", "--test-bundle-path", bundle, "--skip-build", "--filter", selector,
                    "--no-parallel", bundle, "--testing-library", "swift-testing"] + BatteryWorkerAdmission.pins
        let environment = ["MACDASH_LIVE": "1", "MACDASH_SNAPSHOT_READINESS": "candidate",
                           "MACDASH_BATTERY_WORKER": "select-v1", "MACDASH_WORKER_FD": "7"]
        let admission = try BatteryWorkerAdmission(environment: environment, argv: argv, testID: testID)
        let items: [BatteryWorkerJSON.Object] = BatteryWorkerPlan.order.enumerated().map { index, state in
            ["ordinal": index + 1, "occurrence": Self.boundaryID(), "state": state]
        }
        return try BatteryWorkerPlan([
            "version": 1, "run": Self.boundaryID(), "context": String(repeating: "0", count: 64),
            "request": "select-v1", "selector": selector, "launch": Self.boundaryID(),
            "slot": 1, "generation": Self.boundaryID(), "attempt": 1, "theme": "dark", "batch": 1,
            "home": root.path + "/home", "out": root.path + "/worker", "items": items,
            "controls": [BatteryWorkerJSON.Object]()
        ], admission: admission)
    }

    @MainActor
    private func advancePrerequisites(_ stage: BatteryWorkerStage, before boundary: String) throws {
        let prerequisites = stage.phases.order.prefix(while: { $0 != boundary })
        for hook in prerequisites.dropFirst(stage.phases.seen.count) { try stage.phase(hook) }
    }

    @Test @MainActor func readinessThenRawFailure() throws {
        try checkOperationThenRawFailure(.readiness)

        var restored: [String] = []
        let failure = BatteryWorkerError("ordinary fixture operation failed")
        let thrown = #expect(throws: BatteryWorkerError.self) {
            try BatteryWorkerBoundary.withFixture(nil) { cleanup in
                cleanup.register { restored.append("first") }
                cleanup.register { restored.append("second") }
                throw failure
            }
        }
        #expect(thrown?.description == failure.description)
        #expect(restored == ["second", "first"])
    }

    @Test @MainActor func writeThenRawFailure() throws {
        try checkOperationThenRawFailure(.write)
    }

    @MainActor
    private func checkOperationThenRawFailure(_ fault: OperationFault) throws {
        try withBoundaryRoot { root in
            let plan = try boundaryPlan(in: root)
            let entries = try plan.resolve()
            #expect(entries.map { $0.name(in: "dark") } == BatteryWorkerPlan.order)
            let rawTemporary = try root.create("raw")
            let sibling = try root.create("sibling")
            let sentinel = URL(fileURLWithPath: sibling.path + "/sentinel")
            let bytes = Data([0x52, 0x41, 0x57])
            try bytes.write(to: sentinel, options: .withoutOverwriting)

            let record = RawCleanupRecord()
            var setups: [Int] = []
            var stageFailures: [BatteryWorkerFailures] = []
            var reportedHooks: [String] = []
            var disposalDiagnostics: [String] = []
            var operationReason: String?
            var finishAttempts = 0
            var observations = 0
            var positions = 0
            var captureAttempts = 0
            var reachedAfterInputs = false
            let stagePath = root.path + "/" + plan.items[0].occurrence
            let destination = URL(fileURLWithPath: stagePath + "/current/" + BatteryWorkerPlan.raw + ".png")
            let reason = fault.reason(at: destination)
            let thrown = #expect(throws: BatteryWorkerError.self) {
                try BatteryWorkerBoundary.forEach(plan.items, entries) { item, entry in
                    setups.append(item.ordinal)
                    let files = BatteryWorkerFiles(stage: try root.create(item.occurrence))
                    let output = URL(fileURLWithPath: files.stage.path, isDirectory: true)
                    let stage = BatteryWorkerStage(entry: entry, files: files,
                                                  report: { hook, _ in reportedHooks.append(hook) }, retireCheck: {})
                    try BatteryWorkerBoundary.withStage(stage, failed: {
                        #expect(stage.finishAttempted)
                        stageFailures.append($0)
                    }) {
                        try files.openCurrent()
                        try BatteryWorkerStage.$current.withValue(stage) {
                            let inputs = try SnapshotContentInputs(output: output, readiness: "candidate")
                            try BatteryWorkerBoundary.withInputs(inputs, output: output, stage: stage) { run in
                                try stage.admit(run, state: item.state)
                                var successCleanup: [String] = []
                                let success = BatteryWorkerBoundary.withFixture(stage) { cleanup in
                                    cleanup.register { successCleanup.append("first") }
                                    cleanup.register { successCleanup.append("second") }
                                    return item.ordinal
                                }
                                #expect(success == 1)
                                #expect(successCleanup == ["second", "first"])
                                #expect(stage.failures.causes.isEmpty)

                                do {
                                    try BatteryWorkerBoundary.withFixture(stage) { cleanup in
                                        cleanup.register { record.actions.append("first") }
                                        cleanup.register { record.actions.append("second") }
                                        try BatteryWorkerBoundary.$rawOperations.withValue({
                                            record.operations(fault: fault, stage: stage,
                                                              temporary: URL(fileURLWithPath: rawTemporary.path, isDirectory: true))
                                        }) {
                                            let owner = SnapshotBattery.RawOwner(
                                                suffix: "\(getpid()).\(UUID().uuidString)",
                                                operations: stage.observingRawOperations())
                                            record.directory = owner.directory
                                            record.suite = owner.suite
                                            cleanup.register {
                                                record.actions.append("close")
                                                do { try owner.close() } catch { record.closeError = error }
                                            }
                                            try owner.acquire()
                                        }
                                        switch fault {
                                        case .readiness:
                                            try advancePrerequisites(stage, before: "willWrite")
                                            let instant = ContinuousClock.now
                                            _ = try SnapshotReadiness.withState(item.state, modeValue: "candidate") {
                                                #expect(SnapshotReadiness.current?.state == item.state)
                                                #expect(SnapshotReadiness.current?.mode == .candidate)
                                                return try SnapshotReadiness.verify(start: instant, now: { instant }, next: { _ in
                                                    observations += 1
                                                    throw BatteryWorkerError("injected first observation")
                                                }, refit: { _ in }, position: {
                                                    positions += 1
                                                }, readSample: { _, _ in
                                                    captureAttempts += 1
                                                    throw BatteryWorkerError("unexpected capture")
                                                })
                                            }
                                        case .write:
                                            try advancePrerequisites(stage, before: "write")
                                            try files.write(Data([2]), name: "owned-partial", inCurrent: true)
                                            try bytes.write(to: destination, options: .withoutOverwriting)
                                            try stage.write(Data([1]), to: destination)
                                        }
                                    }
                                } catch {
                                    operationReason = String(describing: error)
                                    #expect(SnapshotReadiness.current == nil)
                                    try SnapshotBattery.checkDisposal(record.closeError, state: item.state, finishIfStopped: {
                                        finishAttempts += 1
                                        try run.finish()
                                    }, report: { disposalDiagnostics.append($0) })
                                    throw error
                                }
                            }
                            reachedAfterInputs = true
                        }
                    }
                }
            }

            #expect(thrown?.description == reason)
            #expect(operationReason == reason)
            #expect(setups == [1])
            #expect(!reachedAfterInputs)
            #expect(reportedHooks.last == fault.phase)
            #expect(positions == 0)
            #expect(captureAttempts == 0)
            #expect(observations == (fault == .readiness ? 1 : 0))
            #expect(SnapshotReadiness.current == nil)
            #expect(record.actions == ["close", "directory", "suite", "second", "first"])
            for cause in [record.firstAtDirectoryRemoval, record.firstAtSuiteRemoval] {
                #expect(cause?.reason == reason)
                #expect(cause?.phase == fault.phase)
            }
            let closeError = try #require(record.closeError as? WindowCaptureError)
            #expect(closeError.description.contains(fault.removalError))
            #expect(disposalDiagnostics == ["BATTERY-CLEANUP \(BatteryWorkerPlan.raw) secondary: \(closeError)"])
            #expect(finishAttempts == 1)
            #expect(stageFailures.count == 1)
            let failures = try #require(stageFailures.first?.causes)
            #expect(failures.prefix(2).map(\.reason) == [reason, fault.removalError])
            #expect(failures.prefix(2).map(\.phase) == [fault.phase, fault.phase])
            let directory = try #require(record.directory)
            let suite = try #require(record.suite)
            try SnapshotContentInputs.requireAbsent(directory, context: "disposable Raw directory")
            #expect(UserDefaults.standard.persistentDomain(forName: suite)?.isEmpty != false)
            #expect(try Data(contentsOf: sentinel) == bytes)
            for metadata in ["rendered.tsv", "timing.txt"] {
                try SnapshotContentInputs.requireAbsent(URL(fileURLWithPath: stagePath + "/" + metadata),
                                                        context: "stopped metadata")
            }

            switch fault {
            case .readiness:
                #expect(failures.count == 2)
                try SnapshotContentInputs.requireAbsent(URL(fileURLWithPath: stagePath),
                                                        context: "discarded readiness stage")
            case .write:
                #expect(failures.count == 4)
                #expect(failures.dropFirst(2).map(\.reason) == [stagePath + "/current", stagePath].map {
                    "discard directory \($0): errno \(ENOTEMPTY) (\(String(cString: strerror(ENOTEMPTY))))"
                })
                try SnapshotContentInputs.requireAbsent(URL(fileURLWithPath: stagePath + "/current/owned-partial"),
                                                        context: "discarded owned partial")
                #expect(try Data(contentsOf: destination) == bytes)
            }
        }
    }

    @Test @MainActor func leaveBeforeFinish() throws {
        try withBoundaryRoot { root in
            let plan = try boundaryPlan(in: root)
            let entries = try plan.resolve()
            var setups: [Int] = []
            var reachedAfterInputs = false
            let thrown = #expect(throws: BatteryWorkerError.self) {
                try BatteryWorkerBoundary.forEach(plan.items, entries) { item, entry in
                    setups.append(item.ordinal)
                    let files = BatteryWorkerFiles(stage: try root.create(item.occurrence))
                    try files.openCurrent()
                    let stage = BatteryWorkerStage(entry: entry, files: files, report: { _, _ in }, retireCheck: {})
                    let observer = InputObserver(stage)
                    let output = URL(fileURLWithPath: files.stage.path, isDirectory: true)
                    let inputs = try SnapshotContentInputs(output: output, readiness: "candidate")
                    try BatteryWorkerStage.$current.withValue(stage) {
                        try SnapshotContentInputs.$observer.withValue(observer) {
                            defer {
                                #expect(observer.enters == [item.state])
                                #expect(observer.leaves == [item.state])
                                #expect(observer.firstAtLeave?.reason == "incomplete dispatch hooks")
                                #expect(observer.firstAtLeave?.phase == "willRestore")
                                #expect(observer.finishAttemptedAtLeave)
                                #expect(stage.failures.causes.map(\.reason) == ["incomplete dispatch hooks"])
                                #expect(stage.phases.seen.last == "willRestore")
                            }
                            try BatteryWorkerBoundary.withInputs(inputs, output: output, stage: stage) { run in
                                try stage.admit(run, state: item.state)
                                try stage.phase("setup")
                                try inputs.enter(item.state)
                                try advancePrerequisites(stage, before: "didLeave")
                                #expect(observer.leaves.isEmpty)
                                #expect(stage.failures.causes.isEmpty)
                            }
                            reachedAfterInputs = true
                        }
                    }
                }
            }
            #expect(thrown?.description == "incomplete dispatch hooks")
            #expect(setups == [1])
            #expect(!reachedAfterInputs)

            let files = BatteryWorkerFiles(stage: try root.create("explicit-leave"))
            let entry = try #require(entries.first)
            let stage = BatteryWorkerStage(entry: entry, files: files, report: { _, _ in }, retireCheck: {})
            let observer = InputObserver(stage)
            let inputs = try SnapshotContentInputs(output: URL(fileURLWithPath: files.stage.path), readiness: "candidate")
            try SnapshotContentInputs.$observer.withValue(observer) {
                defer { inputs.finish() }
                try stage.phase("setup")
                try inputs.enter(stage.state)
                try advancePrerequisites(stage, before: "didLeave")
                inputs.leave()
                try stage.phases.requireDraw()
                try stage.requireNoFailure()
                #expect(observer.enters == [stage.state])
                #expect(observer.leaves == [stage.state])
                #expect(!observer.finishAttemptedAtLeave)
                inputs.finish()
                #expect(observer.leaves == [stage.state])
            }
        }
    }

    @Test @MainActor func maskedRawMutation() throws {
        let key = AppSettings.batteryShowsRawMacKey
        let keys: Set<String> = [key]
        let defaults = UserDefaults.standard
        let originalArguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        let originalRaw = SnapshotContentInputs.RawDefaults([key])
        defer { originalRaw.restore() }
        defer { defaults.setVolatileDomain(originalArguments, forName: UserDefaults.argumentDomain) }

        let expectedRaw = BatteryWorkerBoundary.readRaw(keys)
        var arguments = originalArguments
        arguments[key] = "argument override"
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)

        func writeRaw(_ value: String?) {
            CFPreferencesSetValue(key as CFString, value.map { $0 as CFString }, kCFPreferencesCurrentApplication,
                                  kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        }
        func expectMasked() {
            #expect(defaults.string(forKey: key) == "argument override")
            #expect(SnapshotSettingsEvidence.rawEqual(arguments as NSDictionary,
                defaults.volatileDomain(forName: UserDefaults.argumentDomain) as NSDictionary))
        }

        writeRaw(nil)
        let absent = BatteryWorkerBoundary.readRaw(keys)
        #expect(absent.absent == keys)
        #expect(absent.values.count == 0)
        expectMasked()
        try BatteryWorkerBoundary.verifyRaw(absent, BatteryWorkerBoundary.readRaw(keys))

        writeRaw("stored value")
        let present = BatteryWorkerBoundary.readRaw(keys)
        #expect(present.absent.isEmpty)
        #expect(present.values[key] as? String == "stored value")
        expectMasked()
        let added = #expect(throws: BatteryWorkerError.self) { try BatteryWorkerBoundary.verifyRaw(absent, present) }
        #expect(added?.description == "raw application settings or key absence changed")

        writeRaw("changed value")
        let changed = BatteryWorkerBoundary.readRaw(keys)
        #expect(changed.absent.isEmpty)
        #expect(changed.values[key] as? String == "changed value")
        expectMasked()
        let mutated = #expect(throws: BatteryWorkerError.self) { try BatteryWorkerBoundary.verifyRaw(present, changed) }
        #expect(mutated?.description == "raw application settings or key absence changed")

        writeRaw(nil)
        expectMasked()
        try BatteryWorkerBoundary.verifyRaw(absent, BatteryWorkerBoundary.readRaw(keys))
        originalRaw.restore()
        try BatteryWorkerBoundary.verifyRaw(expectedRaw, BatteryWorkerBoundary.readRaw(keys))
    }
}
