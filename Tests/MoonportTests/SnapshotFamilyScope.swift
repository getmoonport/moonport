import AppKit
import Darwin
import SwiftUI
@testable import Moonport

@MainActor
final class SnapshotFamilyScope: SnapshotContentInputs.Observer, SnapshotLifetime.Probe,
                                 SnapshotStorage.Observer, SnapshotIPhone.Observer {
    typealias Object = BatteryWorkerJSON.Object
    @TaskLocal static var current: SnapshotFamilyScope?
    static var isUnbound: Bool {
        current == nil && BatteryWorkerStage.current == nil && SnapshotContentInputs.observer == nil
            && SnapshotLifetime.probe == nil && SnapshotStorage.observer == nil && SnapshotIPhone.observer == nil
            && SnapshotBattery.observer == nil && SnapshotReadiness.current == nil && SnapshotSettingsEvidence.current == nil
    }

    private final class Weak {
        weak var object: AnyObject?
        init(_ object: AnyObject) { self.object = object }
    }

    let state: String
    let reversesOrder = false
    private let theme: String
    private let family: SnapshotFamilyInventory.Family
    private let stage: BatteryWorkerDirectory
    private let leaf: BatteryWorkerDirectory
    private let files: BatteryWorkerFiles
    private let output: URL
    private weak var run: SnapshotRun?
    private weak var inputs: SnapshotContentInputs?
    private weak var host: NSView?
    private weak var window: NSWindow?
    private var owners: [Weak] = []
    private var admissions = 0
    private var entered: String?
    private var prepared: String?
    private var placed: String?
    private var restorations: [String] = []
    private var geometry: [Int] = []
    private var bodies = 0
    private var detachedBodies = 0
    private var callbackCalls = 0
    private var operationPool: Weak?
    private var appearancePool: Weak?
    private var pngDigest: String?
    private var pngLength: Int?
    private var pngProof: BatteryWorkerFileProof?
    private var reportProofs: [BatteryWorkerFileProof] = []
    let evidence = SnapshotFamilyEvidence()
    private var archiveCleanupFailures: [Error] = []
    private var finished = false
    private var cleanupComplete = false
    private(set) var failures = SnapshotFamilyEvidence.Failures()

    func recordPhoneFailure(_ error: Error, phase: String) {
        failures.record(error, phase: phase)
    }

    func takeArchiveObservations() -> [Error] {
        defer { archiveCleanupFailures.removeAll() }
        return archiveCleanupFailures
    }

    func drainArchiveObservations() {
        for cause in takeArchiveObservations() { failures.record(cause, phase: "phoneRollback") }
    }

    func requireArchiveWitness() throws {
        try requireNoFailure()
        try batteryWorkerRequire(archiveOutput != nil, "family archive acknowledgment missing")
    }

    func publish(_ run: SnapshotRun, to url: URL, png: Data) throws {
        geometry = try evidence.finalPixels(for: png)
        try beforeWrite(run, to: url, png: png)
        try run.writtenPNGs.writeFamily(png, to: url, under: leaf)
    }

    private var fixtureName: String?
    private var storageSeeds: [String] = []
    private var storageChildren: [(String, Weak)] = []
    private var storageParent: Weak?
    private var storageInteraction: Weak?
    private var storageBuilds = 0
    private var phoneSeeds: [SnapshotIPhone.Role] = []
    private var phoneTweaks: [SnapshotIPhone.Role] = []
    private var phoneBuilds = 0
    private var archive: Weak?
    private var archiveOutput: Object?
    private var archiveReversed = false

    init(item: SnapshotFamilyPlan.Item, entry: SnapshotFamilyInventory.Entry, stage: BatteryWorkerDirectory) throws {
        try batteryWorkerRequire(Self.isUnbound && item.state.utf8.elementsEqual(entry.name.utf8),
                                 "invalid or nested family occurrence")
        self.stage = stage
        state = item.state
        theme = item.theme
        family = entry.family
        output = URL(fileURLWithPath: stage.path, isDirectory: true)
        files = BatteryWorkerFiles(stage: stage)
        try files.openCurrent()
        guard let leaf = files.current else { throw BatteryWorkerError("missing family current") }
        self.leaf = leaf
    }

    static func selectsForDiscard(_ state: String) -> Bool {
        if let scope = current { return selects(state, only: scope.state) }
        return SnapshotEnv.selects(state, patterns: SnapshotEnv.onlyPatterns)
    }

    static func selects(_ state: String, only selected: String) -> Bool {
        selected.utf8.elementsEqual(state.utf8)
    }

    func verifiedOutput() throws -> URL {
        try batteryWorkerRequire(Self.current === self && !finished, "no active family output binding")
        try leaf.verify()
        return output
    }

    func admit(_ run: SnapshotRun, state: String) throws {
        let actual = try verifiedOutput()
        try batteryWorkerRequire(admissions == 0 && run.out.path == actual.path && Self.selectsForDiscard(state),
                                 "off-selection, duplicate or wrong-output family admission")
        self.run = run
        self.inputs = run.contentInputs
        admissions += 1
    }

    func perform(_ draw: () throws -> Void) throws {
        try batteryWorkerRequire(Self.isUnbound, "overlapping family inputs")
        let previous = try Preferences()
        let settings = AppSettings.shared
        let callback = settings.onAssessmentSettingsChange
        settings.onAssessmentSettingsChange = { [weak self] _ in self?.callbackCalls += 1 }
        defer { settings.onAssessmentSettingsChange = callback }
        do {
            try Self.$current.withValue(self) {
                try SnapshotContentInputs.$observer.withValue(self) {
                    try SnapshotStorage.$observer.withValue(self) {
                        try SnapshotIPhone.$observer.withValue(self) {
                            try SnapshotLifetime.$probe.withValue(self, operation: draw)
                        }
                    }
                }
            }
        } catch is SnapshotFamilyEvidence.Propagated {
            if failures.first == nil { failures.record(BatteryWorkerError("missing family failure"), phase: "draw") }
        } catch {
            failures.record(error, phase: "draw")
        }
        drainArchiveObservations()
        observe("restore") {
            try previous.verify()
            try batteryWorkerRequire(callbackCalls == 0, "assessment callback delivered during family draw")
            settings.onAssessmentSettingsChange?(settings.assessmentSettings)
            try batteryWorkerRequire(callbackCalls == 1, "assessment callback was not restored")
            try batteryWorkerRequire(Self.isUnbound, "family scope remained active")
        }
        try requireNoFailure()
        cleanupComplete = true
    }

    func beforeWrite(_ run: SnapshotRun, to url: URL, png: Data) throws {
        try requireNoFailure()
        _ = try verifiedOutput()
        try batteryWorkerRequire(self.run === run && placed == state && detachedBodies > 0 && bodies == detachedBodies
                                 && url.path == leaf.path + "/" + state + ".png" && pngDigest == nil && !png.isEmpty,
                                 "wrong family write or detach evidence")
        let entries = try FileManager.default.contentsOfDirectory(atPath: leaf.path)
        try batteryWorkerRequire(entries.isEmpty, "family current gained an entry before write")
        pngDigest = batteryWorkerSHA(png)
        pngLength = png.count
    }

    func finish(_ run: SnapshotRun, rows: [String], renderSeconds: Double, stopReason: String?) throws {
        try batteryWorkerRequire(Self.current === self && run.out.path == output.path && !finished,
                                 "wrong or repeated family finish")
        finished = true
        if let stopReason {
            if failures.first == nil { failures.record(BatteryWorkerError(stopReason), phase: "draw") }
            drainArchiveObservations()
            observe("discard") { try discard(run) }
            try requireNoFailure()
        }
        try requireNoFailure()
        try batteryWorkerRequire(self.run === run && admissions == 1 && rows == ["\(state)\tok"]
                                 && renderSeconds.isFinite && renderSeconds >= 0, "invalid family render completion")
        let png = try ownedPNG(run)
        let fd = openat(leaf.descriptor, state + ".png", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw BatteryWorkerError("cannot open owned family PNG") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let bytes = try file.readToEnd() ?? Data()
        var info = stat()
        let identity = BatteryWorkerIdentity(png)
        let digest = batteryWorkerSHA(bytes)
        try batteryWorkerRequire(fstat(fd, &info) == 0 && BatteryWorkerIdentity(info) == identity
                                 && info.st_nlink == 1 && bytes.count == pngLength && digest == pngDigest,
                                 "family PNG identity or bytes changed")
        try file.close()
        _ = try ownedPNG(run)
        pngProof = BatteryWorkerFileProof(path: "current/" + state + ".png", identity: identity,
                                          length: bytes.count, sha: digest)
        let row = Data("\(rows[0])\n# only: \(state)\n# complete 1 states (filtered)\n".utf8)
        let timing = Data(String(format: "render_seconds: %.1f\n", renderSeconds).utf8)
        for (name, bytes) in [("rendered.tsv", row), ("timing.txt", timing)] {
            try files.write(bytes, name: name)
            reportProofs.append(try verifyFile(name, directory: stage, expected: bytes))
        }
    }

    private func ownedPNG(_ run: SnapshotRun) throws -> stat {
        let name = state + ".png"
        let info = try leaf.entry(name)
        let url = URL(fileURLWithPath: leaf.path).appendingPathComponent(name)
        try batteryWorkerRequire(info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
                                 && info.st_nlink == 1 && run.writtenPNGs.owns(url, info: info),
                                 "unproved family PNG ownership")
        return info
    }

    private func discard(_ run: SnapshotRun) throws {
        try leaf.verify()
        let parent = try FileManager.default.contentsOfDirectory(atPath: stage.path)
        let names = try FileManager.default.contentsOfDirectory(atPath: leaf.path)
        try batteryWorkerRequire(parent == ["current"] && (names.isEmpty || names == [state + ".png"]),
                                 "extra family output on discard")
        let currentBefore = try stage.entry("current")
        try leaf.verify()
        let verifiedNames = try FileManager.default.contentsOfDirectory(atPath: leaf.path)
        let verifiedParent = try FileManager.default.contentsOfDirectory(atPath: stage.path)
        let currentAfter = try stage.entry("current")
        try batteryWorkerRequire(verifiedParent == parent && verifiedNames == names
                                 && BatteryWorkerIdentity(currentBefore) == leaf.identity
                                 && BatteryWorkerIdentity(currentAfter) == leaf.identity
                                 && currentBefore.st_mtimespec.tv_sec == currentAfter.st_mtimespec.tv_sec
                                 && currentBefore.st_mtimespec.tv_nsec == currentAfter.st_mtimespec.tv_nsec
                                 && currentBefore.st_ctimespec.tv_sec == currentAfter.st_ctimespec.tv_sec
                                 && currentBefore.st_ctimespec.tv_nsec == currentAfter.st_ctimespec.tv_nsec,
                                 "family output changed during discard preflight")
        if !names.isEmpty {
            let png = try ownedPNG(run)
            let checked = try ownedPNG(run)
            try batteryWorkerRequire(BatteryWorkerIdentity(png) == BatteryWorkerIdentity(checked)
                                     && unlinkat(leaf.descriptor, names[0], 0) == 0, "family PNG discard failed")
        }
        try leaf.removeIfEmpty()
    }

    private func requireNoFailure() throws {
        if failures.first != nil { throw SnapshotFamilyEvidence.Propagated() }
    }

    private func observe(_ phase: String, _ body: () throws -> Void) {
        do { try body() } catch { failures.record(error, phase: phase) }
    }

    func didEnter(_ state: String) {
        observe("enter") {
            try batteryWorkerRequire(Self.selectsForDiscard(state) && entered == nil && admissions == 1
                                     && inputs != nil, "wrong or repeated family input entry")
            entered = state
        }
    }

    func didSeed(_ model: AppModel) { owners.append(Weak(model)) }

    func didLeave(_ state: String) {
        observe("leave") {
            try batteryWorkerRequire(Self.selectsForDiscard(state) && entered == state && restorations.isEmpty,
                                     "wrong or repeated family input restoration")
            restorations.append(state)
        }
    }

    func preparedContent() {
        observe("prepare") {
            let trial = SnapshotReadiness.current
            try batteryWorkerRequire(entered == state && prepared == nil && trial?.state == state
                                     && trial?.mode == .candidate, "wrong or repeated family prepared content")
            prepared = trial?.state
        }
    }

    func bodyEvaluated() {
        bodies += 1
        if detachedBodies != 0 { failures.record(BatteryWorkerError("retired family body evaluated"), phase: "retire") }
    }

    private func activeAppearance(_ name: NSAppearance.Name?) -> Bool {
        name == (theme == "dark" ? .darkAqua : .aqua)
    }

    func didPlace(_ host: NSView, _ window: NSWindow) throws {
        try requireNoFailure()
        let trial = SnapshotReadiness.current
        let scale = window.backingScaleFactor
        let width = Int(exactly: (window.frame.width * scale).rounded())
        let height = Int(exactly: (window.frame.height * scale).rounded())
        try batteryWorkerRequire(placed == nil && prepared == state && trial?.state == state
                                 && trial?.mode == .candidate && host.superview === window.contentView
                                 && host.window === window && !window.isVisible && scale == 2
                                 && activeAppearance(NSApplication.shared.appearance?.name)
                                 && activeAppearance(host.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]))
                                 && (width ?? 0) > 0 && (height ?? 0) > 0, "wrong family placement or trial")
        self.host = host
        self.window = window
        try recordPlacement(state: trial!.state, pixels: [width!, height!])
    }

    func recordPlacement(state: String, pixels: [Int]) throws {
        try batteryWorkerRequire(placed == nil && prepared == self.state && state == self.state
                                 && pixels.count == 2 && pixels.allSatisfy { $0 > 0 }
                                 && SnapshotReadiness.current?.state == state
                                 && SnapshotReadiness.current?.mode == .candidate, "wrong family placement witness")
        geometry = pixels
        placed = state
        operationPool = Self.sentinel()
    }

    func willWrite() {
        observe("detach") {
            try batteryWorkerRequire(placed == state && detachedBodies == 0 && bodies > 0
                                     && host?.superview == nil && host?.window == nil
                                     && window?.contentView == nil && window?.isVisible != true
                                     && SnapshotReadiness.current == nil, "wrong family detach or active trial")
            detachedBodies = bodies
        }
    }

    func willRestore() {
        guard placed != nil else { return }
        observe("pool") {
            try BatteryWorkerReleaseEvidence.verifyBoundary(sentinelPresent: operationPool != nil,
                sentinelAlive: operationPool?.object != nil, appearanceRestored: activeAppearance(NSApplication.shared.appearance?.name),
                trialRestored: SnapshotReadiness.current == nil, phase: "family willRestore")
            appearancePool = Self.sentinel()
        }
    }

    @inline(never)
    private static func sentinel() -> Weak {
        let object = NSObject()
        let probe = Weak(object)
        _ = Unmanaged.passRetained(object).autorelease()
        return probe
    }

    func finalize() throws -> Object {
        try requireNoFailure()
        try verifyRetired()
        try batteryWorkerRequire(cleanupComplete && finished && admissions == 1 && entered == state
                                 && prepared == state && placed == state && restorations == [state]
                                 && operationPool != nil && appearancePool != nil && operationPool?.object == nil
                                 && appearancePool?.object == nil && callbackCalls == 1,
                                 "family occurrence incomplete at retirement")
        let facts: Object
        switch family {
        case .storageEnglish, .storageRussian:
            try batteryWorkerRequire(fixtureName == state && storageSeeds.first != nil && storageParent != nil
                                     && storageInteraction != nil && storageBuilds == 1, "missing Storage parent")
            facts = ["storageSeeds": storageSeeds, "storageChildren": storageChildren.map(\.0),
                     "storageParents": 1, "storageInteractions": 1, "storageBuilds": storageBuilds]
        case .iphone:
            try batteryWorkerRequire(fixtureName == state && phoneBuilds == 1 && phoneSeeds == phoneTweaks,
                                     "missing iPhone fixture or inputs")
            if state == "content-iphone-import-\(theme)" {
                try batteryWorkerRequire(archiveOutput != nil && archiveReversed, "iPhone archive rollback is unproved")
            }
            facts = ["phoneRoles": phoneSeeds.map(\.rawValue), "phoneBuilds": phoneBuilds, "archive": archiveOutput as Any? ?? NSNull(),
                     "archiveRolledBack": archiveReversed]
        default:
            facts = [:]
        }
        guard let pngProof else { throw BatteryWorkerError("missing family PNG proof") }
        try leaf.verify()
        let entries = try FileManager.default.contentsOfDirectory(atPath: stage.path)
        let pngs = try FileManager.default.contentsOfDirectory(atPath: leaf.path)
        try batteryWorkerRequire(Set(entries) == ["current", "rendered.tsv", "timing.txt"]
                                 && pngs == [state + ".png"], "missing or extra family artifacts")
        try batteryWorkerRequire(reportProofs.map(\.path) == ["rendered.tsv", "timing.txt"], "missing family report proofs")
        let reports = try reportProofs.map { try verifyFile($0.path, directory: stage, original: $0) }
        let originalPNG = try verifyFile(state + ".png", directory: leaf, original: pngProof)
        return ["assignment": ["admitted": state, "entered": entered!, "prepared": prepared!, "placed": placed!,
                               "written": state, "restored": restorations[0]], "fixture": facts,
                "geometry": ["scale": 2, "pixels": geometry], "bindings": leaf.bindings,
                "counts": ["bodies": bodies, "retiredBodies": 0, "survivors": 0, "pools": 2, "callbacks": callbackCalls],
                "files": ([originalPNG] + reports).map(\.json)]
    }

    private func verifyFile(_ name: String, directory: BatteryWorkerDirectory, expected: Data? = nil,
                            original: BatteryWorkerFileProof? = nil) throws -> BatteryWorkerFileProof {
        let before = try directory.entry(name)
        let fd = openat(directory.descriptor, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw BatteryWorkerError("cannot open original family file \(name)") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        let identity = BatteryWorkerIdentity(before)
        try batteryWorkerRequire(fstat(fd, &info) == 0 && info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
                                 && info.st_nlink == 1 && info.st_size > 0 && BatteryWorkerIdentity(info) == identity,
                                 "unproved family file \(name)")
        let bytes = try file.readToEnd() ?? Data()
        let after = try directory.entry(name)
        let digest = batteryWorkerSHA(bytes)
        try batteryWorkerRequire(BatteryWorkerIdentity(after) == identity && after.st_nlink == 1 && after.st_size == info.st_size
                                 && bytes.count == info.st_size && (expected == nil || expected == bytes)
                                 && (original == nil || (original?.identity == identity && original?.sha == digest
                                                        && original?.length == bytes.count)), "changed family file \(name)")
        try file.close()
        return BatteryWorkerFileProof(path: directory === leaf ? "current/" + name : name,
                                      identity: identity, length: bytes.count, sha: digest)
    }

    func verifyRetired() throws {
        try requireNoFailure()
        try batteryWorkerRequire(run == nil && inputs == nil && host == nil && window == nil
                                 && owners.allSatisfy { $0.object == nil } && bodies > 0 && bodies == detachedBodies,
                                 "retained family work or fixture owners")
    }

    func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws {
        try batteryWorkerRequire(entered == state && fixtureName == nil && Self.selectsForDiscard(name),
                                 "wrong or repeated Storage or iPhone preparation")
        fixtureName = name
    }

    func willSeed(_ state: String, barKind: String?) {
        observe("storageSeed") {
            try batteryWorkerRequire(fixtureName == self.state, "Storage seed outside selected setup")
            if let barKind {
                let index = storageChildren.count
                try batteryWorkerRequire(state == "bars" && storageSeeds.count == index + 1
                                         && index < SnapshotStorage.barKinds.count && SnapshotStorage.barKinds[index] == barKind,
                                         "unexpected Storage bar seed")
                storageSeeds.append(barKind)
            } else {
                try batteryWorkerRequire(storageSeeds.isEmpty, "repeated Storage parent seed")
                storageSeeds.append(state)
            }
        }
    }

    func didPrepareBar(_ model: AppModel, kind: String) {
        observe("storageChild") {
            try batteryWorkerRequire(storageSeeds.count == storageChildren.count + 2 && storageSeeds.last == kind
                                     && !storageChildren.contains { $0.1.object === model }, "wrong or duplicate Storage bar owner")
            let owner = Weak(model)
            storageChildren.append((kind, owner))
            owners.append(owner)
        }
    }

    func didPrepare(_ model: AppModel, ui: StorageInteraction) throws {
        let expected = storageSeeds.first == "bars" ? SnapshotStorage.barKinds : []
        try batteryWorkerRequire(storageParent == nil && storageInteraction == nil && storageSeeds.count == expected.count + 1
                                 && storageChildren.map(\.0) == expected
                                 && storageChildren.allSatisfy { $0.1.object != nil && $0.1.object !== model },
                                 "wrong Storage parent or incomplete children")
        let parent = Weak(model)
        let interaction = Weak(ui)
        storageParent = parent
        storageInteraction = interaction
        owners.append(contentsOf: [parent, interaction])
    }

    func didBuild(_ model: AppModel, ui: StorageInteraction) {
        observe("storageBuild") {
            try batteryWorkerRequire(storageBuilds == 0 && storageParent?.object === model && storageInteraction?.object === ui,
                                     "unexpected Storage build owners")
            storageBuilds += 1
        }
    }

    func didSeed(_ seed: SnapshotIPhone.Seed) {
        phoneSeeds.append(seed.role)
        owners.append(contentsOf: [Weak(seed.model), Weak(seed.store), Weak(seed.types)])
    }

    func didTweak(_ seed: SnapshotIPhone.Seed) { phoneTweaks.append(seed.role) }
    func didProject(_ role: SnapshotIPhone.Role?) {}
    func didWatch(_ watch: SnapshotIPhone.FirmwareDependencies, probe: URL, displayed: URL, gone: Bool) {}
    func didConsume(_ seed: SnapshotIPhone.Seed) {}

    func didPrepare(_ fixture: SnapshotIPhone.Fixture) throws {
        try batteryWorkerRequire(fixture.name == state && fixture.entry.roles == phoneSeeds && phoneSeeds == phoneTweaks
                                 && fixture.seeds.map(\.role) == phoneSeeds, "iPhone declared inputs or order differs")
        if fixture.entry.kind == .imports {
            try batteryWorkerRequire(phoneSeeds.count == 15 && archiveOutput != nil && archive?.object != nil,
                                     "missing selected iPhone import context")
        }
    }

    func didBuild(_ fixture: SnapshotIPhone.Fixture) {
        observe("phoneBuild") {
            try batteryWorkerRequire(fixture.name == state && phoneBuilds == 0, "unselected or repeated iPhone build")
            phoneBuilds += 1
        }
    }

    func didAcquire(_ archive: SnapshotIPhoneArchive) {
        observe("phoneAcquire") {
            guard let binding = archive.outputProof, let owned = archive.archiveProof else {
                throw BatteryWorkerError("missing exclusive iPhone archive proofs")
            }
            try leaf.verify()
            try batteryWorkerRequire(self.archive == nil && fixtureName == state && archive.state == state
                                     && binding.url.path == stage.path && binding.root.device == stage.identity.device
                                     && binding.root.inode == stage.identity.inode && binding.current.device == leaf.identity.device
                                     && binding.current.inode == leaf.identity.inode, "iPhone archive bound to a different occurrence")
            let probe = Weak(archive)
            self.archive = probe
            owners.append(probe)
            let identities = [owned.parent, owned.root, owned.device, owned.file].map { identity in
                ["device": Int64(identity.device), "inode": identity.inode] as Object
            }
            let proof: Object = ["output": binding.url.path, "root": archive.root.path, "file": archive.file.path,
                                 "owners": identities, "resolverVerified": true]
            try evidence.witnessArchive(proof)
            archiveOutput = proof
        }
    }

    func didClose(_ archive: SnapshotIPhoneArchive) {
        guard self.archive != nil else { return }
        do {
            try batteryWorkerRequire(self.archive?.object === archive && !archiveReversed, "wrong or repeated iPhone rollback")
            for url in [archive.file, archive.file.deletingLastPathComponent(), archive.root] {
                var info = stat()
                let result = lstat(url.path, &info)
                try batteryWorkerRequire(result != 0 && errno == ENOENT, "owned iPhone archive entry remains: \(url.path)")
            }
            archiveReversed = true
        } catch {
            archiveCleanupFailures.append(error)
        }
    }

    @MainActor
    private struct Preferences {
        private let raw: (values: NSDictionary, absent: Set<String>)
        private let argument: NSDictionary
        private let effective: NSDictionary
        private let assessment: AssessmentSettings
        private let sharedRaw: SnapshotBattery.SharedRaw
        private let choice: LanguageChoice
        private let language: AppLanguage
        private let forced: Bool
        private let appearance: NSAppearance?
        private let scroller: NSScroller.Style

        private static var keys: Set<String> {
            Set(SnapshotContentInputs.commonKeys + SnapshotContentInputs.settingsKeys
                + SnapshotContentInputs.languageKeys + [GlassTint.fixtureReduceTransparencyKey])
        }

        init() throws {
            let defaults = UserDefaults.standard
            let settings = AppSettings.shared
            raw = BatteryWorkerBoundary.readRaw(Self.keys)
            argument = defaults.volatileDomain(forName: UserDefaults.argumentDomain) as NSDictionary
            effective = defaults.dictionaryRepresentation().filter { Self.keys.contains($0.key) } as NSDictionary
            assessment = settings.assessmentSettings
            sharedRaw = SnapshotBattery.SharedRaw()
            choice = L10nStore.shared.choice
            language = L10nStore.shared.language
            forced = VisualFixture.forced
            appearance = NSApplication.shared.appearance
            scroller = NSScroller.preferredScrollerStyle
            try batteryWorkerRequire([raw.values, argument, effective].allSatisfy { SnapshotSettingsEvidence.rawEqual($0, $0) },
                                     "unsupported family settings evidence")
        }

        func verify() throws {
            let actual = try Self()
            try BatteryWorkerBoundary.verifyRaw(raw, actual.raw)
            try batteryWorkerRequire(SnapshotSettingsEvidence.rawEqual(argument, actual.argument)
                                     && SnapshotSettingsEvidence.rawEqual(effective, actual.effective)
                                     && assessment == actual.assessment && sharedRaw == actual.sharedRaw
                                     && choice == actual.choice && language == actual.language && forced == actual.forced
                                     && appearance === actual.appearance && scroller == actual.scroller
                                     && SnapshotReadiness.current == nil, "family scroller, appearance, trial or settings were not restored")
        }
    }
}

@MainActor
struct SnapshotFamilyBody<Content: View>: View {
    let scope: SnapshotFamilyScope
    let content: Content

    init(scope: SnapshotFamilyScope, content: Content) {
        self.scope = scope
        self.content = content
        scope.preparedContent()
    }

    var body: some View {
        let _ = scope.bodyEvaluated()
        content
    }
}
