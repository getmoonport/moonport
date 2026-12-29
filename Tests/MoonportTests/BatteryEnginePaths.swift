import CoreFoundation
import Darwin
import Foundation
@testable import Moonport

enum BatteryEnginePaths {
    typealias Object = BatteryWorkerJSON.Object

    struct Facts {
        let environment: [String: String]
        let arguments: [String]
        let account: String
        let nsHome: String
        let fileManagerHome: String
        let nativeTemp: String
        let support: () -> [URL]

        static func current() -> Self {
            Self(environment: ProcessInfo.processInfo.environment, arguments: CommandLine.arguments,
                 account: getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? "",
                 nsHome: NSHomeDirectory(), fileManagerHome: FileManager.default.homeDirectoryForCurrentUser.path,
                 nativeTemp: FileManager.default.temporaryDirectory.path,
                 support: { [AppInfo.supportFolderURL, AppInfo.legacySupportFolderURL] })
        }
    }

    private static let active = Result { try Session.load(ProcessInfo.processInfo.environment) }

    @MainActor static func familyTemp(run: String) throws -> BatteryWorkerDirectory {
        let session = try required(active.get())
        try SnapshotFamilyEvidence.requireRun(run, reservation: session.reservation)
        try session.reservation.temp.verify(session.temp)
        return session.temp
    }

    static func verifyWorkerHome(home: String, output: String, launch: String, digest: String) throws {
        try required(active.get()).verifyWorker("validate-home", home: home, output: output,
                                               launch: launch, digest: digest, facts: .current())
    }

    static func verifyWorkerTemp(home: String, output: String, launch: String, digest: String) throws {
        try required(active.get()).verifyWorker("validate-temp", home: home, output: output,
                                               launch: launch, digest: digest, facts: .current())
    }

    static func verifyControlIfPresent(output: URL) throws {
        guard let session = try active.get() else { return }
        try session.verifyControl(output: output.path, facts: .current())
    }

    static func required(_ session: Session?) throws -> Session {
        guard let session else { throw BatteryWorkerError("missing engine path reservation for worker draw") }
        return session
    }

    static func withCapture<T>(_ body: (URL, () throws -> Data?) throws -> T) throws -> T {
        let session = try active.get()
        return try withCapture(session: session, facts: Facts.current(),
                               legacyTemp: FileManager.default.temporaryDirectory, body)
    }

    @MainActor
    static func rawOperations<Settings>(_ operations: SnapshotBattery.RawOperations<Settings>) throws
        -> SnapshotBattery.RawOperations<Settings> {
        try rawOperations(operations, session: active.get(), facts: Facts.current)
    }

    struct Binding {
        let path: String
        let device: Int64
        let inode: UInt64

        init(_ value: Any?) throws {
            guard let object = value as? Object else { throw BatteryWorkerError("expected engine directory binding") }
            try BatteryWorkerJSON.fields(object, "path device inode")
            guard let path = object["path"] as? String, let device = BatteryWorkerJSON.integer(object["device"]),
                  let number = object["inode"] as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID(),
                  let inode = UInt64(number.stringValue), inode > 0 else {
                throw BatteryWorkerError("invalid engine directory binding")
            }
            _ = try components(path)
            self.path = path
            self.device = Int64(device)
            self.inode = inode
        }

        func open(in root: BatteryWorkerDirectory) throws -> BatteryWorkerDirectory {
            let dir = try BatteryWorkerDirectory(path: path, parent: root, child: leaf(path))
            try verify(dir)
            return dir
        }

        func verify(_ directory: BatteryWorkerDirectory) throws {
            try directory.verify()
            let info = try descriptorStat(directory.descriptor, path)
            try batteryWorkerRequire(directory.identity.device == device && directory.identity.inode == inode
                                     && BatteryWorkerIdentity(info) == directory.identity
                                     && info.st_uid == geteuid() && info.st_mode & 0o7777 == 0o700,
                                     "replaced or nonprivate engine directory \(path)")
        }
    }

    struct Reservation {
        enum Role: String { case control, worker }

        let record: Object
        let launch: String
        let planSHA: String
        let role: Role
        let state: String?
        let home: Binding
        let temp: Binding
        let out: Binding

        init(_ record: Object, root: String) throws {
            try BatteryWorkerJSON.fields(record, "version run launch planSHA role state side home temp out")
            guard BatteryWorkerJSON.integer(record["version"]) == 1,
                  let run = record["run"] as? String, BatteryWorkerJSON.uuid(run),
                  let launch = record["launch"] as? String, BatteryWorkerJSON.uuid(launch), launch != run,
                  let planSHA = record["planSHA"] as? String, BatteryWorkerJSON.sha(planSHA),
                  let roleText = record["role"] as? String, let role = Role(rawValue: roleText) else {
                throw BatteryWorkerError("invalid engine path reservation envelope")
            }
            let state = record["state"] as? String
            let names: [String]
            switch role {
            case .worker:
                try batteryWorkerRequire(record["state"] is NSNull && record["side"] is NSNull,
                                         "worker reservation cannot identify a control")
                names = ["worker-home", "worker-temp", "worker"]
            case .control:
                guard let state, let side = record["side"] as? String,
                      let slot = BatteryWorkerPlan.controls.firstIndex(where: { $0 == (state, side) }) else {
                    throw BatteryWorkerError("invalid reserved engine control")
                }
                let number = slot + 1
                names = ["control-home-\(number)", "control-temp-\(number)", "control-\(number)"]
            }
            let home = try Binding(record["home"])
            let temp = try Binding(record["temp"])
            let out = try Binding(record["out"])
            let bindings = [home, temp, out]
            try batteryWorkerRequire(bindings.map(\.path) == names.map { root + "/" + $0 },
                                     "noncanonical, reused or overlapping engine reservation leaves")
            self.record = record
            self.launch = launch
            self.planSHA = planSHA
            self.role = role
            self.state = state
            self.home = home
            self.temp = temp
            self.out = out
        }
    }

    final class EvidenceFile {
        let descriptor: Int32
        let path: String
        let identity: BatteryWorkerIdentity
        private let parent: BatteryWorkerDirectory
        private let mode: Int32

        init(_ descriptor: Int32, mode: Int32, root: String) throws {
            let flags = fcntl(descriptor, F_GETFL)
            let descriptorFlags = fcntl(descriptor, F_GETFD)
            try batteryWorkerRequire(flags >= 0 && descriptorFlags >= 0
                                     && flags & (O_ACCMODE | O_APPEND) == mode,
                                     "wrong engine evidence descriptor access mode")
            let info = try descriptorStat(descriptor, "engine evidence")
            try batteryWorkerRequire(isSingleFile(info), "engine evidence descriptor is not a single-link ordinary file")
            let path = try descriptorPath(descriptor)
            try batteryWorkerRequire(!contains(root, path), "engine evidence descriptor is inside ROOT")
            let parent = try directoryChain(parentPath(path))
            let bound = try parent.entry(leaf(path))
            try batteryWorkerRequire(isSingleFile(bound) && BatteryWorkerIdentity(bound) == BatteryWorkerIdentity(info),
                                     "replaced engine evidence binding")
            try batteryWorkerRequire(fcntl(descriptor, F_SETFD, descriptorFlags | FD_CLOEXEC) == 0,
                                     "cannot seal engine evidence descriptor against exec")
            self.descriptor = descriptor
            self.path = path
            self.identity = BatteryWorkerIdentity(info)
            self.parent = parent
            self.mode = mode
        }

        deinit { close(descriptor) }

        func verify() throws -> stat {
            let info = try descriptorStat(descriptor, path)
            let bound = try parent.entry(leaf(path))
            let flags = fcntl(descriptor, F_GETFL)
            let descriptorFlags = fcntl(descriptor, F_GETFD)
            try batteryWorkerRequire(isSingleFile(info) && isSingleFile(bound)
                                     && BatteryWorkerIdentity(info) == identity && BatteryWorkerIdentity(bound) == identity
                                     && tryDescriptorPathMatches(), "replaced engine evidence file \(path)")
            try batteryWorkerRequire(flags >= 0 && flags & (O_ACCMODE | O_APPEND) == mode
                                     && descriptorFlags >= 0 && descriptorFlags & FD_CLOEXEC != 0,
                                     "changed engine evidence descriptor flags at \(path)")
            return info
        }

        private func tryDescriptorPathMatches() -> Bool { (try? descriptorPath(descriptor)) == path }

        func reservationBytes() throws -> Data {
            let length = try verify().st_size
            guard length > 0 && length < Int.max else { throw BatteryWorkerError("invalid engine reservation size") }
            var data = Data(count: Int(length))
            let amount = data.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress!, $0.count, 0) }
            let finalLength = try verify().st_size
            try batteryWorkerRequire(amount == data.count && finalLength == length,
                                     "short read or changed engine reservation")
            return data
        }
    }

    // Directory descriptors are immutable. The receipt index and append are serialized together.
    final class Session: @unchecked Sendable {
        let reservation: Reservation
        let home: BatteryWorkerDirectory
        let temp: BatteryWorkerDirectory
        let out: BatteryWorkerDirectory
        private let input: EvidenceFile
        private let frozenReservation: Data
        private let receipts: EvidenceFile
        let observer = BatteryEngineObservation()
        private let lock = NSLock()
        private var index = 0
        private var receiptFailure: String?

        static func load(_ environment: [String: String]) throws -> Session? {
            guard let marker = environment["MACDASH_ENGINE_PATHS"] else { return nil }
            let fields = marker.split(separator: ":", omittingEmptySubsequences: false)
            func descriptor(_ field: Substring) -> Int32? {
                guard let fd = Int32(field), fd > 2, String(fd) == field else { return nil }
                return fd
            }
            guard fields.count == 4, fields[0] == "v2", let read = descriptor(fields[1]),
                  let write = descriptor(fields[2]), let observe = descriptor(fields[3]),
                  read != write, read != observe, write != observe,
                  let tmp = environment["TMPDIR"] else { throw BatteryWorkerError("malformed engine path descriptor marker") }
            let worker = environment["MACDASH_WORKER_FD"].flatMap(Int32.init)
            try batteryWorkerRequire(read != worker && write != worker && observe != worker, "engine evidence descriptor overlaps worker socket")
            _ = try components(tmp)
            let session = try Session(read: read, write: write, root: parentPath(tmp))
            try session.observer.connect(descriptor: observe, reservation: session.reservation.record)
            if let worker {
                let flags = fcntl(worker, F_GETFD)
                let info = try descriptorStat(worker, "engine worker socket")
                try batteryWorkerRequire(worker > 2 && flags >= 0 && fileType(info) == S_IFSOCK
                                         && fcntl(worker, F_SETFD, flags | FD_CLOEXEC) == 0,
                                         "cannot seal engine worker socket against exec")
            }
            return session
        }

        private init(read: Int32, write: Int32, root: String) throws {
            let rootDirectory = try directoryChain(root)
            let input = try EvidenceFile(read, mode: O_RDONLY, root: root)
            let receipts = try EvidenceFile(write, mode: O_WRONLY | O_APPEND, root: root)
            let receiptInfo = try receipts.verify()
            try batteryWorkerRequire(input.identity != receipts.identity && receiptInfo.st_size == 0,
                                     "shared or nonempty engine receipt file")
            let bytes = try input.reservationBytes()
            let reservation = try Reservation(BatteryWorkerJSON.object(bytes), root: root)
            home = try reservation.home.open(in: rootDirectory)
            temp = try reservation.temp.open(in: rootDirectory)
            out = try reservation.out.open(in: rootDirectory)
            try batteryWorkerRequire(Set([home.identity, temp.identity, out.identity]).count == 3,
                                     "engine reservation leaves share a directory identity")
            self.input = input
            self.frozenReservation = bytes
            self.receipts = receipts
            self.reservation = reservation
        }

        func record(_ action: String, actual: Object, error: Error? = nil) throws {
            try lock.withLock {
                if let receiptFailure { throw BatteryWorkerError(receiptFailure) }
                do {
                    let before = try receipts.verify().st_size
                    var row = reservation.record
                    row["pid"] = getpid()
                    row["index"] = index + 1
                    row["action"] = action
                    row["actual"] = actual
                    row["result"] = ["status": error == nil ? "ok" : "error",
                                     "error": error.map { String(describing: $0) as Any } ?? NSNull()]
                    let bytes = try BatteryWorkerJSON.frame(row)
                    let amount = bytes.withUnsafeBytes { Darwin.write(receipts.descriptor, $0.baseAddress!, $0.count) }
                    let after = try receipts.verify().st_size
                    try batteryWorkerRequire(amount == bytes.count && after - before == amount,
                                             "short, failed or concurrent engine receipt write")
                    index += 1
                    try observer.appended(row)
                } catch {
                    let failure = "engine \(action) receipt failed: \(error)"
                    receiptFailure = failure
                    throw BatteryWorkerError(failure)
                }
            }
        }

        func verifyWorker(_ action: String, home: String, output: String, launch: String, digest: String,
                          facts: Facts) throws {
            try validate(action, output: output, facts: facts) {
                try batteryWorkerRequire(reservation.role == .worker && home == self.home.path
                                         && launch == reservation.launch && digest == reservation.planSHA,
                                         "worker draw differs from its engine path reservation")
            }
        }

        func verifyControl(output: String, facts: Facts) throws {
            try validate("validate-control", output: output, facts: facts) {
                try batteryWorkerRequire(reservation.role == .control, "expected an engine control reservation")
            }
        }

        private func validate(_ action: String, output: String, facts: Facts, bind: () throws -> Void) throws {
            var actual = validationFacts(output: output, facts: facts)
            do {
                try verify(output: output, facts: facts, actual: &actual)
                try bind()
            } catch {
                try reportError(action, actual: actual, error: error)
            }
            try record(action, actual: actual)
        }

        func reportError(_ action: String, actual: Object, error: Error) throws -> Never {
            do { try record(action, actual: actual, error: error) } catch let receipt {
                throw BatteryWorkerError("\(error); \(receipt)")
            }
            throw error
        }

        func verifyUse(_ facts: Facts) throws {
            let output = facts.environment["MACDASH_SNAPSHOTS"] ?? out.path
            var actual = validationFacts(output: output, facts: facts)
            try verify(output: output, facts: facts, actual: &actual)
        }

        private func validationFacts(output: String, facts: Facts) -> Object {
            ["fixedHome": facts.environment["CFFIXED_USER_HOME"].map { $0 as Any } ?? NSNull(),
             "nsHome": observed(facts.nsHome, nil), "fileManagerHome": observed(facts.fileManagerHome, nil),
             "environmentTemp": facts.environment["TMPDIR"].map { $0 as Any } ?? NSNull(),
             "nativeTemp": facts.nativeTemp, "output": output]
        }

        private func verify(output: String, facts: Facts, actual: inout Object) throws {
            let environment = facts.environment
            let bytes = try input.reservationBytes()
            try batteryWorkerRequire(bytes == frozenReservation, "engine path reservation bytes changed after admission")
            _ = try receipts.verify()
            try reservation.home.verify(home)
            try reservation.temp.verify(temp)
            try reservation.out.verify(out)
            try batteryWorkerRequire(output == out.path && environment["CFFIXED_USER_HOME"] == home.path
                                     && environment["TMPDIR"] == temp.path,
                                     "engine home, output or temporary path differs from reservation")
            actual["nsHome"] = try observeHome(facts.nsHome)
            actual["fileManagerHome"] = try observeHome(facts.fileManagerHome)
            let account = facts.account.hasPrefix("/tmp/") ? "/private" + facts.account : facts.account
            try batteryWorkerRequire(account.hasPrefix("/") && !contains(home.path, account)
                                     && !contains(account, home.path), "unsafe engine account home")
            try batteryWorkerRequire(["MACDASH_FIXTURE_IPHONE", "MACDASH_FIXTURE_REQUEST", "MACDASH_FIXTURE_IPSW"]
                .allSatisfy { environment[$0] == nil } && !facts.arguments.contains { $0.hasPrefix("-fixture") },
                "snapshot fixture overrides must be absent")
            for url in facts.support() { try requireSupportAbsent(url.path) }
            try batteryWorkerRequire(environment["MACDASH_SNAPSHOT_READINESS"] == "candidate",
                                     "engine paths require candidate readiness")
            switch reservation.role {
            case .worker:
                try batteryWorkerRequire(environment["MACDASH_LIVE"] == "1"
                                         && environment["MACDASH_BATTERY_WORKER"] == "draw-v1"
                                         && environment["MACDASH_SNAPSHOTS"] == nil && environment["MACDASH_SNAPSHOTS_ONLY"] == nil,
                                         "engine worker environment differs from draw admission")
            case .control:
                let args = facts.arguments
                let bundle = args.count > 2 ? args[2] : ""
                let expected = ["swiftpm-testing-helper", "--test-bundle-path", bundle, "--skip-build", "--filter",
                                "SnapshotTests", bundle, "--testing-library", "swift-testing"] + BatteryWorkerAdmission.pins
                try batteryWorkerRequire(environment["MACDASH_LIVE"] == "0"
                                         && environment["MACDASH_SNAPSHOTS"] == out.path
                                         && environment["MACDASH_SNAPSHOTS_ONLY"] == reservation.state
                                         && !environment.keys.contains { $0.hasPrefix("MACDASH_WORKER_") }
                                         && environment["MACDASH_BATTERY_WORKER"] == nil && bundle.hasPrefix("/") && args == expected,
                                         "engine control differs from exact candidate singleton")
            }
        }

        private func observeHome(_ path: String) throws -> Object {
            let alias = String(home.path.dropFirst("/private".count))
            if path == alias {
                try verifySystemAlias()
                let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { throw posix("open observed home \(path)") }
                defer { close(fd) }
                let info = try descriptorStat(fd, path)
                let canonical = try descriptorPath(fd)
                try batteryWorkerRequire(canonical == home.path && BatteryWorkerIdentity(info) == home.identity,
                                         "observed home alias identifies a different directory")
            } else {
                try batteryWorkerRequire(path == home.path, "observed home is outside the exact reservation")
            }
            try home.verify()
            return observed(path, home.identity)
        }

        private func requireSupportAbsent(_ path: String) throws {
            var canonical = path
            if path.hasPrefix("/tmp/") {
                try verifySystemAlias()
                canonical = "/private" + path
            }
            let parts = try components(canonical)
            try batteryWorkerRequire(canonical.hasPrefix(home.path + "/"),
                                     "snapshot support path is outside disposable home: \(path)")
            var directory = home
            let relative = parts.dropFirst(home.path.split(separator: "/").count)
            for (index, name) in relative.enumerated() {
                guard try lookup(directory, name) != nil else { return }
                try batteryWorkerRequire(index + 1 < relative.count, "snapshot support path is present: \(path)")
                directory = try BatteryWorkerDirectory(path: directory.path + "/" + name, parent: directory, child: name)
            }
        }
    }

    private static func components(_ path: String) throws -> [String] {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/private/tmp/"), !path.utf8.contains(0),
              parts.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw BatteryWorkerError("noncanonical engine path \(path)")
        }
        return parts.dropFirst().map(String.init)
    }

    private static func directoryChain(_ path: String) throws -> BatteryWorkerDirectory {
        let names = path == "/private/tmp" ? ["private", "tmp"] : try components(path)
        var directory = try BatteryWorkerDirectory(path: "/")
        for name in names {
            let child = (directory.path == "/" ? "" : directory.path) + "/" + name
            directory = try BatteryWorkerDirectory(path: child, parent: directory, child: name)
        }
        return directory
    }

    private static func contains(_ base: String, _ path: String) -> Bool {
        path == base || path.hasPrefix(base == "/" ? "/" : base + "/")
    }

    private static func verifySystemAlias() throws {
        let system = try directoryChain("/private/tmp")
        var link = stat()
        var target = stat()
        try batteryWorkerRequire(lstat("/tmp", &link) == 0 && fileType(link) == S_IFLNK
                                 && stat("/tmp", &target) == 0 && BatteryWorkerIdentity(target) == system.identity,
                                 "unproved system /tmp alias")
    }

    private static func parentPath(_ path: String) -> String { String(path.prefix(upTo: path.lastIndex(of: "/")!)) }
    private static func leaf(_ path: String) -> String { String(path.suffix(from: path.index(after: path.lastIndex(of: "/")!))) }

    private static func fileType(_ info: stat) -> mode_t { info.st_mode & mode_t(S_IFMT) }
    private static func isSingleFile(_ info: stat) -> Bool { fileType(info) == S_IFREG && info.st_nlink == 1 }

    private static func posix(_ operation: String) -> BatteryWorkerError {
        let code = errno
        return BatteryWorkerError("\(operation): errno \(code) (\(String(cString: strerror(code))))")
    }

    private static func descriptorPath(_ fd: Int32) throws -> String {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &path) == 0 else { throw posix("F_GETPATH engine descriptor \(fd)") }
        return String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    private static func descriptorStat(_ fd: Int32, _ path: String) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posix("fstat \(path)") }
        return info
    }

    private static func lookup(_ directory: BatteryWorkerDirectory, _ name: String) throws -> stat? {
        try directory.verify()
        var info = stat()
        if fstatat(directory.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return info }
        if errno == ENOENT { return nil }
        throw posix("fstatat \(directory.path)/\(name)")
    }

    private static func observed(_ path: String, _ identity: BatteryWorkerIdentity?) -> Object {
        ["path": path, "device": identity.map { $0.device as Any } ?? NSNull(),
         "inode": identity.map { $0.inode as Any } ?? NSNull()]
    }
}

extension BatteryEnginePaths {
    @MainActor
    static func rawOperations<Settings>(_ operations: SnapshotBattery.RawOperations<Settings>, session: Session?,
                                        facts: @escaping () -> Facts) throws -> SnapshotBattery.RawOperations<Settings> {
        guard let session else { return operations }
        try session.verifyUse(facts())
        let use = RawDirectory(session: session, facts: facts)
        return .init(temporaryDirectory: { URL(fileURLWithPath: session.temp.path, isDirectory: true) },
                     domain: operations.domain, openSuite: operations.openSuite,
                     identity: { try use.identity($0, using: operations.identity) },
                     createDirectory: { try use.create($0, using: operations.createDirectory, remove: operations.removeDirectory) },
                     removeDirectory: { try use.remove($0, using: operations.removeDirectory) })
    }

    @MainActor
    private final class RawDirectory {
        let session: Session
        let facts: () -> Facts
        var owned: BatteryWorkerDirectory?

        init(session: Session, facts: @escaping () -> Facts) {
            self.session = session
            self.facts = facts
        }

        private func verify(_ url: URL) throws -> String {
            try session.verifyUse(facts())
            let name = url.lastPathComponent
            let prefix = "md-snap-batraw-\(getpid())."
            let suffix = String(name.dropFirst(prefix.count))
            try batteryWorkerRequire(url.path == session.temp.path + "/" + name && name.hasPrefix(prefix)
                                     && UUID(uuidString: suffix)?.uuidString == suffix,
                                     "unsafe Raw directory destination \(url.path)")
            try owned?.verify()
            return name
        }

        func identity(_ url: URL, using identify: (URL) throws -> SnapshotBattery.DirectoryIdentity?) throws
            -> SnapshotBattery.DirectoryIdentity? {
            do {
                let name = try verify(url)
                let before = try lookup(session.temp, name)
                let value = try identify(url)
                let after = try lookup(session.temp, name)
                try owned?.verify()
                if let owned, let before, let after {
                    let expected = SnapshotBattery.DirectoryIdentity(type: fileType(before), device: before.st_dev,
                                                                     inode: before.st_ino)
                    try batteryWorkerRequire(value == expected && expected.isDirectory
                                             && BatteryWorkerIdentity(before) == owned.identity
                                             && BatteryWorkerIdentity(after) == owned.identity,
                                             "Raw provider or directory identity changed at \(url.path)")
                } else {
                    try batteryWorkerRequire(owned == nil && before == nil && after == nil && value == nil,
                                             "Raw directory already exists or its identity is unproved at \(url.path)")
                }
                return value
            } catch {
                try session.reportError(owned == nil ? "raw-create" : "raw-remove",
                                        actual: observed(url.path, owned?.identity), error: error)
            }
        }

        func create(_ url: URL, using create: (URL) throws -> Void, remove: (URL) throws -> Void) throws {
            do {
                let name = try verify(url)
                let existing = try lookup(session.temp, name)
                try batteryWorkerRequire(owned == nil && existing == nil, "Raw creation is not exclusive at \(url.path)")
                try create(url)
                let directory = try BatteryWorkerDirectory(path: url.path, parent: session.temp, child: name)
                let info = try session.temp.entry(name)
                try batteryWorkerRequire(BatteryWorkerIdentity(info) == directory.identity && info.st_uid == geteuid()
                                         && info.st_mode & 0o7777 == 0o700, "unproved Raw directory creation at \(url.path)")
                owned = directory
            } catch {
                try session.reportError("raw-create", actual: observed(url.path, owned?.identity), error: error)
            }
            do { try session.record("raw-create", actual: observed(url.path, owned?.identity)) } catch let primary {
                // RawOwner has not accepted creation. Rollback also requires witnessed ownership.
                do {
                    try session.observer.beforeRemoval("raw-remove", actual: observed(url.path, owned?.identity))
                    try removeOwned(url, using: remove)
                } catch {
                    throw BatteryWorkerError("\(primary); \(error)")
                }
                throw primary
            }
        }

        func remove(_ url: URL, using remove: (URL) throws -> Void) throws {
            let actual = observed(url.path, owned?.identity)
            do {
                _ = try verify(url)
                try session.observer.beforeRemoval("raw-remove", actual: actual)
                _ = try verify(url)
                try removeOwned(url, using: remove)
            } catch {
                try session.reportError("raw-remove", actual: actual, error: error)
            }
            try session.record("raw-remove", actual: actual)
        }

        private func removeOwned(_ url: URL, using remove: (URL) throws -> Void) throws {
            guard let owned, owned.path == url.path else { throw BatteryWorkerError("unowned Raw removal at \(url.path)") }
            try owned.verify()
            try remove(url)
            let remains = try lookup(session.temp, url.lastPathComponent)
            try batteryWorkerRequire(remains == nil, "Raw removal did not prove absence at \(url.path)")
        }
    }

    static func withCapture<T>(session: Session?, facts: @autoclosure () -> Facts, legacyTemp: @autoclosure () -> URL,
                               _ body: (URL, () throws -> Data?) throws -> T) throws -> T {
        let name = "md-wincap-\(UUID().uuidString).png"
        guard let session else {
            let url = legacyTemp().appendingPathComponent(name)
            defer { try? FileManager.default.removeItem(at: url) }
            return try body(url) { try? Data(contentsOf: url) }
        }
        return try Capture(session: session, name: name).run(facts: facts(), body)
    }

    private final class CapturedFile {
        let descriptor: Int32
        let identity: BatteryWorkerIdentity
        let length: Int
        let path: String

        init(directory: BatteryWorkerDirectory, name: String, expected: stat) throws {
            let path = directory.path + "/" + name
            try batteryWorkerRequire(isSingleFile(expected), "unsafe capture file at \(path)")
            let fd = openat(directory.descriptor, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { throw posix("open capture \(path)") }
            do {
                let info = try descriptorStat(fd, path)
                let fdPath = try descriptorPath(fd)
                try batteryWorkerRequire(isSingleFile(info) && BatteryWorkerIdentity(info) == BatteryWorkerIdentity(expected)
                                         && fdPath == path && info.st_size == expected.st_size && info.st_size >= 0,
                                         "replaced or unstable capture file at \(path)")
                descriptor = fd
                identity = BatteryWorkerIdentity(info)
                length = Int(info.st_size)
                self.path = path
            } catch {
                close(fd)
                throw error
            }
        }

        deinit { close(descriptor) }

        func verify(directory: BatteryWorkerDirectory, name: String) throws {
            let fromName = try directory.entry(name)
            let fromFD = try descriptorStat(descriptor, path)
            let fdPath = try descriptorPath(descriptor)
            try batteryWorkerRequire(isSingleFile(fromName) && isSingleFile(fromFD)
                                     && BatteryWorkerIdentity(fromName) == identity && BatteryWorkerIdentity(fromFD) == identity
                                     && fromName.st_size == length && fromFD.st_size == length && fdPath == path,
                                     "capture file identity or length changed at \(path)")
        }
    }

    private final class Capture {
        let session: Session
        let name: String
        let directoryName = "capture-\(UUID().uuidString)"
        var directory: BatteryWorkerDirectory?
        var file: CapturedFile?
        var readAttempted = false
        var readSucceeded = false
        var bodyInvoked = false

        init(session: Session, name: String) {
            self.session = session
            self.name = name
        }

        var path: String { session.temp.path + "/" + directoryName + "/" + name }

        var actual: Object {
            var value = observed(path, file?.identity)
            value["directory"] = directory.map { observed($0.path, $0.identity) as Any } ?? NSNull()
            value["length"] = file.map { $0.length as Any } ?? NSNull()
            return value
        }

        func run<T>(facts: Facts, _ body: (URL, () throws -> Data?) throws -> T) throws -> T {
            let outcome: Result<T, Error>
            do {
                do {
                    try session.verifyUse(facts)
                    let directory = try session.temp.create(directoryName)
                    self.directory = directory
                    let existing = try lookup(directory, name)
                    try batteryWorkerRequire(existing == nil, "stale capture destination at \(path)")
                } catch {
                    try session.reportError("capture-destination", actual: actual, error: error)
                }
                try session.record("capture-destination", actual: actual)
                do {
                    guard let directory, try lookup(directory, name) == nil else {
                        throw BatteryWorkerError("capture destination changed before use at \(path)")
                    }
                    bodyInvoked = true
                    let result = try body(URL(fileURLWithPath: path), read)
                    try batteryWorkerRequire(readSucceeded, "capture completed without a verified read at \(path)")
                    outcome = .success(result)
                } catch {
                    try session.reportError("capture-body", actual: actual, error: error)
                }
            } catch {
                outcome = .failure(error)
            }

            if directory != nil {
                do { try remove(after: outcome) } catch {
                    if case .failure(let primary) = outcome { throw BatteryWorkerError("\(primary); \(error)") }
                    throw error
                }
            }
            return try outcome.get()
        }

        private func read() throws -> Data? {
            let data: Data
            do {
                guard let directory, !readAttempted else { throw BatteryWorkerError("repeated or unbound capture read at \(path)") }
                readAttempted = true
                guard let entry = try lookup(directory, name) else { throw BatteryWorkerError("capture file missing at \(path)") }
                let file = try CapturedFile(directory: directory, name: name, expected: entry)
                self.file = file
                try file.verify(directory: directory, name: name)
                try batteryWorkerRequire(file.length > 0, "capture file is empty at \(path)")
                let handle = FileHandle(fileDescriptor: file.descriptor, closeOnDealloc: false)
                data = try handle.readToEnd() ?? Data()
                try file.verify(directory: directory, name: name)
                try batteryWorkerRequire(data.count == file.length, "capture read length differs at \(path)")
            } catch {
                try session.reportError("capture-read", actual: actual, error: error)
            }
            try session.record("capture-read", actual: actual)
            readSucceeded = true
            return data
        }

        private func remove<T>(after outcome: Result<T, Error>) throws {
            guard let directory else { return }
            do {
                if case .failure(let error) = outcome {
                    let description = String(describing: error)
                    try batteryWorkerRequire(!(description.hasPrefix("screencapture -l ")
                                               && description.contains(" did not exit within 20 s")),
                                             "capture cleanup withheld with unproved process exit at \(path)")
                }
                if file == nil, let entry = try lookup(directory, name) {
                    try batteryWorkerRequire(bodyInvoked && !readAttempted, "capture cleanup cannot prove the file binding at \(path)")
                    file = try CapturedFile(directory: directory, name: name, expected: entry)
                }
                if let file { try file.verify(directory: directory, name: name) }
                try session.observer.beforeRemoval("capture-remove", actual: actual)
                try directory.verify()
                if let file {
                    try file.verify(directory: directory, name: name)
                    guard unlinkat(directory.descriptor, name, 0) == 0 else { throw posix("remove capture \(path)") }
                }
                let remains = try lookup(directory, name)
                try batteryWorkerRequire(remains == nil, "capture removal did not prove absence at \(path)")
                try directory.removeIfEmpty()
                let remainingDirectory = try lookup(session.temp, directoryName)
                try batteryWorkerRequire(remainingDirectory == nil, "capture directory removal did not prove absence at \(directory.path)")
            } catch {
                try session.reportError("capture-remove", actual: actual, error: error)
            }
            try session.record("capture-remove", actual: actual)
        }
    }
}
