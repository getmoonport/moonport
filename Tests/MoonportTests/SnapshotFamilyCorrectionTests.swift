import AppKit
import Darwin
import SwiftUI
import Synchronization
import Testing
@testable import Moonport

extension SerialTests {
    @Suite @MainActor
    struct SnapshotFamilyCorrectionTests {
        private typealias Object = BatteryWorkerJSON.Object
        private static let selector = "^family-correction-test$"
        private static let digest = String(repeating: "a", count: 64)
        private static let png = Data([137, 80, 78, 71, 13, 10, 26, 10])
        private static let process = "content-processes-cpu-dark"
        private static let phone = SnapshotFamilyPlan.order[1]

        private static func id() -> String { UUID().uuidString.lowercased() }

        private func plan(_ root: BatteryWorkerDirectory, _ states: [String]) throws -> SnapshotFamilyPlan {
            try SnapshotFamilyPlan([
                "version": 1, "run": Self.id(), "launch": Self.id(), "generation": Self.id(), "context": Self.digest,
                "selector": Self.selector, "request": SnapshotFamilyPlan.request, "slot": 1, "attempt": 1, "batch": 1,
                "theme": "dark", "home": root.path + "/worker-home", "out": root.path + "/worker", "controls": [Object](),
                "items": states.enumerated().map { index, state in
                    ["ordinal": index + 1, "occurrence": Self.id(), "state": state] as Object
                }
            ], selector: Self.selector)
        }

        private func withRoot(_ operation: (BatteryWorkerDirectory) throws -> Void) throws {
            let testFence = try SnapshotTestFence()
            defer { testFence.close() }
            let temporary = testFence.path
            try #require(temporary.hasPrefix("/private/tmp/") && temporary.hasSuffix("/tmp"))
            let root = try BatteryWorkerDirectory(path: temporary).create("family-correction-" + Self.id())
            defer { try? FileManager.default.removeItem(atPath: root.path) }
            try operation(root)
        }

        private func contents(_ directory: BatteryWorkerDirectory) throws -> [String] {
            try directory.verify()
            return try FileManager.default.contentsOfDirectory(atPath: directory.path)
        }

        private func makeScope(_ entry: SnapshotFamilyInventory.Entry, theme: String, under root: BatteryWorkerDirectory) throws
            -> SnapshotFamilyScope {
            let item = SnapshotFamilyPlan.Item(ordinal: 1, occurrence: Self.id(), theme: theme, state: entry.name)
            return try SnapshotFamilyScope(item: item, entry: entry, stage: root.create(item.occurrence))
        }

        private func reply(_ last: Object?) throws -> Data {
            let frame = try #require(last)
            let item = try #require(frame["item"] as? Object)
            let event = try #require(frame["event"] as? String)
            return try BatteryWorkerJSON.frame(["reply": event == "start" ? "begin" : "observed", "seq": frame["seq"]!,
                                                "planSHA": frame["planSHA"]!, "pid": frame["pid"]!,
                                                "generation": frame["generation"]!, "occurrence": item["occurrence"]!])
        }

        private func reservation(_ plan: SnapshotFamilyPlan, run: String, root: BatteryWorkerDirectory,
                                 home: BatteryWorkerDirectory, temp: BatteryWorkerDirectory, out: BatteryWorkerDirectory) throws
            -> BatteryEnginePaths.Reservation {
            try BatteryEnginePaths.Reservation([
                "version": 1, "run": run, "launch": plan.launch, "planSHA": Self.digest,
                "role": "worker", "state": NSNull(), "side": NSNull(), "home": home.bindings.last!,
                "temp": temp.bindings.last!, "out": out.bindings.last!
            ], root: root.path)
        }

        @Test func reservationRunAndHeldArchiveParent() throws {
            try withRoot { root in
                let plan = try plan(root, [Self.phone])
                let out = try root.create("worker")
                let home = try root.create("worker-home")
                let temp = try root.create("worker-temp")
                let matching = try reservation(plan, run: plan.run, root: root, home: home, temp: temp, out: out)
                let mismatching = try reservation(plan, run: Self.id(), root: root, home: home, temp: temp, out: out)
                try SnapshotFamilyEvidence.requireRun(plan.run, reservation: matching)
                let held = try matching.temp.open(in: root)
                let worker = SnapshotFamilyWorker(plan: plan, digest: Self.digest)
                var events: [String] = []
                do {
                    try worker.execute(read: { throw BatteryWorkerError("unexpected reply") },
                                       send: { events.append($0["event"] as! String) }, check: {},
                                       validateProcess: {},
                                       validateTemporary: { try SnapshotFamilyEvidence.requireRun(plan.run, reservation: mismatching) },
                                       draw: { _ in Issue.record("mismatched run reached draw") })
                    Issue.record("worker accepted a reservation for a different run")
                } catch is BatteryWorkerError {}
                #expect(events == ["body", "terminal"])
                #expect(try contents(out).isEmpty)
                let native = FileManager.default.temporaryDirectory
                #expect(native.path.hasPrefix("/") && native.path != held.path)
                let entry = try #require(plan.resolve().first)
                let scope = try makeScope(entry, theme: "dark", under: out)
                try SnapshotFamilyScope.$current.withValue(scope) {
                    let url = try scope.verifiedOutput()
                    let run = try SnapshotRun(out: url)
                    @MainActor func makeArchive() throws -> SnapshotIPhoneArchive {
                        try scope.evidence.makeArchive(state: scope.state, alex: IPhoneModel.fixtureAlexKey,
                                                       kept: IPhoneModel.fixtureAlexKeptArchive, scope: scope)
                    }
                    do {
                        _ = try makeArchive()
                        Issue.record("archive factory accepted a missing temporary binding")
                    } catch is BatteryWorkerError {}
                    try scope.evidence.withArchiveWitness(temporary: held, witness: { _ in
                        Issue.record("the acquisition test did not ask for external witness")
                    }) {
                        let archive = try makeArchive()
                        try archive.acquire(in: run, exclusiveOutput: url)
                        let parent = try #require(archive.archiveProof?.parent)
                        #expect(archive.root.deletingLastPathComponent().path == held.path)
                        #expect(Int64(parent.device) == held.identity.device && parent.inode == held.identity.inode)
                        #expect(archive.closeProblems().errors.isEmpty)
                        #expect(try contents(held).isEmpty)

                        let pending = try makeArchive()
                        let reserved = URL(fileURLWithPath: held.path, isDirectory: true)
                        try FileManager.default.moveItem(at: reserved, to: reserved.deletingLastPathComponent()
                            .appendingPathComponent("original-worker-temp"))
                        let substitute = try root.create("worker-temp")
                        do {
                            try pending.acquire(in: run, exclusiveOutput: url)
                            Issue.record("archive acquired under the substitute parent")
                        } catch is BatteryWorkerError {}
                        pending.closeOnExit()
                        #expect(try contents(substitute).isEmpty)
                    }
                }
            }
        }

        private func refit() throws -> SnapshotReadiness.Verified {
            let start = ContinuousClock.now
            var now = start
            var turn = 0
            var positioned = false
            var refits: [CGFloat] = []
            let verified = try SnapshotReadiness.verify(start: start, now: { now }, next: { _ in
                turn += 1
                now = now.advanced(by: .milliseconds(10))
                let width: CGFloat = turn < 3 ? 40 : 60
                let origin: CGFloat = positioned ? 50 : 0
                let bounds = CGRect(x: 0, y: 0, width: width, height: 20)
                let geometry = SnapshotReadiness.Geometry(fitting: bounds.size,
                    windowFrame: bounds.offsetBy(dx: origin, dy: origin), hostBounds: bounds, scale: 2, views: [], layers: [])
                return .init(turn: turn, geometry: geometry, dirty: false)
            }, refit: { refits.append($0.width) }, position: { positioned = true }, readSample: { width, height in
                #expect(width == 120 && height == 40)
                return Self.png
            })
            #expect(refits == [40, 60])
            return verified
        }

        @Test func verifiedRefitAndFinalSampleOwnership() throws {
            try withRoot { root in
                let entry = try #require(SnapshotFamilyInventory.entries("dark").first)
                let verified = try refit()
                let scope = try makeScope(entry, theme: "dark", under: root)
                try scope.perform {
                    try inert(scope, verified: verified)
                }
                let geometry = try #require(try scope.finalize()["geometry"] as? Object)
                #expect(geometry["pixels"] as? [Int] == [120, 40])
                #expect(geometry["scale"] as? Int == 2)
                #expect(verified.second == Self.png)

                for issue in ["missing", "repeated", "substituted"] {
                    let invalid = try makeScope(entry, theme: "dark", under: root)
                    try SnapshotFamilyScope.$current.withValue(invalid) {
                        try SnapshotReadiness.withState(invalid.state, modeValue: "candidate") {
                            if issue != "missing" { invalid.evidence.receive(verified) }
                            if issue == "repeated" { invalid.evidence.receive(verified) }
                        }
                        let bytes = issue == "substituted" ? Data(repeating: 0, count: Self.png.count) : Self.png
                        do {
                            _ = try invalid.evidence.finalPixels(for: bytes)
                            Issue.record("invalid readiness evidence reached publication")
                        } catch is BatteryWorkerError {}
                        #expect(invalid.failures.causes.map(\.phase) == (issue == "repeated" ? ["readiness"] : []))
                    }
                }
            }
        }

        @Test func exclusiveWriterCollisionAndSafeDiscard() throws {
            try withRoot { root in
                let entry = try #require(SnapshotFamilyInventory.entries("dark").first)
                for caseName in ["collision", "owned", "replaced"] {
                    let scope = try makeScope(entry, theme: "dark", under: root)
                    try SnapshotFamilyScope.$current.withValue(scope) {
                        let out = try scope.verifiedOutput()
                        let leaf = try BatteryWorkerDirectory(path: out.path + "/current")
                        let run = try SnapshotRun(out: out)
                        let inputs = try SnapshotContentInputs(output: out, readiness: "candidate")
                        defer { inputs.finish() }
                        run.contentInputs = inputs
                        let file = out.appendingPathComponent("current/\(scope.state).png")
                        let competing = Data("competing PNG".utf8)
                        try scope.admit(run, state: scope.state)
                        try SnapshotContentInputs.$observer.withValue(scope) {
                            try inputs.enter(scope.state)
                        }
                        try placed(scope) {
                            try scope.beforeWrite(run, to: file, png: Self.png)
                            if caseName == "collision" {
                                try competing.write(to: file, options: .withoutOverwriting)
                                let initial = try leaf.entry(file.lastPathComponent)
                                do {
                                    try run.writtenPNGs.writeFamily(Self.png, to: file, under: leaf)
                                    Issue.record("family publication replaced a competing destination")
                                } catch is BatteryWorkerError {}
                                let after = try leaf.entry(file.lastPathComponent)
                                #expect(BatteryWorkerIdentity(initial) == BatteryWorkerIdentity(after))
                                #expect(try Data(contentsOf: file) == competing)
                                #expect(!run.writtenPNGs.owns(file, info: after))
                            } else {
                                try run.writtenPNGs.writeFamily(Self.png, to: file, under: leaf)
                                #expect(run.writtenPNGs.owns(file, info: try leaf.entry(file.lastPathComponent)))
                                if caseName == "replaced" {
                                    let replacement = out.appendingPathComponent("replacement.png")
                                    try competing.write(to: replacement, options: .withoutOverwriting)
                                    try #require(Darwin.rename(replacement.path, file.path) == 0)
                                    #expect(!run.writtenPNGs.owns(file, info: try leaf.entry(file.lastPathComponent)))
                                }
                            }
                        }
                        do {
                            try scope.finish(run, rows: [], renderSeconds: 0, stopReason: "inert discard")
                            Issue.record("family stop did not propagate")
                        } catch is SnapshotFamilyEvidence.Propagated {}
                        #expect(scope.failures.causes.map(\.phase) == (caseName == "owned" ? ["draw"] : ["draw", "discard"]))
                        #expect(FileManager.default.fileExists(atPath: file.path) == (caseName != "owned"))
                        if caseName != "owned" { #expect(try Data(contentsOf: file) == competing) }
                    }
                }
            }
        }

        private func placed(_ scope: SnapshotFamilyScope, verified: SnapshotReadiness.Verified? = nil,
                            _ operation: () throws -> Void) throws {
            var didRun: Result<Void, Error>?
            SnapshotLifetime.withAppearance("dark", readiness: "candidate") {
                didRun = Result {
                    try SnapshotReadiness.withState(scope.state, modeValue: "candidate") {
                        let body = SnapshotFamilyBody(scope: scope, content: Text("inert"))
                        _ = body.body
                        try scope.recordPlacement(state: scope.state, pixels: [80, 40])
                        if let verified { scope.evidence.receive(verified) }
                    }
                    scope.willWrite()
                    try operation()
                }
            }
            try #require(didRun).get()
        }

        private func inert(_ scope: SnapshotFamilyScope, verified: SnapshotReadiness.Verified) throws {
            let out = try scope.verifiedOutput()
            let inputs = try SnapshotContentInputs(output: out, readiness: "candidate")
            defer { inputs.finish() }
            let run = try SnapshotRun(out: out)
            run.contentInputs = inputs
            try scope.admit(run, state: scope.state)
            try inputs.enter(scope.state)
            try placed(scope, verified: verified) {
                try scope.publish(run, to: out.appendingPathComponent("current/\(scope.state).png"), png: verified.second)
            }
            inputs.leave()
            try scope.finish(run, rows: ["\(scope.state)\tok"], renderSeconds: 0, stopReason: nil)
        }

        @Test func realCloseKeepsPrimaryAndRepeatedCleanupInOrder() throws {
            try withRoot { root in
                let valid = try plan(root, [Self.process, Self.phone, Self.process])
                _ = try root.create("worker")
                _ = try root.create("worker-home")
                let temp = try root.create("worker-temp")
                let worker = SnapshotFamilyWorker(plan: valid, digest: Self.digest)
                let verified = try refit()
                var frames: [Object] = []
                var logged: [String] = []
                let expectedIssue = Self.phone + ": snapshot failed, run stopped: inert iPhone prepare failed"
                let consumed = Mutex(false)
                try withKnownIssue("The selected candidate prepare deliberately throws before capture") {
                    do {
                        try worker.execute(read: { try reply(frames.last) }, send: { frames.append($0) }, check: {},
                                           validateProcess: {}, validateTemporary: {}, draw: { scope in
                            if scope.state == Self.process { try inert(scope, verified: verified); return }
                            let url = try scope.verifiedOutput()
                            let run = try SnapshotRun(out: url)
                            let inputs = try SnapshotContentInputs(output: url, readiness: "candidate")
                            defer { inputs.finish() }
                            run.contentInputs = inputs
                            var operations = SnapshotIPhoneArchive.Operations()
                            operations.report = { message in
                                logged.append(message)
                                scope.recordPhoneFailure(BatteryWorkerError(message), phase: "phoneCleanup")
                            }
                            let archive = SnapshotIPhoneArchive(state: scope.state, alex: IPhoneModel.fixtureAlexKey,
                                                               kept: IPhoneModel.fixtureAlexKeptArchive,
                                                               parent: URL(fileURLWithPath: temp.path), operations: operations)
                            try archive.acquire(in: run, exclusiveOutput: url)
                            run.snap("content-iphone-import", "dark", width: 100, control: { () }, prepare: { _ in
                                throw BatteryWorkerError("inert iPhone prepare failed")
                            }) { _ in Text("unexpected capture") }
                            var problems = archive.closeProblems()
                            for message in ["first close test error", "same cleanup text", "same cleanup text"] {
                                problems.collect { throw BatteryWorkerError(message) }
                            }
                            try archive.handleCandidateClose(problems, in: run)
                        }, retirement: { 3 })
                        Issue.record("worker completed despite the selected prepare failure")
                    } catch is BatteryWorkerError {}
                } matching: { issue in
                    guard case .unconditional = issue.kind, issue.comments.count == 1,
                          issue.comments.first?.rawValue == expectedIssue
                    else { return false }
                    return consumed.withLock { matched in
                        guard !matched else { return false }
                        matched = true
                        return true
                    }
                }
                #expect(consumed.withLock { $0 })
                #expect(frames.compactMap { $0["event"] as? String } == ["body", "start", "ready", "start", "terminal"])
                #expect(worker.prefix == [valid.items[0].occurrence])
                let terminal = try #require(frames.last?["data"] as? Object)
                #expect((terminal["first"] as? [String: String])?["reason"] == Self.phone + ": inert iPhone prepare failed")
                let secondary = try #require(terminal["secondary"] as? [[String: String]])
                let expectedLog = ["first close test error", "same cleanup text", "same cleanup text"].map {
                    "IPHONE-CLEANUP " + Self.phone + " secondary: " + $0
                }
                #expect(logged == expectedLog)
                #expect(secondary.map { $0["phase"] } == ["phoneCleanup", "phoneCleanup", "phoneCleanup"])
                #expect(secondary.compactMap { $0["reason"] } == expectedLog)

                let entry = try valid.resolve()[1]
                let scope = try makeScope(entry, theme: "dark", under: root)
                try SnapshotFamilyScope.$current.withValue(scope) {
                    let url = try scope.verifiedOutput()
                    let run = try SnapshotRun(out: url)
                    let leaf = try BatteryWorkerDirectory(path: url.path + "/current")
                    let png = url.appendingPathComponent("current/\(scope.state).png")
                    try run.writtenPNGs.writeFamily(Self.png, to: png, under: leaf)
                    try scope.evidence.withArchiveWitness(temporary: temp, witness: { _ in }) {
                        let archive = try scope.evidence.makeArchive(state: scope.state, alex: IPhoneModel.fixtureAlexKey,
                                                                      kept: IPhoneModel.fixtureAlexKeptArchive, scope: scope)
                        try archive.acquire(in: run, exclusiveOutput: url)
                        var problems = archive.closeProblems()
                        problems.collect { throw BatteryWorkerError("standalone primary") }
                        problems.collect { throw BatteryWorkerError("standalone secondary") }
                        do {
                            try archive.handleCandidateClose(problems, in: run)
                            Issue.record("standalone iPhone close failure did not propagate")
                        } catch is SnapshotFamilyEvidence.Propagated {}
                        #expect(scope.failures.causes.map(\.phase) == ["phoneClose", "phoneCleanup"])
                        #expect(scope.failures.first?.reason.hasSuffix("standalone primary") == true)
                        #expect(scope.failures.causes.last?.reason.hasSuffix("standalone secondary") == true)
                        #expect(!FileManager.default.fileExists(atPath: png.path))
                    }
                }
            }
        }

        @MainActor
        private final class TraversalTrace: SnapshotContentInputs.Observer, SnapshotLifetime.Probe {
            var enters = 0
            var seeds = 0
            var leaves = 0
            var placements = 0
            var writes = 0
            var restores = 0

            func didEnter(_ state: String) { enters += 1 }
            func didSeed(_ model: AppModel) { seeds += 1 }
            func didLeave(_ state: String) { leaves += 1 }
            func didPlace(_ host: NSView, _ window: NSWindow) throws {
                placements += 1
                throw BatteryWorkerError("offline traversal reached window placement")
            }
            func willWrite() { writes += 1 }
            func willRestore() { restores += 1 }
        }

        @Test func realTraversalOffersAndAdmitsEverySingleton() throws {
            try withRoot { root in
                let themes = ["dark", "light"]
                let inventory = themes.flatMap { SnapshotFamilyInventory.entries($0) }
                let expected = inventory.map { Data($0.name.utf8) }
                #expect(Set(expected).count == 1_020)
                var firstOffer: [Data] = []
                for (index, entry) in inventory.enumerated() {
                    let scope = try makeScope(entry, theme: themes[index / 510], under: root)
                    let trace = SnapshotFamilyEvidence.SelectionTrace()
                    scope.evidence.selectionTrace = trace
                    let lifecycle = TraversalTrace()
                    var finishes = 0
                    try scope.perform {
                        let output = try scope.verifiedOutput()
                        let inputs = try SnapshotContentInputs(output: output, readiness: "candidate")
                        defer { inputs.finish() }
                        let run = try SnapshotRun(out: output)
                        run.contentInputs = inputs
                        try SnapshotContentInputs.$observer.withValue(lifecycle) {
                            try SnapshotLifetime.$probe.withValue(lifecycle) {
                                try SerialTests.SnapshotTests().traverse(inputs: inputs, run: run, outDir: output) { cleanup in
                                    finishes += 1
                                    try cleanup()
                                }
                            }
                        }
                        let leaf = try BatteryWorkerDirectory(path: output.path + "/current")
                        #expect(try contents(leaf).isEmpty)
                        #expect(try FileManager.default.contentsOfDirectory(atPath: output.path) == ["current"])
                    }
                    let offered = trace.offered.map { Data($0.utf8) }
                    if index == 0 { firstOffer = offered }
                    #expect(offered == expected)
                    #expect(trace.admissions.map { Data($0.utf8) } == [expected[index]])
                    #expect(finishes == 1 && lifecycle.enters == 0 && lifecycle.seeds == 0 && lifecycle.leaves == 0)
                    #expect(lifecycle.placements == 0 && lifecycle.writes == 0 && lifecycle.restores == 0)
                }
                #expect(firstOffer.starts(with: expected.prefix(510)))
                #expect(firstOffer.suffix(510).elementsEqual(expected.suffix(510)))
                #expect(expected != Array(firstOffer.dropFirst()))
                #expect(expected != [try #require(firstOffer.first)] + firstOffer)
                let cards = try #require(inventory.firstIndex { $0.family == .socCards })
                let rows = try #require(inventory.firstIndex { $0.family == .socRows })
                firstOffer.swapAt(cards, rows)
                #expect(expected != firstOffer)
            }
        }
    }
}
