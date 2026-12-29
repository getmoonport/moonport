import Darwin
import Foundation
import Synchronization
import Testing

final class SnapshotTestFence: Sendable {
    let path: String

    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        let owner: uid_t

        init?(_ info: stat, owner: uid_t) {
            guard info.st_uid == owner,
                  info.st_mode & mode_t(S_IFMT | 0o7777) == mode_t(S_IFDIR | 0o700) else { return nil }
            device = info.st_dev
            inode = info.st_ino
            self.owner = owner
        }
    }

    private let root: String
    private let rootIdentity: Identity
    private let temporaryIdentity: Identity
    private let rootFD: Int32
    private let temporaryFD: Int32
    private let closed = Mutex(false)

    init() throws {
        let owner = getuid()
        var template = Array("/private/tmp/mp-test.XXXXXX".utf8CString)
        let root = try template.withUnsafeMutableBufferPointer { bytes in
            guard let name = mkdtemp(bytes.baseAddress!) else { throw Self.failure("mkdtemp") }
            return String(cString: name)
        }
        let path = root + "/tmp"
        guard let rootIdentity = Self.namedIdentity(root, owner: owner) else {
            throw BatteryWorkerError("test fence root is not an owned 0700 directory")
        }
        var rootFD: Int32 = -1
        var temporaryFD: Int32 = -1
        var createdTemporary: Identity?
        do {
            let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            rootFD = open(root, flags)
            guard rootFD >= 0 else { throw Self.failure("open test fence root") }
            guard Self.openIdentity(rootFD, owner: owner) == rootIdentity else {
                throw BatteryWorkerError("test fence root changed during creation")
            }
            guard mkdirat(rootFD, "tmp", 0o700) == 0 else { throw Self.failure("mkdirat test fence child") }
            guard let temporaryIdentity = Self.namedIdentity("tmp", relativeTo: rootFD, owner: owner) else {
                throw BatteryWorkerError("test fence child is not an owned 0700 directory")
            }
            createdTemporary = temporaryIdentity
            temporaryFD = openat(rootFD, "tmp", flags)
            guard temporaryFD >= 0 else { throw Self.failure("open test fence child") }
            guard Self.openIdentity(temporaryFD, owner: owner) == temporaryIdentity,
                  Self.namedIdentity(root, owner: owner) == rootIdentity,
                  Self.namedIdentity("tmp", relativeTo: rootFD, owner: owner) == temporaryIdentity else {
                throw BatteryWorkerError("test fence changed during creation")
            }
            self.root = root
            self.path = path
            self.rootIdentity = rootIdentity
            self.temporaryIdentity = temporaryIdentity
            self.rootFD = rootFD
            self.temporaryFD = temporaryFD
        } catch {
            defer {
                if temporaryFD >= 0 { _ = Darwin.close(temporaryFD) }
                if rootFD >= 0 { _ = Darwin.close(rootFD) }
            }
            if let createdTemporary {
                if Self.namedIdentity("tmp", relativeTo: rootFD, owner: owner) != createdTemporary {
                    Issue.record("test fence child changed during setup cleanup")
                } else if unlinkat(rootFD, "tmp", AT_REMOVEDIR) != 0 {
                    Issue.record(Self.failure("unlinkat test fence child"))
                }
            }
            if Self.namedIdentity(root, owner: owner) != rootIdentity {
                Issue.record("test fence root changed during setup cleanup")
            } else if rmdir(root) != 0 {
                Issue.record(Self.failure("rmdir test fence root"))
            }
            throw error
        }
    }

    deinit { close() }

    func close() {
        closed.withLock { closed in
            guard !closed else { return }
            closed = true
            defer {
                if Darwin.close(temporaryFD) != 0 { Issue.record(Self.failure("close test fence child")) }
                if Darwin.close(rootFD) != 0 { Issue.record(Self.failure("close test fence root")) }
            }

            guard Self.namedIdentity(root, owner: rootIdentity.owner) == rootIdentity,
                  Self.namedIdentity("tmp", relativeTo: rootFD, owner: temporaryIdentity.owner) == temporaryIdentity else {
                Issue.record("test fence identity changed before cleanup")
                return
            }
            do {
                try FileManager.default.removeItem(atPath: path)
                guard Self.namedIdentity(root, owner: rootIdentity.owner) == rootIdentity else {
                    Issue.record("test fence root changed during cleanup")
                    return
                }
                if rmdir(root) != 0 { Issue.record(Self.failure("rmdir test fence root")) }
            } catch {
                Issue.record(error)
            }
        }
    }

    private static func namedIdentity(_ path: String, relativeTo parent: Int32 = AT_FDCWD, owner: uid_t) -> Identity? {
        var info = stat()
        guard fstatat(parent, path, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        return Identity(info, owner: owner)
    }

    private static func openIdentity(_ fd: Int32, owner: uid_t) -> Identity? {
        var info = stat()
        guard fstat(fd, &info) == 0 else { return nil }
        return Identity(info, owner: owner)
    }

    private static func failure(_ operation: String) -> BatteryWorkerError {
        BatteryWorkerError("\(operation) failed (errno \(errno))")
    }
}
