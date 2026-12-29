import Darwin
import SwiftUI
@testable import Moonport

@MainActor
enum SnapshotIPhone {
    enum Kind: Equatable {
        case tiles, tileHealth, menu, menuNarrow, notices, battery, history, historyRanges, historySparse
        case logs, logsActions, imports, identity, firmware, firmwareDownload, firmwareDownloadResume
        case firmwareNarrow, firmwareConfirm, dialogs
    }

    enum Role: String, Hashable {
        case tiles, tileHealth, menuAlex, menuSam, battery, history, historyRanges, logsArchive
        case logsLoading, logsDisconnected, logsEmpty, logsPending, actionsLiveLookup, actionsOpen
        case actionsCopyFailed, actionsConsoleFailed, actionsSaving, actionsPending, actionsArchive
        case actionsArchiveLookup, importCopying, importTrashFailed, importExtracting, importSuccess
        case importFailed, importCancelled, importWaiting, importCreating, importReady, importAmbiguous
        case importRequestFailed, importDisconnected, importDeleted, importDeleteFailed, importInterrupted
        case identityWide, identityNarrow, identityLoading, identityDisconnected, identityWaitingStorage
        case firmwareIdle, firmwareChecking, firmwareApple, firmwareBoth, firmwareLegacy, firmwareErrors
        case firmwareUnlisted, firmwareSam, firmwareNoIdentifier, downloadPreparing, downloadRunning
        case downloadPaused, downloadInterrupted, downloadVerifying, downloadFinished, downloadGone
        case downloadCancelled, downloadFailed, downloadBusySam, resumeRelaunched, resumeQuit
        case resumeOutdated, resumeRejected, resumeNoSpace, resumeSam, narrowBoth, narrowDownloading
        case confirm, confirmLow, confirmBlocked
    }

    enum FinishedSeed: String {
        case ordinary = "finished"
        case explicitGone = "finished-gone"

        @MainActor func apply(to model: IPSWModel) {
            model.applyVisualFixture(rawValue)
        }
    }

    struct Entry {
        let base: String
        let captureWidth: CGFloat
        let kind: Kind
        let roles: [Role]
        var cards: CardInputs = CardInputs()

        func name(in mode: String) -> String { "\(base)-\(mode)" }
    }

    struct CardInputs {
        enum Phones { case alex, sam, both, none }
        var phones: Phones = .alex
        var height: CGFloat?
        var asking: Bool?
        var hover: Int?
        var ranges: [IPhoneHistoryRange] = []
        var usesLongArchive = false
    }

    private static let entries = [
        Entry(base: "content-iphone-tiles", captureWidth: 1134, kind: .tiles,
              roles: [.tiles], cards: CardInputs(phones: .both)),
        Entry(base: "content-iphone-tile-health", captureWidth: 1134, kind: .tileHealth,
              roles: [.tileHealth], cards: CardInputs(phones: .sam)),
        Entry(base: "content-iphone-menu", captureWidth: 1134, kind: .menu,
              roles: [.menuAlex], cards: CardInputs(height: 760, asking: true)),
        Entry(base: "content-iphone-menu-narrow", captureWidth: 900, kind: .menuNarrow,
              roles: [.menuSam], cards: CardInputs(phones: .sam, height: 760)),
        Entry(base: "content-iphone-notices", captureWidth: 1134, kind: .notices,
              roles: [], cards: CardInputs(phones: .none)),
        Entry(base: "content-iphone-battery", captureWidth: 1134, kind: .battery,
              roles: [.battery]),
        Entry(base: "content-iphone-history", captureWidth: 1134, kind: .history,
              roles: [.history], cards: CardInputs(phones: .both, hover: 100)),
        Entry(base: "content-iphone-history-ranges", captureWidth: 1134, kind: .historyRanges,
              roles: [.historyRanges], cards: CardInputs(phones: .both, ranges: [.month, .quarter, .year])),
        Entry(base: "content-iphone-history-sparse", captureWidth: 1134, kind: .historySparse,
              roles: [], cards: CardInputs(phones: .none, ranges: [.month, .halfYear])),
        Entry(base: "content-iphone-logs", captureWidth: 1134, kind: .logs,
              roles: [.logsArchive, .logsLoading, .logsDisconnected, .logsEmpty, .logsPending]),
        Entry(base: "content-iphone-logs-actions", captureWidth: 1134, kind: .logsActions,
              roles: [.actionsLiveLookup, .actionsOpen, .actionsCopyFailed, .actionsConsoleFailed,
                      .actionsSaving, .actionsPending, .actionsArchive, .actionsArchiveLookup]),
        Entry(base: "content-iphone-import", captureWidth: 1134, kind: .imports,
              roles: [.importCopying, .importTrashFailed, .importExtracting, .importSuccess, .importFailed,
                      .importCancelled, .importWaiting, .importCreating, .importReady, .importAmbiguous,
                      .importRequestFailed, .importDisconnected, .importDeleted, .importDeleteFailed,
                      .importInterrupted], cards: CardInputs(usesLongArchive: true)),
        Entry(base: "content-iphone-identity", captureWidth: 1264, kind: .identity,
              roles: [.identityWide, .identityNarrow, .identityLoading, .identityDisconnected,
                      .identityWaitingStorage]),
        Entry(base: "content-iphone-firmware", captureWidth: 1134, kind: .firmware,
              roles: [.firmwareIdle, .firmwareChecking, .firmwareApple, .firmwareBoth, .firmwareLegacy,
                      .firmwareErrors, .firmwareUnlisted, .firmwareSam, .firmwareNoIdentifier],
              cards: CardInputs(phones: .both)),
        Entry(base: "content-iphone-firmware-download", captureWidth: 1134, kind: .firmwareDownload,
              roles: [.downloadPreparing, .downloadRunning, .downloadPaused, .downloadInterrupted,
                      .downloadVerifying, .downloadFinished, .downloadGone, .downloadCancelled,
                      .downloadFailed, .downloadBusySam], cards: CardInputs(phones: .both)),
        Entry(base: "content-iphone-firmware-download-resume", captureWidth: 1134, kind: .firmwareDownloadResume,
              roles: [.resumeRelaunched, .resumeQuit, .resumeOutdated, .resumeRejected, .resumeNoSpace, .resumeSam], cards: CardInputs(phones: .both)),
        Entry(base: "content-iphone-firmware-narrow", captureWidth: 760, kind: .firmwareNarrow,
              roles: [.narrowBoth, .narrowDownloading]),
        Entry(base: "content-iphone-firmware-confirm", captureWidth: 600, kind: .firmwareConfirm,
              roles: [.confirm, .confirmLow, .confirmBlocked], cards: CardInputs(phones: .none)),
        Entry(base: "content-iphone-dialogs", captureWidth: 460, kind: .dialogs,
              roles: [], cards: CardInputs(phones: .none, usesLongArchive: true))
    ]

    static func inventory(reversed: Bool = false) -> [Entry] {
        reversed ? Array(entries.reversed()) : entries
    }

    struct Controls {
        let alex: String
        let sam: String
        let longArchive: String
    }

    private static let archiveTitle = "sysdiagnose_2026.01.15_09-15-02+0300_iPhone-OS_iPhone_23E254.tar.gz"

    @MainActor
    private struct Context {
        let name: String
        let runOutput: URL
        let cards: CardInputs
        private let alexKey: String?
        private let samKey: String?
        private let archiveName: String?

        var alex: String { alexKey! }
        var sam: String { samKey! }
        var longArchive: String { archiveName! }

        init(_ entry: Entry, name: String, out: URL, controls: Controls?) {
            self.name = name
            runOutput = out
            cards = entry.cards
            if let controls {
                alexKey = controls.alex
                samKey = controls.sam
                archiveName = controls.longArchive
                return
            }
            alexKey = cards.phones == .alex || cards.phones == .both ? IPhoneModel.fixtureAlexKey : nil
            samKey = cards.phones == .sam || cards.phones == .both ? IPhoneModel.fixtureSamKey : nil
            archiveName = cards.usesLongArchive ? archiveTitle : nil
        }
    }

    struct FirmwareDependencies {
        let model: IPSWModel
        let downloader: StubDownloader
        let fetch: IPSWStubFetch
    }

    struct Seed {
        let role: Role
        let model: IPhoneModel
        let store: IPhoneStore
        let types: IPhoneLogTypeStore
        let firmware: FirmwareDependencies
        let namespace: URL
        let archiveRoot: URL
        let oldArchiveRoot: URL
    }

    struct Health {
        let worn: IPhoneDeviceRecord
        let edge: IPhoneDeviceRecord
        let estimate: IPhoneDeviceRecord
    }

    struct Sparse {
        let sparse: [BatteryPoint]
        let noHealth: [BatteryPoint]
        let single: [BatteryPoint]
    }

    struct LogFacts {
        let first: String
        let telegram: String
        let jetsam: String
        let sysd: String
        let pendingKey: String
    }

    struct Fixture {
        let name: String
        let entry: Entry
        var seeds: [Seed] = []
        var alexRecord: IPhoneDeviceRecord?
        var samRecord: IPhoneDeviceRecord?
        var snapshot: IPhoneSnapshot?
        var noBattery: IPhoneSnapshot?
        var estimate: IPhoneDeviceRecord?
        var tones: [IPhoneSnapshot] = []
        var health: Health?
        var sparse: Sparse?
        var logFacts: LogFacts?
        var archiveID: String?
        var confirms: [Role: IPSWConfirm] = [:]
    }

    @MainActor
    protocol Observer: AnyObject, Sendable {
        var reversesOrder: Bool { get }
        func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws
        func didSeed(_ seed: Seed)
        func didTweak(_ seed: Seed)
        func didProject(_ role: Role?)
        func didAcquire(_ archive: SnapshotIPhoneArchive)
        func didClose(_ archive: SnapshotIPhoneArchive)
        func didWatch(_ watch: FirmwareDependencies, probe: URL, displayed: URL, gone: Bool)
        func didPrepare(_ fixture: Fixture) throws
        func didBuild(_ fixture: Fixture)
        func didConsume(_ seed: Seed)
    }

    @TaskLocal static var observer: (any Observer)?

    private static var readiness: String? {
        SnapshotFixtureReadiness.current
    }

    private static var guardedOutput: URL? {
        guard ProcessInfo.processInfo.environment["MACDASH_SNAPSHOTS"]?.hasPrefix("/") == true else { return nil }
        return SnapshotEnv.outDir
    }

    static func makeControls() -> Controls? {
        guard readiness == nil || readiness == "legacy" else { return nil }
        return Controls(alex: IPhoneModel.fixtureAlexKey, sam: IPhoneModel.fixtureSamKey, longArchive: archiveTitle)
    }

    static func render(in run: SnapshotRun, mode: String, controls: Controls?,
                       exclusiveOutput: URL? = SnapshotIPhone.guardedOutput) throws -> SnapshotIPhoneArchive? {
        let reversed = readiness == "candidate" && observer?.reversesOrder == true
        var archive: SnapshotIPhoneArchive?
        var returned = false
        defer { if !returned { archive?.closeOnExit() } }
        for entry in inventory(reversed: reversed) {
            let controlSparse = controls != nil && entry.kind == .historySparse ? makeSparse() : nil
            if let controls, entry.kind == .imports {
                let owner = SnapshotIPhoneArchive(state: entry.name(in: mode), alex: controls.alex,
                                                  kept: IPhoneModel.fixtureAlexKeptArchive)
                do {
                    try owner.acquire(in: run, exclusiveOutput: exclusiveOutput)
                    try verifyResolver(owner, alex: controls.alex)
                } catch {
                    try owner.handleControl(owner.closeProblems(), setup: error, in: run)
                }
                archive = owner
            }
            try dispatch(entry, in: run, mode: mode, controls: controls, controlArchive: archive,
                         controlSparse: controlSparse, exclusiveOutput: exclusiveOutput)
        }
        returned = true
        return archive
    }

    static func closeControl(_ archive: SnapshotIPhoneArchive?, in run: SnapshotRun) throws {
        guard let archive else { return }
        try archive.handleControl(archive.closeProblems(), in: run)
    }

    static func dispatch(_ entry: Entry, in run: SnapshotRun, mode: String, controls: Controls?,
                         controlArchive: SnapshotIPhoneArchive? = nil, controlSparse: Sparse? = nil,
                         exclusiveOutput: URL? = SnapshotIPhone.guardedOutput) throws {
        let name = entry.name(in: mode)
        let observer = readiness == "candidate" ? Self.observer : nil
        @MainActor final class ArchiveState {
            var archive: SnapshotIPhoneArchive?
            var disposal = SnapshotIPhoneArchive.Problems()
        }
        let state = ArchiveState()
        @MainActor func snap<Body: View>(_ body: @MainActor @Sendable (Inputs) -> Body) {
            run.snap(entry.base, mode, width: entry.captureWidth, control: { nil }, prepare: { cleanup -> Inputs? in
                try observer?.willPrepare(name, cleanup: cleanup)
                let context = Context(entry, name: name, out: run.out, controls: nil)
                if entry.kind == .imports {
                    let archive: SnapshotIPhoneArchive
                    if let scope = SnapshotFamilyScope.current {
                        archive = try scope.evidence.makeArchive(state: name, alex: context.alex,
                            kept: IPhoneModel.fixtureAlexKeptArchive, scope: scope)
                    } else {
                        archive = SnapshotIPhoneArchive(state: name, alex: context.alex,
                                                       kept: IPhoneModel.fixtureAlexKeptArchive)
                    }
                    state.archive = archive
                    cleanup.register {
                        let rollback = archive.closeProblems()
                        state.disposal.collect { throw rollback }
                        observer?.didClose(archive)
                    }
                    do {
                        try archive.acquire(in: run, exclusiveOutput: exclusiveOutput)
                    } catch let batch as SnapshotIPhoneArchive.Problems {
                        guard let first = batch.first else { throw batch }
                        for error in batch.errors.dropFirst() { state.disposal.collect { throw error } }
                        throw first
                    }
                    try verifyResolver(archive, alex: context.alex)
                    observer?.didAcquire(archive)
                    try SnapshotFamilyScope.current?.requireArchiveWitness()
                }
                let fixture = try prepare(entry, context: context, archive: state.archive, observer: observer)
                try observer?.didPrepare(fixture)
                return Inputs(context: context, fixture: fixture, observer: observer)
            }) { prepared in
                let _ = prepared?.fixture.map { observer?.didBuild($0) }
                body(prepared ?? Inputs(context: Context(entry, name: name, out: run.out, controls: controls),
                                        controlArchive: controlArchive, controlSparse: controlSparse))
            }
        }

        switch entry.kind {
        case .tiles: snap(tiles)
        case .tileHealth: snap(tileHealth)
        case .menu: snap(menu)
        case .menuNarrow: snap(menuNarrow)
        case .notices: snap(notices)
        case .battery: snap(battery)
        case .history: snap(history)
        case .historyRanges: snap(historyRanges)
        case .historySparse: snap(historySparse)
        case .logs: snap(logs)
        case .logsActions: snap(logsActions)
        case .imports: snap(importCards)
        case .identity: snap(identity)
        case .firmware: snap(firmware)
        case .firmwareDownload: snap(firmwareDownload)
        case .firmwareDownloadResume: snap(firmwareDownloadResume)
        case .firmwareNarrow: snap(firmwareNarrow)
        case .firmwareConfirm: snap(firmwareConfirm)
        case .dialogs: snap(dialogs)
        }
        try state.archive?.handleCandidateClose(state.disposal, in: run)
    }

    private static func prepare(_ entry: Entry, context: Context, archive: SnapshotIPhoneArchive?,
                                observer: (any Observer)?) throws -> Fixture {
        let name = context.name
        var fixture = Fixture(name: name, entry: entry)
        if entry.kind == .historySparse {
            fixture.sparse = makeSparse()
            observer?.didProject(nil)
        }
        for role in entry.roles {
            let seed = try makeSeed(role, context: context, archive: archive, pendingKey: fixture.logFacts?.pendingKey,
                                    candidate: true, observer: observer)
            try verifyInputs(seed, entry: entry, context: context)
            fixture.seeds.append(seed)
            let model = seed.model
            switch role {
            case .tiles:
                fixture.alexRecord = try record(model, key: context.alex, name, role)
                fixture.snapshot = try snapshot(model, key: context.alex, name, role)
                fixture.samRecord = try record(model, key: context.sam, name, role)
            case .tileHealth:
                fixture.health = makeHealth(try record(model, key: context.sam, name, role))
            case .battery:
                let record = try record(model, key: context.alex, name, role)
                let snapshot = try snapshot(model, key: context.alex, name, role)
                fixture.alexRecord = record
                fixture.snapshot = snapshot
                fixture.noBattery = withoutBattery(snapshot)
                fixture.estimate = estimate(record)
                fixture.tones = try tones.indices.map { try tone(snapshot, index: $0, name, role) }
            case .history, .historyRanges:
                fixture.alexRecord = try record(model, key: context.alex, name, role)
                fixture.samRecord = try record(model, key: context.sam, name, role)
            case .actionsLiveLookup:
                fixture.logFacts = try logFacts(model, key: context.alex, name)
            case .actionsArchiveLookup:
                fixture.archiveID = try archiveID(model, key: context.alex, name)
            case .confirm, .confirmLow, .confirmBlocked:
                fixture.confirms[role] = try confirmation(model, name, role)
            default:
                continue
            }
            observer?.didProject(role)
        }
        return fixture
    }

    private static func verifyInputs(_ seed: Seed, entry: Entry, context: Context) throws {
        let role = seed.role
        switch role {
        case .tiles, .tileHealth, .battery, .history, .historyRanges,
             .actionsLiveLookup, .actionsArchiveLookup, .confirm, .confirmLow, .confirmBlocked:
            // These inputs are validated where their typed projections are prepared.
            break
        case .menuSam, .firmwareSam, .downloadBusySam, .resumeSam:
            _ = try record(seed.model, key: context.sam, context.name, role)
        default:
            _ = try record(seed.model, key: context.alex, context.name, role)
        }
        switch role {
        case .firmwareLegacy, .firmwareNoIdentifier, .narrowBoth, .narrowDownloading:
            _ = try snapshot(seed.model, key: context.alex, context.name, role)
        default:
            break
        }
        if entry.kind == .firmwareDownload || entry.kind == .firmwareDownloadResume {
            _ = try required(seed.model.ipsw.download, context.name, role, "download")
        }
    }

    private static func required<T>(_ value: T?, _ name: String, _ role: Role, _ input: String) throws -> T {
        guard let value else {
            throw WindowCaptureError(description: "\(name): missing \(input) for iPhone role \(role.rawValue)")
        }
        return value
    }

    private static func record(_ model: IPhoneModel, key: String, _ name: String, _ role: Role) throws -> IPhoneDeviceRecord {
        try required(model.devices.first { $0.id == key }, name, role, "device record \(key)")
    }

    private static func snapshot(_ model: IPhoneModel, key: String, _ name: String, _ role: Role) throws -> IPhoneSnapshot {
        try required(model.lastSnapshot[key], name, role, "snapshot \(key)")
    }

    static func firmwareDependencies(in namespace: URL, watch: Bool = false) -> FirmwareDependencies {
        let downloader = StubDownloader()
        let fetch = IPSWStubFetch { _ in (Data(), 500, [:]) }
        let model = IPSWModel(sources: fetch.sources, downloader: downloader,
                              downloadsDir: { namespace.appendingPathComponent("Downloads", isDirectory: true) },
                              now: { VisualFixture.referenceDate }, lowSpacePercent: { 20 },
                              volumeInfo: { _ in (200_000_000_000, 245_000_000_000) }, networkAllowed: watch)
        return FirmwareDependencies(model: model, downloader: downloader, fetch: fetch)
    }

    static func translateFinished(_ offline: IPSWModel, probe: URL, state: String, observer: (any Observer)? = nil) throws {
        guard let download = offline.download, case .finished(let display, let verified) = download.phase else {
            throw WindowCaptureError(description: "\(state): missing finished download for iPhone role downloadFinished")
        }
        let watch = firmwareDependencies(in: probe.deletingLastPathComponent(), watch: true)
        watch.model.download = (download.build, .finished(probe, verified: verified))
        let gone = watch.model.fileIsGone(probe)
        watch.model.download = nil
        offline.goneFile = gone ? display : nil
        observer?.didWatch(watch, probe: probe, displayed: display, gone: gone)
    }

    private static func makeSeed(_ role: Role, context: Context, archive: SnapshotIPhoneArchive?, pendingKey: String? = nil,
                                 candidate: Bool = false, observer: (any Observer)? = nil) throws -> Seed {
        let namespace = context.runOutput.appendingPathComponent("iphone-\(UUID().uuidString)", isDirectory: true)
        var info = stat()
        guard lstat(namespace.path, &info) == -1, errno == ENOENT else {
            throw WindowCaptureError(description: "\(context.name): unused namespace unproved for \(role.rawValue) at \(namespace.path)")
        }
        let old = namespace.appendingPathComponent("Old", isDirectory: true)
        let current: URL
        switch role {
        case .importCopying, .importTrashFailed:
            current = try required(archive?.root, context.name, role, "owned archive")
        default:
            current = namespace.appendingPathComponent("Current", isDirectory: true)
        }
        let store = IPhoneStore(url: namespace.appendingPathComponent("iphones.json"))
        let types = IPhoneLogTypeStore(url: namespace.appendingPathComponent(IPhoneLogTypeStore.fileName))
        let firmware = firmwareDependencies(in: namespace)
        let model = IPhoneModel(store: store, archiveRoot: current, oldDefaultArchiveRoot: old,
                                logTypeStore: types, ipsw: firmware.model)
        let seed = Seed(role: role, model: model, store: store, types: types, firmware: firmware,
                        namespace: namespace, archiveRoot: current, oldArchiveRoot: old)
        model.setPaused(true)
        model.applyVisualFixture()
        observer?.didSeed(seed)
        try tweak(model, role: role, context: context, pendingKey: pendingKey)
        if role == .downloadFinished {
            let probe = namespace.appendingPathComponent("finished.ipsw")
            try translateFinished(model.ipsw, probe: probe, state: context.name, observer: observer)
        }
        if candidate, let archive, role == .importCopying || role == .importTrashFailed {
            let key = context.alex
            let kept = IPhoneModel.fixtureAlexKeptArchive
            guard model.keptArchiveURL(deviceKey: key, name: kept) == archive.file else {
                throw WindowCaptureError(description: "\(context.name): kept archive resolver did not return \(archive.file.path) for \(role.rawValue)")
            }
        }
        observer?.didTweak(seed)
        return seed
    }

    private static func verifyResolver(_ archive: SnapshotIPhoneArchive, alex: String) throws {
        let old = archive.root.appendingPathComponent("unused", isDirectory: true)
        let resolved = IPhoneModel.resolveKeptArchive(archiveRoot: archive.root, oldDefaultRoot: old,
                                                     legacyRoot: old, deviceKey: alex, name: IPhoneModel.fixtureAlexKeptArchive)
        guard resolved == archive.file else {
            throw SnapshotIPhoneArchive.Failure(operation: "resolve kept archive", path: archive.file,
                                                condition: "fixture file was not visible")
        }
    }

    private static func tweak(_ m: IPhoneModel, role: Role, context: Context, pendingKey: String?) throws {
        let state = context.name
        switch role {
        case .logsLoading:
            let alex = context.alex
            m.logs[alex] = nil
            _ = m.logsLoading.begin(alex, handle: IPhoneHandle(raw: 1))
        case .logsDisconnected:
            let alex = context.alex
            m.logs[alex] = nil
            m.connected[alex] = nil
            m.archiveLogs = [:]
        case .logsEmpty:
            let alex = context.alex
            m.logs[alex] = []
            m.archiveLogs = [:]
        case .logsPending:
            let alex = context.alex
            m.archiveLogs = [:]
            m.logs[alex] = try required(m.logs[alex], state, role, "Alex log entries").map { e in
                e.category == .other || e.category == .jetsam
                    ? IPhoneLogEntry(path: e.path, size: e.size, modified: e.modified, bugType: nil, category: .pending, source: .live)
                    : e
            }
        case .actionsPending:
            let alex = context.alex
            let pendingKey = try required(pendingKey, state, role, "pending log ID")
            m.logs[alex] = try required(m.logs[alex], state, role, "Alex log entries").map { e in
                e.id == pendingKey ? IPhoneCrashLog.pendingEntry(path: e.path, size: e.size, modified: e.modified) : e
            }
        case .importCopying:
            let alex = context.alex
            m.sysdiagnoseRequest[alex] = nil
            m.phoneCleanup[alex] = nil
            // A second kept name with no file: must stay hidden.
            let index = try required(m.devices.firstIndex { $0.id == alex }, state, role, "Alex record index")
            m.devices[index].keptArchives.append("sysdiagnose_missing_file.tar.gz")
            m.importing[alex] = .copying(done: 125_000_000, total: 298_000_000)
        case .importTrashFailed:
            let alex = context.alex
            let keptName = IPhoneModel.fixtureAlexKeptArchive
            m.sysdiagnoseRequest[alex] = nil
            m.phoneCleanup[alex] = nil
            m.keptTrashFailed[alex] = keptName
        case .importExtracting:
            let alex = context.alex
            m.sysdiagnoseRequest[alex] = nil
            m.phoneCleanup[alex] = nil
            m.importing[alex] = .extracting
        case .importSuccess:
            let alex = context.alex
            let longArchive = context.longArchive
            m.sysdiagnoseRequest[alex] = nil
            m.phoneCleanup[alex] = nil
            m.importResult[alex] = .success((name: longArchive, summary: ImportSummary(
                batteryPoints: 12, skippedRows: 0, logFiles: 37,
                keptPath: URL(fileURLWithPath: "/tmp/kept.tar.gz"))))
        case .importFailed:
            let alex = context.alex
            m.sysdiagnoseRequest[alex] = nil
            m.phoneCleanup[alex] = nil
            m.importResult[alex] = .failure(.tarFailed(.exitCode(1)))
        case .importCancelled:
            let alex = context.alex
            m.sysdiagnoseRequest[alex] = nil
            m.phoneCleanup[alex] = nil
            m.importResult[alex] = .failure(.cancelled)
        case .importWaiting:
            let alex = context.alex
            m.sysdiagnoseRequest[alex] = .waiting
            m.phoneCleanup[alex] = nil
        case .importCreating:
            let alex = context.alex
            m.sysdiagnoseRequest[alex] = .creating
            m.phoneCleanup[alex] = nil
        case .importReady:
            let alex = context.alex
            let longArchive = context.longArchive
            m.sysdiagnoseRequest[alex] = .ready(OwnSysdiagnose(
                name: longArchive, size: 298_000_000, requestID: UUID(), requestedAt: VisualFixture.referenceDate))
            m.phoneCleanup[alex] = nil
        case .importAmbiguous:
            let alex = context.alex
            m.sysdiagnoseRequest[alex] = .ambiguous
            m.phoneCleanup[alex] = nil
        case .importRequestFailed:
            let alex = context.alex
            m.sysdiagnoseRequest[alex] = .failed
            m.phoneCleanup[alex] = nil
        case .importDisconnected:
            let alex = context.alex
            m.sysdiagnoseRequest[alex] = .waiting
            m.phoneCleanup[alex] = nil
            m.connected[alex] = nil
        case .importDeleted:
            let alex = context.alex
            let longArchive = context.longArchive
            m.sysdiagnoseRequest[alex] = nil
            m.importResult[alex] = .success((name: longArchive, summary: ImportSummary(
                batteryPoints: 12, skippedRows: 0, logFiles: 37,
                keptPath: URL(fileURLWithPath: "/tmp/kept.tar.gz"))))
            m.phoneCleanup[alex] = .deleted
        case .importDeleteFailed:
            let alex = context.alex
            let longArchive = context.longArchive
            m.sysdiagnoseRequest[alex] = nil
            m.importResult[alex] = .success((name: longArchive, summary: ImportSummary(
                batteryPoints: 12, skippedRows: 0, logFiles: 37,
                keptPath: URL(fileURLWithPath: "/tmp/kept.tar.gz"))))
            m.phoneCleanup[alex] = .failed(7)
        case .importInterrupted:
            let alex = context.alex
            m.sysdiagnoseRequest[alex] = nil
            m.phoneCleanup[alex] = nil
            m.importResult[alex] = .failure(.interrupted)
        case .identityLoading:
            let alex = context.alex
            m.identity[alex] = nil
            _ = m.identityLoading.begin(alex, handle: IPhoneHandle(raw: 1))
        case .identityDisconnected:
            let alex = context.alex
            m.identity[alex] = nil
            m.connected[alex] = nil
        case .identityWaitingStorage:
            let alex = context.alex
            m.storage[alex] = .waiting
        case .firmwareIdle:
            m.ipsw.applyVisualFixture("idle")
        case .firmwareChecking:
            m.ipsw.applyVisualFixture("checking")
        case .firmwareApple:
            m.ipsw.applyVisualFixture("apple")
        case .firmwareBoth:
            m.ipsw.applyVisualFixture("both")
        case .firmwareLegacy:
            m.seedLegacyFixturePhone()
            m.ipsw.applyVisualFixture("legacy")
        case .firmwareErrors:
            m.ipsw.applyVisualFixture("errors")
        case .firmwareUnlisted:
            m.ipsw.applyVisualFixture("unlisted")
        case .firmwareSam:
            m.ipsw.applyVisualFixture("apple")
        case .firmwareNoIdentifier:
            let alex = context.alex
            let index = try required(m.devices.firstIndex { $0.id == alex }, state, role, "Alex record index")
            m.devices[index].productType = nil
            m.lastSnapshot[alex]?.productType = nil
            m.ipsw.applyVisualFixture("idle")
        case .downloadPreparing:
            m.ipsw.applyVisualFixture("preparing")
        case .downloadRunning:
            m.ipsw.applyVisualFixture("downloading")
        case .downloadPaused:
            m.ipsw.applyVisualFixture("paused")
        case .downloadInterrupted:
            m.ipsw.applyVisualFixture("interrupted")
        case .downloadVerifying:
            m.ipsw.applyVisualFixture("verifying")
        case .downloadFinished:
            FinishedSeed.ordinary.apply(to: m.ipsw)
        case .downloadGone:
            FinishedSeed.explicitGone.apply(to: m.ipsw)
        case .downloadCancelled:
            m.ipsw.applyVisualFixture("cancelled")
        case .downloadFailed:
            m.ipsw.applyVisualFixture("failed")
        case .downloadBusySam:
            m.ipsw.applyVisualFixture("downloading")
        case .resumeRelaunched:
            m.ipsw.applyVisualFixture("relaunched")
        case .resumeQuit:
            m.ipsw.applyVisualFixture("quit-interrupted")
        case .resumeOutdated:
            m.ipsw.applyVisualFixture("outdated")
        case .resumeRejected:
            m.ipsw.applyVisualFixture("rejected")
        case .resumeNoSpace:
            m.ipsw.applyVisualFixture("resume-nospace")
        case .resumeSam:
            let sam = context.sam
            let index = try required(m.devices.firstIndex { $0.id == sam }, state, role, "Sam record index")
            m.devices[index].productType = "iPhone18,2"
            m.ipsw.applyVisualFixture("relaunched")
        case .narrowBoth:
            let alex = context.alex
            m.ipsw.applyVisualFixture("both")
            try realLength(m, alex: alex, state: state, role: role)
        case .narrowDownloading:
            let alex = context.alex
            m.ipsw.applyVisualFixture("downloading")
            try realLength(m, alex: alex, state: state, role: role)
            let d = try required(m.ipsw.download, state, role, "download")
            var b = d.build
            b.version = "27.2.1"
            b.buildID = "24B156"
            m.ipsw.download = (b, .downloading(written: 2_100_000_000, total: 13_200_000_000))
        case .confirm:
            m.ipsw.applyVisualFixture("confirm")
        case .confirmLow:
            m.ipsw.applyVisualFixture("confirm-low")
        case .confirmBlocked:
            m.ipsw.applyVisualFixture("confirm-blocked")
        default:
            break
        }
    }

    private static func realLength(_ m: IPhoneModel, alex: String, state: String, role: Role) throws {
        let pt = "iPhone18,2"
        let url = URL(string: "https://updates.cdn-apple.com/fixture/iPhone18,2_27.2.1_24B156_Restore.ipsw")!
        let day = VisualFixture.referenceDate.addingTimeInterval(-86_400 * 66)
        let me = IPSWFirmware(source: .ipswMe, identifier: pt, version: "27.2.1", buildID: "24B156",
                              sha256: String(repeating: "b", count: 64), sha1: String(repeating: "a", count: 40),
                              fileSize: 13_200_000_000, url: url, releaseDate: day, signed: true)
        m.ipsw.apple[pt] = .loaded(IPSWAppleTarget(identifier: pt, firmware: IPSWFirmware(
            source: .apple, identifier: pt, version: "27.2.1", buildID: "24B156", sha256: nil,
            sha1: String(repeating: "a", count: 40), fileSize: nil, url: url, releaseDate: nil, signed: nil)),
            fetchedAt: VisualFixture.referenceDate)
        m.ipsw.ipswMe[pt] = .loaded(IPSWThirdParty(name: "iPhone 17 Pro Max", identifier: pt, firmwares: [me]),
                                    fetchedAt: VisualFixture.referenceDate)
        m.devices[try required(m.devices.firstIndex { $0.id == alex }, state, role, "Alex record index")].osVersion = "27.2.1"
        m.lastSnapshot[alex]?.osVersion = "27.2.1"
        m.lastSnapshot[alex]?.build = "24B156"
    }

    private static func makeHealth(_ samRecord: IPhoneDeviceRecord) -> Health {
        var worn = samRecord
        worn.battery = worn.battery.map { var p = $0; p.healthPercent = 76; return p }
        var edge = samRecord
        edge.battery = edge.battery.map { var p = $0; p.healthPercent = 80; return p }
        var estimate = samRecord
        estimate.battery = estimate.battery.map { var p = $0; p.source = "live"; return p }
        return Health(worn: worn, edge: edge, estimate: estimate)
    }

    private static func withoutBattery(_ snapshot: IPhoneSnapshot) -> IPhoneSnapshot {
        var value = snapshot
        value.battery = nil
        return value
    }

    private static func estimate(_ record: IPhoneDeviceRecord) -> IPhoneDeviceRecord {
        var value = record
        value.battery = value.battery.map { var p = $0; p.source = "live"; return p }
        value.batteryManufacture = nil
        return value
    }

    private static let tones: [(percent: Int, external: Bool, temp: Double, cycles: Int, productType: String)] = [
        (64, false, 30.1, 412, "iPhone16,2"),
        (18, false, 41.0, 850, "iPhone18,2"),
        (9, false, 46.0, 1000, "iPhone18,2"),
    ]

    private static func tone(_ snapshot: IPhoneSnapshot, index: Int, _ name: String, _ role: Role) throws -> IPhoneSnapshot {
        let input = tones[index]
        var value = snapshot
        var battery = try required(value.battery, name, role, "battery detail")
        value.productType = input.productType
        battery.percent = input.percent
        battery.externalConnected = input.external
        battery.isCharging = input.external
        battery.temperatureC = input.temp
        battery.cycleCount = input.cycles
        value.battery = battery
        return value
    }

    private static func makeSparse() -> Sparse {
        func pt(_ day: String, _ h: Int?, _ c: Int, _ src: String) -> BatteryPoint {
            BatteryPoint(day: day, cycles: c, healthPercent: h, maxCapacityMAh: nil, designCapacityMAh: 5030, source: src)
        }
        let sparse = [pt("2025-06-02", 100, 40, "import"), pt("2025-09-14", 99, 120, "import"), pt("2026-01-15", 98, 269, "live")]
        let noHealth = [pt("2026-01-13", nil, 260, "live"), pt("2026-01-15", nil, 269, "live")]
        let single = [pt("2026-01-15", 98, 269, "live")]
        return Sparse(sparse: sparse, noHealth: noHealth, single: single)
    }

    private static func logFacts(_ model: IPhoneModel, key: String, _ name: String) throws -> LogFacts {
        let role = Role.actionsLiveLookup
        let logs = try required(model.logs[key], name, role, "Alex log entries")
        let first = try required(IPhoneData.grouped(logs).first { $0.0 == .appCrash }?.1.first?.id, name, role, "first app crash ID")
        let telegram = try required(logs.first { $0.path.hasPrefix("/ExcUserFault_Telegram-") }?.id, name, role, "Telegram log ID")
        let jetsam = try required(logs.first { $0.path.hasPrefix("/JetsamEvent-") }?.id, name, role, "Jetsam log ID")
        let sysd = try required(logs.first { $0.path.hasSuffix(".tar.gz") }?.id, name, role, "sysdiagnose log ID")
        let pendingKey = try required(IPhoneData.grouped(logs).first { $0.0 == .diskWrites }?.1.first?.id, name, role, "first disk writes ID")
        return LogFacts(first: first, telegram: telegram, jetsam: jetsam, sysd: sysd, pendingKey: pendingKey)
    }

    private static func archiveID(_ model: IPhoneModel, key: String, _ name: String) throws -> String {
        try required(model.archiveLogs[key]?.first?.id, name, .actionsArchiveLookup, "first archive log ID")
    }

    private static func confirmation(_ model: IPhoneModel, _ name: String, _ role: Role) throws -> IPSWConfirm {
        guard case .ready(let facts)? = model.ipsw.confirm else {
            throw WindowCaptureError(description: "\(name): missing ready confirmation for iPhone role \(role.rawValue)")
        }
        return facts
    }

    /// Candidate builders consume the prepared inputs. Controls evaluate at the original call sites.
    @MainActor
    private struct Inputs {
        let context: Context
        var fixture: Fixture?
        var observer: (any Observer)?
        var controlArchive: SnapshotIPhoneArchive?
        var controlSparse: Sparse?

        var alex: String { context.alex }
        var sam: String { context.sam }
        var longArchive: String { context.longArchive }
        var cards: CardInputs { context.cards }

        func phone(_ role: Role, pendingKey: String? = nil) -> IPhoneModel {
            if let fixture {
                let seed = fixture.seeds.first { $0.role == role }!
                observer?.didConsume(seed)
                return seed.model
            }
            return try! makeSeed(role, context: context, archive: controlArchive, pendingKey: pendingKey).model
        }

        func record(_ model: IPhoneModel, key: String, role: Role) -> IPhoneDeviceRecord {
            if let fixture { return (key == alex ? fixture.alexRecord : fixture.samRecord)! }
            return model.devices.first { $0.id == key }!
        }

        func batteryRecord(_ model: IPhoneModel) -> IPhoneDeviceRecord? {
            if let fixture { return fixture.alexRecord }
            return model.devices.first { $0.id == alex }
        }

        func snapshot(_ model: IPhoneModel) -> IPhoneSnapshot? {
            if let fixture { return fixture.snapshot }
            return model.lastSnapshot[alex]
        }

        func noBattery(_ snapshot: IPhoneSnapshot) -> IPhoneSnapshot {
            fixture?.noBattery ?? withoutBattery(snapshot)
        }

        func estimate(_ record: IPhoneDeviceRecord?) -> IPhoneDeviceRecord? {
            if let fixture { return fixture.estimate }
            return record.map(SnapshotIPhone.estimate)
        }

        func tone(_ snapshot: IPhoneSnapshot, index: Int) -> IPhoneSnapshot {
            if let fixture { return fixture.tones[index] }
            return try! SnapshotIPhone.tone(snapshot, index: index, context.name, .battery)
        }

        func health() -> Health {
            if let fixture { return fixture.health! }
            return makeHealth(phone(.tileHealth).devices.first { $0.id == sam }!)
        }

        func sparse() -> Sparse {
            (fixture?.sparse ?? controlSparse)!
        }

        func logFacts() -> LogFacts {
            if let fixture { return fixture.logFacts! }
            return try! SnapshotIPhone.logFacts(phone(.actionsLiveLookup), key: alex, context.name)
        }

        func archiveID() -> String {
            if let fixture { return fixture.archiveID! }
            return try! SnapshotIPhone.archiveID(phone(.actionsArchiveLookup), key: alex, context.name)
        }

        func confirm(_ role: Role) -> IPSWConfirm {
            if let fixture { return fixture.confirms[role]! }
            return try! confirmation(phone(role), context.name, role)
        }
    }

    @ViewBuilder
    private static func tiles(_ input: Inputs) -> some View {
        let ip = input.phone(.tiles)
        let alexRecord = input.record(ip, key: input.alex, role: .tiles)
        HarnessSection(label: "iPhone tiles: reading / needs trust / read failed / pending") {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16), count: 3), spacing: 16) {
                IPhoneTileView(record: SnapshotIPhoneArguments.pass("record", alexRecord), status: .reading, snapshot: SnapshotIPhoneArguments.pass("snapshot", IPhoneSnapshot?.none), storage: nil) {}
                IPhoneTileView(record: SnapshotIPhoneArguments.pass("record", alexRecord), status: .needsTrust, snapshot: SnapshotIPhoneArguments.pass("snapshot", IPhoneSnapshot?.none), storage: nil) {}
                IPhoneTileView(record: SnapshotIPhoneArguments.pass("record", alexRecord), status: .readFailed(L.iphoneStatusFailed),
                               snapshot: SnapshotIPhoneArguments.pass("snapshot", IPhoneSnapshot?.none), storage: nil) {}
                IPhonePendingTileView(status: .needsTrust) {}
                IPhonePendingTileView(status: .readFailed(L.iphoneStatusFailed)) {}
            }
        }
        HarnessSection(label: "iPhone tiles over Wi-Fi: connected / read failed / pending read failed") {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16), count: 3), spacing: 16) {
                IPhoneTileView(record: SnapshotIPhoneArguments.pass("record", alexRecord), status: .connected, link: .wifi,
                               snapshot: SnapshotIPhoneArguments.pass("snapshot", input.snapshot(ip)), storage: nil) {}
                IPhoneTileView(record: SnapshotIPhoneArguments.pass("record", alexRecord), status: .readFailed(L.iphoneStatusFailed), link: .wifi,
                               snapshot: SnapshotIPhoneArguments.pass("snapshot", IPhoneSnapshot?.none), storage: nil) {}
                IPhonePendingTileView(status: .readFailed(L.iphoneStatusFailed), link: .wifi) {}
            }
        }
        HarnessSection(label: "Wi-Fi stall note: idle / restarting") {
            VStack(alignment: .leading, spacing: 16) {
                IPhoneWifiStallNote(restarting: false, disabled: false, onRestart: {}).frame(width: 1000)
                IPhoneWifiStallNote(restarting: true, disabled: true, onRestart: {}).frame(width: 1000)
            }
        }
        HarnessSection(label: "iPhone tiles: actions button (connected, remembered)") {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16), count: 3), spacing: 16) {
                IPhoneTileView(record: SnapshotIPhoneArguments.pass("record", alexRecord), status: .connected, snapshot: SnapshotIPhoneArguments.pass("snapshot", input.snapshot(ip)),
                               storage: nil, onMenu: { _ in }) {}
                IPhoneTileView(record: SnapshotIPhoneArguments.pass("record", input.record(ip, key: input.sam, role: .tiles)), status: .remembered,
                               snapshot: SnapshotIPhoneArguments.pass("snapshot", IPhoneSnapshot?.none), storage: nil, onMenu: { _ in }) {}
            }
        }
        // IPhoneModeView.content is private; the hint it shows above the tiles when stored devices exist
        // and no phone is attached is rendered directly.
        HarnessSection(label: "Stored devices, no phone attached: unlock-first hint") {
            IPhoneUnlockFirstHint(alignment: .leading)
        }
    }

    @ViewBuilder
    private static func tileHealth(_ input: Inputs) -> some View {
        let health = input.health()
        HarnessSection(label: "iPhone tile health bar: 76 % amber / 80 % muted / no import «≈» (remembered)") {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16), count: 3), spacing: 16) {
                IPhoneTileView(record: SnapshotIPhoneArguments.pass("record", health.worn), status: .remembered, snapshot: SnapshotIPhoneArguments.pass("snapshot", IPhoneSnapshot?.none), storage: nil) {}
                IPhoneTileView(record: SnapshotIPhoneArguments.pass("record", health.edge), status: .remembered, snapshot: SnapshotIPhoneArguments.pass("snapshot", IPhoneSnapshot?.none), storage: nil) {}
                IPhoneTileView(record: SnapshotIPhoneArguments.pass("record", health.estimate), status: .remembered, snapshot: SnapshotIPhoneArguments.pass("snapshot", IPhoneSnapshot?.none), storage: nil) {}
            }
        }
    }

    @ViewBuilder
    private static func menu(_ input: Inputs) -> some View {
        IPhoneModeView(model: SnapshotIPhoneArguments.pass("model", input.phone(.menuAlex)), initialMenuKey: SnapshotIPhoneArguments.pass("initialMenuKey", input.alex), initialMenuAsking: SnapshotIPhoneArguments.pass("initialMenuAsking", input.cards.asking!))
            .frame(height: input.cards.height)
    }

    @ViewBuilder
    private static func menuNarrow(_ input: Inputs) -> some View {
        IPhoneModeView(model: SnapshotIPhoneArguments.pass("model", input.phone(.menuSam)), initialMenuKey: SnapshotIPhoneArguments.pass("initialMenuKey", input.sam)).frame(height: input.cards.height)
    }

    @ViewBuilder
    private static func notices(_: Inputs) -> some View {
        HarnessSection(label: "iPhone banners and notices") {
            VStack(alignment: .leading, spacing: 16) {
                IPhoneListBanner(kind: .error(L.iphoneRestartFailed("authorization was cancelled")))
                IPhoneListBanner(kind: .restarting)
                IPhoneNotice(kind: .empty)
                IPhoneNotice(kind: .unavailable)
                IPhoneListBanner(kind: .error(IPhoneModel.UnlinkNotice.trashFailed(count: 2, folder: "/Users/fixture/Documents/Moonport/iPhone/0123456789abcdef").message))
                IPhoneListBanner(kind: .error(IPhoneModel.UnlinkNotice.saveFailed(name: "Alex’s iPhone").message))
            }
        }
    }

    @ViewBuilder
    private static func battery(_ input: Inputs) -> some View {
        let ip = input.phone(.battery)
        let rec = input.batteryRecord(ip)
        let snapshot = input.snapshot(ip)!
        let noBattery = input.noBattery(snapshot)
        let estimateRec = input.estimate(rec)
        VStack(alignment: .leading, spacing: 24) {
            HarnessSection(label: "iPhone battery: history hero (no connection)") {
                IPhoneBatteryCard(record: SnapshotIPhoneArguments.pass("record", rec), snapshot: SnapshotIPhoneArguments.pass("snapshot", IPhoneSnapshot?.none))
            }
            HarnessSection(label: "iPhone battery: nothing to show") {
                IPhoneBatteryCard(record: SnapshotIPhoneArguments.pass("record", IPhoneDeviceRecord?.none), snapshot: SnapshotIPhoneArguments.pass("snapshot", IPhoneSnapshot?.none))
            }
            HarnessSection(label: "iPhone battery: snapshot without battery data") {
                IPhoneBatteryCard(record: SnapshotIPhoneArguments.pass("record", rec), snapshot: SnapshotIPhoneArguments.pass("snapshot", noBattery))
            }
            HarnessSection(label: "iPhone battery: live tiles, no tones") {
                IPhoneBatteryCard(record: SnapshotIPhoneArguments.pass("record", rec), snapshot: SnapshotIPhoneArguments.pass("snapshot", input.tone(snapshot, index: 0)))
            }
            HarnessSection(label: "iPhone battery: live tiles, amber tones") {
                IPhoneBatteryCard(record: SnapshotIPhoneArguments.pass("record", rec), snapshot: SnapshotIPhoneArguments.pass("snapshot", input.tone(snapshot, index: 1)))
            }
            HarnessSection(label: "iPhone battery: live tiles, hot tones") {
                IPhoneBatteryCard(record: SnapshotIPhoneArguments.pass("record", rec), snapshot: SnapshotIPhoneArguments.pass("snapshot", input.tone(snapshot, index: 2)))
            }
            HarnessSection(label: "iPhone battery: charging, power note on State") {
                IPhoneBatteryCard(record: SnapshotIPhoneArguments.pass("record", rec), snapshot: SnapshotIPhoneArguments.pass("snapshot", input.snapshot(ip)!))
            }
            HarnessSection(label: "iPhone battery: live hero, estimate (nothing imported)") {
                IPhoneBatteryCard(record: SnapshotIPhoneArguments.pass("record", estimateRec), snapshot: SnapshotIPhoneArguments.pass("snapshot", input.snapshot(ip)!))
            }
            HarnessSection(label: "iPhone battery: history hero, estimate (nothing imported)") {
                IPhoneBatteryCard(record: SnapshotIPhoneArguments.pass("record", estimateRec), snapshot: SnapshotIPhoneArguments.pass("snapshot", IPhoneSnapshot?.none))
            }
        }
    }

    @ViewBuilder
    private static func history(_ input: Inputs) -> some View {
        let ip = input.phone(.history)
        VStack(alignment: .leading, spacing: 24) {
            HarnessSection(label: "iPhone history: chart with the hover tooltip") {
                IPhoneBatteryHistoryCard(points: SnapshotIPhoneArguments.pass("points", input.record(ip, key: input.alex, role: .history).battery), initialHover: SnapshotIPhoneArguments.pass("initialHover", input.cards.hover))
            }
            HarnessSection(label: "iPhone history: table") {
                IPhoneBatteryHistoryCard(points: SnapshotIPhoneArguments.pass("points", input.record(ip, key: input.sam, role: .history).battery), initialView: SnapshotIPhoneArguments.pass("initialView.table", .table, matches: { if case .table = $0 { return true }; return false }))
            }
            HarnessSection(label: "iPhone history: empty") {
                IPhoneBatteryHistoryCard(points: SnapshotIPhoneArguments.pass("points", [BatteryPoint]()))
            }
        }
    }

    @ViewBuilder
    private static func historyRanges(_ input: Inputs) -> some View {
        let ip = input.phone(.historyRanges)
        let alexPoints = input.record(ip, key: input.alex, role: .historyRanges).battery
        let samPoints = input.record(ip, key: input.sam, role: .historyRanges).battery
        VStack(alignment: .leading, spacing: 24) {
            HarnessSection(label: "iPhone history: 1M, weekly labels (30 of 180 days)") {
                IPhoneBatteryHistoryCard(points: SnapshotIPhoneArguments.pass("points", alexPoints), initialRange: SnapshotIPhoneArguments.pass("initialRange", input.cards.ranges[0]))
            }
            HarnessSection(label: "iPhone history: 3M, month labels; 6M and 1Y disabled") {
                IPhoneBatteryHistoryCard(points: SnapshotIPhoneArguments.pass("points", alexPoints), initialRange: SnapshotIPhoneArguments.pass("initialRange", input.cards.ranges[1]))
            }
            HarnessSection(label: "iPhone history: 1Y selected on 120 days falls back to All, table") {
                IPhoneBatteryHistoryCard(points: SnapshotIPhoneArguments.pass("points", samPoints), initialView: SnapshotIPhoneArguments.pass("initialView.table", .table, matches: { if case .table = $0 { return true }; return false }), initialRange: SnapshotIPhoneArguments.pass("initialRange", input.cards.ranges[2]))
            }
        }
    }

    @ViewBuilder
    private static func historySparse(_ input: Inputs) -> some View {
        let facts = input.sparse()
        VStack(alignment: .leading, spacing: 24) {
            HarnessSection(label: "iPhone history: one point in the 1M range") {
                IPhoneBatteryHistoryCard(points: SnapshotIPhoneArguments.pass("points", facts.sparse), initialRange: SnapshotIPhoneArguments.pass("initialRange", input.cards.ranges[0]))
            }
            HarnessSection(label: "iPhone history: 6M, two sparse points; 1Y disabled") {
                IPhoneBatteryHistoryCard(points: SnapshotIPhoneArguments.pass("points", facts.sparse), initialRange: SnapshotIPhoneArguments.pass("initialRange", input.cards.ranges[1]))
            }
            HarnessSection(label: "iPhone history: points without health values; only All enabled") {
                IPhoneBatteryHistoryCard(points: SnapshotIPhoneArguments.pass("points", facts.noHealth))
            }
            HarnessSection(label: "iPhone history: one point in total; every range disabled") {
                IPhoneBatteryHistoryCard(points: SnapshotIPhoneArguments.pass("points", facts.single))
            }
        }
    }

    @ViewBuilder
    private static func logs(_ input: Inputs) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            HarnessSection(label: "iPhone logs: from archive") {
                IPhoneLogsCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.logsArchive)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex), initialSource: SnapshotIPhoneArguments.pass("initialSource.archive", .archive, matches: { if case .archive = $0 { return true }; return false }))
            }
            HarnessSection(label: "iPhone logs: loading") {
                IPhoneLogsCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.logsLoading)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone logs: failed") {
                IPhoneMessagePanel(text: L.iphoneSectionReadFailed, tone: .error)
            }
            HarnessSection(label: "iPhone logs: disconnected") {
                IPhoneLogsCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.logsDisconnected)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone logs: empty") {
                IPhoneLogsCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.logsEmpty)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone logs: types still being read") {
                IPhoneLogsCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.logsPending)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
        }
    }

    @ViewBuilder
    private static func logsActions(_ input: Inputs) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            let facts = input.logFacts()
            HarnessSection(label: "iPhone logs: row open") {
                IPhoneLogsCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.actionsOpen)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex), initialExpanded: SnapshotIPhoneArguments.pass("initialExpanded", facts.first))
            }
            HarnessSection(label: "iPhone logs: row open, copy failed") {
                IPhoneLogsCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.actionsCopyFailed)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex), initialCategory: SnapshotIPhoneArguments.pass("initialCategory.exceptionFault", .exceptionFault, matches: { if case .exceptionFault = $0 { return true }; return false }),
                               initialExpanded: SnapshotIPhoneArguments.pass("initialExpanded", facts.telegram))
            }
            HarnessSection(label: "iPhone logs: row open, Console refused, no Process line") {
                IPhoneLogsCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.actionsConsoleFailed)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex), initialCategory: SnapshotIPhoneArguments.pass("initialCategory.jetsam", .jetsam, matches: { if case .jetsam = $0 { return true }; return false }),
                               initialExpanded: SnapshotIPhoneArguments.pass("initialExpanded", facts.jetsam))
            }
            HarnessSection(label: "iPhone logs: sysdiagnose row saving (no Console)") {
                IPhoneLogsCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.actionsSaving)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex), initialCategory: SnapshotIPhoneArguments.pass("initialCategory.other", .other, matches: { if case .other = $0 { return true }; return false }),
                               initialExpanded: SnapshotIPhoneArguments.pass("initialExpanded", facts.sysd))
            }
            HarnessSection(label: "iPhone logs: row open while its type is pending") {
                IPhoneLogsCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.actionsPending, pendingKey: SnapshotIPhoneArguments.pass("pendingKey", facts.pendingKey))), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex), initialCategory: SnapshotIPhoneArguments.pass("initialCategory.pending", .pending, matches: { if case .pending = $0 { return true }; return false }), initialExpanded: SnapshotIPhoneArguments.pass("initialExpanded", facts.pendingKey))
            }
            HarnessSection(label: "iPhone logs: archive row open") {
                IPhoneLogsCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.actionsArchive)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex), initialSource: SnapshotIPhoneArguments.pass("initialSource.archive", .archive, matches: { if case .archive = $0 { return true }; return false }),
                               initialExpanded: SnapshotIPhoneArguments.pass("initialExpanded", input.archiveID()))
            }
        }
    }

    @ViewBuilder
    private static func importCards(_ input: Inputs) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            HarnessSection(label: "iPhone import: copying") {
                IPhoneImportCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.importCopying)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone import: kept archive, move to Trash failed") {
                IPhoneImportCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.importTrashFailed)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone import: extracting") {
                IPhoneImportCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.importExtracting)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone import: success") {
                IPhoneImportCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.importSuccess)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone import: failure") {
                IPhoneImportCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.importFailed)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone import: cancelled") {
                IPhoneImportCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.importCancelled)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone import: request waiting") {
                IPhoneImportCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.importWaiting)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone import: request creating") {
                IPhoneImportCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.importCreating)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone import: request ready") {
                IPhoneImportCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.importReady)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone import: request ambiguous") {
                IPhoneImportCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.importAmbiguous)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone import: request failed") {
                IPhoneImportCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.importRequestFailed)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone import: request waiting, disconnected") {
                IPhoneImportCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.importDisconnected)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone import: success, deleted from iPhone") {
                IPhoneImportCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.importDeleted)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone import: success, delete failed") {
                IPhoneImportCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.importDeleteFailed)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone import: failure, interrupted") {
                IPhoneImportCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.importInterrupted)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
        }
    }

    @ViewBuilder
    private static func identity(_ input: Inputs) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            HarnessSection(label: "iPhone identity: wide, one serial revealed, one copied") {
                IPhoneIdentityCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.identityWide)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex), wide: true,
                                   initiallyRevealed: ["serial"], initiallyCopied: "imei")
            }
            HarnessSection(label: "iPhone identity: narrow") {
                IPhoneIdentityCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.identityNarrow)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex), wide: false)
            }
            HarnessSection(label: "iPhone identity: loading") {
                IPhoneIdentityCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.identityLoading)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone identity: failed") {
                IPhoneMessagePanel(text: L.iphoneSectionReadFailed, tone: .error)
            }
            HarnessSection(label: "iPhone identity: disconnected") {
                IPhoneIdentityCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.identityDisconnected)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone identity: storage still reading") {
                IPhoneIdentityCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.identityWaitingStorage)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex), wide: true)
            }
        }
    }

    @ViewBuilder
    private static func firmware(_ input: Inputs) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            HarnessSection(label: "iPhone firmware: idle") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.firmwareIdle)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware: checking") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.firmwareChecking)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware: Apple only") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.firmwareApple)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware: both sources") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.firmwareBoth)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware: legacy model") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.firmwareLegacy)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware: both sources failed") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.firmwareErrors)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware: Apple does not list the model") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.firmwareUnlisted)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware: remembered phone") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.firmwareSam)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.sam))
            }
            HarnessSection(label: "iPhone firmware: no model identifier") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.firmwareNoIdentifier)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
        }
    }

    @ViewBuilder
    private static func firmwareDownload(_ input: Inputs) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            HarnessSection(label: "iPhone firmware download: preparing") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.downloadPreparing)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware download: downloading") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.downloadRunning)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware download: stopped") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.downloadPaused)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware download: interrupted") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.downloadInterrupted)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware download: verifying") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.downloadVerifying)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware download: finished") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.downloadFinished)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware download: finished, file gone") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.downloadGone)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware download: cancelled") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.downloadCancelled)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware download: failed") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.downloadFailed)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware download: busy on another phone's page") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.downloadBusySam)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.sam))
            }
        }
    }

    // Separate from download to stay below the capture size limit (16384 px at 2×).
    @ViewBuilder
    private static func firmwareDownloadResume(_ input: Inputs) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            HarnessSection(label: "iPhone firmware download: relaunched") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.resumeRelaunched)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware download: interrupted by quit") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.resumeQuit)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware download: older build than Apple's") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.resumeOutdated)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware download: resume rejected") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.resumeRejected)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware download: resume without space") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.resumeNoSpace)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware download: relaunched, remembered phone") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.resumeSam)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.sam))
            }
        }
    }

    @ViewBuilder
    private static func firmwareNarrow(_ input: Inputs) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            HarnessSection(label: "iPhone firmware: narrow, both sources, real-length strings") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.narrowBoth)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
            HarnessSection(label: "iPhone firmware: narrow, downloading") {
                IPhoneFirmwareCard(model: SnapshotIPhoneArguments.pass("model", input.phone(.narrowDownloading)), deviceKey: SnapshotIPhoneArguments.pass("deviceKey", input.alex))
            }
        }
    }

    @ViewBuilder
    private static func firmwareConfirm(_ input: Inputs) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            HarnessSection(label: "iPhone firmware: confirm") {
                IPSWConfirmSheet(c: SnapshotIPhoneArguments.pass("c", input.confirm(.confirm)), onCancel: {}, onDownload: {})
                    .background(DS3.overlay)
            }
            HarnessSection(label: "iPhone firmware: confirm, low space") {
                IPSWConfirmSheet(c: SnapshotIPhoneArguments.pass("c", input.confirm(.confirmLow)), onCancel: {}, onDownload: {})
                    .background(DS3.overlay)
            }
            HarnessSection(label: "iPhone firmware: confirm, disk too small") {
                IPSWConfirmSheet(c: SnapshotIPhoneArguments.pass("c", input.confirm(.confirmBlocked)), onCancel: {}, onDownload: {})
                    .background(DS3.overlay)
            }
        }
    }

    @ViewBuilder
    private static func dialogs(_ input: Inputs) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            HarnessSection(label: "iPhone dialogs: restart confirmation") {
                IPhoneRestartConfirm(onCancel: {}, onConfirm: {})
            }
            HarnessSection(label: "iPhone dialogs: tile menu") {
                IPhoneTileMenuPanel(name: "Alex’s iPhone", keptArchives: 1, unlinkAllowed: true,
                                    asking: .constant(false), onOpen: {}, onUnlink: {}, onClose: {})
            }
            HarnessSection(label: "iPhone dialogs: tile menu, busy") {
                IPhoneTileMenuPanel(name: "Alex’s iPhone", keptArchives: 1, unlinkAllowed: false,
                                    asking: .constant(false), onOpen: {}, onUnlink: {}, onClose: {})
            }
            HarnessSection(label: "iPhone dialogs: unlink confirm, one kept archive") {
                IPhoneTileMenuPanel(name: "Alex’s iPhone", keptArchives: 1, unlinkAllowed: true,
                                    asking: .constant(true), onOpen: {}, onUnlink: {}, onClose: {})
            }
            HarnessSection(label: "iPhone dialogs: unlink confirm, no archives") {
                IPhoneTileMenuPanel(name: "Sam’s iPhone", keptArchives: 0, unlinkAllowed: true,
                                    asking: .constant(true), onOpen: {}, onUnlink: {}, onClose: {})
            }
            HarnessSection(label: "iPhone dialogs: ⋯ glyph at 6×, closed and open (centre lines)") {
                HStack(spacing: 16) {
                    ForEach([false, true], id: \.self) { open in
                        IPhoneTileMenuButton(name: "x", open: open) {}
                            .scaleEffect(6, anchor: .topLeading)
                            .frame(width: 204, height: 204, alignment: .topLeading)
                            .overlay {
                                ZStack {
                                    Rectangle().fill(DS3.hot.opacity(0.6)).frame(width: 204, height: 1)
                                    Rectangle().fill(DS3.hot.opacity(0.6)).frame(width: 1, height: 204)
                                }
                            }
                    }
                }
            }
            HarnessSection(label: "iPhone dialogs: parse choice") {
                IPhoneImportChoiceSheet(
                    title: L.iphoneImportConfirmTitle(into: "Alex’s iPhone"),
                    archiveName: input.longArchive,
                    keepDefault: true,
                    onCancel: {}, onParse: {}, onKeep: {})
                    .background(DS3.overlay)
                IPhoneImportChoiceSheet(
                    title: L.iphoneImportConfirmTitle(into: "Alex’s iPhone"),
                    archiveName: input.longArchive,
                    keepDefault: false,
                    onCancel: {}, onParse: {}, onKeep: {})
                    .background(DS3.overlay)
                IPhoneImportChoiceSheet(
                    title: L.iphoneImportConfirmTitle(into: "Alex’s iPhone"),
                    archiveName: input.longArchive,
                    keepDefault: true, deleteNote: L.iphoneImportDeleteNote,
                    onCancel: {}, onParse: {}, onKeep: {})
                    .background(DS3.overlay)
            }
            HarnessSection(label: "iPhone dialogs: another-phone warning") {
                IPhoneMismatchSheet(
                    q: ImportIdentityQuestion(
                        archiveName: "sysdiagnose_2026.01.11_20-55-10+0300_iPhone-OS_iPhone_23D60.tar.gz",
                        archiveMAh: [4441], deviceMAh: 5030, targetName: "Alex’s iPhone",
                        ownerName: "Sam’s iPhone"),
                    onProceed: {}, onCancel: {})
                    .background(DS3.overlay)
            }
        }
    }
}

extension SnapshotIPhone.Observer {
    var reversesOrder: Bool { false }
    func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws {}
    func didSeed(_ seed: SnapshotIPhone.Seed) {}
    func didTweak(_ seed: SnapshotIPhone.Seed) {}
    func didProject(_ role: SnapshotIPhone.Role?) {}
    func didAcquire(_ archive: SnapshotIPhoneArchive) {}
    func didClose(_ archive: SnapshotIPhoneArchive) {}
    func didWatch(_ watch: SnapshotIPhone.FirmwareDependencies, probe: URL, displayed: URL, gone: Bool) {}
    func didPrepare(_ fixture: SnapshotIPhone.Fixture) throws {}
    func didBuild(_ fixture: SnapshotIPhone.Fixture) {}
    func didConsume(_ seed: SnapshotIPhone.Seed) {}
}
