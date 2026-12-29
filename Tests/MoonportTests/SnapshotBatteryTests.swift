import AppKit
import Darwin
import Synchronization
import Testing
@testable import Moonport

private typealias Battery = SnapshotBattery

private let batteryOrderFilters = [
    "content-battery-normal-dark", "content-battery-raw-dark", "content-battery-adapter-wide-dark",
    "content-battery-partial-dark", "content-battery-failed-empty-dark", "content-battery-serial-dark",
    "content-battery-contrast-details-dark", "content-battery-ru-844-dark", "content-battery-bars-dark",
    "content-battery-page-844-light", "content-battery-details-light", "content-battery-raw-light",
    "content-battery-minimal-light", "content-battery-service-light", "content-battery-reading-light",
    "content-battery-failed-saved-light", "content-battery-inspect-light", "content-battery-inspect-low-light",
    "content-battery-contrast-light", "content-battery-ru-844-light",
]
private let batteryFailureFilters = ["content-battery-raw-dark", "content-battery-bars-dark"]
private let preWorkCause = "injected Battery pre-work failure"
private let setupCause = "injected Battery setup failure"

extension SerialTests {
    @Suite @MainActor struct SnapshotBatteryTests {
        @Test func inventoryPreservesOrderAndInputs() throws {
            let widths = [844, 944, 1094, 1224]
            let suffixes = widths.map { "page-\($0)" } + """
                details normal raw above-design on-battery low critical minimal service plugged full adapter-wide
                adapter-unknown partial reading failed-saved failed-empty lpm-on inspect inspect-low serial contrast
                contrast-details ru-844 bars
                """.split(whereSeparator: \.isWhitespace).map(String.init)
            let singleRoles: [Battery.Role] = [
                .worn, .worn, .worn, .worn, .worn, .normal, .raw, .aboveDesign, .onBattery, .low,
                .critical, .minimal, .service, .plugged, .full, .adapterWide, .adapterUnknown, .partial,
                .reading, .failedSaved, .failedEmpty, .lpmOn, .worn, .worn, .serial17,
            ]
            let roleLists = singleRoles.map { [$0] } + [
                [.worn, .service], [.serial17], [.worn], [.worn, .service, .partial, .reading, .failedSaved],
            ]
            #expect(Set(roleLists.flatMap { $0 }).count == 19)
            #expect(Set(roleLists.flatMap { $0 }) == Set(Battery.Role.allCases))
            var allNames: [String] = []
            for mode in ["dark", "light"] {
                let selected = mode == "dark" ? Array(batteryOrderFilters.prefix(9)) : Array(batteryOrderFilters.suffix(11))
                for reversed in [false, true] {
                    let inventory = Battery.inventory(reversed: reversed)
                    let indices = reversed ? Array(suffixes.indices.reversed()) : Array(suffixes.indices)
                    let names = inventory.map { $0.name(in: mode) }
                    #expect(inventory.count == 29)
                    #expect(names == indices.map { "content-battery-\(suffixes[$0])-\(mode)" })
                    #expect(names.filter { SnapshotEnv.selects($0, patterns: batteryOrderFilters) }
                            == (reversed ? Array(selected.reversed()) : selected))
                    #expect(inventory.filter { $0.displayLanguage == .ru }.count == 1)
                    if !reversed { allNames += names }
                    for (entry, index) in zip(inventory, indices) {
                        let suffix = suffixes[index]
                        #expect(entry.roles == roleLists[index] && entry.seedLanguage == .en)
                        #expect(entry.displayLanguage == (suffix == "ru-844" ? .ru : .en))
                        let width = index < widths.count ? CGFloat(widths[index]) : (index == 15 || index == 27 ? 844 : 1094)
                        let page = Battery.Page(width: width, open: [4, 12, 16, 24, 26, 27].contains(index),
                                                inspection: index == 22 ? 1 : (index == 23 ? 2 : nil),
                                                shown: index == 24 || index == 26, copied: index == 24)
                        let kind: Battery.Entry.Kind = switch index {
                        case 25: .contrast(page)
                        case 26: .contrastDetails(page)
                        case 28: .bars
                        default: .page(page)
                        }
                        #expect(entry.kind == kind && entry.captureWidth == (index == 28 ? 1150 : width + 40))
                    }
                }
            }
            #expect(allNames.count == 58 && Set(allNames).count == 58)
        }

        @Test func rawOwnershipRollsBackAndReportsFailures() throws {
            let fake = RawOperationsRecorder()
            let owner = fake.owner()
            try owner.acquire()
            #expect(owner.settings == "private" && owner.identity == fake.created && fake.stored != nil)
            try owner.close()
            fake.observed = fake.replacement
            fake.stored = ["later-occupant": true]
            let closed = fake.events
            try owner.close()
            #expect(fake.events == closed && fake.observed == fake.replacement && fake.stored?["later-occupant"] != nil)
            #expect(fake.events == ["open", "create", "configure", "remove-directory", "remove-suite"])

            for setup in SetupFailure.allCases {
                let fake = RawOperationsRecorder()
                fake.failure = setup
                if setup == .domain { fake.stored = ["sentinel": true] }
                if setup == .existingDirectory { fake.observed = fake.replacement }
                let owner = fake.owner()
                let error = #expect(throws: WindowCaptureError.self) { try owner.acquire() }
                #expect(error?.description.contains(setup.diagnostic) == true)
                if setup == .lostIdentity {
                    let disposal = #expect(throws: WindowCaptureError.self) { try owner.close() }
                    #expect(disposal?.description.contains("refusing to remove Battery raw directory") == true)
                } else {
                    try owner.close()
                }
                #expect(fake.events == setup.events)
                #expect((fake.stored?["sentinel"] != nil) == (setup == .domain))
                #expect(fake.observed == (setup == .existingDirectory ? fake.replacement : nil))
            }

            for replacement in [nil, RawOperationsRecorder().replacement, RawOperationsRecorder().symlink] {
                let fake = RawOperationsRecorder()
                let owner = fake.owner()
                try owner.acquire()
                fake.observed = replacement
                let error = #expect(throws: WindowCaptureError.self) { try owner.close() }
                #expect(error?.description.contains("refusing to remove Battery raw directory \(owner.directory.path)") == true)
                #expect(fake.events == ["open", "create", "configure", "remove-suite"])
                #expect(fake.observed == replacement && fake.stored == nil)
            }

            let residual = RawOperationsRecorder()
            residual.leavesStoredKeys = true
            let residualOwner = residual.owner()
            try residualOwner.acquire()
            let lingering = #expect(throws: WindowCaptureError.self) { try residualOwner.close() }
            #expect(lingering?.description == "Battery raw suite \(residualOwner.suite): stored keys remain: [\"raw\"]")

            let broken = RawOperationsRecorder()
            broken.removeFails = true
            let brokenOwner = broken.owner()
            try brokenOwner.acquire()
            let cleanup = SnapshotFixtureCleanup()
            var restored = false
            var disposal: Error?
            cleanup.register { restored = true }
            cleanup.register {
                do { try brokenOwner.close() } catch { disposal = error }
            }
            cleanup.restore()
            #expect(restored && broken.stored == nil && broken.observed == broken.created)
            #expect(broken.events == ["open", "create", "configure", "remove-directory", "remove-suite"])
            let state = batteryFailureFilters[0]
            let resource = "Battery raw directory \(brokenOwner.directory.path): injected removal failure"
            var published = false
            let primary = #expect(throws: WindowCaptureError.self) {
                try Battery.checkDisposal(disposal, state: state, finishIfStopped: {})
                published = true
            }
            #expect(!published && primary?.description == "\(state): Battery cleanup failed: \(resource)")
            let firstCause = batteryStopDiagnostic(state: state, cause: setupCause)
            var secondary: [String] = []
            let stopped = #expect(throws: WindowCaptureError.self) {
                try Battery.checkDisposal(disposal, state: state, finishIfStopped: {
                    throw WindowCaptureError(description: firstCause)
                }, report: { secondary.append($0) })
                published = true
            }
            #expect(!published && stopped?.description == firstCause)
            #expect(secondary == ["BATTERY-CLEANUP \(state) secondary: \(resource)"])
        }

        @Test(.enabled(if: batteryCandidateFilter("fixture-selected-*")))
        func unmatchedBatteryDoesNoFixtureWork() throws {
            try withBatteryRun { run in
                let probe = BatteryDispatchProbe()
                try withBatteryOuterTrial {
                    try Battery.$observer.withValue(probe) {
                        try SnapshotLifetime.$probe.withValue(probe) {
                            let controls = try Battery.makeControls(reference: VisualFixture.referenceDate,
                                                                    rawOperations: probe.rawOperations)
                            #expect(controls == nil)
                            for mode in ["dark", "light"] {
                                try Battery.render(in: run, mode: mode, controls: controls, reference: VisualFixture.referenceDate,
                                                   rawOperations: probe.rawOperations, makeModel: probe.makeModel)
                                try run.finishIfCandidateStopped()
                            }
                        }
                    }
                }
                #expect(probe.events.isEmpty)
                #expect(try FileManager.default.contentsOfDirectory(atPath: run.out.path) == ["current"])
                #expect(try FileManager.default.contentsOfDirectory(atPath: run.out.appendingPathComponent("current").path).isEmpty)
            }
        }
    }

    @Test(.enabled(if: batteryCandidateFilter("content-battery-*")))
    @MainActor
    func selectedBatteryFailureStopsRun() throws {
        try withBatteryRun { run in
            let state = batteryFailureFilters[0]
            let probe = BatteryDispatchProbe(expected: state)
            let entries = try ["content-battery-raw", "content-battery-bars"].map { base in
                try #require(Battery.inventory().first { $0.base == base })
            }
            try withBatteryOuterTrial {
                expectBatterySetupIssue(state: state, cause: preWorkCause) {
                    do {
                        try Battery.$observer.withValue(probe) {
                            try SnapshotLifetime.$probe.withValue(probe) {
                                for entry in entries {
                                    try Battery.dispatch(entry, in: run, mode: "dark", controls: nil,
                                                         reference: VisualFixture.referenceDate,
                                                         rawOperations: probe.rawOperations, makeModel: probe.makeModel)
                                }
                            }
                        }
                    } catch {
                        Issue.record("Battery dispatch unexpectedly threw: \(error)")
                    }
                }
                #expect(probe.events == ["prepare \(state)", "cleanup", "restore"])
                let error = #expect(throws: WindowCaptureError.self) { try run.finishIfCandidateStopped() }
                #expect(error?.description == batteryStopDiagnostic(state: state, cause: preWorkCause))
                print("BATTERY-SELECTED-FAILURE state=\(state) events=\(probe.events) diagnostic=\(error?.description ?? "missing")")
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: run.out.path).isEmpty)
        }
    }
}

private enum SetupFailure: CaseIterable {
    case domain, nilSuite, existingDirectory, create, lostIdentity, configure

    var diagnostic: String {
        switch self {
        case .domain: "suite already exists"
        case .nilSuite: "cannot open Battery raw suite"
        case .existingDirectory: "directory already exists"
        case .create: "injected create failure"
        case .lostIdentity: "cannot identify created Battery raw directory"
        case .configure: "injected configure failure"
        }
    }

    var events: [String] {
        switch self {
        case .domain: []
        case .nilSuite: ["open"]
        case .existingDirectory: ["open", "remove-suite"]
        case .create, .lostIdentity: ["open", "create", "remove-suite"]
        case .configure: ["open", "create", "configure", "remove-directory", "remove-suite"]
        }
    }
}

@MainActor
private final class RawOperationsRecorder {
    let created = Battery.DirectoryIdentity(type: mode_t(S_IFDIR), device: 1, inode: 2)
    let replacement = Battery.DirectoryIdentity(type: mode_t(S_IFDIR), device: 1, inode: 3)
    let symlink = Battery.DirectoryIdentity(type: mode_t(S_IFLNK), device: 1, inode: 2)
    var stored: [String: Any]?
    var observed: Battery.DirectoryIdentity?
    var failure: SetupFailure?
    var removeFails = false
    var leavesStoredKeys = false
    private(set) var events: [String] = []

    func owner() -> Battery.RawOwner<String> {
        Battery.RawOwner(suffix: "1.sentinel", operations: .init(
            temporaryDirectory: { URL(fileURLWithPath: "/sentinel") },
            domain: { _ in self.stored },
            openSuite: { _ in
                self.events.append("open")
                guard self.failure != .nilSuite else { return nil }
                return .init(configure: {
                    self.events.append("configure")
                    self.stored = ["raw": true]
                    if self.failure == .configure {
                        throw WindowCaptureError(description: "injected configure failure")
                    }
                    return "private"
                }, remove: {
                    self.events.append("remove-suite")
                    if !self.leavesStoredKeys { self.stored = nil }
                })
            },
            identity: { _ in self.observed },
            createDirectory: { _ in
                self.events.append("create")
                if self.failure == .create { throw WindowCaptureError(description: "injected create failure") }
                if self.failure != .lostIdentity { self.observed = self.created }
            },
            removeDirectory: { _ in
                self.events.append("remove-directory")
                if self.removeFails { throw WindowCaptureError(description: "injected removal failure") }
                self.observed = nil
            }))
    }
}

private func batteryCandidateFilter(_ filter: String) -> Bool {
    let env = ProcessInfo.processInfo.environment
    return env[SnapshotReadiness.environmentKey] == "candidate" && env["MACDASH_SNAPSHOTS_ONLY"] == filter
}

private func batteryStopDiagnostic(state: String, cause: String) -> String {
    "snapshot run stopped at \(state): \(cause); rendered.tsv not written"
}

@MainActor
private func expectBatterySetupIssue(state: String, cause: String, _ operation: () -> Void) {
    let consumed = Mutex(false)
    withKnownIssue("The selected Battery fixture records its deliberate setup failure") {
        operation()
    } matching: { issue in
        guard case .unconditional = issue.kind, issue.comments.count == 1,
              issue.comments.first?.rawValue == "\(state): snapshot failed, run stopped: \(cause)"
        else { return false }
        return consumed.withLock { matched in
            guard !matched else { return false }
            matched = true
            return true
        }
    }
    #expect(consumed.withLock { $0 })
}

@MainActor
private func withBatteryRun(_ operation: (SnapshotRun) throws -> Void) throws {
    let out = FileManager.default.temporaryDirectory.appendingPathComponent("moonport-battery-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: out) }
    try operation(SnapshotRun(out: out))
}

@MainActor
private func withBatteryOuterTrial(_ operation: () throws -> Void) throws {
    let appearance = NSApplication.shared.appearance
    let trial = SnapshotReadiness.current
    defer {
        #expect(NSApplication.shared.appearance === appearance)
        #expect(SnapshotReadiness.current?.state == trial?.state && SnapshotReadiness.current?.mode == trial?.mode)
    }
    try SnapshotReadiness.withState("battery-prior", modeValue: "legacy") {
        defer {
            #expect(NSApplication.shared.appearance === appearance)
            #expect(SnapshotReadiness.current?.state == "battery-prior" && SnapshotReadiness.current?.mode == .legacy)
        }
        try operation()
    }
}

@MainActor
private final class BatteryDispatchProbe: Battery.Observer, SnapshotLifetime.Probe {
    let reversesOrder = false
    let expected: String?
    private(set) var events: [String] = []

    init(expected: String? = nil) { self.expected = expected }

    var rawOperations: Battery.RawOperations<AppSettings> {
        .init(temporaryDirectory: { preconditionFailure("unexpected Battery temporary directory lookup") },
              domain: { _ in preconditionFailure("unexpected Battery domain lookup") },
              openSuite: { _ in preconditionFailure("unexpected Battery suite open") },
              identity: { _ in preconditionFailure("unexpected Battery directory lookup") },
              createDirectory: { _ in preconditionFailure("unexpected Battery directory creation") },
              removeDirectory: { _ in preconditionFailure("unexpected Battery directory removal") })
    }

    func makeModel() -> AppModel { preconditionFailure("unexpected Battery model construction") }

    func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws {
        events.append("prepare \(name)")
        guard name == expected else { throw WindowCaptureError(description: "unexpected Battery preparation: \(name)") }
        #expect(NSApplication.shared.appearance?.name == .darkAqua)
        #expect(SnapshotReadiness.current?.state == "battery-prior" && SnapshotReadiness.current?.mode == .legacy)
        cleanup.register { self.events.append("cleanup") }
        throw WindowCaptureError(description: preWorkCause)
    }

    func willMakeBlock() { events.append("block") }
    func willSeed(_ role: Battery.Role) { events.append("seed \(role)") }
    func didPrepare(_ fixture: Battery.Fixture) throws { events.append("prepared") }
    func didBuild(_ fixture: Battery.Fixture) { events.append("build") }
    func didPlace(_ host: NSView, _ window: NSWindow) throws { events.append("place") }
    func willWrite() { events.append("write") }
    func willRestore() {
        #expect(NSApplication.shared.appearance?.name == .darkAqua)
        #expect(SnapshotReadiness.current?.state == "battery-prior" && SnapshotReadiness.current?.mode == .legacy)
        events.append("restore")
    }
}

extension SerialTests {
    @Test(.enabled(if: batteryLiveEnabled(filters: batteryFailureFilters)))
    @MainActor
    func liveCanarySnapshotBatteryFailure() throws {
        let out = try guardedBatteryOutput(filters: batteryFailureFilters)
        let state = batteryFailureFilters[0]
        let probe = BatteryRenderProbe(expected: [state], reversesOrder: false)
        var diagnostic: String?
        expectBatterySetupIssue(state: state, cause: setupCause) {
            do {
                try probe.runContent()
            } catch let error as WindowCaptureError {
                diagnostic = error.description
            } catch {
                Issue.record("unexpected Battery failure: \(error)")
            }
        }
        #expect(diagnostic == batteryStopDiagnostic(state: state, cause: setupCause))
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
        probe.verifyTotals(success: false)
        print("BATTERY-FAILURE state=\(state) diagnostic=\(diagnostic ?? "missing")")
    }

    @Test(.enabled(if: batteryLiveEnabled(filters: batteryOrderFilters)))
    @MainActor
    func liveCanarySnapshotBatteryOrder() throws {
        let out = try guardedBatteryOutput(filters: batteryOrderFilters)
        let expected = Array(batteryOrderFilters.prefix(9).reversed()) + Array(batteryOrderFilters.suffix(11).reversed())
        let probe = BatteryRenderProbe(expected: expected, reversesOrder: true)
        try probe.runContent()
        probe.verifyTotals(success: true)

        let trailer = batteryOrderFilters.map { "# only: \($0)" } + ["# complete 20 states (filtered)"]
        let rows = expected.map { "\($0)\tok" } + trailer
        #expect(try String(contentsOf: out.appendingPathComponent("rendered.tsv"), encoding: .utf8)
                == rows.joined(separator: "\n") + "\n")
        let current = out.appendingPathComponent("current")
        #expect(try FileManager.default.contentsOfDirectory(atPath: current.path).sorted() == expected.map { "\($0).png" }.sorted())
        for name in expected {
            let file = current.appendingPathComponent("\(name).png")
            let bytes = try Data(contentsOf: file).count
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            let length = try #require(attributes[.size] as? NSNumber)
            #expect(attributes[.type] as? FileAttributeType == .typeRegular && bytes > 0 && length.intValue == bytes)
            print("BATTERY-FILE state=\(name) bytes=\(bytes) file_bytes=\(length)")
        }
    }
}

private func batteryLiveEnabled(filters: [String]) -> Bool {
    let env = ProcessInfo.processInfo.environment
    return env["MACDASH_LIVE"] == "1" && env[SnapshotReadiness.environmentKey] == "candidate"
        && SnapshotEnv.outDir != nil && SnapshotEnv.onlyPatterns == filters
}

@MainActor
private func guardedBatteryOutput(filters: [String]) throws -> URL {
    try #require(batteryLiveEnabled(filters: filters))
    let out = try #require(SnapshotEnv.outDir)
    let fixed = try #require(ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"])
    let home = NSHomeDirectory()
    let account = try #require(getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) })
    func canonical(_ path: String) -> URL {
        URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
    }
    try #require(fixed.hasPrefix("/") && canonical(fixed) == canonical(home), "fixed home is ineffective")
    try #require(!account.isEmpty && canonical(home) != canonical(account) && canonical(home) != canonical(out.path),
                 "isolated home must differ from the account home and snapshot output")
    try #require(SnapshotEnv.formattingLocaleIsPinned(), "missing effective pins: \(SnapshotEnv.localeReport())")
    print("BATTERY-ENV readiness=candidate home=\(home) fixed_home=\(fixed) filters=\(filters) \(SnapshotEnv.localeReport())")
    return out
}

private struct BatteryLanguageInputs: Equatable {
    let language: AppLanguage
    let choice: LanguageChoice
    let rawLanguage: NSObject?
    let rawChoice: NSObject?

    @MainActor init() {
        language = L10nStore.shared.language
        choice = L10nStore.shared.choice
        let defaults = UserDefaults.standard
        rawLanguage = defaults.object(forKey: L10nStore.defaultsKey) as? NSObject
        rawChoice = defaults.object(forKey: L10nStore.choiceKey) as? NSObject
    }

    @MainActor func restore() {
        let store = L10nStore.shared
        store.choice = choice
        store.language = language
        let defaults = UserDefaults.standard
        for (key, value) in [(L10nStore.defaultsKey, rawLanguage), (L10nStore.choiceKey, rawChoice)] {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
    }
}

@MainActor
private final class BatteryRenderProbe: Battery.Observer, SnapshotLifetime.Probe {
    private final class WeakModel {
        weak var model: AppModel?
        init(_ model: AppModel) { self.model = model }
    }

    let expected: [String]
    let reversesOrder: Bool
    private var preparing: [String] = []
    private var seeded: [String] = []
    private var prepared: [String] = []
    private var built: [String] = []
    private var placed: [String] = []
    private var written: [String] = []
    private var cleaned: [String] = []
    private var restored: [String] = []
    private var roles: [Battery.Role] = []
    private var scales: [CGFloat] = []
    private var models: [WeakModel] = []
    private weak var privateSettings: AppSettings?
    private weak var host: NSView?
    private weak var window: NSWindow?
    private var name = ""
    private var callbackHits = 0
    private var sharedRaw: Battery.SharedRaw?
    private var currentRaw: (suite: String, directory: URL)?
    private var suites: Set<String> = []
    private var directories: Set<URL> = []
    private var rawRemovals = 0

    init(expected: [String], reversesOrder: Bool) {
        self.expected = expected
        self.reversesOrder = reversesOrder
    }

    private var appearance: NSAppearance.Name { name.hasSuffix("-dark") ? .darkAqua : .aqua }
    private var released: Bool {
        models.allSatisfy { $0.model == nil } && privateSettings == nil && host == nil && window == nil
    }

    func runContent() throws {
        defer {
            #expect(released)
            checkSharedRaw(at: "return")
        }
        try withBatteryOuterTrial {
            try Battery.$observer.withValue(self) {
                try SnapshotLifetime.$probe.withValue(self) {
                    try SerialTests.SnapshotTests().contentStates()
                }
            }
        }
    }

    func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws {
        #expect(released && restored == preparing && currentRaw == nil)
        verifyTrial(candidate: false)
        try #require(preparing.count < expected.count, "unexpected Battery preparation: \(name)")
        #expect(name == expected[preparing.count])
        self.name = name
        preparing.append(name)
        roles.removeAll()
        callbackHits = 0
        #expect(NSApplication.shared.appearance?.name == appearance)
        #expect(VisualFixture.forced && NSScroller.preferredScrollerStyle == .overlay)
        checkSharedRaw(at: "prepare \(name)")
        print("BATTERY-PREPARE state=\(name) appearance=\(appearance.rawValue)")

        let settings = AppSettings.shared
        let original = BatteryLanguageInputs()
        let originalCallback = settings.onAssessmentSettingsChange
        cleanup.register {
            original.restore()
            settings.onAssessmentSettingsChange = originalCallback
        }
        let counting = !reversesOrder || preparing.count.isMultiple(of: 2)
        let defaults = UserDefaults.standard
        let store = L10nStore.shared
        #expect(store.choice == .en)
        store.language = counting ? .en : .ru
        if counting {
            settings.onAssessmentSettingsChange = { _ in self.callbackHits += 1 }
            defaults.set(AppLanguage.ru.rawValue, forKey: L10nStore.defaultsKey)
            defaults.set(LanguageChoice.system.rawValue, forKey: L10nStore.choiceKey)
        } else {
            settings.onAssessmentSettingsChange = nil
            defaults.removeObject(forKey: L10nStore.defaultsKey)
            defaults.removeObject(forKey: L10nStore.choiceKey)
        }
        let incoming = BatteryLanguageInputs()
        #expect(incoming.language == (counting ? .en : .ru) && incoming.choice == .en)
        #expect(incoming.rawLanguage == (counting ? AppLanguage.ru.rawValue as NSString : nil))
        #expect(incoming.rawChoice == (counting ? LanguageChoice.system.rawValue as NSString : nil))
        cleanup.register {
            let actual = BatteryLanguageInputs()
            #expect(actual == incoming, "Battery inputs differ after cleanup for \(name)")
            let callback = settings.onAssessmentSettingsChange
            #expect((callback != nil) == counting && self.callbackHits == 0)
            callback?(settings.assessmentSettings)
            #expect(self.callbackHits == (counting ? 1 : 0))
            self.verifyRemoval()
            self.checkSharedRaw(at: "cleanup \(name)")
            self.cleaned.append(name)
            print("BATTERY-CLEANUP state=\(name) language=\(actual.language.rawValue) choice=\(actual.choice.rawValue) "
                  + "raw_language=\(String(describing: actual.rawLanguage)) raw_choice=\(String(describing: actual.rawChoice)) "
                  + "callback_hits=\(self.callbackHits)")
        }
    }

    func willMakeBlock() {}

    func willSeed(_ role: Battery.Role) {
        roles.append(role)
        seeded.append(name)
        let store = L10nStore.shared
        #expect(store.language == .en && store.choice == .en && NSApplication.shared.appearance?.name == appearance)
        verifyTrial(candidate: false)
        print("BATTERY-SEED state=\(name) role=\(role.rawValue) language=\(store.language.rawValue) choice=\(store.choice.rawValue)")
    }

    func didPrepare(_ fixture: Battery.Fixture) throws {
        #expect(prepared.count + 1 == preparing.count && released)
        verifyTrial(candidate: false)
        let expected = expectedRoles()
        #expect(roles == expected && fixture.entry.roles == expected)
        #expect(fixture.entry.name(in: name.hasSuffix("-dark") ? "dark" : "light") == name)
        try #require(fixture.models.count == expected.count)
        #expect(Set(fixture.models.map(ObjectIdentifier.init)).count == expected.count)
        for (role, model) in zip(expected, fixture.models) {
            let shared = model.settings === AppSettings.shared
            #expect(model.lastReportRender?.language == .en && shared == (role != .raw))
            print("BATTERY-REPORT state=\(name) role=\(role.rawValue) language=\(model.lastReportRender?.language.rawValue ?? "missing") shared_settings=\(shared)")
            if role == .raw {
                try verifyRaw(try #require(fixture.raw), model: model)
            } else {
                #expect(fixture.raw == nil)
            }
            verifyInputs(role, model: model)
        }
        models = fixture.models.map(WeakModel.init)
        prepared.append(name)
        verifyDisplay(at: "PREPARED")
        if !reversesOrder { throw WindowCaptureError(description: setupCause) }
    }

    func didBuild(_ fixture: Battery.Fixture) {
        #expect(built.count + 1 == prepared.count && written.count == built.count)
        #expect(fixture.entry.roles == roles && fixture.models.count == models.count)
        for (actual, expected) in zip(fixture.models, models) { #expect(actual === expected.model) }
        verifyTrial(candidate: true)
        built.append(name)
        verifyDisplay(at: "BUILD")
    }

    func didPlace(_ host: NSView, _ window: NSWindow) {
        #expect(placed.count + 1 == built.count && models.allSatisfy { $0.model != nil })
        #expect(host.window === window && host.superview === window.contentView && window.backingScaleFactor == 2)
        #expect(NSApplication.shared.appearance?.name == appearance)
        verifyTrial(candidate: true)
        placed.append(name)
        scales.append(window.backingScaleFactor)
        self.host = host
        self.window = window
        print("BATTERY-PLACE state=\(name) attached=\(host.window === window) scale=\(window.backingScaleFactor)")
    }

    func willWrite() {
        #expect(written.count + 1 == placed.count && cleaned.count == written.count)
        #expect(!models.isEmpty && models.allSatisfy { $0.model != nil })
        if let currentRaw {
            #expect(privateSettings?.batteryShowsRawMac == true)
            #expect(FileManager.default.fileExists(atPath: currentRaw.directory.path))
            #expect(UserDefaults.standard.persistentDomain(forName: currentRaw.suite)?[AppSettings.batteryShowsRawMacKey] as? Bool == true)
        }
        verifyTrial(candidate: false)
        written.append(name)
        verifyDisplay(at: "WRITE")
    }

    func willRestore() {
        #expect(released && cleaned == preparing && currentRaw == nil)
        verifyTrial(candidate: false)
        #expect(NSApplication.shared.appearance?.name == appearance)
        restored.append(name)
        print("BATTERY-RESTORE state=\(name) model_survivors=\(models.filter { $0.model != nil }.count) "
              + "settings_released=\(privateSettings == nil) host_released=\(host == nil) window_released=\(window == nil)")
    }

    func verifyTotals(success: Bool) {
        #expect(preparing == expected && prepared == expected && cleaned == expected && restored == expected)
        let rendered = success ? expected : []
        #expect(built == rendered && placed == rendered && written == rendered)
        #expect(scales == Array(repeating: 2, count: rendered.count) && released)
        let darkSeeds = seeded.filter { $0.hasSuffix("-dark") }.count
        let lightSeeds = seeded.filter { $0.hasSuffix("-light") }.count
        let themeSeedCounts = [darkSeeds, lightSeeds]
        #expect(themeSeedCounts == (success ? [13, 12] : [1, 0]))
        let rawCount = success ? 2 : 1
        #expect(suites.count == rawCount && directories.count == rawCount && rawRemovals == rawCount)
        print("BATTERY-TOTAL prepare=\(preparing) complete=\(prepared) build=\(built) place=\(placed) write=\(written) "
              + "cleanup=\(cleaned) restore=\(restored) dark_seeds=\(darkSeeds) light_seeds=\(lightSeeds) scales=\(scales) "
              + "raw_allocations=\(suites.count) raw_removals=\(rawRemovals)")
    }

    private func verifyTrial(candidate: Bool) {
        #expect(SnapshotReadiness.current?.state == (candidate ? name : "battery-prior"))
        #expect(SnapshotReadiness.current?.mode == (candidate ? .candidate : .legacy))
    }

    private func verifyDisplay(at phase: String) {
        let russian = name == "content-battery-ru-844-dark" || name == "content-battery-ru-844-light"
        let store = L10nStore.shared
        #expect(store.language == (russian ? .ru : .en) && store.choice == .en)
        #expect(NSApplication.shared.appearance?.name == appearance)
        checkSharedRaw(at: "\(phase) \(name)")
        print("BATTERY-\(phase) state=\(name) language=\(store.language.rawValue) choice=\(store.choice.rawValue)")
    }

    private func checkSharedRaw(at phase: String) {
        let inputs = Battery.SharedRaw()
        if sharedRaw == nil { sharedRaw = inputs }
        inputs.log(phase)
        #expect(!inputs.effective && inputs == sharedRaw)
    }

    private func verifyRaw(_ raw: Battery.RawOwner<AppSettings>, model: AppModel) throws {
        let directory = raw.directory.standardizedFileURL
        let temporary = FileManager.default.temporaryDirectory.standardizedFileURL
        #expect(directory.deletingLastPathComponent().path == temporary.path)
        let pid = ProcessInfo.processInfo.processIdentifier
        let suitePrefix = "MoonportTests.settings.\(pid)."
        let directoryPrefix = "md-snap-batraw-\(pid)."
        #expect(raw.suite.hasPrefix(suitePrefix) && directory.lastPathComponent.hasPrefix(directoryPrefix))
        let suffix = raw.suite.dropFirst(suitePrefix.count)
        #expect(UUID(uuidString: String(suffix)) != nil && directory.lastPathComponent.dropFirst(directoryPrefix.count) == suffix)
        #expect(suites.insert(raw.suite).inserted && directories.insert(directory).inserted)
        let observed = try Battery.RawOperations<AppSettings>.live.identity(directory)
        let identity = try #require(observed)
        #expect(identity.isDirectory && identity == raw.identity)
        let modelDirectory = model.reportURL.deletingLastPathComponent().standardizedFileURL
        #expect(modelDirectory.path == directory.path)
        #expect(model.settings === raw.settings && model.settings.batteryShowsRawMac && raw.storedRaw as? Bool == true)
        print("BATTERY-RAW-LIVE state=\(name) suite=\(raw.suite) directory=\(directory.path) \(identity) "
              + "model_directory=\(modelDirectory.path) effective=\(model.settings.batteryShowsRawMac) stored=\(String(describing: raw.storedRaw))")
        privateSettings = model.settings
        currentRaw = (raw.suite, directory)
    }

    private func verifyRemoval() {
        guard let currentRaw else { return }
        do {
            let remaining = try Battery.RawOperations<AppSettings>.live.identity(currentRaw.directory)
            let keys = UserDefaults.standard.persistentDomain(forName: currentRaw.suite)?.keys.sorted() ?? []
            #expect(remaining == nil && keys.isEmpty)
            print("BATTERY-RAW-AFTER-CLEANUP state=\(name) suite=\(currentRaw.suite) directory=\(currentRaw.directory.path) "
                  + "identity=\(String(describing: remaining)) keys=\(keys)")
        } catch {
            Issue.record("cannot verify removed Battery raw directory \(currentRaw.directory.path): \(error)")
        }
        rawRemovals += 1
        self.currentRaw = nil
    }

    private func expectedRoles() -> [Battery.Role] {
        switch name {
        case "content-battery-normal-dark": [.normal]
        case "content-battery-raw-dark", "content-battery-raw-light": [.raw]
        case "content-battery-adapter-wide-dark": [.adapterWide]
        case "content-battery-partial-dark": [.partial]
        case "content-battery-failed-empty-dark": [.failedEmpty]
        case "content-battery-serial-dark", "content-battery-contrast-details-dark": [.serial17]
        case "content-battery-bars-dark": [.worn, .service, .partial, .reading, .failedSaved]
        case "content-battery-minimal-light": [.minimal]
        case "content-battery-service-light": [.service]
        case "content-battery-reading-light": [.reading]
        case "content-battery-failed-saved-light": [.failedSaved]
        case "content-battery-contrast-light": [.worn, .service]
        default: [.worn]
        }
    }

    private func verifyInputs(_ role: Battery.Role, model: AppModel) {
        let detail = model.batteryDetail
        let report = model.report.battery
        let reference = VisualFixture.referenceDate
        switch role {
        case .worn:
            #expect(detail?.healthPercent == 76 && report?.maxCapacity == 76)
        case .normal:
            #expect(detail?.healthPercent == 88 && report?.maxCapacity == 88 && report?.condition == "Normal")
        case .raw:
            #expect(detail?.maxCapacityMAh == 4061 && detail?.designCapacityMAh == 5103 && detail?.currentCapacityMAh == 3683)
            #expect(detail?.healthPercent == 76 && detail?.rawHealthOneDecimal == 79.6)
            #expect(report?.maxCapacity == 82 && report?.condition == "Normal")
        case .minimal:
            #expect(detail?.percent == 1 && detail?.externalConnected == false && detail?.currentCapacityMAh == 35)
        case .service:
            #expect(detail?.healthPercent == 71 && report?.maxCapacity == 71 && report?.condition == "Service Recommended")
        case .adapterWide:
            #expect(detail?.adapter?.watts == 140 && detail?.adapter?.selectedProfileIndex == 4)
        case .serial17:
            #expect(detail?.serial == "SYNQ4213A7Q1MXQWM" && detail?.serial?.count == 17)
        case .partial:
            #expect(detail != nil && detail?.maxCapacityMAh == nil && model.battery?.maxCapacity == nil)
            #expect(report?.maxCapacity == nil && model.history.state.mac_history.isEmpty)
        case .reading:
            #expect(detail == nil && model.batteryBlock.phase == .loading(since: reference))
        case .failedSaved:
            #expect(detail == VisualFixture.batteryDetail)
            #expect(model.batteryBlock.phase == .failed(.timedOut, lastGoodAt: reference.addingTimeInterval(-38)))
        case .failedEmpty:
            #expect(detail == nil && model.batteryBlock.phase == .failed(.noReading, lastGoodAt: nil))
        default:
            Issue.record("unexpected Battery role in live probe: \(role.rawValue)")
        }
        print("BATTERY-INPUT state=\(name) role=\(role.rawValue) health=\(String(describing: detail?.healthPercent)) "
              + "report_capacity=\(String(describing: report?.maxCapacity)) condition=\(String(describing: report?.condition)) "
              + "block=\(model.batteryBlock.phase)")
    }
}
