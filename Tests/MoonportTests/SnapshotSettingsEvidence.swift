import AppKit
import CoreFoundation
import Testing
@testable import Moonport

@MainActor
final class SnapshotSettingsEvidence {
    enum Mode: Equatable {
        case inventory
        case failure(live: Bool)
        case order
        case partial
    }

    private enum Phase: String {
        case prePin, shared, projected, prepared, build, placement, write, cleaned, drained, restored
    }

    private enum Recipe: String {
        case spinner = "content-spinner-roles"
        case backdrop = "content-backdrop-window"
        case general = "content-settings-general"
        case relaunch = "content-settings-general-relaunch"
        case monitoring = "content-settings-monitoring"
        case denied = "content-settings-monitoring-denied"
        case backup = "content-settings-backup"
        case missing = "content-settings-backup-missing"
        case permission = "content-settings-backup-permission"
        case iphone = "content-settings-iphone"
        case moveFailed = "content-settings-iphone-movefailed"
        case about = "content-settings-about"
        case oldApp = "content-settings-about-oldapp"

        init?(state: String) {
            guard let mode = state.split(separator: "-").last, mode == "dark" || mode == "light" else { return nil }
            self.init(rawValue: String(state.dropLast(mode.count + 1)))
        }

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
            case .general, .relaunch: .general
            case .monitoring, .denied: .monitoring
            case .backup, .missing, .permission: .backup
            case .iphone, .moveFailed: .iphone
            case .about, .oldApp: .about
            }
        }

        var oldAppPath: String? { self == .oldApp ? "/Applications/MacDashboard.app" : nil }
        var override: NotificationAuthorization? { self == .denied ? .denied : nil }
    }

    // CF type identity distinguishes values that Foundation collection equality coerces.
    private indirect enum Raw: Equatable, CustomStringConvertible {
        case absent, unsupported
        case boolean(Bool), integer(NSNumber), real(NSNumber), string(String), data(Data), date(Date)
        case array([Raw]), dictionary([String: Raw])

        init(_ value: Any?) {
            guard let value else { self = .absent; return }
            let object = value as AnyObject
            switch CFGetTypeID(object) {
            case CFBooleanGetTypeID(): self = .boolean((object as! NSNumber).boolValue)
            case CFNumberGetTypeID():
                let number = object as! NSNumber
                let isReal = CFNumberIsFloatType(unsafeBitCast(number, to: CFNumber.self))
                self = isReal ? .real(number) : .integer(number)
            case CFStringGetTypeID(): self = .string(object as! String)
            case CFDataGetTypeID(): self = .data(object as! Data)
            case CFDateGetTypeID(): self = .date(object as! Date)
            case CFArrayGetTypeID(): self = .array((object as! NSArray).map { Raw($0) })
            case CFDictionaryGetTypeID():
                guard let dictionary = object as? [String: Any] else { self = .unsupported; return }
                self = .dictionary(dictionary.mapValues { Raw($0) })
            default: self = .unsupported
            }
        }

        var isSupported: Bool {
            switch self {
            case .unsupported: false
            case .array(let values): values.allSatisfy(\.isSupported)
            case .dictionary(let values): values.values.allSatisfy(\.isSupported)
            default: true
            }
        }

        subscript(key: String) -> Raw {
            get {
                guard case .dictionary(let values) = self else { return .unsupported }
                return values[key] ?? .absent
            }
            set {
                guard case .dictionary(var values) = self else { return }
                values[key] = newValue == .absent ? nil : newValue
                self = .dictionary(values)
            }
        }

        var description: String {
            switch self {
            case .absent: "absent"
            case .unsupported: "unsupported"
            case .boolean(let value): "Boolean(\(value))"
            case .integer(let value): "integer(\(value))"
            case .real(let value): "real(\(value))"
            case .string(let value): "string(\(String(reflecting: value)))"
            case .data(let value): "data(\(value.base64EncodedString()))"
            case .date(let value): "date(\(value))"
            case .array(let value): "array(\(value))"
            case .dictionary(let value): "dictionary(\(value))"
            }
        }
    }

    nonisolated static func rawEqual(_ lhs: NSDictionary, _ rhs: NSDictionary) -> Bool {
        let left = Raw(lhs)
        let right = Raw(rhs)
        return left.isSupported && right.isSupported && left == right
    }

    static func checkRawControls() {
        let flag = NSNumber(value: true)
        let integer = NSNumber(value: 1)
        let real = NSNumber(value: 1.0)
        let booleanDictionary: NSDictionary = ["same": flag]
        let integerDictionary: NSDictionary = ["same": integer]
        #expect(rawEqual(booleanDictionary, ["same": NSNumber(value: true)]))
        #expect(booleanDictionary == integerDictionary && !rawEqual(booleanDictionary, integerDictionary))
        let nestedInteger: NSDictionary = ["same": [["same": integer]]]
        let nestedReal: NSDictionary = ["same": [["same": real]]]
        #expect(rawEqual(nestedInteger, ["same": [["same": NSNumber(value: 1)]]]))
        #expect(nestedInteger == nestedReal && !rawEqual(nestedInteger, nestedReal))
    }

    private static let categories: [NotifyCategory] = [.protection, .disk, .battery, .backup, .updates, .crashes]
    private static let keys = [
        AppSettings.fastIntervalKey, AppSettings.ignoredWakeHoldersKey, AppSettings.backupStaleDaysKey,
        AppSettings.lowSpacePercentKey, AppSettings.claudeLogPathKey, AppSettings.appearanceKey,
        AppSettings.orbsEnabledKey, AppSettings.snapshotMinutesKey, AppSettings.rimProfileKey,
        AppSettings.batteryShowsRawMacKey, AppSettings.batteryShowsRawIPhoneKey, AppSettings.iphoneWifiKey,
        AppSettings.iphoneAutoReadKey, AppSettings.keepImportedArchivesKey, AppSettings.iphoneKeepRequestedOnPhoneKey,
        AppSettings.legacyBackupStaleHoursKey, AppSettings.legacyProcessLimitKey,
        L10nStore.choiceKey, L10nStore.defaultsKey, "snapshot-settings-unrelated"
    ] + categories.map(\.defaultsKey)
    private nonisolated static let scrollerKey = "AppleShowScrollBars"

    private struct Effective: Equatable {
        var assessment: AssessmentSettings
        var fast: Int
        var appearance: AppAppearance
        var orbs: Bool
        var snapshot: Int
        var notify: Set<NotifyCategory>
        var rim: RimProfile
        var wifi: Bool
        var autoRead: Bool
        var archives: Bool
        var requested: Bool
        var rawPhone: Bool
        var choice: LanguageChoice
        var language: AppLanguage
        var forced: Bool
        var authorization: NotificationAuthorization?
        var effectiveAuthorization: NotificationAuthorization?
        var callback: Bool

        @MainActor init() {
            let settings = AppSettings.shared
            assessment = settings.assessmentSettings
            fast = settings.fastIntervalSeconds
            appearance = settings.appearance
            orbs = settings.orbsEnabled
            snapshot = settings.snapshotMinutes
            notify = settings.notifyEnabled
            rim = settings.rimProfile
            wifi = settings.iphoneWifi
            autoRead = settings.iphoneAutoRead
            archives = settings.keepImportedArchives
            requested = settings.iphoneKeepRequestedOnPhone
            rawPhone = settings.batteryShowsRawIPhone
            choice = L10nStore.shared.choice
            language = L10nStore.shared.language
            forced = VisualFixture.forced
            authorization = NotificationCenterClient.fixtureStatusOverride
            effectiveAuthorization = NotificationCenterClient.fixtureStatus
            callback = settings.onAssessmentSettingsChange != nil
        }

        var readings: [String: String] {
            [
                "ignoredWakeHolders": String(describing: assessment.ignoredWakeHolderEntries),
                "backupStaleDays": String(assessment.backupStaleDays), "lowSpacePercent": String(assessment.lowSpacePercent),
                "claudeLogPath": String(describing: assessment.claudeLogPath), "rawMac": String(assessment.batteryShowsRawMac),
                "fastInterval": String(fast), "appearance": appearance.rawValue, "orbs": String(orbs),
                "snapshotMinutes": String(snapshot), "categories": String(describing: notify.map(\.rawValue).sorted()),
                "rim": rim.rawValue, "wifi": String(wifi), "autoRead": String(autoRead), "archives": String(archives),
                "requested": String(requested), "rawPhone": String(rawPhone), "choice": choice.rawValue,
                "language": language.rawValue, "forced": String(forced), "override": String(describing: authorization),
                "effectiveAuthorization": String(describing: effectiveAuthorization), "callback": String(callback)
            ]
        }
    }

    private struct Sample {
        var raw: [String: Raw]
        var arguments: Raw
        var effective: Effective

        @MainActor init() {
            effective = Effective()
            raw = Dictionary(uniqueKeysWithValues: SnapshotSettingsEvidence.keys.map { key in
                (key, Raw(CFPreferencesCopyValue(key as CFString, kCFPreferencesCurrentApplication,
                                                 kCFPreferencesCurrentUser, kCFPreferencesAnyHost)))
            })
            arguments = Raw(UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain) as NSDictionary)
        }

        func differences(from expected: Sample) -> [String] {
            var differences: [String] = []
            for key in Set(raw.keys).union(expected.raw.keys).sorted() {
                let actual = raw[key]
                let value = expected.raw[key]
                if actual?.isSupported != true || actual != value {
                    differences.append("raw.\(key) actual=\(actual?.description ?? "missing sample") expected=\(value?.description ?? "missing sample")")
                }
            }
            if !arguments.isSupported || arguments != expected.arguments {
                let scrollerKey = SnapshotSettingsEvidence.scrollerKey
                differences.append("argument domain differs, \(scrollerKey) actual=\(arguments[scrollerKey]) expected=\(expected.arguments[scrollerKey])")
            }
            if effective != expected.effective {
                let actual = effective.readings
                let values = expected.effective.readings
                let count = differences.count
                for key in actual.keys.sorted() where actual[key] != values[key] {
                    differences.append("effective.\(key) actual=\(actual[key] ?? "missing") expected=\(values[key] ?? "missing")")
                }
                if differences.count == count {
                    differences.append("effective sample mismatch actual=\(effective) expected=\(expected.effective)")
                }
            }
            return differences
        }

        @MainActor func expected(_ phase: Phase, recipe: Recipe, launchedFixture: Bool) -> Sample {
            var value = self
            if phase != .prePin && phase != .restored {
                value.effective.forced = true
                if recipe != .backdrop {
                    value.effective.choice = .en
                    value.effective.language = .en
                    value.raw[L10nStore.choiceKey] = .string("en")
                    value.raw[L10nStore.defaultsKey] = .string("en")
                }
                if recipe != .spinner {
                    value.effective.orbs = true
                    value.raw[AppSettings.orbsEnabledKey] = .boolean(true)
                }
                if recipe.section != nil {
                    value.applyCommon()
                    if [.projected, .prepared, .build, .placement, .write].contains(phase) {
                        value.applyPane(recipe)
                    }
                }
            }
            value.effective.effectiveAuthorization = value.effective.authorization
                ?? (value.effective.forced || launchedFixture ? .authorized : nil)
            return value
        }

        @MainActor private mutating func applyCommon() {
            raw[AppSettings.fastIntervalKey] = .integer(2)
            raw[AppSettings.appearanceKey] = .string("system")
            raw[AppSettings.snapshotMinutesKey] = .integer(180)
            let notify: Set<NotifyCategory> = [.protection, .disk, .battery, .backup, .updates]
            for category in SnapshotSettingsEvidence.categories {
                raw[category.defaultsKey] = .boolean(notify.contains(category))
            }
            if !effective.assessment.ignoredWakeHolderEntries.isEmpty {
                raw[AppSettings.ignoredWakeHoldersKey] = .data(Data("[]".utf8))
            }
            if effective.assessment.backupStaleDays != 2 { raw[AppSettings.backupStaleDaysKey] = .integer(2) }
            if effective.assessment.lowSpacePercent != 20 { raw[AppSettings.lowSpacePercentKey] = .integer(20) }
            if effective.assessment.claudeLogPath != nil { raw[AppSettings.claudeLogPathKey] = .absent }
            effective.assessment.ignoredWakeHolderEntries = []
            effective.assessment.backupStaleDays = 2
            effective.assessment.lowSpacePercent = 20
            effective.assessment.claudeLogPath = nil
            effective.fast = 2
            effective.appearance = .system
            effective.snapshot = 180
            effective.notify = notify
            effective.callback = false
        }

        @MainActor private mutating func applyPane(_ recipe: Recipe) {
            raw[AppSettings.rimProfileKey] = .string("2")
            raw[AppSettings.iphoneWifiKey] = .boolean(true)
            raw[AppSettings.iphoneAutoReadKey] = .boolean(true)
            raw[AppSettings.keepImportedArchivesKey] = .boolean(true)
            raw[AppSettings.iphoneKeepRequestedOnPhoneKey] = .boolean(false)
            raw[AppSettings.batteryShowsRawIPhoneKey] = .boolean(false)
            if effective.assessment.batteryShowsRawMac { raw[AppSettings.batteryShowsRawMacKey] = .boolean(false) }
            effective.assessment.batteryShowsRawMac = false
            effective.rim = .medium
            effective.wifi = true
            effective.autoRead = true
            effective.archives = true
            effective.requested = false
            effective.rawPhone = false
            effective.callback = true
            effective.authorization = recipe.override
        }

        @MainActor func printReading(state: String, phase: String) {
            let keys = raw.keys.sorted().map { "\($0)=\(raw[$0]!)" }.joined(separator: " ")
            let values = effective.readings.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
            let relevant = SnapshotSettingsEvidence.keys + [SnapshotSettingsEvidence.scrollerKey, "AppleLanguages", "AppleLocale"]
            let arguments = relevant.filter { self.arguments[$0] != .absent }.sorted()
                .map { "\($0)=\(self.arguments[$0])" }
            print("SETTINGS-PHASE state=\(state) phase=\(phase) application=\(keys) effective=\(values) arguments=\(arguments)")
        }
    }

    struct Row: Equatable {
        var name: String
        var width: CGFloat
        var frame: CGSize?
        var section: SettingsSection?
        var launch: AppLanguage?
        var backup: ClaudeBackupStatus?
        var devices: Int?
        var moveError: IPhoneModel.ArchiveFolderError?
        var oldApp: String?
        var rawAuthorization: NotificationAuthorization?
        var effectiveAuthorization: NotificationAuthorization?
    }

    private static func projection(name: String, width: CGFloat, pane: SnapshotSettings.Pane?) -> Row {
        Row(name: name, width: width, frame: pane?.frame, section: pane?.section, launch: pane?.launch,
            backup: pane?.model.claudeBackup, devices: pane?.phone.model.devices.count,
            moveError: pane?.phone.model.archiveFolderError, oldApp: pane?.oldApp?.url.path,
            rawAuthorization: NotificationCenterClient.fixtureStatusOverride,
            effectiveAuthorization: NotificationCenterClient.fixtureStatus)
    }

    private func matches(_ row: Row, name: String, baseline: Sample) -> Bool {
        guard let recipe = Recipe(state: name) else { return false }
        let section = recipe.section
        let expected = baseline.expected(.projected, recipe: recipe, launchedFixture: launchedFixture)
        let backup: ClaudeBackupStatus? = switch recipe {
        case .spinner, .backdrop, .missing: nil
        case .permission: .unreadable
        default: .lastSuccess(VisualFixture.referenceDate.addingTimeInterval(-7200))
        }
        return row == Row(name: name, width: recipe.width,
                          frame: section.map { _ in CGSize(width: 680, height: 420) },
                          section: section, launch: section.map { _ in recipe == .relaunch ? .ru : .en },
                          backup: backup, devices: section.map { $0 == .iphone ? 2 : 0 },
                          moveError: recipe == .moveFailed ? .couldNotMove(2) : nil, oldApp: recipe.oldAppPath,
                          rawAuthorization: expected.effective.authorization,
                          effectiveAuthorization: expected.effective.effectiveAuthorization)
    }

    private final class Occurrence {
        let state: String
        let recipe: Recipe
        let expectedPhases: [Phase]
        var samples: [(Phase, Sample)] = []
        var inputWitnesses: [WeakWitness] = []
        var viewWitnesses: [WeakWitness] = []
        weak var phone: IPhoneModel?
        weak var downloader: StubDownloader?
        weak var fetch: IPSWStubFetch?
        weak var host: NSView?
        weak var window: NSWindow?
        var owner: ObjectIdentifier?
        var placed: Placement?
        var activity = Activity()
        var frozen: Activity?
        var entrancesAtBuild: Int?
        var entrancesAtWrite: Int?

        init(state: String, recipe: Recipe, expectedPhases: [Phase]) {
            self.state = state
            self.recipe = recipe
            self.expectedPhases = expectedPhases
        }

        var baseline: Sample { samples[0].1 }
    }

    private(set) static var current: SnapshotSettingsEvidence?
    private let mode: Mode
    private let outside: Sample
    private let launchedFixture = ProcessInfo.processInfo.arguments.contains("-visualFixture")
    private let machine: Machine?
    private var savedObserver: ((SettingsView.SnapshotEvent) -> Void)?
    private var active: Occurrence?
    private var records: [Occurrence] = []
    private var errors: [String] = []
    private var checkedCount = 0
    private var shouldInject = true
    private var injections = 0
    private var quietEntrances: Int?
    private var outsideAfter: Sample?

    private init(_ mode: Mode) {
        self.mode = mode
        outside = Sample()
        machine = mode == .order ? Machine() : nil
    }

    static func install(_ mode: Mode) -> SnapshotSettingsEvidence {
        precondition(current == nil, "overlapping Settings evidence recorders")
        let evidence = SnapshotSettingsEvidence(mode)
        current = evidence
        if mode == .order {
            evidence.savedObserver = SettingsView.snapshotObserver
            SettingsView.snapshotObserver = { [weak evidence] event in evidence?.observe(event) }
            evidence.quietEntrances = DS3Appear.entranceStarts
        }
        return evidence
    }

    func close() {
        defer {
            if mode == .order { SettingsView.snapshotObserver = savedObserver }
            Self.current = nil
        }
        precondition(Self.current === self, "unpaired Settings evidence recorder")
        let after = outsideAfter ?? Sample()
        compare(after, outside.expected(.restored, recipe: .spinner, launchedFixture: launchedFixture),
                state: "invocation", phase: "after")
        #expect(active == nil && !records.isEmpty && checkedCount == records.count, "incomplete Settings evidence")
        for error in errors { Issue.record(Comment(rawValue: error)) }
        if mode == .order || mode == .failure(live: true) {
            outside.printReading(state: "invocation", phase: "before")
            for record in records {
                for (phase, sample) in record.samples { sample.printReading(state: record.state, phase: phase.rawValue) }
            }
            after.printReading(state: "invocation", phase: "after")
        }
    }

    private func compare(_ actual: Sample, _ expected: Sample, state: String, phase: String) {
        errors += actual.differences(from: expected).map { "Settings state=\(state) phase=\(phase) \($0)" }
    }

    private func reject(_ state: String, _ phase: String, _ key: String, actual: Any, expected: Any) {
        errors.append("Settings state=\(state) phase=\(phase) \(key) actual=\(actual) expected=\(expected)")
    }

    func begin(_ state: String) {
        guard active == nil, let recipe = Recipe(state: state) else {
            reject(state, "prePin", "active/recipe", actual: active?.state ?? "unknown recipe", expected: "new recipe")
            return
        }
        if mode == .order { checkRetired(at: state) }
        let phases: [Phase] = switch mode {
        case .inventory: [.prePin, .shared, .projected, .restored]
        case .failure: [.prePin, .shared, .prepared, .cleaned, .drained, .restored]
        case .order: [.prePin, .shared, .prepared, .build, .placement, .write, .cleaned, .drained, .restored]
        case .partial: [.prePin, .shared, .restored]
        }
        let occurrence = Occurrence(state: state, recipe: recipe, expectedPhases: phases)
        let actual = Sample()
        var expected = outside.expected(.prePin, recipe: recipe, launchedFixture: launchedFixture)
        if mode == .order || mode == .failure(live: true) {
            expected.arguments[Self.scrollerKey] = .string("WhenScrolling")
        }
        compare(actual, records.last?.baseline ?? expected, state: state, phase: Phase.prePin.rawValue)
        occurrence.samples.append((.prePin, actual))
        active = occurrence
    }

    @discardableResult
    private func sample(_ phase: Phase, _ state: String) -> Occurrence? {
        guard let active, active.state == state else {
            reject(state, phase.rawValue, "active", actual: active?.state ?? "none", expected: state)
            return nil
        }
        let index = active.samples.count
        guard index < active.expectedPhases.count, active.expectedPhases[index] == phase else {
            let expected = index < active.expectedPhases.count ? active.expectedPhases[index].rawValue : "none"
            reject(state, phase.rawValue, "next phase", actual: phase.rawValue, expected: expected)
            return nil
        }
        let actual = Sample()
        let expected = active.baseline.expected(phase, recipe: active.recipe, launchedFixture: launchedFixture)
        compare(actual, expected, state: state, phase: phase.rawValue)
        active.samples.append((phase, actual))
        return active
    }

    private enum Injection: Error, Equatable { case afterPins }

    func afterPins(_ state: String) throws {
        guard sample(.shared, state) != nil else { return }
        if mode == .partial && shouldInject {
            shouldInject = false
            injections += 1
            throw Injection.afterPins
        }
    }

    func restored(_ state: String) {
        guard let record = sample(.restored, state) else { return }
        if mode == .order { checkQuiet(record, phase: "restored") }
        records.append(record)
        active = nil
    }

    func row(name: String, width: CGFloat, pane: SnapshotSettings.Pane?) -> Row {
        sample(.projected, name)
        return Self.projection(name: name, width: width, pane: pane)
    }

    func checkInventory(_ rows: [Row], names: [String]) {
        let completed = Array(records.dropFirst(checkedCount))
        func passing(_ rows: [Row]) -> Bool {
            guard rows.count == names.count, completed.map(\.state) == names else { return false }
            return zip(rows, completed).allSatisfy { row, record in
                matches(row, name: record.state, baseline: record.baseline)
            }
        }
        #expect(names.count == 13 && passing(rows))
        checkedCount += completed.count
        guard passing(rows) else { return }
        #expect(!passing(Array(rows.dropLast())))
        func rejectRow(_ index: Int, _ change: (inout Row) -> Void) {
            var changed = rows
            change(&changed[index])
            #expect(!passing(changed), "Settings row mutation accepted at \(index)")
        }
        rejectRow(3) { $0 = rows[2] }
        for index in [0, 1, 2] { rejectRow(index) { $0.width += 1 } }
        rejectRow(2) { $0.frame?.width += 1 }
        rejectRow(2) { $0.frame?.height += 1 }
        for (target, source) in [(4, 5), (5, 4)] {
            rejectRow(target) {
                $0.rawAuthorization = rows[source].rawAuthorization
                $0.effectiveAuthorization = rows[source].effectiveAuthorization
            }
        }
        rejectRow(4) { $0.rawAuthorization = .authorized }
        rejectRow(5) { $0.effectiveAuthorization = .authorized }
        rejectRow(3) { $0.launch = rows[2].launch }
        rejectRow(7) { $0.backup = rows[8].backup }
        rejectRow(8) { $0.backup = rows[6].backup }
        rejectRow(6) { $0.backup = rows[7].backup }
        rejectRow(10) { $0.moveError = rows[9].moveError }

        let record = completed[4]
        let expected = record.baseline.expected(.projected, recipe: record.recipe, launchedFixture: launchedFixture)
        var changed = record.samples[2].1
        #expect(changed.differences(from: expected).isEmpty)
        changed.raw[AppSettings.orbsEnabledKey] = .integer(1)
        #expect(!changed.differences(from: expected).isEmpty)
        changed = record.samples[2].1
        changed.effective.orbs = false
        #expect(!changed.differences(from: expected).isEmpty)
    }

    private final class EntryProbe: SnapshotContentInputs.Observer {
        var entries: [String] = []
        var leaves: [String] = []
        var seeds = 0

        func didEnter(_ state: String) { entries.append(state) }
        func didLeave(_ state: String) { leaves.append(state) }
        func didSeed(_ model: AppModel) { seeds += 1 }
    }

    static func checkPartialEntry(_ inputs: SnapshotContentInputs, state: String) throws {
        let evidence = install(.partial)
        defer { evidence.close() }
        let observer = EntryProbe()
        try SnapshotContentInputs.$observer.withValue(observer) {
            do {
                try inputs.enter(state)
                Issue.record("partial Settings entry returned instead of throwing")
                return
            } catch {
                #expect((error as? Injection) == .afterPins)
            }
            #expect(evidence.injections == 1 && observer.entries.isEmpty && observer.seeds == 0)
            #expect(observer.leaves == [state] && evidence.records.map(\.state) == [state])
            evidence.compare(Sample(), evidence.outside, state: state, phase: "catch")
            inputs.leave()
            #expect(observer.leaves == [state] && evidence.records.count == 1)
            try inputs.enter(state)
            inputs.leave()
            #expect(evidence.injections == 1 && observer.entries == [state] && observer.seeds == 0)
            #expect(observer.leaves == [state, state] && evidence.records.map(\.state) == [state, state])
            evidence.checkedCount = 2
        }
    }

    func checkFailure(_ state: String) {
        #expect(records.map(\.state) == [state] && records.first?.placed == nil)
        #expect(records.first?.activity == Activity())
        checkedCount = 1
    }

    private final class WeakWitness {
        let name: String
        weak var object: AnyObject?

        init(_ name: String, _ object: AnyObject) {
            self.name = name
            self.object = object
        }
    }

    private struct Machine: Equatable {
        let calendar: Calendar
        let day: Date
        let reduceMotion: Bool

        @MainActor init() {
            calendar = .current
            day = calendar.startOfDay(for: Date())
            reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }
    }

    private struct Orb: Equatable {
        var size: CGSize
        var scale: CGFloat
        var hasContents: Bool
    }

    private struct Placement {
        var dates: [Date]
        var orbs: [[Orb]]
    }

    private struct Activity: Equatable {
        var preparations = 0
        var builds = 0
        var login = 0
        var requests = 0
        var completions = 0
        var oldApp = 0
        var animations: [SettingsView.SnapshotAnimation: Int] = [:]
        var notificationResults: [String: Int] = [:]
        var downloads = 0
        var fetches = 0
        var versions: [String: Int] = [:]
        var paths: [String: [String: Int]] = [:]
        var staleOwners = 0
        var lateEvents = 0
    }

    func prepared(_ state: String, pane: SnapshotSettings.Pane?) {
        guard let record = sample(.prepared, state) else { return }
        if mode == .order { record.activity.preparations += 1 }
        let row = Self.projection(name: state, width: record.recipe.width, pane: pane)
        if !matches(row, name: state, baseline: record.baseline) {
            reject(state, "prepared", "builder inputs", actual: row, expected: record.recipe)
        }
        if let pane {
            record.phone = pane.phone.model
            record.downloader = pane.phone.firmware.downloader
            record.fetch = pane.phone.firmware.fetch
            record.owner = ObjectIdentifier(pane.model)
            record.inputWitnesses = [
                WeakWitness("app model", pane.model), WeakWitness("phone model", pane.phone.model),
                WeakWitness("phone store", pane.phone.store), WeakWitness("log types", pane.phone.types),
                WeakWitness("firmware", pane.phone.firmware.model),
                WeakWitness("downloader", pane.phone.firmware.downloader), WeakWitness("fetch", pane.phone.firmware.fetch)
            ]
        }
    }

    func build(_ state: String) {
        guard let record = sample(.build, state) else { return }
        record.activity.builds += 1
        record.entrancesAtBuild = DS3Appear.entranceStarts
        checkEntranceCount(at: state)
    }

    func placed(_ state: String, host: NSView, window: NSWindow) {
        guard let record = sample(.placement, state), let machine else { return }
        record.host = host
        record.window = window
        record.viewWitnesses = [WeakWitness("host", host), WeakWitness("window", window)]
        var dates: [Date] = []
        var orbs: [[Orb]] = []
        func inspect(_ view: NSView) {
            if let picker = view as? NSDatePicker {
                record.viewWitnesses.append(WeakWitness("time picker", picker))
                if picker.datePickerElements != .hourMinute || picker.window !== window {
                    reject(state, "placement", "picker", actual: picker.datePickerElements, expected: "attached hourMinute")
                }
                dates.append(picker.dateValue)
            }
            if let orbView = view as? DS3OrbView {
                record.viewWitnesses.append(WeakWitness("orb view", orbView))
                let containers = orbView.layer?.sublayers ?? []
                if containers.count != 1 || orbView.window !== window {
                    reject(state, "placement", "orb container count", actual: containers.count, expected: "one attached container")
                }
                orbs.append((containers.first?.sublayers ?? []).map {
                    Orb(size: $0.bounds.size, scale: $0.contentsScale, hasContents: $0.contents != nil)
                })
            }
            for child in view.subviews { inspect(child) }
        }
        inspect(host)
        record.placed = Placement(dates: dates, orbs: orbs)
        let expectedDates = record.recipe.section == .monitoring ? 1 : 0
        if dates.count != expectedDates {
            reject(state, "placement", "time picker count", actual: dates.count, expected: expectedDates)
        }
        for date in dates {
            let values = machine.calendar.dateComponents([.hour, .minute], from: date)
            if machine.calendar.startOfDay(for: date) != machine.day || values.hour != 3 || values.minute != 0 {
                reject(state, "placement", "time picker", actual: "\(date) \(values)", expected: "\(machine.day), local 03:00")
            }
        }
        let pinned = record.baseline.expected(.placement, recipe: record.recipe, launchedFixture: launchedFixture).effective.orbs
        let expected = Self.expectedOrbs(for: record.recipe, reduceMotion: machine.reduceMotion, enabled: pinned)
        if !Self.matchesOrbs(orbs, recipe: record.recipe, reduceMotion: machine.reduceMotion, enabled: pinned) {
            reject(state, "placement", "orbs", actual: orbs, expected: expected)
        }
    }

    private static func expectedOrbs(for recipe: Recipe, reduceMotion: Bool, enabled: Bool) -> [[Orb]] {
        guard recipe != .spinner, !reduceMotion, enabled else { return [] }
        let diameters: [CGFloat] = recipe == .backdrop ? [780, 580, 420] : [520, 460, 380]
        return [diameters.map { diameter in
            let side: CGFloat = 1.4 * diameter
            return Orb(size: CGSize(width: side, height: side), scale: 2, hasContents: true)
        }]
    }

    private static func matchesOrbs(_ actual: [[Orb]], recipe: Recipe, reduceMotion: Bool, enabled: Bool) -> Bool {
        actual == expectedOrbs(for: recipe, reduceMotion: reduceMotion, enabled: enabled)
    }

    private func checkOrbControls() {
        guard let machine else { return }
        for recipe in [Recipe.backdrop, .general] {
            guard let actual = records.first(where: { $0.recipe == recipe })?.placed?.orbs else {
                Issue.record("missing live Settings orb family for controls")
                continue
            }
            #expect(Self.matchesOrbs(actual, recipe: recipe, reduceMotion: machine.reduceMotion, enabled: true))
            #expect(!Self.matchesOrbs(actual, recipe: recipe, reduceMotion: !machine.reduceMotion, enabled: true))
            let visiblePanes = machine.reduceMotion ? Self.expectedOrbs(for: recipe, reduceMotion: false, enabled: true) : actual
            guard var layers = visiblePanes.first, !layers.isEmpty else {
                Issue.record("missing Settings orb layers for controls")
                continue
            }
            let other: Recipe = recipe == .backdrop ? .general : .backdrop
            #expect(!Self.matchesOrbs(visiblePanes, recipe: other, reduceMotion: false, enabled: true))
            #expect(!Self.matchesOrbs([], recipe: recipe, reduceMotion: false, enabled: true))
            #expect(!Self.matchesOrbs(visiblePanes + visiblePanes, recipe: recipe, reduceMotion: false, enabled: true))
            layers[0].hasContents = false
            #expect(!Self.matchesOrbs([layers], recipe: recipe, reduceMotion: false, enabled: true))
        }
    }

    private func observe(_ event: SettingsView.SnapshotEvent) {
        let owner: ObjectIdentifier?
        switch event {
        case .login(let id, _), .notificationRequest(let id), .notificationCompletion(let id, _),
             .oldApp(let id, _), .animation(let id, _), .version(let id, _): owner = id
        case .path: owner = nil
        }
        guard let active, active.entrancesAtBuild != nil, active.frozen == nil, active.recipe.section != nil,
              active.placed == nil || (active.host?.window != nil && active.host?.window === active.window) else {
            let retired = owner.flatMap { id in records.last(where: { $0.owner == id }) }
            (retired ?? active ?? records.last)?.activity.lateEvents += 1
            reject(retired?.state ?? active?.state ?? "none", "mount", "event", actual: event, expected: "attached Settings work")
            return
        }
        if let owner, active.owner != owner {
            active.activity.staleOwners += 1
            records.last(where: { $0.owner == owner })?.activity.staleOwners += 1
            reject(active.state, "mount", "model identity", actual: owner, expected: String(describing: active.owner))
            return
        }
        switch event {
        case .login(_, let status):
            active.activity.login += 1
            if status != .enabled { reject(active.state, "mount", "login status", actual: status, expected: "enabled") }
        case .notificationRequest:
            active.activity.requests += 1
        case .notificationCompletion(_, let value):
            active.activity.completions += 1
            active.activity.notificationResults[String(describing: value), default: 0] += 1
            let expected = active.recipe.override ?? .authorized
            if value != expected || active.activity.completions > active.activity.requests {
                reject(active.state, "mount", "notification completion", actual: value, expected: "paired \(expected)")
            }
        case .oldApp(_, let path):
            active.activity.oldApp += 1
            if path != active.recipe.oldAppPath {
                reject(active.state, "mount", "old app refresh", actual: path as Any, expected: active.recipe.oldAppPath as Any)
            }
        case .animation(_, let row):
            active.activity.animations[row, default: 0] += 1
        case .version(_, let value):
            active.activity.versions[value, default: 0] += 1
        case .path(let raw, let display):
            active.activity.paths[raw, default: [:]][display, default: 0] += 1
        }
    }

    private func checkConsumedText(_ record: Occurrence) {
        let recipe = record.recipe
        let expectedVersion: String? = if recipe.section == .about {
            Self.bundleVersion()
        } else {
            nil
        }
        let versions = Set(record.activity.versions.keys)
        let expectedVersions = Set([expectedVersion].compactMap { $0 })
        if versions != expectedVersions {
            reject(record.state, "write", "consumed version", actual: versions, expected: expectedVersions)
        }
        // validateProcess checks that both names identify the same disposable home.
        // Match the spelling Foundation uses when constructing the displayed paths.
        let fixed = NSHomeDirectory()
        let paths: [String: String] = switch recipe.section {
        case .about:
            if let old = recipe.oldAppPath {
                [fixed + "/Library/Application Support/Moonport": "~/Library/Application Support/Moonport", old: old]
            } else {
                [fixed + "/Library/Application Support/Moonport": "~/Library/Application Support/Moonport"]
            }
        case .iphone:
            ["/Users/fixture/Documents/Moonport/iPhone": "/Users/fixture/Documents/Moonport/iPhone"]
        case .backup:
            [fixed + "/Library/Logs/claude-backup.log": "~/Library/Logs/claude-backup.log"]
        default: [:]
        }
        let actualPaths = record.activity.paths.mapValues { Set($0.keys) }
        let expectedPaths = paths.mapValues { Set([$0]) }
        if actualPaths != expectedPaths {
            reject(record.state, "write", "consumed path", actual: actualPaths, expected: expectedPaths)
        }
    }

    private static func bundleVersion() -> String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        return build.isEmpty || short.hasPrefix(build) ? short : "\(short) (\(build))"
    }

    private func isFrozen(_ actual: Activity, against expected: Activity) -> Bool {
        actual == expected && actual.lateEvents == 0 && actual.staleOwners == 0
    }

    private func sampleServices(_ record: Occurrence, phase: String) {
        if let downloader = record.downloader { record.activity.downloads = downloader.calls.count }
        if let fetch = record.fetch { record.activity.fetches = fetch.requests.count }
        if record.activity.downloads != 0 || record.activity.fetches != 0 {
            reject(record.state, phase, "stub calls", actual: [record.activity.downloads, record.activity.fetches], expected: [0, 0])
        }
    }

    func write(_ state: String) {
        guard let record = sample(.write, state) else { return }
        sampleServices(record, phase: "write")
        let activity = record.activity
        if record.host?.window != nil || record.host?.superview != nil || record.window?.contentView != nil
            || record.window?.isVisible == true {
            reject(state, "write", "hierarchy", actual: "still attached", expected: "detached and closed")
        }
        if let phone = record.phone {
            let isActive = phone.devices.contains {
                phone.isPolling(deviceKey: $0.id) || phone.isLiveBatteryRunning(deviceKey: $0.id)
            }
            if isActive || phone.archiveFolderBusy {
                reject(state, "write", "phone activity", actual: "busy", expected: "idle")
            }
        }
        if record.recipe.section != nil {
            let releasedInputs = record.inputWitnesses.filter { $0.object == nil }.map(\.name)
            if record.inputWitnesses.isEmpty || !releasedInputs.isEmpty {
                reject(state, "write", "released inputs", actual: releasedInputs, expected: "inputs alive through write")
            }
            if activity.login == 0 || activity.oldApp == 0 || activity.requests == 0
                || activity.requests != activity.completions || activity.animations[.authorization] != activity.completions {
                reject(state, "write", "mounted refresh", actual: activity, expected: "login, old app and paired notification refresh")
            }
        } else if activity.login + activity.oldApp + activity.requests + activity.completions != 0 || !activity.animations.isEmpty {
            reject(state, "write", "decoration work", actual: activity, expected: "no Settings work")
        }
        checkConsumedText(record)
        record.frozen = activity
        let entrances = DS3Appear.entranceStarts
        record.entrancesAtWrite = entrances
        quietEntrances = entrances
    }

    func clean(_ state: String) {
        guard let record = sample(.cleaned, state) else { return }
        sampleServices(record, phase: "cleaned")
        if mode == .order { checkQuiet(record, phase: "cleaned") }
    }

    func drained(_ state: String) {
        guard let record = sample(.drained, state) else { return }
        checkReleased(record, phase: "drained")
        if mode == .order { checkQuiet(record, phase: "drained") }
    }

    private func checkReleased(_ record: Occurrence, phase: String) {
        sampleServices(record, phase: phase)
        let survivors = (record.inputWitnesses + record.viewWitnesses).filter { $0.object != nil }.map(\.name)
        if !survivors.isEmpty { reject(record.state, phase, "survivors", actual: survivors, expected: "none") }
    }

    private func checkEntranceCount(at state: String) {
        let entrances = DS3Appear.entranceStarts
        if quietEntrances != entrances {
            reject(state, "detached", "DS3Appear starts", actual: entrances, expected: quietEntrances as Any)
        }
    }

    private func checkQuiet(_ record: Occurrence, phase: String) {
        checkEntranceCount(at: record.state)
        if record.frozen.map({ isFrozen(record.activity, against: $0) }) != true {
            reject(record.state, phase, "detached activity", actual: record.activity, expected: record.frozen as Any)
        }
    }

    private func checkRetired(at state: String) {
        checkEntranceCount(at: state)
        for record in records {
            checkReleased(record, phase: state)
            if record.samples.map({ $0.0 }) != record.expectedPhases || record.activity.preparations != 1
                || record.activity.builds != 1 || record.frozen.map({ isFrozen(record.activity, against: $0) }) != true {
                reject(record.state, state, "sealed events", actual: record.activity, expected: record.frozen as Any)
            }
        }
    }

    private final class RunLoopPass {
        var depth = 0
        var phases: [CFRunLoopActivity] = []

        func record(_ phase: CFRunLoopActivity) {
            if phase == .entry { depth += 1 }
            if depth == 1 { phases.append(phase) }
            if phase == .exit { depth -= 1 }
        }

        static func completed(_ phases: [CFRunLoopActivity], depth: Int, result: CFRunLoopRunResult) -> Bool {
            result == .timedOut && depth == 0 && phases.first == .entry && phases.last == .exit
                && phases.filter { $0 == .entry }.count == 1 && phases.filter { $0 == .exit }.count == 1
                && phases.contains(.beforeSources)
        }
    }

    func checkNextTurn(states: [String]) {
        checkedCount = states.count
        #expect(mode == .order && active == nil && records.map(\.state) == states)
        checkRetired(at: "before run loop")
        guard Thread.isMainThread, let loop = CFRunLoopGetMain(), CFRunLoopGetCurrent() === loop else {
            Issue.record("Settings evidence requires the main run loop")
            return
        }
        let pass = RunLoopPass()
        let activities = CFRunLoopActivity.entry.rawValue | CFRunLoopActivity.beforeSources.rawValue | CFRunLoopActivity.exit.rawValue
        guard let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0, { _, phase in
            pass.record(phase)
        }) else {
            Issue.record("Settings run-loop observer was unavailable")
            return
        }
        CFRunLoopAddObserver(loop, observer, .defaultMode)
        defer {
            CFRunLoopRemoveObserver(loop, observer, .defaultMode)
            CFRunLoopObserverInvalidate(observer)
        }
        let result = CFRunLoopRunInMode(.defaultMode, 0, false)
        print("SETTINGS-NEXT-TURN phases=\(pass.phases) depth=\(pass.depth) result=\(result)")
        #expect(RunLoopPass.completed(pass.phases, depth: pass.depth, result: result))
        #expect(!RunLoopPass.completed(pass.phases.filter { $0 != .beforeSources }, depth: pass.depth, result: result))
        checkRetired(at: "after run loop")
        outsideAfter = Sample()
        let after = Machine()
        #expect(machine == after)
        print("SETTINGS-MACHINE before=\(String(describing: machine)) after=\(after)")
        checkOrbControls()
        for record in records {
            let dates = record.placed?.dates ?? []
            let components = dates.map { after.calendar.dateComponents([.year, .month, .day, .hour, .minute], from: $0) }
            print("SETTINGS-MOUNT state=\(record.state) dates=\(dates) components=\(components) "
                  + "orbs=\(record.placed?.orbs ?? []) DS3Appear=\(String(describing: record.entrancesAtBuild))"
                  + "->\(String(describing: record.entrancesAtWrite)) activity=\(record.activity)")
        }
        guard let frozen = records.first(where: { $0.recipe.section != nil })?.frozen else {
            Issue.record("missing frozen Settings activity for controls")
            return
        }
        #expect(isFrozen(frozen, against: frozen))
        var changed = frozen
        changed.completions += 1
        #expect(!isFrozen(changed, against: frozen))
        changed = frozen
        changed.animations[.authorization, default: 0] += 1
        #expect(!isFrozen(changed, against: frozen))
        changed = frozen
        changed.staleOwners += 1
        #expect(!isFrozen(changed, against: frozen))
    }
}
