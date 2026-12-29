import Darwin
import Foundation

/// Exclusive fixture paths and the failure boundary for iPhone snapshot resources.
@MainActor
final class SnapshotIPhoneArchive {
    struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        let type: mode_t

        init(_ value: stat) {
            device = value.st_dev
            inode = value.st_ino
            type = value.st_mode & S_IFMT
        }
    }

    struct Failure: Error, CustomStringConvertible {
        let operation: String
        let path: URL
        let condition: String

        var description: String { "\(operation) \(path.path): \(condition)" }
    }

    struct Operations {
        var before: (String, URL) throws -> Void = { _, _ in }
        var did: (String, URL) -> Void = { _, _ in }
        var report: (String) -> Void = { print($0) }
        var checkFamilyParent: ((URL, Identity) throws -> Void)?
        var familyPrimary: ((Error) -> Void)?
        var willMkdir: (Int32, String, mode_t) -> Void = { _, _, _ in }
        var closeStream: (() -> Int32) -> Int32 = { $0() }
        var open: (Int32, String, Int32, mode_t) -> Int32 = { openat($0, $1, $2, $3) }
        var unlink: (Int32, String, Int32) -> Int32 = { unlinkat($0, $1, $2) }
        var close: (Int32) -> Int32 = { Darwin.close($0) }
    }

    struct Problems: Error {
        private(set) var errors: [Error] = []
        var first: Error? { errors.first }

        mutating func collect(_ operation: () throws -> Void) {
            do { try operation() }
            catch let batch as Problems { errors.append(contentsOf: batch.errors) }
            catch { errors.append(error) }
        }
    }

    private struct Directory {
        let url: URL
        let fd: Int32
        let identity: Identity
    }

    private struct OwnedDirectory {
        let url: URL
        var identity: Identity?
        var directory: Directory?
    }

    let state: String
    let root: URL
    let file: URL
    private let parentURL: URL
    private let parentResolutionError: Failure?
    private let component: String
    private let alexName: String
    private let fileName: String
    private let operations: Operations

    private var parent: Directory?
    private var ownedRoot: OwnedDirectory?
    private var ownedAlex: OwnedDirectory?
    private var madeFile = false
    private var fileIdentity: Identity?
    private var fileFD: Int32?
    private var outputURL: URL?
    private var output: Directory?
    private var current: Directory?
    private var closed = false
    private var writtenPNGs: SnapshotRunPNGs?
    private var releasedProof: OutputProof?
    private var releaseErrors = Problems()

    private func drainReleases() -> Problems {
        defer { releaseErrors = Problems() }
        return releaseErrors
    }

    struct OutputProof {
        let url: URL
        let root: Identity
        let current: Identity
    }

    struct ArchiveProof {
        let parent: Identity
        let root: Identity
        let device: Identity
        let file: Identity
    }

    var outputProof: OutputProof? {
        guard let output, let current else { return nil }
        return OutputProof(url: output.url, root: output.identity, current: current.identity)
    }

    var archiveProof: ArchiveProof? {
        guard let parent, let root = ownedRoot?.identity, let alex = ownedAlex?.identity, let fileIdentity else { return nil }
        return ArchiveProof(parent: parent.identity, root: root, device: alex, file: fileIdentity)
    }

    init(state: String, alex: String, kept: String,
         parent: URL? = nil,
         component: String = "moonport-snapshot-iphone-\(UUID().uuidString)",
         operations: Operations = Operations()) {
        self.state = state
        if let parent {
            parentURL = parent
            parentResolutionError = nil
        } else {
            switch Self.temporaryParent() {
            case .success(let url):
                parentURL = url
                parentResolutionError = nil
            case .failure(let error):
                parentURL = error.path
                parentResolutionError = error
            }
        }
        self.component = component
        root = parentURL.appendingPathComponent(component, isDirectory: true)
        alexName = alex
        fileName = kept
        file = root.appendingPathComponent(alex, isDirectory: true).appendingPathComponent(kept)
        self.operations = operations
    }

    func acquire(in run: SnapshotRun, exclusiveOutput: URL?) throws {
        writtenPNGs = run.writtenPNGs
        outputURL = run.out
        try bindOutput(in: run, exclusiveOutput: exclusiveOutput)
        if let parentResolutionError { throw parentResolutionError }
        for component in [component, alexName, fileName] where !Self.isPlain(component) {
            throw failure("validate component", root, "invalid component \(component.debugDescription)")
        }
        let parent = try openAbsolute(parentURL, operation: "open archive parent")
        self.parent = parent
        try operations.checkFamilyParent?(parentURL, parent.identity)
        try createDirectory(root, under: parent, owned: &ownedRoot) {
            try verifyAbsolute(parent, operation: "recheck archive parent")
        }
        let rootDirectory = ownedRoot!.directory!
        let alex = file.deletingLastPathComponent()
        try createDirectory(alex, under: rootDirectory, owned: &ownedAlex) {
            try verifyArchiveChain(throughAlex: false)
        }
        let alexDirectory = ownedAlex!.directory!
        let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC
        try operations.before("create file", file)
        try verifyArchiveChain(throughAlex: true)
        let fd = operations.open(alexDirectory.fd, fileName, flags, 0o600)
        guard fd >= 0 else { throw posix("create file", file) }
        madeFile = true
        fileFD = fd
        operations.did("create file", file)
        let info = try descriptorInfo(fd, url: file, operation: "identify file descriptor")
        let identity = Identity(info)
        guard identity.type == S_IFREG, info.st_nlink == 1, info.st_size == 0 else {
            throw failure("identify file descriptor", file, "expected an empty regular single-link file")
        }
        let name = try entryInfo(file, under: alexDirectory, operation: "identify file entry")
        guard Identity(name) == identity, name.st_nlink == 1 else {
            throw failure("identify file entry", file, "entry identity changed")
        }
        fileIdentity = identity
    }

    private func createDirectory(_ url: URL, under parent: Directory, owned: inout OwnedDirectory?,
                                 verifyParents: () throws -> Void) throws {
        try operations.before("mkdir", url)
        operations.willMkdir(parent.fd, url.lastPathComponent, 0o700)
        try verifyParents()
        guard mkdirat(parent.fd, url.lastPathComponent, 0o700) == 0 else { throw posix("mkdir", url) }
        owned = OwnedDirectory(url: url)
        try SnapshotIPhoneIO.withBirthPin(url, parent: parent.fd, operations: operations) { birth in
            operations.did("mkdir", url)
            try verifyParents()
            let entry = try entryInfo(url, under: parent, operation: "identify directory entry")
            guard Identity(entry) == birth else {
                throw failure("identify directory entry", url, "directory identity changed")
            }
            let opened = try openChild(url, under: parent, operation: "open owned directory")
            do {
                try verifyParents()
                guard opened.identity == birth else {
                    throw failure("open owned directory", url, "entry identity changed")
                }
                try SnapshotIPhoneIO.requireEntry(url, parent: parent.fd, expected: birth)
            } catch {
                throw SnapshotIPhoneIO.closing(opened.fd, at: url, after: error, operations: operations)
            }
            owned?.identity = birth
            owned?.directory = opened
        }
    }

    private func bindOutput(in run: SnapshotRun, exclusiveOutput: URL?) throws {
        guard let exclusiveOutput, exclusiveOutput.path == run.out.path, run.out.path.hasPrefix("/") else {
            throw failure("bind output", run.out, "exclusive run output is unproved")
        }
        let root = try openAbsolute(run.out, operation: "bind output")
        output = root
        current = try openChild(run.out.appendingPathComponent("current", isDirectory: true),
                                under: root, operation: "bind current")
    }

    /// Keep output descriptors until the selected dispatch has handled any latched or standalone discard.
    func close() throws(Problems) {
        let problems = collectClose()
        if problems.first != nil { throw problems }
    }

    func closeProblems() -> Problems {
        do {
            try close()
            return Problems()
        } catch {
            return error
        }
    }

    private func collectClose() -> Problems {
        var problems = Problems()
        guard !closed else { return problems }
        closed = true
        if madeFile {
            problems.collect {
                guard let fileIdentity, let alex = ownedAlex?.directory else {
                    throw failure("unlink owned file", file, "ownership is unproved")
                }
                try remove(file, under: alex, expected: fileIdentity, directory: false, operation: "unlink owned file") {
                    try verifyArchiveChain(throughAlex: true)
                }
            }
        }
        if let fileFD { release(fileFD, at: file, into: &problems) }
        if let ownedAlex {
            problems.collect {
                guard let identity = ownedAlex.identity, let root = ownedRoot?.directory else {
                    throw failure("remove owned directory", ownedAlex.url, "ownership is unproved")
                }
                try remove(ownedAlex.url, under: root, expected: identity, directory: true,
                           operation: "remove owned directory") {
                    try verifyArchiveChain(throughAlex: false)
                }
            }
            if let directory = ownedAlex.directory { release(directory.fd, at: directory.url, into: &problems) }
        }
        if let ownedRoot {
            problems.collect {
                guard let identity = ownedRoot.identity, let parent else {
                    throw failure("remove owned directory", ownedRoot.url, "ownership is unproved")
                }
                try remove(ownedRoot.url, under: parent, expected: identity, directory: true,
                           operation: "remove owned directory") {
                    try verifyAbsolute(parent, operation: "recheck archive parent")
                }
            }
            if let directory = ownedRoot.directory { release(directory.fd, at: directory.url, into: &problems) }
        }
        if let parent { release(parent.fd, at: parent.url, into: &problems) }
        return problems
    }

    func closeOnExit() {
        report(closeProblems().errors)
        releaseOutput()
        report(drainReleases().errors)
    }

    private func verifyArchiveChain(throughAlex: Bool) throws {
        guard let parent, let root = ownedRoot?.directory else {
            throw failure("recheck archive chain", self.root, "ownership is unproved")
        }
        try verifyAbsolute(parent, operation: "recheck archive parent")
        try verify(root.url, under: parent, expected: root.identity, operation: "recheck archive root")
        if throughAlex {
            guard let alex = ownedAlex?.directory else {
                throw failure("recheck archive chain", file, "Alex directory ownership is unproved")
            }
            try verify(alex.url, under: root, expected: alex.identity, operation: "recheck archive device")
        }
    }

    func handleCandidateClose(_ problems: Problems, in run: SnapshotRun) throws {
        var problems = problems
        for error in SnapshotFamilyScope.current?.takeArchiveObservations() ?? [] {
            problems.collect { throw error }
        }
        if problems.first == nil {
            releaseOutput()
            problems = drainReleases()
        }
        defer {
            releaseOutput()
            report(drainReleases().errors)
        }
        guard let first = problems.first else { return }
        let familyStop = run.familyCandidateStopReason
        if let reason = familyStop, let scope = SnapshotFamilyScope.current {
            if scope.failures.first == nil {
                scope.recordPhoneFailure(BatteryWorkerError(reason), phase: "draw")
            }
            report(problems.errors)
        }
        do {
            try run.finishIfCandidateStopped()
        } catch let stopped {
            if familyStop == nil { report(problems.errors) }
            reportDiscardObservation()
            throw stopped
        }
        if SnapshotFamilyScope.current?.failures.first != nil {
            report(problems.errors)
            discardStandalone()
            throw SnapshotFamilyEvidence.Propagated()
        }
        let primary = resourceError(first)
        operations.familyPrimary?(primary)
        report(Array(problems.errors.dropFirst()))
        discardStandalone()
        if operations.familyPrimary != nil { throw SnapshotFamilyEvidence.Propagated() }
        throw primary
    }

    /// `setup` is present only when control acquisition failed, after local rollback.
    func handleControl(_ problems: Problems, setup: Error? = nil, in run: SnapshotRun) throws {
        var problems = problems
        if setup == nil && problems.first == nil {
            releaseOutput()
            problems = drainReleases()
        }
        defer {
            releaseOutput()
            report(drainReleases().errors)
        }
        var all = Problems()
        if let setup { all.collect { throw setup } }
        all.collect { throw problems }
        guard let first = all.first else { return }
        let later = Array(all.errors.dropFirst())
        var previouslyStopped = false
        do {
            try run.finishAfterCleanup({ throw resourceError(first) }) { message in
                previouslyStopped = true
                operations.report(message)
            }
        } catch {
            report(later)
            if previouslyStopped {
                reportDiscardObservation()
            } else {
                discardStandalone()
            }
            throw error
        }
    }

    private func resourceError(_ error: Error) -> WindowCaptureError {
        WindowCaptureError(description: "\(state): iPhone resource failure: \(error)")
    }

    private func report(_ errors: [Error]) {
        var flat = Problems()
        for error in errors { flat.collect { throw error } }
        for error in flat.errors { operations.report("IPHONE-CLEANUP \(state) secondary: \(error)") }
    }

    private func reportDiscardObservation() {
        do { try observeDiscard() } catch { report([error]) }
    }

    func observeDiscard() throws {
        if let releasedProof { return try observeDiscard(releasedProof) }
        guard let output, let proof = outputProof else {
            throw failure("observe discard", outputURL ?? root, "output ownership is unproved")
        }
        try observeDiscard(proof, output: output)
    }

    func observeDiscard(_ proof: OutputProof) throws {
        let output = try openAbsolute(proof.url, operation: "open bound output for observation")
        try SnapshotIPhoneIO.checked({
            try observeDiscard(proof, output: output)
        }, closing: { try SnapshotIPhoneIO.close(output.fd, at: output.url, operations: operations) })
    }

    private func observeDiscard(_ proof: OutputProof, output: Directory) throws {
        let current = output.url.appendingPathComponent("current", isDirectory: true)
        try operations.before("observe discard", current)
        defer { operations.did("observe discard", current) }
        try verifyAbsolute(output, operation: "recheck output")
        guard output.identity == proof.root else {
            throw failure("observe discard", output.url, "output identity changed")
        }
        var info = stat()
        if fstatat(output.fd, "current", &info, AT_SYMLINK_NOFOLLOW) == 0 {
            let identity = Identity(info)
            let condition = identity == proof.current ? "current remains" : "current identity changed to \(identity)"
            throw failure("observe discard", current, condition)
        }
        guard errno == ENOENT else { throw posix("observe discard", current) }
    }

    private func discardStandalone() {
        do {
            try discardCurrent()
        } catch {
            report([error])
        }
        reportDiscardObservation()
    }

    private func discardCurrent() throws {
        if let proof = releasedProof {
            let root = try openAbsolute(proof.url, operation: "reopen output")
            output = root
            guard root.identity == proof.root else { throw failure("reopen output", root.url, "output identity changed") }
            let child = try openChild(root.url.appendingPathComponent("current", isDirectory: true),
                                      under: root, operation: "reopen current")
            current = child
            guard child.identity == proof.current else { throw failure("reopen current", child.url, "current identity changed") }
        }
        guard let output, let current else {
            throw failure("discard current", outputURL ?? root, "output ownership is unproved")
        }
        try operations.before("preflight discard", current.url)
        try verifyOutputChain(output, current)
        let names = try list(current)
        let entries = try names.map { name -> (URL, Identity) in
            let url = current.url.appendingPathComponent(name)
            let info = try entryInfo(url, under: current, operation: "preflight snapshot")
            let identity = Identity(info)
            let state = String(name.dropLast(4))
            guard Self.isPlain(name), name.hasSuffix(".png"), state.hasSuffix("-dark") || state.hasSuffix("-light"),
                      SnapshotFamilyScope.selectsForDiscard(state), identity.type == S_IFREG, info.st_nlink == 1 else {
                throw failure("preflight snapshot", url, "unexpected entry or link count \(info.st_nlink)")
            }
            try verifyPNG(url, in: current, identity: identity)
            guard writtenPNGs?.owns(url, info: info) == true else {
                throw failure("preflight snapshot", url, "run write is unproved or replaced")
            }
            return (url, identity)
        }
        let beforeList = try SnapshotIPhoneIO.requireEntry(current.url, parent: output.fd, expected: current.identity)
        let finalNames = try list(current)
        let afterList = try SnapshotIPhoneIO.requireEntry(current.url, parent: output.fd, expected: current.identity)
        guard try openPathEntry(output.url) == output.identity,
              beforeList.st_mtimespec.tv_sec == afterList.st_mtimespec.tv_sec,
              beforeList.st_mtimespec.tv_nsec == afterList.st_mtimespec.tv_nsec,
              beforeList.st_ctimespec.tv_sec == afterList.st_ctimespec.tv_sec,
              beforeList.st_ctimespec.tv_nsec == afterList.st_ctimespec.tv_nsec,
              finalNames.map({ Array($0.utf8) }) == names.map({ Array($0.utf8) }) else {
            throw failure("preflight discard", current.url, "output or directory contents changed")
        }
        for (url, identity) in entries {
            let final = try SnapshotIPhoneIO.requireEntry(url, parent: current.fd, expected: identity)
            guard writtenPNGs?.owns(url, info: final) == true else {
                throw failure("preflight snapshot", url, "run write is unproved or replaced")
            }
        }
        var problems = Problems()
        for (url, identity) in entries {
            problems.collect {
                try remove(url, under: current, expected: identity, directory: false, operation: "discard snapshot") {
                    try verifyOutputChain(output, current)
                }
            }
        }
        problems.collect {
            try remove(current.url, under: output, expected: current.identity, directory: true, operation: "discard current") {
                try verifyAbsolute(output, operation: "recheck output")
            }
        }
        report(problems.errors)
    }

    private func verifyOutputChain(_ output: Directory, _ current: Directory) throws {
        try verifyAbsolute(output, operation: "recheck output")
        try verify(current.url, under: output, expected: current.identity, operation: "recheck current")
    }

    private func releaseOutput() {
        if releasedProof == nil { releasedProof = outputProof }
        let child = current
        let root = output
        current = nil
        output = nil
        if let child { releaseIntermediate(child.fd, at: child.url) }
        if let root { releaseIntermediate(root.fd, at: root.url) }
    }

    private static func isPlain(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
    }

    static func temporaryParent() -> Result<URL, Failure> {
        let url = FileManager.default.temporaryDirectory
        guard let path = realpath(url.path, nil) else {
            let code = errno
            return .failure(Failure(operation: "resolve temporary parent", path: url,
                                    condition: "errno \(code) (\(String(cString: strerror(code))))"))
        }
        defer { free(path) }
        // Foundation's URL resolution can still spell Darwin's /private/var as /var.
        return .success(URL(fileURLWithPath: String(cString: path), isDirectory: true))
    }

    private func openAbsolute(_ url: URL, operation: String) throws -> Directory {
        try operations.before(operation, url)
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = operations.open(AT_FDCWD, "/", flags, 0)
        guard fd >= 0 else { throw posix(operation, url) }
        var openedURL = URL(fileURLWithPath: "/", isDirectory: true)
        do {
            for part in url.pathComponents.dropFirst() {
                guard Self.isPlain(part) else { throw failure(operation, url, "invalid path component") }
                let next = operations.open(fd, part, flags, 0)
                guard next >= 0 else { throw posix(operation, url) }
                let previous = fd
                let previousURL = openedURL
                fd = next
                openedURL = openedURL.appendingPathComponent(part, isDirectory: true)
                try SnapshotIPhoneIO.close(previous, at: previousURL, operations: operations)
            }
            let identity = Identity(try descriptorInfo(fd, url: url, operation: "fstat directory"))
            let anchored = try openPathEntry(url)
            guard identity == anchored else { throw failure(operation, url, "directory identity changed") }
            operations.did(operation, url)
            return Directory(url: url, fd: fd, identity: identity)
        } catch {
            throw SnapshotIPhoneIO.closing(fd, at: openedURL, after: error, operations: operations)
        }
    }

    private func openPathEntry(_ url: URL) throws -> Identity {
        var value = stat()
        guard lstat(url.path, &value) == 0 else { throw posix("lstat directory", url) }
        return Identity(value)
    }

    private func verifyAbsolute(_ directory: Directory, operation: String) throws {
        let actual = try openAbsolute(directory.url, operation: operation)
        try SnapshotIPhoneIO.checked({
            guard directory.identity == actual.identity else {
                throw failure(operation, directory.url, "directory identity changed")
            }
        }, closing: { try SnapshotIPhoneIO.close(actual.fd, at: actual.url, operations: operations) })
    }

    private func openChild(_ url: URL, under parent: Directory, operation: String) throws -> Directory {
        try operations.before(operation, url)
        let before = Identity(try entryInfo(url, under: parent, operation: "lstat child directory"))
        let fd = operations.open(parent.fd, url.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC, 0)
        guard fd >= 0 else { throw posix(operation, url) }
        do {
            let after = Identity(try descriptorInfo(fd, url: url, operation: "fstat child directory"))
            guard before == after, after.type == S_IFDIR else {
                throw failure(operation, url, "directory identity changed")
            }
            operations.did(operation, url)
            return Directory(url: url, fd: fd, identity: after)
        } catch {
            throw SnapshotIPhoneIO.closing(fd, at: url, after: error, operations: operations)
        }
    }

    private func descriptorInfo(_ fd: Int32, url: URL, operation: String) throws -> stat {
        try operations.before(operation, url)
        var value = stat()
        guard fstat(fd, &value) == 0 else { throw posix(operation, url) }
        operations.did(operation, url)
        return value
    }

    private func entryInfo(_ url: URL, under parent: Directory, operation: String) throws -> stat {
        try operations.before(operation, url)
        var value = stat()
        guard fstatat(parent.fd, url.lastPathComponent, &value, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw posix(operation, url)
        }
        operations.did(operation, url)
        return value
    }

    private func verify(_ url: URL, under parent: Directory, expected: Identity, operation: String) throws {
        let value = try entryInfo(url, under: parent, operation: operation)
        let actual = Identity(value)
        guard actual == expected else {
            throw failure(operation, url, "entry identity changed from \(expected) to \(actual)")
        }
        guard expected.type != S_IFREG || value.st_nlink == 1 else {
            throw failure(operation, url, "file link count changed to \(value.st_nlink)")
        }
    }

    private func verifyPNG(_ url: URL, in current: Directory, identity: Identity) throws {
        let operation = "verify snapshot PNG"
        let fd = operations.open(current.fd, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0)
        guard fd >= 0 else { throw posix(operation, url) }
        try SnapshotIPhoneIO.checked({
            let info = try descriptorInfo(fd, url: url, operation: operation)
            guard Identity(info) == identity, info.st_nlink == 1 else {
                throw failure(operation, url, "opened snapshot identity or link count changed")
            }
            let signature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
            var bytes = [UInt8](repeating: 0, count: signature.count)
            let count = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            guard count >= 0 else { throw posix(operation, url) }
            guard count == signature.count, bytes == signature else {
                throw failure(operation, url, "entry has no PNG signature")
            }
        }, closing: { try SnapshotIPhoneIO.close(fd, at: url, operations: operations) })
    }

    private func remove(_ url: URL, under parent: Directory, expected: Identity,
                        directory: Bool, operation: String, verifyParents: () throws -> Void) throws {
        try operations.before(operation, url)
        try verifyParents()
        try verify(url, under: parent, expected: expected, operation: "recheck entry before \(operation)")
        let final = try SnapshotIPhoneIO.requireEntry(url, parent: parent.fd, expected: expected)
        if operation == "discard snapshot", writtenPNGs?.owns(url, info: final) != true {
            throw failure(operation, url, "run write is unproved or replaced")
        }
        guard operations.unlink(parent.fd, url.lastPathComponent, directory ? AT_REMOVEDIR : 0) == 0 else {
            throw posix(operation, url)
        }
        operations.did(operation, url)
    }

    private func list(_ directory: Directory) throws -> [String] {
        let fd = dup(directory.fd)
        guard fd >= 0 else { throw posix("dup current", directory.url) }
        guard let stream = fdopendir(fd) else {
            let error = posix("fdopendir current", directory.url)
            throw SnapshotIPhoneIO.closing(fd, at: directory.url, after: error, operations: operations)
        }
        return try SnapshotIPhoneIO.checked({
            rewinddir(stream)
            var names: [String] = []
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    guard errno == 0 else { throw posix("readdir current", directory.url) }
                    return names.sorted()
                }
                let name = withUnsafeBytes(of: &entry.pointee.d_name) { bytes in
                    String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8)
                }
                guard let name else {
                    throw failure("readdir current", directory.url, "non-UTF-8 entry name")
                }
                if name != "." && name != ".." { names.append(name) }
            }
        }, closing: {
            guard operations.closeStream({ closedir(stream) }) == 0 else {
                throw posix("closedir current", directory.url)
            }
        })
    }

    private func release(_ fd: Int32, at url: URL, into problems: inout Problems) {
        problems.collect {
            guard operations.close(fd) == 0 else { throw posix("close descriptor", url) }
            operations.did("close descriptor", url)
        }
    }

    private func releaseIntermediate(_ fd: Int32, at url: URL) {
        var batch = Problems()
        release(fd, at: url, into: &batch)
        releaseErrors.collect { throw batch }
    }

    private func failure(_ operation: String, _ url: URL, _ condition: String) -> Failure {
        Failure(operation: operation, path: url, condition: condition)
    }

    private func posix(_ operation: String, _ url: URL) -> Failure {
        let code = errno
        return failure(operation, url, "errno \(code) (\(String(cString: strerror(code))))")
    }
}
