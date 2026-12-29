import Darwin
import Foundation

@MainActor
final class SnapshotFamilyEvidence {
    struct Failures {
        private(set) var causes: [BatteryWorkerCause] = []
        var first: BatteryWorkerCause? { causes.first }

        mutating func record(_ error: Error, phase: String) {
            causes.append(BatteryWorkerCause(phase: phase, reason: String(describing: error)))
        }
    }

    struct Propagated: Error {}

    final class SelectionTrace {
        private(set) var offered: [String] = []
        private(set) var admissions: [String] = []

        func offer(_ state: String) { offered.append(state) }
        func admitted(_ state: String) { admissions.append(state) }
    }

    private struct Sample {
        let pixels: [Int]
        let length: Int
        let digest: String
    }

    private typealias Object = BatteryWorkerJSON.Object
    private var temporary: BatteryWorkerDirectory?
    private var witness: ((Object) throws -> Void)?
    private var archiveStarted = false
    private var received = false
    private var sample: Sample?
    var selectionTrace: SelectionTrace?

    static func requireRun(_ run: String, reservation: BatteryEnginePaths.Reservation) throws {
        try batteryWorkerRequire((reservation.record["run"] as? String)?.utf8.elementsEqual(run.utf8) == true,
                                 "family plan run differs from path reservation")
    }

    func withArchiveWitness(temporary: BatteryWorkerDirectory?, witness: (BatteryWorkerJSON.Object) throws -> Void,
                            operation: () throws -> Void) throws {
        try batteryWorkerRequire(self.witness == nil, "overlapping family archive exchange")
        try withoutActuallyEscaping(witness) { exchange in
            self.temporary = temporary
            self.witness = exchange
            defer {
                self.witness = nil
                self.temporary = nil
            }
            try operation()
        }
    }

    func makeArchive(state: String, alex: String, kept: String, scope: SnapshotFamilyScope) throws -> SnapshotIPhoneArchive {
        guard let temporary else { throw BatteryWorkerError("missing family archive temporary binding") }
        try temporary.verify()
        try batteryWorkerRequire(scope === SnapshotFamilyScope.current && scope.evidence === self
                                 && SnapshotFamilyScope.selects(state, only: scope.state),
                                 "archive outside selected family scope")
        let parent = URL(fileURLWithPath: temporary.path, isDirectory: true)
        var operations = SnapshotIPhoneArchive.Operations()
        operations.checkFamilyParent = { url, identity in
            try temporary.verify()
            try batteryWorkerRequire(url.path == temporary.path && Int64(identity.device) == temporary.identity.device
                                     && identity.inode == temporary.identity.inode && identity.type == mode_t(S_IFDIR),
                                     "opened archive parent differs from family reservation")
        }
        operations.familyPrimary = { [weak scope] error in scope?.recordPhoneFailure(error, phase: "phoneClose") }
        let report = operations.report
        operations.report = { [weak scope] message in
            report(message)
            scope?.recordPhoneFailure(BatteryWorkerError(message), phase: "phoneCleanup")
        }
        return SnapshotIPhoneArchive(state: state, alex: alex, kept: kept, parent: parent, operations: operations)
    }

    func witnessArchive(_ proof: BatteryWorkerJSON.Object) throws {
        guard !archiveStarted, let witness, let temporary,
              let owners = proof["owners"] as? [Object], owners.count == 4,
              owners.first?["device"] as? Int64 == temporary.identity.device,
              owners.first?["inode"] as? UInt64 == temporary.identity.inode else {
            throw BatteryWorkerError("missing, replaced or repeated family archive witness")
        }
        try temporary.verify()
        archiveStarted = true
        try witness(proof)
    }

    func receive(_ verified: SnapshotReadiness.Verified) {
        guard let scope = SnapshotFamilyScope.current, scope.evidence === self else { return }
        guard !received, SnapshotReadiness.current?.mode == .candidate,
              SnapshotReadiness.current?.state == scope.state, let pixels = verified.geometry.pixels,
              !verified.second.isEmpty, verified.first == verified.second else {
            received = true
            sample = nil
            scope.recordPhoneFailure(BatteryWorkerError("repeated or invalid family readiness report"), phase: "readiness")
            return
        }
        received = true
        sample = Sample(pixels: [pixels.width, pixels.height], length: verified.second.count,
                        digest: batteryWorkerSHA(verified.second))
    }

    func finalPixels(for png: Data) throws -> [Int] {
        guard let sample else { throw BatteryWorkerError("missing family final readiness report") }
        self.sample = nil
        try batteryWorkerRequire(sample.length == png.count && sample.digest == batteryWorkerSHA(png),
                                 "family PNG differs from verified second sample")
        return sample.pixels
    }

    static func exclusivePNG(_ data: Data, to url: URL, under leaf: BatteryWorkerDirectory) throws -> stat {
        let name = url.lastPathComponent
        try leaf.verify()
        try batteryWorkerRequire(!data.isEmpty && !name.isEmpty && name != "." && name != ".."
                                 && !name.contains("/") && !name.utf8.contains(0)
                                 && url.path == leaf.path + "/" + name, "invalid family PNG destination")
        func posix(_ operation: String) -> BatteryWorkerError {
            let code = errno
            return BatteryWorkerError("\(operation) \(url.path): errno \(code) (\(String(cString: strerror(code))))")
        }
        let fd = openat(leaf.descriptor, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posix("exclusive family PNG create") }
        func descriptorInfo() throws -> stat {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw posix("stat family PNG") }
            return info
        }
        func check(_ info: stat, identity: BatteryWorkerIdentity, size: Int) throws {
            try batteryWorkerRequire(info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) && info.st_nlink == 1
                                     && BatteryWorkerIdentity(info) == identity && info.st_size == size,
                                     "ambiguous, linked or changed family PNG \(url.path)")
        }
        let result = Result {
            let initial = try descriptorInfo()
            let identity = BatteryWorkerIdentity(initial)
            try check(initial, identity: identity, size: 0)
            try check(leaf.entry(name), identity: identity, size: 0)
            try data.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let amount = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                    if amount < 0 && errno == EINTR { continue }
                    guard amount > 0 else { throw posix("write family PNG") }
                    offset += amount
                }
            }
            var readback = Data(count: data.count)
            try readback.withUnsafeMutableBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let amount = pread(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, off_t(offset))
                    if amount < 0 && errno == EINTR { continue }
                    guard amount > 0 else { throw posix("read family PNG") }
                    offset += amount
                }
            }
            try batteryWorkerRequire(data == readback, "family PNG write readback differs")
            try check(descriptorInfo(), identity: identity, size: data.count)
            try check(leaf.entry(name), identity: identity, size: data.count)
            return identity
        }
        if close(fd) != 0 {
            let error = posix("close family PNG")
            if case let .failure(primary) = result {
                throw BatteryWorkerError("\(primary); \(error)")
            }
            throw error
        }
        let identity = try result.get()
        let current = try leaf.entry(name)
        try check(current, identity: identity, size: data.count)
        return current
    }
}
