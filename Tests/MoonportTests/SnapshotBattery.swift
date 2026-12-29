import Darwin
import SwiftUI
@testable import Moonport

@MainActor
enum SnapshotBattery {
    enum Role: String, CaseIterable {
        case worn, normal, raw, aboveDesign = "above-design", onBattery = "on-battery"
        case low, critical, minimal, service, plugged, full
        case adapterWide = "adapter-wide", adapterUnknown = "adapter-unknown", partial, reading
        case failedSaved = "failed-saved", failedEmpty = "failed-empty", serial17, lpmOn = "lpm-on"
    }

    struct Page: Equatable {
        var width: CGFloat = 1094
        var open = false
        var inspection: Int?
        var shown = false
        var copied = false
    }

    struct Entry: Equatable {
        enum Kind: Equatable {
            case page(Page), contrast(Page), contrastDetails(Page), bars
        }

        let base: String
        let roles: [Role]
        let kind: Kind
        let captureWidth: CGFloat
        let seedLanguage: AppLanguage = .en
        let displayLanguage: AppLanguage

        func name(in mode: String) -> String { "\(base)-\(mode)" }
    }

    struct Fixture {
        let entry: Entry
        let models: [AppModel]
        let raw: RawOwner<AppSettings>?
    }

    @MainActor
    protocol Observer: AnyObject, Sendable {
        var reversesOrder: Bool { get }
        func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws
        func willMakeBlock()
        func willSeed(_ role: Role)
        func didPrepare(_ fixture: Fixture) throws
        func didBuild(_ fixture: Fixture)
    }

    @TaskLocal static var observer: (any Observer)?

    static func inventory(reversed: Bool = false) -> [Entry] {
        reversed ? Array(entries.reversed()) : entries
    }

    private static let entries: [Entry] = {
        func page(_ suffix: String, _ role: Role = .worn, _ page: Page = Page(),
                  display: AppLanguage = .en) -> Entry {
            Entry(base: "content-battery-\(suffix)", roles: [role], kind: .page(page),
                  captureWidth: page.width + 40, displayLanguage: display)
        }

        let widths: [CGFloat] = [844, 944, 1094, 1224]
        return widths.map { page("page-\(Int($0))", .worn, Page(width: $0)) } + [
            page("details", .worn, Page(open: true)),
            page("normal", .normal),
            page("raw", .raw),
            page("above-design", .aboveDesign),
            page("on-battery", .onBattery),
            page("low", .low),
            page("critical", .critical),
            page("minimal", .minimal),
            page("service", .service, Page(open: true)),
            page("plugged", .plugged),
            page("full", .full),
            page("adapter-wide", .adapterWide, Page(width: 844)),
            page("adapter-unknown", .adapterUnknown, Page(open: true)),
            page("partial", .partial),
            page("reading", .reading),
            page("failed-saved", .failedSaved),
            page("failed-empty", .failedEmpty),
            page("lpm-on", .lpmOn),
            page("inspect", .worn, Page(inspection: 1)),
            page("inspect-low", .worn, Page(inspection: 2)),
            page("serial", .serial17, Page(open: true, shown: true, copied: true)),
            Entry(base: "content-battery-contrast", roles: [.worn, .service], kind: .contrast(Page()),
                  captureWidth: 1134, displayLanguage: .en),
            Entry(base: "content-battery-contrast-details", roles: [.serial17],
                  kind: .contrastDetails(Page(open: true, shown: true)), captureWidth: 1134, displayLanguage: .en),
            page("ru-844", .worn, Page(width: 844, open: true), display: .ru),
            Entry(base: "content-battery-bars", roles: [.worn, .service, .partial, .reading, .failedSaved],
                  kind: .bars, captureWidth: 1150, displayLanguage: .en),
        ]
    }()

    private static var readiness: String? {
        SnapshotFixtureReadiness.current
    }

    struct SharedRaw: Equatable {
        let effective: Bool
        let stored: NSObject?

        @MainActor init() {
            effective = AppSettings.shared.batteryShowsRawMac
            stored = UserDefaults.standard.object(forKey: AppSettings.batteryShowsRawMacKey) as? NSObject
        }

        func log(_ phase: String) {
            print("BATTERY-SHARED-RAW \(phase) effective=\(effective) stored=\(String(describing: stored))")
        }
    }

    @MainActor
    final class Controls {
        private let reference: Date
        private let ok: BlockState
        private let failed: BlockState
        private let raw: RawOwner<AppSettings>
        private var models: [Role: AppModel] = [:]
        private var seeds: [(Role, AppLanguage)] = []
        private var closed = false

        init(reference: Date, operations: RawOperations<AppSettings>) throws {
            self.reference = reference
            ok = okBlock(at: reference)
            failed = failedSavedBlock(at: reference)
            SharedRaw().log("control-setup")
            raw = newRawOwner(operations: operations)
            do {
                try raw.acquire()
            } catch let setup {
                do { try raw.close() } catch { print("BATTERY-CLEANUP secondary to \(setup): \(error)") }
                throw setup
            }
        }

        func fixture(_ entry: Entry, makeModel: () -> AppModel) -> Fixture {
            let inputs = entry.roles.map { role in
                if let model = models[role] { return model }
                let block = SnapshotBattery.block(for: role, at: reference, ok: ok, failedSaved: failed)
                let model = SnapshotBattery.makeRole(role, block: block, raw: raw, makeModel: makeModel) {
                    seeds.append((role, L10nStore.shared.language))
                }
                models[role] = model
                return model
            }
            return Fixture(entry: entry, models: inputs, raw: entry.roles.contains(.raw) ? raw : nil)
        }

        func closeBeforeFinish() throws {
            guard !closed else { return }
            closed = true
            SharedRaw().log("control-close")
            let trace = seeds.map { "\($0.0.rawValue):\($0.1.rawValue)" }.joined(separator: ",")
            print("BATTERY-CONTROL suite=\(raw.suite) directory=\(raw.directory.path) identity=\(String(describing: raw.identity)) seeds=\(trace)")
            try raw.close()
        }

        func closeOnExit() {
            do { try closeBeforeFinish() } catch { print("BATTERY-CLEANUP control exit: \(error)") }
        }
    }

    static func makeControls(reference: Date, rawOperations: RawOperations<AppSettings> = .live) throws -> Controls? {
        guard readiness == nil || readiness == "legacy" else { return nil }
        return try Controls(reference: reference, operations: rawOperations)
    }

    static func render(in run: SnapshotRun, mode: String, controls: Controls?, reference: Date,
                       rawOperations: RawOperations<AppSettings> = .live, makeModel: () -> AppModel) throws {
        let reversed = readiness == "candidate" && observer?.reversesOrder == true
        for entry in inventory(reversed: reversed) {
            if controls != nil && entry.displayLanguage == .ru {
                L10nStore.shared.language = .ru
                defer { L10nStore.shared.language = .en }
                try dispatch(entry, in: run, mode: mode, controls: controls, reference: reference,
                             rawOperations: rawOperations, makeModel: makeModel)
            } else {
                try dispatch(entry, in: run, mode: mode, controls: controls, reference: reference,
                             rawOperations: rawOperations, makeModel: makeModel)
            }
        }
    }

    static func dispatch(_ entry: Entry, in run: SnapshotRun, mode: String, controls: Controls?, reference: Date,
                         rawOperations: RawOperations<AppSettings> = .live, makeModel: () -> AppModel) throws {
        let observer = readiness == "candidate" ? Self.observer : nil
        let name = entry.name(in: mode)
        var disposalError: Error?

        func snap<Body: View>(_ body: (Fixture) -> Body) {
            run.snap(entry.base, mode, width: entry.captureWidth, control: {
                controls!.fixture(entry, makeModel: makeModel)
            }, prepare: { cleanup in
                try observer?.willPrepare(name, cleanup: cleanup)
                SharedRaw().log("prepare \(name)")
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
                store.language = entry.seedLanguage

                var raw: RawOwner<AppSettings>?
                if entry.roles.contains(.raw) {
                    let owner = newRawOwner(operations: try BatteryEnginePaths.rawOperations(rawOperations))
                    cleanup.register {
                        do { try owner.close() } catch { disposalError = error }
                    }
                    try owner.acquire()
                    raw = owner
                }
                let models = entry.roles.map { role in
                    observer?.willMakeBlock()
                    let block = block(for: role, at: reference)
                    return makeRole(role, block: block, raw: raw, makeModel: makeModel) {
                        observer?.willSeed(role)
                    }
                }
                store.language = entry.displayLanguage
                let fixture = Fixture(entry: entry, models: models, raw: raw)
                try observer?.didPrepare(fixture)
                return fixture
            }) { fixture in
                let _ = observer?.didBuild(fixture)
                body(fixture)
            }
        }

        switch entry.kind {
        case .page(let page):
            snap { makePage($0.models[0], page) }
        case .contrast(let page):
            snap { fixture in
                VStack(spacing: 24) {
                    makePage(fixture.models[0], page)
                    makePage(fixture.models[1], page)
                }
                .environment(\.ds3ContrastOverride, .increased)
            }
        case .contrastDetails(let page):
            snap { makePage($0.models[0], page).environment(\.ds3ContrastOverride, .increased) }
        case .bars:
            snap { fixture in
                VStack(spacing: 12) {
                    BatteryPageBar(model: fixture.models[0], onBack: {}, onStatus: {})
                    BatteryPageBar(model: fixture.models[1], onBack: {}, onStatus: {}, conditionHidden: true)
                    BatteryPageBar(model: fixture.models[2], onBack: {})
                    BatteryPageBar(model: fixture.models[3], onBack: {})
                    BatteryPageBar(model: fixture.models[4], onBack: {})
                }
            }
        }
        try checkDisposal(disposalError, state: name, finishIfStopped: run.finishIfCandidateStopped)
    }

    static func checkDisposal(_ error: Error?, state: String, finishIfStopped: () throws -> Void,
                              report: (String) -> Void = { print($0) }) throws {
        guard let error else { return }
        do {
            try finishIfStopped()
        } catch let stopped {
            report("BATTERY-CLEANUP \(state) secondary: \(error)")
            throw stopped
        }
        throw WindowCaptureError(description: "\(state): Battery cleanup failed: \(error)")
    }

    private static func makePage(_ model: AppModel, _ page: Page) -> some View {
        let width = LiveWindowWidth(page.width + 56)
        return VStack(spacing: 16) {
            BatteryPageBar(model: model, onBack: {}, onStatus: {})
            BatteryNowCard(model: model, width: width)
            BatteryCapacityCard(model: model, width: width)
            BatteryUseCard(model: model, router: NavigationRouter(), width: width, initiallyOpen: page.open,
                           inspectionOverride: page.inspection, serialInitiallyShown: page.shown,
                           serialInitiallyCopied: page.copied)
        }
    }

    private static func okBlock(at reference: Date) -> BlockState {
        var state = BlockState(.battery, createdAt: reference.addingTimeInterval(-4))
        state.begin(at: reference.addingTimeInterval(-3), showsLoading: false)
        state.succeed(at: reference)
        return state
    }

    private static func failedSavedBlock(at reference: Date) -> BlockState {
        var state = BlockState(.battery, createdAt: reference.addingTimeInterval(-60))
        state.begin(at: reference.addingTimeInterval(-40), showsLoading: false)
        state.succeed(at: reference.addingTimeInterval(-38))
        state.begin(at: reference.addingTimeInterval(-5), showsLoading: false)
        state.fail(.timedOut)
        return state
    }

    private static func block(for role: Role, at reference: Date, ok: BlockState? = nil,
                              failedSaved: BlockState? = nil) -> BlockState {
        switch role {
        case .reading:
            BlockState(.battery, createdAt: reference)
        case .failedSaved:
            failedSaved ?? failedSavedBlock(at: reference)
        case .failedEmpty:
            failedEmptyBlock(at: reference)
        default:
            ok ?? okBlock(at: reference)
        }
    }

    private static func failedEmptyBlock(at reference: Date) -> BlockState {
        var state = BlockState(.battery, createdAt: reference.addingTimeInterval(-6))
        state.begin(at: reference.addingTimeInterval(-5), showsLoading: true)
        state.fail(.noReading)
        return state
    }

    private static func makeRole(_ role: Role, block: BlockState, raw: RawOwner<AppSettings>?,
                                 makeModel: () -> AppModel, willSeed: () -> Void) -> AppModel {
        if role == .raw {
            let directory = raw!.directory
            let settings = raw!.settings!
            willSeed()
            let model = AppModel(dataDirectory: directory, settings: settings)
            model.applyVisualFixture()
            model.report.battery?.maxCapacity = 82
            model.report.battery?.condition = "Normal"
            // The raw calculation gives 79.6 % (4061 / 5103). Keep the report's 82 % separate.
            var detail = VisualFixture.batteryDetail
            detail.maxCapacityMAh = 4061
            detail.currentCapacityMAh = 3683
            model.applyFixtureBattery(detail, block: block)
            return model
        }

        willSeed()
        let model = makeModel()
        if role == .reading || role == .failedEmpty {
            model.applyFixtureBattery(nil, block: block)
            return model
        }

        var detail = VisualFixture.batteryDetail
        var condition = "Normal"
        switch role {
        case .worn, .failedSaved:
            break
        case .serial17:
            detail.serial = "SYNQ4213A7Q1MXQWM"
        case .normal:
            detail.maxCapacityMAh = 4491
            detail.currentCapacityMAh = 3683
            detail.healthPercent = 88
        case .aboveDesign:
            detail.maxCapacityMAh = 5300
            detail.currentCapacityMAh = 4346
            detail.cycleCount = 9
            detail.healthPercent = 100
        case .onBattery:
            discharge(&detail, percent: 64, current: detail.currentCapacityMAh, minutes: 380)
        case .low:
            discharge(&detail, percent: 20, current: 775, minutes: 77)
        case .critical:
            discharge(&detail, percent: 10, current: 387, minutes: 38)
        case .minimal:
            discharge(&detail, percent: 1, current: 35, minutes: 3)
        case .service:
            detail.maxCapacityMAh = 3623
            detail.healthPercent = 71
            detail.cycleCount = 1012
            discharge(&detail, percent: 64, current: 2319, minutes: 230)
            detail.lifetime?.totalOperatingTimeH = 11920
            condition = "Service Recommended"
        case .plugged:
            detail.isCharging = false
            detail.amperageMA = 0
            detail.powerW = 0
            detail.timeToFullMin = nil
        case .full:
            detail.isCharging = false
            detail.fullyCharged = true
            detail.percent = 100
            detail.currentCapacityMAh = 3874
            detail.amperageMA = 0
            detail.powerW = 0
        case .adapterWide:
            detail.adapter = BatteryAdapterInfo(
                watts: 140, voltageMV: 28000, currentMA: 5000, name: "High-Power USB-C Multiport Power Adapter",
                manufacturer: "Apple", adapterDescription: nil, isWireless: false,
                pdProfiles: [PDProfile(index: 0, maxVoltageMV: 5000, maxCurrentMA: 3000),
                             PDProfile(index: 1, maxVoltageMV: 9000, maxCurrentMA: 3000),
                             PDProfile(index: 2, maxVoltageMV: 15000, maxCurrentMA: 3000),
                             PDProfile(index: 3, maxVoltageMV: 20000, maxCurrentMA: 5000),
                             PDProfile(index: 4, maxVoltageMV: 28000, maxCurrentMA: 5000)],
                selectedProfileIndex: 4)
        case .adapterUnknown:
            detail.adapter = nil
        case .partial:
            detail.percent = nil
            detail.powerW = nil
            detail.amperageMA = nil
            detail.temperatureC = nil
            detail.maxCapacityMAh = nil
            detail.currentCapacityMAh = nil
            detail.healthPercent = nil
            detail.lowPowerMode = nil
            detail.cellVoltagesMV = []
            detail.lifetime = nil
            detail.serial = nil
            detail.manufacturerCode = nil
            detail.mfgYear = nil
            detail.mfgWeek = nil
            detail.mfgCode = nil
            detail.externalConnected = false
            detail.isCharging = false
            detail.adapter = nil
            detail.charger = nil
            detail.timeToFullMin = nil
            detail.timeToEmptyMin = nil
            detail.voltageMV = 13_270
            condition = ""
        case .lpmOn:
            detail.lowPowerMode = true
        case .raw, .reading, .failedEmpty:
            preconditionFailure("Battery role already handled: \(role)")
        }

        model.report.battery?.maxCapacity = detail.healthPercent
        model.report.battery?.condition = condition
        model.applyFixtureBattery(detail, block: block)
        if role == .partial {
            model.battery?.maxCapacity = nil
            model.history.applyFixture(HistoryState(last_run: nil, mac_history: [], unreadable_backup: nil))
        }
        return model
    }

    private static func discharge(_ detail: inout BatteryDetail, percent: Int, current: Int?, minutes: Int) {
        detail.externalConnected = false
        detail.isCharging = false
        detail.adapter = nil
        detail.charger = nil
        detail.percent = percent
        detail.currentCapacityMAh = current
        detail.amperageMA = -604
        detail.powerW = -7.9
        detail.timeToFullMin = nil
        detail.timeToEmptyMin = minutes
    }
}

extension SnapshotBattery {
    struct DirectoryIdentity: Equatable, CustomStringConvertible {
        let type: mode_t
        let device: dev_t
        let inode: ino_t

        var isDirectory: Bool { type == mode_t(S_IFDIR) }
        var description: String { "type=\(type) device=\(device) inode=\(inode)" }
    }

    struct RawOperations<Settings> {
        struct Suite {
            let configure: @MainActor () throws -> Settings
            let remove: @MainActor () throws -> Void
        }

        let temporaryDirectory: @MainActor () -> URL
        let domain: @MainActor (String) -> [String: Any]?
        let openSuite: @MainActor (String) -> Suite?
        let identity: @MainActor (URL) throws -> DirectoryIdentity?
        let createDirectory: @MainActor (URL) throws -> Void
        let removeDirectory: @MainActor (URL) throws -> Void
    }

    @MainActor
    final class RawOwner<Settings> {
        let suite: String
        let directory: URL
        private let operations: RawOperations<Settings>
        private var ownedSuite: RawOperations<Settings>.Suite?
        private var createdDirectory = false
        private var closed = false
        private(set) var identity: DirectoryIdentity?
        private(set) var settings: Settings?

        init(suffix: String, operations: RawOperations<Settings>) {
            suite = "MoonportTests.settings.\(suffix)"
            directory = operations.temporaryDirectory()
                .appendingPathComponent("md-snap-batraw-\(suffix)", isDirectory: true)
            self.operations = operations
        }

        var storedRaw: Any? { operations.domain(suite)?[AppSettings.batteryShowsRawMacKey] }

        func acquire() throws {
            guard operations.domain(suite) == nil else {
                throw WindowCaptureError(description: "Battery raw suite already exists: \(suite)")
            }
            guard let defaults = operations.openSuite(suite) else {
                throw WindowCaptureError(description: "cannot open Battery raw suite \(suite)")
            }
            ownedSuite = defaults
            guard try operations.identity(directory) == nil else {
                throw WindowCaptureError(description: "Battery raw directory already exists: \(directory.path)")
            }
            try operations.createDirectory(directory)
            createdDirectory = true
            guard let created = try operations.identity(directory), created.isDirectory else {
                throw WindowCaptureError(description: "cannot identify created Battery raw directory \(directory.path)")
            }
            identity = created
            do {
                settings = try defaults.configure()
            } catch {
                throw WindowCaptureError(description: "cannot configure Battery raw suite \(suite): \(error)")
            }
            // Keep a value record for the live probe, independent of model lifetime.
            print("BATTERY-RAW-ACQUIRE suite=\(suite) directory=\(directory.path) \(created) stored=\(String(describing: storedRaw))")
        }

        func close() throws {
            guard !closed else { return }
            closed = true
            var errors: [String] = []
            if createdDirectory {
                do {
                    let current = try operations.identity(directory)
                    guard let identity, current == identity else {
                        throw WindowCaptureError(description: "refusing to remove Battery raw directory \(directory.path): "
                                                 + "created=\(String(describing: identity)) current=\(String(describing: current))")
                    }
                    print("BATTERY-RAW-BEFORE-REMOVE suite=\(suite) directory=\(directory.path) \(identity) stored=\(String(describing: storedRaw))")
                    try operations.removeDirectory(directory)
                } catch {
                    errors.append("Battery raw directory \(directory.path): \(error)")
                }
            }
            if let ownedSuite {
                do {
                    try ownedSuite.remove()
                    if let remaining = operations.domain(suite), !remaining.isEmpty {
                        throw WindowCaptureError(description: "stored keys remain: \(remaining.keys.sorted())")
                    }
                } catch {
                    errors.append("Battery raw suite \(suite): \(error)")
                }
            }
            ownedSuite = nil
            settings = nil
            if !errors.isEmpty {
                throw WindowCaptureError(description: errors.joined(separator: ", "))
            }
            if createdDirectory {
                print("BATTERY-RAW-REMOVE suite=\(suite) directory=\(directory.path) stored=\(String(describing: storedRaw))")
            }
        }

    }

    private static func newRawOwner(operations: RawOperations<AppSettings>) -> RawOwner<AppSettings> {
        let suffix = "\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString)"
        return RawOwner(suffix: suffix, operations: operations)
    }
}

extension SnapshotBattery.RawOperations where Settings == AppSettings {
    @MainActor static let live = Self(
        temporaryDirectory: { FileManager.default.temporaryDirectory },
        domain: { UserDefaults.standard.persistentDomain(forName: $0) },
        openSuite: { name in
            guard let defaults = UserDefaults(suiteName: name) else { return nil }
            return Suite(configure: {
                let settings = AppSettings(defaults: defaults)
                settings.batteryShowsRawMac = true
                guard settings.batteryShowsRawMac else {
                    throw WindowCaptureError(description: "private raw preference is ineffective")
                }
                print("BATTERY-RAW-SETTINGS suite=\(name) effective=\(settings.batteryShowsRawMac)")
                return settings
            }, remove: {
                removeIsolatedDefaults(defaults, name)
            })
        },
        identity: { directory in
            var info = stat()
            if lstat(directory.path, &info) == 0 {
                return SnapshotBattery.DirectoryIdentity(type: info.st_mode & mode_t(S_IFMT),
                                                         device: info.st_dev, inode: info.st_ino)
            }
            let code = errno
            if code == ENOENT { return nil }
            throw WindowCaptureError(description: "lstat \(directory.path): \(String(cString: strerror(code)))")
        },
        createDirectory: { directory in
            guard mkdir(directory.path, 0o700) == 0 else {
                let code = errno
                throw WindowCaptureError(description: "mkdir \(directory.path): \(String(cString: strerror(code)))")
            }
        },
        removeDirectory: { directory in
            // rmdir refuses a symlink or a populated directory.
            guard rmdir(directory.path) == 0 else {
                let code = errno
                throw WindowCaptureError(description: "rmdir \(directory.path): \(String(cString: strerror(code)))")
            }
        })
}
