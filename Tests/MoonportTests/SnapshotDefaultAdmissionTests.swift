import Foundation
import SwiftUI
import Testing

extension SerialTests {
    @Suite
    struct SnapshotDefaultAdmissionTests {
        @Test @MainActor
        func rendererRejectsMissingAndLegacyTrialsBeforeBuildingContent() {
            SnapshotReadiness.$current.withValue(nil) {
                for mode in [nil, "legacy"] {
                    var builds = 0
                    #expect(throws: WindowCaptureError.self) {
                        try SnapshotReadiness.withState("fixture-early-admission", modeValue: mode) {
                            try renderSnapshotPNG(width: 100) {
                                let _ = { builds += 1 }()
                                EmptyView()
                            }
                        }
                    }
                    #expect(builds == 0)
                    #expect(SnapshotReadiness.current == nil)
                }
            }
        }

        @Test
        func admitsOnlyExactOrderedDrawAlias() throws {
            let alias = "MoonportTests.Check"
            let testID = "MoonportTests.SerialTests/liveCanaryIsolatedWorker()/SnapshotBatteryWorker.swift:100:5"
            let bundle = "/private/tmp/worker-test-bundle"
            let selector = "^" + NSRegularExpression.escapedPattern(for: testID) + "$"
            let environment = [
                "MACDASH_LIVE": "1", "MACDASH_SNAPSHOT_READINESS": "candidate",
                "MACDASH_BATTERY_WORKER": "draw-v1", "MACDASH_FAMILY_WORKER": "families-ordered-v1",
                "MACDASH_WORKER_FD": "7", "SNAPSHOT_DRAW_PROCESS": alias
            ]
            let argv = [alias, "--test-bundle-path", bundle, "--skip-build", "--filter", selector,
                        "--no-parallel", bundle, "--testing-library", "swift-testing"] + BatteryWorkerAdmission.pins

            let admitted = try BatteryWorkerAdmission(environment: environment, argv: argv, testID: testID)
            #expect(admitted.request == .draw)
            #expect(admitted.selector == selector)

            var wrongArgv = argv
            wrongArgv[0] = "swiftpm-testing-helper"
            #expect(throws: BatteryWorkerError.self) {
                try BatteryWorkerAdmission(environment: environment, argv: wrongArgv, testID: testID)
            }

            for request in ["select-v1", "throw-v1"] {
                var unrelated = environment
                unrelated["MACDASH_BATTERY_WORKER"] = request
                #expect(throws: BatteryWorkerError.self) {
                    try BatteryWorkerAdmission(environment: unrelated, argv: argv, testID: testID)
                }
            }

            var nonfamily = environment
            nonfamily.removeValue(forKey: "MACDASH_FAMILY_WORKER")
            #expect(throws: BatteryWorkerError.self) {
                try BatteryWorkerAdmission(environment: nonfamily, argv: argv, testID: testID)
            }

            for name in ["MoonportTests.", "MoonportTests/Check", "MoonportTests.Check\n"] {
                var malformed = environment
                malformed["SNAPSHOT_DRAW_PROCESS"] = name
                wrongArgv[0] = name
                #expect(throws: BatteryWorkerError.self) {
                    try BatteryWorkerAdmission(environment: malformed, argv: wrongArgv, testID: testID)
                }
            }
        }
    }
}
