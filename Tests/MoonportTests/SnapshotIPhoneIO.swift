import Darwin
import Foundation

/// Metadata from successful atomic publications by one SnapshotRun.
@MainActor
final class SnapshotRunPNGs {
    private struct Timestamp: Equatable {
        let seconds: Int
        let nanoseconds: Int

        init(_ value: timespec) {
            seconds = value.tv_sec
            nanoseconds = value.tv_nsec
        }
    }

    private struct Entry: Equatable {
        let identity: SnapshotIPhoneArchive.Identity
        let birth: Timestamp
        let generation: UInt32
        let size: off_t
        let links: nlink_t

        init(_ value: stat) {
            identity = SnapshotIPhoneArchive.Identity(value)
            birth = Timestamp(value.st_birthtimespec)
            generation = value.st_gen
            size = value.st_size
            links = value.st_nlink
        }
    }

    private struct Proof: Equatable {
        let entry: Entry
        let modification: Timestamp
        let change: Timestamp

        init(_ value: stat) {
            entry = Entry(value)
            modification = Timestamp(value.st_mtimespec)
            change = Timestamp(value.st_ctimespec)
        }
    }

    private var published: [String: Proof] = [:]

    func writeFamily(_ data: Data, to url: URL, under leaf: BatteryWorkerDirectory) throws {
        try batteryWorkerRequire(published[url.path] == nil, "family PNG already published")
        let info = try SnapshotFamilyEvidence.exclusivePNG(data, to: url, under: leaf)
        let proof = Proof(info)
        let current = try leaf.entry(url.lastPathComponent)
        try batteryWorkerRequire(proof == Proof(current), "family PNG changed at registration")
        published[url.path] = proof
    }

    func write(_ data: Data, to url: URL) throws {
        published[url.path] = nil
        let stage = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try data.write(to: stage, options: .withoutOverwriting)
        let staged = Entry(try metadata(stage, operation: "identify staged snapshot"))
        guard staged.identity.type == S_IFREG, staged.links == 1, staged.size == data.count else {
            throw SnapshotIPhoneArchive.Failure(operation: "identify staged snapshot", path: stage,
                                                 condition: "expected a regular single-link file with \(data.count) bytes")
        }

        guard Darwin.rename(stage.path, url.path) == 0 else {
            let code = errno
            throw NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteUnknown.rawValue,
                          userInfo: [NSFilePathErrorKey: url.path,
                                     NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(code))])
        }

        let proof = Proof(try metadata(url, operation: "identify published snapshot"))
        guard proof.entry == staged else {
            throw SnapshotIPhoneArchive.Failure(operation: "identify published snapshot", path: url,
                                                 condition: "entry differs from the staged snapshot")
        }
        published[url.path] = proof
    }

    func owns(_ url: URL, info: stat) -> Bool {
        published[url.path] == Proof(info)
    }

    private func metadata(_ url: URL, operation: String) throws -> stat {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw SnapshotIPhoneIO.posix(operation, url) }
        return info
    }
}

@MainActor
enum SnapshotIPhoneIO {
    private typealias Archive = SnapshotIPhoneArchive

    static func checked<T>(_ body: () throws -> T, closing close: () throws -> Void) throws -> T {
        let result = Result { try body() }
        switch result {
        case .success(let value):
            try close()
            return value
        case .failure(let first):
            do {
                try close()
            } catch {
                var problems = Archive.Problems()
                problems.collect { throw first }
                problems.collect { throw error }
                throw problems
            }
            throw first
        }
    }

    static func close(_ fd: Int32, at url: URL, operations: SnapshotIPhoneArchive.Operations) throws {
        guard operations.close(fd) == 0 else { throw posix("close descriptor", url) }
        operations.did("close descriptor", url)
    }

    static func closing(_ fd: Int32, at url: URL, after error: Error,
                        operations: SnapshotIPhoneArchive.Operations) -> Error {
        do {
            try close(fd, at: url, operations: operations)
            return error
        } catch let release {
            var problems = Archive.Problems()
            problems.collect { throw error }
            problems.collect { throw release }
            return problems
        }
    }

    @discardableResult
    static func requireEntry(_ url: URL, parent: Int32, expected: SnapshotIPhoneArchive.Identity) throws -> stat {
        let operation = "recheck directory entry"
        var info = stat()
        guard fstatat(parent, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw posix(operation, url)
        }
        guard Archive.Identity(info) == expected else {
            throw Archive.Failure(operation: operation, path: url, condition: "entry identity changed")
        }
        guard expected.type != S_IFREG || info.st_nlink == 1 else {
            throw Archive.Failure(operation: operation, path: url, condition: "file link count changed to \(info.st_nlink)")
        }
        return info
    }

    static func withBirthPin(_ url: URL, parent: Int32, operations: SnapshotIPhoneArchive.Operations,
                             _ body: (SnapshotIPhoneArchive.Identity) throws -> Void) throws {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let fd = openat(parent, url.lastPathComponent, flags, 0)
        guard fd >= 0 else { throw posix("open directory birth pin", url) }
        try checked({
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw posix("fstat directory birth pin", url) }
            let birth = Archive.Identity(info)
            guard birth.type == S_IFDIR else {
                throw Archive.Failure(operation: "fstat directory birth pin", path: url, condition: "expected a directory")
            }
            try requireEntry(url, parent: parent, expected: birth)
            try body(birth)
        }, closing: { try close(fd, at: url, operations: operations) })
    }

    static func posix(_ operation: String, _ url: URL) -> SnapshotIPhoneArchive.Failure {
        let code = errno
        return Archive.Failure(operation: operation, path: url,
                               condition: "errno \(code) (\(String(cString: strerror(code))))")
    }
}
