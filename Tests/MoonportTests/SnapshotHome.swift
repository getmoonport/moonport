import SwiftUI
@testable import Moonport

@MainActor
enum SnapshotHome {
    enum Role: Hashable {
        case base, low, overdue, allGood, firstScan, failedScan, noBattery, collecting, noGPU, critical, report
        case soc(temperature: Int?, thermal: ThermalLevel?, high: Bool = false)
    }

    enum WelcomeVariant: String, CaseIterable {
        case full = "legacy-notice"
        case minimal = "legacy-notice-minimal"
        case archiveDone = "legacy-notice-archive-done"
        case archiveLeft = "legacy-notice-archive-left"
        case archiveDenied = "legacy-notice-archive-denied"
        case permissionsDone = "legacy-notice-perms-done"
        case oldAppKept = "legacy-notice-old-app-kept"
        case oldAppTrashed = "legacy-notice-old-app-trashed"
        case allDone = "legacy-notice-all-done"
    }

    enum Kind: Equatable {
        case low, attention, sections([WidthTier]), welcome(WelcomeVariant)
        case reportSections, reportReady, reportChoice, now([WidthTier])
    }

    struct Entry {
        let base: String
        let captureWidth: CGFloat
        let kind: Kind
        let displayLanguage: AppLanguage
        let cardRoles: [Role]
        let roles: [Role]
        let routerCount: Int
        let widthCount: Int

        init(_ suffix: String, _ width: CGFloat, _ kind: Kind, _ cardRoles: [Role] = [],
             routers: Int = 0, widths: Int = 0, display: AppLanguage = .en) {
            base = "content-\(suffix)"
            captureWidth = width
            self.kind = kind
            displayLanguage = display
            self.cardRoles = cardRoles
            var seen: Set<Role> = []
            roles = cardRoles.filter { seen.insert($0).inserted }
            routerCount = routers
            widthCount = widths
        }

        func name(in mode: String) -> String { "\(base)-\(mode)" }
    }

    private static let entries: [Entry] = [
        Entry("home-snapshots-low", 1094, .low, [.low], routers: 1, widths: 1),
        Entry("home-attention", 1094, .attention, [.base, .base, .overdue, .allGood, .firstScan, .failedScan, .failedScan],
              routers: 6, widths: 6),
        Entry("home-sections", 1094, .sections([.mid, .narrow, .mid, .mid, .mid]),
              [.base, .base, .base, .firstScan, .failedScan, .noBattery, .noBattery], routers: 5),
    ] + WelcomeVariant.allCases.map { Entry($0.rawValue, 600, .welcome($0)) } + [
        Entry("report-sheet", 740, .reportSections, [.report, .report, .report, .report]),
        Entry("report-save-choice", 600, .reportChoice),
        Entry("report-sheet-ru", 740, .reportReady, [.report], display: .ru),
        Entry("report-save-choice-ru", 600, .reportChoice, display: .ru),
        Entry("home-now", 1300, .now([.mid, .wide, .narrow, .mid, .mid, .mid, .mid, .mid, .mid, .mid, .mid, .mid]),
              [.base, .base, .base, .noBattery, .collecting, .noGPU,
               .soc(temperature: 103, thermal: .nominal), .soc(temperature: 104, thermal: .serious),
               .soc(temperature: 58, thermal: .fair), .soc(temperature: nil, thermal: .nominal),
               .soc(temperature: 58, thermal: .nominal, high: true), .critical], routers: 12),
    ]

    struct Scans: Equatable {
        let first: BlockState
        let failed: BlockState
    }

    struct WelcomeRecipe: Equatable {
        let notice: LegacyNotice
        let start: WelcomeStart
    }

    struct WelcomeInput {
        let recipe: WelcomeRecipe
        let settings: AppSettings
    }

    struct ReportStates: Equatable {
        let ready: ReportSheetState
        let generating: ReportSheetState
        let previous: ReportSheetState
        let noReading: ReportSheetState
    }

    enum ReportInput: Equatable {
        case sections(ReportStates, URL)
        case ready(ReportSheetState, URL)
    }

    struct Fixture {
        let entry: Entry
        let models: [Role: AppModel]
        let routers: [NavigationRouter]
        let widths: [LiveWindowWidth]
        let scans: Scans?
        let welcome: WelcomeInput?
        let report: ReportInput?

        func model(_ role: Role) -> AppModel { models[role]! }
    }

    struct Controls {
        let base: AppModel
        let scans: Scans
    }

    private struct Cards {
        let model: (Role) -> AppModel
        let router: (Int) -> NavigationRouter
        let width: (Int) -> LiveWindowWidth
    }

    @MainActor
    protocol Observer: AnyObject, Sendable {
        var reversesOrder: Bool { get }
        func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws
        func willMakeScan(_ role: Role)
        func willMakeWelcome(_ variant: WelcomeVariant)
        func willSeed(_ role: Role)
        func willMakeRouter()
        func willMakeWidth()
        func willProjectReport()
        func didPrepare(_ fixture: Fixture) throws
        func didBuild(_ fixture: Fixture)
    }

    @TaskLocal static var observer: (any Observer)?

    private static var readiness: String? { SnapshotFixtureReadiness.current }
    private static var usesControls: Bool { readiness == nil || readiness == "legacy" }

    static func inventory(reversed: Bool = false) -> [Entry] {
        reversed ? Array(entries.reversed()) : entries
    }

    static func scanStates(reference: Date, observer: (any Observer)? = nil) -> Scans {
        observer?.willMakeScan(.firstScan)
        let first = BlockState(.scan, createdAt: reference)
        // Scan that answered at 09:12 (ref − 78 min), then a user-pressed pass that timed out.
        observer?.willMakeScan(.failedScan)
        var failed = BlockState(.scan, createdAt: reference.addingTimeInterval(-3600 * 2))
        failed.begin(at: reference.addingTimeInterval(-80 * 60), showsLoading: false)
        failed.succeed(at: reference.addingTimeInterval(-78 * 60))
        failed.begin(at: reference.addingTimeInterval(-31), showsLoading: true)
        failed.fail(.timedOut)
        return Scans(first: first, failed: failed)
    }

    static func welcomeRecipe(_ variant: WelcomeVariant) -> WelcomeRecipe {
        switch variant {
        case .minimal, .allDone: welcomeRecipe(variant, notice: VisualFixture.legacyNoticeMinimal)
        default: welcomeRecipe(variant, notice: VisualFixture.legacyNotice)
        }
    }

    private static func welcomeRecipe(_ variant: WelcomeVariant, notice: LegacyNotice) -> WelcomeRecipe {
        let moved = LegacyArchiveMove.Outcome.moved(files: 41, kept: 0, failed: 0)
        let start: WelcomeStart
        switch variant {
        case .full: start = WelcomeStart()
        case .minimal, .archiveDone: start = WelcomeStart(archive: moved)
        case .archiveLeft: start = WelcomeStart(archive: .moved(files: 38, kept: 1, failed: 2))
        case .archiveDenied: start = WelcomeStart(archive: .denied)
        case .permissionsDone: start = WelcomeStart(fullDiskAccess: true)
        case .oldAppKept: start = WelcomeStart(oldApp: .kept)
        case .oldAppTrashed: start = WelcomeStart(fullDiskAccess: true, oldApp: .trashed(VisualFixture.legacyTrashedApp))
        case .allDone: start = WelcomeStart(archive: moved, fullDiskAccess: true)
        }
        return WelcomeRecipe(notice: notice, start: start)
    }

    static func readyReport(text: String?, reference: Date) -> ReportSheetState {
        ReportSheetState(phase: .ready, text: text, updatedAt: reference, now: reference)
    }

    static func reportStates(text: String?, reference: Date) -> ReportStates {
        ReportStates(ready: readyReport(text: text, reference: reference),
                     generating: ReportSheetState(phase: .generating, text: text, updatedAt: reference, now: reference),
                     previous: ReportSheetState(phase: .failed(.timedOut), text: text,
                                                updatedAt: reference.addingTimeInterval(-78 * 60), now: reference, canSave: false),
                     noReading: ReportSheetState(phase: .failed(.noReading), text: nil, updatedAt: nil, now: reference))
    }

    static func makeControls(base: () -> AppModel, reference: Date) -> Controls? {
        guard usesControls else { return nil }
        let scans = scanStates(reference: reference)
        return Controls(base: base(), scans: scans)
    }

    static func render(in run: SnapshotRun, mode: String, controls: Controls?,
                       makeModel: @escaping () -> AppModel, makeRow: @escaping (Int?, ThermalLevel?, Bool) -> AppModel,
                       reference: Date) {
        let entries = inventory(reversed: readiness == "candidate" && observer?.reversesOrder == true)
        var welcome: [WelcomeVariant: WelcomeRecipe] = [:]
        for (index, entry) in entries.enumerated() {
            if usesControls, case .welcome = entry.kind, welcome.isEmpty {
                // The control enters Welcome once per theme, even when the filter excludes it.
                let full = VisualFixture.legacyNotice
                let minimal = VisualFixture.legacyNoticeMinimal
                for variant in WelcomeVariant.allCases {
                    let notice = variant == .minimal || variant == .allDone ? minimal : full
                    welcome[variant] = welcomeRecipe(variant, notice: notice)
                }
            }
            let russian = usesControls && entry.displayLanguage == .ru
            if russian && (index == 0 || entries[index - 1].displayLanguage == .en) {
                L10nStore.shared.language = .ru
            }
            let recipe: WelcomeRecipe?
            if case .welcome(let variant) = entry.kind { recipe = welcome[variant] } else { recipe = nil }
            dispatch(entry, in: run, mode: mode, controls: controls, welcome: recipe,
                     makeModel: makeModel, makeRow: makeRow, reference: reference)
            if russian && (index == entries.count - 1 || entries[index + 1].displayLanguage == .en) {
                L10nStore.shared.language = .en
            }
        }
    }

    static func dispatch(_ entry: Entry, in run: SnapshotRun, mode: String, controls: Controls?,
                         welcome: WelcomeRecipe? = nil, makeModel: @escaping () -> AppModel,
                         makeRow: @escaping (Int?, ThermalLevel?, Bool) -> AppModel, reference: Date) {
        let observer = readiness == "candidate" ? Self.observer : nil
        func snap<Body: View>(_ body: (Fixture?) -> Body) {
            run.snap(entry.base, mode, width: entry.captureWidth, control: { nil }, prepare: { cleanup -> Fixture? in
                try prepare(entry, name: entry.name(in: mode), cleanup: cleanup, observer: observer,
                            makeModel: makeModel, makeRow: makeRow, reference: reference)
            }) { fixture in
                let _ = fixture.map { observer?.didBuild($0) }
                body(fixture)
            }
        }

        func cards(_ fixture: Fixture?) -> Cards {
            if let fixture {
                return Cards(model: fixture.model, router: { fixture.routers[$0] }, width: { fixture.widths[$0] })
            }
            let control = controls!
            return Cards(model: { role in
                if role == .base { return control.base }
                return makeRole(role, scans: control.scans, makeModel: makeModel, makeRow: makeRow, reference: reference)
            }, router: { _ in NavigationRouter() }, width: { _ in LiveWindowWidth(1150) })
        }

        switch entry.kind {
        case .low: snap { low(cards($0)) }
        case .attention: snap { attention(cards($0)) }
        case .sections(let tiers): snap { sections(cards($0), tiers: tiers) }
        case .now(let tiers): snap { now(cards($0), roles: entry.cardRoles, tiers: tiers) }
        case .welcome:
            snap { fixture in
                let input = fixture.map { $0.welcome! } ?? WelcomeInput(recipe: welcome!, settings: controls!.base.settings)
                return LegacyNoticeSheet(notice: input.recipe.notice, settings: input.settings, onDone: {},
                                         actions: .inert, start: input.recipe.start)
            }
        case .reportSections:
            snap { fixture in
                if let fixture {
                    guard case .sections(let states, let url) = fixture.report! else {
                        preconditionFailure("Expected the report sections projection")
                    }
                    return reportSections(states, url: { url })
                }
                let ref = VisualFixture.referenceDate
                let model = controls!.base
                let text = model.reportText
                return reportSections(reportStates(text: text, reference: ref), url: { model.reportURL })
            }
        case .reportReady:
            snap { fixture in
                if let fixture {
                    guard case .ready(let state, let url) = fixture.report! else {
                        preconditionFailure("Expected the ready report projection")
                    }
                    return ReportSheetContent(state: state, reportURL: url, onRetry: {}, onDone: {})
                }
                let model = controls!.base
                return ReportSheetContent(state: readyReport(text: model.reportText, reference: VisualFixture.referenceDate),
                                          reportURL: model.reportURL, onRetry: {}, onDone: {})
            }
        case .reportChoice:
            snap { _ in ReportSaveChoiceSheet(onCancel: {}, onFull: {}, onAnonymized: {}).background(DS3.overlay) }
        }
    }

    private static func prepare(_ entry: Entry, name: String, cleanup: SnapshotFixtureCleanup,
                                observer: (any Observer)?, makeModel: () -> AppModel,
                                makeRow: (Int?, ThermalLevel?, Bool) -> AppModel, reference: Date) throws -> Fixture {
        try observer?.willPrepare(name, cleanup: cleanup)
        let store = L10nStore.shared
        let defaults = UserDefaults.standard
        let savedLanguage = store.language
        let savedRawLanguage = defaults.object(forKey: L10nStore.defaultsKey)
        cleanup.register {
            store.language = savedLanguage
            if let savedRawLanguage {
                defaults.set(savedRawLanguage, forKey: L10nStore.defaultsKey)
            } else {
                defaults.removeObject(forKey: L10nStore.defaultsKey)
            }
        }
        cleanup.preserveAssessmentCallback(of: AppSettings.shared)
        store.language = .en

        let scans = entry.roles.contains(.firstScan) ? scanStates(reference: reference, observer: observer) : nil
        var models: [Role: AppModel] = [:]
        for role in entry.roles {
            models[role] = makeRole(role, scans: scans, makeModel: makeModel, makeRow: makeRow,
                                    reference: reference, observer: observer)
        }
        let routers = (0..<entry.routerCount).map { _ in
            observer?.willMakeRouter()
            return NavigationRouter()
        }
        let widths = (0..<entry.widthCount).map { _ in
            observer?.willMakeWidth()
            return LiveWindowWidth(1150)
        }
        let welcome: WelcomeInput?
        if case .welcome(let variant) = entry.kind {
            observer?.willMakeWelcome(variant)
            welcome = WelcomeInput(recipe: welcomeRecipe(variant), settings: AppSettings.shared)
        } else {
            welcome = nil
        }
        let report: ReportInput?
        switch entry.kind {
        case .reportSections:
            observer?.willProjectReport()
            let model = models[.report]!
            report = .sections(reportStates(text: model.reportText, reference: reference), model.reportURL)
        case .reportReady:
            observer?.willProjectReport()
            let model = models[.report]!
            report = .ready(readyReport(text: model.reportText, reference: reference), model.reportURL)
        default:
            report = nil
        }
        let fixture = Fixture(entry: entry, models: models, routers: routers, widths: widths,
                              scans: scans, welcome: welcome, report: report)
        store.language = entry.displayLanguage
        try observer?.didPrepare(fixture)
        return fixture
    }

    private static func makeRole(_ role: Role, scans: Scans?, makeModel: () -> AppModel,
                                 makeRow: (Int?, ThermalLevel?, Bool) -> AppModel, reference: Date,
                                 observer: (any Observer)? = nil) -> AppModel {
        if case .soc(let temperature, let thermal, let high) = role {
            observer?.willSeed(role)
            return makeRow(temperature, thermal, high)
        }
        observer?.willSeed(role)
        let model = makeModel()
        switch role {
        case .base: break
        case .report: model.useFixtureReportPath()
        case .low:
            model.disk = DiskInfo(size: 256 * GIB, avail: 35 * GIB, dataUsed: nil, sysUsed: nil)
        case .overdue:
            var dest = TMDestination(name: "Backup", kind: "Local", mountPoint: "/Volumes/Backup", quotaBytes: nil, lastBackup: nil)
            dest.lastBackupDate = reference.addingTimeInterval(-12 * 86_400)
            model.report.tmDest = .some(.some(dest))
            reassess(model, reference: reference, pressure: .normal)
        case .allGood: model.assessment = Assessment()
        case .firstScan: model.applyFixtureScan(scans!.first)
        case .failedScan: model.applyFixtureScan(scans!.failed)
        case .noBattery:
            model.battery = nil
            model.report.battery = nil
        case .collecting:
            model.cpu = nil
            model.mem = nil
            model.disk = nil
            model.battery?.maxCapacity = nil
            model.report.battery?.maxCapacity = nil
        case .noGPU: model.gpuUtil = nil
        case .critical:
            model.report.smart = [SmartDisk(device: "internal", title: "APPLE SSD AP0512Z", status: .mediaErrors,
                                            attrs: [("Media and Data Integrity Errors", "3")], severity: .crit)]
            model.report.battery?.condition = "Service Recommended"
            model.applyFixturePressure(.critical)
            reassess(model, reference: VisualFixture.referenceDate, pressure: .critical)
        case .soc: preconditionFailure("SoC roles use the row factory")
        }
        return model
    }

    private static func reassess(_ model: AppModel, reference: Date, pressure: MemoryPressureLevel) {
        model.assessment = Assess.assess(report: model.report,
                                         live: LiveSnapshot(t: reference, load: model.load, cpu: model.cpu, mem: model.mem,
                                                            swap: model.swap, disk: model.disk, battery: model.battery),
                                         language: L10nStore.shared.language, memPressure: pressure, now: reference)
    }

    private static func low(_ cards: Cards) -> some View {
        HomeAttentionCard(model: cards.model(.low), router: cards.router(0), width: cards.width(0))
    }

    private static func attention(_ cards: Cards) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            HarnessSection(label: "Home: attention, 4 tasks") {
                HomeAttentionCard(model: cards.model(.base), router: cards.router(0), width: cards.width(0))
            }
            HarnessSection(label: "Home: Show all expanded") {
                HomeAttentionCard(model: cards.model(.base), router: cards.router(1), width: cards.width(1), initialShowAll: true)
            }
            HarnessSection(label: "Home: Time Machine overdue (12 days)") {
                HomeAttentionCard(model: cards.model(.overdue), router: cards.router(2), width: cards.width(2))
            }
            HarnessSection(label: "Home: all good") {
                HomeAttentionSlot(model: cards.model(.allGood), router: cards.router(3), width: cards.width(3), animatesEntrance: false)
            }
            HarnessSection(label: "Home: first scan") {
                HomeAttentionSlot(model: cards.model(.firstScan), router: cards.router(4), width: cards.width(4), animatesEntrance: false)
            }
            HarnessSection(label: "Home: scan failed (banner + kept tasks)") {
                let failed = cards.model(.failedScan)
                VStack(alignment: .leading, spacing: 18) {
                    HomeScanBannerSlot(model: failed)
                    HomeAttentionSlot(model: failed, router: cards.router(5), width: cards.width(5), animatesEntrance: false)
                }
            }
        }
    }

    private static func sections(_ cards: Cards, tiers: [WidthTier]) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            HarnessSection(label: "Home: sections") {
                VStack(alignment: .leading, spacing: 18) {
                    HomeSectionsHeader(model: cards.model(.base))
                    HomeSectionsGrid(model: cards.model(.base), router: cards.router(0), tier: tiers[0], animatesEntrance: false)
                }
            }
            HarnessSection(label: "Home: sections, 900 (2 columns)") {
                HomeSectionsGrid(model: cards.model(.base), router: cards.router(1), tier: tiers[1], animatesEntrance: false)
                    .frame(width: 844)
            }
            HarnessSection(label: "Home: first scan (skeleton)") {
                HomeSectionsGrid(model: cards.model(.firstScan), router: cards.router(2), tier: tiers[2], animatesEntrance: false)
            }
            HarnessSection(label: "Home: scan failed (last check)") {
                HomeSectionsGrid(model: cards.model(.failedScan), router: cards.router(3), tier: tiers[3], animatesEntrance: false)
            }
            HarnessSection(label: "Home: no battery (7 tiles)") {
                VStack(alignment: .leading, spacing: 18) {
                    let noBattery = cards.model(.noBattery)
                    HomeSectionsHeader(model: noBattery)
                    HomeSectionsGrid(model: noBattery, router: cards.router(4), tier: tiers[4], animatesEntrance: false)
                }
            }
        }
    }

    private static func now(_ cards: Cards, roles: [Role], tiers: [WidthTier]) -> some View {
        func card(_ index: Int) -> HomeNowCard {
            HomeNowCard(model: cards.model(roles[index]), router: cards.router(index), tier: tiers[index], animatesEntrance: false)
        }
        return VStack(alignment: .leading, spacing: 24) {
            HarnessSection(label: "Now, 1150") { card(0) }
            HarnessSection(label: "Now, 1280") { card(1).frame(width: 1224) }
            HarnessSection(label: "Now, 900 (2×2)") { card(2).frame(width: 844) }
            HarnessSection(label: "No battery (3 columns)") { card(3) }
            HarnessSection(label: "Collecting (—)") { card(4) }
            HarnessSection(label: "GPU unavailable") { card(5) }
            HarnessSection(label: "SoC chip: warm 103 °C") { card(6) }
            HarnessSection(label: "SoC chip: hot 104 °C, thermal high") { card(7) }
            HarnessSection(label: "SoC chip: hot 58 °C, thermal elevated") { card(8) }
            HarnessSection(label: "SoC: temperature unavailable (no chip)") { card(9) }
            HarnessSection(label: "SoC: high load (amber CPU bar)") { card(10) }
            HarnessSection(label: "Task tones") { card(11) }
        }
    }

    private static func reportSections(_ states: ReportStates, url: () -> URL) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            HarnessSection(label: "Report sheet: ready") {
                ReportSheetContent(state: states.ready, reportURL: url(), onRetry: {}, onDone: {})
            }
            HarnessSection(label: "Report sheet: generating") {
                ReportSheetContent(state: states.generating, reportURL: url(), onRetry: {}, onDone: {})
            }
            HarnessSection(label: "Report sheet: failed, previous report kept") {
                ReportSheetContent(state: states.previous, reportURL: url(), onRetry: {}, onDone: {})
            }
            HarnessSection(label: "Report sheet: failed, no report yet") {
                ReportSheetContent(state: states.noReading, reportURL: url(), onRetry: {}, onDone: {})
            }
        }
    }
}
