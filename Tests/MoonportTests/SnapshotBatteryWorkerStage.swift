import AppKit
import CryptoKit
import Darwin
import SwiftUI
@testable import Moonport

struct BatteryWorkerError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func batteryWorkerRequire(_ condition: @autoclosure () -> Bool, _ reason: String) throws {
    guard condition() else { throw BatteryWorkerError(reason) }
}

func batteryWorkerSHA(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

private func workerPOSIX(_ operation: String) -> BatteryWorkerError {
    let code = errno
    return BatteryWorkerError("\(operation): errno \(code) (\(String(cString: strerror(code))))")
}

struct BatteryWorkerIdentity: Hashable {
    let device: Int64
    let inode: UInt64

    init(_ info: stat) {
        device = Int64(info.st_dev)
        inode = info.st_ino
    }
}

struct BatteryWorkerFileProof {
    let path: String
    let identity: BatteryWorkerIdentity
    let length: Int
    let sha: String

    var json: [String: Any] {
        ["path": path, "device": identity.device, "inode": identity.inode, "length": length, "sha256": sha]
    }
}

final class BatteryWorkerDirectory {
    let path: String
    let descriptor: Int32
    let identity: BatteryWorkerIdentity
    private let parent: BatteryWorkerDirectory?
    private let name: String

    init(path: String, parent: BatteryWorkerDirectory? = nil, child: String? = nil) throws {
        self.path = path
        self.parent = parent
        let name = child ?? path
        self.name = name
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let fd = parent.map { openat($0.descriptor, name, flags) } ?? open(path, flags)
        guard fd >= 0 else { throw workerPOSIX("open directory \(path)") }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let error = workerPOSIX("fstat directory \(path)")
            close(fd)
            throw error
        }
        descriptor = fd
        identity = BatteryWorkerIdentity(info)
        try verify()
    }

    deinit { close(descriptor) }

    var bindings: [[String: Any]] {
        (parent?.bindings ?? []) + [["path": path, "device": identity.device, "inode": identity.inode]]
    }

    func verify() throws {
        try parent?.verify()
        var info = stat()
        let result = parent.map { fstatat($0.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) } ?? lstat(path, &info)
        guard result == 0 else { throw workerPOSIX("stat binding \(path)") }
        try batteryWorkerRequire(info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR)
                                 && BatteryWorkerIdentity(info) == identity, "replaced directory \(path)")
        var canonical = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &canonical) == 0 else { throw workerPOSIX("F_GETPATH \(path)") }
        let actual = String(decoding: canonical.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        try batteryWorkerRequire(actual == path, "noncanonical directory binding \(path)")
    }

    func create(_ child: String) throws -> BatteryWorkerDirectory {
        try verify()
        guard mkdirat(descriptor, child, 0o700) == 0 else { throw workerPOSIX("exclusive directory \(path)/\(child)") }
        return try BatteryWorkerDirectory(path: path + "/" + child, parent: self, child: child)
    }

    func removeIfEmpty() throws {
        guard let parent else { throw BatteryWorkerError("refusing to remove tester directory \(path)") }
        try verify()
        guard unlinkat(parent.descriptor, name, AT_REMOVEDIR) == 0 else { throw workerPOSIX("discard directory \(path)") }
    }

    func entry(_ name: String) throws -> stat {
        try verify()
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw workerPOSIX("file binding \(path)/\(name)")
        }
        return info
    }
}

final class BatteryWorkerFiles {
    let stage: BatteryWorkerDirectory
    private(set) var current: BatteryWorkerDirectory?
    private var owners: [(BatteryWorkerDirectory, String, BatteryWorkerIdentity)] = []
    private var proofs: [BatteryWorkerFileProof] = []
    private var discarded = false
    private var closed = false

    init(stage: BatteryWorkerDirectory) { self.stage = stage }

    func openCurrent() throws {
        current = try stage.create("current")
    }

    func write(_ bytes: Data, name: String, inCurrent: Bool = false) throws {
        guard !closed, !discarded, !bytes.isEmpty, let directory = inCurrent ? current : stage else {
            throw BatteryWorkerError("file write outside open stage")
        }
        try directory.verify()
        let fd = openat(directory.descriptor, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw workerPOSIX("exclusive write \(directory.path)/\(name)") }
        var error: Error?
        do {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw workerPOSIX("stat exclusive \(name)") }
            let identity = BatteryWorkerIdentity(info)
            try batteryWorkerRequire(info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) && info.st_nlink == 1,
                                     "ambiguous exclusive entry \(name)")
            owners.append((directory, name, identity))
            try bytes.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let amount = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                    guard amount > 0 else { throw workerPOSIX("write \(name)") }
                    offset += amount
                }
            }
            let readback = try read(fd, length: bytes.count, name: name)
            try batteryWorkerRequire(readback == bytes, "write readback differs \(name)")
            try check(directory.entry(name), identity: identity, length: bytes.count, name: name)
            let relative = inCurrent ? "current/" + name : name
            proofs.append(BatteryWorkerFileProof(path: relative, identity: identity, length: bytes.count,
                                                 sha: batteryWorkerSHA(bytes)))
        } catch let failure {
            error = failure
        }
        if close(fd) != 0 {
            let closeError = workerPOSIX("close \(name)")
            throw BatteryWorkerError([error.map(String.init(describing:)), String(describing: closeError)]
                .compactMap { $0 }.joined(separator: "; "))
        }
        if let error { throw error }
    }

    func seal(state: String) throws -> [BatteryWorkerFileProof] {
        guard !discarded, !closed, let current else { throw BatteryWorkerError("no open stage to close") }
        try stage.verify()
        try current.verify()
        let png = state + ".png"
        let names = try FileManager.default.contentsOfDirectory(atPath: stage.path)
        let pngs = try FileManager.default.contentsOfDirectory(atPath: current.path)
        try batteryWorkerRequire(Set(names) == ["current", "rendered.tsv", "timing.txt"] && pngs == [png],
                                 "unexpected stage files")
        try batteryWorkerRequire(proofs.map(\.path) == ["current/" + png, "rendered.tsv", "timing.txt"],
                                 "missing or extra stage proof")
        for (proof, owner) in zip(proofs, owners) {
            let (directory, name, identity) = owner
            try check(directory.entry(name), identity: identity, length: proof.length, name: name)
            let fd = openat(directory.descriptor, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw workerPOSIX("reopen \(name)") }
            do {
                let binding = try read(fd, length: proof.length, name: name)
                var info = stat()
                guard fstat(fd, &info) == 0 else { throw workerPOSIX("restat \(name)") }
                try check(info, identity: identity, length: proof.length, name: name)
                try batteryWorkerRequire(batteryWorkerSHA(binding) == proof.sha, "changed stage file \(name)")
            } catch {
                let result = close(fd)
                if result != 0 { throw BatteryWorkerError("\(error); \(workerPOSIX("close \(name)"))") }
                throw error
            }
            guard close(fd) == 0 else { throw workerPOSIX("close \(name)") }
            try check(directory.entry(name), identity: identity, length: proof.length, name: name)
        }
        closed = true
        return proofs
    }

    func discard() -> [String] {
        guard !closed, !discarded else { return [] }
        discarded = true
        var errors: [String] = []
        func attempt(_ action: () throws -> Void) {
            do { try action() } catch { errors.append(String(describing: error)) }
        }
        for (directory, name, identity) in owners.reversed() {
            attempt {
                let info = try directory.entry(name)
                try check(info, identity: identity, length: Int(info.st_size), name: name)
                guard unlinkat(directory.descriptor, name, 0) == 0 else { throw workerPOSIX("discard \(name)") }
            }
        }
        if let current { attempt { try current.removeIfEmpty() } }
        attempt { try stage.removeIfEmpty() }
        return errors
    }

    private func read(_ fd: Int32, length: Int, name: String) throws -> Data {
        var data = Data(count: length)
        try data.withUnsafeMutableBytes { buffer in
            var offset = 0
            while offset < length {
                let amount = pread(fd, buffer.baseAddress!.advanced(by: offset), length - offset, off_t(offset))
                guard amount > 0 else { throw workerPOSIX("readback \(name)") }
                offset += amount
            }
        }
        return data
    }

    private func check(_ info: stat, identity: BatteryWorkerIdentity, length: Int, name: String) throws {
        try batteryWorkerRequire(info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) && info.st_nlink == 1
                                 && BatteryWorkerIdentity(info) == identity && info.st_size == length,
                                 "changed or linked file \(name)")
    }
}

@MainActor
struct BatteryWorkerBody<Content: View>: View {
    let stage: BatteryWorkerStage
    let content: Content

    var body: some View {
        let _ = stage.bodyEvaluated()
        content
    }
}

struct BatteryWorkerCause {
    let phase: String
    let reason: String
    var json: [String: String] { ["phase": phase, "reason": reason] }
}

struct BatteryWorkerFailures {
    private(set) var causes: [BatteryWorkerCause] = []
    var first: BatteryWorkerCause? { causes.first }

    mutating func record(_ error: Error, phase: String) {
        let reason = String(describing: error)
        if !causes.contains(where: { $0.reason == reason }) {
            causes.append(BatteryWorkerCause(phase: phase, reason: reason))
        }
    }
}

struct BatteryWorkerPhases {
    let raw: Bool
    private(set) var seen: [String] = []
    var order: [String] {
        ["setup", "didEnter", "willPrepare", "willMakeBlock", "willSeed"]
        + (raw ? [] : ["didSeed"])
        + ["didPrepare", "didBuild", "didPlace", "detached", "willWrite", "write",
           "fixtureCleanup", "willRestore", "didLeave", "dispatch", "runFinish", "cleanup"]
    }

    mutating func advance(_ name: String) throws {
        try batteryWorkerRequire(seen.count < order.count && order[seen.count] == name,
                                 "unexpected \(name) after \(seen.last ?? "start")")
        seen.append(name)
    }

    func requireDraw() throws {
        let dispatch = order.firstIndex(of: "dispatch")!
        try batteryWorkerRequire(seen == Array(order.prefix(dispatch)), "incomplete dispatch hooks")
    }
}

struct BatteryWorkerDispatchEvidence {
    let entered: String?
    let prepared: String?
    let placed: String?

    func verify(_ expected: String) throws {
        try batteryWorkerRequire(entered == expected && prepared == expected && placed == expected,
                                 "observed dispatch does not prove the planned state")
    }
}

struct BatteryWorkerReleaseEvidence {
    let models: Int
    let hosts: Int
    let windows: Int
    let privateOwners: Int
    let bodies: Int
    let detachedBodies: Int?

    func verify() throws {
        try batteryWorkerRequire(models == 0 && hosts == 0 && windows == 0 && privateOwners == 0,
                                 "live model, host, window or private resources")
        try batteryWorkerRequire(bodies > 0 && detachedBodies == bodies, "missing detach or retired body count changed")
    }

    static func verifyBoundary(sentinelPresent: Bool, sentinelAlive: Bool, appearanceRestored: Bool,
                               trialRestored: Bool, phase: String) throws {
        try batteryWorkerRequire(sentinelPresent && !sentinelAlive, "\(phase): missing pool drain")
        try batteryWorkerRequire(appearanceRestored && trialRestored, "\(phase): appearance or trial not restored")
    }

    static func verifyOutside(runReleased: Bool, inputsReleased: Bool, fixtureClosed: Bool, callbacks: Int,
                              callbackRestored: Bool, scrollerRestored: Bool) throws {
        try batteryWorkerRequire(runReleased && inputsReleased && fixtureClosed, "run, inputs or fixture cleanup incomplete")
        try batteryWorkerRequire(callbackRestored && callbacks == 1, "callback cleanup incomplete")
        try batteryWorkerRequire(scrollerRestored, "scroller cleanup incomplete")
    }
}

@MainActor
private struct BatteryWorkerPreferences {
    let raw: NSDictionary
    let rawAbsent: Set<String>
    let argument: NSDictionary
    let effective: NSDictionary
    let settings: AssessmentSettings
    let choice: LanguageChoice
    let language: AppLanguage
    let forced: Bool
    let sharedRaw: SnapshotBattery.SharedRaw

    init() throws {
        let defaults = UserDefaults.standard
        let keys = Set(SnapshotContentInputs.commonKeys + SnapshotContentInputs.settingsKeys
                       + SnapshotContentInputs.languageKeys)
        let settings = AppSettings.shared
        let layer = BatteryWorkerBoundary.readRaw(keys)
        raw = layer.values
        rawAbsent = layer.absent
        argument = defaults.volatileDomain(forName: UserDefaults.argumentDomain) as NSDictionary
        var values = defaults.dictionaryRepresentation().filter { keys.contains($0.key) }
        values["worker.effective.fast"] = settings.fastIntervalSeconds
        values["worker.effective.appearance"] = settings.appearance.rawValue
        values["worker.effective.orbs"] = settings.orbsEnabled
        values["worker.effective.snapshot"] = settings.snapshotMinutes
        values["worker.effective.notify"] = settings.notifyEnabled.map(\.defaultsKey).sorted()
        effective = values as NSDictionary
        self.settings = settings.assessmentSettings
        choice = L10nStore.shared.choice
        language = L10nStore.shared.language
        forced = VisualFixture.forced
        sharedRaw = SnapshotBattery.SharedRaw()
        try batteryWorkerRequire([raw, effective, argument].allSatisfy { SnapshotSettingsEvidence.rawEqual($0, $0) },
                                 "unsupported settings evidence")
    }

    func verify(whileOverlay: Bool) throws {
        let actual = try Self()
        let expectedArguments = argument.mutableCopy() as! NSMutableDictionary
        if whileOverlay { expectedArguments["AppleShowScrollBars"] = SnapshotEnv.scrollerPinValue }
        try BatteryWorkerBoundary.verifyRaw((raw, rawAbsent), (actual.raw, actual.rawAbsent))
        try batteryWorkerRequire(SnapshotSettingsEvidence.rawEqual(expectedArguments, actual.argument),
                                 "volatile arguments or scroller not restored")
        try batteryWorkerRequire(SnapshotSettingsEvidence.rawEqual(effective, actual.effective)
                                 && settings == actual.settings && sharedRaw == actual.sharedRaw,
                                 "effective settings changed")
        try batteryWorkerRequire(choice == actual.choice && language == actual.language && forced == actual.forced,
                                 "fixture flag or language not restored")
        if whileOverlay {
            try batteryWorkerRequire(NSScroller.preferredScrollerStyle == .overlay, "overlay scroller lost")
        }
    }
}

private final class BatteryWorkerWeak {
    weak var object: AnyObject?
    init(_ object: AnyObject) { self.object = object }
}

@inline(never)
private func batteryWorkerPoolSentinel() -> BatteryWorkerWeak {
    let object = NSObject()
    let sentinel = BatteryWorkerWeak(object)
    _ = Unmanaged.passRetained(object).autorelease()
    return sentinel
}

@MainActor
final class BatteryWorkerStage: SnapshotContentInputs.Observer, SnapshotBattery.Observer, SnapshotLifetime.Probe {
    @TaskLocal static var current: BatteryWorkerStage?

    let state: String
    let entry: SnapshotBattery.Entry
    private(set) var files: BatteryWorkerFiles!
    let reversesOrder = false
    private(set) var failures = BatteryWorkerFailures()
    private(set) var phases: BatteryWorkerPhases
    private(set) var rawSuite: String?
    private(set) var rawDirectory: URL?
    private(set) var rawIdentity: SnapshotBattery.DirectoryIdentity?
    private(set) var normalDirectory: URL?
    private let report: (String, [String: Any]) throws -> Void
    private let retireCheck: () throws -> Void
    private weak var run: SnapshotRun?
    private weak var inputs: SnapshotContentInputs?
    private weak var model: AppModel?
    private weak var host: NSView?
    private weak var window: NSWindow?
    private weak var rawOwner: SnapshotBattery.RawOwner<AppSettings>?
    private weak var privateSettings: AppSettings?
    private var operationSentinel: BatteryWorkerWeak?
    private var restoreSentinel: BatteryWorkerWeak?
    private var preferences: BatteryWorkerPreferences?
    private var prior: NSAppearance?
    private var priorScroller: NSScroller.Style?
    private var previousCallback: (@MainActor (AssessmentSettings) -> Void)?
    private var callbackInstalled = false
    private var callbackCalls = 0
    private var attachments = 0
    private var admissions = 0
    private var finished = false
    private(set) var finishAttempted = false
    private var bodies = 0
    private var detachedBodies: Int?
    private var rawCreated = false
    private var rawOpened = false
    private var closeAttempted = false
    private var rawClosing = false
    private var entered: String?
    private var prepared: String?
    private var placed: String?
    private var fixtureClosed = false

    init(entry: SnapshotBattery.Entry, files: BatteryWorkerFiles,
         report: @escaping (String, [String: Any]) throws -> Void,
         retireCheck: @escaping () throws -> Void) {
        self.entry = entry
        state = entry.name(in: "dark")
        self.files = files
        self.report = report
        self.retireCheck = retireCheck
        phases = BatteryWorkerPhases(raw: entry.roles == [.raw])
    }

    func begin() throws {
        preferences = try BatteryWorkerPreferences()
        prior = NSApplication.shared.appearance
        priorScroller = NSScroller.preferredScrollerStyle
        let settings = AppSettings.shared
        previousCallback = settings.onAssessmentSettingsChange
        settings.onAssessmentSettingsChange = { [weak self] _ in self?.callbackCalls += 1 }
        callbackInstalled = true
    }

    func restoreCallback() {
        guard callbackInstalled else { return }
        AppSettings.shared.onAssessmentSettingsChange = previousCallback
        callbackInstalled = false
        previousCallback = nil
    }

    func phase(_ name: String, _ data: [String: Any] = [:]) throws {
        try requireNoFailure()
        try phases.advance(name)
        do { try report(name, data) } catch {
            failed(error)
            throw error
        }
    }

    func failed(_ error: Error) {
        failures.record(error, phase: phases.seen.last ?? "start")
    }

    private func observe(_ action: () throws -> Void) {
        do { try action() } catch { failed(error) }
    }

    func requireNoFailure() throws {
        if let cause = failures.first { throw BatteryWorkerError(cause.reason) }
    }

    func attach(_ run: SnapshotRun) throws {
        try batteryWorkerRequire(Self.current === self && attachments == 0 && run.out.path == files.stage.path,
                                 "wrong or repeated run attachment")
        try files.stage.verify()
        try batteryWorkerRequire(files.current != nil, "missing exclusive current")
        attachments += 1
        self.run = run
    }

    func bindInputs(_ inputs: SnapshotContentInputs) throws {
        try batteryWorkerRequire(Self.current === self && self.inputs == nil, "repeated input scope")
        self.inputs = inputs
    }

    func admit(_ run: SnapshotRun, state: String) throws {
        try requireNoFailure()
        try batteryWorkerRequire(Self.current === self && self.run === run && self.state == state
                                 && admissions == 0 && !finished, "wrong run, wrong literal state or second snap")
        admissions += 1
    }

    func finish(_ run: SnapshotRun, rows: [String], renderSeconds: Double, stopReason: String?) throws {
        try batteryWorkerRequire(Self.current === self && self.run === run, "wrong finishing run")
        finishAttempted = true
        if let stopReason, failures.first == nil { failed(BatteryWorkerError(stopReason)) }
        if failures.first == nil && !finished {
            observe {
                try batteryWorkerRequire(admissions == 1 && rows == ["\(state)\tok"] && renderSeconds.isFinite
                                         && renderSeconds >= 0, "missing or non-singleton snap at finish")
                let rendered = "\(state)\tok\n# only: \(state)\n# complete 1 states (filtered)\n"
                try files.write(Data(rendered.utf8), name: "rendered.tsv")
                let timing = String(format: "render_seconds: %.1f\n", renderSeconds)
                try files.write(Data(timing.utf8), name: "timing.txt")
                try phase("runFinish")
                finished = true
            }
        } else if failures.first == nil {
            failed(BatteryWorkerError("repeated successful run finish"))
        }
        try requireNoFailure()
    }

    func write(_ png: Data, to destination: URL) throws {
        try requireNoFailure()
        try batteryWorkerRequire(phases.seen.last == "willWrite"
                                 && destination.path == files.stage.path + "/current/\(state).png",
                                 "unexpected worker PNG destination or write phase")
        try files.write(png, name: state + ".png", inCurrent: true)
        try phase("write")
    }

    func didEnter(_ state: String) {
        observe {
            try batteryWorkerRequire(state == self.state && attachments == 1 && admissions == 1
                                     && VisualFixture.forced && L10nStore.shared.choice == .en
                                     && L10nStore.shared.language == .en, "wrong input enter or pins")
            entered = state
            try phase("didEnter", ["state": state, "seed": "en", "forced": true])
        }
    }

    func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws {
        try batteryWorkerRequire(name == state, "wrong Battery prepare state")
        cleanup.register { [weak self] in self?.fixtureCleanup() }
        let shared = SnapshotBattery.SharedRaw()
        if let raw = shared.stored {
            try batteryWorkerRequire(CFGetTypeID(raw) == CFBooleanGetTypeID(), "shared Raw preference is mistyped")
        }
        try phase("willPrepare", ["state": name, "sharedEffective": shared.effective,
                                  "sharedStored": String(describing: shared.stored)])
    }

    func willMakeBlock() { observe { try phase("willMakeBlock") } }

    func willSeed(_ role: SnapshotBattery.Role) {
        observe {
            try batteryWorkerRequire(entry.roles == [role] && L10nStore.shared.language == .en, "wrong Battery seed")
            try phase("willSeed", ["role": role.rawValue, "language": "en"])
        }
    }

    func didSeed(_ model: AppModel) {
        observe {
            try batteryWorkerRequire(!phases.raw && model.settings === AppSettings.shared, "unexpected model seed")
            let directory = model.reportFileURL.deletingLastPathComponent()
            let namespace = directory.deletingLastPathComponent()
            try batteryWorkerRequire(namespace.deletingLastPathComponent().path == files.stage.path
                                     && namespace.lastPathComponent.hasPrefix("content-")
                                     && UUID(uuidString: String(namespace.lastPathComponent.dropFirst(8))) != nil
                                     && UUID(uuidString: directory.lastPathComponent) != nil, "wrong Normal model namespace")
            try SnapshotContentInputs.requireAbsent(directory, context: "uncreated Normal namespace")
            normalDirectory = directory
            self.model = model
            try phase("didSeed", ["directory": directory.path, "sharedSettings": true])
        }
    }

    func didPrepare(_ fixture: SnapshotBattery.Fixture) throws {
        try requireNoFailure()
        try batteryWorkerRequire(fixture.entry == entry && fixture.models.count == 1
                                 && L10nStore.shared.language == .en, "wrong Battery fixture")
        let model = fixture.models[0]
        var evidence: [String: Any] = ["state": state, "models": 1, "display": "en"]
        if phases.raw {
            guard let raw = fixture.raw, let identity = raw.identity, let settings = raw.settings else {
                throw BatteryWorkerError("Raw owner acquisition not proved")
            }
            let stored = raw.storedRaw as? NSNumber
            try batteryWorkerRequire(raw.suite == rawSuite && raw.directory == rawDirectory && rawCreated && rawOpened
                                     && settings !== AppSettings.shared && model.settings === settings
                                     && model.reportFileURL.deletingLastPathComponent() == raw.directory
                                     && settings.batteryShowsRawMac && stored.map { CFGetTypeID($0) == CFBooleanGetTypeID()
                                        && $0.boolValue } == true,
                                     "Raw settings, model or directory binding")
            let prefix = "MoonportTests.settings.\(getpid())."
            try batteryWorkerRequire(raw.suite.hasPrefix(prefix)
                                     && UUID(uuidString: String(raw.suite.dropFirst(prefix.count))) != nil,
                                     "Raw suite lacks PID and UUID")
            rawOwner = raw
            privateSettings = settings
            rawIdentity = identity
            self.model = model
            evidence["raw"] = ["suite": raw.suite, "directory": raw.directory.path, "device": Int64(identity.device),
                               "inode": identity.inode, "stored": true, "privateSettings": true]
        } else {
            try batteryWorkerRequire(fixture.raw == nil && self.model === model && rawDirectory == nil && rawSuite == nil,
                                     "Normal model or Raw ownership mismatch")
            evidence["raw"] = NSNull()
        }
        prepared = fixture.entry.name(in: "dark")
        try phase("didPrepare", evidence)
    }

    func didBuild(_ fixture: SnapshotBattery.Fixture) {
        observe {
            try batteryWorkerRequire(fixture.entry == entry && fixture.models.count == 1 && fixture.models[0] === model,
                                     "wrong built fixture")
            try phase("didBuild", ["state": state])
        }
    }

    func didPlace(_ host: NSView, _ window: NSWindow) throws {
        try retireCheck()
        try batteryWorkerRequire(host.superview === window.contentView && host.window === window
                                 && !window.isVisible && window.backingScaleFactor == 2
                                 && NSApplication.shared.appearance?.name == .darkAqua
                                 && host.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                                 && SnapshotReadiness.current?.mode == .candidate
                                 && SnapshotReadiness.current?.state == state && model != nil, "wrong view placement or trial")
        self.host = host
        self.window = window
        placed = SnapshotReadiness.current?.state
        operationSentinel = batteryWorkerPoolSentinel()
        try batteryWorkerRequire(operationSentinel?.object != nil, "operation sentinel initially dead")
        try phase("didPlace", ["state": state, "appearance": "dark", "scale": 2,
                               "attached": true, "visible": false, "trial": "candidate", "sentinelLive": true])
    }

    func detached(_ host: NSView, _ window: NSWindow) {
        observe {
            try batteryWorkerRequire(self.host === host && self.window === window && host.superview == nil
                                     && host.window == nil && window.contentView == nil && !window.isVisible
                                     && bodies > 0 && detachedBodies == nil, "unproved detach or no active bodies")
            detachedBodies = bodies
            try phase("detached", ["bodies": bodies, "hostRemoved": true, "windowClosed": true])
        }
    }

    func bodyEvaluated() {
        bodies += 1
        if detachedBodies != nil { failed(BatteryWorkerError("retired body evaluated")) }
    }

    func willWrite() {
        observe {
            try batteryWorkerRequire(SnapshotReadiness.current == nil && detachedBodies == bodies,
                                     "trial or active view at willWrite")
            try phase("willWrite", ["trialRestored": true])
        }
    }

    private func fixtureCleanup() {
        observe {
            try verifyRawRemoval()
            fixtureClosed = true
            try phase("fixtureCleanup", ["rawRemoved": phases.raw, "suiteCleared": phases.raw])
        }
    }

    func willRestore() {
        observe {
            try verifyReleased()
            try BatteryWorkerReleaseEvidence.verifyBoundary(sentinelPresent: operationSentinel != nil,
                sentinelAlive: operationSentinel?.object != nil, appearanceRestored: NSApplication.shared.appearance?.name == .darkAqua,
                trialRestored: SnapshotReadiness.current == nil, phase: "willRestore")
            restoreSentinel = batteryWorkerPoolSentinel()
            try batteryWorkerRequire(restoreSentinel?.object != nil, "restoration sentinel initially dead")
            try phase("willRestore", ["poolDrained": true, "sentinelLive": true, "appearance": "dark", "survivors": 0])
        }
    }

    func didLeave(_ state: String) {
        observe {
            try verifyReleased()
            try batteryWorkerRequire(state == self.state, "wrong input leave")
            try BatteryWorkerReleaseEvidence.verifyBoundary(sentinelPresent: restoreSentinel != nil,
                sentinelAlive: restoreSentinel?.object != nil, appearanceRestored: NSApplication.shared.appearance === prior,
                trialRestored: SnapshotReadiness.current == nil, phase: "didLeave")
            try preferences?.verify(whileOverlay: true)
            try batteryWorkerRequire(preferences != nil && callbackCalls == 0, "missing or active callback sentinel")
            AppSettings.shared.onAssessmentSettingsChange?(AppSettings.shared.assessmentSettings)
            try batteryWorkerRequire(callbackCalls == 1, "callback did not restore deliberate delivery")
            try phase("didLeave", ["state": state, "poolDrained": true, "appearanceRestored": true,
                                   "rawRestored": true, "effectiveRestored": true, "callbackCalls": callbackCalls])
        }
    }

    func dispatchReturned() throws {
        try phases.requireDraw()
        try dispatchEvidence.verify(state)
        try phase("dispatch", ["familyDisposal": true])
    }

    var dispatchEvidence: BatteryWorkerDispatchEvidence {
        BatteryWorkerDispatchEvidence(entered: entered, prepared: prepared, placed: placed)
    }

    func finalize() throws -> [BatteryWorkerFileProof] {
        try retireCheck()
        try verifyRawRemoval()
        try verifyReleased()
        try BatteryWorkerReleaseEvidence.verifyOutside(runReleased: run == nil, inputsReleased: inputs == nil,
            fixtureClosed: fixtureClosed, callbacks: callbackCalls, callbackRestored: !callbackInstalled,
            scrollerRestored: NSScroller.preferredScrollerStyle == priorScroller)
        try batteryWorkerRequire(finished && NSApplication.shared.appearance === prior && SnapshotReadiness.current == nil,
                                 "incomplete run finish, appearance or trial")
        try preferences?.verify(whileOverlay: false)
        try phase("cleanup", ["scrollerRestored": true, "survivors": 0, "callbackCalls": 1,
                              "bodies": bodies, "retiredBodies": 0])
        let proofs = try files.seal(state: state)
        files = nil
        preferences = nil
        prior = nil
        priorScroller = nil
        return proofs
    }

    func verifyRetired() throws {
        try requireNoFailure()
        try verifyReleased()
    }

    var cleanupCounts: [String: Int] {
        ["attach": attachments, "admit": admissions, "bodies": bodies,
         "retiredBodies": bodies - (detachedBodies ?? 0), "callbackCalls": callbackCalls,
         "survivors": 0, "poolDrains": 2, "fixtureCleanups": 1, "leaves": 1]
    }

    private func verifyReleased() throws {
        let privateOwners = (rawOwner == nil ? 0 : 1) + (privateSettings == nil ? 0 : 1)
        try BatteryWorkerReleaseEvidence(models: model == nil ? 0 : 1, hosts: host == nil ? 0 : 1,
                                         windows: window == nil ? 0 : 1, privateOwners: privateOwners,
                                         bodies: bodies, detachedBodies: detachedBodies).verify()
    }

    private func verifyRawRemoval() throws {
        if rawCreated, let rawDirectory {
            try SnapshotContentInputs.requireAbsent(rawDirectory, context: "Raw directory removal")
        }
        if rawOpened, let rawSuite {
            try batteryWorkerRequire(closeAttempted
                                     && UserDefaults.standard.persistentDomain(forName: rawSuite)?.isEmpty != false,
                                     "Raw suite removal unproved")
        }
    }

    func unwind() {
        restoreCallback()
        observe { try verifyRawRemoval() }
        if let files {
            for error in files.discard() { failed(BatteryWorkerError(error)) }
        }
    }

    func observingRawOperations() -> SnapshotBattery.RawOperations<AppSettings> {
        let live = BatteryWorkerBoundary.rawOperations?() ?? SnapshotBattery.RawOperations<AppSettings>.live
        return .init(temporaryDirectory: live.temporaryDirectory, domain: { name in
            self.rawSuite = self.rawSuite ?? name
            let domain = live.domain(name)
            if self.rawClosing && domain?.isEmpty == false {
                self.failed(BatteryWorkerError("Raw suite removal left stored keys in \(name)"))
            }
            return domain
        }, openSuite: { name in
            guard let suite = live.openSuite(name) else { return nil }
            self.rawOpened = true
            return .init(configure: suite.configure, remove: {
                self.closeAttempted = true
                self.rawClosing = true
                do { try suite.remove() } catch { self.failed(error); throw error }
            })
        }, identity: { directory in
            self.rawDirectory = self.rawDirectory ?? directory
            do {
                let identity = try live.identity(directory)
                if self.rawCreated && self.rawIdentity == nil {
                    self.rawIdentity = identity
                } else if let expected = self.rawIdentity, identity != expected {
                    self.failed(BatteryWorkerError("Raw directory identity changed before removal"))
                }
                return identity
            } catch {
                self.failed(error)
                throw error
            }
        }, createDirectory: { directory in
            try live.createDirectory(directory)
            self.rawCreated = true
        }, removeDirectory: { directory in
            do { try live.removeDirectory(directory) } catch { self.failed(error); throw error }
        })
    }
}
