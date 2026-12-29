import Darwin
import Foundation
import ImageIO
import SwiftUI
import Synchronization
import Testing
@testable import Moonport

extension SerialTests {
    @Suite @MainActor
    struct SnapshotIPhoneCorrectionTests {
        @Test(.enabled(if: correctionV1))
        func runWriteOwnership() throws {
            try SnapshotIPhoneCorrectionChecks.ownership(live: false)
            try SnapshotIPhoneCorrectionChecks.obstructedWrite()
        }

        @Test func birthHookSubstitution() throws {
            try SnapshotIPhoneCorrectionChecks.births()
        }

        @Test(.enabled(if: correctionV1))
        func descriptorPrecedence() throws {
            try SnapshotIPhoneCorrectionChecks.descriptors()
        }

        @Test func argumentOrderSensitivity() {
            typealias Arguments = SnapshotIPhoneArguments
            let sam = IPhoneModel.fixtureSamKey
            func health(_ percent: Int) -> IPhoneDeviceRecord {
                let point = BatteryPoint(day: "2026-01-15", cycles: 269, healthPercent: percent,
                                         maxCapacityMAh: nil, designCapacityMAh: 5030, source: "import")
                return IPhoneDeviceRecord(id: sam, name: "Sam", lastSeen: VisualFixture.referenceDate,
                                          battery: [point], keptArchives: [])
            }
            let correct = [health(76), health(80)]
            let healthSlots = correct.flatMap { value in
                [Arguments.Event("record", .record(value)), Arguments.Event("snapshot", .snapshot(nil))]
            }
            func compareHealth(_ records: [IPhoneDeviceRecord]) -> Bool {
                Arguments.compare(healthSlots) {
                    for value in records {
                        _ = Arguments.pass("record", value)
                        _ = Arguments.pass("snapshot", IPhoneSnapshot?.none)
                    }
                }
            }
            #expect(compareHealth(correct))
            #expect(!compareHealth(Array(correct.reversed())))
            #expect(!compareHealth([correct[0]]))
            #expect(!compareHealth(correct + [correct[1]]))
            #expect(!compareHealth([correct[0], health(81)]))

            let build = IPSWBuild(buildID: "23E254", version: "26.4.1", isAppleTarget: true)
            let size: Int64 = 9_412_345_678
            func confirm(_ bytes: Int64, _ lowSpace: SpaceLevel?, _ blocked: IPSWError?) -> IPSWConfirm {
                IPSWConfirm(build: build, fileName: "iPhone18,2_26.4.1_23E254_Restore.ipsw",
                            host: "updates.cdn-apple.com", size: size, available: bytes, total: 245_000_000_000,
                            checks: [], blocked: blocked, lowSpace: lowSpace, lowPercent: 20,
                            destination: URL(fileURLWithPath: "/Users/fixture/Downloads"))
            }
            let confirmations = [
                confirm(120_000_000_000, nil, nil), confirm(30_000_000_000, .low, nil),
                confirm(6_000_000_000, .critical, .notEnoughSpace(needed: size, available: 6_000_000_000)),
            ]
            let confirmSlots = confirmations.map { Arguments.Event("c", .confirm($0)) }
            func compareConfirmations(_ values: [IPSWConfirm]) -> Bool {
                Arguments.compare(confirmSlots) {
                    for value in values { _ = Arguments.pass("c", value) }
                }
            }
            #expect(compareConfirmations(confirmations))
            for (first, second) in [(0, 1), (0, 2), (1, 2)] {
                var exchanged = confirmations
                exchanged.swapAt(first, second)
                #expect(!compareConfirmations(exchanged))
            }
            #expect(!compareConfirmations(Array(confirmations.dropLast())))
            #expect(!compareConfirmations(confirmations + [confirmations[0]]))
            var changed = confirmations
            changed[0].available = nil
            #expect(!compareConfirmations(changed))
        }
    }
}

private var correctionV1: Bool {
    let env = ProcessInfo.processInfo.environment
    return env[SnapshotReadiness.environmentKey] == "candidate"
        && env["MACDASH_SNAPSHOTS_ONLY"] == "fixture-selected-*"
        && env["MACDASH_LIVE"] == nil && env["MACDASH_SNAPSHOTS"] == nil
}

@MainActor
enum SnapshotIPhoneCorrectionChecks {
    private typealias Archive = SnapshotIPhoneArchive

    private static let state = "content-iphone-import-dark"
    private static let prior = "fixture-selected-control-dark"
    private static let cause = "prior correction setup failure"
    private static let closeOperation = "close descriptor"

    @MainActor
    private enum Adapter: CaseIterable {
        case candidate, control

        func handle(_ owner: Archive, problems: Archive.Problems, run: SnapshotRun, setup: Error? = nil) throws {
            switch self {
            case .candidate: try owner.handleCandidateClose(problems, in: run)
            case .control: try owner.handleControl(problems, setup: setup, in: run)
            }
        }

        func priorPrimary(_ error: Archive.Failure) -> String {
            switch self {
            case .candidate: SnapshotIPhoneCorrectionChecks.secondary(error)
            case .control: "SNAPSHOT-CLEANUP secondary: \(SnapshotIPhoneCorrectionChecks.resource(error))"
            }
        }
    }

    @MainActor
    private struct Trial {
        let scratch: URL
        let run: SnapshotRun
        let archives: URL
        let current: URL
        let sentinel: URL
        let trace: Trace
        let owner: Archive

        init(scratch: URL, printReadings: Bool) throws {
            self.scratch = scratch
            let out = scratch.appendingPathComponent("output", isDirectory: true)
            archives = scratch.appendingPathComponent("archives", isDirectory: true)
            try directory(out)
            try directory(archives)
            run = try SnapshotRun(out: out)
            current = out.appendingPathComponent("current", isDirectory: true)
            sentinel = out.appendingPathComponent("outside")
            try Data([42]).write(to: sentinel, options: .withoutOverwriting)
            trace = Trace(printReadings: printReadings)
            owner = Archive(state: state, alex: IPhoneModel.fixtureAlexKey, kept: IPhoneModel.fixtureAlexKeptArchive,
                            parent: archives, component: "owned", operations: trace.operations)
        }

        func acquire() throws { try owner.acquire(in: run, exclusiveOutput: run.out) }

        func verifyExit() throws {
            let reports = trace.reports
            let events = trace.events
            let closes = trace.closes
            owner.closeOnExit()
            #expect(trace.reports == reports && trace.events == events && trace.closes == closes)
            #expect(trace.openDescriptors.isEmpty)
            #expect(try Data(contentsOf: sentinel) == Data([42]))
            for file in ["rendered.tsv", "timing.txt", "results.tsv"] {
                #expect(absent(run.out.appendingPathComponent(file)))
            }
        }
    }

    @MainActor
    private final class Trace {
        struct Event: Equatable {
            let operation: String
            let path: String
        }

        struct Close: Equatable {
            let fd: Int32
            let path: String
            let real: Int32
            let injected: Int32?
        }

        let printReadings: Bool
        var events: [Event] = []
        var reports: [String] = []
        var unlinks: [String] = []
        var removed: [String] = []
        var closes: [Close] = []
        var openDescriptors: [Int32: String] = [:]
        var births: [Archive.Identity] = []
        var birthPaths: [String] = []
        var pins: [Archive.Identity] = []
        var streams = 0
        var failStream = false
        var operation = ""
        var path = ""
        var before: (String, URL) throws -> Void = { _, _ in }
        var did: (String, URL) -> Void = { _, _ in }
        var closeFault: (String, String, Bool) -> Int32? = { _, _, _ in nil }

        init(printReadings: Bool) { self.printReadings = printReadings }

        func attempts(_ operation: String) -> [String] {
            events.filter { $0.operation == operation }.map(\.path)
        }

        var operations: Archive.Operations {
            Archive.Operations(before: { op, url in
                self.operation = op
                self.path = url.path
                self.events.append(Event(operation: op, path: url.path))
                try self.before(op, url)
            }, did: { op, url in
                self.operation = op
                self.path = url.path
                if op == "mkdir" {
                    if let info = try? info(url) {
                        self.births.append(Archive.Identity(info))
                        self.birthPaths.append(url.path)
                        if self.printReadings {
                            let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                            #expect(fd >= 0)
                            if fd >= 0 {
                                var opened = stat()
                                #expect(fstat(fd, &opened) == 0)
                                #expect(Archive.Identity(opened) == Archive.Identity(info))
                                #expect(Darwin.close(fd) == 0)
                                print("IPHONE-BIRTH independent path=\(url.path) opened=\(Archive.Identity(opened)) entry=\(Archive.Identity(info))")
                            }
                        }
                    } else {
                        Issue.record("missing created directory \(url.path)")
                    }
                }
                self.did(op, url)
            }, report: { self.reports.append($0) }, closeStream: { closeStream in
                self.streams += 1
                let status = closeStream()
                #expect(status == 0)
                if self.failStream && status == 0 {
                    errno = ENOBUFS
                    return -1
                }
                return status
            }, open: { parent, name, flags, mode in
                let fd = openat(parent, name, flags, mode)
                if fd >= 0 {
                    let path = name == "/" ? "/" : self.childPath(parent, name)
                    #expect(self.openDescriptors.updateValue(path, forKey: fd) == nil)
                }
                return fd
            }, unlink: { parent, name, flags in
                let path = self.childPath(parent, name)
                self.unlinks.append(path)
                let result = unlinkat(parent, name, flags)
                let saved = errno
                if result == 0 { self.removed.append(path) }
                errno = saved
                return result
            }, close: { fd in
                let openedPath = self.openDescriptors.removeValue(forKey: fd)
                let tracked = openedPath != nil
                let path: String
                if !tracked {
                    var opened = stat()
                    #expect(fstat(fd, &opened) == 0)
                    let identity = Archive.Identity(opened)
                    let index = self.births.firstIndex(of: identity)
                    #expect(index != nil)
                    path = index.map { self.birthPaths[$0] } ?? ""
                    self.pins.append(identity)
                    if self.printReadings { print("IPHONE-BIRTH pin path=\(path) identity=\(identity)") }
                } else {
                    path = openedPath!
                }
                let injected = self.closeFault(path, self.operation, !tracked)
                let status = Darwin.close(fd)
                let saved = errno
                #expect(status == 0)
                let probe = fcntl(fd, F_GETFD)
                let probeErrno = errno
                #expect(probe == -1 && probeErrno == EBADF)
                self.closes.append(Close(fd: fd, path: path, real: status, injected: injected))
                if self.printReadings {
                    print("IPHONE-CLOSE fd=\(fd) path=\(path) status=\(status) injected=\(String(describing: injected)) probe=\(probe):\(probeErrno)")
                }
                if status == 0, let injected {
                    errno = injected
                    return -1
                }
                errno = saved
                return status
            })
        }

        private func childPath(_ parent: Int32, _ name: String) -> String {
            let base = openDescriptors[parent]
            #expect(base != nil)
            return (base == "/" ? "" : base ?? "") + "/" + name
        }
    }

    static func live() throws {
        try ownership(live: true)
    }

    private static func withTrial(_ printReadings: Bool = false, _ body: (Trial) throws -> Void) throws {
        let root = try Archive.temporaryParent().get()
            .appendingPathComponent("moonport-iphone-correction-\(UUID().uuidString)", isDirectory: true)
        try directory(root)
        defer { try? FileManager.default.removeItem(at: root) }
        let trial = try Trial(scratch: root, printReadings: printReadings)
        defer {
            trial.owner.closeOnExit()
            trial.trace.before = { _, _ in }
            trial.trace.did = { _, _ in }
            trial.trace.closeFault = { _, _, _ in nil }
        }
        try body(trial)
    }

    private static func directory(_ url: URL) throws {
        guard mkdir(url.path, 0o700) == 0 else { throw failure("test mkdir", url, errno) }
    }

    private static func info(_ url: URL) throws -> stat {
        var result = stat()
        guard lstat(url.path, &result) == 0 else { throw failure("test lstat", url, errno) }
        return result
    }

    private static func absent(_ url: URL) -> Bool {
        var entry = stat()
        return lstat(url.path, &entry) == -1 && errno == ENOENT
    }

    private static func failure(_ operation: String, _ url: URL, _ code: Int32) -> Archive.Failure {
        Archive.Failure(operation: operation, path: url, condition: "errno \(code) (\(String(cString: strerror(code))))")
    }

    private static func secondary(_ error: Archive.Failure) -> String {
        "IPHONE-CLEANUP \(state) secondary: \(error)"
    }

    private static func secondary(_ operation: String, _ url: URL, _ condition: String) -> String {
        secondary(Archive.Failure(operation: operation, path: url, condition: condition))
    }

    private static func resource(_ error: Archive.Failure) -> String { "\(state): iPhone resource failure: \(error)" }

    private static func tinyPNG() throws -> Data {
        let bytes = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGMQMgn7DwAClAGcHVtGXwAAAABJRU5ErkJggg=="))
        let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 1 && image.height == 1)
        return bytes
    }

    private static func printMetadata(_ url: URL, _ info: stat, owns: Bool) {
        print("IPHONE-WRITE path=\(url.path) identity=\(Archive.Identity(info)) generation=\(info.st_gen) "
              + "birth=\(info.st_birthtimespec.tv_sec).\(info.st_birthtimespec.tv_nsec) "
              + "modification=\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec) "
              + "change=\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec) bytes=\(info.st_size) links=\(info.st_nlink) owns=\(owns)")
    }

    private enum OwnershipFault: CaseIterable {
        case none, extra, replacement, differentRun, failedWrite, afterPreflight
    }

    static func ownership(live: Bool) throws {
        let bytes = try tinyPNG()
        let faults: [OwnershipFault] = live ? [.none, .extra, .replacement] : OwnershipFault.allCases
        for adapter in Adapter.allCases {
            for mutation in ["same", "earlier", "extra"] {
                try withTrial(live) { trial in
                    let names = live ? ["content-iphone-identity-dark.png", "content-iphone-import-dark.png"]
                                     : ["fixture-selected-a-dark.png", "fixture-selected-b-dark.png"]
                    let first = trial.current.appendingPathComponent(names[0])
                    let second = trial.current.appendingPathComponent(names[1])
                    let extra = trial.current.appendingPathComponent("fixture-selected-extra-dark.png")
                    let target = mutation == "earlier" ? first : second
                    let other = mutation == "earlier" ? second : first
                    try trial.run.writtenPNGs.write(bytes, to: first)
                    try trial.acquire()
                    try trial.run.writtenPNGs.write(bytes, to: second)
                    let original = try info(target)
                    let directoryBefore = try info(trial.current)
                    #expect(trial.run.writtenPNGs.owns(target, info: original))
                    let root = Archive.Identity(try info(trial.run.out))
                    var mutations = 0
                    trial.trace.did = { operation, url in
                        guard operation == "preflight snapshot", url.path == second.path else { return }
                        mutations += 1
                        do {
                            if mutation == "extra" {
                                try bytes.write(to: extra, options: .withoutOverwriting)
                            } else {
                                let handle = try FileHandle(forWritingTo: target)
                                defer { do { try handle.close() } catch { Issue.record(error) } }
                                _ = try handle.seekToEnd()
                                try handle.write(contentsOf: Data([42]))
                            }
                        } catch { Issue.record(error) }
                    }
                    let primary = failure(closeOperation, trial.owner.file, EIO)
                    trial.trace.closeFault = { path, _, _ in path == trial.owner.file.path ? EIO : nil }
                    let problems = trial.owner.closeProblems()
                    #expect(problems.errors.map(String.init(describing:)) == [primary.description])
                    let caught = #expect(throws: WindowCaptureError.self) {
                        try adapter.handle(trial.owner, problems: problems, run: trial.run)
                    }
                    #expect(caught?.description == resource(primary))
                    #expect(mutations == 1 && trial.trace.streams == 2)
                    #expect(trial.trace.attempts("preflight snapshot") == [first.path, second.path])
                    #expect(trial.trace.attempts("preflight discard") == [trial.current.path])
                    #expect(trial.trace.attempts("observe discard") == [trial.current.path])
                    #expect(trial.trace.attempts("discard snapshot").isEmpty)
                    #expect(trial.trace.attempts("discard current").isEmpty)
                    #expect(trial.trace.unlinks.allSatisfy { !$0.hasPrefix(trial.current.path) })
                    #expect(Archive.Identity(try info(trial.run.out)) == root)
                    let directoryAfter = try info(trial.current)
                    #expect(Archive.Identity(directoryAfter) == Archive.Identity(directoryBefore))
                    let final = try info(target)
                    #expect(Archive.Identity(final) == Archive.Identity(original))
                    #expect(final.st_nlink == 1)
                    #expect(try Data(contentsOf: other) == bytes)
                    let refusal: String
                    if mutation == "extra" {
                        #expect(try Data(contentsOf: extra) == bytes)
                        #expect(try Data(contentsOf: target) == bytes)
                        #expect(!trial.run.writtenPNGs.owns(extra, info: try info(extra)))
                        refusal = secondary("preflight discard", trial.current, "output or directory contents changed")
                    } else {
                        #expect(directoryBefore.st_mtimespec.tv_sec == directoryAfter.st_mtimespec.tv_sec)
                        #expect(directoryBefore.st_mtimespec.tv_nsec == directoryAfter.st_mtimespec.tv_nsec)
                        #expect(directoryBefore.st_ctimespec.tv_sec == directoryAfter.st_ctimespec.tv_sec)
                        #expect(directoryBefore.st_ctimespec.tv_nsec == directoryAfter.st_ctimespec.tv_nsec)
                        #expect(final.st_size == original.st_size + 1)
                        #expect(try Data(contentsOf: target) == bytes + Data([42]))
                        #expect(!trial.run.writtenPNGs.owns(target, info: final))
                        refusal = secondary("preflight snapshot", target, "run write is unproved or replaced")
                    }
                    #expect(trial.trace.reports == [refusal, secondary("observe discard", trial.current, "current remains")])
                    if live {
                        printMetadata(target, original, owns: true)
                        printMetadata(target, final, owns: trial.run.writtenPNGs.owns(target, info: final))
                        printMetadata(trial.current, directoryBefore, owns: false)
                        printMetadata(trial.current, directoryAfter, owns: false)
                        print("IPHONE-PREFLIGHT adapter=\(adapter) mutation=\(mutation) names=\(try FileManager.default.contentsOfDirectory(atPath: trial.current.path).sorted()) reports=\(trial.trace.reports)")
                    }
                    try trial.verifyExit()
                }
            }
            for fault in faults {
                try withTrial(live) { trial in
                    let first = trial.current.appendingPathComponent(live ? "content-iphone-import-dark.png" : "fixture-selected-a-dark.png")
                    let second = trial.current.appendingPathComponent(live ? "content-iphone-identity-dark.png" : "fixture-selected-b-dark.png")
                    let foreign = trial.current.appendingPathComponent(live ? second.lastPathComponent : "fixture-selected-foreign-dark.png")
                    let offside = trial.scratch.appendingPathComponent("offside")
                    let originalRoot = Archive.Identity(try info(trial.run.out))
                    try trial.run.writtenPNGs.write(bytes, to: first)
                    let original = try info(first)
                    try trial.acquire()
                    if fault != .extra || !live {
                        if fault == .differentRun {
                            let another = try SnapshotRun(out: trial.run.out)
                            try another.writtenPNGs.write(bytes, to: second)
                            #expect(another.writtenPNGs.owns(second, info: try info(second)))
                        } else {
                            try trial.run.writtenPNGs.write(bytes, to: second)
                            #expect(trial.run.writtenPNGs.owns(second, info: try info(second)))
                        }
                    }
                    #expect(trial.run.writtenPNGs.owns(first, info: original))
                    #expect(try Data(contentsOf: first) == bytes && original.st_size == bytes.count && original.st_nlink == 1)
                    let identity = Archive.Identity(original)
                    let replace = {
                        try FileManager.default.moveItem(at: first, to: offside)
                        try bytes.write(to: first, options: .withoutOverwriting)
                        let replacement = try info(first)
                        #expect(Archive.Identity(replacement) != identity)
                        #expect(!trial.run.writtenPNGs.owns(first, info: replacement) && replacement.st_nlink == 1)
                        if live { printMetadata(first, replacement, owns: false) }
                    }
                    if live { printMetadata(first, original, owns: true) }
                    var refused = first
                    switch fault {
                    case .none: break
                    case .extra:
                        try bytes.write(to: foreign, options: .withoutOverwriting)
                        let extra = try info(foreign)
                        #expect(extra.st_nlink == 1 && extra.st_size == bytes.count && Archive.Identity(extra) != identity)
                        #expect(!trial.run.writtenPNGs.owns(foreign, info: extra))
                        if live { printMetadata(foreign, extra, owns: false) }
                        refused = foreign
                    case .replacement: try replace()
                    case .differentRun:
                        #expect(!trial.run.writtenPNGs.owns(second, info: try info(second)))
                        refused = second
                    case .failedWrite:
                        try FileManager.default.moveItem(at: first, to: offside)
                        try directory(first)
                        #expect(throws: NSError.self) { try trial.run.writtenPNGs.write(bytes, to: first) }
                        try FileManager.default.removeItem(at: first)
                        let staged = try #require(FileManager.default.contentsOfDirectory(at: trial.current, includingPropertiesForKeys: nil)
                            .first { $0.path != second.path })
                        try FileManager.default.moveItem(at: staged, to: first)
                        #expect(!trial.run.writtenPNGs.owns(first, info: try info(first)))
                    case .afterPreflight:
                        trial.trace.before = { operation, url in
                            if operation == "discard snapshot", url.path == second.path {
                                try FileManager.default.moveItem(at: second, to: offside)
                                try bytes.write(to: second, options: .withoutOverwriting)
                                #expect(Archive.Identity(try info(second)) != Archive.Identity(try info(offside)))
                            }
                        }
                    }

                    let closeError = failure(closeOperation, trial.owner.file, EIO)
                    trial.trace.closeFault = { path, _, _ in path == trial.owner.file.path ? EIO : nil }
                    let problems = trial.owner.closeProblems()
                    #expect(problems.errors.map(String.init(describing:)) == [closeError.description])
                    let caught = #expect(throws: WindowCaptureError.self) {
                        try adapter.handle(trial.owner, problems: problems, run: trial.run)
                    }
                    #expect(caught?.description == resource(closeError))
                    #expect(trial.trace.attempts("preflight discard") == [trial.current.path])
                    #expect(trial.trace.attempts("observe discard") == [trial.current.path])
                    #expect(Archive.Identity(try info(trial.run.out)) == originalRoot)
                    let outputUnlinks = trial.trace.unlinks.filter { $0 == trial.current.path || $0.hasPrefix(trial.current.path + "/") }
                    switch fault {
                    case .none:
                        #expect(absent(trial.current) && trial.trace.reports.isEmpty)
                        let expected = live ? [second.path, first.path, trial.current.path]
                                            : [first.path, second.path, trial.current.path]
                        #expect(outputUnlinks == expected)
                    case .afterPreflight:
                        #expect(outputUnlinks == [first.path, trial.current.path])
                        #expect(trial.trace.removed.filter { $0.hasPrefix(trial.current.path) } == [first.path] && absent(first))
                        #expect(try Data(contentsOf: second) == bytes && Data(contentsOf: offside) == bytes)
                        #expect(trial.trace.reports.count == 3)
                        #expect(trial.trace.reports.first?.contains("recheck entry before discard snapshot \(second.path): entry identity changed") == true)
                        #expect(trial.trace.reports.last == secondary("observe discard", trial.current, "current remains"))
                    default:
                        #expect(outputUnlinks.isEmpty)
                        #expect(try Data(contentsOf: first) == bytes && Data(contentsOf: second) == bytes)
                        if fault == .extra { #expect(try Data(contentsOf: foreign) == bytes) }
                        if fault == .replacement || fault == .failedWrite { #expect(try Data(contentsOf: offside) == bytes) }
                        #expect(trial.trace.reports == [
                            secondary("preflight snapshot", refused, "run write is unproved or replaced"),
                            secondary("observe discard", trial.current, "current remains"),
                        ])
                    }
                    if live {
                        let remaining = absent(trial.current) ? [] : try FileManager.default.contentsOfDirectory(atPath: trial.current.path).sorted()
                        print("IPHONE-DISCARD adapter=\(adapter) fault=\(fault) primary=\(caught?.description ?? "none") "
                              + "current=\(trial.current.path) remaining=\(remaining) reports=\(trial.trace.reports)")
                    }
                    try trial.verifyExit()
                }
            }
        }
    }

    static func obstructedWrite() throws {
        try withTrial { trial in
            let bytes = try tinyPNG()
            let final = trial.current.appendingPathComponent(prior + ".png")
            let moved = trial.scratch.appendingPathComponent("first-write")
            try trial.run.writtenPNGs.write(bytes, to: final)
            let before = try info(final)
            try FileManager.default.moveItem(at: final, to: moved)
            try directory(final)
            let obstruction = Archive.Identity(try info(final))
            let error = try #require(#expect(throws: NSError.self) { try trial.run.writtenPNGs.write(bytes, to: final) })
            #expect(Archive.Identity(try info(final)) == obstruction)
            #expect(!trial.run.writtenPNGs.owns(final, info: before))
            #expect(error.domain == NSCocoaErrorDomain && error.code == 512)
            #expect(error.userInfo[NSFilePathErrorKey] as? String == final.path)
            let underlying = try #require(error.userInfo[NSUnderlyingErrorKey] as? NSError)
            #expect(underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(EISDIR))
            let diagnostic = String(describing: error)
            #expect(diagnostic.hasPrefix("Error Domain=NSCocoaErrorDomain Code=512 "))
            #expect(SnapshotWriteCause.matches(diagnostic, finalPath: final.path))
            try SnapshotWriteCause.checkControls(diagnostic, finalPath: final.path)
            #expect(diagnostic.contains(#/NSUnderlyingError=[^{]*\{Error Domain=NSPOSIXErrorDomain Code=21 /#))
            print("IPHONE-OBSTRUCTED-WRITE \(diagnostic)")
        }
    }

    static func births() throws {
        for root in [true, false] {
            for hook in ["mkdir", "identify directory entry", "open owned directory"] {
                try withTrial { trial in
                    let device = trial.owner.file.deletingLastPathComponent()
                    let target = root ? trial.owner.root : device
                    let offside = trial.scratch.appendingPathComponent("original")
                    var old: Archive.Identity?
                    var replacement: Archive.Identity?
                    let substitute: (String, URL) throws -> Void = { operation, url in
                        guard operation == hook, url.path == target.path else { return }
                        old = Archive.Identity(try info(target))
                        try FileManager.default.moveItem(at: target, to: offside)
                        try directory(target)
                        replacement = Archive.Identity(try info(target))
                    }
                    if hook == "identify directory entry" {
                        trial.trace.before = substitute
                    } else {
                        trial.trace.did = { operation, url in
                            do { try substitute(operation, url) }
                            catch { Issue.record("substitution failed: \(error)") }
                        }
                    }
                    let error = #expect(throws: Archive.Failure.self) { try trial.acquire() }
                    #expect(error?.path.path == target.path && error?.condition.contains("identity changed") == true)
                    let cleanup = trial.owner.closeProblems()
                    #expect(cleanup.errors.count == (root ? 1 : 2))
                    #expect(cleanup.errors.first.map(String.init(describing:)) ==
                            "remove owned directory \(target.path): ownership is unproved")
                    if !root {
                        #expect(cleanup.errors.last.map(String.init(describing:)) ==
                                failure("remove owned directory", trial.owner.root, ENOTEMPTY).description)
                    }
                    #expect(trial.trace.attempts("create file").isEmpty)
                    #expect(trial.trace.attempts("mkdir") == (root ? [target.path] : [trial.owner.root.path, target.path]))
                    #expect(!trial.trace.unlinks.contains(target.path))
                    #expect(try Archive.Identity(info(target)) == replacement && Archive.Identity(info(offside)) == old && old != replacement)
                    #expect(trial.trace.pins == trial.trace.births)
                    trial.owner.closeOnExit()
                    try trial.verifyExit()
                }
            }
        }
    }

    private static func latch(_ run: SnapshotRun) {
        let count = Mutex(0)
        let diagnostic = "\(prior): snapshot failed, run stopped: \(cause)"
        withKnownIssue("Deliberate correction setup failure") {
            run.snap("fixture-selected-control", "dark", width: 460, control: { () }, prepare: { _ in
                throw WindowCaptureError(description: cause)
            }) { _ in Color.clear }
        } matching: { issue in
            guard case .unconditional = issue.kind, issue.comments.count == 1,
                  issue.comments.first?.rawValue == diagnostic else { return false }
            return count.withLock {
                $0 += 1
                return $0 == 1
            }
        }
        #expect(count.withLock { $0 } == 1)
    }

    static func descriptors() throws {
        let bytes = try tinyPNG()
        let traversals: [Adapter?] = [nil, .candidate, .control]
        for adapter in traversals {
            try withTrial { trial in
                let png = trial.current.appendingPathComponent(prior + ".png")
                try trial.run.writtenPNGs.write(bytes, to: png)
                let predecessor = trial.scratch.deletingLastPathComponent()
                let successor = trial.scratch
                let first = failure(closeOperation, predecessor, EIO)
                let later = failure(closeOperation, successor, ENOSPC)
                if adapter != nil { try trial.acquire() }
                let closed = adapter == nil ? nil : trial.owner.closeProblems()
                var armed = false
                trial.trace.before = { operation, _ in
                    if operation == (adapter == nil ? "bind output" : "reopen output") { armed = true }
                }
                trial.trace.closeFault = { path, _, _ in
                    if adapter != nil && path == trial.current.path { return EBUSY }
                    guard armed else { return nil }
                    if path == predecessor.path { return EIO }
                    if path == successor.path {
                        armed = false
                        return ENOSPC
                    }
                    return nil
                }
                if let adapter {
                    let rollback = try #require(closed)
                    #expect(rollback.errors.isEmpty)
                    let caught = #expect(throws: WindowCaptureError.self) {
                        try adapter.handle(trial.owner, problems: rollback, run: trial.run)
                    }
                    #expect(caught?.description == resource(failure(closeOperation, trial.current, EBUSY)))
                    #expect(trial.trace.attempts("reopen output") == [trial.run.out.path])
                    #expect(trial.trace.attempts("observe discard") == [trial.current.path])
                    #expect(trial.trace.reports == [secondary(first), secondary(later),
                                                   secondary("observe discard", trial.current, "current remains")])
                } else {
                    let error = #expect(throws: Archive.Problems.self) { try trial.acquire() }
                    #expect(error?.errors.map(String.init(describing:)) == [first.description, later.description])
                    #expect(trial.trace.attempts("bind current").isEmpty)
                    #expect(trial.owner.closeProblems().errors.isEmpty)
                    trial.owner.closeOnExit()
                    #expect(trial.trace.reports.isEmpty)
                }
                let failed = trial.trace.closes.filter { $0.injected != nil }
                let expectedPaths = (adapter == nil ? [] : [trial.current.path]) + [predecessor.path, successor.path]
                let expectedCodes: [Int32] = (adapter == nil ? [] : [EBUSY]) + [EIO, ENOSPC]
                #expect(failed.map(\.path) == expectedPaths)
                #expect(failed.compactMap(\.injected) == expectedCodes)
                #expect(failed.allSatisfy { $0.real == 0 })
                #expect(trial.trace.unlinks.allSatisfy { !$0.hasPrefix(trial.current.path) })
                #expect(try Data(contentsOf: png) == bytes)
                try trial.verifyExit()
            }
        }
        for adapter in Adapter.allCases {
            for latched in [false, true] {
                for fault in [OutputFault.current, .output, .both] {
                    try outputClose(adapter, latched: latched, fault: fault, bytes: bytes)
                }
                if adapter == .control || latched {
                    try earlierSetup(adapter, latched: latched, bytes: bytes)
                }
            }
            for fault in [DisposalFault.reopen, .rootSwap, .currentSwap, .verifyAndClose, .png, .stream, .observation] {
                try disposalClose(adapter, fault: fault, bytes: bytes)
            }
        }
        for fault in [AcquisitionFault.predecessor, .verification, .pin, .archiveFile, .archiveDirectory, .partialBinding, .fallback] {
            try acquisitionClose(fault, bytes: bytes)
        }
    }

    private enum OutputFault { case current, output, both }
    private static func outputClose(_ adapter: Adapter, latched: Bool, fault: OutputFault, bytes: Data) throws {
        try withTrial { trial in
            let png = trial.current.appendingPathComponent(prior + ".png")
            try trial.run.writtenPNGs.write(bytes, to: png)
            try trial.acquire()
            if latched { latch(trial.run) }
            let problems = trial.owner.closeProblems()
            #expect(problems.errors.isEmpty)
            let current = failure(closeOperation, trial.current, EIO)
            let output = failure(closeOperation, trial.run.out, ENOSPC)
            var injections: [String: Int32] = [:]
            if fault != .output { injections[trial.current.path] = EIO }
            if fault != .current { injections[trial.run.out.path] = ENOSPC }
            trial.trace.closeFault = { path, _, _ in injections.removeValue(forKey: path) }
            let caught = #expect(throws: WindowCaptureError.self) {
                try adapter.handle(trial.owner, problems: problems, run: trial.run)
            }
            let primary = fault == .output ? output : current
            let secondaryErrors = fault == .both ? [secondary(output)] : []
            if latched {
                #expect(caught?.description == "snapshot run stopped at \(prior): \(cause); rendered.tsv not written")
                #expect(trial.trace.reports == [adapter.priorPrimary(primary)] + secondaryErrors)
            } else {
                #expect(caught?.description == resource(primary))
                #expect(trial.trace.reports == secondaryErrors)
            }
            #expect(injections.isEmpty)
            #expect(trial.trace.attempts("preflight discard") == (latched ? [] : [trial.current.path]))
            #expect(trial.trace.attempts("observe discard") == [trial.current.path])
            #expect(absent(trial.current))
            try trial.verifyExit()
        }
    }

    private static func earlierSetup(_ adapter: Adapter, latched: Bool, bytes: Data) throws {
        try withTrial { trial in
            let png = trial.current.appendingPathComponent(prior + ".png")
            try trial.run.writtenPNGs.write(bytes, to: png)
            let device = trial.owner.file.deletingLastPathComponent()
            let setup = failure("create file", trial.owner.file, EIO)
            let rollback = failure("remove owned directory", device, EPERM)
            let rootResidue = failure("remove owned directory", trial.owner.root, ENOTEMPTY)
            let current = failure(closeOperation, trial.current, ENOSPC)
            let output = failure(closeOperation, trial.run.out, EBUSY)
            trial.trace.before = { operation, url in
                if operation == "create file" { throw setup }
                if operation == "remove owned directory", url.path == device.path { throw rollback }
            }
            let error = #expect(throws: Archive.Failure.self) { try trial.acquire() }
            #expect(error?.description == setup.description)
            let problems = trial.owner.closeProblems()
            #expect(problems.errors.map(String.init(describing:)) == [rollback.description, rootResidue.description])
            if adapter == .candidate {
                let count = Mutex(0)
                let diagnostic = "\(prior): snapshot failed, run stopped: \(setup)"
                withKnownIssue("Deliberate correction archive setup failure") {
                    trial.run.snap("fixture-selected-control", "dark", width: 460, control: { () }, prepare: { _ in
                        throw setup
                    }) { _ in Color.clear }
                } matching: { issue in
                    guard case .unconditional = issue.kind, issue.comments.map(\.rawValue) == [diagnostic] else { return false }
                    return count.withLock { $0 += 1; return $0 == 1 }
                }
                #expect(count.withLock { $0 } == 1)
            } else if latched {
                latch(trial.run)
            }
            var releasing = false
            trial.trace.closeFault = { path, _, _ in
                guard releasing else { return nil }
                if path == trial.current.path { return ENOSPC }
                if path == trial.run.out.path { return EBUSY }
                return nil
            }
            trial.trace.before = { operation, url in
                if operation == "observe discard" {
                    releasing = true
                    throw failure(operation, url, EACCES)
                }
            }

            let caught = #expect(throws: WindowCaptureError.self) {
                try adapter.handle(trial.owner, problems: problems, run: trial.run, setup: setup)
            }
            let observation = secondary(failure("observe discard", trial.current, EACCES))
            let stopCause = adapter == .candidate ? setup.description : cause
            let stop = "snapshot run stopped at \(prior): \(stopCause); rendered.tsv not written"
            #expect(caught?.description == (latched ? stop : resource(setup)))
            let callback = latched && adapter == .control ? [adapter.priorPrimary(setup)] : []
            #expect(trial.trace.reports == callback + [secondary(rollback), secondary(rootResidue), observation,
                                                       secondary(current), secondary(output)])
            #expect(trial.trace.attempts("preflight discard") == (latched ? [] : [trial.current.path]))
            #expect(absent(trial.current))
            #expect(trial.trace.attempts("observe discard") == [trial.current.path])
            try trial.verifyExit()
        }
    }

    private enum DisposalFault { case reopen, rootSwap, currentSwap, verifyAndClose, png, stream, observation }
    private static func disposalClose(_ adapter: Adapter, fault: DisposalFault, bytes: Data) throws {
        try withTrial { trial in
            let png = trial.current.appendingPathComponent(prior + ".png")
            try trial.run.writtenPNGs.write(bytes, to: png)
            try trial.acquire()
            let proof = try #require(trial.owner.outputProof)
            let moved = trial.scratch.appendingPathComponent("moved")
            let problems = trial.owner.closeProblems()
            #expect(problems.errors.isEmpty)

            if fault == .observation {
                var injected = false
                trial.trace.closeFault = { path, operation, _ in
                    guard !injected, path == trial.run.out.path, operation == "observe discard" else { return nil }
                    injected = true
                    return EIO
                }
                // Observation sees the still-present current before its own release fails.
                let combined = #expect(throws: Archive.Problems.self) {
                    try trial.owner.observeDiscard(proof)
                }
                #expect(combined?.errors.map(String.init(describing:)) == [
                    "observe discard \(trial.current.path): current remains",
                    failure(closeOperation, trial.run.out, EIO).description,
                ])
                #expect(try Data(contentsOf: png) == bytes)
                try FileManager.default.removeItem(at: trial.current)
                injected = false
                let sole = #expect(throws: Archive.Failure.self) { try trial.owner.observeDiscard(proof) }
                #expect(sole?.description == failure(closeOperation, trial.run.out, EIO).description)
                trial.owner.closeOnExit()
                try trial.verifyExit()
                return
            }

            let first = failure(closeOperation, trial.current, EBUSY)
            var primaryInjected = false
            var secondaryInjected = false
            trial.trace.closeFault = { path, operation, _ in
                if !primaryInjected, path == trial.current.path {
                    primaryInjected = true
                    return EBUSY
                }
                if !secondaryInjected,
                   (fault == .png && path == png.path ||
                    fault == .reopen && operation == "reopen output" ||
                    fault == .verifyAndClose && operation == "recheck output" && path == trial.run.out.path) {
                    secondaryInjected = true
                    return EIO
                }
                return nil
            }
            trial.trace.failStream = fault == .stream
            trial.trace.before = { operation, _ in
                let swapRoot = fault == .rootSwap && operation == "reopen output"
                let swapCurrent = fault == .currentSwap && operation == "reopen current"
                let swapDuringVerify = fault == .verifyAndClose && operation == "recheck output"
                guard swapRoot || swapCurrent || swapDuringVerify, absent(moved) else { return }
                let target = swapCurrent ? trial.current : trial.run.out
                try FileManager.default.moveItem(at: target, to: moved)
                try directory(target)
                if !swapCurrent {
                    try directory(trial.current)
                    try Data([42]).write(to: trial.sentinel, options: .withoutOverwriting)
                }
            }
            let caught = #expect(throws: WindowCaptureError.self) {
                try adapter.handle(trial.owner, problems: problems, run: trial.run)
            }
            #expect(caught?.description == resource(first))
            #expect(trial.trace.unlinks.allSatisfy { !$0.hasPrefix(trial.current.path) })
            let savedPNG = switch fault {
            case .rootSwap, .verifyAndClose: moved.appendingPathComponent("current").appendingPathComponent(png.lastPathComponent)
            case .currentSwap: moved.appendingPathComponent(png.lastPathComponent)
            default: png
            }
            #expect(try Data(contentsOf: savedPNG) == bytes)
            let expected: String
            switch fault {
            case .reopen:
                let slash = URL(fileURLWithPath: "/", isDirectory: true)
                let successor = "/" + (try #require(trial.run.out.pathComponents.dropFirst().first))
                let failures = trial.trace.closes.filter { $0.injected != nil }
                #expect(failures.map(\.path) == [trial.current.path, slash.path])
                #expect(failures.compactMap(\.injected) == [EBUSY, EIO])
                let i = try #require(trial.trace.closes.firstIndex { $0.injected == EIO })
                let cleanup = try #require(trial.trace.closes.dropFirst(i + 1).first)
                #expect(cleanup.path == successor && cleanup.real == 0 && cleanup.injected == nil)
                expected = secondary(failure(closeOperation, slash, EIO))
                #expect(trial.trace.reports == [expected, secondary("observe discard", trial.current, "current remains")])
            case .rootSwap: expected = secondary("reopen output", trial.run.out, "output identity changed")
            case .currentSwap: expected = secondary("reopen current", trial.current, "current identity changed")
            case .verifyAndClose: expected = secondary("recheck output", trial.run.out, "directory identity changed")
            case .png: expected = secondary(failure(closeOperation, png, EIO))
            case .stream: expected = secondary(failure("closedir current", trial.current, ENOBUFS))
            case .observation: return
            }
            #expect(trial.trace.reports.first == expected)
            #expect(trial.trace.attempts("reopen output") == [trial.run.out.path])
            #expect(trial.trace.attempts("observe discard") == [trial.current.path])
            #expect(trial.trace.reports.count == (fault == .verifyAndClose ? 3 : 2))
            if fault == .verifyAndClose { #expect(trial.trace.reports.dropFirst().first == secondary(failure(closeOperation, trial.run.out, EIO))) }
            if fault == .stream { #expect(trial.trace.streams == 1) }
            try trial.verifyExit()
        }
    }

    private enum AcquisitionFault { case predecessor, verification, pin, archiveFile, archiveDirectory, partialBinding, fallback }
    private static func acquisitionClose(_ fault: AcquisitionFault, bytes: Data) throws {
        if fault == .partialBinding {
            try withTrial { trial in
                let png = trial.current.appendingPathComponent(prior + ".png")
                try trial.run.writtenPNGs.write(bytes, to: png)
                let root = Archive.Identity(try info(trial.run.out))
                let child = Archive.Identity(try info(trial.current))
                let setup = failure("bind current", trial.current, EACCES)
                let later = failure(closeOperation, trial.run.out, EIO)
                let refusals = [
                    secondary("discard current", trial.run.out, "output ownership is unproved"),
                    secondary("observe discard", trial.run.out, "output ownership is unproved"),
                ]
                trial.trace.before = { operation, url in
                    if operation == "bind current", url.path == trial.current.path { throw setup }
                }
                trial.trace.closeFault = { path, _, _ in
                    guard path == trial.run.out.path else { return nil }
                    #expect(trial.trace.reports == refusals)
                    return EIO
                }
                let thrown = #expect(throws: Archive.Failure.self) { try trial.acquire() }
                let actual = try #require(thrown)
                #expect(actual.description == setup.description)
                #expect(trial.trace.attempts("bind output") == [trial.run.out.path])
                #expect(trial.trace.attempts("bind current") == [trial.current.path])
                #expect(trial.owner.outputProof == nil)
                let held = try #require(trial.trace.openDescriptors.first)
                #expect(trial.trace.openDescriptors.count == 1 && held.value == trial.run.out.path)
                let rollback = trial.owner.closeProblems()
                #expect(rollback.errors.isEmpty && trial.trace.reports.isEmpty)
                #expect(trial.trace.openDescriptors == [held.key: trial.run.out.path])
                let caught = #expect(throws: WindowCaptureError.self) {
                    try Adapter.control.handle(trial.owner, problems: rollback, run: trial.run, setup: actual)
                }
                #expect(caught?.description == resource(setup))
                #expect(trial.trace.reports == refusals + [secondary(later)])
                let releases = trial.trace.closes.filter { $0.path == trial.run.out.path }
                #expect(releases.count == 1)
                let release = try #require(releases.first)
                #expect(release.fd == held.key && release.real == 0 && release.injected == EIO)
                #expect(trial.trace.closes.compactMap(\.injected) == [EIO])
                #expect(trial.trace.attempts("preflight discard").isEmpty && trial.trace.unlinks.isEmpty)
                #expect(Archive.Identity(try info(trial.run.out)) == root)
                #expect(Archive.Identity(try info(trial.current)) == child)
                #expect(try Data(contentsOf: png) == bytes)
                try trial.verifyExit()
            }
        }
        // Retain the original unbound control for comparison with partial binding.
        try withTrial { trial in
            let png = trial.current.appendingPathComponent(prior + ".png")
            try trial.run.writtenPNGs.write(bytes, to: png)
            var injected = false
            trial.trace.closeFault = { path, operation, pin in
                guard !injected else { return nil }
                let matches = switch fault {
                case .predecessor, .partialBinding: operation == "bind output" && path == "/"
                case .verification: operation == "recheck archive parent" && path == trial.archives.path
                case .pin: pin
                case .archiveFile: path == trial.owner.file.path
                case .archiveDirectory: path == trial.owner.root.path && operation == "remove owned directory"
                case .fallback: path == trial.current.path
                }
                guard matches else { return nil }
                injected = true
                return EIO
            }
            let acquireFailure = [AcquisitionFault.predecessor, .verification, .pin, .partialBinding].contains(fault)
            let resourcePath = switch fault {
            case .predecessor, .partialBinding: URL(fileURLWithPath: "/", isDirectory: true)
            case .verification: trial.archives
            case .pin, .archiveDirectory: trial.owner.root
            case .archiveFile: trial.owner.file
            case .fallback: trial.current
            }
            let close = failure(closeOperation, resourcePath, EIO)

            if acquireFailure {
                let error = #expect(throws: Archive.Failure.self) { try trial.acquire() }
                #expect(error?.description == close.description)
                if fault == .predecessor || fault == .partialBinding {
                    #expect(trial.trace.attempts("bind current").isEmpty)
                    let successor = "/" + (try #require(trial.run.out.pathComponents.dropFirst().first))
                    #expect(trial.trace.closes.map(\.path) == ["/", successor])
                    #expect(trial.trace.closes.map(\.injected) == [EIO, nil])
                    #expect(trial.trace.closes.allSatisfy { $0.real == 0 })
                    #expect(trial.trace.unlinks.isEmpty)
                    #expect(try Data(contentsOf: png) == bytes)
                }
                let rollback = trial.owner.closeProblems()
                #expect(rollback.errors.isEmpty)
                if fault == .partialBinding {
                    let actual = try #require(error)
                    let caught = #expect(throws: WindowCaptureError.self) {
                        try Adapter.control.handle(trial.owner, problems: rollback, run: trial.run, setup: actual)
                    }
                    #expect(caught?.description == resource(close))
                    #expect(trial.trace.reports == [
                        secondary("discard current", trial.run.out, "output ownership is unproved"),
                        secondary("observe discard", trial.run.out, "output ownership is unproved"),
                    ])
                    #expect(try trial.trace.attempts("preflight discard").isEmpty && Data(contentsOf: png) == bytes)
                } else {
                    trial.owner.closeOnExit()
                    #expect(trial.trace.reports.isEmpty)
                }
            } else {
                try trial.acquire()
                if fault == .fallback {
                    let escaping = WindowCaptureError(description: "earlier escaping error")
                    let caught = #expect(throws: WindowCaptureError.self) {
                        defer { trial.owner.closeOnExit() }
                        throw escaping
                    }
                    #expect(caught?.description == escaping.description)
                    #expect(trial.trace.reports == [secondary(close)])
                    #expect(try Data(contentsOf: png) == bytes)
                } else {
                    let problems = trial.owner.closeProblems()
                    #expect(problems.errors.map(String.init(describing:)) == [close.description])
                    let caught = #expect(throws: WindowCaptureError.self) {
                        try Adapter.candidate.handle(trial.owner, problems: problems, run: trial.run)
                    }
                    #expect(caught?.description == resource(close))
                    #expect(trial.trace.reports.isEmpty && absent(trial.current))
                }
            }
            #expect(injected)
            try trial.verifyExit()
        }
    }
}
