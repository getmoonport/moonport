import Darwin
import Foundation
import Testing
@testable import Moonport

@MainActor
final class SnapshotContentInputs {
    @MainActor
    protocol Observer: AnyObject, Sendable {
        func didEnter(_ state: String)
        func didSeed(_ model: AppModel)
        func didLeave(_ state: String)
    }

    @TaskLocal static var observer: (any Observer)?

    // Read the application's raw layer independently of registered and argument defaults.
    struct RawDefaults {
        let application: CFString
        private let entries: [(String, CFPropertyList?)]

        init(_ keys: [String], application: CFString = kCFPreferencesCurrentApplication) {
            self.application = application
            entries = keys.map { key in
                (key, CFPreferencesCopyValue(key as CFString, application, kCFPreferencesCurrentUser, kCFPreferencesAnyHost))
            }
        }

        func restore() {
            for (key, value) in entries {
                CFPreferencesSetValue(key as CFString, value, application, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            }
        }
    }

    static let languageKeys = [L10nStore.choiceKey, L10nStore.defaultsKey]
    static let migrationKeys = [AppSettings.fastIntervalKey, AppSettings.backupStaleDaysKey,
                                AppSettings.legacyBackupStaleHoursKey, AppSettings.legacyProcessLimitKey]
    static let commonKeys = migrationKeys + languageKeys + [
        AppSettings.ignoredWakeHoldersKey, AppSettings.lowSpacePercentKey, AppSettings.appearanceKey,
        AppSettings.orbsEnabledKey, AppSettings.snapshotMinutesKey, AppSettings.claudeLogPathKey
    ] + NotifyCategory.allCases.map(\.defaultsKey)
    static let settingsKeys = [
        AppSettings.rimProfileKey, AppSettings.batteryShowsRawMacKey, AppSettings.iphoneWifiKey,
        AppSettings.iphoneAutoReadKey, AppSettings.keepImportedArchivesKey,
        AppSettings.iphoneKeepRequestedOnPhoneKey, AppSettings.batteryShowsRawIPhoneKey
    ]

    private let output: URL
    let readiness: String?
    private var base: AppModel?
    var controlPhone: SnapshotSettings.Phone?
    var controlPhoneNamespace: URL?
    private var cleanup = SnapshotFixtureCleanup()
    private var occurrence: String?
    private var namespace: URL?
    private var loggedLanguage = false
    private var restoredChoice: LanguageChoice?

    init(output: URL, readiness: String? = ProcessInfo.processInfo.environment[SnapshotReadiness.environmentKey]) throws {
        self.output = output
        self.readiness = readiness
        if readiness == nil || readiness == "legacy" {
            do {
                try pinCommon()
            } catch {
                finish()
                throw error
            }
        }
    }

    static func saveScroller() -> () -> Void {
        let defaults = UserDefaults.standard
        let key = "AppleShowScrollBars"
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)[key]
        return {
            var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
            arguments[key] = previous
            defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        }
    }

    static func validateProcess(home: String, account: String, output: URL) throws {
        let process = ProcessInfo.processInfo
        try validateProcess(home: home, account: account, output: output,
                            fileManagerHome: FileManager.default.homeDirectoryForCurrentUser,
                            support: [AppInfo.supportFolderURL, AppInfo.legacySupportFolderURL],
                            environment: process.environment, arguments: process.arguments)
    }

    static func validateProcess(home: String, account: String, output: URL, fileManagerHome: URL, support: [URL],
                                environment: [String: String], arguments: [String]) throws {
        func canonical(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }
        func path(_ value: String) -> String { canonical(URL(fileURLWithPath: value, isDirectory: true)) }
        func contains(_ folder: String, _ entry: String) -> Bool {
            entry == folder || entry.hasPrefix(folder == "/" ? folder : folder + "/")
        }
        guard let fixed = environment["CFFIXED_USER_HOME"], fixed.hasPrefix("/"),
              home.hasPrefix("/"), account.hasPrefix("/") else {
            throw WindowCaptureError(description: "run through tools/visual/snapshots.sh (CFFIXED_USER_HOME bench home)")
        }
        let effective = path(home)
        let real = path(account)
        let destination = canonical(output)
        guard path(fixed) == effective, canonical(fileManagerHome) == effective,
              effective.range(of: #"^/Users/[^/]+/?$"#, options: .regularExpression) == nil,
              effective != real, !contains(effective, real),
              !contains(destination, effective), !contains(effective, destination) else {
            throw WindowCaptureError(description: "unsafe or mismatched disposable snapshot home: \(home)")
        }
        for url in support {
            let parent = canonical(url.deletingLastPathComponent())
            guard contains(effective, parent), canonical(url) != effective else {
                throw WindowCaptureError(description: "snapshot support path is outside disposable home: \(url.path)")
            }
            try requireAbsent(url, context: "snapshot support path")
        }
        guard ["MACDASH_FIXTURE_IPHONE", "MACDASH_FIXTURE_REQUEST", "MACDASH_FIXTURE_IPSW"]
            .allSatisfy({ environment[$0] == nil }), !arguments.contains(where: { $0.hasPrefix("-fixture") }) else {
            throw WindowCaptureError(description: "snapshot fixture overrides must be absent")
        }
    }

    static func requireAbsent(_ url: URL, context: String) throws {
        var info = stat()
        guard lstat(url.path, &info) == -1, errno == ENOENT else {
            throw WindowCaptureError(description: "\(context): unused path unproved at \(url.path)")
        }
    }

    func seedControlIfNeeded() {
        guard readiness == nil || readiness == "legacy" else { return }
        base = makeModel()
    }

    var controlBase: AppModel { base! }

    func makeModel() -> AppModel {
        let model: AppModel
        if readiness == "candidate" {
            let directory = namespace!.appendingPathComponent(UUID().uuidString, isDirectory: true)
            model = AppModel(dataDirectory: directory)
        } else {
            precondition(readiness == nil || readiness == "legacy")
            model = AppModel()
        }
        model.applyVisualFixture()
        Self.observer?.didSeed(model)
        return model
    }

    func enter(_ state: String) throws {
        precondition(readiness == "candidate" && occurrence == nil)
        occurrence = state
        do {
            SnapshotSettingsEvidence.current?.begin(state)
            switch state {
            case "content-spinner-roles-dark", "content-spinner-roles-light":
                let raw = RawDefaults(Self.languageKeys)
                forceFixture()
                try pinEnglish(restoreRaw: raw.restore)
            case "content-backdrop-window-dark", "content-backdrop-window-light":
                let raw = RawDefaults(Self.migrationKeys + [AppSettings.orbsEnabledKey])
                forceFixture()
                let settings = AppSettings.shared
                let orbs = settings.orbsEnabled
                cleanup.register {
                    settings.orbsEnabled = orbs
                    raw.restore()
                }
                settings.orbsEnabled = true
            default:
                if !state.hasPrefix("content-iphone-") {
                    let directory = output.appendingPathComponent("content-\(UUID().uuidString)", isDirectory: true)
                    try Self.requireAbsent(directory, context: state)
                    namespace = directory
                }
                try pinCommon()
            }
            try SnapshotSettingsEvidence.current?.afterPins(state)
            Self.observer?.didEnter(state)
        } catch {
            leave()
            throw error
        }
    }

    func leave() {
        guard let state = occurrence else { return }
        cleanup.restore()
        namespace = nil
        occurrence = nil
        SnapshotSettingsEvidence.current?.restored(state)
        Self.observer?.didLeave(state)
    }

    func finish() {
        leave()
        controlPhone = nil
        base = nil
        cleanup.restore()
        if let restoredChoice {
            print("SNAPSHOT-ENV: language choice restored to \(restoredChoice.rawValue)")
            self.restoredChoice = nil
        }
    }

    private func forceFixture() {
        let forced = VisualFixture.forced
        cleanup.register { VisualFixture.forced = forced }
        VisualFixture.forced = true
    }

    private func pinEnglish(restoreRaw: (() -> Void)? = nil) throws {
        let store = L10nStore.shared
        let choice = store.choice
        let language = store.language
        cleanup.register {
            store.choice = choice
            store.language = language
            restoreRaw?()
        }
        if !loggedLanguage {
            print("SNAPSHOT-ENV: language choice was \(choice.rawValue), pinned to en")
            loggedLanguage = true
            restoredChoice = choice
        }
        store.choice = .en
        store.language = .en
        try #require(store.choice == .en && store.language == .en, "language pin did not take effect in this process")
    }

    private func pinCommon() throws {
        let raw = RawDefaults(Self.commonKeys)
        forceFixture()
        let settings = AppSettings.shared
        let assessment = settings.assessmentSettings
        let fast = settings.fastIntervalSeconds
        let appearance = settings.appearance
        let orbs = settings.orbsEnabled
        let snapshot = settings.snapshotMinutes
        let notify = settings.notifyEnabled
        cleanup.preserveAssessmentCallback(of: settings)
        cleanup.register { raw.restore() }
        cleanup.register {
            settings.onAssessmentSettingsChange = nil
            settings.ignoredWakeHolderEntries = assessment.ignoredWakeHolderEntries
            settings.backupStaleDays = assessment.backupStaleDays
            settings.lowSpacePercent = assessment.lowSpacePercent
            settings.claudeLogPath = assessment.claudeLogPath
            settings.fastIntervalSeconds = fast
            settings.appearance = appearance
            settings.orbsEnabled = orbs
            settings.snapshotMinutes = snapshot
            settings.notifyEnabled = notify
        }
        settings.onAssessmentSettingsChange = nil
        settings.fastIntervalSeconds = AppSettings.resolveFastInterval(raw: 0)
        settings.ignoredWakeHolderEntries = []
        settings.backupStaleDays = AppSettings.defaultBackupStaleDays
        settings.lowSpacePercent = AppSettings.defaultLowSpacePercent
        settings.appearance = .system
        settings.orbsEnabled = true
        settings.snapshotMinutes = AppSettings.defaultSnapshotMinutes
        settings.claudeLogPath = nil
        settings.notifyEnabled = NotifyCategory.allOnByDefault
        try pinEnglish()
    }

    static func prepareProcess(_ state: String, observer: (any SnapshotProcessCards.Observer)?,
                               cleanup: SnapshotFixtureCleanup, makeModel: @MainActor () -> AppModel) -> AppModel {
        let settings = AppSettings.shared
        cleanup.preserveAssessmentCallback(of: settings)
        guard let observer else { return makeModel() }
        let comparison = makeModel()
        observer.willPrepare(state, control: comparison, settings: settings, cleanup: cleanup)
        cleanup.preserveAssessmentCallback(of: settings)
        let model = makeModel()
        withExtendedLifetime(comparison) { observer.didPrepare(model) }
        return model
    }
}
