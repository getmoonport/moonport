import AppKit
import Synchronization
import Testing
@testable import Moonport

private typealias Home = SnapshotHome
private let orderFilters = [
    "content-home-snapshots-low-dark", "content-home-attention-dark", "content-legacy-notice-dark",
    "content-legacy-notice-archive-left-dark", "content-legacy-notice-old-app-trashed-dark",
    "content-report-sheet-dark", "content-report-save-choice-dark", "content-report-sheet-ru-dark",
    "content-report-save-choice-ru-dark", "content-home-sections-light", "content-legacy-notice-minimal-light",
    "content-legacy-notice-archive-denied-light", "content-legacy-notice-perms-done-light",
    "content-legacy-notice-all-done-light", "content-report-sheet-ru-light", "content-home-now-light",
]
private let failureFilters = ["content-report-sheet-ru-dark", "content-report-save-choice-ru-dark"]
private let preWorkCause = "injected Home pre-work failure"
private let setupCause = "injected Home setup failure"
private let reversedFilters = Array(orderFilters.prefix(9).reversed()) + Array(orderFilters.suffix(7).reversed())

extension SerialTests {
    @Suite @MainActor
    struct SnapshotHomeTests {
        @Test func inventoryPreservesOrderAndInputs() {
            let welcome = [
                "legacy-notice", "legacy-notice-minimal", "legacy-notice-archive-done", "legacy-notice-archive-left",
                "legacy-notice-archive-denied", "legacy-notice-perms-done", "legacy-notice-old-app-kept",
                "legacy-notice-old-app-trashed", "legacy-notice-all-done",
            ]
            let suffixes = ["home-snapshots-low", "home-attention", "home-sections"] + welcome
                + ["report-sheet", "report-save-choice", "report-sheet-ru", "report-save-choice-ru", "home-now"]
            let bases = suffixes.map { "content-\($0)" }
            let entries = Home.inventory()
            #expect(entries.map(\.base) == bases)
            #expect(Home.inventory(reversed: true).map(\.base) == Array(bases.reversed()))
            let names = ["dark", "light"].flatMap { theme in entries.map { $0.name(in: theme) } }
            #expect(names == bases.map { "\($0)-dark" } + bases.map { "\($0)-light" })
            #expect(names.count == 34 && Set(names).count == 34)
            #expect(names.filter { orderFilters.contains($0) } == orderFilters)
            let reverseNames = ["dark", "light"].flatMap { theme in Home.inventory(reversed: true).map { $0.name(in: theme) } }
            #expect(reverseNames.filter { orderFilters.contains($0) } == reversedFilters)
            #expect(entries.map(\.captureWidth) == [1094, 1094, 1094] + Array(repeating: 600, count: 9)
                    + [740, 600, 740, 600, 1300])
            let welcomeVariants: [Home.WelcomeVariant] = [
                .full, .minimal, .archiveDone, .archiveLeft, .archiveDenied,
                .permissionsDone, .oldAppKept, .oldAppTrashed, .allDone,
            ]
            let kinds: [Home.Kind] = [.low, .attention, .sections([.mid, .narrow, .mid, .mid, .mid])]
                + welcomeVariants.map(Home.Kind.welcome)
                + [.reportSections, .reportChoice, .reportReady, .reportChoice,
                   .now([.mid, .wide, .narrow] + Array(repeating: .mid, count: 9))]
            #expect(entries.map(\.kind) == kinds)
            #expect(entries.map(\.displayLanguage) == Array(repeating: .en, count: 14) + [.ru, .ru, .en])
            #expect(entries.map { $0.roles.count } == [1, 5, 4] + Array(repeating: 0, count: 9) + [1, 0, 1, 0, 10])
            for entry in entries {
                let cards = expectedCards(entry.base)
                #expect(entry.cardRoles == cards)
                #expect(entry.roles == distinctRoles(cards))
                #expect(entry.routerCount == expectedRouters(entry.base))
                #expect(entry.widthCount == expectedWidths(entry.base))
            }
        }

        @Test func valueRecipesPreserveScanWelcomeAndReport() {
            let ref = Date(timeIntervalSince1970: 1_700_000_000)
            checkScans(Home.scanStates(reference: ref), reference: ref)
            let variants: [Home.WelcomeVariant] = [
                .full, .minimal, .archiveDone, .archiveLeft, .archiveDenied,
                .permissionsDone, .oldAppKept, .oldAppTrashed, .allDone,
            ]
            for variant in variants { checkWelcome(Home.welcomeRecipe(variant), variant: variant) }
            let text = "English report sentinel"
            checkReportStates(Home.reportStates(text: text, reference: ref), text: text, reference: ref)
            checkReadyReport(Home.readyReport(text: text, reference: ref), text: text, reference: ref)
        }

        @Test(.enabled(if: homeCandidateFilter("fixture-selected-*")))
        func unmatchedHomeDoesNoFixtureWork() throws {
            let out = try homeTempRoot()
            defer { try? FileManager.default.removeItem(at: out) }
            let run = try SnapshotRun(out: out)
            let probe = HomeDispatchProbe()
            let appearance = NSApplication.shared.appearance
            let inputs = HomeLanguageInputs()
            let outer = SnapshotReadiness.current
            try SnapshotReadiness.withState("home-prior", modeValue: "legacy") {
                try Home.$observer.withValue(probe) {
                    try SnapshotLifetime.$probe.withValue(probe) {
                        let ref = VisualFixture.referenceDate
                        let controls = Home.makeControls(base: probe.makeModel, reference: ref)
                        #expect(controls == nil)
                        for theme in ["dark", "light"] {
                            Home.render(in: run, mode: theme, controls: controls, makeModel: probe.makeModel,
                                        makeRow: probe.makeRow, reference: ref)
                            try run.finishIfCandidateStopped()
                        }
                    }
                }
                expectHomePriorTrial()
                #expect(NSApplication.shared.appearance === appearance && HomeLanguageInputs() == inputs)
            }
            #expect(SnapshotReadiness.current?.state == outer?.state && SnapshotReadiness.current?.mode == outer?.mode)
            #expect(probe.events.isEmpty && NSApplication.shared.appearance === appearance && HomeLanguageInputs() == inputs)
            #expect(try FileManager.default.contentsOfDirectory(atPath: out.path) == ["current"])
            #expect(try FileManager.default.contentsOfDirectory(atPath: out.appendingPathComponent("current").path).isEmpty)
        }
    }

    @Test(.enabled(if: homeCandidateFilter("content-report-*")))
    @MainActor
    func selectedHomePreparationStopsRun() throws {
        let out = try homeTempRoot()
        defer { try? FileManager.default.removeItem(at: out) }
        let run = try SnapshotRun(out: out)
        let state = failureFilters[0]
        let probe = HomeDispatchProbe()
        let entries = try failureFilters.map { name in
            try #require(Home.inventory().first { $0.name(in: "dark") == name })
        }
        let appearance = NSApplication.shared.appearance
        let inputs = HomeLanguageInputs()
        let outer = SnapshotReadiness.current
        try SnapshotReadiness.withState("home-prior", modeValue: "legacy") {
            expectHomeSetupIssue(state: state, cause: preWorkCause) {
                Home.$observer.withValue(probe) {
                    SnapshotLifetime.$probe.withValue(probe) {
                        for entry in entries {
                            Home.dispatch(entry, in: run, mode: "dark", controls: nil, makeModel: probe.makeModel,
                                          makeRow: probe.makeRow, reference: VisualFixture.referenceDate)
                        }
                    }
                }
            }
            #expect(probe.events == ["prepare \(state)", "cleanup", "restore"])
            expectHomePriorTrial()
            #expect(NSApplication.shared.appearance === appearance && HomeLanguageInputs() == inputs)
            let error = #expect(throws: WindowCaptureError.self) { try run.finishIfCandidateStopped() }
            #expect(error?.description == homeStopDiagnostic(state: state, cause: preWorkCause))
            print("HOME-PRE-WORK events=\(probe.events) diagnostic=\(error?.description ?? "missing")")
        }
        #expect(SnapshotReadiness.current?.state == outer?.state && SnapshotReadiness.current?.mode == outer?.mode)
        #expect(NSApplication.shared.appearance === appearance && HomeLanguageInputs() == inputs)
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
    }

    @Test(.enabled(if: HomeLive.enabled(filters: failureFilters)))
    @MainActor
    func liveCanarySnapshotHomeFailure() throws {
        let out = try HomeLive.output(filters: failureFilters)
        let state = failureFilters[0]
        let probe = HomeRenderProbe(expected: [state], reversesOrder: false)
        var diagnostic: String?
        expectHomeSetupIssue(state: state, cause: setupCause) {
            do {
                try probe.runContent()
            } catch let error as WindowCaptureError {
                diagnostic = error.description
            } catch {
                Issue.record("unexpected Home failure: \(error)")
            }
        }
        #expect(diagnostic == homeStopDiagnostic(state: state, cause: setupCause))
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
        probe.verifyTotals()
        print("HOME-FAILURE state=\(state) diagnostic=\(diagnostic ?? "missing")")
    }

    @Test(.enabled(if: HomeLive.enabled(filters: orderFilters)))
    @MainActor
    func liveCanarySnapshotHomeOrder() throws {
        let out = try HomeLive.output(filters: orderFilters)
        let probe = HomeRenderProbe(expected: reversedFilters, reversesOrder: true)
        try probe.runContent()
        probe.verifyTotals()
        let rows = reversedFilters.map { "\($0)\tok" } + orderFilters.map { "# only: \($0)" }
            + ["# complete 16 states (filtered)"]
        #expect(try String(contentsOf: out.appendingPathComponent("rendered.tsv"), encoding: .utf8)
                == rows.joined(separator: "\n") + "\n")
        let current = out.appendingPathComponent("current")
        #expect(try FileManager.default.contentsOfDirectory(atPath: current.path).sorted()
                == reversedFilters.map { "\($0).png" }.sorted())
        for name in reversedFilters {
            let file = current.appendingPathComponent("\(name).png")
            let bytes = try Data(contentsOf: file).count
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            let length = try #require(attributes[.size] as? NSNumber)
            #expect(attributes[.type] as? FileAttributeType == .typeRegular && bytes > 0 && length.intValue == bytes)
            print("HOME-FILE state=\(name) bytes=\(bytes) file_bytes=\(length)")
        }
    }
}

private func homeCandidateFilter(_ filter: String) -> Bool {
    let env = ProcessInfo.processInfo.environment
    return env[SnapshotReadiness.environmentKey] == "candidate" && env["MACDASH_SNAPSHOTS_ONLY"] == filter
}

private func homeTempRoot() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("moonport-home-\(UUID().uuidString)")
    guard mkdir(url.path, 0o700) == 0 else {
        throw WindowCaptureError(description: "could not create Home test root: \(errno)")
    }
    return url
}

private func homeStopDiagnostic(state: String, cause: String) -> String {
    "snapshot run stopped at \(state): \(cause); rendered.tsv not written"
}

@MainActor
private func expectHomeSetupIssue(state: String, cause: String, _ operation: () -> Void) {
    let consumed = Mutex(false)
    withKnownIssue("The selected Home fixture records its deliberate setup failure") {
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
private func expectHomePriorTrial() {
    #expect(SnapshotReadiness.current?.state == "home-prior" && SnapshotReadiness.current?.mode == .legacy)
}

private enum HomeLive {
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
        try #require(enabled(filters: filters))
        let out = try #require(SnapshotEnv.outDir)
        let fixed = try #require(ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"])
        let home = NSHomeDirectory()
        let account = try #require(getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) })
        try #require(fixed.hasPrefix("/") && canonical(fixed) == canonical(home)
                     && canonical(home) == canonical(FileManager.default.homeDirectoryForCurrentUser.path), "fixed home is ineffective")
        try #require(!account.isEmpty && canonical(home) != canonical(account) && canonical(home) != canonical(out.path),
                     "isolated home must differ from the account home and snapshot output")
        try #require(SnapshotEnv.formattingLocaleIsPinned(), "missing effective pins: \(SnapshotEnv.localeReport())")
        print("HOME-ENV readiness=candidate home=\(home) fixed_home=\(fixed) account=\(account) output=\(out.path) filters=\(filters) \(SnapshotEnv.localeReport())")
        return out
    }
}

private struct HomeLanguageInputs: Equatable {
    let language: AppLanguage
    let choice: LanguageChoice
    let rawLanguage: NSObject?
    let rawChoice: NSObject?

    @MainActor
    init() {
        language = L10nStore.shared.language
        choice = L10nStore.shared.choice
        let defaults = UserDefaults.standard
        rawLanguage = defaults.object(forKey: L10nStore.defaultsKey) as? NSObject
        rawChoice = defaults.object(forKey: L10nStore.choiceKey) as? NSObject
    }

    @MainActor
    func restore() {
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
private final class HomeDispatchProbe: Home.Observer, SnapshotLifetime.Probe {
    let reversesOrder = false
    private(set) var events: [String] = []

    func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws {
        events.append("prepare \(name)")
        cleanup.register { self.events.append("cleanup") }
        throw WindowCaptureError(description: preWorkCause)
    }
    func willMakeScan(_ role: Home.Role) { events.append("scan \(role)") }
    func willMakeWelcome(_ variant: Home.WelcomeVariant) { events.append("welcome \(variant)") }
    func willSeed(_ role: Home.Role) { events.append("seed \(role)") }
    func willMakeRouter() { events.append("router") }
    func willMakeWidth() { events.append("width") }
    func willProjectReport() { events.append("projection") }
    func didPrepare(_ fixture: Home.Fixture) throws { events.append("complete") }
    func didBuild(_ fixture: Home.Fixture) { events.append("build") }
    func didPlace(_ host: NSView, _ window: NSWindow) { events.append("place") }
    func willWrite() { events.append("write") }
    func willRestore() { events.append("restore") }

    func makeModel() -> AppModel { preconditionFailure("unexpected Home model or control base construction") }
    func makeRow(_ temperature: Int?, _ thermal: ThermalLevel?, _ high: Bool) -> AppModel {
        preconditionFailure("unexpected Home SoC row construction")
    }
}

private func expectedCards(_ base: String) -> [Home.Role] {
    switch base {
    case "content-home-snapshots-low": [.low]
    case "content-home-attention": [.base, .base, .overdue, .allGood, .firstScan, .failedScan, .failedScan]
    case "content-home-sections": [.base, .base, .base, .firstScan, .failedScan, .noBattery, .noBattery]
    case "content-report-sheet": [.report, .report, .report, .report]
    case "content-report-sheet-ru": [.report]
    case "content-home-now":
        [.base, .base, .base, .noBattery, .collecting, .noGPU,
         .soc(temperature: 103, thermal: .nominal, high: false), .soc(temperature: 104, thermal: .serious, high: false),
         .soc(temperature: 58, thermal: .fair, high: false), .soc(temperature: nil, thermal: .nominal, high: false),
         .soc(temperature: 58, thermal: .nominal, high: true), .critical]
    default: []
    }
}

private func distinctRoles(_ cards: [Home.Role]) -> [Home.Role] {
    cards.enumerated().compactMap { index, role in cards.prefix(index).contains(role) ? nil : role }
}

private func expectedRouters(_ base: String) -> Int {
    switch base {
    case "content-home-snapshots-low": 1
    case "content-home-attention": 6
    case "content-home-sections": 5
    case "content-home-now": 12
    default: 0
    }
}

private func expectedWidths(_ base: String) -> Int {
    switch base {
    case "content-home-snapshots-low": 1
    case "content-home-attention": 6
    default: 0
    }
}

private func checkScans(_ scans: Home.Scans, reference ref: Date) {
    var expectedFailed = BlockState(.scan, createdAt: ref - 7200)
    expectedFailed.begin(at: ref - 4800, showsLoading: false)
    expectedFailed.succeed(at: ref - 4680)
    expectedFailed.begin(at: ref - 31, showsLoading: true)
    expectedFailed.fail(.timedOut)
    #expect(scans.first == BlockState(.scan, createdAt: ref))
    #expect(scans.first.phase == .loading(since: ref) && scans.first.lastGoodAt == nil && scans.first.attemptStartedAt == nil)
    #expect(scans.failed == expectedFailed && scans.failed.phase == .failed(.timedOut, lastGoodAt: ref - 4680))
    #expect(scans.failed.lastGoodAt == ref - 4680 && scans.failed.attemptStartedAt == nil)
    #expect(scans.first.timeout == 30 && scans.failed.timeout == 30)
}

private func checkWelcome(_ recipe: Home.WelcomeRecipe, variant: Home.WelcomeVariant) {
    let complete = LegacyArchiveMove.Outcome.moved(files: 41, kept: 0, failed: 0)
    let expected: WelcomeStart
    switch variant {
    case .full: expected = WelcomeStart()
    case .minimal, .archiveDone: expected = WelcomeStart(archive: complete)
    case .archiveLeft: expected = WelcomeStart(archive: .moved(files: 38, kept: 1, failed: 2))
    case .archiveDenied: expected = WelcomeStart(archive: .denied)
    case .permissionsDone: expected = WelcomeStart(fullDiskAccess: true)
    case .oldAppKept: expected = WelcomeStart(oldApp: .kept)
    case .oldAppTrashed:
        expected = WelcomeStart(fullDiskAccess: true, oldApp: .trashed(URL(fileURLWithPath: "/fixture/.Trash/MacDashboard.app")))
    case .allDone: expected = WelcomeStart(archive: complete, fullDiskAccess: true)
    }
    let minimal = variant == .minimal || variant == .allDone
    #expect(recipe.notice == (minimal ? VisualFixture.legacyNoticeMinimal : VisualFixture.legacyNotice))
    #expect(recipe.start == expected)
}

private func checkReadyReport(_ state: ReportSheetState, text: String, reference ref: Date) {
    #expect(state == ReportSheetState(phase: .ready, text: text, updatedAt: ref, now: ref, canSave: true))
}

private func checkReportStates(_ states: Home.ReportStates, text: String, reference ref: Date) {
    checkReadyReport(states.ready, text: text, reference: ref)
    #expect(states.generating == ReportSheetState(phase: .generating, text: text, updatedAt: ref, now: ref, canSave: true))
    #expect(states.previous == ReportSheetState(phase: .failed(.timedOut), text: text, updatedAt: ref - 4680, now: ref, canSave: false))
    #expect(states.noReading == ReportSheetState(phase: .failed(.noReading), text: nil, updatedAt: nil, now: ref, canSave: true))
}

@MainActor
private final class HomeRenderProbe: Home.Observer, SnapshotLifetime.Probe {
    private final class Weak<T: AnyObject> {
        weak var value: T?
        init(_ value: T) { self.value = value }
    }

    let expected: [String]
    let reversesOrder: Bool
    private var name = ""
    private var events: [String] = []
    private var stages: [String: [String]] = [:]
    private var seedNames: [String] = []
    private var seededRoles: [Home.Role] = []
    private var scanNames: [String] = []
    private var welcomeNames: [String] = []
    private var projectionNames: [String] = []
    private var routerCount = 0
    private var widthCount = 0
    private var callbackHits = 0
    private var scales: [CGFloat] = []
    private var models: [Home.Role: Weak<AppModel>] = [:]
    private var routers: [Weak<NavigationRouter>] = []
    private var widths: [Weak<LiveWindowWidth>] = []
    private var scans: Home.Scans?
    private var welcome: Home.WelcomeRecipe?
    private var report: Home.ReportInput?
    private var englishReport: String?
    private weak var host: NSView?
    private weak var window: NSWindow?

    init(expected: [String], reversesOrder: Bool) {
        self.expected = expected
        self.reversesOrder = reversesOrder
    }

    private var dark: Bool { name.hasSuffix("-dark") }
    private var base: String { String(name.dropLast(dark ? 5 : 6)) }
    private var appearance: NSAppearance.Name { dark ? .darkAqua : .aqua }
    private var display: AppLanguage { base.hasSuffix("-ru") ? .ru : .en }
    private var released: Bool {
        models.values.allSatisfy { $0.value == nil } && routers.allSatisfy { $0.value == nil }
            && widths.allSatisfy { $0.value == nil } && host == nil && window == nil
    }

    private func record(_ stage: String) {
        events.append(stage)
        stages[stage, default: []].append(name)
        let trial = SnapshotReadiness.current
        print("HOME-\(stage.uppercased()) state=\(name) trial=\(trial?.state ?? "unset") mode=\(String(describing: trial?.mode))")
    }

    func runContent() throws {
        let appearance = NSApplication.shared.appearance
        let outer = SnapshotReadiness.current
        let original = HomeLanguageInputs()
        let settings = AppSettings.shared
        let callback = settings.onAssessmentSettingsChange
        defer {
            original.restore()
            settings.onAssessmentSettingsChange = callback
            #expect(HomeLanguageInputs() == original && NSApplication.shared.appearance === appearance && released)
            #expect(SnapshotReadiness.current?.state == outer?.state && SnapshotReadiness.current?.mode == outer?.mode)
        }
        try SnapshotReadiness.withState("home-prior", modeValue: "legacy") {
            defer { expectHomePriorTrial() }
            try Home.$observer.withValue(self) {
                try SnapshotLifetime.$probe.withValue(self) {
                    try SerialTests.SnapshotTests().contentStates()
                }
            }
        }
    }

    func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws {
        expectHomePriorTrial()
        #expect(released && events.isEmpty && stages["restore", default: []] == stages["prepare", default: []])
        let index = stages["prepare", default: []].count
        try #require(index < expected.count, "unexpected Home preparation: \(name)")
        #expect(name == expected[index])
        self.name = name
        seededRoles.removeAll()
        callbackHits = 0
        record("prepare")
        #expect(NSApplication.shared.appearance?.name == appearance && VisualFixture.forced && NSScroller.preferredScrollerStyle == .overlay)

        let original = HomeLanguageInputs()
        let settings = AppSettings.shared
        let originalCallback = settings.onAssessmentSettingsChange
        cleanup.register {
            original.restore()
            settings.onAssessmentSettingsChange = originalCallback
            #expect(HomeLanguageInputs() == original)
        }
        let counting = !reversesOrder || index.isMultiple(of: 2)
        let store = L10nStore.shared
        let defaults = UserDefaults.standard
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
        let incoming = HomeLanguageInputs()
        #expect(incoming.language == (counting ? .en : .ru) && incoming.choice == .en)
        #expect(incoming.rawLanguage == (counting ? AppLanguage.ru.rawValue as NSString : nil))
        #expect(incoming.rawChoice == (counting ? LanguageChoice.system.rawValue as NSString : nil))
        cleanup.register {
            let actual = HomeLanguageInputs()
            #expect(actual == incoming, "Home inputs differ after cleanup for \(name)")
            let callback = settings.onAssessmentSettingsChange
            #expect((callback != nil) == counting && self.callbackHits == 0)
            callback?(settings.assessmentSettings)
            #expect(self.callbackHits == (counting ? 1 : 0))
            self.record("cleanup")
            print("HOME-INPUT-RESTORE state=\(name) language=\(actual.language.rawValue) choice=\(actual.choice.rawValue) "
                  + "raw_language=\(String(describing: actual.rawLanguage)) raw_choice=\(String(describing: actual.rawChoice)) hits=\(self.callbackHits)")
        }
    }

    func willMakeScan(_ role: Home.Role) {
        events.append("scan \(role)")
        scanNames.append(name)
    }

    func willMakeWelcome(_ variant: Home.WelcomeVariant) {
        events.append("welcome \(variant.rawValue)")
        welcomeNames.append(name)
    }

    func willSeed(_ role: Home.Role) {
        events.append("seed \(role)")
        seedNames.append(name)
        seededRoles.append(role)
        expectHomePriorTrial()
        let store = L10nStore.shared
        #expect(store.language == .en && store.choice == .en && NSApplication.shared.appearance?.name == appearance)
        print("HOME-SEED state=\(name) role=\(role) language=\(store.language.rawValue) choice=\(store.choice.rawValue)")
    }

    func willMakeRouter() {
        events.append("router")
        routerCount += 1
    }

    func willMakeWidth() {
        events.append("width")
        widthCount += 1
    }

    func willProjectReport() {
        events.append("project")
        projectionNames.append(name)
        #expect(L10nStore.shared.language == .en && L10nStore.shared.choice == .en)
    }

    func didPrepare(_ fixture: Home.Fixture) throws {
        expectHomePriorTrial()
        #expect(released && fixture.entry.name(in: dark ? "dark" : "light") == name)
        let cards = expectedCards(base)
        let roles = distinctRoles(cards)
        let needsScans = base == "content-home-attention" || base == "content-home-sections"
        let variant = Home.WelcomeVariant(rawValue: String(base.dropFirst("content-".count)))
        let projectsReport = base == "content-report-sheet" || base == "content-report-sheet-ru"
        var steps = ["prepare"]
        if needsScans { steps += ["scan firstScan", "scan failedScan"] }
        steps += roles.map { "seed \($0)" }
        steps += Array(repeating: "router", count: expectedRouters(base))
        steps += Array(repeating: "width", count: expectedWidths(base))
        if let variant { steps.append("welcome \(variant.rawValue)") }
        if projectsReport { steps.append("project") }
        #expect(events == steps)
        #expect(fixture.entry.cardRoles == cards && fixture.entry.roles == roles && seededRoles == roles)
        #expect(fixture.entry.displayLanguage == display)
        try #require(Set(fixture.models.keys) == Set(roles))
        try #require(fixture.routers.count == expectedRouters(base) && fixture.widths.count == expectedWidths(base))
        #expect(Set(fixture.models.values.map(ObjectIdentifier.init)).count == roles.count)
        #expect(Set(fixture.routers.map(ObjectIdentifier.init)).count == expectedRouters(base))
        #expect(Set(fixture.widths.map(ObjectIdentifier.init)).count == expectedWidths(base))
        #expect(fixture.widths.allSatisfy { $0.value == 1150 })
        models = fixture.models.mapValues(Weak.init)
        routers = fixture.routers.map(Weak.init)
        widths = fixture.widths.map(Weak.init)
        scans = fixture.scans
        welcome = fixture.welcome?.recipe
        report = fixture.report
        let ref = VisualFixture.referenceDate
        if needsScans {
            let scans = try #require(fixture.scans)
            checkScans(scans, reference: ref)
        } else {
            #expect(fixture.scans == nil)
        }
        if let variant {
            let welcome = try #require(fixture.welcome)
            #expect(welcome.settings === AppSettings.shared)
            checkWelcome(welcome.recipe, variant: variant)
            print("HOME-WELCOME state=\(name) recipe=\(welcome.recipe)")
        } else {
            #expect(fixture.welcome == nil)
        }
        if projectsReport {
            try checkReport(fixture, reference: ref)
        } else {
            #expect(fixture.report == nil)
        }
        try checkHomeModels(fixture, reference: ref)
        record("complete")
        verifyDisplay(at: "COMPLETE")
        if !reversesOrder { throw WindowCaptureError(description: setupCause) }
    }

    func didBuild(_ fixture: Home.Fixture) {
        verifyCandidateTrial()
        let cards = expectedCards(base)
        #expect(fixture.entry.cardRoles == cards && fixture.models.count == models.count)
        for role in cards {
            #expect(fixture.models[role] === models[role]?.value && models[role]?.value != nil)
        }
        #expect(fixture.routers.count == routers.count && fixture.widths.count == widths.count)
        for (actual, expected) in zip(fixture.routers, routers) { #expect(actual === expected.value) }
        for (actual, expected) in zip(fixture.widths, widths) { #expect(actual === expected.value) }
        #expect(fixture.welcome?.recipe == welcome && fixture.report == report && fixture.scans == scans)
        if let welcome = fixture.welcome { #expect(welcome.settings === AppSettings.shared) }
        record("build")
        verifyDisplay(at: "BUILD")
    }

    func didPlace(_ host: NSView, _ window: NSWindow) {
        verifyCandidateTrial()
        #expect(host.window === window && host.superview === window.contentView && window.backingScaleFactor == 2)
        self.host = host
        self.window = window
        scales.append(window.backingScaleFactor)
        record("place")
        verifyDisplay(at: "PLACE")
        print("HOME-HOST state=\(name) attached=\(host.window === window) scale=\(window.backingScaleFactor)")
    }

    func willWrite() {
        expectHomePriorTrial()
        record("write")
        verifyDisplay(at: "WRITE")
    }

    func willRestore() {
        expectHomePriorTrial()
        #expect(released && NSApplication.shared.appearance?.name == appearance)
        record("restore")
        let tail = reversesOrder ? ["complete", "build", "place", "write", "cleanup", "restore"] : ["complete", "cleanup", "restore"]
        #expect(Array(events.suffix(tail.count)) == tail)
        print("HOME-EVENTS state=\(name) order=\(events) model_survivors=\(models.values.filter { $0.value != nil }.count) "
              + "router_survivors=\(routers.filter { $0.value != nil }.count) width_survivors=\(widths.filter { $0.value != nil }.count) "
              + "host_released=\(host == nil) window_released=\(window == nil)")
        events.removeAll()
    }

    func verifyTotals() {
        for stage in ["prepare", "complete", "cleanup", "restore"] { #expect(stages[stage] == expected) }
        let rendered = reversesOrder ? expected : []
        for stage in ["build", "place", "write"] { #expect(stages[stage, default: []] == rendered) }
        #expect(scales == Array(repeating: 2, count: rendered.count) && events.isEmpty && released)
        let darkSeeds = seedNames.filter { $0.hasSuffix("-dark") }.count
        let lightSeeds = seedNames.filter { $0.hasSuffix("-light") }.count
        let themeSeedCounts = [darkSeeds, lightSeeds]
        #expect(themeSeedCounts == (reversesOrder ? [8, 15] : [1, 0]))
        #expect(routerCount == (reversesOrder ? 24 : 0) && widthCount == (reversesOrder ? 7 : 0))
        #expect(scanNames == (reversesOrder ? [orderFilters[1], orderFilters[1], orderFilters[9], orderFilters[9]] : []))
        #expect(welcomeNames == (reversesOrder ? [4, 3, 2, 13, 12, 11, 10].map { orderFilters[$0] } : []))
        #expect(projectionNames == (reversesOrder ? [orderFilters[7], orderFilters[5], orderFilters[14]] : [failureFilters[0]]))
        print("HOME-TOTAL stages=\(stages) dark_seeds=\(darkSeeds) light_seeds=\(lightSeeds) routers=\(routerCount) widths=\(widthCount) "
              + "scans=\(scanNames) welcome=\(welcomeNames) projections=\(projectionNames) scales=\(scales)")
    }

    private func verifyCandidateTrial() {
        #expect(SnapshotReadiness.current?.state == name && SnapshotReadiness.current?.mode == .candidate)
    }

    private func verifyDisplay(at phase: String) {
        let store = L10nStore.shared
        #expect(store.language == display && store.choice == .en && NSApplication.shared.appearance?.name == appearance)
        #expect(routers.allSatisfy { $0.value != nil } && widths.allSatisfy { $0.value != nil })
        for role in seededRoles {
            let model = models[role]?.value
            #expect(model?.lastReportRender?.language == .en && model?.settings === AppSettings.shared)
        }
        print("HOME-DISPLAY phase=\(phase) state=\(name) display=\(store.language.rawValue) choice=\(store.choice.rawValue) "
              + "appearance=\(appearance.rawValue) roles=\(seededRoles) reports=\(seededRoles.map { models[$0]?.value?.lastReportRender?.language.rawValue })")
    }

    private func checkReport(_ fixture: Home.Fixture, reference: Date) throws {
        let model = fixture.model(.report)
        let text = try #require(model.reportText)
        try #require(!text.isEmpty)
        if let englishReport { #expect(text == englishReport) } else { englishReport = text }
        let url: URL
        switch try #require(fixture.report) {
        case .sections(let states, let reportURL):
            #expect(base == "content-report-sheet")
            checkReportStates(states, text: text, reference: reference)
            url = reportURL
        case .ready(let state, let reportURL):
            #expect(base == "content-report-sheet-ru")
            checkReadyReport(state, text: text, reference: reference)
            url = reportURL
        }
        let fixed = try #require(ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"])
        let expected = HomeLive.canonical(fixed + "/Library/Application Support/\(AppInfo.supportFolderName)/mac_report.txt")
        #expect(HomeLive.canonical(url.path) == expected && url == model.reportURL)
        print("HOME-REPORT state=\(name) url=\(HomeLive.canonical(url.path).path) expected=\(expected.path) english_bytes=\(text.utf8.count)")
    }

    private func checkHomeModels(_ fixture: Home.Fixture, reference ref: Date) throws {
        for role in seededRoles {
            let model = fixture.model(role)
            switch role {
            case .low:
                #expect(model.disk == DiskInfo(size: 256 * GIB, avail: 35 * GIB, dataUsed: nil, sysUsed: nil))
                print("HOME-LOW state=\(name) disk=\(String(describing: model.disk))")
            case .overdue:
                guard case .some(.some(let dest)) = model.report.tmDest else {
                    Issue.record("missing nested overdue destination")
                    continue
                }
                #expect(dest.name == "Backup" && dest.kind == "Local" && dest.mountPoint == "/Volumes/Backup")
                #expect(dest.quotaBytes == nil && dest.lastBackup == nil && dest.lastBackupDate == ref - 12 * 86_400)
                #expect(model.assessment == assessment(model, reference: ref, pressure: .normal))
                print("HOME-OVERDUE state=\(name) destination=\(dest)")
            case .allGood:
                #expect(model.assessment == Assessment())
            case .firstScan, .failedScan:
                let scans = try #require(fixture.scans)
                let actual = model.blockState(.scan)
                #expect(actual == (role == .firstScan ? scans.first : scans.failed))
                print("HOME-SCAN state=\(name) role=\(role) scan=\(actual)")
            case .noBattery:
                #expect(model.battery == nil && model.report.battery == nil)
                print("HOME-BATTERY state=\(name) live=\(String(describing: model.battery)) report=\(String(describing: model.report.battery))")
            case .collecting:
                #expect(model.cpu == nil && model.mem == nil && model.disk == nil)
                #expect(model.battery != nil && model.battery?.maxCapacity == nil)
                #expect(model.report.battery != nil && model.report.battery?.maxCapacity == nil)
                print("HOME-COLLECTING state=\(name) cpu=\(String(describing: model.cpu)) memory=\(String(describing: model.mem)) "
                      + "disk=\(String(describing: model.disk)) live_max=\(String(describing: model.battery?.maxCapacity)) "
                      + "report_max=\(String(describing: model.report.battery?.maxCapacity))")
            case .noGPU:
                #expect(model.gpuUtil == nil)
                print("HOME-GPU state=\(name) gpu=\(String(describing: model.gpuUtil))")
            case .soc(let temperature, let thermal, let high):
                #expect(model.socTempC == temperature && model.thermal == thermal)
                #expect(model.cpuHighSince == (high ? ref - 190 : nil))
                if high {
                    #expect(model.cpu?.user == 78.6 && model.cpu?.sys == 12.6 && model.cpu?.idle == 8.8)
                    #expect(model.load == [3.13, 2.50, 2.04])
                } else {
                    let base = fixture.model(.base)
                    #expect(model.cpu == base.cpu && model.load == base.load)
                }
                print("HOME-SOC state=\(name) role=\(role) temperature=\(String(describing: model.socTempC)) "
                      + "thermal=\(String(describing: model.thermal)) cpu=\(String(describing: model.cpu)) "
                      + "load=\(String(describing: model.load)) high_since=\(String(describing: model.cpuHighSince))")
            case .critical:
                let smart = SmartDisk(device: "internal", title: "APPLE SSD AP0512Z", status: .mediaErrors,
                                      attrs: [("Media and Data Integrity Errors", "3")], severity: .crit)
                #expect(model.report.smart == [smart] && model.report.battery?.condition == "Service Recommended")
                #expect(model.memPressure == .critical && model.assessment == assessment(model, reference: ref, pressure: .critical))
                print("HOME-CRITICAL state=\(name) smart=\(String(describing: model.report.smart)) condition=\(String(describing: model.report.battery?.condition)) "
                      + "pressure=\(String(describing: model.memPressure))")
            case .base, .report:
                break
            }
        }
    }

    private func assessment(_ model: AppModel, reference: Date, pressure: MemoryPressureLevel) -> Assessment {
        Assess.assess(report: model.report,
                      live: LiveSnapshot(t: reference, load: model.load, cpu: model.cpu, mem: model.mem,
                                         swap: model.swap, disk: model.disk, battery: model.battery),
                      language: .en, memPressure: pressure, now: reference)
    }
}
