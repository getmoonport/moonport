import SwiftUI
@testable import Moonport

@MainActor
enum SnapshotPages {
    enum Role: String {
        case secFirewallOff
        case secAllOn
        case secEnabling
        case secTimeout
        case secCancelled
        case secOffStates
        case secUnknown
        case secCollecting
        case secUpdates
        case secChecking
        case secCheckFailed
        case secCrashes
        case secCrashActions
        case secCrashFailed
        case secCrashWorking
        case secRefreshing
        case bkNotSet
        case bkOk
        case bkOkNoFDA
        case bkOverdue7
        case bkOverdue30
        case bkOverdue7Mounted
        case bkBacking
        case bkStopping
        case bkStarting
        case bkPreparing
        case bkFindingChanges
        case bkStartFailed
        case bkDeleteOne
        case bkUnread
        case bkNetwork
        case bkUnknownKind
        case secMixed
        case bkClaudeStale
        case bkClaudeNone
        case bkClaudeMissing
        case bkClaudeUnreadable
        case bkClaudeFailedFresh
        case bkClaudeFailedStale
        case bkClaudeRunning
        case bkClaudeInterrupted
        case bkClickStarting
        case bkClickNoDisk
        case bkClickAlreadyRunning
        case bkClickNoResponse
        case bkClickLaunchFailed
        case bkClaudeNoJob
        case bkWait
        case sysDefault
        case sysNone
        case sysWait
        case sysChecked
        case sysDeleting
        case sysRemoved
        case sysFailError
        case sysFailCancelled
        case sysFailTimedOut
        case sysBrewUpdating
        case sysBrewOK
        case sysBrewNone
        case sysBrewCheckFailed
        case sysBrewUpgradeFailed
        case sysBrewStopped
        case sysEnergyApplied
        case sysEnergyCancelled
        case sysEnergyTimedOut
        case sysEnergyError
        case sysBarStale
        case sysBarUpdating
        case sysBarApplyFailed
        case sysBarClear
        case sysBarNoneOutdated
        case bkDeleteConfirm
        case bkDeleteBusy
        case bkDeleteSuccess
        case bkDeletePartial
        case bkDeleteFailure
        case bkDeletePermission
        case historyAll
        case historyNoDays
        case historyOneDay
        case historyRestarted
        case historyTwoDays
        case history122
        case historyUnreadable
        case historyReading
        case historyNoBattery
        case historyGap
        case historyShortSwap
    }

    enum Kind: Equatable {
        case securityFirewallOff
        case securityAllOn
        case securityEnabling
        case securityBanners
        case securityOffStates
        case securityUnknown
        case securityUpdates
        case securityCrashes
        case securityCrashActions
        case securityCrashActionsNarrow
        case securityNarrow
        case securityMixed
        case securityNarrowest
        case securityBars
        case backupsNotset
        case backupsOk
        case backupsOverdue
        case backupsBacking
        case backupsClaude
        case backupsClaudeRun
        case backupsClaudeClick
        case backupsWait
        case backupsNarrow
        case backupsNarrowest
        case backupsDestFacts
        case backupsDestFactsNarrowest
        case backupsDeleteEnabled
        case backupsDeleteConfirm(narrow: Bool)
        case backupsDeleteBusy
        case backupsDeleteResults
        case backupsDeleteDisabled
        case backupsBars
        case systemSleep
        case systemStartup
        case systemStartupFlow
        case systemStartupFail
        case systemBrew
        case systemEnergy
        case systemEnergyResult
        case systemNarrow
        case systemBars
        case historyChart(metric: HistoryMetric, range: HistoryRange, narrow: Bool)
        case historyTooltip
        case historyTable
        case historyNarrow
        case historyStates
        case historySinceStates
        case historyBars
    }

    enum Pin: String {
        case diskMonth, cyclesMonth, swapMonthTop, swapQuarter

        var metric: HistoryMetric {
            switch self {
            case .diskMonth: .disk
            case .cyclesMonth: .cycles
            case .swapMonthTop, .swapQuarter: .swap
            }
        }

        var range: HistoryRange { self == .swapQuarter ? .quarter : .month }
    }

    struct Entry {
        let base: String
        let captureWidth: CGFloat
        let kind: Kind
        let cardRoles: [Role]
        let roles: [Role]
        let routerCount: Int
        let needsHome: Bool
        let needsSample: Bool
        let pins: [Pin]
        let displayLanguage: AppLanguage = .en

        init(_ suffix: String, _ width: CGFloat, _ kind: Kind, _ cardRoles: [Role],
             routers: Int = 0, home: Bool = false, sample: Bool = false, pins: [Pin] = []) {
            base = "content-\(suffix)"
            captureWidth = width
            self.kind = kind
            self.cardRoles = cardRoles
            var seen: Set<Role> = []
            roles = cardRoles.filter { seen.insert($0).inserted }
            routerCount = routers
            needsHome = home
            needsSample = sample
            self.pins = pins
        }

        func name(in mode: String) -> String { "\(base)-\(mode)" }
    }

    struct Fixture {
        let entry: Entry
        let models: [Role: AppModel]
        let routers: [NavigationRouter]
        let home: String?
        let sample: TMBackupProgress?
        let pending: [EnergyChange]
        let hover: [Pin: Int]

        func model(_ role: Role) -> AppModel { models[role]! }
        var openedReport: String? {
            home.map { $0 + "/Library/Logs/DiagnosticReports/Moonport-2026-01-15-094112.ips" }
        }
    }

    struct Controls {
        let models: [Role: AppModel]
        let home: String
        let pending: [EnergyChange]
        let swapTopIndex: Int
    }

    @MainActor
    protocol Observer: AnyObject, Sendable {
        var reversesOrder: Bool { get }
        func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws
        func willReadHome()
        func willLoadSample()
        func willSeed(_ role: Role)
        func willProject(_ role: Role, pin: Pin)
        func willMakeRouter()
        func didPrepare(_ fixture: Fixture) throws
        func didBuild(_ fixture: Fixture)
    }

    @TaskLocal static var observer: (any Observer)?

    private static var readiness: String? {
        SnapshotFixtureReadiness.current
    }

    private static var usesControls: Bool { readiness == nil || readiness == "legacy" }

    static func inventory(reversed: Bool = false) -> [Entry] {
        reversed ? Array(entries.reversed()) : entries
    }

    private static let entries: [Entry] = [
        Entry("security-firewall-off", 1094, .securityFirewallOff,
              [.secFirewallOff, .secFirewallOff, .secFirewallOff]),
        Entry("security-all-on", 1094, .securityAllOn, [.secAllOn, .secAllOn]),
        Entry("security-enabling", 1094, .securityEnabling, [.secEnabling]),
        Entry("security-banners", 1094, .securityBanners, [.secTimeout, .secCancelled]),
        Entry("security-off-states", 1094, .securityOffStates, [.secOffStates]),
        Entry("security-unknown", 1094, .securityUnknown, [.secUnknown, .secCollecting, .secCollecting]),
        Entry("security-updates", 1094, .securityUpdates, [.secUpdates, .secChecking, .secCheckFailed]),
        Entry("security-crashes", 1094, .securityCrashes, [.secCrashes, .secCrashes], home: true),
        Entry("security-crash-actions", 1094, .securityCrashActions,
              [.secCrashActions, .secCrashFailed, .secCrashWorking], home: true),
        Entry("security-crash-actions-narrow", 904, .securityCrashActionsNarrow, [.secCrashActions], home: true),
        Entry("security-narrow", 904, .securityNarrow, [.secFirewallOff]),
        Entry("security-mixed", 1094, .securityMixed, [.secMixed, .secMixed]),
        Entry("security-narrowest", 844, .securityNarrowest, [.secMixed, .secMixed]),
        Entry("security-bars", 1150, .securityBars,
              [.secAllOn, .secFirewallOff, .secEnabling, .secOffStates, .secUpdates, .secCrashes, .secCollecting, .secRefreshing], home: true),
        Entry("backups-notset", 1094, .backupsNotset, [.bkNotSet, .bkNotSet]),
        Entry("backups-ok", 1094, .backupsOk, [.bkOk, .bkOkNoFDA]),
        Entry("backups-overdue", 1094, .backupsOverdue, [.bkOverdue7, .bkOverdue30, .bkOverdue7Mounted]),
        Entry("backups-backing", 1094, .backupsBacking,
              [.bkBacking, .bkStopping, .bkPreparing, .bkFindingChanges, .bkStartFailed, .bkStarting], sample: true),
        Entry("backups-claude", 1094, .backupsClaude,
              [.bkClaudeStale, .bkClaudeNone, .bkClaudeMissing, .bkClaudeUnreadable]),
        Entry("backups-claude-run", 1094, .backupsClaudeRun,
              [.bkClaudeFailedFresh, .bkClaudeFailedStale, .bkClaudeRunning, .bkClaudeInterrupted, .bkClaudeNoJob]),
        Entry("backups-claude-click", 1094, .backupsClaudeClick,
              [.bkClickStarting, .bkClickNoDisk, .bkClickAlreadyRunning, .bkClickNoResponse, .bkClickLaunchFailed]),
        Entry("backups-wait", 1094, .backupsWait, [.bkWait]),
        Entry("backups-narrow", 904, .backupsNarrow, [.bkOk, .bkOverdue7]),
        Entry("backups-narrowest", 844, .backupsNarrowest, [.bkOk]),
        Entry("backups-dest-facts", 1094, .backupsDestFacts, [.bkNetwork, .bkUnknownKind]),
        Entry("backups-dest-facts-narrowest", 844, .backupsDestFactsNarrowest, [.bkNetwork]),
        Entry("backups-delete-enabled", 1094, .backupsDeleteEnabled, [.bkOk, .bkNotSet, .bkDeleteOne]),
        Entry("backups-delete-confirm", 1094, .backupsDeleteConfirm(narrow: false), [.bkDeleteConfirm]),
        Entry("backups-delete-confirm-narrowest", 844, .backupsDeleteConfirm(narrow: true), [.bkDeleteConfirm]),
        Entry("backups-delete-busy", 1094, .backupsDeleteBusy, [.bkDeleteBusy]),
        Entry("backups-delete-results", 1094, .backupsDeleteResults,
              [.bkDeleteSuccess, .bkDeletePartial, .bkDeleteFailure, .bkDeletePermission]),
        Entry("backups-delete-disabled", 1094, .backupsDeleteDisabled, [.bkBacking, .bkUnread], sample: true),
        Entry("backups-bars", 1150, .backupsBars,
              [.bkNotSet, .bkOk, .bkOverdue7, .bkOverdue30, .bkBacking, .bkClaudeStale, .bkClaudeMissing, .bkWait, .bkClaudeFailedFresh, .bkClaudeRunning], sample: true),
        Entry("system-sleep", 1094, .systemSleep, [.sysDefault, .sysNone, .sysWait]),
        Entry("system-startup", 1094, .systemStartup, [.sysDefault, .sysChecked], routers: 2),
        Entry("system-startup-flow", 1094, .systemStartupFlow,
              [.sysChecked, .sysDeleting, .sysRemoved], routers: 3, home: true),
        Entry("system-startup-fail", 1094, .systemStartupFail,
              [.sysFailError, .sysFailCancelled, .sysFailTimedOut], routers: 3),
        Entry("system-brew", 1094, .systemBrew,
              [.sysDefault, .sysBrewUpdating, .sysBrewOK, .sysBrewNone, .sysBrewCheckFailed, .sysBrewUpgradeFailed, .sysBrewStopped]),
        Entry("system-energy", 1094, .systemEnergy, [.sysDefault, .sysDefault, .sysDefault], routers: 3),
        Entry("system-energy-result", 1094, .systemEnergyResult,
              [.sysEnergyApplied, .sysEnergyCancelled, .sysEnergyTimedOut, .sysEnergyError], routers: 4),
        Entry("system-narrow", 904, .systemNarrow, [.sysDefault, .sysChecked], routers: 1),
        Entry("system-bars", 1150, .systemBars,
              [.sysDefault, .sysBarNoneOutdated, .sysBarUpdating, .sysBarStale, .sysBarApplyFailed, .sysBarClear]),
        Entry("history-disk", 1094, .historyChart(metric: .disk, range: .month, narrow: false),
              [.historyAll], routers: 1),
        Entry("history-battery", 1094, .historyChart(metric: .battery, range: .month, narrow: false),
              [.historyAll], routers: 1),
        Entry("history-cycles", 1094, .historyChart(metric: .cycles, range: .month, narrow: false),
              [.historyAll], routers: 1),
        Entry("history-swap", 1094, .historyChart(metric: .swap, range: .month, narrow: false),
              [.historyAll], routers: 1),
        Entry("history-disk-quarter", 1094, .historyChart(metric: .disk, range: .quarter, narrow: false),
              [.historyAll], routers: 1),
        Entry("history-disk-year", 1094, .historyChart(metric: .disk, range: .year, narrow: false),
              [.historyAll], routers: 1),
        Entry("history-disk-all", 1094, .historyChart(metric: .disk, range: .all, narrow: false),
              [.historyAll], routers: 1),
        Entry("history-tooltip", 1094, .historyTooltip,
              [.historyAll, .historyAll, .historyAll], routers: 1, pins: [.diskMonth, .cyclesMonth, .swapMonthTop]),
        Entry("history-table", 1094, .historyTable, [.historyAll, .historyAll], routers: 1),
        Entry("history-narrow", 844, .historyNarrow, [.historyAll, .historyAll], routers: 1),
        Entry("history-states", 1094, .historyStates,
              [.history122, .historyTwoDays, .historyOneDay, .historyNoDays, .historyRestarted, .historyUnreadable, .historyReading, .historyNoBattery], routers: 1),
        Entry("history-since", 1094, .historyChart(metric: .swap, range: .quarter, narrow: false),
              [.historyAll], routers: 1),
        Entry("history-since-states", 1094, .historySinceStates,
              [.historyGap, .historyShortSwap, .historyAll], routers: 1, pins: [.swapQuarter]),
        Entry("history-since-narrow", 844, .historyChart(metric: .battery, range: .month, narrow: true),
              [.historyGap], routers: 1),
        Entry("history-bars", 1150, .historyBars,
              [.historyAll, .historyOneDay, .historyNoDays, .historyUnreadable, .historyReading]),
    ]

    nonisolated static let samplePath = "tmutil-status/tmutil-status-backing-synthetic.txt"
    static let invalidSample = "invalid \(samplePath)"

    struct SampleReadError: Error, CustomStringConvertible {
        let underlying: any Error
        var description: String { "could not read \(samplePath): \(underlying)" }
    }

    static func loadSample(read: (URL) throws -> String = { try String(contentsOf: $0, encoding: .utf8) }) throws -> TMBackupProgress {
        let text: String
        do {
            text = try read(fixturesRoot.appendingPathComponent(samplePath))
        } catch {
            throw SampleReadError(underlying: error)
        }
        guard let sample = TimeMachineStatus.parse(text: text), sample.running, !sample.stopping,
              sample.phase == "Copying", sample.percent == 0.140625, sample.bytesDone == 1_800_000_000,
              sample.bytesTotal == 12_800_000_000, sample.secondsRemaining == 600,
              sample.destinationMountPoint == "/Volumes/Backup" else {
            throw WindowCaptureError(description: invalidSample)
        }
        return sample
    }

    static func requireDestination(_ value: TMDestination?, role: Role) throws -> TMDestination {
        guard let value else { throw WindowCaptureError(description: "\(role.rawValue): missing destination fixture") }
        return value
    }

    static func validateHistorySource(count: Int, role: Role) throws {
        guard count == 500 else {
            throw WindowCaptureError(description: "\(role.rawValue): expected 500 source days, got \(count)")
        }
    }

    static func historyPin(_ pin: Pin, values: [Double], role: Role) throws -> Int {
        guard !values.isEmpty else {
            throw WindowCaptureError(description: "\(role.rawValue): empty \(pin.rawValue) series")
        }
        let index = switch pin {
        case .diskMonth, .swapQuarter: 0
        case .cyclesMonth: 29
        case .swapMonthTop: topSwapIndex(values)
        }
        return try validatePin(index, count: values.count, role: role, pin: pin)
    }

    static func validatePin(_ index: Int, count: Int, role: Role, pin: Pin) throws -> Int {
        guard (0..<count).contains(index) else {
            throw WindowCaptureError(description: "\(role.rawValue): \(pin.rawValue) index \(index) outside \(count) samples")
        }
        return index
    }

    private static func topSwapIndex(_ values: [Double]) -> Int {
        values.indices.max { values[$0] < values[$1] } ?? 0
    }

    private struct RoleInputs {
        var home: String?
        var sample: TMBackupProgress?
        var backingDestination: TMDestination?
        var autostart: AutostartInfo?
        var orphanPaths: Set<String>?
        var checked: Date?
        var failedAttempt: ClaudeBackupAttempt?
        var okAttempt: ClaudeBackupAttempt?
    }

    private static let bkMnt = "/Volumes/Backup SSD"

    private static func backupDestination(last: Date?, mounted: Bool,
                                          schedule: TMSchedule? = .automatic(intervalSeconds: 3600)) -> TMDestination {
        TMDestination(name: "Backup SSD", kind: "Local", mountPoint: mounted ? bkMnt : nil, quotaBytes: nil,
                      lastBackup: last.map { Parsers.formatTMBackupDate($0) }, lastBackupDate: last,
                      freeBytes: mounted ? 612_000_000_000 : nil, schedule: schedule)
    }

    private static func failedAttempt(_ reference: Date) -> ClaudeBackupAttempt {
        ClaudeBackupAttempt(at: reference - 3 * 3600, result: .failed(exit: 23, reason: .filesChanged), mount: bkMnt)
    }

    private static func okAttempt(_ reference: Date) -> ClaudeBackupAttempt {
        ClaudeBackupAttempt(at: reference - 7 * 3600, result: .ok, mount: bkMnt)
    }

    private static func pendingEnergy() -> [EnergyChange] {
        [EnergyChange(bucket: .battery, key: "displaysleep", value: "5"),
         EnergyChange(bucket: .ac, key: "powernap", value: "0")]
    }

    private static func orphanPaths(_ info: AutostartInfo) -> Set<String> {
        Set((info.userAgents + info.systemAgents + info.systemDaemons).filter(\.isOrphan).map(\.path))
    }

    static func makeControls(base: () -> AppModel, makeModel: () -> AppModel, reference: Date,
                             loadSample: () throws -> TMBackupProgress = { try SnapshotPages.loadSample() }) throws -> Controls? {
        guard usesControls else { return nil }
        let securityHome = FileManager.default.homeDirectoryForCurrentUser.path
        var inputs = RoleInputs(home: securityHome)
        var models: [Role: AppModel] = [:]
        func make(_ roles: [Role]) throws {
            for role in roles {
                models[role] = try makeRole(role, model: makeModel(), reference: reference, inputs: inputs)
            }
        }

        try make([.secFirewallOff, .secAllOn, .secEnabling, .secTimeout, .secCancelled, .secOffStates,
                  .secUnknown, .secCollecting, .secUpdates, .secChecking, .secCheckFailed,
                  .secCrashes, .secCrashActions, .secCrashFailed, .secCrashWorking, .secRefreshing])
        inputs.sample = try loadSample()
        try make([.bkNotSet, .bkOk, .bkOkNoFDA, .bkOverdue7, .bkOverdue30, .bkOverdue7Mounted])
        inputs.backingDestination = backupDestination(last: reference - 86_400 - 2 * 3600, mounted: true)
        try make([.bkBacking, .bkStopping, .bkStarting, .bkPreparing, .bkFindingChanges, .bkStartFailed,
                  .bkDeleteOne, .bkUnread, .bkNetwork, .bkUnknownKind])
        try make([.secMixed])
        try make([.bkClaudeStale, .bkClaudeNone, .bkClaudeMissing, .bkClaudeUnreadable])
        inputs.failedAttempt = failedAttempt(reference)
        inputs.okAttempt = okAttempt(reference)
        try make([.bkClaudeFailedFresh, .bkClaudeFailedStale, .bkClaudeRunning, .bkClaudeInterrupted,
                  .bkClickStarting, .bkClickNoDisk, .bkClickAlreadyRunning, .bkClickNoResponse, .bkClickLaunchFailed,
                  .bkClaudeNoJob, .bkWait])
        let systemHome = FileManager.default.homeDirectoryForCurrentUser.path
        let autostart = VisualFixture.autostart(home: systemHome)
        inputs.autostart = autostart
        inputs.orphanPaths = orphanPaths(autostart)
        inputs.checked = reference.addingTimeInterval(-20)
        try make([.sysDefault, .sysNone, .sysWait, .sysChecked, .sysDeleting, .sysRemoved, .sysFailError,
                  .sysFailCancelled, .sysFailTimedOut, .sysBrewUpdating, .sysBrewOK, .sysBrewNone,
                  .sysBrewCheckFailed, .sysBrewUpgradeFailed, .sysBrewStopped, .sysEnergyApplied,
                  .sysEnergyCancelled, .sysEnergyTimedOut, .sysEnergyError])
        let pending = pendingEnergy()
        try make([.sysBarStale, .sysBarUpdating, .sysBarApplyFailed, .sysBarClear, .sysBarNoneOutdated])
        let days = base().history.state.mac_history
        for role: Role in [.historyAll, .historyNoDays, .historyOneDay, .historyRestarted, .historyTwoDays,
                           .history122, .historyUnreadable, .historyReading, .historyNoBattery, .historyGap, .historyShortSwap] {
            let model = makeModel()
            applyHistory(role, to: model, days: days)
            models[role] = model
        }
        let visible = HistoryPageModel.visiblePoints(days, metric: .swap, range: .month, calendar: .current)
        return Controls(models: models, home: securityHome, pending: pending, swapTopIndex: topSwapIndex(visible.map(\.value)))
    }

    static func render(in run: SnapshotRun, mode: String, controls: Controls?,
                       makeModel: () -> AppModel, reference: Date,
                       loadSample: () throws -> TMBackupProgress = { try SnapshotPages.loadSample() }) {
        let entries = inventory(reversed: readiness == "candidate" && observer?.reversesOrder == true)
        var historyRouter: NavigationRouter?
        for entry in entries {
            if usesControls && entry.base == "content-history-disk" { historyRouter = NavigationRouter() }
            dispatch(entry, in: run, mode: mode, controls: controls, historyRouter: historyRouter,
                     makeModel: makeModel, reference: reference, loadSample: loadSample)
        }
    }

    static func dispatch(_ entry: Entry, in run: SnapshotRun, mode: String, controls: Controls?,
                         historyRouter: NavigationRouter? = nil, makeModel: () -> AppModel, reference: Date,
                         loadSample: () throws -> TMBackupProgress = { try SnapshotPages.loadSample() }) {
        let observer = readiness == "candidate" ? Self.observer : nil
        func snap<Body: View>(_ body: (Fixture) -> Body) {
            run.snap(entry.base, mode, width: entry.captureWidth, control: {
                controlFixture(entry, controls: controls!, historyRouter: historyRouter,
                               makeModel: makeModel, reference: reference)
            }, prepare: { cleanup in
                try prepare(entry, name: entry.name(in: mode), cleanup: cleanup, observer: observer,
                            makeModel: makeModel, reference: reference, loadSample: loadSample)
            }) { fixture in
                let _ = observer?.didBuild(fixture)
                body(fixture)
            }
        }

        switch entry.kind {
        case .securityFirewallOff:
            snap { fixture in
                VStack(spacing: 16) { SecurityProtectionCard(model: fixture.model(.secFirewallOff), narrow: false); SecurityUpdatesCard(model: fixture.model(.secFirewallOff)); SecurityCrashesCard(model: fixture.model(.secFirewallOff)) }
            }
        case .securityAllOn:
            snap { fixture in
                VStack(spacing: 16) { SecurityProtectionCard(model: fixture.model(.secAllOn), narrow: false); SecurityCrashesCard(model: fixture.model(.secAllOn)) }
            }
        case .securityEnabling:
            snap { fixture in
                SecurityProtectionCard(model: fixture.model(.secEnabling), narrow: false)
            }
        case .securityBanners:
            snap { fixture in
                VStack(spacing: 16) { SecurityProtectionCard(model: fixture.model(.secTimeout), narrow: false); SecurityProtectionCard(model: fixture.model(.secCancelled), narrow: false) }
            }
        case .securityOffStates:
            snap { fixture in
                SecurityProtectionCard(model: fixture.model(.secOffStates), narrow: false, initialFileVaultOpened: true)
            }
        case .securityUnknown:
            snap { fixture in
                VStack(spacing: 16) { SecurityProtectionCard(model: fixture.model(.secUnknown), narrow: false); SecurityProtectionCard(model: fixture.model(.secCollecting), narrow: false); SecurityCrashesCard(model: fixture.model(.secCollecting)) }
            }
        case .securityUpdates:
            snap { fixture in
                VStack(spacing: 16) { SecurityUpdatesCard(model: fixture.model(.secUpdates)); SecurityUpdatesCard(model: fixture.model(.secChecking)); SecurityUpdatesCard(model: fixture.model(.secCheckFailed)) }
            }
        case .securityCrashes:
            snap { fixture in
                VStack(spacing: 16) {
                    SecurityCrashesCard(model: fixture.model(.secCrashes))
                    SecurityCrashesCard(model: fixture.model(.secCrashes), initialOpenedReport: fixture.openedReport)
                }
            }
        case .securityCrashActions:
            snap { fixture in
                VStack(spacing: 16) {
                    SecurityCrashesCard(model: fixture.model(.secCrashActions), initialConfirm: "Moonport", initialHiddenOpen: true)
                    SecurityCrashesCard(model: fixture.model(.secCrashFailed))
                    SecurityCrashesCard(model: fixture.model(.secCrashWorking))
                }
            }
        case .securityCrashActionsNarrow:
            snap { fixture in
                SecurityCrashesCard(model: fixture.model(.secCrashActions), initialHiddenOpen: true)
            }
        case .securityNarrow:
            snap { fixture in
                SecurityProtectionCard(model: fixture.model(.secFirewallOff), narrow: true)
            }
        case .securityMixed:
            snap { fixture in
                VStack(spacing: 16) {
                    SecurityProtectionCard(model: fixture.model(.secMixed), narrow: false, initialInfoKey: .fileVault)
                    SecurityProtectionCard(model: fixture.model(.secMixed), narrow: false, initialInfoKey: .firewall)
                }
            }
        case .securityNarrowest:
            snap { fixture in
                VStack(spacing: 16) {
                    SecurityProtectionCard(model: fixture.model(.secMixed), narrow: true, initialInfoKey: .gatekeeper)
                    SecurityProtectionCard(model: fixture.model(.secMixed), narrow: true)
                }
            }
        case .securityBars:
            snap { fixture in
                VStack(spacing: 12) {
                    SecurityPageBar(model: fixture.model(.secAllOn)) {}; SecurityPageBar(model: fixture.model(.secFirewallOff)) {}; SecurityPageBar(model: fixture.model(.secEnabling)) {}
                    SecurityPageBar(model: fixture.model(.secOffStates)) {}; SecurityPageBar(model: fixture.model(.secUpdates)) {}; SecurityPageBar(model: fixture.model(.secCrashes)) {}
                    SecurityPageBar(model: fixture.model(.secCollecting)) {}; SecurityPageBar(model: fixture.model(.secRefreshing)) {}
                }
            }
        case .backupsNotset:
            snap { fixture in
                VStack(spacing: 16) { BackupsTimeMachineCard(model: fixture.model(.bkNotSet), narrow: false); BackupsClaudeCard(model: fixture.model(.bkNotSet)) }
            }
        case .backupsOk:
            snap { fixture in
                VStack(spacing: 16) { BackupsTimeMachineCard(model: fixture.model(.bkOk), narrow: false); BackupsTimeMachineCard(model: fixture.model(.bkOkNoFDA), narrow: false) }
            }
        case .backupsOverdue:
            snap { fixture in
                VStack(spacing: 16) {
                    BackupsTimeMachineCard(model: fixture.model(.bkOverdue7), narrow: false); BackupsTimeMachineCard(model: fixture.model(.bkOverdue30), narrow: false)
                    BackupsTimeMachineCard(model: fixture.model(.bkOverdue7Mounted), narrow: false)
                }
            }
        case .backupsBacking:
            snap { fixture in
                VStack(spacing: 16) {
                    BackupsTimeMachineCard(model: fixture.model(.bkBacking), narrow: false); BackupsTimeMachineCard(model: fixture.model(.bkStopping), narrow: false)
                    BackupsTimeMachineCard(model: fixture.model(.bkPreparing), narrow: false); BackupsTimeMachineCard(model: fixture.model(.bkFindingChanges), narrow: false)
                    BackupsTimeMachineCard(model: fixture.model(.bkStartFailed), narrow: false); BackupsTimeMachineCard(model: fixture.model(.bkStarting), narrow: false)
                }
            }
        case .backupsClaude:
            snap { fixture in
                VStack(spacing: 16) {
                    BackupsClaudeCard(model: fixture.model(.bkClaudeStale)); BackupsClaudeCard(model: fixture.model(.bkClaudeNone))
                    BackupsClaudeCard(model: fixture.model(.bkClaudeMissing)); BackupsClaudeCard(model: fixture.model(.bkClaudeUnreadable))
                }
            }
        case .backupsClaudeRun:
            snap { fixture in
                VStack(spacing: 16) {
                    BackupsClaudeCard(model: fixture.model(.bkClaudeFailedFresh)); BackupsClaudeCard(model: fixture.model(.bkClaudeFailedStale))
                    BackupsClaudeCard(model: fixture.model(.bkClaudeRunning)); BackupsClaudeCard(model: fixture.model(.bkClaudeInterrupted))
                    BackupsClaudeCard(model: fixture.model(.bkClaudeNoJob))
                }
            }
        case .backupsClaudeClick:
            snap { fixture in
                VStack(spacing: 16) {
                    BackupsClaudeCard(model: fixture.model(.bkClickStarting)); BackupsClaudeCard(model: fixture.model(.bkClickNoDisk))
                    BackupsClaudeCard(model: fixture.model(.bkClickAlreadyRunning)); BackupsClaudeCard(model: fixture.model(.bkClickNoResponse))
                    BackupsClaudeCard(model: fixture.model(.bkClickLaunchFailed))
                }
            }
        case .backupsWait:
            snap { fixture in
                BackupsTimeMachineCard(model: fixture.model(.bkWait), narrow: false)
            }
        case .backupsNarrow:
            snap { fixture in
                VStack(spacing: 16) { BackupsTimeMachineCard(model: fixture.model(.bkOk), narrow: true); BackupsTimeMachineCard(model: fixture.model(.bkOverdue7), narrow: true) }
            }
        case .backupsNarrowest:
            snap { fixture in
                BackupsTimeMachineCard(model: fixture.model(.bkOk), narrow: true)
            }
        case .backupsDestFacts:
            snap { fixture in
                VStack(spacing: 16) { BackupsTimeMachineCard(model: fixture.model(.bkNetwork), narrow: false); BackupsTimeMachineCard(model: fixture.model(.bkUnknownKind), narrow: false) }
            }
        case .backupsDestFactsNarrowest:
            snap { fixture in
                BackupsTimeMachineCard(model: fixture.model(.bkNetwork), narrow: true)
            }
        case .backupsDeleteEnabled:
            snap { fixture in
                VStack(spacing: 16) {
                    BackupsTimeMachineCard(model: fixture.model(.bkOk), narrow: false); BackupsTimeMachineCard(model: fixture.model(.bkNotSet), narrow: false)
                    BackupsTimeMachineCard(model: fixture.model(.bkDeleteOne), narrow: false)
                }
            }
        case .backupsDeleteConfirm(let narrow):
            snap { fixture in
                BackupsTimeMachineCard(model: fixture.model(.bkDeleteConfirm), narrow: narrow)
            }
        case .backupsDeleteBusy:
            snap { fixture in
                BackupsTimeMachineCard(model: fixture.model(.bkDeleteBusy), narrow: false)
            }
        case .backupsDeleteResults:
            snap { fixture in
                VStack(spacing: 16) {
                    BackupsTimeMachineCard(model: fixture.model(.bkDeleteSuccess), narrow: false)
                    BackupsTimeMachineCard(model: fixture.model(.bkDeletePartial), narrow: false)
                    BackupsTimeMachineCard(model: fixture.model(.bkDeleteFailure), narrow: false)
                    BackupsTimeMachineCard(model: fixture.model(.bkDeletePermission), narrow: false)
                }
            }
        case .backupsDeleteDisabled:
            snap { fixture in
                VStack(spacing: 16) {
                    BackupsTimeMachineCard(model: fixture.model(.bkBacking), narrow: false); BackupsTimeMachineCard(model: fixture.model(.bkUnread), narrow: false)
                }
            }
        case .backupsBars:
            snap { fixture in
                VStack(spacing: 12) {
                    BackupsPageBar(model: fixture.model(.bkNotSet)) {}; BackupsPageBar(model: fixture.model(.bkOk)) {}; BackupsPageBar(model: fixture.model(.bkOverdue7)) {}
                    BackupsPageBar(model: fixture.model(.bkOverdue30)) {}; BackupsPageBar(model: fixture.model(.bkBacking)) {}; BackupsPageBar(model: fixture.model(.bkClaudeStale)) {}
                    BackupsPageBar(model: fixture.model(.bkClaudeMissing)) {}; BackupsPageBar(model: fixture.model(.bkWait)) {}
                    BackupsPageBar(model: fixture.model(.bkClaudeFailedFresh)) {}; BackupsPageBar(model: fixture.model(.bkClaudeRunning)) {}
                }
            }
        case .systemSleep:
            snap { fixture in
                VStack(spacing: 16) {
                    SystemSleepCard(model: fixture.model(.sysDefault), initialHidden: VisualFixture.hiddenHolders, initialHiddenOpen: true)
                    SystemSleepCard(model: fixture.model(.sysNone), initialHidden: VisualFixture.hiddenHolders)
                    SystemSleepCard(model: fixture.model(.sysWait))
                }
            }
        case .systemStartup:
            snap { fixture in
                VStack(spacing: 16) {
                    SystemStartupCard(model: fixture.model(.sysDefault), router: fixture.routers[0])
                    SystemStartupCard(model: fixture.model(.sysChecked), router: fixture.routers[1], initialOpen: [.login, .userAgents, .systemAgents])
                }
            }
        case .systemStartupFlow:
            snap { fixture in
                VStack(spacing: 16) {
                    SystemStartupCard(model: fixture.model(.sysChecked), router: fixture.routers[0], initialOpen: [.login, .userAgents, .systemAgents], initialConfirm: true)
                    SystemStartupCard(model: fixture.model(.sysDeleting), router: fixture.routers[1], initialOpen: [.login, .userAgents, .systemAgents])
                    SystemStartupCard(model: fixture.model(.sysRemoved), router: fixture.routers[2])
                }
            }
        case .systemStartupFail:
            snap { fixture in
                VStack(spacing: 16) {
                    SystemStartupCard(model: fixture.model(.sysFailError), router: fixture.routers[0], initialOpen: [.userAgents])
                    SystemStartupCard(model: fixture.model(.sysFailCancelled), router: fixture.routers[1], initialOpen: [.userAgents])
                    SystemStartupCard(model: fixture.model(.sysFailTimedOut), router: fixture.routers[2], initialOpen: [.userAgents])
                }
            }
        case .systemBrew:
            snap { fixture in
                VStack(spacing: 16) {
                    SystemBrewCard(model: fixture.model(.sysDefault)); SystemBrewCard(model: fixture.model(.sysBrewUpdating)); SystemBrewCard(model: fixture.model(.sysBrewOK))
                    SystemBrewCard(model: fixture.model(.sysBrewNone)); SystemBrewCard(model: fixture.model(.sysBrewCheckFailed))
                    SystemBrewCard(model: fixture.model(.sysBrewUpgradeFailed)); SystemBrewCard(model: fixture.model(.sysBrewStopped))
                }
            }
        case .systemEnergy:
            snap { fixture in
                VStack(spacing: 16) {
                    SystemEnergyCard(model: fixture.model(.sysDefault), router: fixture.routers[0])
                    SystemEnergyCard(model: fixture.model(.sysDefault), router: fixture.routers[1], initialPending: fixture.pending, initialInfoKey: "sleep")
                    SystemEnergyCard(model: fixture.model(.sysDefault), router: fixture.routers[2], initialPending: fixture.pending, initialConfirm: true)
                }
            }
        case .systemEnergyResult:
            snap { fixture in
                VStack(spacing: 16) {
                    SystemEnergyCard(model: fixture.model(.sysEnergyApplied), router: fixture.routers[0])
                    SystemEnergyCard(model: fixture.model(.sysEnergyCancelled), router: fixture.routers[1])
                    SystemEnergyCard(model: fixture.model(.sysEnergyTimedOut), router: fixture.routers[2])
                    SystemEnergyCard(model: fixture.model(.sysEnergyError), router: fixture.routers[3])
                }
            }
        case .systemNarrow:
            snap { fixture in
                VStack(spacing: 16) {
                    SystemSleepCard(model: fixture.model(.sysDefault), initialHidden: VisualFixture.hiddenHolders, initialHiddenOpen: true)
                    SystemStartupCard(model: fixture.model(.sysChecked), router: fixture.routers[0], initialOpen: [.login, .userAgents, .systemAgents])
                }
            }
        case .systemBars:
            snap { fixture in
                VStack(spacing: 12) {
                    SystemPageBar(model: fixture.model(.sysDefault)) {}; SystemPageBar(model: fixture.model(.sysBarNoneOutdated)) {}; SystemPageBar(model: fixture.model(.sysBarUpdating)) {}
                    SystemPageBar(model: fixture.model(.sysBarStale)) {}; SystemPageBar(model: fixture.model(.sysBarApplyFailed)) {}; SystemPageBar(model: fixture.model(.sysBarClear)) {}
                }
            }
        case .historyChart(let metric, let range, let narrow):
            snap { fixture in
                HistoryCardView(model: fixture.model(entry.cardRoles[0]), router: fixture.routers[0], narrow: narrow, initialMetric: metric, initialRange: range)
            }
        case .historyTooltip:
            let surfaces = readiness == "candidate" ? HistoryTooltipSurfaceFrame() : nil
            defer { surfaces?.finish() }
            snap { fixture in
                VStack(spacing: 16) {
                    HistoryCardView(model: fixture.model(.historyAll), router: fixture.routers[0], narrow: false, initialMetric: .disk, initialRange: .month, initialHover: fixture.hover[.diskMonth], tooltipSurfaceFrame: surfaces)
                    HistoryCardView(model: fixture.model(.historyAll), router: fixture.routers[0], narrow: false, initialMetric: .cycles, initialRange: .month, initialHover: fixture.hover[.cyclesMonth], tooltipSurfaceFrame: surfaces)
                    HistoryCardView(model: fixture.model(.historyAll), router: fixture.routers[0], narrow: false, initialMetric: .swap, initialRange: .month, initialHover: fixture.hover[.swapMonthTop], tooltipSurfaceFrame: surfaces)
                }
                .environment(\.isolateHistoryPlots, readiness == "candidate")
            }
        case .historyTable:
            snap { fixture in
                VStack(spacing: 16) {
                    HistoryCardView(model: fixture.model(.historyAll), router: fixture.routers[0], narrow: false, initialRange: .month, initialView: .table)
                    HistoryCardView(model: fixture.model(.historyAll), router: fixture.routers[0], narrow: false, initialRange: .month, initialView: .table, initialShowAll: true)
                }
            }
        case .historyNarrow:
            snap { fixture in
                VStack(spacing: 16) {
                    HistoryCardView(model: fixture.model(.historyAll), router: fixture.routers[0], narrow: true, initialRange: .month, initialView: .table)
                    HistoryCardView(model: fixture.model(.historyAll), router: fixture.routers[0], narrow: true, initialMetric: .disk, initialRange: .year)
                }
            }
        case .historyStates:
            snap { fixture in
                VStack(alignment: .leading, spacing: 24) {
                    HarnessSection(label: "History: 122 days, 1Y disabled, selected 1Y falls back to All") { HistoryCardView(model: fixture.model(.history122), router: fixture.routers[0], narrow: false, initialRange: .year) }
                    HarnessSection(label: "History: two days recorded (only All enabled)") { HistoryCardView(model: fixture.model(.historyTwoDays), router: fixture.routers[0], narrow: false) }
                    HarnessSection(label: "History: one day recorded") { HistoryCardView(model: fixture.model(.historyOneDay), router: fixture.routers[0], narrow: false) }
                    HarnessSection(label: "History: no days recorded (new Mac)") { HistoryCardView(model: fixture.model(.historyNoDays), router: fixture.routers[0], narrow: false) }
                    HarnessSection(label: "History: started over, one day recorded (notice + panel)") { HistoryCardView(model: fixture.model(.historyRestarted), router: fixture.routers[0], narrow: false) }
                    HarnessSection(label: "History: file unreadable") { HistoryCardView(model: fixture.model(.historyUnreadable), router: fixture.routers[0], narrow: false) }
                    HarnessSection(label: "History: reading…") { HistoryCardView(model: fixture.model(.historyReading), router: fixture.routers[0], narrow: false) }
                    HarnessSection(label: "History: no battery data, Battery metric") { HistoryCardView(model: fixture.model(.historyNoBattery), router: fixture.routers[0], narrow: false, initialMetric: .battery) }
                }
            }
        case .historySinceStates:
            snap { fixture in
                VStack(alignment: .leading, spacing: 24) {
                    HarnessSection(label: "History: a gap crosses the 1M start: axis from the first sample") { HistoryCardView(model: fixture.model(.historyGap), router: fixture.routers[0], narrow: false, initialMetric: .disk, initialRange: .month) }
                    HarnessSection(label: "History: Swap has four days, 3M: one label") { HistoryCardView(model: fixture.model(.historyShortSwap), router: fixture.routers[0], narrow: false, initialMetric: .swap, initialRange: .quarter) }
                    HarnessSection(label: "History: tooltip on the first sample of a shortened axis") { HistoryCardView(model: fixture.model(.historyAll), router: fixture.routers[0], narrow: false, initialMetric: .swap, initialRange: .quarter, initialHover: fixture.hover[.swapQuarter]) }
                }
                .environment(\.isolateHistoryPlots, readiness == "candidate")
            }
        case .historyBars:
            snap { fixture in
                VStack(spacing: 12) {
                    HistoryPageBar(model: fixture.model(.historyAll)) {}; HistoryPageBar(model: fixture.model(.historyOneDay)) {}; HistoryPageBar(model: fixture.model(.historyNoDays)) {}
                    HistoryPageBar(model: fixture.model(.historyUnreadable)) {}; HistoryPageBar(model: fixture.model(.historyReading)) {}
                }
            }
        }
    }

    private static func controlFixture(_ entry: Entry, controls: Controls, historyRouter: NavigationRouter?,
                                       makeModel: () -> AppModel, reference: Date) -> Fixture {
        var models: [Role: AppModel] = [:]
        for role in entry.roles {
            if let model = controls.models[role] {
                models[role] = model
            } else {
                models[role] = makeDelete(role, model: makeModel(), reference: reference)
            }
        }
        let routers = entry.routerCount == 0 ? [] :
            historyRouter.map { [$0] } ?? (0..<entry.routerCount).map { _ in NavigationRouter() }
        let hover = entry.pins.reduce(into: [Pin: Int]()) { indices, pin in
            switch pin {
            case .diskMonth, .swapQuarter: indices[pin] = 0
            case .cyclesMonth: indices[pin] = 29
            case .swapMonthTop: indices[pin] = controls.swapTopIndex
            }
        }
        return Fixture(entry: entry, models: models, routers: routers, home: controls.home, sample: nil,
                       pending: controls.pending, hover: hover)
    }

    private static func prepare(_ entry: Entry, name: String, cleanup: SnapshotFixtureCleanup,
                                observer: (any Observer)?, makeModel: () -> AppModel, reference: Date,
                                loadSample: () throws -> TMBackupProgress) throws -> Fixture {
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

        var inputs = RoleInputs()
        if entry.needsHome {
            observer?.willReadHome()
            inputs.home = FileManager.default.homeDirectoryForCurrentUser.path
        }
        if entry.needsSample {
            observer?.willLoadSample()
            inputs.sample = try loadSample()
        }
        if entry.roles.contains(where: { [.bkBacking, .bkStopping, .bkStarting, .bkPreparing, .bkFindingChanges].contains($0) }) {
            inputs.backingDestination = backupDestination(last: reference - 86_400 - 2 * 3600, mounted: true)
        }
        if entry.roles.contains(where: { [.bkClaudeFailedFresh, .bkClaudeFailedStale].contains($0) }) {
            inputs.failedAttempt = failedAttempt(reference)
        }
        if entry.roles.contains(where: { [.bkClickStarting, .bkClickNoDisk, .bkClickNoResponse, .bkClickLaunchFailed].contains($0) }) {
            inputs.okAttempt = okAttempt(reference)
        }
        if entry.roles.contains(where: { [.sysChecked, .sysDeleting, .sysRemoved, .sysFailError, .sysFailCancelled, .sysFailTimedOut, .sysBarStale].contains($0) }) {
            inputs.checked = reference.addingTimeInterval(-20)
        }
        if let home = inputs.home, entry.roles.contains(.sysDeleting) || entry.roles.contains(.sysRemoved) {
            let autostart = VisualFixture.autostart(home: home)
            inputs.autostart = autostart
            if entry.roles.contains(.sysDeleting) { inputs.orphanPaths = orphanPaths(autostart) }
        }
        let pending = entry.kind == .systemEnergy ? pendingEnergy() : []
        var models: [Role: AppModel] = [:]
        for role in entry.roles {
            observer?.willSeed(role)
            models[role] = try makeRole(role, model: makeModel(), reference: reference, inputs: inputs)
        }
        var hover: [Pin: Int] = [:]
        for pin in entry.pins {
            let role = Role.historyAll
            let model = try requireInput(models[role], role: role, input: "pin model")
            observer?.willProject(role, pin: pin)
            let points = HistoryPageModel.visiblePoints(model.history.state.mac_history, metric: pin.metric,
                                                       range: pin.range, calendar: .current)
            hover[pin] = try historyPin(pin, values: points.map(\.value), role: role)
        }
        let routers = (0..<entry.routerCount).map { _ in
            observer?.willMakeRouter()
            return NavigationRouter()
        }
        let fixture = Fixture(entry: entry, models: models, routers: routers, home: inputs.home,
                              sample: inputs.sample, pending: pending, hover: hover)
        try observer?.didPrepare(fixture)
        return fixture
    }

    private static func requireInput<T>(_ value: T?, role: Role, input: String) throws -> T {
        guard let value else { throw WindowCaptureError(description: "\(role.rawValue): missing \(input)") }
        return value
    }

    private static func makeRole(_ role: Role, model: AppModel, reference homeRef: Date, inputs: RoleInputs) throws -> AppModel {
        func applyClaude(_ status: ClaudeBackupStatus?, _ attempt: ClaudeBackupAttempt?, disk: Bool? = true,
                         action: ClaudeBackupAction = .idle, job: Bool = true,
                         size: ClaudeBackupSize? = nil, progress: Double? = nil) {
            let fixtureJob = model.claudeRun.job
            model.claudeBackup = status
            model.claudeRun.applyFixture(job: job ? fixtureJob : nil, attempt: attempt, diskConnected: disk,
                                        action: action, size: size, progress: progress)
        }

        func applyStartupFailure(_ failure: PrivilegedActionFailure) throws {
            let checked = try requireInput(inputs.checked, role: role, input: "checked time")
            model.startupItems.applyFixture(checkedAt: checked, removed: 0, checking: false, deleting: [], failure: failure)
        }

        switch role {
        case .secFirewallOff, .bkNotSet, .sysDefault:
            break
        case .secAllOn:
            model.report.security = SecurityState(fileVault: true, gatekeeper: true, sip: true, firewall: true)
            model.report.crashes = []
        case .secEnabling:
            model.security.applyFixture(action: .enabling(.firewall))
        case .secTimeout:
            model.security.applyFixture(action: .failed(.firewall, .timedOut))
        case .secCancelled:
            model.report.security = SecurityState(fileVault: true, gatekeeper: false, sip: true, firewall: true)
            model.security.applyFixture(action: .failed(.gatekeeper, .cancelled))
        case .secOffStates:
            model.report.security = SecurityState(fileVault: false, gatekeeper: true, sip: false, firewall: true)
        case .secUnknown:
            model.report.security = SecurityState()
        case .secCollecting:
            model.report.security = nil
            model.report.crashes = nil
        case .secUpdates:
            model.report.updates = VisualFixture.securityUpdates
        case .secChecking:
            model.report.updates = nil
            model.report.updatesCheckedAt = nil
            model.storage.applyFixture(checkingUpdates: true)
        case .secCheckFailed:
            model.report.updates = nil
            model.report.updatesCheckedAt = nil
        case .secCrashes:
            let home = try requireInput(inputs.home, role: role, input: "fixture home")
            model.report.crashes = VisualFixture.securityCrashes(home: home, now: homeRef)
        case .secCrashActions:
            let home = try requireInput(inputs.home, role: role, input: "fixture home")
            model.report.crashes = VisualFixture.securityCrashes(home: home, now: homeRef)
            model.report.crashesHidden = VisualFixture.securityHiddenCrashes(home: home, now: homeRef)
        case .secCrashFailed:
            let home = try requireInput(inputs.home, role: role, input: "fixture home")
            model.report.crashes = VisualFixture.securityCrashes(home: home, now: homeRef)
            model.crashReports.applyFixture(.failed(.cancelled))
        case .secCrashWorking:
            let home = try requireInput(inputs.home, role: role, input: "fixture home")
            model.report.crashes = VisualFixture.securityCrashes(home: home, now: homeRef)
            model.crashReports.applyFixture(.working(.delete, groupID: "Kernel"))
        case .secRefreshing:
            model.security.applyFixture(action: .idle, refreshing: true)
        case .bkOk:
            model.report.tmDest = .some(backupDestination(last: homeRef - 50 * 60, mounted: true))
        case .bkOkNoFDA:
            model.report.tmDest = .some(backupDestination(last: homeRef - 50 * 60, mounted: true, schedule: nil))
        case .bkOverdue7:
            model.report.tmDest = .some(backupDestination(last: homeRef - 9 * 86_400, mounted: false))
        case .bkOverdue30:
            model.report.tmDest = .some(backupDestination(last: homeRef - 34 * 86_400, mounted: false))
        case .bkOverdue7Mounted:
            model.report.tmDest = .some(backupDestination(last: homeRef - 9 * 86_400, mounted: true))
        case .bkBacking:
            let backingDestination = try requireInput(inputs.backingDestination, role: role, input: "backing destination")
            let sample = try requireInput(inputs.sample, role: role, input: "backup status sample")
            model.report.tmDest = .some(backingDestination)
            model.timeMachine.applyFixture(updatedAt: homeRef, backup: sample, action: .idle)
        case .bkStopping:
            let backingDestination = try requireInput(inputs.backingDestination, role: role, input: "backing destination")
            let sample = try requireInput(inputs.sample, role: role, input: "backup status sample")
            model.report.tmDest = .some(backingDestination)
            model.timeMachine.applyFixture(updatedAt: homeRef, backup: sample, action: .stopping)
        case .bkStarting:
            let backingDestination = try requireInput(inputs.backingDestination, role: role, input: "backing destination")
            model.report.tmDest = .some(backingDestination)
            model.timeMachine.applyFixture(updatedAt: homeRef, backup: nil, action: .starting)
        case .bkPreparing:
            let backingDestination = try requireInput(inputs.backingDestination, role: role, input: "backing destination")
            model.report.tmDest = .some(backingDestination)
            model.timeMachine.applyFixture(updatedAt: homeRef, backup: TMBackupProgress(running: true, stopping: false, phase: "PreparingSourceVolumes"), action: .idle)
        case .bkFindingChanges:
            let backingDestination = try requireInput(inputs.backingDestination, role: role, input: "backing destination")
            model.report.tmDest = .some(backingDestination)
            model.timeMachine.applyFixture(updatedAt: homeRef, backup: TMBackupProgress(running: true, stopping: false, phase: "FindingChanges", changedItems: 31_711, scanFraction: 0.53), action: .idle)
        case .bkStartFailed:
            model.report.tmDest = .some(backupDestination(last: homeRef - 9 * 86_400, mounted: true))
            model.timeMachine.applyFixture(updatedAt: homeRef, backup: nil, action: .failed(L.bkStartDidNotBegin))
        case .bkDeleteOne:
            model.report.tmDest = .some(backupDestination(last: homeRef - 50 * 60, mounted: true))
            model.report.snapshots = ["com.apple.TimeMachine.2026-01-15-090000.local"]
        case .bkUnread:
            model.report.tmDest = .some(backupDestination(last: homeRef - 50 * 60, mounted: true))
            model.report.snapshots = nil
        case .bkNetwork:
            model.report.tmDest = .some(try requireDestination(VisualFixture.edgeTMDestination(.network), role: role))
        case .bkUnknownKind:
            model.report.tmDest = .some(try requireDestination(VisualFixture.edgeTMDestination(.unknownKind), role: role))
        case .secMixed:
            model.report.security = VisualFixture.mixedSecurity
        case .bkClaudeStale:
            model.claudeBackup = .lastSuccess(homeRef - 4 * 86_400)
            model.claudeRun.applyFixture(job: model.claudeRun.job, attempt: .init(at: homeRef - 4 * 86_400, result: .ok, mount: "/Volumes/Backup SSD"), diskConnected: true, action: .idle)
        case .bkClaudeNone:
            model.claudeBackup = .noSuccessFound
            model.claudeRun.applyFixture(job: model.claudeRun.job, attempt: nil, diskConnected: nil, action: .idle)
        case .bkClaudeMissing:
            model.claudeBackup = nil
            model.claudeRun.applyFixture(job: model.claudeRun.job, attempt: nil, diskConnected: nil, action: .idle)
        case .bkClaudeUnreadable:
            model.claudeBackup = .unreadable
            model.claudeRun.applyFixture(job: model.claudeRun.job, attempt: nil, diskConnected: nil, action: .idle)
        case .bkClaudeFailedFresh:
            let failedAttempt = try requireInput(inputs.failedAttempt, role: role, input: "failed attempt")
            applyClaude(.lastSuccess(homeRef - 5 * 3600), failedAttempt,
                                        size: ClaudeBackupSize(snapshotBytes: 28_548_000_000, addedBytes: 467_000_000, totalBytes: 38_654_000_000))
        case .bkClaudeFailedStale:
            let failedAttempt = try requireInput(inputs.failedAttempt, role: role, input: "failed attempt")
            applyClaude(.lastSuccess(homeRef - 4 * 86_400), failedAttempt)
        case .bkClaudeRunning:
            applyClaude(.lastSuccess(homeRef - 5 * 3600), .init(at: homeRef - 7 * 60, result: .running, mount: bkMnt), progress: 0.62)
        case .bkClaudeInterrupted:
            applyClaude(.lastSuccess(homeRef - 5 * 3600), .init(at: homeRef - 4 * 3600, result: .interrupted, mount: bkMnt))
        case .bkClickStarting:
            let okAttempt = try requireInput(inputs.okAttempt, role: role, input: "successful attempt")
            applyClaude(.lastSuccess(homeRef - 7 * 3600), okAttempt, action: .starting)
        case .bkClickNoDisk:
            let okAttempt = try requireInput(inputs.okAttempt, role: role, input: "successful attempt")
            applyClaude(.lastSuccess(homeRef - 7 * 3600), okAttempt, disk: false, action: .diskNotConnected)
        case .bkClickAlreadyRunning:
            applyClaude(.lastSuccess(homeRef - 5 * 3600), .init(at: homeRef - 60, result: .running, mount: bkMnt), action: .alreadyRunning)
        case .bkClickNoResponse:
            let okAttempt = try requireInput(inputs.okAttempt, role: role, input: "successful attempt")
            applyClaude(.lastSuccess(homeRef - 7 * 3600), okAttempt, disk: nil, action: .noResponse)
        case .bkClickLaunchFailed:
            let okAttempt = try requireInput(inputs.okAttempt, role: role, input: "successful attempt")
            applyClaude(.lastSuccess(homeRef - 7 * 3600), okAttempt, action: .launchFailed)
        case .bkClaudeNoJob:
            applyClaude(.lastSuccess(homeRef - 5 * 3600), nil, job: false)
        case .bkWait:
            model.report.tmDest = nil
        case .sysNone:
            model.applyFixtureWakeHolders(user: [], system: [], sampled: true)
        case .sysWait:
            model.applyFixtureWakeHolders(user: [], system: [], sampled: false)
        case .sysChecked:
            let checked = try requireInput(inputs.checked, role: role, input: "checked time")
            model.startupItems.applyFixture(checkedAt: checked, removed: 0, checking: false, deleting: [], failure: nil)
        case .sysDeleting:
            let orphanPaths = try requireInput(inputs.orphanPaths, role: role, input: "startup orphan paths")
            let checked = try requireInput(inputs.checked, role: role, input: "checked time")
            model.startupItems.applyFixture(checkedAt: checked, removed: 0, checking: false, deleting: orphanPaths, failure: nil)
        case .sysRemoved:
            let autostart = try requireInput(inputs.autostart, role: role, input: "startup fixture")
            let checked = try requireInput(inputs.checked, role: role, input: "checked time")
            var a = autostart
            a.userAgents.removeAll(where: \.isOrphan)
            a.systemAgents.removeAll(where: \.isOrphan)
            model.report.autostart = a
            model.startupItems.applyFixture(checkedAt: checked, removed: 2, checking: false, deleting: [], failure: nil)
        case .sysFailError:
            try applyStartupFailure(.error("permission denied"))
        case .sysFailCancelled:
            try applyStartupFailure(.cancelled)
        case .sysFailTimedOut:
            try applyStartupFailure(.timedOut)
        case .sysBrewUpdating:
            model.brew.applyFixture(checkedAt: homeRef, upgrading: true, progress: nil, error: nil, notice: nil, stoppable: true)
        case .sysBrewOK:
            model.report.brewOutdated = []
            model.report.brewOutdatedDetail = []
        case .sysBrewNone:
            model.report.brewStatus = .notInstalled
        case .sysBrewCheckFailed:
            model.report.brewOutdated = nil
            model.report.brewOutdatedDetail = nil
        case .sysBrewUpgradeFailed:
            model.brew.applyFixture(checkedAt: homeRef, upgrading: false, progress: nil,
                                error: "Update failed: Error: node: checksum mismatch", notice: nil, stoppable: false)
        case .sysBrewStopped:
            model.report.brewOutdated = ["node", "python@3.13"]
            model.report.brewOutdatedDetail = Array((model.report.brewOutdatedDetail ?? []).dropFirst())
            model.brew.applyFixture(checkedAt: homeRef, upgrading: false, progress: nil, error: nil,
                                notice: "Upgrade stopped: 1 of 3 packages upgraded", stoppable: false)
        case .sysEnergyApplied:
            model.energy.applyFixture(.applied)
        case .sysEnergyCancelled:
            model.energy.applyFixture(.failed(.cancelled))
        case .sysEnergyTimedOut:
            model.energy.applyFixture(.failed(.timedOut))
        case .sysEnergyError:
            model.energy.applyFixture(.failed(.error("code 1")))
        case .sysBarStale:
            let checked = try requireInput(inputs.checked, role: role, input: "checked time")
            model.applyFixtureWakeHolders(user: [], system: [], sampled: true)
            model.startupItems.applyFixture(checkedAt: checked, removed: 0, checking: false, deleting: [], failure: nil)
        case .sysBarUpdating:
            model.applyFixtureWakeHolders(user: [], system: [], sampled: true)
            model.brew.applyFixture(checkedAt: homeRef, upgrading: true, progress: nil, error: nil, notice: nil, stoppable: true)
        case .sysBarApplyFailed:
            model.energy.applyFixture(.failed(.error("code 1")))
        case .sysBarClear:
            model.applyFixtureWakeHolders(user: [], system: [], sampled: true)
            model.report.brewOutdated = []
            model.report.brewOutdatedDetail = []
        case .sysBarNoneOutdated:
            model.applyFixtureWakeHolders(user: [], system: [], sampled: true)
        case .bkDeleteConfirm, .bkDeleteBusy, .bkDeleteSuccess, .bkDeletePartial, .bkDeleteFailure, .bkDeletePermission:
            return makeDelete(role, model: model, reference: homeRef)
        case .historyAll, .historyNoDays, .historyOneDay, .historyRestarted, .historyTwoDays, .history122,
             .historyUnreadable, .historyReading, .historyNoBattery, .historyGap, .historyShortSwap:
            let days = model.history.state.mac_history
            try validateHistorySource(count: days.count, role: role)
            applyHistory(role, to: model, days: days)
            if role == .historyUnreadable || role == .historyReading {
                model.history.useFixtureFilePath()
            }
        }
        return model
    }

    // States only. The control path creates these inside selected content.
    private static func makeDelete(_ role: Role, model: AppModel, reference: Date) -> AppModel {
        let failure = "Failed to delete local snapshot '2026-01-15-090000'"
        let state: SnapshotDeleteState
        switch role {
        case .bkDeleteConfirm: state = .idle
        case .bkDeleteBusy: state = .deleting
        case .bkDeleteSuccess: state = .finished(SnapshotDeleteResult(deleted: 3, failed: 0, failure: nil))
        case .bkDeletePartial: state = .finished(SnapshotDeleteResult(deleted: 1, failed: 2, failure: .tool(failure)))
        case .bkDeleteFailure: state = .finished(SnapshotDeleteResult(deleted: 0, failed: 3, failure: .tool(failure)))
        case .bkDeletePermission: state = .finished(SnapshotDeleteResult(deleted: 0, failed: 3, failure: .permission))
        default: preconditionFailure("not a backup deletion role: \(role)")
        }
        model.report.tmDest = .some(backupDestination(last: reference - 50 * 60, mounted: true))
        model.timeMachine.applyFixtureSnapshotDelete(confirm: role == .bkDeleteConfirm, state: state)
        return model
    }

    private static func applyHistory(_ role: Role, to model: AppModel, days: [MacHistoryEntry]) {
        let entries: [MacHistoryEntry]
        switch role {
        case .historyAll: entries = days
        case .historyNoDays, .historyUnreadable, .historyReading: entries = []
        case .historyOneDay, .historyRestarted: entries = Array(days.suffix(1))
        case .historyTwoDays: entries = Array(days.suffix(2))
        case .history122: entries = Array(days.suffix(122))
        case .historyNoBattery:
            entries = days.map { day in
                var entry = day
                entry.battery_pct = nil
                entry.cycles = nil
                return entry
            }
        case .historyGap:
            entries = Array(days.dropLast(30)) + Array(days.suffix(28))
        case .historyShortSwap:
            entries = days.enumerated().map { index, day in
                var entry = day
                if index < days.count - 4 { entry.swap = nil }
                return entry
            }
        default: preconditionFailure("not a History role: \(role)")
        }
        let backup = role == .historyRestarted ? "mac_check_state.json.unreadable-20260115-103000" : nil
        model.history.applyFixture(HistoryState(last_run: entries.last?.date, mac_history: entries, unreadable_backup: backup))
        model.fixtureNow = VisualFixture.referenceDate
        if role == .historyUnreadable || role == .historyReading {
            model.history.applyFixture(unreadable: true, refreshing: role == .historyReading)
        }
    }
}
