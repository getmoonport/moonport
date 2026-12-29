import Darwin
import Dispatch
import Foundation
import Testing
@testable import Moonport

enum BatteryEngineObservationFixture {
    typealias Object = [String: Any]

    static func sockets() throws -> (client: Int32, peer: Int32) {
        var pair = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw fault("socketpair") }
        var one: Int32 = 1
        guard setsockopt(pair[1], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            let error = fault("SO_NOSIGPIPE")
            pair.forEach { close($0) }
            throw error
        }
        return (pair[0], pair[1])
    }

    // The original path cases exercise local checks. This peer only echoes the framing.
    static func connectedDescriptor() throws -> Int32 {
        let pair = try sockets()
        DispatchQueue.global().async {
            defer { close(pair.peer) }
            do {
                while let bytes = try receive(pair.peer) {
                    try send(reply(to: parse(bytes)), to: pair.peer)
                }
            } catch {
                shutdown(pair.peer, SHUT_RDWR)
            }
        }
        return pair.client
    }

    static func receive(_ fd: Int32) throws -> Data? {
        var bytes = Data()
        while true {
            var byte: UInt8 = 0
            let count = recv(fd, &byte, 1, 0)
            if count == 0 && bytes.isEmpty { return nil }
            if count < 0 && errno == EINTR { continue }
            guard count == 1 else { throw fault("read test peer frame") }
            bytes.append(byte)
            if byte == 10 { return bytes }
        }
    }

    static func parse(_ bytes: Data) throws -> Object {
        guard bytes.last == 10, let object = try JSONSerialization.jsonObject(with: bytes) as? Object else {
            throw BatteryWorkerError("invalid test peer frame")
        }
        return object
    }

    static func encode(_ object: Object) throws -> Data {
        var bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        bytes.append(10)
        return bytes
    }

    static func reply(to request: Object, decision: String = "ack") throws -> Data {
        var reply = request
        reply.removeValue(forKey: "actual")
        reply["decision"] = decision
        return try encode(reply)
    }

    static func send(_ bytes: Data, to fd: Int32) throws {
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.send(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, 0)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw fault("write test peer frame") }
                offset += count
            }
        }
    }

    static func fault(_ operation: String) -> BatteryWorkerError {
        BatteryWorkerError("\(operation) failed (errno \(errno))")
    }
}

extension SerialTests {
    @Suite
    struct BatteryEngineObservationTests {
        typealias Wire = BatteryEngineObservationFixture
        typealias Object = Wire.Object
        typealias Paths = BatteryEnginePaths

        struct Reservation: Sendable {
            private let testFence: SnapshotTestFence
            let outer: URL
            let home: URL
            let temp: URL
            let out: URL
            let native: URL
            let reservation: URL
            let receipt: URL
            let worker: Bool
            let run = UUID().uuidString.lowercased()
            let launch = UUID().uuidString.lowercased()
            let digest = String(repeating: "b", count: 64)

            init(worker: Bool) throws {
                let ownedFence = try SnapshotTestFence()
                self.testFence = ownedFence
                let fence = ownedFence.path
                try #require(fence.hasPrefix("/private/tmp/") && fence.hasSuffix("/tmp"))
                let outer = URL(fileURLWithPath: fence, isDirectory: true)
                    .appendingPathComponent("observation-\(UUID().uuidString)", isDirectory: true)
                let root = outer.appendingPathComponent("root", isDirectory: true)
                self.outer = outer
                home = root.appendingPathComponent(worker ? "worker-home" : "control-home-3", isDirectory: true)
                temp = root.appendingPathComponent(worker ? "worker-temp" : "control-temp-3", isDirectory: true)
                out = root.appendingPathComponent(worker ? "worker" : "control-3", isDirectory: true)
                native = outer.appendingPathComponent("native", isDirectory: true)
                reservation = outer.appendingPathComponent("reservation.jsonl")
                receipt = outer.appendingPathComponent("receipts.jsonl")
                self.worker = worker
                do {
                    for url in [outer, root, home, temp, out, native] { try Self.mkdir(url) }
                    try Wire.encode([
                        "version": 1, "run": run, "launch": launch, "planSHA": digest,
                        "role": worker ? "worker" : "control",
                        "state": worker ? NSNull() as Any : BatteryWorkerPlan.raw,
                        "side": worker ? NSNull() as Any : "A",
                        "home": try Self.binding(home), "temp": try Self.binding(temp), "out": try Self.binding(out)
                    ]).write(to: reservation)
                    try Data().write(to: receipt)
                } catch {
                    try? FileManager.default.removeItem(at: outer)
                    throw error
                }
            }

            static func mkdir(_ url: URL) throws {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            }

            static func binding(_ url: URL) throws -> Object {
                var info = stat()
                guard lstat(url.path, &info) == 0 else { throw Wire.fault("lstat fixture directory") }
                return ["path": url.path, "device": Int64(info.st_dev), "inode": info.st_ino]
            }

            func facts(alias: Bool = false) -> Paths.Facts {
                var environment = ["CFFIXED_USER_HOME": home.path, "TMPDIR": temp.path,
                                   "MACDASH_SNAPSHOT_READINESS": "candidate"]
                var arguments: [String] = []
                if worker {
                    environment["MACDASH_LIVE"] = "1"
                    environment["MACDASH_BATTERY_WORKER"] = "draw-v1"
                } else {
                    let bundle = "/private/tmp/engine-observation.xctest"
                    environment["MACDASH_LIVE"] = "0"
                    environment["MACDASH_SNAPSHOTS"] = out.path
                    environment["MACDASH_SNAPSHOTS_ONLY"] = BatteryWorkerPlan.raw
                    arguments = ["swiftpm-testing-helper", "--test-bundle-path", bundle, "--skip-build", "--filter",
                                 "SnapshotTests", bundle, "--testing-library", "swift-testing"] + BatteryWorkerAdmission.pins
                }
                let apiHome = alias ? String(home.path.dropFirst("/private".count)) : home.path
                return .init(environment: environment, arguments: arguments, account: "/Users/test",
                             nsHome: apiHome, fileManagerHome: home.path, nativeTemp: native.path,
                             support: { [home.appendingPathComponent("Library/Application Support/Moonport")] })
            }

            func load(_ client: Int32, changing: (String, Int32, Int32) -> [String: String] = { marker, _, _ in
                ["MACDASH_ENGINE_PATHS": marker]
            }) throws -> Paths.Session {
                let reader = open(reservation.path, O_RDONLY)
                let writer = open(receipt.path, O_WRONLY | O_APPEND)
                defer { for fd in [reader, writer] where fd >= 0 && fcntl(fd, F_GETFD) == 0 { close(fd) } }
                try #require(reader > 2 && writer > 2)
                var environment = changing("v2:\(reader):\(writer):\(client)", reader, writer)
                environment["TMPDIR"] = temp.path
                let loaded = try Paths.Session.load(environment)
                let session = try #require(loaded)
                #expect(fcntl(reader, F_GETFD) == FD_CLOEXEC)
                #expect(fcntl(writer, F_GETFD) == FD_CLOEXEC)
                #expect(fcntl(client, F_GETFD) == FD_CLOEXEC)
                return session
            }

            func rows() throws -> [Object] {
                try Data(contentsOf: receipt).split(separator: 10).map { try Wire.parse(Data($0) + Data([10])) }
            }

            func cleanup() {
                defer { testFence.close() }
                try? FileManager.default.removeItem(at: outer)
            }
        }

        final class Peer: @unchecked Sendable {
            private let group = DispatchGroup()
            private let lock = NSLock()
            private var error: (any Error)?
            private let client: Int32
            private let responder: Int32
            private var transferred = false
            private var evidence: [(Int32, BatteryWorkerIdentity)] = []

            init(serve: @escaping @Sendable (Int32) throws -> Void) throws {
                let pair = try Wire.sockets()
                client = pair.client
                responder = pair.peer
                DispatchQueue.global().async(group: group) { [self] in
                    do {
                        try serve(pair.peer)
                    } catch {
                        lock.withLock { self.error = error }
                        shutdown(pair.peer, SHUT_RDWR)
                    }
                }
            }

            func load(_ fixture: Reservation) throws -> Paths.Session {
                let session = try fixture.load(client) { marker, reader, writer in
                    for fd in [reader, writer] {
                        var info = stat()
                        if fstat(fd, &info) == 0 { evidence.append((fd, BatteryWorkerIdentity(info))) }
                    }
                    return ["MACDASH_ENGINE_PATHS": marker]
                }
                transferred = true
                return session
            }

            // The responder requires EOF to prove the transferred endpoint was closed.
            func join() {
                if !transferred { close(client) }
                if group.wait(timeout: .now() + .seconds(5)) == .timedOut {
                    Issue.record("observer peer did not reach EOF during teardown")
                    shutdown(responder, SHUT_RDWR)
                    group.wait()
                }
                close(responder)
                for (fd, identity) in evidence {
                    var info = stat()
                    if fstat(fd, &info) == 0 && BatteryWorkerIdentity(info) == identity {
                        Issue.record("engine evidence descriptor was still open at teardown")
                    }
                }
                if let error = lock.withLock({ self.error }) { Issue.record("observer peer failed: \(error)") }
            }
        }

        // Read the append independently of the socket, from a separately opened descriptor.
        final class Requests {
            let fd: Int32
            let receipt: Int32
            let reservation: Reservation
            private var offset: off_t = 0
            private var index = 0
            private var sequence = 0

            init(_ fd: Int32, _ reservation: Reservation) throws {
                self.fd = fd
                self.reservation = reservation
                receipt = open(reservation.receipt.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                guard receipt >= 0 else { throw Wire.fault("open peer receipt") }
            }

            deinit { close(receipt) }

            func next(_ action: String, step: String = "appended", status: String = "ok") throws -> Object {
                guard let bytes = try Wire.receive(fd) else { throw BatteryWorkerError("expected \(action) before EOF") }
                let request = try Wire.parse(bytes)
                sequence += 1
                let next = index + 1
                try batteryWorkerRequire(Set(request.keys) == Set("version run launch planSHA pid seq index step action actual"
                    .split(separator: " ").map(String.init)), "observer request field set")
                try batteryWorkerRequire(request["version"] as? Int == 1 && request["run"] as? String == reservation.run
                                         && request["launch"] as? String == reservation.launch
                                         && request["planSHA"] as? String == reservation.digest && request["pid"] as? Int == Int(getpid())
                                         && request["seq"] as? Int == sequence && request["index"] as? Int == next
                                         && request["step"] as? String == step && request["action"] as? String == action,
                                         "observer request identity/order at \(sequence) \(step) \(action)")
                let actual = try requiredObject(request["actual"])
                if step == "appended" {
                    let row = try Wire.parse(readRow())
                    let result = try requiredObject(row["result"])
                    let requested = try Wire.encode(actual)
                    let recorded = try Wire.encode(requiredObject(row["actual"]))
                    try batteryWorkerRequire(row["action"] as? String == action && row["index"] as? Int == next
                                             && row["pid"] as? Int == Int(getpid()) && row["run"] as? String == reservation.run
                                             && row["launch"] as? String == reservation.launch
                                             && row["planSHA"] as? String == reservation.digest
                                             && requested == recorded && result["status"] as? String == status,
                                             "observer receipt/request mismatch at \(sequence) \(action)")
                    index = next
                }
                var byte: UInt8 = 0
                let amount = pread(receipt, &byte, 1, offset)
                try batteryWorkerRequire(amount == 0, "next receipt exists before observer acknowledgement")
                return request
            }

            func acknowledge(_ request: Object) throws { try Wire.send(Wire.reply(to: request), to: fd) }

            func expectEOF() throws {
                let next = try Wire.receive(fd)
                try batteryWorkerRequire(next == nil, "unexpected frame before observer EOF")
            }

            private func readRow() throws -> Data {
                var row = Data()
                while true {
                    var byte: UInt8 = 0
                    let amount = pread(receipt, &byte, 1, offset)
                    guard amount == 1 else { throw Wire.fault("read peer receipt row") }
                    offset += 1
                    row.append(byte)
                    if byte == 10 { return row }
                }
            }
        }

        static func requiredObject(_ value: Any?) throws -> Object {
            guard let value = value as? Object else { throw BatteryWorkerError("expected an object in observation test") }
            return value
        }

        final class Node {
            let descriptor: Int32
            let path: String
            let identity: BatteryWorkerIdentity
            private let parent: Node?
            private let leaf: String
            private let directory: Bool

            init(_ path: String, parent: Node? = nil, directory: Bool = true) throws {
                let leaf = URL(fileURLWithPath: path).lastPathComponent
                let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | (directory ? O_DIRECTORY : O_NONBLOCK)
                let descriptor: Int32
                if let parent {
                    try batteryWorkerRequire(path == parent.path + "/" + leaf, "peer path escaped its held parent")
                    descriptor = openat(parent.descriptor, leaf, flags)
                } else {
                    descriptor = open(path, flags)
                }
                guard descriptor >= 0 else { throw Wire.fault("open witness object \(path)") }
                var info = stat()
                guard fstat(descriptor, &info) == 0 else {
                    let error = Wire.fault("fstat witness object \(path)")
                    close(descriptor)
                    throw error
                }
                self.descriptor = descriptor
                self.path = path
                self.parent = parent
                self.leaf = leaf
                self.directory = directory
                identity = BatteryWorkerIdentity(info)
            }

            deinit { close(descriptor) }

            func verify(_ actual: Object, length: Int? = nil) throws {
                var fromName = stat()
                var fromFD = stat()
                let status = parent.map { fstatat($0.descriptor, leaf, &fromName, AT_SYMLINK_NOFOLLOW) }
                    ?? lstat(path, &fromName)
                let fdStatus = fstat(descriptor, &fromFD)
                let type = mode_t(directory ? S_IFDIR : S_IFREG)
                try batteryWorkerRequire(status == 0 && fdStatus == 0 && actual["path"] as? String == path
                                         && BatteryWorkerIdentity(fromName) == identity && BatteryWorkerIdentity(fromFD) == identity
                                         && actual["device"] as? Int64 == identity.device && actual["inode"] as? UInt64 == identity.inode
                                         && fromFD.st_mode & mode_t(S_IFMT) == type && fromFD.st_uid == geteuid(),
                                         "peer identity or type differs at \(path)")
                if directory {
                    try batteryWorkerRequire(fromFD.st_mode & 0o7777 == 0o700, "peer directory is not private at \(path)")
                } else if let length {
                    try batteryWorkerRequire(fromName.st_nlink == 1 && fromFD.st_nlink == 1
                                             && fromName.st_size == off_t(length) && fromFD.st_size == off_t(length)
                                             && actual["length"] as? Int == length, "peer file length or link count differs at \(path)")
                } else {
                    throw BatteryWorkerError("missing witness file length at \(path)")
                }
            }

            func absent(_ leaf: String) throws {
                var info = stat()
                let status = fstatat(descriptor, leaf, &info, AT_SYMLINK_NOFOLLOW)
                try batteryWorkerRequire(status == -1 && errno == ENOENT, "peer object still exists at \(path)/\(leaf)")
            }

            func entries(_ expected: [String]) throws {
                let entries = try FileManager.default.contentsOfDirectory(atPath: path)
                try batteryWorkerRequire(entries.sorted() == expected.sorted(), "unexpected peer directory contents at \(path)")
            }
        }

        struct Progress: Sendable {
            let events: [String: DispatchSemaphore]

            init(_ names: [String]) {
                events = Dictionary(uniqueKeysWithValues: names.map { ($0, DispatchSemaphore(value: 0)) })
            }

            func mark(_ event: String) { events[event]?.signal() }

            func holdBefore(_ event: String) throws {
                guard let signal = events[event], signal.wait(timeout: .now() + .milliseconds(25)) == .timedOut else {
                    throw BatteryWorkerError("producer reached \(event) before observer acknowledgement")
                }
            }
        }

        @MainActor
        func raw(_ fixture: Reservation, _ session: Paths.Session, facts: Paths.Facts, progress: Progress,
                 native: @escaping @MainActor () -> Void) throws -> SnapshotBattery.RawOwner<String> {
            let operations = SnapshotBattery.RawOperations<String>(
                temporaryDirectory: { native(); return fixture.native }, domain: { _ in nil },
                openSuite: { _ in .init(configure: { progress.mark("raw-use"); return "inert" }, remove: {}) },
                identity: { url in
                    var info = stat()
                    if lstat(url.path, &info) == -1 {
                        if errno == ENOENT { return nil }
                        throw Wire.fault("lstat Raw test directory")
                    }
                    return .init(type: info.st_mode & mode_t(S_IFMT), device: info.st_dev, inode: info.st_ino)
                },
                createDirectory: { try Reservation.mkdir($0) }, removeDirectory: { url in
                    progress.mark("raw-delete")
                    guard rmdir(url.path) == 0 else { throw Wire.fault("remove Raw test directory") }
                }
            )
            let adapted = try Paths.rawOperations(operations, session: session, facts: { facts })
            return SnapshotBattery.RawOwner(suffix: "\(getpid()).\(UUID().uuidString)", operations: adapted)
        }

        static func path(_ actual: Object) throws -> String {
            guard let path = actual["path"] as? String else { throw BatteryWorkerError("missing observed test path") }
            return path
        }

        static func witnessCapture(_ requests: Requests, _ temp: Node, _ progress: Progress, sample: Int?) throws {
            let destination = try requests.next("capture-destination")
            let actual = try requiredObject(destination["actual"])
            let binding = try requiredObject(actual["directory"])
            let directory = try Node(path(binding), parent: temp)
            let path = try path(actual)
            let leaf = URL(fileURLWithPath: path).lastPathComponent
            try batteryWorkerRequire(path == directory.path + "/" + leaf && leaf.hasPrefix("md-wincap-")
                                     && leaf.hasSuffix(".png") && actual["length"] is NSNull
                                     && actual["device"] is NSNull && actual["inode"] is NSNull, "invalid test capture leaf")
            try directory.verify(binding)
            try directory.absent(leaf)
            try directory.entries([])
            try progress.holdBefore("body-\(sample ?? 0)")
            try requests.acknowledge(destination)

            let file: Node?
            if let sample {
                let read = try requests.next("capture-read")
                let readFacts = try requiredObject(read["actual"])
                file = try Node(path, parent: directory, directory: false)
                try file?.verify(readFacts, length: 3)
                try progress.holdBefore("read-\(sample)")
                // Exercise a fragmented acknowledgment with the same LF frame.
                let reply = try Wire.reply(to: read)
                try Wire.send(Data(reply.dropLast()), to: requests.fd)
                try Wire.send(Data(reply.suffix(1)), to: requests.fd)
            } else {
                let bodyError = try requests.next("capture-body", status: "error")
                try directory.absent(leaf)
                try requests.acknowledge(bodyError)
                file = nil
            }

            let removing = try requests.next("capture-remove", step: "removing")
            let removalFacts = try requiredObject(removing["actual"])
            try directory.verify(requiredObject(removalFacts["directory"]))
            try directory.entries(file == nil ? [] : [leaf])
            if let file {
                try file.verify(removalFacts, length: 3)
            } else {
                try directory.absent(leaf)
                try batteryWorkerRequire(removalFacts["length"] is NSNull && removalFacts["inode"] is NSNull,
                                         "missing-window guard carried file facts")
            }
            try progress.holdBefore("remove-\(sample ?? 0)")
            try requests.acknowledge(removing)

            let removed = try requests.next("capture-remove")
            let beforeBytes = try Wire.encode(removalFacts)
            let afterBytes = try Wire.encode(requiredObject(removed["actual"]))
            try batteryWorkerRequire(beforeBytes == afterBytes, "capture removal proof changed after acknowledgement")
            try directory.absent(leaf)
            try temp.absent(URL(fileURLWithPath: directory.path).lastPathComponent)
            try requests.acknowledge(removed)
        }

        @MainActor
        @Test func observesTransientConsumerObjectsBeforeIndependentRelease() throws {
            for worker in [false, true] {
                let fixture = try Reservation(worker: worker)
                defer { fixture.cleanup() }
                let progress = Progress(["raw-use", "raw-delete", "body-0", "body-1", "body-2",
                                         "read-1", "read-2", "remove-0", "remove-1", "remove-2"])
                let peer = try Peer { fd in
                    let requests = try Requests(fd, fixture)
                    let home = try Node(fixture.home.path)
                    let temp = try Node(fixture.temp.path)
                    let output = try Node(fixture.out.path)
                    let validation = worker ? ["validate-home", "validate-temp"] : ["validate-control"]
                    for action in validation {
                        let request = try requests.next(action)
                        let actual = try Self.requiredObject(request["actual"])
                        let expectedHome = worker ? String(fixture.home.path.dropFirst("/private".count)) : fixture.home.path
                        var observedHome = try Self.requiredObject(actual["nsHome"])
                        try batteryWorkerRequire(observedHome["path"] as? String == expectedHome
                                                 && actual["output"] as? String == fixture.out.path
                                                 && actual["nativeTemp"] as? String == fixture.native.path, "wrong validation facts")
                        observedHome["path"] = fixture.home.path
                        try home.verify(observedHome)
                        try home.verify(Self.requiredObject(actual["fileManagerHome"]))
                        try temp.verify(Reservation.binding(fixture.temp))
                        try output.verify(Reservation.binding(fixture.out))
                        try requests.acknowledge(request)
                    }
                    let created = try requests.next("raw-create")
                    let actual = try Self.requiredObject(created["actual"])
                    let raw = try Node(Self.path(actual), parent: temp)
                    try raw.verify(actual)
                    try raw.entries([])
                    try progress.holdBefore("raw-use")
                    try requests.acknowledge(created)
                    for sample in 1...2 { try Self.witnessCapture(requests, temp, progress, sample: sample) }
                    if !worker { try Self.witnessCapture(requests, temp, progress, sample: nil) }
                    let removing = try requests.next("raw-remove", step: "removing")
                    try raw.verify(Self.requiredObject(removing["actual"]))
                    try raw.entries([])
                    try progress.holdBefore("raw-delete")
                    try requests.acknowledge(removing)
                    let removed = try requests.next("raw-remove")
                    let final = try Wire.encode(Self.requiredObject(removed["actual"]))
                    let original = try Wire.encode(actual)
                    try batteryWorkerRequire(final == original, "Raw removal identity changed")
                    try temp.absent(URL(fileURLWithPath: raw.path).lastPathComponent)
                    try temp.entries([])
                    try requests.acknowledge(removed)
                    try requests.expectEOF()
                }
                defer { peer.join() }
                let session = try peer.load(fixture)
                let facts = fixture.facts(alias: worker)
                if worker {
                    for action in ["validate-home", "validate-temp"] {
                        try session.verifyWorker(action, home: fixture.home.path, output: fixture.out.path,
                                                 launch: fixture.launch, digest: fixture.digest, facts: facts)
                    }
                } else {
                    try session.verifyControl(output: fixture.out.path, facts: facts)
                }
                var nativeCalls = 0
                let raw = try raw(fixture, session, facts: facts, progress: progress, native: { nativeCalls += 1 })
                try raw.acquire()
                var destinations: Set<String> = []
                let bytes = Data([1, 2, 3])
                for sample in 1...2 {
                    let captured = try Paths.withCapture(session: session, facts: facts, legacyTemp: {
                        nativeCalls += 1
                        return fixture.native
                    }()) { url, read in
                        progress.mark("body-\(sample)")
                        #expect(destinations.insert(url.path).inserted)
                        #expect(FileManager.default.fileExists(atPath: raw.directory.path))
                        try bytes.write(to: url, options: .withoutOverwriting)
                        let observed = try read()
                        progress.mark("read-\(sample)")
                        return observed
                    }
                    progress.mark("remove-\(sample)")
                    #expect(captured == bytes)
                }
                if !worker {
                    #expect(throws: WindowCaptureError.self) {
                        try Paths.withCapture(session: session, facts: facts, legacyTemp: fixture.native) { _, _ in
                            progress.mark("body-0")
                            throw WindowCaptureError(description: "screencapture -l 2147483647 exited 1: inert missing window")
                        } as Void
                    }
                    progress.mark("remove-0")
                }
                try raw.close()
                #expect(nativeCalls == 0 && destinations.count == 2)
                #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.native.path).isEmpty)
                #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.temp.path).isEmpty)
            }
        }

        @MainActor
        @Test func workerValidationSerializesPlanOutputAtAllStageBoundaries() throws {
            let fixture = try Reservation(worker: true)
            defer { fixture.cleanup() }
            let library = fixture.home.appendingPathComponent("Library", isDirectory: true)
            try Reservation.mkdir(library)
            try Reservation.mkdir(library.appendingPathComponent("Application Support", isDirectory: true))
            let peer = try Peer { fd in
                let requests = try Requests(fd, fixture)
                for _ in 0..<6 {
                    let frame = try requests.next("validate-home")
                    let actual = try Self.requiredObject(frame["actual"])
                    try batteryWorkerRequire(actual["output"] as? String == fixture.out.path, "worker validation receipt used stage output")
                    try requests.acknowledge(frame)
                }
                let rejected = try requests.next("validate-home", status: "error")
                let actual = try Self.requiredObject(rejected["actual"])
                try batteryWorkerRequire(actual["output"] as? String != fixture.out.path, "control did not substitute a stage")
                try requests.acknowledge(rejected)
                try requests.expectEOF()
            }
            defer { peer.join() }
            let session = try peer.load(fixture)
            let facts = fixture.facts()
            let generation = UUID().uuidString.lowercased()
            let attempt = try session.out.create(fixture.run).create(generation).create("1")
            var stages: [BatteryWorkerDirectory] = []
            for _ in 0..<3 {
                let item = UUID().uuidString.lowercased()
                let stage = try attempt.create(item)
                stages.append(stage)
                #expect(stage.path == fixture.out.path + "/\(fixture.run)/\(generation)/1/\(item)")
                for _ in 0..<2 {
                    try stage.verify()
                    try session.verifyWorker("validate-home", home: fixture.home.path, output: fixture.out.path,
                                             launch: fixture.launch, digest: fixture.digest, facts: facts)
                    try SnapshotContentInputs.validateProcess(home: fixture.home.path, account: facts.account,
                                                               output: URL(fileURLWithPath: stage.path),
                                                               fileManagerHome: URL(fileURLWithPath: facts.fileManagerHome),
                                                               support: facts.support(), environment: facts.environment,
                                                               arguments: facts.arguments)
                }
            }
            #expect(Set(stages.map(\.identity)).count == 3)
            let actuals = try fixture.rows().map { try Self.requiredObject($0["actual"]) }
            #expect(actuals.map { $0["output"] as? String } == Array(repeating: fixture.out.path, count: 6))
            let stage = try #require(stages.last)
            rejects("differs from reservation") {
                try session.verifyWorker("validate-home", home: fixture.home.path, output: stage.path,
                                         launch: fixture.launch, digest: fixture.digest, facts: facts)
            }
            #expect(try fixture.rows().count == 7)
        }

        @Test func rejectsStaleOverlappingAndNonSocketDescriptorsBeforeOperations() throws {
            let fixture = try Reservation(worker: true)
            defer { fixture.cleanup() }
            let pair = try Wire.sockets()
            defer { close(pair.client); close(pair.peer) }
            rejects("malformed engine path descriptor marker") {
                _ = try fixture.load(pair.client) { _, read, write in ["MACDASH_ENGINE_PATHS": "v1:\(read):\(write)"] }
            }
            rejects("malformed engine path descriptor marker") {
                _ = try fixture.load(pair.client) { _, read, write in ["MACDASH_ENGINE_PATHS": "v2:\(read):\(write):\(read)"] }
            }
            rejects("overlaps worker socket") {
                _ = try fixture.load(pair.client) { marker, _, _ in
                    ["MACDASH_ENGINE_PATHS": marker, "MACDASH_WORKER_FD": String(pair.client)]
                }
            }
            rejects("expected connected UNIX stream") {
                _ = try fixture.load(Int32.max)
            }
            let file = open(fixture.native.path, O_RDONLY | O_DIRECTORY)
            try #require(file > 2)
            defer { close(file) }
            rejects("expected connected UNIX stream") { _ = try fixture.load(file) }
            let unbound = socket(AF_UNIX, SOCK_STREAM, 0)
            try #require(unbound > 2)
            defer { close(unbound) }
            rejects("expected connected UNIX stream") { _ = try fixture.load(unbound) }
            #expect(try fixture.rows().isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.temp.path).isEmpty)
        }

        enum BadReply: String, CaseIterable, Sendable {
            case wrongChannel, wrongIdentity, staleSequence, staleIndex, duplicateKey, duplicateReply, reject, eof, silence

            var reason: String {
                switch self {
                case .wrongChannel: "missing or unknown JSON keys"
                case .wrongIdentity: "reply differs at launch"
                case .staleSequence: "reply differs at seq"
                case .staleIndex: "reply differs at index"
                case .duplicateKey: "duplicate or malformed JSON key"
                case .duplicateReply: "duplicate"
                case .reject: "did not acknowledge removing capture-remove"
                case .eof: "reply EOF"
                case .silence: "five seconds"
                }
            }

            func send(to fd: Int32, request: Object) throws {
                var reply = request
                reply.removeValue(forKey: "actual")
                reply["decision"] = "ack"
                switch self {
                case .wrongChannel:
                    reply["kind"] = "observed"
                case .wrongIdentity:
                    reply["launch"] = UUID().uuidString.lowercased()
                case .staleSequence:
                    reply["seq"] = (request["seq"] as? Int ?? 0) - 1
                case .staleIndex:
                    reply["index"] = (request["index"] as? Int ?? 0) - 1
                case .duplicateKey:
                    let bytes = try Wire.encode(reply)
                    try Wire.send(Data("{\"decision\":\"ack\",".utf8) + Data(bytes.dropFirst()), to: fd)
                    return
                case .duplicateReply:
                    let bytes = try Wire.encode(reply)
                    try Wire.send(bytes + bytes, to: fd)
                    return
                case .reject:
                    reply["decision"] = "reject"
                case .eof, .silence:
                    let bytes = try Wire.encode(reply)
                    try Wire.send(Data(bytes.dropLast()), to: fd)
                    if self == .eof { shutdown(fd, SHUT_WR) }
                    return
                }
                try Wire.send(Wire.encode(reply), to: fd)
            }
        }

        @Test(arguments: BadReply.allCases)
        func rejectsBadReplyBeforeCaptureDeletion(_ mode: BadReply) throws {
            let fixture = try Reservation(worker: false)
            defer { fixture.cleanup() }
            let payload = Data([6, 7, 8])
            let peer = try Peer { fd in
                let requests = try Requests(fd, fixture)
                let destination = try requests.next("capture-destination")
                try requests.acknowledge(destination)
                let failed = try requests.next("capture-body", status: "error")
                try requests.acknowledge(failed)
                let removal = try requests.next("capture-remove", step: "removing")
                let actual = try Self.requiredObject(removal["actual"])
                let directoryFacts = try Self.requiredObject(actual["directory"])
                let temp = try Node(fixture.temp.path)
                let directory = try Node(Self.path(directoryFacts), parent: temp)
                let file = try Node(Self.path(actual), parent: directory, directory: false)
                try file.verify(actual, length: payload.count)
                try mode.send(to: fd, request: removal)
                try requests.expectEOF()
                try file.verify(actual, length: payload.count)
            }
            defer { peer.join() }
            let session = try peer.load(fixture)
            var destination: URL?
            rejects("inert capture failure; engine observer failed", also: mode.reason) {
                try Paths.withCapture(session: session, facts: fixture.facts(), legacyTemp: {
                    Issue.record("failed exchange fell back to native temp")
                    return fixture.native
                }()) { url, _ in
                    destination = url
                    try payload.write(to: url, options: .withoutOverwriting)
                    throw BatteryWorkerError("inert capture failure")
                } as Void
            }
            let url = try #require(destination)
            #expect(try Data(contentsOf: url) == payload)
            let rows = try fixture.rows()
            #expect(rows.compactMap { $0["action"] as? String } == ["capture-destination", "capture-body", "capture-remove"])
            let errors = try rows.dropFirst().compactMap { try Self.requiredObject($0["result"])["error"] as? String }
            #expect(errors.first == "inert capture failure")
            #expect(errors.last?.contains(mode.reason) == true)
            rejects(mode.reason) { try session.observer.beforeRemoval("capture-remove", actual: [:]) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.native.path).isEmpty)
        }

        @Test func rejectsPrematureReplyBeforeCaptureBody() throws {
            let fixture = try Reservation(worker: false)
            defer { fixture.cleanup() }
            let ready = DispatchSemaphore(value: 0)
            let peer = try Peer { fd in
                defer { ready.signal() }
                try Wire.send(Data("{}\n".utf8), to: fd)
                ready.signal()
                let requests = try Requests(fd, fixture)
                try requests.expectEOF()
            }
            defer { peer.join() }
            #expect(ready.wait(timeout: .now() + .seconds(5)) == .success)
            let session = try peer.load(fixture)
            rejects("premature, duplicate or unreadable engine observer reply") {
                _ = try Paths.withCapture(session: session, facts: fixture.facts(), legacyTemp: fixture.native) { _, _ in
                    Issue.record("premature reply reached capture body")
                }
            }
            let rows = try fixture.rows()
            #expect(rows.compactMap { $0["action"] as? String } == ["capture-destination"])
            #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.temp.path).count == 1)
            #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.native.path).isEmpty)
        }

        @MainActor
        @Test func rejectedRawCreationWithholdsRollbackAndPreservesReceipt() throws {
            let fixture = try Reservation(worker: true)
            defer { fixture.cleanup() }
            let peer = try Peer { fd in
                let requests = try Requests(fd, fixture)
                let created = try requests.next("raw-create")
                let actual = try Self.requiredObject(created["actual"])
                let temp = try Node(fixture.temp.path)
                let node = try Node(Self.path(actual), parent: temp)
                try node.verify(actual)
                try Wire.send(Wire.reply(to: created, decision: "reject"), to: fd)
                try requests.expectEOF()
                try node.verify(actual)
            }
            defer { peer.join() }
            let session = try peer.load(fixture)
            let owner = try raw(fixture, session, facts: fixture.facts(), progress: Progress([]), native: {
                Issue.record("rejected Raw creation used native temp")
            })
            rejects("engine raw-create receipt failed", also: "did not acknowledge appended raw-create") { try owner.acquire() }
            try owner.close()
            #expect(FileManager.default.fileExists(atPath: owner.directory.path))
            #expect(try fixture.rows().compactMap { $0["action"] as? String } == ["raw-create"])
        }

        @MainActor
        @Test func revalidatesRawAndCaptureAfterIndependentRemovalAcknowledgement() throws {
            for rawSwap in [false, true] {
                let fixture = try Reservation(worker: rawSwap)
                defer { fixture.cleanup() }
                let payload = Data([1, 5, 9])
                let peer = try Peer { fd in
                    let requests = try Requests(fd, fixture)
                    let temp = try Node(fixture.temp.path)
                    if rawSwap {
                        try requests.acknowledge(requests.next("raw-create"))
                    } else {
                        try requests.acknowledge(requests.next("capture-destination"))
                        try requests.acknowledge(requests.next("capture-read"))
                    }
                    let action = rawSwap ? "raw-remove" : "capture-remove"
                    let frame = try requests.next(action, step: "removing")
                    let actual = try Self.requiredObject(frame["actual"])
                    let binding = rawSwap ? actual : try Self.requiredObject(actual["directory"])
                    let original = try Node(Self.path(binding), parent: temp)
                    try original.verify(binding)
                    if !rawSwap {
                        try Node(Self.path(actual), parent: original, directory: false).verify(actual, length: payload.count)
                    }
                    let before = URL(fileURLWithPath: original.path, isDirectory: true)
                    let moved = fixture.temp.appendingPathComponent("retained-original", isDirectory: true)
                    try FileManager.default.moveItem(at: before, to: moved)
                    try Reservation.mkdir(before)
                    if !rawSwap {
                        let leaf = URL(fileURLWithPath: try Self.path(actual)).lastPathComponent
                        try payload.write(to: before.appendingPathComponent(leaf), options: .withoutOverwriting)
                    }
                    try requests.acknowledge(frame)
                    try requests.acknowledge(requests.next(action, status: "error"))
                    try requests.expectEOF()
                    let after = try Node(before.path, parent: temp)
                    let retained = try Node(moved.path, parent: temp)
                    try batteryWorkerRequire(after.identity != original.identity && retained.identity == original.identity,
                                             "removal failed to retain both witness objects")
                }
                defer { peer.join() }
                let session = try peer.load(fixture)
                if rawSwap {
                    let progress = Progress(["raw-delete"])
                    let owner = try raw(fixture, session, facts: fixture.facts(), progress: progress, native: {
                        Issue.record("replacement Raw test used native temp")
                    })
                    try owner.acquire()
                    rejects("replaced directory") { try owner.close() }
                    try progress.holdBefore("raw-delete")
                } else {
                    rejects("replaced directory") {
                        try Paths.withCapture(session: session, facts: fixture.facts(), legacyTemp: fixture.native) { url, read in
                            try payload.write(to: url, options: .withoutOverwriting)
                            #expect(try read() == payload)
                        }
                    }
                }
                #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.temp.path).count == 2)
                let last = try #require(fixture.rows().last)
                #expect(try Self.requiredObject(last["result"])["status"] as? String == "error")
            }
        }

        func rejects(_ reason: String, also: String? = nil, _ work: () throws -> Void) {
            do {
                try work()
                Issue.record("expected failure containing \(reason)")
            } catch {
                let message = String(describing: error)
                #expect(message.contains(reason))
                if let also { #expect(message.contains(also)) }
            }
        }
    }
}
