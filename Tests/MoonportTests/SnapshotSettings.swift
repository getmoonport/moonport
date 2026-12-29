import SwiftUI
@testable import Moonport

@MainActor
enum SnapshotSettings {
    enum Entry: String, CaseIterable {
        case spinner = "content-spinner-roles"
        case backdrop = "content-backdrop-window"
        case general = "content-settings-general"
        case generalRelaunch = "content-settings-general-relaunch"
        case monitoring = "content-settings-monitoring"
        case monitoringDenied = "content-settings-monitoring-denied"
        case backup = "content-settings-backup"
        case backupMissing = "content-settings-backup-missing"
        case backupPermission = "content-settings-backup-permission"
        case iphone = "content-settings-iphone"
        case iphoneMovefailed = "content-settings-iphone-movefailed"
        case about = "content-settings-about"
        case aboutOldapp = "content-settings-about-oldapp"

        func name(in mode: String) -> String { "\(rawValue)-\(mode)" }

        var width: CGFloat {
            switch self {
            case .spinner: 460
            case .backdrop: 1000
            default: 680
            }
        }

        var section: SettingsSection? {
            switch self {
            case .spinner, .backdrop: nil
            case .general, .generalRelaunch: .general
            case .monitoring, .monitoringDenied: .monitoring
            case .backup, .backupMissing, .backupPermission: .backup
            case .iphone, .iphoneMovefailed: .iphone
            case .about, .aboutOldapp: .about
            }
        }
    }

    struct Phone {
        let model: IPhoneModel
        let store: IPhoneStore
        let types: IPhoneLogTypeStore
        let firmware: SnapshotIPhone.FirmwareDependencies
        let namespace: URL
        let oldArchiveRoot: URL
    }

    struct Pane {
        let model: AppModel
        let phone: Phone
        let section: SettingsSection
        let launch: AppLanguage
        let oldApp: LegacyApp.Found?
        let frame: CGSize

        @MainActor func makeView() -> some View {
            SettingsView(model: model, startSection: section, iphone: phone.model,
                         launchLanguage: launch, oldApp: oldApp)
                .frame(width: frame.width, height: frame.height)
        }
    }

    @MainActor
    protocol Observer: AnyObject, Sendable {
        var reversesOrder: Bool { get }
        func willPrepare(_ state: String)
        func didPrepare(_ state: String, pane: Pane?) throws
        func willBuild(_ state: String, pane: Pane?)
        func didMakePhone(_ phone: Phone, populated: Bool)
        func didClean(_ state: String)
        func didDispatch(_ entry: Entry, in run: SnapshotRun, mode: String)
    }

    @TaskLocal static var observer: (any Observer)?

    static func inventory(reversed: Bool) -> [Entry] {
        reversed ? Array(Entry.allCases.reversed()) : Entry.allCases
    }

    static func render<Spinner: View, Backdrop: View>(
        in run: SnapshotRun, mode: String, base: () -> AppModel, makeModel: () -> AppModel,
        @ViewBuilder spinner: () -> Spinner, @ViewBuilder backdrop: () -> Backdrop
    ) throws {
        let readiness: String?
        if let inputs = run.contentInputs {
            readiness = inputs.readiness
        } else {
            readiness = ProcessInfo.processInfo.environment[SnapshotReadiness.environmentKey]
        }
        let controls = readiness == nil || readiness == "legacy"
        let entries = inventory(reversed: readiness == "candidate" && observer?.reversesOrder == true)
        let cleanup = SnapshotFixtureCleanup()
        defer { cleanup.restore() }
        var missing: AppModel?
        var permission: AppModel?
        for entry in entries {
            switch entry {
            case .spinner:
                renderDecoration(entry, in: run, mode: mode, content: spinner)
            case .backdrop:
                renderDecoration(entry, in: run, mode: mode, content: backdrop)
                if controls {
                    pinPaneSettings(cleanup)
                    missing = makeModel()
                    missing?.claudeBackup = nil
                    permission = makeModel()
                    permission?.claudeBackup = .unreadable
                    let inputs = run.contentInputs!
                    if inputs.controlPhoneNamespace == nil {
                        let namespace = freshPhoneNamespace(in: run.out)
                        try SnapshotContentInputs.requireAbsent(namespace, context: "Settings control phone")
                        inputs.controlPhoneNamespace = namespace
                    }
                }
            default:
                if controls {
                    let state = entry.name(in: mode)
                    let model = entry == .backupMissing ? missing! : entry == .backupPermission ? permission! : base()
                    let phone = entry.section == .iphone ? try makePhone(entry, output: run.out) : nil
                    let previous = NotificationCenterClient.fixtureStatusOverride
                    defer { NotificationCenterClient.fixtureStatus = previous }
                    NotificationCenterClient.fixtureStatus = entry == .monitoringDenied ? .denied : nil
                    run.snap(entry.rawValue, mode, width: entry.width, control: {
                        // Only selected non-phone control views request the run-owned inert substitute.
                        let phone = phone ?? controlPhone(in: run)
                        return pane(for: entry, model: model, phone: phone)
                    }, prepare: { _ -> Pane in preconditionFailure("Settings control entered candidate preparation") }) { pane in
                        let _ = observer?.willBuild(state, pane: pane)
                        pane.makeView()
                    }
                } else {
                    dispatchPane(entry, in: run, mode: mode, makeModel: makeModel)
                }
            }
            if readiness == "candidate" {
                // A stop observer may offer another registration to the same latched run before finish.
                observer?.didDispatch(entry, in: run, mode: mode)
                try run.finishIfCandidateStopped()
            }
        }
    }

    private static func renderDecoration<Content: View>(_ entry: Entry, in run: SnapshotRun, mode: String,
                                                        @ViewBuilder content: () -> Content) {
        let state = entry.name(in: mode)
        run.snap(entry.rawValue, mode, width: entry.width, control: { () }, prepare: { cleanup in
            observer?.willPrepare(state)
            cleanup.register { observer?.didClean(state) }
            try observer?.didPrepare(state, pane: nil)
        }) { _ in
            let _ = observer?.willBuild(state, pane: nil)
            content()
        }
    }

    static func dispatchPane(_ entry: Entry, in run: SnapshotRun, mode: String, makeModel: () -> AppModel) {
        let state = entry.name(in: mode)
        run.snap(entry.rawValue, mode, width: entry.width, control: { () -> Pane in
            preconditionFailure("Settings candidate entered the control builder")
        }, prepare: { cleanup in
            observer?.willPrepare(state)
            cleanup.register { observer?.didClean(state) }
            let pane = try preparePane(entry, output: run.out, cleanup: cleanup, makeModel: makeModel)
            try observer?.didPrepare(state, pane: pane)
            return pane
        }) { pane in
            let _ = observer?.willBuild(state, pane: pane)
            pane.makeView()
        }
    }

    static func pinPaneSettings(_ cleanup: SnapshotFixtureCleanup) {
        let raw = SnapshotContentInputs.RawDefaults(SnapshotContentInputs.settingsKeys)
        let settings = AppSettings.shared
        let rawMac = settings.batteryShowsRawMac
        let rim = settings.rimProfile
        let wifi = settings.iphoneWifi
        let auto = settings.iphoneAutoRead
        let archives = settings.keepImportedArchives
        let requested = settings.iphoneKeepRequestedOnPhone
        let rawPhone = settings.batteryShowsRawIPhone
        let callback = settings.onAssessmentSettingsChange
        let notification = NotificationCenterClient.fixtureStatusOverride
        cleanup.register {
            settings.onAssessmentSettingsChange = nil
            settings.batteryShowsRawMac = rawMac
            settings.rimProfile = rim
            settings.iphoneWifi = wifi
            settings.iphoneAutoRead = auto
            settings.keepImportedArchives = archives
            settings.iphoneKeepRequestedOnPhone = requested
            settings.batteryShowsRawIPhone = rawPhone
            raw.restore()
            settings.onAssessmentSettingsChange = callback
            NotificationCenterClient.fixtureStatus = notification
        }
        settings.onAssessmentSettingsChange = nil
        settings.rimProfile = .medium
        settings.batteryShowsRawMac = false
        settings.iphoneWifi = true
        settings.iphoneAutoRead = true
        settings.keepImportedArchives = true
        settings.iphoneKeepRequestedOnPhone = false
        settings.batteryShowsRawIPhone = false
        settings.onAssessmentSettingsChange = callback
        NotificationCenterClient.fixtureStatus = nil
    }

    static func preparePane(_ entry: Entry, output: URL, cleanup: SnapshotFixtureCleanup,
                            makeModel: () -> AppModel) throws -> Pane {
        pinPaneSettings(cleanup)
        if entry == .monitoringDenied { NotificationCenterClient.fixtureStatus = .denied }
        let model = makeModel()
        if entry == .backupMissing { model.claudeBackup = nil }
        if entry == .backupPermission { model.claudeBackup = .unreadable }
        return pane(for: entry, model: model, phone: try makePhone(entry, output: output))
    }

    static func pane(for entry: Entry, model: AppModel, phone: Phone) -> Pane {
        Pane(model: model, phone: phone, section: entry.section!, launch: entry == .generalRelaunch ? .ru : .en,
             oldApp: entry == .aboutOldapp ? .init(url: VisualFixture.legacyNotice.oldApp!) : nil,
             frame: CGSize(width: 680, height: 420))
    }

    static func controlPhone(in run: SnapshotRun) -> Phone {
        let inputs = run.contentInputs!
        if let phone = inputs.controlPhone { return phone }
        let phone = makePhone(.general, namespace: inputs.controlPhoneNamespace!)
        inputs.controlPhone = phone
        return phone
    }

    private static func freshPhoneNamespace(in output: URL) -> URL {
        output.appendingPathComponent("settings-iphone-\(UUID().uuidString)", isDirectory: true)
    }

    static func makePhone(_ entry: Entry, output: URL) throws -> Phone {
        let namespace = freshPhoneNamespace(in: output)
        try SnapshotContentInputs.requireAbsent(namespace, context: entry.rawValue)
        return makePhone(entry, namespace: namespace)
    }

    private static func makePhone(_ entry: Entry, namespace: URL) -> Phone {
        let archive = URL(fileURLWithPath: "/Users/fixture/Documents/Moonport/iPhone", isDirectory: true)
        let old = URL(fileURLWithPath: "/Users/fixture/Documents/OldApp/iPhone", isDirectory: true)
        let store = IPhoneStore(url: namespace.appendingPathComponent("iphones.json"))
        let types = IPhoneLogTypeStore(url: namespace.appendingPathComponent(IPhoneLogTypeStore.fileName))
        let firmware = SnapshotIPhone.firmwareDependencies(in: namespace, watch: false)
        let model = IPhoneModel(store: store, archiveRoot: archive, oldDefaultArchiveRoot: old,
                                logTypeStore: types, ipsw: firmware.model)
        model.setPaused(true)
        let populated = entry.section == .iphone
        if populated { model.applyVisualFixture() }
        if entry == .iphoneMovefailed { model.archiveFolderError = .couldNotMove(2) }
        let phone = Phone(model: model, store: store, types: types, firmware: firmware, namespace: namespace, oldArchiveRoot: old)
        observer?.didMakePhone(phone, populated: populated)
        return phone
    }
}

extension SnapshotSettings.Observer {
    var reversesOrder: Bool { false }
    func willPrepare(_ state: String) {}
    func didPrepare(_ state: String, pane: SnapshotSettings.Pane?) throws {}
    func willBuild(_ state: String, pane: SnapshotSettings.Pane?) {}
    func didMakePhone(_ phone: SnapshotSettings.Phone, populated: Bool) {}
    func didClean(_ state: String) {}
    func didDispatch(_ entry: SnapshotSettings.Entry, in run: SnapshotRun, mode: String) {}
}
