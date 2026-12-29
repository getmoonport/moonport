import AppKit
import Darwin
import SwiftUI
import Synchronization
import Testing
@testable import Moonport

extension SerialTests {
    @Suite @MainActor
    struct SnapshotFR4CloseTests {
        private typealias Object = BatteryWorkerJSON.Object
        private static let selector = "^family-close-test$"
        private static let digest = String(repeating: "a", count: 64)
        private static let png = Data([137, 80, 78, 71, 13, 10, 26, 10])
        private static let process = "content-processes-cpu-dark"
        private static let phone = SnapshotFamilyPlan.order[1]
        private static let prepareFailure = "inert FR4 iPhone prepare failed"

        @Test func rollbackObservationPrecedesBothReleases() throws {
            try exerciseObservation(failReleases: true, prepareStops: false)
        }

        @Test func prepareStopPrecedesRollbackObservationAndBothReleases() throws {
            try exerciseObservation(failReleases: true, prepareStops: true)
        }

        @Test func rollbackObservationAloneDiscardsOwnedOutput() throws {
            try exerciseObservation(failReleases: false, prepareStops: false)
        }

        @Test func releaseOnlyPreservesWorkerTerminalOrderAndDiscardsOwnedOutput() throws {
            try withRoot { root, temporary in
                let plan = try plan(under: root)
                let worker = SnapshotFamilyWorker(plan: plan, digest: Self.digest)
                var frames: [Object] = []
                var draws: [String] = []
                var close: ArchiveClose?
                #expect(throws: BatteryWorkerError.self) {
                    try worker.execute(read: { try reply(frames.last) }, send: { frames.append($0) },
                                       check: {}, validateProcess: {}, validateTemporary: {}, draw: { scope in
                        draws.append(scope.state)
                        if draws.count == 1 { try inert(scope); return }
                        try #require(draws == [Self.process, Self.phone])
                        let out = try scope.verifiedOutput()
                        let run = try SnapshotRun(out: out)
                        let fixture = ArchiveClose(scope: scope, out: out, temporary: temporary, failReleases: true)
                        close = fixture
                        defer { fixture.finish() }
                        try fixture.archive.acquire(in: run, exclusiveOutput: out)
                        try writeSelected(run)
                        let problems = fixture.archive.closeProblems()
                        try #require(problems.errors.isEmpty)
                        try fixture.archive.handleCandidateClose(problems, in: run)
                        Issue.record("release failure did not propagate")
                    }, retirement: { 3 })
                }
                let fixture = try #require(close)
                let releases = fixture.releaseReasons
                let terminal = try #require(frames.last?["data"] as? Object)
                #expect(terminal["result"] as? String == "stopped")
                #expect(terminal["first"] as? [String: String] == cause("phoneClose", primary(releases[0])))
                #expect(terminal["secondary"] as? [[String: String]] == [cause("phoneCleanup", report(releases[1]))])
                #expect(fixture.reports == [report(releases[1])])
                #expect(draws == [Self.process, Self.phone])
                #expect(frames.compactMap { $0["event"] as? String } == ["body", "start", "ready", "start", "terminal"])
                #expect(worker.prefix == [plan.items[0].occurrence])
                #expect(!FileManager.default.fileExists(atPath: fixture.current.path))
            }
        }

        private func exerciseObservation(failReleases: Bool, prepareStops: Bool) throws {
            try withRoot { root, temporary in
                let plan = try plan(under: root)
                let item = plan.items[1]
                let scope = try SnapshotFamilyScope(item: item, entry: plan.resolve()[1],
                                                    stage: root.create(item.occurrence))
                var close: ArchiveClose?
                var witnesses: [String] = []
                let consumed = Mutex(false)
                let draw = {
                    try scope.perform {
                        let out = try scope.verifiedOutput()
                        let inputs = try SnapshotContentInputs(output: out, readiness: "candidate")
                        defer { inputs.finish() }
                        let run = try SnapshotRun(out: out)
                        run.contentInputs = inputs
                        let fixture = ArchiveClose(scope: scope, out: out, temporary: temporary, failReleases: failReleases)
                        close = fixture
                        defer { fixture.finish() }
                        try scope.evidence.withArchiveWitness(temporary: temporary, witness: { proof in
                            witnesses.append(try #require(proof["root"] as? String))
                        }) {
                            let problems: SnapshotIPhoneArchive.Problems
                            if prepareStops {
                                var rollback: Result<SnapshotIPhoneArchive.Problems, Error>?
                                run.snap("content-iphone-import", "dark", width: 100, control: { () }, prepare: { cleanup in
                                    try fixture.acquire(in: run, scope: scope, cleanup: cleanup)
                                    cleanup.register { rollback = Result { try fixture.closeAndObserve(scope) } }
                                    throw BatteryWorkerError(Self.prepareFailure)
                                }) { _ in
                                    let _ = Issue.record("iPhone body reached after throwing prepare")
                                    Text("unexpected capture")
                                }
                                try #require(run.familyCandidateStopReason == Self.phone + ": " + Self.prepareFailure)
                                problems = try #require(rollback).get()
                            } else {
                                try scope.admit(run, state: scope.state)
                                try inputs.enter(scope.state)
                                try fixture.acquire(in: run, scope: scope, cleanup: SnapshotFixtureCleanup())
                                try writeSelected(run)
                                problems = try fixture.closeAndObserve(scope)
                            }
                            try #require(problems.errors.isEmpty)
                            try #require(scope.failures.first == nil)
                            try fixture.archive.handleCandidateClose(problems, in: run)
                            Issue.record("rollback observation did not propagate")
                        }
                    }
                }
                if prepareStops {
                    let expected = Self.phone + ": snapshot failed, run stopped: " + Self.prepareFailure
                    try withKnownIssue("The selected iPhone prepare deliberately throws before capture") {
                        try expectPropagation(draw)
                    } matching: { issue in
                        guard case .unconditional = issue.kind, issue.comments.count == 1,
                              issue.comments.first?.rawValue == expected else { return false }
                        return consumed.withLock { matched in
                            guard !matched else { return false }
                            matched = true
                            return true
                        }
                    }
                    #expect(consumed.withLock { $0 })
                } else {
                    try expectPropagation(draw)
                }
                let fixture = try #require(close)
                let observation = "owned iPhone archive entry remains: " + fixture.archive.root.path
                let releaseLog = failReleases ? fixture.releaseReasons.map(report) : []
                let log = (prepareStops ? [report(observation)] : []) + releaseLog
                let first = prepareStops ? cause("draw", Self.phone + ": " + Self.prepareFailure)
                                         : cause("phoneClose", primary(observation))
                #expect(scope.failures.causes.map(\.json) == [first] + log.map { cause("phoneCleanup", $0) })
                #expect(fixture.reports == log)
                #expect(witnesses == [fixture.archive.root.path])
                #expect(!FileManager.default.fileExists(atPath: fixture.current.path))
            }
        }

        private func expectPropagation(_ draw: () throws -> Void) throws {
            do {
                try draw()
                Issue.record("family draw did not stop")
            } catch is SnapshotFamilyEvidence.Propagated {}
        }

        private func cause(_ phase: String, _ reason: String) -> [String: String] {
            ["phase": phase, "reason": reason]
        }

        private func primary(_ reason: String) -> String { Self.phone + ": iPhone resource failure: " + reason }

        private func report(_ reason: String) -> String { "IPHONE-CLEANUP " + Self.phone + " secondary: " + reason }

        private static func id() -> String { UUID().uuidString.lowercased() }

        private func withRoot(_ body: (BatteryWorkerDirectory, BatteryWorkerDirectory) throws -> Void) throws {
            let testFence = try SnapshotTestFence()
            defer { testFence.close() }
            let temporary = testFence.path
            try #require(temporary.hasPrefix("/private/tmp/") && temporary.hasSuffix("/tmp"))
            let root = try BatteryWorkerDirectory(path: temporary).create("family-close-" + Self.id())
            defer { try? FileManager.default.removeItem(atPath: root.path) }
            _ = try root.create("worker")
            _ = try root.create("worker-home")
            try body(root, root.create("worker-temp"))
        }

        private func plan(under root: BatteryWorkerDirectory) throws -> SnapshotFamilyPlan {
            try SnapshotFamilyPlan([
                "version": 1, "run": Self.id(), "launch": Self.id(), "generation": Self.id(), "context": Self.digest,
                "selector": Self.selector, "request": SnapshotFamilyPlan.request, "slot": 1, "attempt": 1, "batch": 1,
                "theme": "dark", "home": root.path + "/worker-home", "out": root.path + "/worker", "controls": [Object](),
                "items": [Self.process, Self.phone, Self.process].enumerated().map { index, state in
                    ["ordinal": index + 1, "occurrence": Self.id(), "state": state] as Object
                }
            ], selector: Self.selector)
        }

        private func reply(_ last: Object?) throws -> Data {
            let frame = try #require(last)
            let item = try #require(frame["item"] as? Object)
            return try BatteryWorkerJSON.frame(["reply": frame["event"] as? String == "start" ? "begin" : "observed",
                                                "seq": frame["seq"]!, "planSHA": frame["planSHA"]!, "pid": frame["pid"]!,
                                                "generation": frame["generation"]!, "occurrence": item["occurrence"]!])
        }

        private func writeSelected(_ run: SnapshotRun) throws {
            let leaf = try BatteryWorkerDirectory(path: run.out.path + "/current")
            try run.writtenPNGs.writeFamily(Self.png, to: run.out.appendingPathComponent("current/" + Self.phone + ".png"),
                                            under: leaf)
        }

        private func inert(_ scope: SnapshotFamilyScope) throws {
            let out = try scope.verifiedOutput()
            let inputs = try SnapshotContentInputs(output: out, readiness: "candidate")
            defer { inputs.finish() }
            let run = try SnapshotRun(out: out)
            run.contentInputs = inputs
            try scope.admit(run, state: scope.state)
            try inputs.enter(scope.state)
            var drawn: Result<Void, Error>?
            SnapshotLifetime.withAppearance("dark", readiness: "candidate") {
                drawn = Result {
                    try SnapshotReadiness.withState(scope.state, modeValue: "candidate") {
                        let body = SnapshotFamilyBody(scope: scope, content: Text("inert"))
                        _ = body.body
                        try scope.recordPlacement(state: scope.state, pixels: [2, 2])
                    }
                    scope.willWrite()
                    let url = out.appendingPathComponent("current/" + scope.state + ".png")
                    try scope.beforeWrite(run, to: url, png: Self.png)
                    try run.writtenPNGs.write(Self.png, to: url)
                }
            }
            try #require(drawn).get()
            inputs.leave()
            try scope.finish(run, rows: [scope.state + "\tok"], renderSeconds: 0, stopReason: nil)
        }

        @MainActor
        private final class ArchiveClose {
            private let out: URL
            private let temporary: BatteryWorkerDirectory
            private let scope: SnapshotFamilyScope
            private let failReleases: Bool
            private var latestOpened: Int32?
            private var outputDescriptors: [Int32: String] = [:]
            private var failedReleases: [String] = []
            private(set) var reports: [String] = []

            init(scope: SnapshotFamilyScope, out: URL, temporary: BatteryWorkerDirectory, failReleases: Bool) {
                self.scope = scope
                self.out = out
                self.temporary = temporary
                self.failReleases = failReleases
            }

            var current: URL { out.appendingPathComponent("current") }

            var releaseReasons: [String] {
                [current.path, out.path].map { "close descriptor \($0): errno \(EIO) (\(String(cString: strerror(EIO))))" }
            }

            lazy var archive: SnapshotIPhoneArchive = {
                var operations = SnapshotIPhoneArchive.Operations()
                operations.open = { [unowned self] parent, name, flags, mode in
                    let fd = openat(parent, name, flags, mode)
                    latestOpened = fd >= 0 ? fd : nil
                    return fd
                }
                operations.did = { [unowned self] operation, path in
                    if operation == "bind current" || operation == "bind output" {
                        guard let fd = latestOpened else { Issue.record("missing bound descriptor"); return }
                        #expect(outputDescriptors.updateValue(path.path, forKey: fd) == nil)
                    }
                }
                operations.close = { [unowned self] fd in
                    let path = outputDescriptors.removeValue(forKey: fd)
                    let status = Darwin.close(fd)
                    guard let path, failReleases, status == 0 else { return status }
                    let probe = fcntl(fd, F_GETFD)
                    let code = errno
                    #expect(probe == -1 && code == EBADF)
                    failedReleases.append(path)
                    errno = EIO
                    return -1
                }
                operations.familyPrimary = { [unowned self] error in scope.recordPhoneFailure(error, phase: "phoneClose") }
                operations.report = { [unowned self] message in
                    reports.append(message)
                    scope.recordPhoneFailure(BatteryWorkerError(message), phase: "phoneCleanup")
                }
                return SnapshotIPhoneArchive(state: scope.state, alex: IPhoneModel.fixtureAlexKey,
                                             kept: IPhoneModel.fixtureAlexKeptArchive,
                                             parent: URL(fileURLWithPath: temporary.path, isDirectory: true),
                                             component: "owned", operations: operations)
            }()

            func acquire(in run: SnapshotRun, scope: SnapshotFamilyScope, cleanup: SnapshotFixtureCleanup) throws {
                try scope.willPrepare(scope.state, cleanup: cleanup)
                try archive.acquire(in: run, exclusiveOutput: run.out)
                scope.didAcquire(archive)
                try scope.requireArchiveWitness()
            }

            func closeAndObserve(_ scope: SnapshotFamilyScope) throws -> SnapshotIPhoneArchive.Problems {
                let problems = archive.closeProblems()
                try #require(problems.errors.isEmpty)
                try #require(mkdir(archive.root.path, 0o700) == 0)
                defer { #expect(rmdir(archive.root.path) == 0) }
                scope.didClose(archive)
                return problems
            }

            func finish() {
                let previousReports = reports
                archive.closeOnExit()
                #expect(reports == previousReports)
                #expect(outputDescriptors.isEmpty)
                #expect(failedReleases == (failReleases ? [current.path, out.path] : []))
            }
        }
    }
}
