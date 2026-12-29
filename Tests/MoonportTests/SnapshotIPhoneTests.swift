import AppKit
import Darwin
import SwiftUI
import Synchronization
import Testing
@testable import Moonport

private typealias Phone = SnapshotIPhone
private typealias Archive = SnapshotIPhoneArchive
private let failureFilters = ["content-iphone-import-dark", "content-iphone-identity-dark"]
private let preWorkCause = "injected iPhone pre-work failure"
private let setupCause = "injected iPhone setup failure"
private let importState = "content-iphone-import-dark"
private let priorState = "fixture-selected-control-dark"
private let orderFilters = [
    "content-iphone-tiles-dark", "content-iphone-menu-dark", "content-iphone-battery-dark",
    "content-iphone-history-ranges-dark", "content-iphone-logs-dark", "content-iphone-logs-actions-dark",
    "content-iphone-import-dark", "content-iphone-identity-dark", "content-iphone-firmware-download-dark",
    "content-iphone-firmware-confirm-dark", "content-iphone-tile-health-light", "content-iphone-menu-narrow-light",
    "content-iphone-notices-light", "content-iphone-history-light", "content-iphone-history-sparse-light",
    "content-iphone-import-light", "content-iphone-firmware-light", "content-iphone-firmware-download-light",
    "content-iphone-firmware-download-resume-light", "content-iphone-firmware-narrow-light", "content-iphone-dialogs-light",
]
private let reversedFilters = Array(orderFilters.prefix(10).reversed()) + Array(orderFilters.suffix(11).reversed())

private let expectedBases = [
    "tiles", "tile-health", "menu", "menu-narrow", "notices", "battery", "history", "history-ranges",
    "history-sparse", "logs", "logs-actions", "import", "identity", "firmware", "firmware-download",
    "firmware-download-resume", "firmware-narrow", "firmware-confirm", "dialogs",
].map { "content-iphone-\($0)" }

private let expectedRoles = [
    "tiles", "tileHealth", "menuAlex", "menuSam", "", "battery", "history", "historyRanges", "",
    "logsArchive logsLoading logsDisconnected logsEmpty logsPending",
    "actionsLiveLookup actionsOpen actionsCopyFailed actionsConsoleFailed actionsSaving actionsPending actionsArchive actionsArchiveLookup",
    "importCopying importTrashFailed importExtracting importSuccess importFailed importCancelled importWaiting importCreating importReady importAmbiguous importRequestFailed importDisconnected importDeleted importDeleteFailed importInterrupted",
    "identityWide identityNarrow identityLoading identityDisconnected identityWaitingStorage",
    "firmwareIdle firmwareChecking firmwareApple firmwareBoth firmwareLegacy firmwareErrors firmwareUnlisted firmwareSam firmwareNoIdentifier",
    "downloadPreparing downloadRunning downloadPaused downloadInterrupted downloadVerifying downloadFinished downloadGone downloadCancelled downloadFailed downloadBusySam",
    "resumeRelaunched resumeQuit resumeOutdated resumeRejected resumeNoSpace resumeSam",
    "narrowBoth narrowDownloading", "confirm confirmLow confirmBlocked", "",
].map { $0.split(separator: " ").map(String.init) }

extension SerialTests {
    @Suite @MainActor
    struct SnapshotIPhoneTests {
        @Test func inventoryPreservesIPhoneNamesRolesAndInputs() {
            let kinds: [Phone.Kind] = [
                .tiles, .tileHealth, .menu, .menuNarrow, .notices, .battery, .history, .historyRanges, .historySparse,
                .logs, .logsActions, .imports, .identity, .firmware, .firmwareDownload, .firmwareDownloadResume,
                .firmwareNarrow, .firmwareConfirm, .dialogs,
            ]
            let entries = Phone.inventory()
            let widths: [CGFloat] = [1134, 1134, 1134, 900, 1134, 1134, 1134, 1134, 1134, 1134, 1134, 1134,
                                     1264, 1134, 1134, 1134, 760, 600, 460]
            #expect(entries.map(\.base) == expectedBases)
            #expect(entries.map(\.kind) == kinds)
            #expect(entries.map(\.captureWidth) == widths)
            #expect(entries.map { $0.roles.map(\.rawValue) } == expectedRoles)
            #expect(entries.map(\.roles.count) == [1, 1, 1, 1, 0, 1, 1, 1, 0, 5, 8, 15, 5, 9, 10, 6, 2, 3, 0])
            #expect(entries.flatMap(\.roles).count == 70)
            let expectedCards: [Phone.CardInputs.Phones] = [
                .both, .sam, .alex, .sam, .none, .alex, .both, .both, .none, .alex, .alex, .alex,
                .alex, .both, .both, .both, .alex, .none, .none,
            ]
            #expect(entries.map(\.cards.phones) == expectedCards)
            #expect(entries.compactMap(\.cards.height) == [760, 760])
            #expect(entries.compactMap(\.cards.asking) == [true] && entries[2].cards.asking == true)
            #expect(entries.compactMap(\.cards.hover) == [100] && entries[6].cards.hover == 100)
            #expect(entries[7].cards.ranges == [.month, .quarter, .year])
            #expect(entries[8].cards.ranges == [.month, .halfYear])
            #expect(entries.filter(\.cards.usesLongArchive).map(\.kind) == [.imports, .dialogs])
            for reversed in [false, true] {
                let actual = ["dark", "light"].flatMap { theme in Phone.inventory(reversed: reversed).map { $0.name(in: theme) } }
                let bases = reversed ? Array(expectedBases.reversed()) : expectedBases
                let expected = ["dark", "light"].flatMap { theme in bases.map { "\($0)-\(theme)" } }
                #expect(actual == expected && Set(actual).count == 38)
                #expect(actual.filter { orderFilters.contains($0) } == (reversed ? reversedFilters : orderFilters))
            }
        }

        @Test func archiveAcquiresAndRollsBackExclusiveEntries() throws {
            try withPhoneRun { run, parent in
                let trace = ResourceTrace()
                let owner = phoneArchive(parent, trace: trace)
                defer { owner.closeOnExit() }
                try owner.acquire(in: run, exclusiveOutput: run.out)
                let alex = owner.file.deletingLastPathComponent()
                #expect(trace.created.map(\.operation) == ["mkdir", "mkdir", "create file"])
                #expect(trace.created.map(\.url.path) == [owner.root.path, alex.path, owner.file.path])
                #expect(trace.mkdirModes == [0o700, 0o700])
                #expect(trace.fileOpens == [O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC])
                #expect(trace.fileModes == [0o600])
                #expect(trace.directoryOpens.allSatisfy { $0 & (O_DIRECTORY | O_NOFOLLOW) == O_DIRECTORY | O_NOFOLLOW })
                #expect(try metadata(owner.root).st_mode & 0o777 == 0o700)
                #expect(try metadata(alex).st_mode & 0o777 == 0o700)
                let file = try metadata(owner.file)
                #expect(file.st_mode & S_IFMT == S_IFREG && file.st_mode & 0o777 == 0o600 && file.st_size == 0 && file.st_nlink == 1)
                #expect(try items(owner.root) == [alex.lastPathComponent])
                #expect(try items(alex) == [owner.file.lastPathComponent])
                try owner.close()
                #expect(trace.removed.map(\.url.path) == [owner.file.path, alex.path, owner.root.path])
                #expect(trace.unlinkFlags == [0, AT_REMOVEDIR, AT_REMOVEDIR])
                #expect(absent(owner.root) && absent(owner.file))
                try FileManager.default.createDirectory(at: owner.root, withIntermediateDirectories: false)
                let count = trace.events.count
                try owner.close()
                #expect(trace.events.count == count && !absent(owner.root))
                owner.closeOnExit()
                trace.verifyClosed()
            }

            let steps: [(String, String, Bool, Bool, Bool)] = [
                ("bind output", "output", false, false, false),
                ("bind current", "current", false, false, false),
                ("open archive parent", "archives", false, false, false),
                ("mkdir", "owned", false, false, false),
                ("identify directory entry", "owned", true, false, false),
                ("open owned directory", "owned", true, false, false),
                ("fstat child directory", "owned", true, false, false),
                ("mkdir", IPhoneModel.fixtureAlexKey, false, false, false),
                ("identify directory entry", IPhoneModel.fixtureAlexKey, true, true, false),
                ("open owned directory", IPhoneModel.fixtureAlexKey, true, true, false),
                ("fstat child directory", IPhoneModel.fixtureAlexKey, true, true, false),
                ("create file", IPhoneModel.fixtureAlexKeptArchive, false, false, false),
                ("identify file descriptor", IPhoneModel.fixtureAlexKeptArchive, true, true, true),
                ("identify file entry", IPhoneModel.fixtureAlexKeptArchive, true, true, true),
            ]
            for (operation, leaf, rootRemains, alexRemains, fileRemains) in steps {
                try withPhoneRun { run, parent in
                    let trace = ResourceTrace()
                    trace.inject = { op, url in
                        if op == operation && url.lastPathComponent == leaf { throw injected(op, url) }
                    }
                    let owner = phoneArchive(parent, trace: trace)
                    defer { owner.closeOnExit() }
                    let error = #expect(throws: Archive.Failure.self) { try owner.acquire(in: run, exclusiveOutput: run.out) }
                    #expect(error?.operation == operation && error?.path.lastPathComponent == leaf)
                    let cleanup = owner.closeProblems()
                    let alex = owner.file.deletingLastPathComponent()
                    #expect(absent(owner.root) == !rootRemains && absent(alex) == !alexRemains && absent(owner.file) == !fileRemains)
                    #expect((cleanup.first != nil) == rootRemains)
                    #expect(absent(run.out.appendingPathComponent("rendered.tsv")))
                    owner.closeOnExit()
                    trace.verifyClosed()
                }
            }

            for collision in ["root", "device", "file"] {
                try withPhoneRun { run, parent in
                    let trace = ResourceTrace()
                    let owner = phoneArchive(parent, trace: trace)
                    defer { owner.closeOnExit() }
                    let alex = owner.file.deletingLastPathComponent()
                    let target = collision == "root" ? owner.root : collision == "device" ? alex : owner.file
                    trace.inject = { operation, url in
                        guard url.path == target.path, operation == "mkdir" || operation == "create file" else { return }
                        if collision == "file" { try Data([8]).write(to: url) }
                        else { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
                    }
                    let error = #expect(throws: Archive.Failure.self) { try owner.acquire(in: run, exclusiveOutput: run.out) }
                    #expect(error?.path.path == target.path && error?.condition.contains("errno \(EEXIST)") == true)
                    _ = owner.closeProblems()
                    #expect(!absent(target))
                    #expect(!trace.removed.contains { $0.url.path == target.path })
                    owner.closeOnExit()
                    trace.verifyClosed()
                }
            }

            try withPhoneRun { run, parent in
                for component in ["", ".", "..", "part/child", "part\0child"] {
                    let trace = ResourceTrace()
                    let owner = Archive(state: importState, alex: IPhoneModel.fixtureAlexKey,
                                        kept: IPhoneModel.fixtureAlexKeptArchive, parent: parent,
                                        component: component, operations: trace.operations)
                    defer { owner.closeOnExit() }
                    let error = #expect(throws: Archive.Failure.self) {
                        try owner.acquire(in: run, exclusiveOutput: run.out)
                    }
                    #expect(error?.operation == "validate component")
                    #expect(trace.created.isEmpty && trace.mkdirModes.isEmpty && trace.fileOpens.isEmpty)
                    let children = try items(parent)
                    #expect(children.isEmpty)
                    owner.closeOnExit()
                    trace.verifyClosed()
                }
            }

            for level in ["parent", "root", "device", "file"] {
                for substitution in ["missing", "symlink", "foreign", "extra", "hardlink"]
                    where (substitution != "extra" || level == "root" || level == "device")
                        && (substitution != "hardlink" || level == "file") {
                    try withPhoneRun { run, parent in
                        let trace = ResourceTrace()
                        let owner = phoneArchive(parent, trace: trace)
                        defer { owner.closeOnExit() }
                        try owner.acquire(in: run, exclusiveOutput: run.out)
                        let target: URL
                        switch level {
                        case "parent": target = parent
                        case "root": target = owner.root
                        case "device": target = owner.file.deletingLastPathComponent()
                        default: target = owner.file
                        }
                        let offside = parent.deletingLastPathComponent().appendingPathComponent("offside")
                        let extra = target.appendingPathComponent("extra")
                        if substitution == "extra" {
                            try Data([9]).write(to: extra)
                        } else if substitution == "hardlink" {
                            try FileManager.default.linkItem(at: target, to: offside)
                        } else {
                            try FileManager.default.moveItem(at: target, to: offside)
                            if substitution == "symlink" {
                                try FileManager.default.createSymbolicLink(at: target, withDestinationURL: offside)
                            } else if substitution == "foreign" {
                                if level == "file" { try Data([7]).write(to: target) }
                                else { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false) }
                            }
                        }
                        let problems = owner.closeProblems()
                        let errors = problems.errors.map(String.init(describing:))
                        #expect(!errors.isEmpty && errors.contains { $0.contains(target.path) })
                        #expect(!trace.removed.contains { $0.url.path == target.path })
                        if substitution == "extra" {
                            #expect(try Data(contentsOf: extra) == Data([9]))
                            #expect(absent(owner.file))
                        } else {
                            #expect(!absent(offside))
                            #expect(absent(target) == (substitution == "missing"))
                            if substitution == "foreign" && level == "file" { #expect(try Data(contentsOf: target) == Data([7])) }
                        }
                        let count = trace.events.count
                        try owner.close()
                        #expect(trace.events.count == count)
                        owner.closeOnExit()
                        trace.verifyClosed()
                    }
                }
            }
        }

        @Test(.enabled(if: phoneCandidateFilter("fixture-selected-*")))
        func resourceFailurePreservesFirstCauseAndSafeDiscard() throws {
            try verifyFirstCause()
        }

        @Test func finishedProbeDistinguishesPresentAndMissingFiles() throws {
            try withPhoneRun { _, parent in try verifyFirmwareVerdicts(parent) }
        }

        @Test(.enabled(if: phoneCandidateFilter("fixture-selected-*")))
        func unmatchedIPhoneDoesNoFixtureWork() throws {
            try withPhoneRun { run, _ in
                let outer = SnapshotReadiness.current
                let appearance = NSApplication.shared.appearance
                let inputs = LanguageInputs()
                let probe = DispatchProbe()
                try SnapshotReadiness.withState("iphone-prior", modeValue: "legacy") {
                    try Phone.$observer.withValue(probe) {
                        try SnapshotLifetime.$probe.withValue(probe) {
                            let controls = Phone.makeControls()
                            #expect(controls == nil)
                            for theme in ["dark", "light"] {
                                let owner = try Phone.render(in: run, mode: theme, controls: controls, exclusiveOutput: run.out)
                                #expect(owner == nil)
                                try run.finishIfCandidateStopped()
                            }
                        }
                    }
                    expectPriorTrial()
                    #expect(probe.events.isEmpty && LanguageInputs() == inputs && NSApplication.shared.appearance === appearance)
                }
                #expect(SnapshotReadiness.current?.state == outer?.state && SnapshotReadiness.current?.mode == outer?.mode)
                #expect(try items(run.out) == ["current"] && items(run.out.appendingPathComponent("current")).isEmpty)
            }
        }
    }

    @Test(.enabled(if: phoneCandidateFilter("content-iphone-*")))
    @MainActor
    func selectedIPhonePreparationStopsRun() throws {
        try withPhoneRun { run, _ in
            let appearance = NSApplication.shared.appearance
            let outer = SnapshotReadiness.current
            let inputs = LanguageInputs()
            let probe = DispatchProbe(allowed: importState)
            let entries = Phone.inventory()
            let first = try #require(entries.first { $0.kind == .imports })
            let second = try #require(entries.first { $0.kind == .identity })
            var escaped: String?
            var diagnostic: String?
            try SnapshotReadiness.withState("iphone-prior", modeValue: "legacy") {
                expectIssue(state: importState, cause: preWorkCause) {
                    do {
                        try Phone.$observer.withValue(probe) {
                            try SnapshotLifetime.$probe.withValue(probe) {
                                try Phone.dispatch(first, in: run, mode: "dark", controls: nil, exclusiveOutput: run.out)
                                try Phone.dispatch(second, in: run, mode: "dark", controls: nil, exclusiveOutput: run.out)
                            }
                        }
                    } catch {
                        escaped = String(describing: error)
                    }
                    do { try run.finishIfCandidateStopped() } catch { diagnostic = String(describing: error) }
                }
                expectPriorTrial()
            }
            #expect(escaped == nil && diagnostic == stopText(importState, preWorkCause))
            #expect(probe.events == ["prepare", "cleanup", "restore"])
            #expect(try items(run.out).isEmpty)
            #expect(LanguageInputs() == inputs && NSApplication.shared.appearance === appearance)
            #expect(SnapshotReadiness.current?.state == outer?.state && SnapshotReadiness.current?.mode == outer?.mode)
            print("IPHONE-PRE-WORK events=\(probe.events) diagnostic=\(diagnostic ?? "missing")")
        }
    }
}

private func phoneCandidateFilter(_ filter: String) -> Bool {
    let env = ProcessInfo.processInfo.environment
    return env[SnapshotReadiness.environmentKey] == "candidate" && env["MACDASH_SNAPSHOTS_ONLY"] == filter
        && env["MACDASH_LIVE"] == nil && env["MACDASH_SNAPSHOTS"] == nil
}

@MainActor
private func withPhoneRun(_ body: (SnapshotRun, URL) throws -> Void) throws {
    let root = try Archive.temporaryParent().get()
        .appendingPathComponent("moonport-iphone-check-\(UUID().uuidString)", isDirectory: true)
    try exclusiveDirectory(root)
    defer { try? FileManager.default.removeItem(at: root) }
    let output = root.appendingPathComponent("output", isDirectory: true)
    let archives = root.appendingPathComponent("archives", isDirectory: true)
    try exclusiveDirectory(output)
    try exclusiveDirectory(archives)
    try body(SnapshotRun(out: output), archives)
}

private func exclusiveDirectory(_ url: URL) throws {
    guard mkdir(url.path, 0o700) == 0 else { throw posixEvidence("mkdir test directory", url) }
}

private func metadata(_ url: URL) throws -> stat {
    var value = stat()
    guard lstat(url.path, &value) == 0 else { throw posixEvidence("lstat", url) }
    return value
}

private func items(_ url: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() }

private func absent(_ url: URL) -> Bool {
    var value = stat()
    return lstat(url.path, &value) == -1 && errno == ENOENT
}

private func posixEvidence(_ operation: String, _ url: URL) -> Archive.Failure {
    Archive.Failure(operation: operation, path: url, condition: "errno \(errno)")
}

private func injected(_ operation: String, _ url: URL) -> Archive.Failure {
    Archive.Failure(operation: operation, path: url, condition: "injected failure")
}

private func stopText(_ state: String, _ cause: String) -> String {
    "snapshot run stopped at \(state): \(cause); rendered.tsv not written"
}

@MainActor
private func expectIssue(state: String, cause: String, _ body: () -> Void) {
    let count = Mutex(0)
    withKnownIssue("The selected iPhone fixture records its deliberate setup failure") {
        body()
    } matching: { issue in
        guard case .unconditional = issue.kind, issue.comments.count == 1,
              issue.comments.first?.rawValue == "\(state): snapshot failed, run stopped: \(cause)" else { return false }
        return count.withLock {
            $0 += 1
            return $0 == 1
        }
    }
    #expect(count.withLock { $0 } == 1)
}

@MainActor
private func expectPriorTrial() {
    #expect(SnapshotReadiness.current?.state == "iphone-prior" && SnapshotReadiness.current?.mode == .legacy)
}

@MainActor
private final class ResourceTrace {
    struct Event {
        let operation: String
        let url: URL
    }

    var attempts: [Event] = []
    var events: [Event] = []
    var reports: [String] = []
    var mkdirModes: [mode_t] = []
    var fileOpens: [Int32] = []
    var fileModes: [mode_t] = []
    var directoryOpens: [Int32] = []
    var unlinkFlags: [Int32] = []
    var descriptors: Set<Int32> = []
    var inject: (String, URL) throws -> Void = { _, _ in }
    var created: [Event] { events.filter { ["mkdir", "create file"].contains($0.operation) } }
    var removed: [Event] { events.filter { ["unlink owned file", "remove owned directory"].contains($0.operation) } }

    var operations: Archive.Operations {
        Archive.Operations(before: { operation, url in
            self.attempts.append(Event(operation: operation, url: url))
            try self.inject(operation, url)
        }, did: { operation, url in
            self.events.append(Event(operation: operation, url: url))
        }, report: { self.reports.append($0) }, willMkdir: { _, _, mode in
            self.mkdirModes.append(mode)
        }, open: { fd, name, flags, mode in
            if flags & O_CREAT != 0 {
                self.fileOpens.append(flags)
                self.fileModes.append(mode)
            } else {
                self.directoryOpens.append(flags)
            }
            let opened = openat(fd, name, flags, mode)
            if opened >= 0 { #expect(self.descriptors.insert(opened).inserted) }
            return opened
        }, unlink: { fd, name, flags in
            self.unlinkFlags.append(flags)
            return unlinkat(fd, name, flags)
        }, close: { fd in
            self.descriptors.remove(fd)
            return Darwin.close(fd)
        })
    }

    func verifyClosed() {
        #expect(descriptors.isEmpty)
    }
}

@MainActor
private func phoneArchive(_ parent: URL, trace: ResourceTrace) -> Archive {
    Archive(state: importState, alex: IPhoneModel.fixtureAlexKey, kept: IPhoneModel.fixtureAlexKeptArchive,
            parent: parent, component: "owned", operations: trace.operations)
}

private struct LanguageInputs: Equatable {
    let language: AppLanguage
    let choice: LanguageChoice
    let rawLanguage: NSObject?
    let rawChoice: NSObject?

    @MainActor init() {
        let store = L10nStore.shared
        language = store.language
        choice = store.choice
        rawLanguage = UserDefaults.standard.object(forKey: L10nStore.defaultsKey) as? NSObject
        rawChoice = UserDefaults.standard.object(forKey: L10nStore.choiceKey) as? NSObject
    }

    @MainActor func restore() {
        L10nStore.shared.choice = choice
        L10nStore.shared.language = language
        let defaults = UserDefaults.standard
        for (key, value) in [(L10nStore.defaultsKey, rawLanguage), (L10nStore.choiceKey, rawChoice)] {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
    }
}

@MainActor
private final class DispatchProbe: Phone.Observer, SnapshotLifetime.Probe {
    let allowed: String?
    var events: [String] = []

    init(allowed: String? = nil) { self.allowed = allowed }

    func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws {
        expectPriorTrial()
        events.append("prepare")
        try #require(allowed == name)
        #expect(NSApplication.shared.appearance?.name == .darkAqua)
        cleanup.register {
            expectPriorTrial()
            self.events.append("cleanup")
        }
        throw WindowCaptureError(description: preWorkCause)
    }

    func didSeed(_ seed: Phone.Seed) { unexpected("seed") }
    func didTweak(_ seed: Phone.Seed) { unexpected("tweak") }
    func didProject(_ role: Phone.Role?) { unexpected("project") }
    func didAcquire(_ archive: Archive) { unexpected("acquire") }
    func didClose(_ archive: Archive) { unexpected("close") }
    func didWatch(_ watch: Phone.FirmwareDependencies, probe: URL, displayed: URL, gone: Bool) { unexpected("watch") }
    func didPrepare(_ fixture: Phone.Fixture) { unexpected("complete") }
    func didBuild(_ fixture: Phone.Fixture) { unexpected("build") }
    func didConsume(_ seed: Phone.Seed) { unexpected("consume") }
    func didPlace(_ host: NSView, _ window: NSWindow) { unexpected("place") }
    func willWrite() { unexpected("write") }
    func willRestore() {
        #expect(allowed != nil && NSApplication.shared.appearance?.name == .darkAqua)
        expectPriorTrial()
        events.append("restore")
    }

    private func unexpected(_ event: String) {
        events.append(event)
        Issue.record("unexpected iPhone event \(event)")
    }
}

@MainActor
private func verifyFirstCause() throws {
    enum Fault: CaseIterable {
        case none, close, setup, residue, inspection, removal, unproved, outputIdentity, currentIdentity
        case symlink, extraChild, extraLink, extraPNG, postcheck, rollbackAndDiscard
    }

    for control in [false, true] {
        for latched in [false, true] {
            let faults: [Fault] = latched ? [.close, .setup, .residue, .inspection] : Fault.allCases.filter {
                $0 != .residue && $0 != .inspection && (control || ($0 != .setup && $0 != .rollbackAndDiscard))
            }
            for fault in faults {
                try withPhoneRun { run, parent in
                    let trace = ResourceTrace()
                    let owner = phoneArchive(parent, trace: trace)
                    defer { owner.closeOnExit() }
                    let current = run.out.appendingPathComponent("current", isDirectory: true)
                    let png = current.appendingPathComponent("fixture-selected-control-dark.png")
                    let sentinel = run.out.appendingPathComponent("outside")
                    let bytes = Data([137, 80, 78, 71, 13, 10, 26, 10])
                    let devicePath = owner.file.deletingLastPathComponent().path
                    try run.writtenPNGs.write(bytes, to: png)
                    try Data([42]).write(to: sentinel)
                    let originalOutput = Archive.Identity(try metadata(run.out))
                    trace.inject = { operation, url in
                        switch (fault, operation) {
                        case (.setup, "create file"), (.rollbackAndDiscard, "create file"):
                            throw injected(operation, url)
                        case (.setup, "remove owned directory"), (.rollbackAndDiscard, "remove owned directory"):
                            if url.path == devicePath {
                                throw injected(operation, url)
                            }
                        case (.residue, "observe discard"):
                            try exclusiveDirectory(url)
                        case (.inspection, "observe discard"), (.postcheck, "observe discard"):
                            throw injected(operation, url)
                        case (.removal, "discard snapshot"), (.rollbackAndDiscard, "discard snapshot"):
                            throw injected(operation, url)
                        default:
                            break
                        }
                    }

                    var setup: Error?
                    var candidateRollback: Archive.Problems?
                    let willFailSetup = fault == .setup || fault == .rollbackAndDiscard || fault == .unproved
                    let acquire = {
                        try owner.acquire(in: run, exclusiveOutput: fault == .unproved ? nil : run.out)
                    }
                    var stopCause: String?
                    if latched {
                        let cause = "prior snapshot setup issue"
                        let setupCause = injected("create file", owner.file).description
                        stopCause = !control && fault == .setup ? setupCause : cause
                        expectIssue(state: priorState, cause: stopCause!) {
                            run.snap("fixture-selected-control", "dark", width: 460, control: { () }, prepare: { cleanup in
                                if !control && fault == .setup {
                                    cleanup.register { candidateRollback = owner.closeProblems() }
                                    try acquire()
                                }
                                throw WindowCaptureError(description: cause)
                            }) { _ in Color.clear }
                        }
                    }
                    if control || !latched || fault != .setup {
                        do { try acquire() } catch { setup = error }
                        #expect((setup != nil) == willFailSetup)
                    }
                    if fault == .outputIdentity {
                        let moved = parent.appendingPathComponent("moved-output")
                        try FileManager.default.moveItem(at: run.out, to: moved)
                        try exclusiveDirectory(run.out)
                        try FileManager.default.moveItem(at: moved.appendingPathComponent("outside"), to: sentinel)
                        try exclusiveDirectory(current)
                        try Data([6]).write(to: png)
                    } else if fault == .currentIdentity || fault == .symlink {
                        let moved = run.out.appendingPathComponent("moved-current")
                        try FileManager.default.moveItem(at: current, to: moved)
                        if fault == .symlink {
                            try FileManager.default.createSymbolicLink(at: current, withDestinationURL: moved)
                        } else {
                            try exclusiveDirectory(current)
                            try Data([5]).write(to: png)
                        }
                    } else if fault == .extraChild {
                        try Data([6]).write(to: current.appendingPathComponent("unexpected"))
                    } else if fault == .extraLink {
                        try FileManager.default.linkItem(at: png, to: run.out.appendingPathComponent("extra-link"))
                    } else if fault == .extraPNG {
                        try Data([6]).write(to: current.appendingPathComponent("fixture-selected-foreign-dark.png"))
                    }

                    var problems = candidateRollback ?? owner.closeProblems()
                    if fault != .none && fault != .setup && fault != .rollbackAndDiscard {
                        problems.collect { throw injected("close issue", owner.file) }
                    }
                    let closeErrors = problems.errors.map(String.init(describing:))
                    let first = (control ? setup.map(String.init(describing:)) : nil) ?? closeErrors.first
                    var result: String?
                    do {
                        if control {
                            try owner.handleControl(problems, setup: setup, in: run)
                        } else {
                            try owner.handleCandidateClose(problems, in: run)
                        }
                    } catch let error as WindowCaptureError {
                        result = error.description
                    } catch {
                        Issue.record("unexpected iPhone error type \(error)")
                    }
                    let reports = trace.reports
                    if latched {
                        #expect(result == stopText(priorState, stopCause!))
                        #expect(trace.attempts.filter { $0.operation == "observe discard" }.count == 1)
                        #expect(!trace.attempts.contains { $0.operation == "preflight discard" })
                        let forwarded = control && setup != nil ? [String(describing: setup!)] + closeErrors : closeErrors
                        #expect(reports.count == forwarded.count + ([.residue, .inspection].contains(fault) ? 1 : 0))
                        for error in forwarded { #expect(reports.filter { $0.contains(error) }.count == 1) }
                        if fault == .residue { #expect(reports.last?.contains("current identity changed") == true && !absent(current)) }
                        else { #expect(absent(current)) }
                        if fault == .inspection { #expect(reports.last?.contains("observe discard") == true) }
                    } else if fault == .none {
                        #expect(result == nil && reports.isEmpty && !absent(png))
                        #expect(!trace.attempts.contains { $0.operation == "preflight discard" })
                        try run.finishIfCandidateStopped()
                    } else {
                        #expect(result == first.map { "\(importState): iPhone resource failure: \($0)" })
                        #expect(trace.attempts.filter { $0.operation == "preflight discard" }.count == (fault == .unproved ? 0 : 1))
                        #expect(trace.attempts.filter { $0.operation == "observe discard" }.count == (fault == .unproved ? 0 : 1))
                        let disposal = fault == .close || fault == .setup || fault == .postcheck
                        #expect(absent(current) == disposal)
                        if fault == .outputIdentity {
                            #expect(try Data(contentsOf: png) == Data([6]))
                            #expect(reports.contains { $0.contains("recheck output") && $0.contains("identity changed") })
                        } else if fault == .currentIdentity {
                            #expect(try Data(contentsOf: png) == Data([5]))
                            #expect(reports.contains { $0.contains("recheck current") && $0.contains("identity changed") })
                        } else if fault == .symlink {
                            #expect(try metadata(current).st_mode & S_IFMT == S_IFLNK)
                        } else if fault == .extraChild {
                            #expect(try Data(contentsOf: current.appendingPathComponent("unexpected")) == Data([6]))
                            #expect(reports.contains { $0.contains("preflight snapshot") && $0.contains("unexpected") })
                        } else if fault == .extraLink {
                            #expect(try metadata(png).st_nlink == 2)
                            #expect(reports.contains { $0.contains("preflight snapshot") && $0.contains("link count 2") })
                        } else if fault == .extraPNG {
                            let foreign = current.appendingPathComponent("fixture-selected-foreign-dark.png")
                            #expect(try Data(contentsOf: foreign) == Data([6]) && Data(contentsOf: png) == bytes)
                            #expect(reports.contains { $0.contains("verify snapshot PNG") && $0.contains("no PNG signature") })
                        } else if fault == .unproved {
                            #expect(reports.filter { $0.contains("output ownership is unproved") }.count == 2)
                        } else if fault == .removal || fault == .rollbackAndDiscard {
                            #expect(try Data(contentsOf: png) == bytes)
                            #expect(reports.suffix(3).first?.contains("discard snapshot") == true)
                            #expect(reports.last?.contains("current remains") == true)
                        }
                        if fault == .setup || fault == .rollbackAndDiscard {
                            #expect(reports.first?.contains("remove owned directory") == true)
                        }
                        if fault == .postcheck {
                            #expect(reports.last?.contains("observe discard") == true)
                            #expect(reports.last?.contains("injected failure") == true)
                        }
                        let expectedReports: Int
                        switch fault {
                        case .none, .close: expectedReports = 0
                        case .setup: expectedReports = closeErrors.count
                        case .removal: expectedReports = 3
                        case .unproved: expectedReports = control ? 3 : 2
                        case .postcheck: expectedReports = 1
                        case .rollbackAndDiscard: expectedReports = closeErrors.count + 3
                        default: expectedReports = 2
                        }
                        #expect(reports.count == expectedReports)
                    }
                    let after = trace.events.count
                    try owner.close()
                    #expect(trace.events.count == after)
                    #expect(try Data(contentsOf: sentinel) == Data([42]))
                    if fault != .outputIdentity { #expect(Archive.Identity(try metadata(run.out)) == originalOutput) }
                    for publication in ["rendered.tsv", "timing.txt", "results.tsv"] {
                        #expect(absent(run.out.appendingPathComponent(publication)))
                    }
                    trace.verifyClosed()
                    print("IPHONE-BOUNDARY control=\(control) latched=\(latched) fault=\(fault) stop=\(result ?? "none") reports=\(reports)")
                }
            }
        }
    }
}

@MainActor
private final class WatchProbe: Phone.Observer {
    private weak var model: IPSWModel?
    private weak var downloader: StubDownloader?
    private weak var fetch: IPSWStubFetch?
    var verdicts: [Bool] = []
    var released: Bool { model == nil && downloader == nil && fetch == nil }

    func didWatch(_ watch: Phone.FirmwareDependencies, probe: URL, displayed: URL, gone: Bool) {
        #expect(released && watch.model.networkAllowed && watch.model.download == nil)
        #expect(probe.path != displayed.path)
        #expect(watch.model.fileIsGone(probe) == gone)
        #expect(watch.downloader.calls.isEmpty && watch.fetch.requests.isEmpty)
        self.model = watch.model
        self.downloader = watch.downloader
        self.fetch = watch.fetch
        verdicts.append(gone)
        print("IPHONE-WATCH probe=\(probe.path) displayed=\(displayed.path) gone=\(gone)")
    }
}

@MainActor
private func verifyFirmwareVerdicts(_ parent: URL) throws {
    let present = parent.appendingPathComponent("present.ipsw")
    let missing = parent.appendingPathComponent("missing.ipsw")
    let fd = open(present.path, O_WRONLY | O_NOFOLLOW | O_CREAT | O_EXCL, 0o600)
    try #require(fd >= 0)
    try #require(close(fd) == 0)
    #expect(try metadata(present).st_size == 0 && absent(missing))
    let normal = Phone.firmwareDependencies(in: parent)
    let explicit = Phone.firmwareDependencies(in: parent)
    Phone.FinishedSeed.ordinary.apply(to: normal.model)
    Phone.FinishedSeed.explicitGone.apply(to: explicit.model)
    let download = try #require(normal.model.download)
    let explicitDownload = try #require(explicit.model.download)
    guard case .finished(let display, let digests) = download.phase,
          case .finished(let explicitDisplay, let explicitDigests) = explicitDownload.phase else {
        Issue.record("expected both firmware fixtures to be finished")
        return
    }
    #expect(display == explicitDisplay && download.build == explicitDownload.build && digests == explicitDigests)
    #expect(normal.model.goneFile == nil && explicit.model.goneFile == display)

    let direct = Phone.firmwareDependencies(in: parent, watch: true)
    let probe = WatchProbe()
    for (path, expected) in [(present, false), (missing, true)] {
        direct.model.download = (download.build, .finished(path, verified: digests))
        let directVerdict = direct.model.fileIsGone(path)
        #expect(directVerdict == expected)
        direct.model.download = nil
        try Phone.translateFinished(normal.model, probe: path, state: "firmware-verdict", observer: probe)
        #expect(probe.released && normal.model.fileIsGone(display) == expected)
        #expect(explicit.model.fileIsGone(display) && normal.model.download?.phase == download.phase)
        let length = try? metadata(path).st_size
        print("IPHONE-FILE-VERDICT path=\(path.path) exists=\(!absent(path)) bytes=\(String(describing: length)) "
              + "direct=\(directVerdict) translated=\(normal.model.fileIsGone(display)) verified=\(digests)")
    }
    #expect(probe.verdicts == [false, true] && direct.model.download == nil)
    for dependencies in [normal, explicit, direct] {
        #expect(dependencies.downloader.calls.isEmpty && dependencies.fetch.requests.isEmpty)
    }
}

extension SerialTests {
    @Test(.enabled(if: PhoneLive.enabled(filters: failureFilters)))
    @MainActor
    func liveCanarySnapshotIPhoneFailure() throws {
        let out = try PhoneLive.output(filters: failureFilters)
        let probe = IPhoneRenderProbe(expected: [importState], reversesOrder: false)
        var stop: String?
        expectIssue(state: importState, cause: setupCause) {
            do { try probe.runContent() } catch { stop = String(describing: error) }
        }
        #expect(stop == stopText(importState, setupCause))
        #expect(try items(out).isEmpty)
        probe.verifyTotals()
        let proof = try #require(probe.boundOutputs.first)
        let observer = Archive(state: importState, alex: IPhoneModel.fixtureAlexKey,
                               kept: IPhoneModel.fixtureAlexKeptArchive)
        try observer.observeDiscard(proof)
        #expect(Archive.Identity(try metadata(out)) == proof.root && absent(out.appendingPathComponent("current")))
        print("IPHONE-FAILURE stop=\(stop ?? "missing") output=\(out.path) identity=\(proof.root) current=\(proof.current) postcheck=ENOENT")

        try withPhoneRun { run, parent in
            let trace = ResourceTrace()
            let owner = phoneArchive(parent, trace: trace)
            defer { owner.closeOnExit() }
            let current = run.out.appendingPathComponent("current", isDirectory: true)
            let png = current.appendingPathComponent("content-iphone-import-dark.png")
            let sentinel = run.out.appendingPathComponent("sentinel")
            let bytes = Data([137, 80, 78, 71, 13, 10, 26, 10])
            try run.writtenPNGs.write(bytes, to: png)
            try Data([42]).write(to: sentinel)
            try owner.acquire(in: run, exclusiveOutput: run.out)
            let proof = try #require(owner.outputProof)
            let rootInfo = try metadata(run.out)
            let currentInfo = try metadata(current)
            let pngInfo = try metadata(png)
            #expect(proof.root == Archive.Identity(rootInfo) && proof.current == Archive.Identity(currentInfo))
            #expect(run.writtenPNGs.owns(png, info: pngInfo))
            try SnapshotIPhoneCorrectionChecks.live()
            var problems = owner.closeProblems()
            #expect(problems.first == nil)
            let closeError = injected("close issue", owner.file)
            problems.collect { throw closeError }
            let error = #expect(throws: WindowCaptureError.self) { try owner.handleCandidateClose(problems, in: run) }
            #expect(error?.description == "\(importState): iPhone resource failure: \(closeError)")
            #expect(try items(run.out) == ["sentinel"] && Data(contentsOf: sentinel) == Data([42]))
            #expect(Archive.Identity(try metadata(run.out)) == proof.root && absent(current))
            #expect(trace.events.filter { $0.operation == "discard snapshot" }.count == 1)
            #expect(trace.events.filter { $0.operation == "discard current" }.count == 1)
            #expect(trace.events.filter { $0.operation == "observe discard" }.count == 1)
            #expect(trace.reports.isEmpty)
            trace.verifyClosed()
            print("IPHONE-STANDALONE output=\(run.out.path) identity=\(proof.root) links=\(rootInfo.st_nlink) "
                  + "current=\(current.path) identity=\(proof.current) links=\(currentInfo.st_nlink) "
                  + "png=\(png.path) identity=\(Archive.Identity(pngInfo)) links=\(pngInfo.st_nlink) postcheck=ENOENT "
                  + "stop=\(error?.description ?? "missing")")
        }
    }

    @Test(.enabled(if: PhoneLive.enabled(filters: orderFilters)))
    @MainActor
    func liveCanarySnapshotIPhoneOrder() throws {
        let out = try PhoneLive.output(filters: orderFilters)
        let probe = IPhoneRenderProbe(expected: reversedFilters, reversesOrder: true)
        try probe.runContent()
        probe.verifyTotals()
        try withPhoneRun { _, parent in try verifyFirmwareVerdicts(parent) }
        let rows = reversedFilters.map { "\($0)\tok" } + orderFilters.map { "# only: \($0)" }
            + ["# complete 21 states (filtered)"]
        #expect(try String(contentsOf: out.appendingPathComponent("rendered.tsv"), encoding: .utf8) == rows.joined(separator: "\n") + "\n")
        let current = out.appendingPathComponent("current", isDirectory: true)
        #expect(try items(current) == reversedFilters.map { "\($0).png" }.sorted())
        for name in reversedFilters {
            let file = current.appendingPathComponent("\(name).png")
            let bytes = try Data(contentsOf: file).count
            let info = try metadata(file)
            #expect(info.st_mode & S_IFMT == S_IFREG && info.st_size > 0 && info.st_size == bytes)
            print("IPHONE-PNG state=\(name) data_bytes=\(bytes) stat_bytes=\(info.st_size)")
        }
    }
}

private enum PhoneLive {
    static func enabled(filters: [String]) -> Bool {
        let env = ProcessInfo.processInfo.environment
        return env["MACDASH_LIVE"] == "1" && env[SnapshotReadiness.environmentKey] == "candidate"
            && SnapshotEnv.outDir != nil && SnapshotEnv.onlyPatterns == filters
    }

    static func canonical(_ path: String) -> URL {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
    }

    @MainActor
    static func output(filters: [String]) throws -> URL {
        let env = ProcessInfo.processInfo.environment
        try #require(enabled(filters: filters))
        for key in ["MACDASH_FIXTURE_IPHONE", "MACDASH_FIXTURE_REQUEST", "MACDASH_FIXTURE_IPSW"] { try #require(env[key] == nil) }
        let out = try #require(SnapshotEnv.outDir)
        let fixed = try #require(env["CFFIXED_USER_HOME"])
        let home = NSHomeDirectory()
        let account = try #require(getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) })
        try #require(fixed.hasPrefix("/") && canonical(fixed) == canonical(home)
                     && canonical(home) == canonical(FileManager.default.homeDirectoryForCurrentUser.path))
        try #require(!account.isEmpty && canonical(home) != canonical(account) && canonical(home) != canonical(out.path))
        try #require(SnapshotEnv.formattingLocaleIsPinned(), "missing effective pins: \(SnapshotEnv.localeReport())")
        print("IPHONE-ENV readiness=candidate home=\(home) fixed_home=\(fixed) account=\(account) output=\(out.path) filters=\(filters) \(SnapshotEnv.localeReport())")
        return out
    }
}

@MainActor
private final class IPhoneRenderProbe: Phone.Observer, SnapshotLifetime.Probe {
    private final class WeakSeed {
        weak var model: IPhoneModel?
        weak var store: IPhoneStore?
        weak var types: IPhoneLogTypeStore?
        weak var firmware: IPSWModel?
        weak var downloader: StubDownloader?
        weak var fetch: IPSWStubFetch?
        let role: Phone.Role
        let namespace: URL
        let archiveRoot: URL
        let oldArchiveRoot: URL

        init(_ seed: Phone.Seed) {
            model = seed.model
            store = seed.store
            types = seed.types
            firmware = seed.firmware.model
            downloader = seed.firmware.downloader
            fetch = seed.firmware.fetch
            role = seed.role
            namespace = seed.namespace
            archiveRoot = seed.archiveRoot
            oldArchiveRoot = seed.oldArchiveRoot
        }

        var alive: Bool { model != nil && store != nil && types != nil && firmware != nil && downloader != nil && fetch != nil }
        var released: Bool { model == nil && store == nil && types == nil && firmware == nil && downloader == nil && fetch == nil }
    }

    let expected: [String]
    let reversesOrder: Bool
    private let alex = IPhoneModel.fixtureAlexKey
    private let sam = IPhoneModel.fixtureSamKey
    private var name = ""
    private var history: [String: [String]] = [:]
    private var stepOrder: [String] = []
    private var seeds: [WeakSeed] = []
    private var seedCounts: [String: Int] = [:]
    private var projected: [String] = []
    private var tweaked: [Phone.Role] = []
    private var consumed: [Phone.Role] = []
    private var callbackHits = 0
    private var windows: [CGFloat] = []
    private var currentPaths: (root: URL, file: URL, proof: Archive.ArchiveProof)?
    private var acquiredPaths: [URL] = []
    private var requestIDs: Set<UUID> = []
    private(set) var boundOutputs: [Archive.OutputProof] = []
    private let watched = WatchProbe()
    private weak var host: NSView?
    private weak var window: NSWindow?

    init(expected: [String], reversesOrder: Bool) {
        self.expected = expected
        self.reversesOrder = reversesOrder
    }

    private var dark: Bool { name.hasSuffix("-dark") }
    private var theme: String { dark ? "dark" : "light" }
    private var appearance: NSAppearance.Name { dark ? .darkAqua : .aqua }
    private var base: String { String(name.dropLast(dark ? 5 : 6)) }
    private var released: Bool { seeds.allSatisfy(\.released) && watched.released && host == nil && window == nil }

    func runContent() throws {
        let outer = SnapshotReadiness.current
        let appearance = NSApplication.shared.appearance
        let inputs = LanguageInputs()
        let settings = AppSettings.shared
        let callback = settings.onAssessmentSettingsChange
        defer {
            let after = LanguageInputs()
            #expect(after.rawChoice == inputs.rawChoice && after.rawLanguage == inputs.rawLanguage)
            inputs.restore()
            settings.onAssessmentSettingsChange = callback
            #expect(LanguageInputs() == inputs && NSApplication.shared.appearance === appearance && released)
            #expect(SnapshotReadiness.current?.state == outer?.state && SnapshotReadiness.current?.mode == outer?.mode)
        }
        try SnapshotReadiness.withState("iphone-prior", modeValue: "legacy") {
            defer { expectPriorTrial() }
            try Phone.$observer.withValue(self) {
                try SnapshotLifetime.$probe.withValue(self) {
                    try SnapshotIPhoneArguments.withRecording {
                        try SerialTests.SnapshotTests().contentStates()
                    }
                }
            }
        }
    }

    func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws {
        expectPriorTrial()
        #expect(released && stepOrder.isEmpty && currentPaths == nil)
        let index = history["prepare", default: []].count
        try #require(expected.indices.contains(index))
        #expect(expected[index] == name)
        self.name = name
        seeds.removeAll()
        projected.removeAll()
        tweaked.removeAll()
        consumed.removeAll()
        callbackHits = 0
        record("prepare")
        #expect(VisualFixture.forced && NSScroller.preferredScrollerStyle == .overlay)
        expectEnglish()

        let incoming = LanguageInputs()
        let settings = AppSettings.shared
        let savedCallback = settings.onAssessmentSettingsChange
        cleanup.register {
            incoming.restore()
            settings.onAssessmentSettingsChange = savedCallback
        }
        let counting = index.isMultiple(of: 2)
        let defaults = UserDefaults.standard
        if counting {
            defaults.set(AppLanguage.ru.rawValue, forKey: L10nStore.defaultsKey)
            defaults.set(LanguageChoice.system.rawValue, forKey: L10nStore.choiceKey)
            settings.onAssessmentSettingsChange = { _ in self.callbackHits += 1 }
        } else {
            defaults.removeObject(forKey: L10nStore.defaultsKey)
            defaults.removeObject(forKey: L10nStore.choiceKey)
            settings.onAssessmentSettingsChange = nil
        }
        let expected = LanguageInputs()
        cleanup.register {
            let actual = LanguageInputs()
            #expect(actual == expected && self.callbackHits == 0)
            settings.onAssessmentSettingsChange?(settings.assessmentSettings)
            #expect(self.callbackHits == (counting ? 1 : 0))
            self.record("cleanup")
            print("IPHONE-INPUT-RESTORE state=\(name) language=\(actual.language.rawValue) choice=\(actual.choice.rawValue) "
                  + "raw_language=\(String(describing: actual.rawLanguage)) raw_choice=\(String(describing: actual.rawChoice)) callbacks=\(self.callbackHits)")
        }
    }

    func didSeed(_ seed: Phone.Seed) {
        expectPriorTrial()
        expectEnglish()
        #expect(!seed.firmware.model.networkAllowed)
        #expect(seed.model.connected[alex] == IPhoneHandle(raw: 1) && seed.model.connected[sam] == nil)
        #expect(seeds.allSatisfy {
            $0.model !== seed.model && $0.firmware !== seed.firmware.model && $0.store !== seed.store
                && $0.types !== seed.types && $0.downloader !== seed.firmware.downloader && $0.fetch !== seed.firmware.fetch
                && $0.namespace != seed.namespace && $0.oldArchiveRoot != seed.oldArchiveRoot
        })
        #expect(absent(seed.namespace) && absent(seed.oldArchiveRoot))
        seeds.append(WeakSeed(seed))
        seedCounts[theme, default: 0] += 1
        print("IPHONE-SEED state=\(name) role=\(seed.role.rawValue) phone=\(ObjectIdentifier(seed.model)) "
              + "firmware=\(ObjectIdentifier(seed.firmware.model)) namespace=\(seed.namespace.path) "
              + "current_archives=\(seed.archiveRoot.path) old_archives=\(seed.oldArchiveRoot.path)")
    }

    func didProject(_ role: Phone.Role?) {
        expectPriorTrial()
        expectEnglish()
        projected.append(role?.rawValue ?? "sparse")
    }

    func didTweak(_ seed: Phone.Seed) {
        expectPriorTrial()
        expectEnglish()
        #expect(seeds.last?.model === seed.model && seeds.last?.role == seed.role)
        tweaked.append(seed.role)
        print("IPHONE-TWEAK state=\(name) role=\(seed.role.rawValue) connectivity=\(seed.model.connected) "
              + "download=\(String(describing: seed.model.ipsw.download))")
    }

    func didWatch(_ watch: Phone.FirmwareDependencies, probe: URL, displayed: URL, gone: Bool) {
        expectPriorTrial()
        #expect(watch.model.download == nil && gone && absent(probe))
        watched.didWatch(watch, probe: probe, displayed: displayed, gone: gone)
    }

    func didAcquire(_ archive: Archive) {
        record("archive-open")
        do {
            let proof = try #require(archive.outputProof)
            #expect(try Archive.Identity(metadata(proof.url)) == proof.root)
            #expect(try Archive.Identity(metadata(proof.url.appendingPathComponent("current"))) == proof.current)
            boundOutputs.append(proof)
            let parent = archive.root.deletingLastPathComponent()
            let owned = try #require(archive.archiveProof)
            #expect(Archive.Identity(try metadata(parent)) == owned.parent)
            currentPaths = (archive.root, archive.file, owned)
            #expect(!acquiredPaths.contains(archive.root))
            acquiredPaths.append(archive.root)
            print("IPHONE-ARCHIVE-PARENT canonical=\(parent.path) identity=\(owned.parent) "
                  + "out=\(proof.url.path) output_identity=\(proof.root) current_identity=\(proof.current)")
        } catch {
            Issue.record("archive acquisition evidence failed: \(error)")
        }
    }

    func didClose(_ archive: Archive) {
        record("archive-close")
        guard let paths = currentPaths else {
            Issue.record("unexpected iPhone archive close")
            return
        }
        #expect(archive.root == paths.root && archive.file == paths.file)
        #expect(absent(paths.root) && absent(paths.file) && absent(paths.file.deletingLastPathComponent()))
        let parent = try? metadata(paths.root.deletingLastPathComponent())
        #expect(parent.map(Archive.Identity.init) == paths.proof.parent)
        currentPaths = nil
        print("IPHONE-ARCHIVE-CLOSE root=\(paths.root.path) removed=\(absent(paths.root)) file_removed=\(absent(paths.file))")
    }

    func didPrepare(_ fixture: Phone.Fixture) throws {
        expectPriorTrial()
        expectEnglish()
        let index = try #require(expectedBases.firstIndex(of: base))
        #expect(fixture.name == name && fixture.entry.base == base && watched.released)
        #expect(fixture.seeds.map(\.role.rawValue) == expectedRoles[index] && seeds.map(\.role.rawValue) == expectedRoles[index])
        #expect(tweaked.map(\.rawValue) == expectedRoles[index])
        let projectedRoles = [
            "tiles", "tileHealth", "battery", "history", "historyRanges", "actionsLiveLookup",
            "actionsArchiveLookup", "confirm", "confirmLow", "confirmBlocked",
        ]
        let expectedProjections = base == "content-iphone-history-sparse" ? ["sparse"] : expectedRoles[index].filter {
            projectedRoles.contains($0)
        }
        #expect(projected == expectedProjections)
        verifyLiveInputs(fixture)
        try verifyValues(fixture)
        if fixture.entry.kind == .imports {
            for seed in fixture.seeds {
                let connection = seed.model.connected[alex]
                seed.model.setRequestPanelShown(deviceKey: alex, true)
                #expect(!seed.model.isPolling(deviceKey: alex))
                seed.model.setRequestPanelShown(deviceKey: alex, false)
                #expect(!seed.model.isPolling(deviceKey: alex) && seed.model.connected[alex] == connection)
            }
            try verifyArchives()
        }
        record("complete")
        print("IPHONE-COMPLETE state=\(name) roles=\(seeds.map(\.role.rawValue)) projections=\(projected)")
        if !reversesOrder { throw WindowCaptureError(description: setupCause) }
    }

    func didBuild(_ fixture: Phone.Fixture) {
        expectCandidateTrial()
        expectEnglish()
        verifyLiveInputs(fixture)
        record("build")
        SnapshotIPhoneArguments.begin(fixture)
    }

    func didConsume(_ seed: Phone.Seed) {
        expectCandidateTrial()
        let prepared = seeds.first { $0.role == seed.role }
        #expect(prepared?.model === seed.model && prepared?.firmware === seed.firmware.model)
        consumed.append(seed.role)
    }

    func didPlace(_ host: NSView, _ window: NSWindow) {
        expectCandidateTrial()
        expectEnglish()
        #expect(host.window === window && host.superview === window.contentView && window.backingScaleFactor == 2)
        self.host = host
        self.window = window
        windows.append(window.backingScaleFactor)
        verifyIdle()
        record("place")
        print("IPHONE-PLACE scale=\(window.backingScaleFactor) attached=\(host.window === window)")
    }

    func willWrite() {
        expectPriorTrial()
        expectEnglish()
        verifyIdle()
        if currentPaths != nil {
            do { try verifyArchives() } catch { Issue.record("archive write evidence failed: \(error)") }
        }
        let projectionOnly: Set<Phone.Role> = [.tileHealth, .actionsLiveLookup, .actionsArchiveLookup, .confirm, .confirmLow, .confirmBlocked]
        #expect(consumed == seeds.map(\.role).filter { !projectionOnly.contains($0) })
        SnapshotIPhoneArguments.finish(name)
        record("write")
    }

    func willRestore() {
        expectPriorTrial()
        expectEnglish()
        #expect(released && currentPaths == nil)
        record("restore")
        let archive = base == "content-iphone-import"
        var expected = ["prepare"]
        if archive { expected.append("archive-open") }
        expected.append("complete")
        if reversesOrder { expected += ["build", "place", "write"] }
        if archive { expected.append("archive-close") }
        expected += ["cleanup", "restore"]
        #expect(stepOrder == expected)
        print("IPHONE-RELEASE state=\(name) stages=\(stepOrder) surviving_roles=\(seeds.filter { !$0.released }.map(\.role)) "
              + "host_released=\(host == nil) window_released=\(window == nil) watch_released=\(watched.released)")
        stepOrder.removeAll()
    }

    func verifyTotals() {
        for stage in ["prepare", "complete", "cleanup", "restore"] { #expect(history[stage] == expected) }
        let rendered = reversesOrder ? expected : []
        for stage in ["build", "place", "write"] { #expect(history[stage, default: []] == rendered) }
        for stage in ["archive-open", "archive-close"] { #expect(history[stage] == expected.filter { $0.hasPrefix("content-iphone-import") }) }
        #expect(windows == Array(repeating: 2, count: rendered.count) && released && stepOrder.isEmpty)
        #expect(seedCounts["dark", default: 0] == (reversesOrder ? 50 : 15))
        #expect(seedCounts["light", default: 0] == (reversesOrder ? 45 : 0))
        #expect(watched.verdicts == (reversesOrder ? [true, true] : []))
        #expect(requestIDs.count == (reversesOrder ? 2 : 1))
        print("IPHONE-TOTAL order=\(history) seeds=\(seedCounts) scales=\(windows) archives=\(acquiredPaths.map(\.path))")
    }

    private func record(_ stage: String) {
        stepOrder.append(stage)
        history[stage, default: []].append(name)
        print("IPHONE-\(stage.uppercased()) state=\(name) appearance=\(NSApplication.shared.appearance?.name.rawValue ?? "unset") "
              + "trial=\(SnapshotReadiness.current?.state ?? "unset") mode=\(SnapshotReadiness.current?.mode.rawValue ?? "unset")")
    }

    private func expectEnglish() {
        #expect(L10nStore.shared.choice == .en && L10nStore.shared.language == .en)
        #expect(NSApplication.shared.appearance?.name == appearance)
    }

    private func expectCandidateTrial() {
        #expect(SnapshotReadiness.current?.state == name && SnapshotReadiness.current?.mode == .candidate)
    }

    private func verifyLiveInputs(_ fixture: Phone.Fixture) {
        #expect(fixture.name == name && fixture.seeds.count == seeds.count)
        for (actual, expected) in zip(fixture.seeds, seeds) {
            #expect(expected.model === actual.model && expected.store === actual.store && expected.types === actual.types)
            #expect(expected.firmware === actual.firmware.model && expected.downloader === actual.firmware.downloader
                    && expected.fetch === actual.firmware.fetch)
        }
        verifyIdle()
    }

    private func verifyIdle() {
        for seed in seeds {
            #expect(seed.alive && seed.model?.isPolling(deviceKey: alex) == false
                    && seed.model?.isLiveBatteryRunning(deviceKey: alex) == false)
            #expect(seed.downloader?.calls.isEmpty == true && seed.fetch?.requests.isEmpty == true)
            #expect(absent(seed.namespace.appendingPathComponent("iphones.json")))
            #expect(absent(seed.namespace.appendingPathComponent(IPhoneLogTypeStore.fileName)))
            let disconnected: Set<Phone.Role> = [.logsDisconnected, .identityDisconnected, .importDisconnected]
            #expect(seed.model?.connected[alex] == (disconnected.contains(seed.role) ? nil : IPhoneHandle(raw: 1)))
            #expect(seed.model?.connected[sam] == nil)
        }
        #expect(watched.released)
        print("IPHONE-IDLE state=\(name) alive=\(seeds.filter(\.alive).count) "
              + "poll=\(seeds.map { $0.model?.isPolling(deviceKey: alex) }) "
              + "battery=\(seeds.map { $0.model?.isLiveBatteryRunning(deviceKey: alex) }) "
              + "downloads=\(seeds.map { $0.downloader?.calls }) fetches=\(seeds.map { $0.fetch?.requests.count })")
    }

    private func verifyArchives() throws {
        let paths = try #require(currentPaths)
        let alexDir = paths.file.deletingLastPathComponent()
        let kept = IPhoneModel.fixtureAlexKeptArchive
        let missing = "sysdiagnose_missing_file.tar.gz"
        #expect(try items(paths.root) == [alex] && items(alexDir) == [kept])
        for (url, expected) in [(paths.root, paths.proof.root), (alexDir, paths.proof.device), (paths.file, paths.proof.file)] {
            let info = try metadata(url)
            let regular = url == paths.file
            #expect(info.st_mode & S_IFMT == (regular ? S_IFREG : S_IFDIR))
            #expect(Archive.Identity(info) == expected)
            #expect(info.st_mode & 0o777 == (regular ? 0o600 : 0o700))
            if regular { #expect(info.st_size == 0 && info.st_nlink == 1) }
            print("IPHONE-ARCHIVE path=\(url.path) identity=\(Archive.Identity(info)) mode=\(info.st_mode) bytes=\(info.st_size)")
        }
        for (index, seed) in seeds.enumerated() {
            let model = try #require(seed.model)
            let visible = model.keptArchiveURL(deviceKey: alex, name: kept)
            #expect(visible == (index < 2 ? paths.file : nil))
            #expect(seed.archiveRoot == (index < 2 ? paths.root : seed.namespace.appendingPathComponent("Current", isDirectory: true)))
            #expect(absent(seed.oldArchiveRoot) && absent(IPhoneStore.legacyArchiveRoot()))
            #expect(model.keptArchiveURL(deviceKey: alex, name: missing) == nil)
            let names = model.devices.first { $0.id == alex }?.keptArchives
            #expect(names == (index == 0 ? [kept, missing] : [kept]))
            print("IPHONE-RESOLVER role=\(seed.role.rawValue) names=\(names ?? []) visible=\(visible?.path ?? "absent")")
        }
    }

    private func verifyValues(_ fixture: Phone.Fixture) throws {
        func model(_ role: Phone.Role) throws -> IPhoneModel {
            try #require(fixture.seeds.first { $0.role == role }?.model)
        }
        switch fixture.entry.kind {
        case .tiles:
            let phone = try model(.tiles)
            #expect(fixture.alexRecord == phone.devices.first { $0.id == alex })
            #expect(fixture.samRecord == phone.devices.first { $0.id == sam })
            #expect(fixture.snapshot?.udid == phone.lastSnapshot[alex]?.udid)
        case .tileHealth:
            let health = try #require(fixture.health)
            let source = try #require(model(.tileHealth).devices.first { $0.id == sam })
            for value in [health.worn, health.edge, health.estimate] {
                #expect(value.id == source.id && value.battery.count == source.battery.count)
            }
            #expect(health.worn.battery.allSatisfy { $0.healthPercent == 76 })
            #expect(health.edge.battery.allSatisfy { $0.healthPercent == 80 })
            #expect(health.estimate.battery.allSatisfy { $0.source == "live" })
        case .battery:
            #expect(fixture.noBattery?.battery == nil && fixture.noBattery?.udid == "fixture-alex")
            #expect(fixture.estimate?.batteryManufacture == nil && fixture.estimate?.battery.allSatisfy { $0.source == "live" } == true)
            #expect(fixture.tones.map { $0.battery?.percent } == [64, 18, 9])
            #expect(fixture.tones.map { $0.battery?.temperatureC } == [30.1, 41, 46])
            #expect(fixture.tones.map { $0.battery?.cycleCount } == [412, 850, 1000])
            #expect(fixture.tones.map(\.productType) == ["iPhone16,2", "iPhone18,2", "iPhone18,2"])
            #expect(fixture.tones.allSatisfy { $0.battery?.externalConnected == false && $0.battery?.isCharging == false })
            #expect(fixture.snapshot?.battery?.isCharging == true && fixture.snapshot?.battery?.externalConnected == true)
        case .history, .historyRanges:
            let points = try #require(fixture.alexRecord?.battery)
            let samPoints = try #require(fixture.samRecord?.battery)
            #expect(points.count == 180 && samPoints.count == 120)
            if fixture.entry.kind == .history {
                #expect(fixture.entry.cards.hover == 100 && points.indices.contains(100))
            } else {
                #expect(IPhoneData.historyRangeState(points, selected: .month).shown.count == 30)
                #expect(IPhoneData.historyRangeState(points, selected: .quarter).shown.count == 91)
                #expect(IPhoneData.historyRangeState(samPoints, selected: .year).effective == .all)
            }
        case .historySparse:
            let sparse = try #require(fixture.sparse)
            #expect(sparse.sparse.map(\.day) == ["2025-06-02", "2025-09-14", "2026-01-15"])
            #expect(sparse.sparse.map(\.healthPercent) == [100, 99, 98])
            #expect(sparse.sparse.map(\.cycles) == [40, 120, 269])
            #expect(sparse.noHealth.map(\.day) == ["2026-01-13", "2026-01-15"] && sparse.noHealth.allSatisfy { $0.healthPercent == nil })
            #expect(sparse.single == Array(sparse.sparse.suffix(1)))
        case .logs:
            let loading = try model(.logsLoading)
            let handle = IPhoneHandle(raw: 1)
            var load = loading.logsLoading
            #expect(loading.logs[alex] == nil && loading.connected[alex] == handle && load.begin(alex, handle: handle) == nil)
            let disconnected = try model(.logsDisconnected)
            #expect(disconnected.logs[alex] == nil && disconnected.connected[alex] == nil && disconnected.archiveLogs.isEmpty)
            #expect(try model(.logsEmpty).logs[alex]?.isEmpty == true)
            #expect(try model(.logsPending).logs[alex]?.contains { $0.category == .pending } == true)
            #expect(try model(.logsArchive).archiveLogs[alex]?.isEmpty == false)
        case .logsActions:
            let facts = try #require(fixture.logFacts)
            let entries = try #require(model(.actionsLiveLookup).logs[alex])
            #expect(facts.first == IPhoneData.grouped(entries).first { $0.0 == .appCrash }?.1.first?.id)
            #expect(facts.pendingKey == IPhoneData.grouped(entries).first { $0.0 == .diskWrites }?.1.first?.id)
            #expect(facts.telegram.hasPrefix("/ExcUserFault_Telegram-") && facts.jetsam.hasPrefix("/JetsamEvent-")
                    && facts.sysd.hasSuffix(".tar.gz"))
            #expect(try model(.actionsPending).logs[alex]?.first { $0.id == facts.pendingKey }?.category == .pending)
            #expect(try fixture.archiveID == model(.actionsArchiveLookup).archiveLogs[alex]?.first?.id)
        case .identity:
            let loading = try model(.identityLoading)
            let handle = IPhoneHandle(raw: 1)
            var load = loading.identityLoading
            #expect(loading.identity[alex] == nil && loading.connected[alex] == handle && load.begin(alex, handle: handle) == nil)
            let disconnected = try model(.identityDisconnected)
            #expect(disconnected.identity[alex] == nil && disconnected.connected[alex] == nil)
            #expect(try model(.identityWide).identity[alex]?.isEmpty == false)
            #expect(try model(.identityNarrow).identity[alex]?.isEmpty == false)
            if case .waiting? = try model(.identityWaitingStorage).storage[alex] {} else {
                Issue.record("fixture storage was not waiting")
            }
        case .imports:
            try verifyImports(fixture.seeds)
        case .firmware:
            let legacy = try model(.firmwareLegacy)
            #expect(legacy.devices.first { $0.id == alex }?.productType == "iPhone5,2")
            #expect(legacy.lastSnapshot[alex]?.osVersion == "10.3.4" && legacy.lastSnapshot[alex]?.build == "14G61")
            let unknown = try model(.firmwareNoIdentifier)
            let record = try #require(unknown.devices.first { $0.id == alex })
            let snapshot = try #require(unknown.lastSnapshot[alex])
            #expect(record.productType == nil && snapshot.productType == nil)
            let samModel = try model(.firmwareSam)
            #expect(samModel.devices.first { $0.id == sam }?.productType == "iPhone16,2")

            let type = "iPhone18,2"
            let idle = try model(.firmwareIdle).ipsw
            #expect(idle.apple[type] == nil && idle.ipswMe[type] == nil && idle.download == nil)
            let checking = try model(.firmwareChecking).ipsw
            #expect(checking.apple[type] == .loading && checking.ipswMe[type] == .loading)
            let apple = try model(.firmwareApple).ipsw
            try verifyLookups(apple, identifier: type, both: false)
            let both = try model(.firmwareBoth).ipsw
            try verifyLookups(both, identifier: type, both: true)
            try verifyLookups(legacy.ipsw, identifier: "iPhone5,2", both: true)
            let errors = try model(.firmwareErrors).ipsw
            #expect(errors.apple[type] == .failed(.offline) && errors.ipswMe[type] == .failed(.unknownDevice))
            let unlisted = try model(.firmwareUnlisted).ipsw
            #expect(unlisted.apple[type] == .loaded(nil, fetchedAt: VisualFixture.referenceDate) && unlisted.ipswMe[type] == nil)
            try verifyLookups(samModel.ipsw, identifier: "iPhone16,2", both: false)
        case .firmwareDownload:
            let normal = try model(.downloadFinished).ipsw
            let explicit = try model(.downloadGone).ipsw
            let finished = try #require(normal.download)
            let explicitFinished = try #require(explicit.download)
            guard case .finished(let display, let verified) = finished.phase else {
                throw WindowCaptureError(description: "missing original finished download")
            }
            #expect(finished.phase == explicitFinished.phase && finished.build == explicitFinished.build)
            #expect(normal.goneFile == display && explicit.goneFile == display)
            let total: Int64 = 9_412_345_678
            let tests: [(Phone.Role, IPSWDownloadPhase)] = [
                (.downloadPreparing, .preparing),
                (.downloadRunning, .downloading(written: 2_100_000_000, total: total)),
                (.downloadPaused, .paused(written: 4_100_000_000, total: total, interruption: nil)),
                (.downloadInterrupted, .paused(written: 4_100_000_000, total: total, interruption: .offline)),
                (.downloadVerifying, .verifying(hashed: 3_200_000_000, total: total)),
                (.downloadCancelled, .failed(.cancelled)),
                (.downloadFailed, .failed(.checksumMismatch)),
                (.downloadBusySam, .downloading(written: 2_100_000_000, total: total)),
            ]
            for (role, phase) in tests {
                let observed = try #require(model(role).ipsw.download)
                #expect(observed.phase == phase && observed.build == finished.build)
                print("IPHONE-DOWNLOAD state=\(name) role=\(role) phase=\(observed.phase) build=\(observed.build.buildID)")
            }
            print("IPHONE-DOWNLOAD state=\(name) original=\(display.path) explicit=\(explicitFinished.phase) "
                  + "verified=\(verified) normal_gone=\(normal.goneFile?.path ?? "nil") explicit_gone=\(explicit.goneFile?.path ?? "nil")")
        case .firmwareDownloadResume:
            #expect(try model(.resumeSam).devices.first { $0.id == sam }?.productType == "iPhone18,2")
            let total: Int64 = 9_412_345_678
            let stopped: Int64 = 4_100_000_000
            let expected: [(Phone.Role, String, IPSWDownloadPhase, TimeInterval?)] = [
                (.resumeRelaunched, "23E254", .paused(written: stopped, total: total, interruption: nil), 86_400),
                (.resumeQuit, "23E254", .paused(written: stopped, total: total, interruption: .appQuit), 86_400),
                (.resumeOutdated, "23E246", .paused(written: stopped, total: total, interruption: nil), 86_400),
                (.resumeRejected, "23E254", .failed(.resumeRejected), nil),
                (.resumeNoSpace, "23E254", .paused(written: stopped, total: total, interruption:
                    .notEnoughSpace(needed: 6_300_000_000, available: 4_000_000_000)), 600),
                (.resumeSam, "23E254", .paused(written: stopped, total: total, interruption: nil), 86_400),
            ]
            for (role, build, phase, age) in expected {
                let firmware = try model(role).ipsw
                let observed = try #require(firmware.download)
                #expect(observed.phase == phase && observed.build.buildID == build)
                #expect(firmware.stoppedAt == age.map { VisualFixture.referenceDate.addingTimeInterval(-$0) })
                print("IPHONE-RESUME state=\(name) role=\(role) phase=\(observed.phase) build=\(observed.build.buildID) "
                      + "stopped_at=\(String(describing: firmware.stoppedAt))")
            }
        case .firmwareNarrow:
            for role in [Phone.Role.narrowBoth, .narrowDownloading] {
                let phone = try model(role)
                #expect(phone.devices.first { $0.id == alex }?.osVersion == "27.2.1")
                #expect(phone.lastSnapshot[alex]?.osVersion == "27.2.1" && phone.lastSnapshot[alex]?.build == "24B156")
                try verifyLookups(phone.ipsw, identifier: "iPhone18,2", both: true)
                let build = try #require(phone.ipsw.builds(productType: "iPhone18,2").first { $0.buildID == "24B156" })
                #expect(build.version == "27.2.1" && build.ipswMe?.fileSize == 13_200_000_000)
                #expect(build.ipswMe?.releaseDate == VisualFixture.referenceDate.addingTimeInterval(-86_400 * 66))
            }
            let download = try #require(model(.narrowDownloading).ipsw.download)
            #expect(download.build.version == "27.2.1" && download.build.buildID == "24B156")
            #expect(download.phase == .downloading(written: 2_100_000_000, total: 13_200_000_000))
        case .firmwareConfirm:
            let roles: [Phone.Role] = [.confirm, .confirmLow, .confirmBlocked]
            let available: [Int64] = [120_000_000_000, 30_000_000_000, 6_000_000_000]
            for (role, bytes) in zip(roles, available) {
                guard case .ready(let ready)? = try model(role).ipsw.confirm else {
                    throw WindowCaptureError(description: "missing ready facts for \(role)")
                }
                #expect(fixture.confirms[role] == ready)
                #expect(ready.build.buildID == "23E254" && ready.host == "updates.cdn-apple.com")
                #expect(ready.fileName == "iPhone18,2_26.4.1_23E254_Restore.ipsw")
                #expect(ready.size == 9_412_345_678 && ready.available == bytes && ready.total == 245_000_000_000)
                #expect(ready.lowPercent == 20 && ready.destination?.path == "/Users/fixture/Downloads")
                print("IPHONE-CONFIRM role=\(role.rawValue) ready=\(ready)")
            }
            #expect(fixture.confirms[.confirm]?.lowSpace == nil && fixture.confirms[.confirm]?.blocked == nil)
            #expect(fixture.confirms[.confirmLow]?.lowSpace != nil && fixture.confirms[.confirmLow]?.blocked == nil)
            #expect(fixture.confirms[.confirmBlocked]?.blocked != nil)
        case .menu, .menuNarrow, .notices, .dialogs:
            break
        }
    }

    private func verifyLookups(_ firmware: IPSWModel, identifier: String, both: Bool) throws {
        guard case .loaded(let target, let fetched)? = firmware.apple[identifier] else {
            throw WindowCaptureError(description: "missing fixture Apple lookup for \(identifier)")
        }
        #expect(target?.identifier == identifier && fetched == VisualFixture.referenceDate)
        if both {
            guard case .loaded(let list, let fetched)? = firmware.ipswMe[identifier] else {
                throw WindowCaptureError(description: "missing fixture ipsw.me lookup for \(identifier)")
            }
            #expect(list.identifier == identifier && fetched == VisualFixture.referenceDate)
        } else {
            #expect(firmware.ipswMe[identifier] == nil)
        }
    }

    private func verifyImports(_ seeds: [Phone.Seed]) throws {
        let longName = "sysdiagnose_2026.01.15_09-15-02+0300_iPhone-OS_iPhone_23E254.tar.gz"
        for seed in seeds {
            let m = seed.model
            let request = m.sysdiagnoseRequest[alex]
            let cleanup = m.phoneCleanup[alex]
            let progress = m.importing[alex]
            let result = m.importResult[alex]
            #expect(m.connected[alex] == (seed.role == .importDisconnected ? nil : IPhoneHandle(raw: 1)))
            switch seed.role {
            case .importCopying:
                #expect(request == nil && cleanup == nil && progress == .copying(done: 125_000_000, total: 298_000_000))
            case .importTrashFailed:
                #expect(request == nil && cleanup == nil && m.keptTrashFailed[alex] == IPhoneModel.fixtureAlexKeptArchive)
            case .importExtracting:
                #expect(request == nil && cleanup == nil && progress == .extracting)
            case .importSuccess, .importDeleted, .importDeleteFailed:
                let summary = try #require(try result?.get())
                #expect(request == nil && summary.name == longName)
                #expect(summary.summary == ImportSummary(batteryPoints: 12, skippedRows: 0, logFiles: 37,
                                                         keptPath: URL(fileURLWithPath: "/tmp/kept.tar.gz")))
                let expected: PhoneCleanup? = seed.role == .importSuccess ? nil : seed.role == .importDeleted ? .deleted : .failed(7)
                #expect(cleanup == expected)
            case .importFailed, .importCancelled, .importInterrupted:
                let expected: ImportError = seed.role == .importFailed ? .tarFailed(.exitCode(1))
                    : seed.role == .importCancelled ? .cancelled : .interrupted
                if case .failure(let error)? = result { #expect(error == expected) }
                else { Issue.record("expected iPhone fixture import failure for \(seed.role)") }
                #expect(request == nil && cleanup == nil)
            case .importWaiting, .importDisconnected:
                #expect(request == .waiting && cleanup == nil)
            case .importCreating:
                #expect(request == .creating && cleanup == nil)
            case .importAmbiguous:
                #expect(request == .ambiguous && cleanup == nil)
            case .importRequestFailed:
                #expect(request == .failed && cleanup == nil)
            case .importReady:
                guard case .ready(let ready)? = request else {
                    throw WindowCaptureError(description: "missing ready import request")
                }
                #expect(cleanup == nil && ready.name == longName && ready.size == 298_000_000 && ready.requestedAt == VisualFixture.referenceDate)
                #expect(requestIDs.insert(ready.requestID).inserted)
                print("IPHONE-REQUEST name=\(ready.name) id=\(ready.requestID) bytes=\(ready.size) date=\(ready.requestedAt)")
            default:
                Issue.record("unexpected iPhone import role \(seed.role)")
            }
            print("IPHONE-IMPORT role=\(seed.role.rawValue) request=\(String(describing: request)) cleanup=\(String(describing: cleanup)) "
                  + "progress=\(String(describing: progress)) result=\(String(describing: result)) connected=\(String(describing: m.connected[alex]))")
        }
    }
}
