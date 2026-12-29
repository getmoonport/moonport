import Darwin
import Foundation
import Testing

extension SerialTests {
    @Suite
    struct BatteryWorkerOfflineTests {
        private typealias Object = BatteryWorkerJSON.Object
        private static let testID = "MoonportTests.SerialTests/liveCanaryIsolatedWorker()"
        private static let bundle = "/private/tmp/worker-test-bundle"
        private static let selector = "^" + NSRegularExpression.escapedPattern(for: testID) + "$"
        private static let environment = ["MACDASH_LIVE": "1", "MACDASH_SNAPSHOT_READINESS": "candidate",
                                          "MACDASH_BATTERY_WORKER": "draw-v1", "MACDASH_WORKER_FD": "7"]
        private static var argv: [String] {
            ["swiftpm-testing-helper", "--test-bundle-path", bundle, "--skip-build", "--filter",
             "^" + NSRegularExpression.escapedPattern(for: testID + "/SnapshotBatteryWorker.swift:100:5") + "$",
             "--no-parallel", bundle, "--testing-library", "swift-testing"] + BatteryWorkerAdmission.pins
        }

        private static func admission(_ environment: [String: String] = environment, argv: [String] = argv) throws -> BatteryWorkerAdmission {
            try BatteryWorkerAdmission(environment: environment, argv: argv, testID: testID + "/SnapshotBatteryWorker.swift:100:5")
        }

        private static func identifier() -> String { UUID().uuidString.lowercased() }

        private static func plan() -> Object {
            let root = "/private/tmp/" + identifier()
            let items: [Object] = BatteryWorkerPlan.order.enumerated().map { index, state in
                ["ordinal": index + 1, "state": state, "occurrence": identifier()]
            }
            let controls: [Object] = BatteryWorkerPlan.controls.enumerated().map { index, reservation in
                ["launch": identifier(), "state": reservation.0, "side": reservation.1,
                 "home": root + "/home\(index)", "out": root + "/control\(index)"]
            }
            return ["version": 1, "run": identifier(), "context": String(repeating: "0", count: 64), "request": "draw-v1",
                    "selector": argv[5], "launch": identifier(), "slot": 1, "generation": identifier(), "attempt": 1,
                    "theme": "dark", "batch": 1, "home": root + "/home", "out": root + "/worker",
                    "items": items, "controls": controls]
        }

        @Test func admissionAndJSON() throws {
            let current = try #require(Test.current)
            let location = try #require(current.id.sourceLocation)
            #expect(location.fileName == "SnapshotBatteryWorkerOfflineTests.swift")
            #expect(location.line > 0 && location.column > 0)
            let expected = "MoonportTests.SerialTests/BatteryWorkerOfflineTests/admissionAndJSON()"
                + "/\(location.fileName):\(location.line):\(location.column)"
            #expect(BatteryWorkerAdmission.filterID(current.id) == expected)
            #expect(current.id.description == expected)
            #expect(!BatteryWorkerAdmission.enabled([:]))
            #expect(try Self.admission().request == .draw)
            for (key, value) in [("MACDASH_LIVE", "0"), ("MACDASH_SNAPSHOT_READINESS", "legacy"),
                                 ("MACDASH_SNAPSHOTS", ""), ("MACDASH_SNAPSHOTS_ONLY", ""),
                                 ("MACDASH_FIXTURE_IPHONE", ""), ("MACDASH_WORKER_OTHER", ""), ("MACDASH_WORKER_FD", "07")] {
                var changed = Self.environment
                changed[key] = value
                #expect(throws: BatteryWorkerError.self) { try Self.admission(changed) }
            }
            var argv = Self.argv
            argv[5] = ".*"
            #expect(throws: BatteryWorkerError.self) { try Self.admission(argv: argv) }
            #expect(throws: BatteryWorkerError.self) { try Self.admission(argv: Self.argv + ["--filter", Self.selector]) }
            #expect(throws: BatteryWorkerError.self) { try Self.admission(argv: Self.argv + ["--filter", Self.argv[5]]) }
            let stem = Self.testID + "/SnapshotBatteryWorker.swift:"
            let access = try Self.admission()
            #expect(access.selector == Self.argv[5])
            for invalid in [Self.testID, Self.testID + "/Other.swift:100:5", stem + "100", stem + "0:5",
                            stem + "100:0", stem + "-1:5", stem + "100:05", stem + "x:5", stem + "100:5:1"] {
                var changed = Self.argv
                changed[5] = "^" + NSRegularExpression.escapedPattern(for: invalid) + "$"
                #expect(throws: BatteryWorkerError.self) {
                    try BatteryWorkerAdmission(environment: Self.environment, argv: changed, testID: invalid)
                }
            }
            for wrong in [Self.selector, "^" + NSRegularExpression.escapedPattern(for: stem + "101:5") + "$",
                          "^" + NSRegularExpression.escapedPattern(for: stem + "100:6") + "$",
                          String(Self.argv[5].dropLast()), "^" + stem + "100:5$"] {
                var changed = Self.argv
                changed[5] = wrong
                #expect(throws: BatteryWorkerError.self) { try Self.admission(argv: changed) }
                var plan = Self.plan()
                plan["selector"] = wrong
                #expect(throws: BatteryWorkerError.self) { try BatteryWorkerPlan(plan, admission: access) }
            }
            for input in ["{\"x\":1,\"\\u0078\":1}\n", "{\"x\":01}\n", "{}\n{}\n", "{}", "{\"x\":1.0}\n"] {
                #expect(throws: BatteryWorkerError.self) { try BatteryWorkerJSON.object(Data(input.utf8)) }
            }
        }

        @Test @MainActor func orderedInventoryBeforeSetup() throws {
            let access = try Self.admission()
            let plan = Self.plan()
            let valid = try BatteryWorkerPlan(plan, admission: access)
            #expect(try valid.resolve().map { $0.name(in: "dark") } == BatteryWorkerPlan.order)
            for order in [[1, 0, 2], [0, 2, 1], [0, 1]] {
                let original = try #require(plan["items"] as? [Object])
                var bad = plan
                bad["items"] = order.enumerated().map { index, old in
                    var item = original[old]
                    item["ordinal"] = index + 1
                    return item
                }
                #expect(throws: BatteryWorkerError.self) { try BatteryWorkerPlan(bad, admission: access) }
            }
            var bad = plan
            var items = try #require(bad["items"] as? [Object])
            items[2]["state"] = "content-battery-worn-dark"
            bad["items"] = items
            #expect(throws: BatteryWorkerError.self) { try BatteryWorkerPlan(bad, admission: access) }
            items[2]["state"] = BatteryWorkerPlan.raw
            items[2]["occurrence"] = items[0]["occurrence"]
            bad["items"] = items
            #expect(throws: BatteryWorkerError.self) { try BatteryWorkerPlan(bad, admission: access) }
            bad = plan
            bad["theme"] = "light"
            #expect(throws: BatteryWorkerError.self) { try BatteryWorkerPlan(bad, admission: access) }
        }

        private func inDirectory(_ body: (BatteryWorkerDirectory) throws -> Void) throws {
            let base = ProcessInfo.processInfo.environment["WORKER_SCRATCH"] ?? NSTemporaryDirectory()
            guard let resolved = realpath(base, nil) else { throw BatteryWorkerError("cannot resolve offline temporary root") }
            defer { free(resolved) }
            let path = String(cString: resolved) + "/worker-" + Self.identifier()
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: url) }
            try body(BatteryWorkerDirectory(path: path))
        }

        @Test @MainActor func exclusiveFilesAndOwnedDiscard() throws {
            try inDirectory { root in
                let original = try root.create("original")
                let stage = BatteryWorkerFiles(stage: original)
                try stage.openCurrent()
                let name = BatteryWorkerPlan.raw + ".png"
                let bytes = Data([1, 2, 3])
                try stage.write(bytes, name: name, inCurrent: true)
                #expect(throws: BatteryWorkerError.self) { try stage.write(bytes, name: name, inCurrent: true) }
                try stage.write(Data("literal row".utf8), name: "rendered.tsv")
                try stage.write(Data("render_seconds: 0.0\n".utf8), name: "timing.txt")
                let proofs = try stage.seal(state: BatteryWorkerPlan.raw)
                #expect(proofs.count == 3)
                #expect(proofs[0].sha == batteryWorkerSHA(bytes))
                #expect(stage.discard().isEmpty)
                #expect(throws: BatteryWorkerError.self) { try root.create("original") }
                let second = BatteryWorkerFiles(stage: try root.create("second"))
                try second.openCurrent()
                try second.write(bytes, name: name, inCurrent: true)
                let source = URL(fileURLWithPath: second.stage.path + "/current/" + name)
                let sentinel = URL(fileURLWithPath: second.stage.path + "/sentinel")
                try FileManager.default.moveItem(at: source, to: sentinel)
                try Data([7]).write(to: source)
                #expect(!second.discard().isEmpty)
                #expect(try Data(contentsOf: source) == Data([7]))
                #expect(try Data(contentsOf: sentinel) == bytes)
                #expect(try Data(contentsOf: URL(fileURLWithPath: original.path + "/current/" + name)) == bytes)
                #expect(second.discard().isEmpty)
            }
        }

        @Test @MainActor func boundRunRejectsWrongAndMissingAdmission() throws {
            let entry = try #require(SnapshotBattery.inventory().first { $0.name(in: "dark") == BatteryWorkerPlan.raw })
            try inDirectory { root in
                let wrong = try SnapshotRun(out: URL(fileURLWithPath: root.path + "/wrong"))
                for faults in ["wrong-run", "missing", "second"] {
                    let files = BatteryWorkerFiles(stage: try root.create(faults))
                    try files.openCurrent()
                    let stage = BatteryWorkerStage(entry: entry, files: files, report: { _, _ in }, retireCheck: {})
                    try BatteryWorkerStage.$current.withValue(stage) {
                        let run = try SnapshotRun(out: URL(fileURLWithPath: files.stage.path))
                        switch faults {
                        case "wrong-run":
                            #expect(throws: BatteryWorkerError.self) { try stage.admit(wrong, state: stage.state) }
                            #expect(throws: BatteryWorkerError.self) { try stage.admit(run, state: BatteryWorkerPlan.normal) }
                        case "second":
                            try stage.admit(run, state: stage.state)
                            #expect(throws: BatteryWorkerError.self) { try stage.admit(run, state: stage.state) }
                        default:
                            #expect(throws: BatteryWorkerError.self) { try run.finish() }
                        }
                        #expect(try FileManager.default.contentsOfDirectory(atPath: files.current!.path).isEmpty)
                        stage.unwind()
                        #expect(!FileManager.default.fileExists(atPath: files.stage.path))
                    }
                }
            }
        }

        @Test func orderedHooksAndFirstCause() throws {
            for raw in [false, true] {
                let expected = BatteryWorkerPhases(raw: raw).order
                var phases = BatteryWorkerPhases(raw: raw)
                for hook in expected.prefix(while: { $0 != "dispatch" }) { try phases.advance(hook) }
                try phases.requireDraw()
                #expect(throws: BatteryWorkerError.self) { try phases.advance("didEnter") }
                for omitted in ["willPrepare", "didPlace", "willRestore", "didLeave"] {
                    var changed = BatteryWorkerPhases(raw: raw)
                    #expect(throws: BatteryWorkerError.self) {
                        for hook in expected where hook != omitted { try changed.advance(hook) }
                    }
                }
            }
            var phases = BatteryWorkerPhases(raw: true)
            for hook in phases.order.prefix(5) { try phases.advance(hook) }
            #expect(throws: BatteryWorkerError.self) { try phases.advance("didSeed") }
            for first in ["readiness captures differ", "write failed"] {
                var faults = BatteryWorkerFailures()
                faults.record(BatteryWorkerError(first), phase: "capture")
                faults.record(BatteryWorkerError("Raw disposal failed"), phase: "cleanup")
                faults.record(BatteryWorkerError(first), phase: "unwind")
                #expect(faults.causes.map(\.reason) == [first, "Raw disposal failed"])
            }
        }

        @Test func typedRestorationComparison() {
            let baseline: NSDictionary = ["nested": ["values": [NSNumber(value: true), NSNumber(value: 1), NSNumber(value: 1.0)]]]
            #expect(SnapshotSettingsEvidence.rawEqual(baseline, baseline))
            for replacement in [[1, 1, 1], [true, true, true], [1.0, 1.0, 1.0]] as [[Any]] {
                #expect(!SnapshotSettingsEvidence.rawEqual(baseline, ["nested": ["values": replacement]]))
            }
            #expect(!SnapshotSettingsEvidence.rawEqual(baseline, [:]))
        }

        @Test @MainActor func exactStageFinishAndRetainedRawSiblings() throws {
            let entry = try #require(SnapshotBattery.inventory().first { $0.name(in: "dark") == BatteryWorkerPlan.raw })
            try inDirectory { root in
                var results: [(BatteryWorkerFileProof, Data)] = []
                for name in ["first", "last"] {
                    let files = BatteryWorkerFiles(stage: try root.create(name))
                    try files.openCurrent()
                    let stage = BatteryWorkerStage(entry: entry, files: files, report: { _, _ in }, retireCheck: {})
                    let state = stage.state
                    let data = Data(name.utf8)
                    try BatteryWorkerStage.$current.withValue(stage) {
                        let run = try SnapshotRun(out: URL(fileURLWithPath: files.stage.path))
                        try stage.admit(run, state: state)
                        for hook in stage.phases.order.prefix(while: { $0 != "willWrite" }) { try stage.phase(hook) }
                        try stage.phase("willWrite")
                        try stage.write(data, to: URL(fileURLWithPath: files.stage.path + "/current/" + state + ".png"))
                        for hook in ["fixtureCleanup", "willRestore", "didLeave", "dispatch"] { try stage.phase(hook) }
                        try stage.finish(run, rows: ["\(state)\tok"], renderSeconds: 0, stopReason: nil)
                    }
                    let proof = try #require(files.seal(state: state).first)
                    let row = try String(contentsOfFile: files.stage.path + "/rendered.tsv", encoding: .utf8)
                    #expect(row == "\(state)\tok\n# only: \(state)\n# complete 1 states (filtered)\n")
                    results.append((proof, try Data(contentsOf: URL(fileURLWithPath: files.stage.path + "/" + proof.path))))
                }
                #expect(results.map(\.1) == [Data("first".utf8), Data("last".utf8)])
                #expect(results[0].0.identity != results[1].0.identity)
            }
        }

        @Test @MainActor func rawIdentityAndCleanupFaults() throws {
            let first = SnapshotBattery.DirectoryIdentity(type: 0o040000, device: 1, inode: 33)
            let last = SnapshotBattery.DirectoryIdentity(type: 0o040000, device: 1, inode: 34)
            var owners = BatteryWorkerOwners()
            try owners.addRaw(suite: "one", path: "/a", identity: first)
            try owners.addNormal(path: "/normal")
            #expect(throws: BatteryWorkerError.self) { try owners.addRaw(suite: "one", path: "/b", identity: last) }
            #expect(throws: BatteryWorkerError.self) { try owners.addRaw(suite: "two", path: "/a", identity: last) }
            #expect(throws: BatteryWorkerError.self) { try owners.addRaw(suite: "two", path: "/b", identity: first) }
            try owners.addRaw(suite: "two", path: "/b", identity: last)
            for survivor in 0..<4 {
                let counts = (0..<4).map { $0 == survivor ? 1 : 0 }
                let check = BatteryWorkerReleaseEvidence(models: counts[0], hosts: counts[1], windows: counts[2],
                                                         privateOwners: counts[3], bodies: 1, detachedBodies: 1)
                #expect(throws: BatteryWorkerError.self) { try check.verify() }
            }
            #expect(throws: BatteryWorkerError.self) {
                try BatteryWorkerReleaseEvidence(models: 0, hosts: 0, windows: 0, privateOwners: 0,
                                                 bodies: 2, detachedBodies: 1).verify()
            }
            for fault in 0..<4 {
                #expect(throws: BatteryWorkerError.self) {
                    try BatteryWorkerReleaseEvidence.verifyBoundary(sentinelPresent: fault != 0, sentinelAlive: fault == 1,
                        appearanceRestored: fault != 2, trialRestored: fault != 3, phase: "didLeave")
                }
            }
            for fault in 0..<6 {
                #expect(throws: BatteryWorkerError.self) {
                    try BatteryWorkerReleaseEvidence.verifyOutside(runReleased: fault != 0, inputsReleased: fault != 1,
                        fixtureClosed: fault != 2, callbacks: fault == 3 ? 0 : 1, callbackRestored: fault != 4,
                        scrollerRestored: fault != 5)
                }
            }
        }

        @Test func witnessedPrefixAndStopBeforeAnotherOccurrence() throws {
            let pid: Int32 = 100
            func sample(_ ordinal: Int, bytes: UInt64?) -> BatteryWorkerFootprint {
                BatteryWorkerFootprint(pid: pid, ordinal: ordinal, status: 0, bytes: bytes, error: nil)
            }
            func dispatch(_ state: String) -> BatteryWorkerDispatchEvidence {
                BatteryWorkerDispatchEvidence(entered: state, prepared: state, placed: state)
            }
            let items = BatteryWorkerPlan.order.enumerated().map { index, state in
                BatteryWorkerPlan.Item(ordinal: index + 1, occurrence: Self.identifier(), state: state)
            }
            var worker = BatteryWorkerOrder()
            #expect(throws: BatteryWorkerError.self) {
                try worker.ready(items[0], evidence: dispatch(BatteryWorkerPlan.normal), sample: sample(1, bytes: 50), pid: pid)
            }
            #expect(worker.prefix.isEmpty)
            #expect(throws: BatteryWorkerError.self) { try worker.observed(items[0]) }
            for index in 0..<3 {
                let item = items[index]
                #expect(try worker.ready(item, evidence: dispatch(item.state), sample: sample(index + 1, bytes: 50), pid: pid) == (index == 2))
                #expect(worker.prefix == items.prefix(index).map(\.occurrence))
                try worker.observed(item)
            }
            #expect(worker.retired)
            #expect(throws: BatteryWorkerError.self) {
                try worker.ready(items[2], evidence: dispatch(items[2].state), sample: sample(4, bytes: 50), pid: pid)
            }
            for bytes: UInt64? in [100, 101, nil] {
                var cut = BatteryWorkerOrder()
                if let bytes {
                    #expect(try cut.ready(items[0], evidence: dispatch(items[0].state), sample: sample(1, bytes: bytes),
                                          pid: pid, testLimit: 100))
                    try cut.observed(items[0])
                } else {
                    #expect(throws: BatteryWorkerError.self) {
                        try cut.ready(items[0], evidence: dispatch(items[0].state), sample: sample(1, bytes: nil), pid: pid)
                    }
                }
                #expect(throws: BatteryWorkerError.self) {
                    try cut.ready(items[1], evidence: dispatch(items[1].state), sample: sample(2, bytes: 1), pid: pid)
                }
            }
        }

        @Test func footprintFaultsAndRetirement() throws {
            let pid: Int32 = 70
            func sample(_ ordinal: Int, _ bytes: UInt64?, pid: Int32 = 70, status: Int32 = 0,
                        error: Int32? = nil) -> BatteryWorkerFootprint {
                BatteryWorkerFootprint(pid: pid, ordinal: ordinal, status: status, bytes: bytes, error: error)
            }
            #expect(try !sample(1, 99).retire(expectedPID: pid, expectedOrdinal: 1, testLimit: 100))
            #expect(try sample(1, 100).retire(expectedPID: pid, expectedOrdinal: 1, testLimit: 100))
            #expect(try sample(2, 101).retire(expectedPID: pid, expectedOrdinal: 2, testLimit: 100))
            #expect(try sample(3, 1).retire(expectedPID: pid, expectedOrdinal: 3))
            for fault in [sample(1, 0), sample(1, nil), sample(1, 1, pid: 71), sample(1, 1, status: -1, error: 3), sample(4, 1)] {
                #expect(throws: BatteryWorkerError.self) { try fault.retire(expectedPID: pid, expectedOrdinal: 1) }
            }
            #expect(throws: BatteryWorkerError.self) {
                try sample(3, nil, status: -1, error: 3).retire(expectedPID: pid, expectedOrdinal: 3)
            }
        }
    }
}
