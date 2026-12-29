import Foundation
import Testing
@testable import Moonport

@MainActor
enum SnapshotIPhoneArguments {
    struct SnapshotFacts: Equatable {
        let udid: String
        let name: String
        let marketingName: String?
        let productType: String?
        let version: String?
        let build: String?
        let color: String?
        let battery: BatteryDetail?
        let batteryRead: Bool
        let diagnostics: IPhoneReadDiagnostics

        init(_ snapshot: IPhoneSnapshot) {
            udid = snapshot.udid
            name = snapshot.name
            marketingName = snapshot.marketingName
            productType = snapshot.productType
            version = snapshot.osVersion
            build = snapshot.build
            color = snapshot.enclosureColor
            battery = snapshot.battery
            batteryRead = snapshot.batteryRead
            diagnostics = snapshot.diagnostics
        }
    }

    struct ModelFacts: Equatable {
        enum ImportResult: Equatable {
            case success(String, ImportSummary)
            case failure(ImportError)
        }

        struct Download: Equatable {
            let build: IPSWBuild
            let phase: IPSWDownloadPhase
        }

        let phone: ObjectIdentifier
        let firmware: ObjectIdentifier
        let records: [IPhoneDeviceRecord]
        let snapshots: [String: SnapshotFacts]
        let connected: [String: IPhoneHandle]
        let logs: [String: [IPhoneLogEntry]]
        let archives: [String: [IPhoneLogEntry]]
        let logsLoading: [String: IPhoneHandle]
        let identityLoading: [String: IPhoneHandle]
        let storage: [String: IPhoneStorageRead]
        let logActions: [String: IPhoneModel.LogActionState]
        let requests: [String: SysdiagnoseRequestPhase]
        let cleanup: [String: PhoneCleanup]
        let importing: [String: ImportProgress]
        let importResults: [String: ImportResult]
        let trashFailed: [String: String]
        let apple: [String: IPSWModel.Lookup<IPSWAppleTarget?>]
        let thirdParty: [String: IPSWModel.Lookup<IPSWThirdParty>]
        let download: Download?
        let gone: URL?
        let stoppedAt: Date?

        @MainActor init(_ model: IPhoneModel) {
            phone = ObjectIdentifier(model)
            firmware = ObjectIdentifier(model.ipsw)
            records = model.devices
            snapshots = model.lastSnapshot.mapValues(SnapshotFacts.init)
            connected = model.connected
            logs = model.logs
            archives = model.archiveLogs
            logsLoading = Self.loading(model.logsLoading, connected: model.connected)
            identityLoading = Self.loading(model.identityLoading, connected: model.connected)
            storage = model.storage
            logActions = model.logAction
            requests = model.sysdiagnoseRequest
            cleanup = model.phoneCleanup
            importing = model.importing
            importResults = model.importResult.mapValues {
                switch $0 {
                case .success(let output): .success(output.name, output.summary)
                case .failure(let error): .failure(error)
                }
            }
            trashFailed = model.keptTrashFailed
            apple = model.ipsw.apple
            thirdParty = model.ipsw.ipswMe
            download = model.ipsw.download.map { Download(build: $0.build, phase: $0.phase) }
            gone = model.ipsw.goneFile
            stoppedAt = model.ipsw.stoppedAt
        }

        private static func loading(_ reads: InFlightReads<IPhoneHandle>,
                                    connected: [String: IPhoneHandle]) -> [String: IPhoneHandle] {
            connected.filter { key, handle in
                var copy = reads
                return copy.begin(key, handle: handle) == nil
            }
        }
    }

    enum Value: Equatable {
        case record(IPhoneDeviceRecord?)
        case snapshot(SnapshotFacts?)
        case points([BatteryPoint])
        case model(ModelFacts)
        case string(String?)
        case asking(Bool)
        case hover(Int?)
        case range(IPhoneHistoryRange)
        case historyView(IPhoneBatteryHistoryCard.HistoryView)
        case logSource(IPhoneLogsCard.Source)
        case logCategory(LogCategory?)
        case confirm(IPSWConfirm)
        case invalid(String)
    }

    struct Event: Equatable {
        let label: String
        var value: Value

        init(_ label: String, _ value: Value) {
            self.label = label
            self.value = value
        }
    }

    @MainActor
    private final class Recorder: Sendable {
        var expected: [Event]?
        var observed: [Event] = []
        var mismatches: [Int] = []
    }

    @TaskLocal private static var recorder: Recorder?

    static func withRecording(_ body: () throws -> Void) rethrows {
        let recording = Recorder()
        try $recorder.withValue(recording) {
            defer { #expect(recording.expected == nil && recording.observed.isEmpty) }
            try body()
        }
    }

    static func begin(_ fixture: SnapshotIPhone.Fixture) {
        guard let recorder else { return }
        #expect(recorder.expected == nil)
        recorder.expected = expected(fixture)
    }

    static func pass<T>(_ label: String, _ value: T, matches: ((T) -> Bool)? = nil) -> T {
        guard let recorder else { return value }
        guard let expected = recorder.expected else {
            Issue.record("iPhone argument \(label) evaluated outside a build")
            return value
        }
        let payload = matches?(value) == false ? .invalid(String(describing: value)) : evidence(label, value)
        let index = recorder.observed.count
        let event = Event(label, payload)
        if !matchesEvent(event, at: index, expected: expected) { recorder.mismatches.append(index) }
        recorder.observed.append(event)
        return value
    }

    private static func evidence<T>(_ label: String, _ value: T) -> Value {
        switch label {
        case "record":
            if let record = value as? IPhoneDeviceRecord? { return .record(record) }
        case "snapshot":
            if let snapshot = value as? IPhoneSnapshot? { return .snapshot(snapshot.map(SnapshotFacts.init)) }
        case "points":
            if let points = value as? [BatteryPoint] { return .points(points) }
        case "model":
            if let model = value as? IPhoneModel { return .model(ModelFacts(model)) }
        case "deviceKey", "initialMenuKey", "initialExpanded", "pendingKey":
            if let string = value as? String? { return .string(string) }
        case "initialMenuAsking":
            if let asking = value as? Bool { return .asking(asking) }
        case "initialHover":
            if let hover = value as? Int? { return .hover(hover) }
        case "initialRange":
            if let range = value as? IPhoneHistoryRange { return .range(range) }
        case "initialView.table":
            if let view = value as? IPhoneBatteryHistoryCard.HistoryView { return .historyView(view) }
        case "initialSource.archive":
            if let source = value as? IPhoneLogsCard.Source { return .logSource(source) }
        case let category where category.hasPrefix("initialCategory."):
            if let category = value as? LogCategory? { return .logCategory(category) }
        case "c":
            if let confirmation = value as? IPSWConfirm { return .confirm(confirmation) }
        default:
            break
        }
        return .invalid(String(describing: value))
    }

    private static func matchesEvent(_ event: Event, at index: Int, expected: [Event]) -> Bool {
        expected.indices.contains(index) && event == expected[index]
    }

    static func compare(_ observed: [Event], with expected: [Event]) -> Bool {
        observed.count == expected.count && observed.enumerated().allSatisfy {
            matchesEvent($0.element, at: $0.offset, expected: expected)
        }
    }

    /// The same recording and comparison as the real builder, without emitting issues for deliberate mismatches.
    static func compare(_ expected: [Event], recording body: () -> Void) -> Bool {
        let recording = Recorder()
        recording.expected = expected
        return $recorder.withValue(recording) {
            body()
            return recording.mismatches.isEmpty && compare(recording.observed, with: expected)
        }
    }

    static func finish(_ name: String) {
        guard let recorder else { return }
        guard let expected = recorder.expected else {
            Issue.record("iPhone arguments missing build for \(name)")
            return
        }
        let observed = recorder.observed
        defer {
            recorder.expected = nil
            recorder.observed.removeAll()
            recorder.mismatches.removeAll()
        }
        #expect(recorder.mismatches.isEmpty && compare(observed, with: expected),
                "iPhone arguments for \(name), observed \(observed.count) of \(expected.count), mismatches \(recorder.mismatches)")
        for (index, event) in observed.enumerated() {
            print("IPHONE-ARGUMENT state=\(name) slot=\(index) \(event.label)=\(event.value)")
        }

        guard !observed.isEmpty else { return }
        var missing = observed
        missing.removeFirst()
        #expect(!compare(missing, with: expected))
        #expect(!compare([observed[0]] + observed, with: expected))
        let swaps: [(Int, Int)]
        if name.hasPrefix("content-iphone-tile-health-"), observed.count == 6 {
            swaps = [(0, 2)]
        } else if name.hasPrefix("content-iphone-firmware-confirm-"), observed.count == 3 {
            swaps = [(0, 1), (0, 2), (1, 2)]
        } else {
            swaps = []
        }
        for (first, second) in swaps {
            var exchanged = observed
            exchanged[first].value = observed[second].value
            exchanged[second].value = observed[first].value
            #expect(!compare(exchanged, with: expected))
        }
        let mutations: [(String, Value)] = [
            ("initialRange", .range(.all)),
            ("deviceKey", .string("unexpected device key")),
            ("pendingKey", .string("unexpected pending ID")),
        ]
        for (label, value) in mutations {
            if let index = observed.firstIndex(where: { $0.label == label }) {
                var altered = observed
                altered[index].value = value
                #expect(!compare(altered, with: expected))
            }
        }
    }

    private static func expected(_ fixture: SnapshotIPhone.Fixture) -> [Event] {
        typealias Role = SnapshotIPhone.Role
        var events: [Event] = []
        let alex = IPhoneModel.fixtureAlexKey
        let sam = IPhoneModel.fixtureSamKey

        func model(_ role: Role) -> IPhoneModel { fixture.seeds.first { $0.role == role }!.model }
        func add(_ label: String, _ value: Value) { events.append(Event(label, value)) }
        func pair(_ record: IPhoneDeviceRecord?, _ snapshot: IPhoneSnapshot?) {
            add("record", .record(record))
            add("snapshot", .snapshot(snapshot.map(SnapshotFacts.init)))
        }
        func points(_ value: [BatteryPoint]) { add("points", .points(value)) }
        func range(_ value: IPhoneHistoryRange) { add("initialRange", .range(value)) }
        func table() { add("initialView.table", .historyView(.table)) }
        func archive() { add("initialSource.archive", .logSource(.archive)) }
        func category(_ value: LogCategory) { add("initialCategory.\(value)", .logCategory(value)) }
        func expanded(_ id: String?) { add("initialExpanded", .string(id)) }
        func card(_ role: Role, key: String = IPhoneModel.fixtureAlexKey, label: String = "deviceKey") {
            add("model", .model(ModelFacts(model(role))))
            add(label, .string(key))
        }

        switch fixture.entry.kind {
        case .tiles:
            let source = model(.tiles)
            let record = source.devices.first { $0.id == alex }
            let snapshot = source.lastSnapshot[alex]
            #expect(record != nil && snapshot != nil)
            for value in [nil, nil, nil, snapshot, nil, snapshot] { pair(record, value) }
            pair(source.devices.first { $0.id == sam }, nil)
        case .tileHealth:
            let source = model(.tileHealth).devices.first { $0.id == sam }!
            #expect(!source.battery.isEmpty)
            for threshold in [76, 80] {
                var record = source
                for index in record.battery.indices { record.battery[index].healthPercent = threshold }
                pair(record, nil)
            }
            var live = source
            for index in live.battery.indices { live.battery[index].source = "live" }
            pair(live, nil)
        case .menu:
            card(.menuAlex, key: alex, label: "initialMenuKey")
            add("initialMenuAsking", .asking(true))
        case .menuNarrow:
            card(.menuSam, key: sam, label: "initialMenuKey")
        case .battery:
            pair(fixture.alexRecord, nil)
            pair(nil, nil)
            pair(fixture.alexRecord, fixture.noBattery)
            for tone in fixture.tones { pair(fixture.alexRecord, tone) }
            pair(fixture.alexRecord, fixture.snapshot)
            pair(fixture.estimate, fixture.snapshot)
            pair(fixture.estimate, nil)
        case .history:
            points(model(.history).devices.first { $0.id == alex }!.battery)
            add("initialHover", .hover(100))
            points(model(.history).devices.first { $0.id == sam }!.battery)
            table()
            points([])
        case .historyRanges:
            let source = model(.historyRanges)
            let alexPoints = source.devices.first { $0.id == alex }!.battery
            points(alexPoints)
            range(.month)
            points(alexPoints)
            range(.quarter)
            points(source.devices.first { $0.id == sam }!.battery)
            table()
            range(.year)
        case .historySparse:
            func point(_ day: String, _ health: Int?, _ cycles: Int, _ source: String) -> BatteryPoint {
                BatteryPoint(day: day, cycles: cycles, healthPercent: health, maxCapacityMAh: nil,
                             designCapacityMAh: 5030, source: source)
            }
            let last = point("2026-01-15", 98, 269, "live")
            let sparse = [point("2025-06-02", 100, 40, "import"), point("2025-09-14", 99, 120, "import"), last]
            points(sparse)
            range(.month)
            points(sparse)
            range(.halfYear)
            points([point("2026-01-13", nil, 260, "live"), point("2026-01-15", nil, 269, "live")])
            points([last])
        case .logs:
            card(.logsArchive)
            archive()
            for role in [Role.logsLoading, .logsDisconnected, .logsEmpty, .logsPending] { card(role) }
        case .logsActions:
            let entries = model(.actionsLiveLookup).logs[alex]!
            let grouped = IPhoneData.grouped(entries)
            let pending = grouped.first { $0.0 == .diskWrites }?.1.first?.id
            card(.actionsOpen)
            expanded(grouped.first { $0.0 == .appCrash }?.1.first?.id)
            card(.actionsCopyFailed)
            category(.exceptionFault)
            expanded(entries.first { $0.id.hasPrefix("/ExcUserFault_Telegram-") }?.id)
            card(.actionsConsoleFailed)
            category(.jetsam)
            expanded(entries.first { $0.id.hasPrefix("/JetsamEvent-") }?.id)
            card(.actionsSaving)
            category(.other)
            expanded(entries.first { $0.id.hasSuffix(".tar.gz") }?.id)
            add("pendingKey", .string(pending))
            card(.actionsPending)
            category(.pending)
            expanded(pending)
            #expect(model(.actionsPending).logs[alex]?.contains { $0.id == pending && $0.category == .pending } == true)
            card(.actionsArchive)
            archive()
            expanded(model(.actionsArchiveLookup).archiveLogs[alex]?.first?.id)
        case .imports, .identity, .firmware, .firmwareDownload, .firmwareDownloadResume, .firmwareNarrow:
            for role in fixture.entry.roles {
                let key = [Role.firmwareSam, .downloadBusySam, .resumeSam].contains(role) ? sam : alex
                card(role, key: key)
            }
        case .firmwareConfirm:
            for role in [Role.confirm, .confirmLow, .confirmBlocked] {
                if case .ready(let value)? = model(role).ipsw.confirm {
                    add("c", .confirm(value))
                } else {
                    Issue.record("missing independent confirmation for \(role)")
                }
            }
        case .notices, .dialogs:
            break
        }
        return events
    }
}
