import Darwin
import Foundation
import Testing
@testable import Moonport

extension SerialTests {
    @Suite
    struct BatteryEnginePathTests {
        private typealias Paths = BatteryEnginePaths
        private typealias Object = BatteryWorkerJSON.Object

        private struct Fixture {
            private let testFence: SnapshotTestFence
            let outer: URL
            let root: URL
            let home: URL
            let temp: URL
            let out: URL
            let native: URL
            let input: URL
            let receipts: URL
            let state: String?
            let launch = UUID().uuidString.lowercased()
            let digest = String(repeating: "a", count: 64)

            init(worker: Bool) throws {
                let ownedFence = try SnapshotTestFence()
                self.testFence = ownedFence
                let fence = ownedFence.path
                try #require(fence.hasPrefix("/private/tmp/") && fence.hasSuffix("/tmp"))
                outer = URL(fileURLWithPath: fence).appendingPathComponent("paths-\(UUID().uuidString)", isDirectory: true)
                root = outer.appendingPathComponent("root", isDirectory: true)
                home = root.appendingPathComponent(worker ? "worker-home" : "control-home-3", isDirectory: true)
                temp = root.appendingPathComponent(worker ? "worker-temp" : "control-temp-3", isDirectory: true)
                out = root.appendingPathComponent(worker ? "worker" : "control-3", isDirectory: true)
                native = outer.appendingPathComponent("native", isDirectory: true)
                input = outer.appendingPathComponent("reservation.jsonl")
                receipts = outer.appendingPathComponent("receipts.jsonl")
                state = worker ? nil : BatteryWorkerPlan.raw
                for folder in [outer, root, home, temp, out, native] { try Self.mkdir(folder) }
                try Data().write(to: receipts)
                try BatteryWorkerJSON.frame([
                    "version": 1, "run": UUID().uuidString.lowercased(), "launch": launch, "planSHA": digest,
                    "role": worker ? "worker" : "control", "state": state.map { $0 as Any } ?? NSNull(),
                    "side": worker ? NSNull() : "A" as Any,
                    "home": try Self.binding(home), "temp": try Self.binding(temp), "out": try Self.binding(out)
                ]).write(to: input)
            }

            static func mkdir(_ url: URL) throws {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            }

            static func binding(_ url: URL) throws -> Object {
                var info = stat()
                try #require(lstat(url.path, &info) == 0)
                return ["path": url.path, "device": info.st_dev, "inode": info.st_ino]
            }

            func facts(_ sessionEnvironment: [String: String] = [:], nsHome: String? = nil, managerHome: String? = nil,
                       account: String = "/Users/fixture", support: URL? = nil,
                       change: (inout [String: String], inout [String]) -> Void = { _, _ in }) -> Paths.Facts {
                var environment = sessionEnvironment
                environment["CFFIXED_USER_HOME"] = home.path
                environment["TMPDIR"] = temp.path
                environment["MACDASH_SNAPSHOT_READINESS"] = "candidate"
                let bundle = "/private/tmp/engine-fixture.xctest"
                var arguments = ["swiftpm-testing-helper", "--test-bundle-path", bundle, "--skip-build", "--filter",
                                 "SnapshotTests", bundle, "--testing-library", "swift-testing"] + BatteryWorkerAdmission.pins
                if let state {
                    environment["MACDASH_LIVE"] = "0"
                    environment["MACDASH_SNAPSHOTS"] = out.path
                    environment["MACDASH_SNAPSHOTS_ONLY"] = state
                } else {
                    environment["MACDASH_LIVE"] = "1"
                    environment["MACDASH_BATTERY_WORKER"] = "draw-v1"
                    arguments = []
                }
                change(&environment, &arguments)
                return .init(environment: environment, arguments: arguments, account: account, nsHome: nsHome ?? home.path,
                             fileManagerHome: managerHome ?? home.path, nativeTemp: native.path,
                             support: { [support ?? home.appendingPathComponent("Library/Application Support/Moonport")] })
            }

            func session(readMode: Int32 = O_RDONLY, writeMode: Int32 = O_WRONLY | O_APPEND,
                         change: (inout [String: String]) -> Void = { _ in }) throws -> Paths.Session {
                let reader = open(input.path, readMode)
                let writer = open(receipts.path, writeMode)
                let peer = try BatteryEngineObservationFixture.connectedDescriptor()
                defer {
                    // Accepted descriptors belong to the checked session and are sealed by it.
                    for fd in [reader, writer, peer] where fcntl(fd, F_GETFD) == 0 { close(fd) }
                }
                try #require(reader > 2 && writer > 2)
                var environment = ["MACDASH_ENGINE_PATHS": "v2:\(reader):\(writer):\(peer)", "TMPDIR": temp.path]
                change(&environment)
                let loaded = try Paths.Session.load(environment)
                let session = try #require(loaded)
                #expect(fcntl(reader, F_GETFD) & FD_CLOEXEC != 0)
                #expect(fcntl(writer, F_GETFD) & FD_CLOEXEC != 0)
                #expect(fcntl(peer, F_GETFD) & FD_CLOEXEC != 0)
                return session
            }

            func alterReservation(_ change: (inout Object) throws -> Void) throws {
                var record = try BatteryWorkerJSON.object(Data(contentsOf: input))
                try change(&record)
                try BatteryWorkerJSON.frame(record).write(to: input)
            }

            func rows() throws -> [Object] {
                try Data(contentsOf: receipts).split(separator: 10).map { line in
                    var bytes = Data(line)
                    bytes.append(10)
                    return try BatteryWorkerJSON.object(bytes)
                }
            }

            func assertEmpty(_ url: URL) throws {
                #expect(try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty)
            }

            func dispose() {
                defer { testFence.close() }
                try? FileManager.default.removeItem(at: outer)
            }
        }

        private enum Fault: String, Error, CustomStringConvertible {
            case write = "inert writer failed"
            var description: String { rawValue }
        }

        private func rejects(_ reason: String, _ operation: () throws -> Void) {
            do {
                try operation()
                Issue.record("expected rejection containing \(reason)")
            } catch {
                #expect(String(describing: error).contains(reason))
            }
        }

        @MainActor
        private func operations(_ fixture: Fixture, temporary: @escaping @MainActor () -> URL,
                                create: (@MainActor (URL) throws -> Void)? = nil,
                                remove: (@MainActor (URL) throws -> Void)? = nil) -> SnapshotBattery.RawOperations<String> {
            let live = SnapshotBattery.RawOperations<AppSettings>.live
            return .init(temporaryDirectory: temporary, domain: { _ in nil }, openSuite: { _ in
                .init(configure: { "inert settings" }, remove: {})
            }, identity: live.identity, createDirectory: create ?? live.createDirectory,
            removeDirectory: remove ?? live.removeDirectory)
        }

        @MainActor
        @Test func controlAndWorkerUseRealReservedConsumers() throws {
            for worker in [false, true] {
                let fixture = try Fixture(worker: worker)
                defer { fixture.dispose() }
                var sockets = [Int32](repeating: -1, count: 2)
                if worker { try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0) }
                defer { for fd in sockets where fd >= 0 { close(fd) } }
                let session = try fixture.session {
                    if worker { $0["MACDASH_WORKER_FD"] = String(sockets[0]) }
                }
                if worker { #expect(fcntl(sockets[0], F_GETFD) & FD_CLOEXEC != 0) }
                let alias = String(fixture.home.path.dropFirst("/private".count))
                let facts = fixture.facts(nsHome: alias)
                if worker {
                    try session.verifyWorker("validate-home", home: fixture.home.path, output: fixture.out.path,
                                             launch: fixture.launch, digest: fixture.digest, facts: facts)
                    try session.verifyWorker("validate-temp", home: fixture.home.path, output: fixture.out.path,
                                             launch: fixture.launch, digest: fixture.digest, facts: facts)
                } else {
                    try session.verifyControl(output: fixture.out.path, facts: fixture.facts(managerHome: alias))
                }
                var nativeCalls = 0
                let adapted = try Paths.rawOperations(operations(fixture, temporary: { nativeCalls += 1; return fixture.native }),
                                                      session: session, facts: { facts })
                let raw = SnapshotBattery.RawOwner(suffix: "\(getpid()).\(UUID().uuidString)", operations: adapted)
                try raw.acquire()
                #expect(raw.directory.deletingLastPathComponent().path == fixture.temp.path)
                #expect(raw.identity?.isDirectory == true)
                let bytes = Data([1, 2, 3, 4])
                var capturePaths: [String] = []
                for _ in 0..<2 {
                    let sample = try Paths.withCapture(session: session, facts: facts, legacyTemp: {
                        nativeCalls += 1
                        return fixture.native
                    }()) { url, read in
                        capturePaths.append(url.path)
                        #expect(url.deletingLastPathComponent().deletingLastPathComponent().path == fixture.temp.path)
                        #expect(FileManager.default.fileExists(atPath: raw.directory.path))
                        try bytes.write(to: url, options: .withoutOverwriting)
                        return try read()
                    }
                    #expect(sample == bytes)
                    #expect(!FileManager.default.fileExists(atPath: capturePaths.last!))
                }
                try raw.close()
                try raw.close()
                #expect(Set(capturePaths).count == 2 && nativeCalls == 0)
                try fixture.assertEmpty(fixture.temp)
                try fixture.assertEmpty(fixture.native)
                let rows = try fixture.rows()
                let validation = worker ? ["validate-home", "validate-temp"] : ["validate-control"]
                #expect(rows.compactMap { $0["action"] as? String } == validation + ["raw-create", "capture-destination",
                        "capture-read", "capture-remove", "capture-destination", "capture-read", "capture-remove", "raw-remove"])
                #expect(rows.compactMap { BatteryWorkerJSON.integer($0["index"]) } == Array(1...rows.count))
                #expect(rows.allSatisfy { BatteryWorkerJSON.integer($0["pid"]) == Int(getpid()) && $0["launch"] as? String == fixture.launch })
                let checked = try #require(rows.first?["actual"] as? Object)
                let home = try #require(checked[worker ? "nsHome" : "fileManagerHome"] as? Object)
                #expect(home["path"] as? String == alias && home["inode"] is NSNumber)
                #expect(checked["nativeTemp"] as? String == fixture.native.path)
                let firstRaw = try #require(rows[validation.count]["actual"] as? Object)
                let lastRaw = try #require(rows.last?["actual"] as? Object)
                #expect(firstRaw["path"] as? String == raw.directory.path)
                #expect(firstRaw["inode"] as? NSNumber == lastRaw["inode"] as? NSNumber)
                for row in rows where ["capture-read", "capture-remove"].contains(row["action"] as? String ?? "") {
                    let actual = try #require(row["actual"] as? Object)
                    #expect(BatteryWorkerJSON.integer(actual["length"]) == bytes.count && actual["inode"] is NSNumber)
                }
            }
        }

        @MainActor
        @Test func absentActivationKeepsLegacyConsumers() throws {
            let fixture = try Fixture(worker: false)
            defer { fixture.dispose() }
            let session = try Paths.Session.load([:])
            #expect(session == nil)
            let raw = try Paths.rawOperations(operations(fixture, temporary: { fixture.native }), session: session, facts: {
                Issue.record("ordinary Raw must not inspect engine facts")
                return fixture.facts()
            })
            let owner = SnapshotBattery.RawOwner(suffix: "ordinary-injected", operations: raw)
            #expect(owner.directory.deletingLastPathComponent().path == fixture.native.path)
            try owner.acquire()
            try owner.close()
            var destination: URL?
            rejects(Fault.write.description) {
                _ = try Paths.withCapture(session: session, facts: { () -> Paths.Facts in
                    Issue.record("ordinary capture must not inspect engine facts")
                    return fixture.facts()
                }(), legacyTemp: fixture.native) { url, read in
                    destination = url
                    #expect(url.deletingLastPathComponent().path == fixture.native.path)
                    #expect(try read() == nil)
                    try Data([8]).write(to: url)
                    #expect(try read() == Data([8]))
                    throw Fault.write
                } as Data?
            }
            #expect(destination != nil)
            try fixture.assertEmpty(fixture.native)
            try fixture.assertEmpty(fixture.temp)
            #expect(try fixture.rows().isEmpty)
        }

        @Test func rejectsInvalidFactsBeforeWork() throws {
            let fixture = try Fixture(worker: false)
            defer { fixture.dispose() }
            let session = try fixture.session()
            let other = fixture.native.path
            let similar = String(fixture.home.path.dropFirst("/private".count)) + "-lookalike"
            let alternate = fixture.outer.appendingPathComponent("alias")
            try FileManager.default.createSymbolicLink(at: alternate, withDestinationURL: fixture.home)
            let support = fixture.home.appendingPathComponent("present-support")
            try Data().write(to: support)
            let bad: [(Paths.Facts, String)] = [
                (fixture.facts(nsHome: other), "observed home is outside"),
                (fixture.facts(managerHome: other), "observed home is outside"),
                (fixture.facts(nsHome: similar), "observed home is outside"),
                (fixture.facts(managerHome: alternate.path), "observed home is outside"),
                (fixture.facts(account: fixture.home.path + "/user"), "unsafe engine account home"),
                (fixture.facts(account: fixture.root.path), "unsafe engine account home"),
                (fixture.facts(support: fixture.native), "support path is outside"),
                (fixture.facts(support: support), "support path is present"),
                (fixture.facts(change: { $0["MACDASH_FIXTURE_IPHONE"] = "fake"; _ = $1 }), "overrides must be absent"),
                (fixture.facts(change: { $0["MACDASH_SNAPSHOTS_ONLY"] = BatteryWorkerPlan.normal; _ = $1 }), "exact candidate singleton"),
                (fixture.facts(change: { _, args in args[5] = "OtherTests" }), "exact candidate singleton"),
                (fixture.facts(change: { $0["TMPDIR"] = other; _ = $1 }), "differs from reservation"),
                (fixture.facts(change: { $0["CFFIXED_USER_HOME"] = similar; _ = $1 }), "differs from reservation")
            ]
            for (facts, reason) in bad {
                rejects(reason) { try session.verifyControl(output: fixture.out.path, facts: facts) }
                rejects(reason) {
                    _ = try Paths.withCapture(session: session, facts: facts, legacyTemp: fixture.native) { _, _ in
                        Issue.record("invalid facts reached capture body")
                    }
                }
            }
            rejects("differs from reservation") { try session.verifyControl(output: other, facts: fixture.facts()) }
            rejects("worker draw differs") {
                try session.verifyWorker("validate-home", home: fixture.home.path, output: fixture.out.path,
                                         launch: fixture.launch, digest: fixture.digest, facts: fixture.facts())
            }
            #expect(try fixture.rows().count == bad.count * 2 + 2)
            try fixture.assertEmpty(fixture.temp)
            try fixture.assertEmpty(fixture.native)
        }

        @Test func rejectsInvalidDescriptorsAndReservations() throws {
            rejects("missing engine path reservation") { _ = try Paths.required(Paths.Session.load([:])) }
            for marker in ["", "v1:1:2", "v1:3:3", "v1:03:4", "v2:3:4", "v1:3:4:5"] {
                rejects("malformed engine path descriptor marker") {
                    _ = try Paths.Session.load(["MACDASH_ENGINE_PATHS": marker, "TMPDIR": "/private/tmp/root/temp"])
                }
            }
            let fixture = try Fixture(worker: true)
            defer { fixture.dispose() }
            rejects("wrong engine evidence descriptor access mode") { _ = try fixture.session(readMode: O_RDWR) }
            rejects("wrong engine evidence descriptor access mode") { _ = try fixture.session(writeMode: O_WRONLY) }
            let externalCopy = fixture.outer.appendingPathComponent("second-link")
            try FileManager.default.linkItem(at: fixture.input, to: externalCopy)
            rejects("not a single-link ordinary file") { _ = try fixture.session() }
            try FileManager.default.removeItem(at: externalCopy)
            rejects("overlaps worker socket") {
                _ = try fixture.session { $0["MACDASH_WORKER_FD"] = $0["MACDASH_ENGINE_PATHS"]?.split(separator: ":")[1].description }
            }
            let original = try Data(contentsOf: fixture.input)
            for badTemp in [fixture.home.path, fixture.home.path + "/nested", fixture.root.path, fixture.out.path] {
                try fixture.alterReservation { $0["temp"] = ["path": badTemp, "device": 1, "inode": 1] }
                rejects("noncanonical, reused or overlapping") { _ = try fixture.session() }
                try original.write(to: fixture.input)
            }
            try fixture.alterReservation { $0["state"] = BatteryWorkerPlan.normal }
            rejects("worker reservation cannot identify a control") { _ = try fixture.session() }
            try original.write(to: fixture.input)
            let moved = fixture.outer.appendingPathComponent("moved", isDirectory: true)
            try FileManager.default.moveItem(at: fixture.root, to: moved)
            try FileManager.default.createSymbolicLink(at: fixture.root, withDestinationURL: moved)
            rejects("open directory") { _ = try fixture.session() }
        }

        @Test func rejectsWorkerBindingAndReplacedHome() throws {
            let fixture = try Fixture(worker: true)
            defer { fixture.dispose() }
            let session = try fixture.session()
            let facts = fixture.facts()
            rejects("worker draw differs") {
                try session.verifyWorker("validate-home", home: fixture.home.path, output: fixture.out.path,
                                         launch: UUID().uuidString.lowercased(), digest: fixture.digest, facts: facts)
            }
            rejects("worker draw differs") {
                try session.verifyWorker("validate-temp", home: fixture.home.path, output: fixture.out.path,
                                         launch: fixture.launch, digest: String(repeating: "b", count: 64), facts: facts)
            }
            let original = try Data(contentsOf: fixture.input)
            try fixture.alterReservation { $0["planSHA"] = String(repeating: "b", count: 64) }
            rejects("reservation bytes changed") {
                try session.verifyWorker("validate-home", home: fixture.home.path, output: fixture.out.path,
                                         launch: fixture.launch, digest: fixture.digest, facts: facts)
            }
            try original.write(to: fixture.input)
            let old = fixture.outer.appendingPathComponent("original-home")
            try FileManager.default.moveItem(at: fixture.home, to: old)
            try Fixture.mkdir(fixture.home)
            rejects("replaced directory") {
                try session.verifyWorker("validate-home", home: fixture.home.path, output: fixture.out.path,
                                         launch: fixture.launch, digest: fixture.digest, facts: facts)
            }
            try fixture.assertEmpty(fixture.temp)
            #expect(try fixture.rows().count == 4)
        }

        @MainActor
        @Test func rawAdapterRejectsOffReservationCreationAndAmbiguousRemoval() throws {
            let fixture = try Fixture(worker: true)
            defer { fixture.dispose() }
            let session = try fixture.session()
            let facts = fixture.facts()
            let live = SnapshotBattery.RawOperations<AppSettings>.live
            let offTree = fixture.native.appendingPathComponent("unowned")
            var operations = try Paths.rawOperations(operations(fixture, temporary: { fixture.native }, create: { _ in
                try live.createDirectory(offTree)
            }), session: session, facts: { facts })
            let unowned = SnapshotBattery.RawOwner(suffix: "\(getpid()).\(UUID().uuidString)", operations: operations)
            rejects("open directory") { try unowned.acquire() }
            try unowned.close()
            #expect(FileManager.default.fileExists(atPath: offTree.path))
            try fixture.assertEmpty(fixture.temp)

            var removeCalls = 0
            operations = try Paths.rawOperations(self.operations(fixture, temporary: { fixture.native }, remove: {
                removeCalls += 1
                try live.removeDirectory($0)
            }), session: session, facts: { facts })
            let owner = SnapshotBattery.RawOwner(suffix: "\(getpid()).\(UUID().uuidString)", operations: operations)
            try owner.acquire()
            let moved = fixture.temp.appendingPathComponent("retained-old")
            try FileManager.default.moveItem(at: owner.directory, to: moved)
            try Fixture.mkdir(owner.directory)
            rejects("replaced directory") { try owner.close() }
            #expect(removeCalls == 0)
            #expect(FileManager.default.fileExists(atPath: owner.directory.path))
            #expect(FileManager.default.fileExists(atPath: moved.path))

            let failed = try Paths.rawOperations(self.operations(fixture, temporary: { fixture.native }, remove: { _ in
                throw Fault.write
            }), session: session, facts: { facts })
            let leftover = SnapshotBattery.RawOwner(suffix: "\(getpid()).\(UUID().uuidString)", operations: failed)
            try leftover.acquire()
            rejects(Fault.write.description) { try leftover.close() }
            #expect(FileManager.default.fileExists(atPath: leftover.directory.path))
            let rows = try fixture.rows()
            #expect(rows.compactMap { $0["action"] as? String } == ["raw-create", "raw-create", "raw-remove", "raw-create", "raw-remove"])
        }

        @Test func captureFailuresRetainOrderedEvidenceAndUncertainEntries() throws {
            let fixture = try Fixture(worker: false)
            defer { fixture.dispose() }
            let session = try fixture.session()
            let facts = fixture.facts()
            let sibling = fixture.temp.appendingPathComponent("retained-sibling")
            try Data([2]).write(to: sibling)
            let contents = Data([3, 9])

            func run(_ body: (URL, () throws -> Data?) throws -> Void) throws {
                try Paths.withCapture(session: session, facts: facts, legacyTemp: fixture.native, body)
            }
            rejects("capture file missing") { try run { _, read in _ = try read() } }
            rejects("capture file is empty") { try run { url, read in try Data().write(to: url); _ = try read() } }
            rejects("unsafe capture file") {
                try run { url, read in
                    try FileManager.default.createSymbolicLink(at: url, withDestinationURL: sibling)
                    _ = try read()
                }
            }
            rejects("unsafe capture file") {
                try run { url, read in
                    try FileManager.default.linkItem(at: sibling, to: url)
                    _ = try read()
                }
            }
            rejects("open capture") {
                try run { url, read in
                    try contents.write(to: url)
                    try #require(chmod(url.path, 0o000) == 0)
                    _ = try read()
                }
            }
            rejects("capture file identity or length changed") {
                try run { url, read in
                    try contents.write(to: url)
                    #expect(try read() == contents)
                    let original = url.deletingLastPathComponent().appendingPathComponent("old-file")
                    try FileManager.default.moveItem(at: url, to: original)
                    try contents.write(to: url)
                }
            }
            let beforePair = try fixture.rows().count
            rejects("inert writer failed; discard directory") {
                try run { url, _ in
                    try contents.write(to: url)
                    try contents.write(to: url.deletingLastPathComponent().appendingPathComponent("extra"))
                    throw Fault.write
                }
            }
            let paired = try fixture.rows().dropFirst(beforePair)
            #expect(paired.compactMap { $0["action"] as? String } == ["capture-destination", "capture-body", "capture-remove"])
            #expect(paired.compactMap { ($0["result"] as? Object)?["status"] as? String } == ["ok", "error", "error"])
            rejects("inert writer failed") { try run { _, _ in throw Fault.write } }

            let beforeGuard = try fixture.rows().count
            #expect(throws: WindowCaptureError.self) {
                try run { _, _ in throw WindowCaptureError(description: "screencapture -l 2147483647 exited 1: inert missing window") }
            }
            let guardRows = try fixture.rows().dropFirst(beforeGuard)
            #expect(guardRows.compactMap { ($0["result"] as? Object)?["status"] as? String } == ["ok", "error", "ok"])
            rejects("screencapture -l 2147483647 exited 1: inert missing window; discard directory") {
                try run { url, _ in
                    try contents.write(to: url.deletingLastPathComponent().appendingPathComponent("unexpected-entry"))
                    throw WindowCaptureError(description: "screencapture -l 2147483647 exited 1: inert missing window")
                }
            }
            var timedOut: URL?
            rejects("cleanup withheld with unproved process exit") {
                try run { url, _ in
                    timedOut = url
                    try contents.write(to: url)
                    throw WindowCaptureError(description: "screencapture -l 42 did not exit within 20 s")
                }
            }
            #expect(try Data(contentsOf: #require(timedOut)) == contents)
            #expect(try Data(contentsOf: sibling) == Data([2]))
            try fixture.assertEmpty(fixture.native)
        }

        @Test func rejectsCaptureParentSwapAndReceiptSubstitution() throws {
            let fixture = try Fixture(worker: false)
            defer { fixture.dispose() }
            let session = try fixture.session()
            let facts = fixture.facts()
            var oldDirectory: URL?
            var newDirectory: URL?
            rejects("replaced directory") {
                try Paths.withCapture(session: session, facts: facts, legacyTemp: fixture.native) { url, read in
                    try Data([1]).write(to: url)
                    _ = try read()
                    let directory = url.deletingLastPathComponent()
                    let held = fixture.temp.appendingPathComponent("moved-capture")
                    try FileManager.default.moveItem(at: directory, to: held)
                    try Fixture.mkdir(directory)
                    try Data([2]).write(to: url)
                    oldDirectory = held.appendingPathComponent(url.lastPathComponent)
                    newDirectory = url
                }
            }
            #expect(try Data(contentsOf: #require(oldDirectory)) == Data([1]))
            #expect(try Data(contentsOf: #require(newDirectory)) == Data([2]))

            try FileManager.default.moveItem(at: fixture.receipts, to: fixture.outer.appendingPathComponent("old-receipt"))
            try Data().write(to: fixture.receipts)
            rejects("engine capture-destination receipt failed") {
                _ = try Paths.withCapture(session: session, facts: facts, legacyTemp: fixture.native) { _, _ in
                    Issue.record("substituted receipt reached capture body")
                }
            }
            #expect(try fixture.rows().isEmpty)
        }
    }
}
