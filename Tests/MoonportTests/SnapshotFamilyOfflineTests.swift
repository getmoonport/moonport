import AppKit
import Darwin
import SwiftUI
import Testing
@testable import Moonport

extension SerialTests {
    @Suite @MainActor
    struct SnapshotFamilyOfflineTests {
        private typealias Object = BatteryWorkerJSON.Object
        private static let selector = "^family-offline-test$"
        private static let digest = String(repeating: "0", count: 64)
        private static let png = Data([137, 80, 78, 71, 13, 10, 26, 10])

        private static func id() -> String { UUID().uuidString.lowercased() }

        private func envelope(root: URL, states: [String], theme: String) -> Object {
            ["version": 1, "run": Self.id(), "launch": Self.id(), "generation": Self.id(), "context": Self.digest,
             "selector": Self.selector, "request": SnapshotFamilyPlan.request, "slot": 1, "attempt": 1, "batch": 1,
             "theme": theme, "home": root.appendingPathComponent("worker-home").path,
             "out": root.appendingPathComponent("worker").path, "controls": [Object](),
             "items": states.enumerated().map { index, state in
                 ["ordinal": index + 1, "occurrence": Self.id(), "state": state] as Object
             }]
        }

        @Test func inventoryOrderAndExactSelection() throws {
            let root = URL(fileURLWithPath: "/private/tmp/family-inventory")
            var names = Set<String>()
            for theme in ["dark", "light"] {
                let entries = SnapshotFamilyInventory.entries(theme)
                let expected = [
                    SnapshotProcessCards.Card.allCases.map { $0.name(in: theme) },
                    SnapshotSocMemory.inventory(.cards).map { $0.name(in: theme) },
                    SnapshotSocR18.inventory().map { $0.name(in: theme) },
                    SnapshotStorage.inventory(for: .en).map { "\(SnapshotStorage.baseName(for: $0.name))-\(theme)" },
                    SnapshotStorage.inventory(for: .ru).map { "\(SnapshotStorage.baseName(for: $0.name))-\(theme)" },
                    SnapshotBattery.inventory().map { $0.name(in: theme) },
                    SnapshotPages.inventory().map { $0.name(in: theme) },
                    SnapshotHome.inventory().map { $0.name(in: theme) },
                    SnapshotSocMemory.inventory(.rows).map { $0.name(in: theme) },
                    SnapshotIPhone.inventory().map { $0.name(in: theme) },
                    SnapshotSettings.inventory(reversed: false).map { $0.name(in: theme) }
                ]
                #expect(expected.map(\.count) == [2, 83, 81, 103, 103, 29, 57, 17, 3, 19, 13])
                #expect(entries.count == 510)
                #expect(entries.map(\.name) == expected.flatMap { $0 })
                #expect(entries.first?.name == "content-processes-cpu-\(theme)")
                #expect(entries.last?.name == "content-settings-about-oldapp-\(theme)")
                #expect(Array(entries.suffix(26).map(\.name)) == Array(expected.suffix(2).flatMap { $0 }.suffix(26)))
                for state in entries.map(\.name) {
                    #expect(names.insert(state).inserted)
                    #expect(entries.filter { SnapshotFamilyScope.selects($0.name, only: state) }.map(\.name) == [state])
                    #expect(!SnapshotFamilyScope.selects("content-*", only: state))
                }
                let ordered = entries.reversed().map(\.name) + [entries[0].name]
                let plan = try SnapshotFamilyPlan(envelope(root: root, states: ordered, theme: theme), selector: Self.selector)
                #expect(try plan.resolve().map(\.name) == ordered)
                #expect(plan.items[509].occurrence != plan.items[510].occurrence)
            }
            #expect(names.count == 1_020)
        }

        @Test func malformedLastItemBeforeSetup() throws {
            let root = URL(fileURLWithPath: "/private/tmp/family-invalid")
            let valid = envelope(root: root, states: SnapshotFamilyPlan.order, theme: "dark")
            let items = try #require(valid["items"] as? [Object])
            for (key, value) in [("state", "content-*"), ("state", "content-storage-bars-light"),
                                 ("occurrence", items[0]["occurrence"]!), ("occurrence", valid["generation"]!),
                                 ("ordinal", 4)] as [(String, Any)] {
                var changed = items
                changed[2][key] = value
                var object = valid
                object["items"] = changed
                var setups = 0
                #expect(throws: BatteryWorkerError.self) {
                    let plan = try SnapshotFamilyPlan(object, selector: Self.selector)
                    let worker = SnapshotFamilyWorker(plan: plan, digest: Self.digest)
                    try worker.execute(read: { Data() }, send: { _ in setups += 1 }, check: {},
                                       validateProcess: { setups += 1 }, validateTemporary: { setups += 1 },
                                       draw: { _ in setups += 1 })
                }
                #expect(setups == 0)
            }
            let plan = try SnapshotFamilyPlan(valid, selector: Self.selector)
            let entries = SnapshotFamilyInventory.entries("dark")
            #expect(throws: BatteryWorkerError.self) { try plan.resolve(Array(entries.dropLast()) + [entries[0]]) }
        }

        @Test func orderedScopedDrawsAndFirstStop() throws {
            let priorPatterns = SnapshotEnv.onlyPatterns
            try SnapshotEnv.$onlyPatterns.withValue(["fixture-selected-*"]) {
                try withDirectories { root, _ in
                    let a = "content-processes-cpu-dark"
                    let b = "content-spinner-roles-dark"
                    let plan = try SnapshotFamilyPlan(envelope(root: root, states: [a, b, a], theme: "dark"), selector: Self.selector)
                    let worker = SnapshotFamilyWorker(plan: plan, digest: Self.digest)
                    var messages: [Object] = []
                    var outputs: [String] = []
                    try worker.execute(read: { try response(messages) }, send: { messages.append($0) }, check: {},
                                       validateProcess: {}, validateTemporary: {}, draw: { scope in
                        outputs.append(try scope.verifiedOutput().path)
                        try inert(scope)
                    }, retirement: { 3 })
                    #expect(Set(outputs).count == 3)
                    #expect(worker.prefix == plan.items.map(\.occurrence))
                    #expect(messages.compactMap { $0["event"] as? String } ==
                            ["body", "start", "ready", "start", "ready", "start", "ready", "terminal"])
                    #expect(SnapshotFamilyScope.current == nil)
                    #expect(SnapshotFamilyScope.selectsForDiscard("fixture-selected-normal"))
                    #expect(!SnapshotFamilyScope.selectsForDiscard(a))
                }
            }
            #expect(SnapshotEnv.onlyPatterns == priorPatterns)
            try withDirectories { root, _ in
                let a = "content-processes-cpu-dark"
                let plan = try SnapshotFamilyPlan(envelope(root: root, states: [a, SnapshotFamilyPlan.order[1], a], theme: "dark"),
                                                  selector: Self.selector)
                var messages: [Object] = []
                let worker = SnapshotFamilyWorker(plan: plan, digest: Self.digest)
                #expect(throws: BatteryWorkerError.self) {
                    try worker.execute(read: { try response(messages) }, send: { messages.append($0) }, check: {},
                                       validateProcess: {}, validateTemporary: {}, draw: { scope in
                        if scope.state == a { try inert(scope); return }
                        let run = try SnapshotRun(out: scope.verifiedOutput())
                        try scope.admit(run, state: scope.state)
                        let extra = run.out.appendingPathComponent("current/extra.png")
                        try run.writtenPNGs.write(Self.png, to: extra)
                        defer { #expect(FileManager.default.fileExists(atPath: extra.path)) }
                        try scope.finish(run, rows: [], renderSeconds: 0, stopReason: "inert setup failed")
                    }, retirement: { 3 })
                }
                #expect(worker.prefix == [plan.items[0].occurrence])
                #expect(messages.compactMap { $0["event"] as? String } == ["body", "start", "ready", "start", "terminal"])
                let terminal = try #require(messages.last?["data"] as? Object)
                #expect((terminal["first"] as? [String: String])?["reason"] == "inert setup failed")
                #expect((terminal["secondary"] as? [[String: String]])?.map { $0["phase"] } == ["discard"])
            }
        }

        @Test func exactStandaloneImportDiscard() throws {
            for extra in [false, true] {
                try withDirectories { root, temporary in
                    let state = SnapshotFamilyPlan.order[1]
                    let plan = try SnapshotFamilyPlan(envelope(root: root, states: [state], theme: "dark"), selector: Self.selector)
                    let stage = try BatteryWorkerDirectory(path: plan.out).create(plan.items[0].occurrence)
                    let scope = try SnapshotFamilyScope(item: plan.items[0], entry: #require(plan.resolve().first), stage: stage)
                    try SnapshotFamilyScope.$current.withValue(scope) {
                        let run = try SnapshotRun(out: scope.verifiedOutput())
                        try scope.admit(run, state: state)
                        do {
                            try scope.admit(run, state: state)
                            Issue.record("duplicate family admission succeeded")
                        } catch is BatteryWorkerError {}
                        let selected = run.out.appendingPathComponent("current/\(state).png")
                        let other = run.out.appendingPathComponent("current/content-iphone-logs-dark.png")
                        try run.writtenPNGs.write(Self.png, to: selected)
                        if extra { try run.writtenPNGs.write(Self.png, to: other) }
                        let archive = SnapshotIPhoneArchive(state: state, alex: IPhoneModel.fixtureAlexKey,
                                                           kept: IPhoneModel.fixtureAlexKeptArchive, parent: temporary)
                        defer { archive.closeOnExit() }
                        try archive.acquire(in: run, exclusiveOutput: run.out)
                        #expect(archive.outputProof?.url == run.out)
                        var problems = archive.closeProblems()
                        problems.collect { throw BatteryWorkerError("inert archive close failure") }
                        do {
                            try archive.handleCandidateClose(problems, in: run)
                            Issue.record("inert archive close did not report failure")
                        } catch is WindowCaptureError {}
                        #expect(FileManager.default.fileExists(atPath: selected.path) == extra)
                        #expect(FileManager.default.fileExists(atPath: other.path) == extra)
                    }
                }
            }
        }

        @Test func storagePhoneStorageFinishBoundaries() throws {
            try withDirectories { root, _ in
                let keys = [AppSettings.fastIntervalKey, AppSettings.claudeLogPathKey]
                let previous = SnapshotContentInputs.RawDefaults(keys)
                defer { previous.restore() }
                UserDefaults.standard.set(42, forKey: keys[0])
                UserDefaults.standard.removeObject(forKey: keys[1])
                let raw = BatteryWorkerBoundary.readRaw(Set(keys))
                #expect(raw.values[keys[0]] as? Int == 42 && raw.absent == [keys[1]])
                let plan = try SnapshotFamilyPlan(envelope(root: root, states: SnapshotFamilyPlan.order, theme: "dark"),
                                                  selector: Self.selector)
                let worker = try BatteryWorkerDirectory(path: plan.out)
                var outputs: Set<BatteryWorkerIdentity> = []
                for (item, entry) in zip(plan.items, try plan.resolve()) {
                    let stage = try worker.create(item.occurrence)
                    let scope = try SnapshotFamilyScope(item: item, entry: entry, stage: stage)
                    try scope.perform { try inert(scope) }
                    try scope.verifyRetired()
                    #expect(outputs.insert(stage.identity).inserted)
                    let row = URL(fileURLWithPath: stage.path).appendingPathComponent("rendered.tsv")
                    #expect(try String(contentsOf: row, encoding: .utf8).hasPrefix(item.state + "\tok\n"))
                    try BatteryWorkerBoundary.verifyRaw(raw, BatteryWorkerBoundary.readRaw(Set(keys)))
                }
                #expect(outputs.count == 3)
            }
        }

        private func withDirectories(_ body: (URL, URL) throws -> Void) throws {
            let testFence = try SnapshotTestFence()
            defer { testFence.close() }
            let temp = testFence.path
            let root = URL(fileURLWithPath: temp, isDirectory: true).appendingPathComponent("family-" + Self.id())
            let directories = ["", "worker", "worker-home", "worker-temp"]
            for name in directories {
                let path = name.isEmpty ? root.path : root.appendingPathComponent(name).path
                try #require(mkdir(path, 0o700) == 0)
            }
            defer { try? FileManager.default.removeItem(at: root) }
            try body(root, root.appendingPathComponent("worker-temp"))
        }

        private func response(_ messages: [Object]) throws -> Data {
            let frame = try #require(messages.last)
            let item = try #require(frame["item"] as? Object)
            return try BatteryWorkerJSON.frame(["reply": frame["event"] as? String == "start" ? "begin" : "observed",
                                                "seq": frame["seq"]!, "planSHA": frame["planSHA"]!, "pid": frame["pid"]!,
                                                "generation": frame["generation"]!, "occurrence": item["occurrence"]!])
        }

        private func inert(_ scope: SnapshotFamilyScope) throws {
            let out = try scope.verifiedOutput()
            let inputs = try SnapshotContentInputs(output: out, readiness: "candidate")
            defer { inputs.finish() }
            let run = try SnapshotRun(out: out)
            run.contentInputs = inputs
            run.snap("content-off-selection", "dark", width: 100, control: { () }, prepare: { _ in
                Issue.record("unselected prepare")
            }) { _ in Text("unselected") }
            try scope.admit(run, state: scope.state)
            defer { inputs.leave() }
            var action: Result<Void, Error>?
            SnapshotLifetime.withAppearance("dark", readiness: "candidate") {
                action = Result {
                    try inputs.enter(scope.state)
                    try SnapshotReadiness.withState(scope.state, modeValue: "candidate") {
                        let body = SnapshotFamilyBody(scope: scope, content: Text("inert"))
                        _ = body.body
                        try scope.recordPlacement(state: scope.state, pixels: [2, 2])
                    }
                    scope.willWrite()
                    let url = out.appendingPathComponent("current/\(scope.state).png")
                    try scope.beforeWrite(run, to: url, png: Self.png)
                    try run.writtenPNGs.write(Self.png, to: url)
                }
            }
            try #require(action).get()
            inputs.leave()
            try scope.finish(run, rows: ["\(scope.state)\tok"], renderSeconds: 0, stopReason: nil)
        }
    }
}
