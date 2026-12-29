import Foundation
@testable import Moonport

@MainActor
enum BatteryWorkerBoundary {
    @TaskLocal static var rawOperations: (@MainActor @Sendable () -> SnapshotBattery.RawOperations<AppSettings>)?

    static func withFixture<T>(_ worker: BatteryWorkerStage?,
                               _ operation: (SnapshotFixtureCleanup) throws -> T) rethrows -> T {
        let cleanup = SnapshotFixtureCleanup()
        defer { cleanup.restore() }
        do {
            return try operation(cleanup)
        } catch {
            worker?.failed(error)
            throw error
        }
    }

    static func forEach(_ items: [BatteryWorkerPlan.Item], _ entries: [SnapshotBattery.Entry],
                        _ operation: (BatteryWorkerPlan.Item, SnapshotBattery.Entry) throws -> Void) rethrows {
        for (item, entry) in zip(items, entries) {
            try operation(item, entry)
        }
    }

    static func withStage(_ stage: BatteryWorkerStage, failed: (BatteryWorkerFailures) -> Void,
                          _ operation: () throws -> Void) rethrows {
        do {
            try operation()
        } catch {
            stage.failed(error)
            stage.unwind()
            failed(stage.failures)
            throw error
        }
    }

    static func withInputs(_ inputs: SnapshotContentInputs, output: URL, stage: BatteryWorkerStage,
                           _ dispatch: (SnapshotRun) throws -> Void) throws {
        defer { inputs.finish() }
        try stage.bindInputs(inputs)
        let run = try SnapshotRun(out: output)
        run.contentInputs = inputs
        do {
            try dispatch(run)
            try stage.dispatchReturned()
        } catch {
            stage.failed(error)
        }
        if !stage.finishAttempted { try run.finish() }
        try stage.requireNoFailure()
    }

    static func readRaw(_ keys: Set<String>) -> (values: NSDictionary, absent: Set<String>) {
        let rawValues = Dictionary(uniqueKeysWithValues: keys.compactMap { key in
            CFPreferencesCopyValue(key as CFString, kCFPreferencesCurrentApplication,
                                   kCFPreferencesCurrentUser, kCFPreferencesAnyHost).map { (key, $0) }
        })
        return (rawValues as NSDictionary, keys.subtracting(rawValues.keys))
    }

    static func verifyRaw(_ expected: (values: NSDictionary, absent: Set<String>),
                          _ actual: (values: NSDictionary, absent: Set<String>)) throws {
        try batteryWorkerRequire(expected.absent == actual.absent
                                 && SnapshotSettingsEvidence.rawEqual(expected.values, actual.values),
                                 "raw application settings or key absence changed")
    }
}
