// Engine/VisualFixture.swift
// VISUAL-COVERAGE: a pure, fixed dataset used both by the real app (via a launch
// argument, `AppModel+VisualFixture.swift`) and by the offscreen content
// render stage (`Tests/MoonportTests/ContentSnapshotTests.swift`), so `main-*` and every
// `content-*` visual reference is built from the same deterministic input
// instead of live machine state. No `Date()`, no random — only the user's
// home-directory path (needed so home-relative paths look real).

import Foundation
import Synchronization
import CoreFoundation

/// One deterministic store for the SoC fixture. Synthetic tokens and
/// generations are independent of all native process identities.
struct SocR18Fixture {
    enum Outcome: String { case exited, present, denied, refused, unknown, replaced }

    static let states = """
        light dark ic-light ic-dark solid still en ru narrow middle regular wide home-now home-tile detail return
        variable normal high compact-alert alert-target warm elevated serious critical unknown first reading failure
        separate together inspect pin expired no-gpu gpu-empty tiny-zero dominant m3 m5 pro desktop many untyped
        segment-drag per-core offline missing-core idle-core missing-clock sensors chip parts sensors-pending few-parts
        no-reading no-sensors idle-gpu list all short long partial busy-process list-wait empty sort live open view-only
        confirm exit stale hover press focus click disabled hidden
        """.split(whereSeparator: \.isWhitespace).map(String.init)
    private static let models = ["m3", "m5", "pro", "desktop", "m6", "many", "untyped", "unknown"]

    let state: String
    var step: Int
    let model: String
    let locale: String?
    let result: Outcome
    let record: Record?
    let interactive: Bool
    let session = UUID()
    var departed: Set<SocProcessID> = []

    init?(state: String, step: Int = 0, model: String? = nil, locale: String? = nil,
          result: Outcome = .exited, record: Record? = nil, interactive: Bool = false) {
        guard Self.states.contains(state), record?.state == nil || record?.state == state,
              step >= 0, step <= 100_000 else { return nil }
        let chip = record?.model ?? model ?? (Self.models.contains(state) ? state : "m3")
        let language = record?.locale ?? locale ?? (state == "en" || state == "ru" ? state : nil)
        guard Self.models.contains(chip), language == nil || language == "en" || language == "ru" else { return nil }
        self.state = state
        self.step = record?.step ?? step
        self.model = chip
        self.locale = language
        self.result = result
        self.record = record
        self.interactive = interactive
    }

    static func launch(_ arguments: [String] = ProcessInfo.processInfo.arguments) -> SocR18Fixture? {
        guard arguments.contains("-visualFixture") else { return nil }
        func value(_ flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
            return arguments[index + 1]
        }
        guard let state = value("-fixtureSocState"), states.contains(state) else { return nil }
        let record = value("-fixtureSocRecord").flatMap(Record.load)
        if arguments.contains("-fixtureSocRecord"), record == nil { return nil }
        let step = value("-fixtureSocStep").flatMap(Int.init)
        if arguments.contains("-fixtureSocStep"), step == nil { return nil }
        let outcome = value("-fixtureSocResult").flatMap(Outcome.init(rawValue:))
        if arguments.contains("-fixtureSocResult"), outcome == nil { return nil }
        if arguments.contains("-fixtureSocModel"), value("-fixtureSocModel") == nil { return nil }
        if arguments.contains("-fixtureSocLocale"), value("-fixtureSocLocale") == nil { return nil }
        return SocR18Fixture(state: state, step: step ?? 0, model: value("-fixtureSocModel"),
                             locale: value("-fixtureSocLocale"), result: outcome ?? .exited, record: record,
                             interactive: arguments.contains("-fixtureSocInteractive"))
    }

    var startsOnHome: Bool { ["home-now", "home-tile", "return"].contains(state) }
    var desktop: Bool { model == "m6" || model == "desktop" }
    var canStep: Bool {
        record == nil && !["first", "reading", "list-wait", "empty", "disabled"].contains(state)
            && (state != "failure" || interactive)
    }
    var high: Bool { ["high", "compact-alert", "alert-target"].contains(state) }
    var seedsExit: Bool { !interactive && state == "exit" }
    var now: Date { record?.sampleTime ?? VisualFixture.referenceDate.addingTimeInterval(Double(step) * 2) }
    var chip: String? {
        if let name = record?.chip { return name }
        return switch model {
        case "m3": "Apple M3"
        case "m5": "Apple M5"
        case "pro": "Apple M5 Pro"
        case "m6", "desktop": "Apple M6"
        default: nil
        }
    }

    var processRows: [Process] {
        processPopulation.filter {
            !departed.contains($0.id) && !(state == "stale" && step > 0 && $0.id == Self.processID(0))
        }
    }

    mutating func recordDeparture(_ id: SocProcessID) -> Bool {
        guard processPopulation.contains(where: { $0.id == id }) else { return false }
        return departed.insert(id).inserted
    }

    private var processPopulation: [Process] {
        let names = ["Xcode", "WindowServer", "Safari", "Mail", "Finder", "Simulator", "Terminal", "Preview"]
        let count = state == "short" ? 3 : ["empty", "list-wait", "first"].contains(state) ? 0 : names.count
        let reference = names.prefix(count).enumerated().map { index, name in
            let id = Self.processID(index)
            let title = state == "long" && index == 0 ? "Google Chrome Helper (Renderer)" : name
            let eligible = index == 0 && state != "long"
            let ordinary = [16.8, 12.1, 8.6, 5.4, 3.8, 2.6, 1.1, 0.0][index]
            let cpu: Double?
            if state == "partial" && index == 2 { cpu = nil }
            else if state == "busy-process" && index == 0 { cpu = 134.7 }
            else if step > 0 && index == 0 { cpu = 7.4 }
            else if step > 0 && index == 3 { cpu = 20.6 }
            else { cpu = ordinary }
            let bytes: Int64? = state == "partial" && index == 3 ? nil : Int64(2650 / (index + 1)) * 1_048_576
            let detail = ProcDetail(path: "/fixture/Applications/\(title).app/Contents/MacOS/\(title)",
                                    owner: state == "long" && index == 0 ? nil : "fixture")
            return Process(id: id, token: Self.token(index), name: title, cpu: cpu, bytes: bytes, detail: detail,
                           capabilities: SocActionCapabilities(canQuit: eligible, canForce: eligible))
        }
        let rows = record?.has("processes") == true ? record?.processes ?? [] : reference
        return rows.filter { !(seedsExit && result == .exited && $0.id == Self.processID(0)) }
    }

    var count: Int? {
        if let record, record.has("count") { return record.count.map { max(1, $0 - departed.count) } }
        if state == "first" || state == "list-wait" { return nil }
        return max(1, 412 - departed.count - (seedsExit && result == .exited ? 1 : 0))
    }

    var transport: SocActionTransport {
        let processes = processRows
        let result = result
        @Sendable func generation(_ process: Process) -> SocProcessGeneration {
            SocProcessGeneration(id: process.id, realUID: 501, effectiveUID: 501, isSystem: false)
        }
        return SocActionTransport(mode: .fixture, inspect: { id in
            guard let process = processes.first(where: { $0.id == id }) else { return nil }
            let actionable = process.detail.path != nil && (process.capabilities.canQuit || process.capabilities.canForce)
            return SocProcessInspection(id: id, detail: process.detail, verifiedPath: process.detail.path,
                                        generation: generation(process), capabilities: actionable ? process.capabilities : .init(),
                                        target: actionable ? .fixture(process.token) : nil)
        }, send: { action, target in
            guard case .fixture(let token) = target,
                  let process = processes.first(where: { $0.token == token }),
                  process.capabilities.allows(action) else { return .permissionDenied }
            if result == .denied { return .permissionDenied }
            if result == .refused { return .refused }
            if result == .replaced { return .stale }
            return .sent
        }, verify: { pid in
            guard let process = processes.first(where: { $0.id.pid == pid }) else { return .indeterminate(nil) }
            switch result {
            case .exited: return .absent
            case .present: return .known(generation(process))
            default: return .indeterminate(nil)
            }
        })
    }

    private static func processID(_ index: Int) -> SocProcessID {
        SocProcessID(pid: Int32(31001 + index), startSeconds: 1_768_470_000, startMicroseconds: Int32(index))
    }

    private static func token(_ index: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", index + 1))!
    }

    struct Process: Sendable {
        let id: SocProcessID
        let token: UUID
        let name: String
        let cpu: Double?
        let bytes: Int64?
        let detail: ProcDetail
        let capabilities: SocActionCapabilities

        var entry: ProcEntry { ProcEntry(name: name, cpu: cpu, memBytes: bytes, pid: id.pid, instance: id) }
    }

    struct Record {
        fileprivate let fields: [String: Any]
        let state: String
        let step: Int?
        let locale: String?
        let model: String?
        let sampleTime: Date?
        let cpu: CPUUsage?
        let gpu: Int?
        let history: [(TimeInterval, Double?, Int?)]?
        let averages: [Double]?
        let clients: [GPUProcessRow]?
        let groups: [CoreGroupLoad]?
        let groupMeans: [[Int]: Double]
        let sensors: [SensorReading]?
        let chip: String?
        let chipTemperature: Int?
        let thermal: ThermalLevel?
        let watts: Double?
        let count: Int?
        let processes: [Process]?

        func has(_ key: String) -> Bool { fields.keys.contains(key) }
        var presentsCombinedCPU: Bool { (fields["sensors"] as? [String: Any])?.keys.contains("cpu") == true }

        fileprivate static func load(_ path: String) -> Record? {
            func protected(_ url: URL) -> Bool {
                let path = url.path + "/"
                return path.contains("/Library/Application Support/Moonport/") ||
                       path.contains("/Library/Application Support/MacDashboard/")
            }
            let requested = URL(fileURLWithPath: path).standardizedFileURL
            guard !protected(requested) else { return nil }
            let url = requested.resolvingSymlinksInPath().standardizedFileURL
            guard !protected(url), let values = try? url.resourceValues(forKeys: [.isRegularFileKey]), values.isRegularFile == true,
               let file = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? file.close() }
            guard let data = try? file.read(upToCount: 131_073), data.count <= 131_072,
                  let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
            return try? Record(fields)
        }

        private enum Invalid: Error { case data }

        init(_ fields: [String: Any]) throws {
            let known = Set(["state", "step", "locale", "model", "sampleTime", "cpu", "gpu", "history",
                             "averages", "clients", "groups", "sensors", "chip", "thermal", "watts", "count", "processes"])
            guard fields.keys.allSatisfy(known.contains) else { throw Invalid.data }
            self.fields = fields
            guard let state = fields["state"] as? String, SocR18Fixture.states.contains(state) else { throw Invalid.data }
            self.state = state
            step = try Self.optional(fields["step"], Self.integer(0...100_000))
            locale = try Self.optional(fields["locale"], Self.string)
            model = try Self.optional(fields["model"], Self.string)
            sampleTime = try Self.optional(fields["sampleTime"]) { value in
                if let text = value as? String {
                    let format = ISO8601DateFormatter()
                    if let date = format.date(from: text) { return date }
                    format.formatOptions.insert(.withFractionalSeconds)
                    return format.date(from: text)
                }
                return Self.number(value).flatMap { abs($0) < 10_000_000_000 ? Date(timeIntervalSince1970: $0) : nil }
            }
            if let values = try Self.sequence(fields["cpu"], count: 3, fn: Self.number) {
                guard values.allSatisfy({ $0.map { (0...100).contains($0) } == true }) else { throw Invalid.data }
                cpu = CPUUsage(user: values[0]!, sys: values[1]!, idle: values[2]!)
            } else { cpu = nil }
            gpu = try Self.optional(fields["gpu"], Self.integer(0...100))
            history = try Self.optional(fields["history"]) { value in
                guard let series = value as? [[Any]], series.count <= 61 else { throw Invalid.data }
                var seen = Set<Double>()
                return try series.map { row in
                    guard row.count == 3, let instant = Self.number(row[0]), (-120...0).contains(instant),
                          seen.insert(instant).inserted else { throw Invalid.data }
                    return (instant, try Self.optional(row[1], Self.percentage), try Self.optional(row[2], Self.integer(0...100)))
                }.sorted { $0.0 < $1.0 }
            }
            averages = try Self.sequence(fields["averages"], count: 3, fn: Self.number)?.map { $0 ?? -1 }
            clients = try Self.optional(fields["clients"]) { value in
                guard let rows = value as? [[Any]], rows.count <= 5 else { throw Invalid.data }
                return try rows.enumerated().map { index, row in
                    guard row.count == 2, let label = Self.string(row[0]) else { throw Invalid.data }
                    let share = try Self.optional(row[1]) { Self.number($0).flatMap { (0...101).contains($0) ? $0 : nil } }
                    return GPUProcessRow(id: Int32(index + 1), name: label, sharePct: share)
                }
            }
            let coreValues = try Self.optional(fields["groups"], Self.coreGroups)
            groups = coreValues?.map(\.0)
            groupMeans = Dictionary(uniqueKeysWithValues: (coreValues ?? []).compactMap { group, mean in
                mean.map { (group.group.coreIndices, $0) }
            })
            sensors = try Self.optional(fields["sensors"], Self.sensorRows)
            if let value = fields["chip"] as? String { chip = Self.string(value); chipTemperature = nil }
            else { chip = nil; chipTemperature = try Self.optional(fields["chip"], Self.integer(0...150)) }
            thermal = try Self.optional(fields["thermal"]) { value in
                switch value as? String {
                case "normal", "nominal": return .nominal
                case "elevated", "fair": return .fair
                case "serious", "high": return .serious
                case "critical": return .critical
                default: return nil
                }
            }
            watts = try Self.optional(fields["watts"]) { Self.number($0).flatMap { $0 >= 0 ? $0 : nil } }
            count = try Self.optional(fields["count"], Self.integer(1...1_000_000))
            processes = try Self.optional(fields["processes"], Self.processRows)
        }

        private static func optional<T>(_ raw: Any?, _ decode: (Any) throws -> T?) throws -> T? {
            guard let raw, !(raw is NSNull) else { return nil }
            guard let decoded = try decode(raw) else { throw Invalid.data }
            return decoded
        }

        private static func sequence<T>(_ raw: Any?, count: Int, fn: (Any) -> T?) throws -> [T?]? {
            try optional(raw) { value in
                guard let rows = value as? [Any], rows.count == count else { throw Invalid.data }
                return try rows.map { try optional($0, fn) }
            }
        }

        private static func number(_ value: Any) -> Double? {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite else { return nil }
            return number.doubleValue
        }

        private static func percentage(_ value: Any) -> Double? {
            number(value).flatMap { (0...100).contains($0) ? $0 : nil }
        }

        private static func integer(_ range: ClosedRange<Int>) -> (Any) -> Int? {
            { number($0).flatMap(Int.init(exactly:)).flatMap { range.contains($0) ? $0 : nil } }
        }

        private static func string(_ value: Any) -> String? {
            guard let text = value as? String, !text.isEmpty, text.utf8.count <= 2048,
                  !text.utf8.contains(0) else { return nil }
            return text
        }

        private static func coreGroups(_ value: Any) throws -> [(CoreGroupLoad, Double?)]? {
            guard let rows = value as? [[String: Any]], rows.count <= 3 else { throw Invalid.data }
            var first = 0
            var names = Set<String>()
            return try rows.map { row in
                guard let loads = row["loads"] as? [Any], !loads.isEmpty, first + loads.count <= 64 else { throw Invalid.data }
                let name = try optional(row["name"], string)
                if let name, !["Super", "Performance", "Efficiency"].contains(name) || !names.insert(name).inserted {
                    throw Invalid.data
                }
                let indexes = Array(first..<(first + loads.count))
                first += loads.count
                let frequency = try optional(row["mhz"]) { number($0).flatMap { (0...10_000).contains($0) ? $0 : nil } }
                let state: FrequencyState = frequency.map { $0 == 0 ? .idle : .mhz($0) } ?? .unavailable
                let precise = try loads.map { try optional($0, percentage) }
                let item = CoreGroupLoad(group: CoreGroup(name: name, count: loads.count, coreIndices: indexes),
                                         loads: precise.map { $0.map { Int($0.rounded()) } }, frequency: state)
                return (item, SocGroupSummary.mean(precise))
            }
        }

        private static func sensorRows(_ value: Any) throws -> [SensorReading]? {
            guard let rows = value as? [String: Any] else { throw Invalid.data }
            let keys: [String: SensorKind] = ["cpu": .pCores, "p": .pCores, "performance": .pCores,
                                              "e": .eCores, "efficiency": .eCores, "gpu": .gpu, "bat": .battery,
                                              "battery": .battery, "wifi": .wireless, "wireless": .wireless,
                                              "ssd": .ssd, "chg": .charger, "charger": .charger]
            var domains = Set<SensorKind>()
            return try rows.keys.sorted().map { key in
                guard let kind = keys[key], domains.insert(kind).inserted else { throw Invalid.data }
                return SensorReading(kind: kind, celsius: try optional(rows[key], integer(0...150)))
            }
        }

        private static func processRows(_ value: Any) throws -> [Process]? {
            guard let rows = value as? [[String: Any]], rows.count <= 8 else { throw Invalid.data }
            var tokens = Set<String>()
            return try rows.enumerated().map { index, row in
                guard let token = row["token"].flatMap(string), tokens.insert(token).inserted,
                      let name = row["name"].flatMap(string) else { throw Invalid.data }
                func enabled(_ key: String) throws -> Bool {
                    try optional(row[key]) { value in
                        guard let bool = value as? NSNumber, CFGetTypeID(bool) == CFBooleanGetTypeID() else { return nil }
                        return bool.boolValue
                    } ?? false
                }
                let path = try optional(row["path"], string)
                let owner = try optional(row["owner"], string)
                let cpu = try optional(row["cpu"]) { number($0).flatMap { $0 >= 0 ? $0 : nil } }
                let bytes = try optional(row["bytes"]) { number($0).flatMap(Int64.init(exactly:)).flatMap { $0 >= 0 ? $0 : nil } }
                return Process(id: processID(index), token: Self.recordToken(token), name: name, cpu: cpu, bytes: bytes,
                               detail: ProcDetail(path: path, owner: owner),
                               capabilities: try SocActionCapabilities(canQuit: enabled("normal"), canForce: enabled("force")))
            }
        }

        private static func recordToken(_ string: String) -> UUID {
            let hash = string.utf8.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
            let text = String(format: "%016llx", hash)
            return UUID(uuidString: "00000000-0000-4000-\(text.prefix(4))-\(text.suffix(12))")!
        }
    }
}

enum VisualFixture {
    /// HARNESS-REDESIGN-RETARGET: test hook. The offscreen snapshot suite cannot add a launch argument to its
    /// own process, so it sets this for the duration of its render (and restores it). Never set by the app.
    /// Backed by a lock: the snapshot suite (SerialTests) writes it; main-actor code and detached pass code read it (SWIFT6-MODE D5).
    private static let forcedFlag = Mutex(false)
    static var forced: Bool {
        get { forcedFlag.withLock { $0 } }
        set { forcedFlag.withLock { $0 = newValue } }
    }

    /// `-visualFixture` on the command line (or `forced` in the snapshot tests) requests fixture mode.
    static var isRequested: Bool {
        forced || ProcessInfo.processInfo.arguments.contains("-visualFixture")
    }

    /// GPU-UTILIZATION: `-fixtureGPUUnavailable 1` on the command line makes the fixture's GPU figure nil (bench review
    /// of the honest-empty GPU card and Home figure). Read only under `-visualFixture`.
    static var gpuUnavailableRequested: Bool { ProcessInfo.processInfo.arguments.contains("-fixtureGPUUnavailable") }

    /// MOONPORT-RENAME D7: the one-time notice as fixture data (never read from disk). The offscreen state
    /// `content-legacy-notice` renders it; the real window shows it only with `-fixtureLegacyNotice`, so the `main-*`
    /// states carry no sheet.
    static let legacyNotice = LegacyNotice(moved: 7, parked: 1, failed: 2, archivesMoving: true,
                                           oldApp: URL(fileURLWithPath: "/Applications/MacDashboard.app"), oldAppRunning: false,
                                           parkedFolder: URL(fileURLWithPath: "/fixture/Moonport/old-app-data-20260101-120000"),
                                           parkedFiles: ["report.json"], failedFiles: ["history/2026-01.json", "iphones-old.json"],
                                           archiveCount: 3)
    /// The design's minimal variant: data and archives moved, no conflict, no failure, no old app.
    static let legacyNoticeMinimal = LegacyNotice(moved: 7, parked: 0, failed: 0, archivesMoving: true, oldApp: nil,
                                                  oldAppRunning: false, archiveCount: 3)
    /// The Trash location the «trashed» snapshot state starts from (the file does not exist).
    static let legacyTrashedApp = URL(fileURLWithPath: "/fixture/.Trash/MacDashboard.app")
    static var legacyNoticeRequested: Bool { ProcessInfo.processInfo.arguments.contains("-fixtureLegacyNotice") }

    /// Always in the past, so `reportUpdatedTimeString` takes its stable
    /// "date + time" branch (not the "same day as now" time-only branch).
    static let referenceDate: Date = Calendar.current.date(
        from: DateComponents(year: 2026, month: 1, day: 15, hour: 10, minute: 30)
    )!

    /// REDESIGN-CPU: fixed process details for the expanded-row states (fixture pids: WindowServer 101, Xcode 103).
    static let procDetailWindowServer = ProcDetail(path: "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer", owner: "_windowserver")
    static let procDetailXcode = ProcDetail(path: "/Applications/Xcode.app/Contents/MacOS/Xcode", owner: "alex")

    private static let GiB: Int64 = 1 << 30
    /// REDESIGN-STORAGE: decimal gigabytes (what `fmtCapacity` shows).
    private static func GB(_ v: Double) -> Int64 { Int64(v * 1e9) }

    /// REDESIGN-STORAGE: the internal drive's health record (model values, not the design mock-up's).
    static let internalHealth = SmartHealth(
        temperatureC: 41, percentageUsed: 3, availableSpare: 100, spareThreshold: 99, powerOnHours: 1204,
        powerCycles: 812, unsafeShutdowns: 14, dataUnitsRead: 74_609_375, dataUnitsWritten: 57_812_500,
        mediaErrors: 0, errorLogEntries: 0, criticalWarning: 0)

    /// REDESIGN-BATTERY: the ioreg detail the Battery page renders in the fixture (charging on a 35 W adapter, worn
    /// battery — health 76 % matches `make().battery.maxCapacity` and Home's «Battery 24% worn» task).
    static let batteryDetail = BatteryDetail(
        percent: 82, voltageMV: 13270, amperageMA: 2140, powerW: 28.4, temperatureC: 31.2,
        cellVoltagesMV: [4421, 4425, 4423], externalConnected: true, isCharging: true, fullyCharged: false,
        timeToEmptyMin: nil, timeToFullMin: 70, currentCapacityMAh: 3177, maxCapacityMAh: 3874,
        designCapacityMAh: 5103, cycleCount: 312, designCycleCount: 1000, healthPercent: 76,
        adapter: BatteryAdapterInfo(watts: 35, voltageMV: 20000, currentMA: 1750, name: "Apple 35W Dual USB-C",
                                    manufacturer: "Apple", adapterDescription: nil, isWireless: false,
                                    pdProfiles: [PDProfile(index: 0, maxVoltageMV: 5000, maxCurrentMA: 3000),
                                                 PDProfile(index: 1, maxVoltageMV: 9000, maxCurrentMA: 3000),
                                                 PDProfile(index: 2, maxVoltageMV: 15000, maxCurrentMA: 2330),
                                                 PDProfile(index: 3, maxVoltageMV: 20000, maxCurrentMA: 1750)],
                                    selectedProfileIndex: 3),
        charger: BatteryChargerInfo(chargingVoltageMV: 13300, chargingCurrentMA: 2140, notChargingReason: 0,
                                    slowChargingReason: 0, timeChargingThermallyLimited: 0),
        lifetime: BatteryLifetimeInfo(maxTemperatureC: 47, minTemperatureC: 12, avgTemperatureC: 29.0,
                                      maxChargeCurrentMA: 3960, maxDischargeCurrentMA: 5210,
                                      maxPackVoltageMV: 13100, minPackVoltageMV: 10200, totalOperatingTimeH: 6480),
        serial: "F8Y4213A7Q1MXLKA", manufacturerCode: "SDI", mfgYear: 2024, mfgWeek: 10, mfgCode: "2410",
        lowPowerMode: false)

    /// REDESIGN-STORAGE: a failing external drive (the `storage-smart-failing` state).
    static let externalFailingDisk = SmartDisk(
        device: "/dev/disk4", title: "External SSD", status: .mediaErrors,
        attrs: [("Critical Warning", "0x01"), ("Media and Data Integrity Errors", "27"), ("Percentage Used", "104%")],
        severity: .crit,
        health: SmartHealth(
            temperatureC: 72, percentageUsed: 104, availableSpare: 4, spareThreshold: 10, powerOnHours: 9812,
            powerCycles: 1406, unsafeShutdowns: 31, dataUnitsRead: 80_664_062, dataUnitsWritten: 231_640_625,
            mediaErrors: 27, errorLogEntries: 112, criticalWarning: 1))

    /// REDESIGN-SECURITY: sample updates for the Security page snapshot states (the fixture report keeps `updates = []`).
    // REDESIGN-SYSTEM: the System page fixtures (Sleep, Startup items, Energy settings).
    static func autostart(home: String) -> AutostartInfo {
        func info(_ path: String, label: String? = nil, orphan: Bool = false, exe: String? = nil) -> LaunchdPlistInfo {
            LaunchdPlistInfo(path: path, label: label, executablePath: exe, isOrphan: orphan)
        }
        let user = home + "/Library/LaunchAgents/"
        return AutostartInfo(
            loginItems: ["Claude", "Rectangle", "Dropbox", "iStat Menus"],
            userAgents: [info(user + "com.google.keystone.agent.plist"),
                         info(user + "com.dropbox.DropboxMacUpdate.agent.plist"),
                         info(user + "homebrew.mxcl.postgresql@14.plist", label: "homebrew.mxcl.postgresql@14", orphan: true,
                              exe: "/opt/homebrew/opt/postgresql@14/bin/postgres")],
            systemAgents: [info("/Library/LaunchAgents/com.adobe.ARMDCHelper.plist", orphan: true),
                           info("/Library/LaunchAgents/com.microsoft.update.agent.plist")],
            systemDaemons: [info("/Library/LaunchDaemons/com.docker.vmnetd.plist"),
                            info("/Library/LaunchDaemons/com.objective-see.lulu.plist"),
                            info("/Library/LaunchDaemons/org.cups.cupsd.plist"),
                            info("/Library/LaunchDaemons/com.microsoft.autoupdate.helper.plist"),
                            info("/Library/LaunchDaemons/com.adobe.acc.installer.v2.plist")],
            background: [(pid: "1123", label: "Dropbox"), (pid: "2290", label: "Docker")])
    }

    /// No battery `womp` on purpose: that cell shows «—», as in the handoff table.
    static let energy = EnergySettings(
        battery: [("displaysleep", "2"), ("sleep", "1"), ("disksleep", "10"), ("powernap", "0"), ("lowpowermode", "0"),
                  ("standby", "1"), ("hibernatemode", "3"), ("tcpkeepalive", "1"), ("lidwake", "1")],
        ac: [("displaysleep", "10"), ("sleep", "0"), ("disksleep", "10"), ("powernap", "1"), ("lowpowermode", "0"),
             ("standby", "1"), ("womp", "1"), ("hibernatemode", "3"), ("tcpkeepalive", "1"), ("lidwake", "1")])

    /// A system service holding the Mac awake: listed, never warned about.
    static let systemWakeHolders = [WakeHolder(owner: "backupd", requester: nil, ageSeconds: 720)]

    static let hiddenHolders = [
        IgnoredWakeHolder(key: WakeHolderKey(owner: "Zoom", requester: nil), since: referenceDate.addingTimeInterval(-3 * 86_400)),
        IgnoredWakeHolder(key: WakeHolderKey(owner: "backupd", requester: "Time Machine"), since: nil)]

    static let securityUpdates: [SoftwareUpdate] = [
        SoftwareUpdate(label: "macOS Tahoe 26.1.1-25B90", title: "macOS Tahoe 26.1.1", version: "26.1.1",
                       sizeBytes: 3_276_800 * 1024, restartRequired: true),
        SoftwareUpdate(label: "Safari26.2-26.2", title: "Safari 26.2", version: "26.2",
                       sizeBytes: 188_416 * 1024, restartRequired: false),
    ]

    /// REDESIGN-SECURITY: sample crash groups for the Security page snapshot states.
    static func securityCrashes(home: String, now: Date) -> [CrashGroup] {
        let cal = Calendar.current
        func at(_ daysAgo: Int, _ hour: Int, _ minute: Int) -> Date {
            let day = cal.date(byAdding: .day, value: -daysAgo, to: now) ?? now
            return cal.date(bySettingHour: hour, minute: minute, second: 0, of: day) ?? day
        }
        let user = home + "/Library/Logs/DiagnosticReports"
        return [
            CrashGroup(process: "Moonport", count: 2, directory: user, lastReportAt: at(0, 9, 41),
                       newestReportPath: user + "/Moonport-2026-01-15-094112.ips",
                       reportPaths: [user + "/Moonport-2026-01-15-094112.ips", user + "/Moonport-2026-01-14-181530.ips"]),
            CrashGroup(process: "Kernel", count: 1, isPanic: true, directory: "/Library/Logs/DiagnosticReports",
                       lastReportAt: at(3, 22, 17),
                       newestReportPath: "/Library/Logs/DiagnosticReports/panic-full-2026-01-12-221704.panic",
                       reportPaths: ["/Library/Logs/DiagnosticReports/panic-full-2026-01-12-221704.panic"]),
            CrashGroup(process: "Xcode", count: 1, directory: user, lastReportAt: at(5, 16, 5),
                       newestReportPath: user + "/Xcode-2026-01-10-160512.ips",
                       reportPaths: [user + "/Xcode-2026-01-10-160512.ips"]),
        ]
    }

    /// CRASH-REPORT-DISMISS: reports the user hid — one per-user group, one from the system folder.
    static func securityHiddenCrashes(home: String, now: Date) -> [CrashGroup] {
        let cal = Calendar.current
        func at(_ daysAgo: Int, _ hour: Int, _ minute: Int) -> Date {
            let day = cal.date(byAdding: .day, value: -daysAgo, to: now) ?? now
            return cal.date(bySettingHour: hour, minute: minute, second: 0, of: day) ?? day
        }
        let user = home + "/Library/Logs/DiagnosticReports"
        let system = "/Library/Logs/DiagnosticReports"
        return [
            CrashGroup(process: "diffscore", count: 3, directory: user, lastReportAt: at(1, 14, 2),
                       newestReportPath: user + "/diffscore-2026-01-14-140210.ips",
                       reportPaths: [user + "/diffscore-2026-01-14-140210.ips", user + "/diffscore-2026-01-13-101500.ips",
                                     user + "/diffscore-2026-01-12-083000.ips"]),
            CrashGroup(process: "activatehelper", count: 1, directory: system, lastReportAt: at(4, 7, 50),
                       newestReportPath: system + "/activatehelper-2026-01-11-075012.ips",
                       reportPaths: [system + "/activatehelper-2026-01-11-075012.ips"]),
        ]
    }

    /// REDESIGN-STORAGE: the folder-count result the Storage page shows (home walk + the six System paths).
    /// `unreadable` = home folders the count could not read.
    static func folderSizes(unreadable: [String]? = nil) -> FolderSizes {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return FolderSizes(
            homeDirs: [
                DirSize(path: home + "/Library", bytes: GB(48.2)),
                DirSize(path: home + "/Documents", bytes: GB(31)),
                DirSize(path: home + "/Downloads", bytes: GB(14)),
                DirSize(path: home + "/Movies", bytes: GB(9.8)),
                DirSize(path: home + "/Pictures", bytes: GB(7.4)),
                DirSize(path: home + "/Developer", bytes: GB(6.1)),
                DirSize(path: home + "/.Trash", bytes: GB(1.5)),
            ],
            homeDirsUnreadable: unreadable ?? [home + "/Library/Mail"],
            serviceDirs: [
                DirSize(path: "/Applications", bytes: GB(24.6)),
                DirSize(path: "/Library", bytes: GB(9.3)),
                DirSize(path: "/private/var", bytes: GB(6.8)),
                DirSize(path: "/usr/local", bytes: GB(2.1)),
                DirSize(path: "/opt/homebrew", bytes: GB(8.2)),
                DirSize(path: "/Users/Shared", bytes: GB(0.4)),
            ],
            serviceDirsUnreadable: [],
            countedAt: referenceDate, durationSeconds: 12,
            homeCaches: DirSize(path: home + "/Library/Caches", bytes: GB(4.2)))
    }

    /// One fixed, pure snapshot of everything a `AppModel` normally
    /// collects live.
    struct Dataset {
        var load: [Double]
        var cpu: CPUUsage
        var mem: MemSnapshot
        var swap: SwapInfo
        var disk: DiskInfo
        var battery: BatteryInfo
        var socTempC: Int?
        var gpuUtil: Int?
        var topCPU: [ProcEntry]
        var topMem: [ProcEntry]
        var cpuHistory: [(Date, Double)]
        /// SOC-DETAILS: GPU load of the same 61 instants as `cpuHistory` (values 0...30).
        var gpuHistory: [(Date, Int?)]
        /// SOC-DETAILS: the reference page-tick state (logic 3.1, 3.5, 3.6, 3.8, 3.4); `socLive(options:)` derives variants.
        var socLive: SocLiveFixture
        var report: FullReport
        var assessment: Assessment
        var history: HistoryState
        var reportText: String
        var reportInput: ReportSummaryInput
        var claudeBackup: ClaudeBackupStatus
        var claudeAttempt: ClaudeBackupAttempt
        var claudeSize: ClaudeBackupSize
        var claudeJob: ClaudeBackupJob
    }

    @MainActor static func make() -> Dataset {
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        let load: [Double] = [2.10, 1.85, 1.60]
        let cpu = CPUUsage(user: 18.5, sys: 7.2, idle: 74.3)
        let socTempC = 48
        let gpuUtil = 23

        let mem = MemoryCanvas.composition(.normal)

        let swapTotal: Int64 = 2 * GiB
        let swapUsed: Int64 = 512 * (1 << 20)
        let swap = SwapInfo(total: swapTotal, used: swapUsed, free: swapTotal - swapUsed)

        // REDESIGN-STORAGE: 256 GB volume, 30 % free (ok); Storage states tweak it for low / critical.
        let disk = DiskInfo(size: GB(256), avail: GB(76.8), dataUsed: GB(160), sysUsed: GB(18), purgeable: GB(3.1))

        let battery = BatteryInfo(
            source: .ac, charge: 82, state: .charging,
            cycles: 312, condition: "Normal", maxCapacity: 76
        )

        // rank 1...8, pid 101...108, in CPU-sorted order.
        let byCPUOrder: [(String, Double, Double)] = [
            ("WindowServer", 14.2, 1.1), ("Safari", 9.8, 2.4), ("Xcode", 7.5, 3.2),
            ("Mail", 3.1, 0.6), ("Finder", 2.4, 0.3), ("Music", 1.9, 0.5),
            ("Notes", 1.2, 0.4), ("Terminal", 0.8, 0.2),
        ]
        let topCPU: [ProcEntry] = byCPUOrder.enumerated().map { i, e in
            ProcEntry(rank: i + 1, name: e.0, cpu: e.1, memBytes: Int64(e.2 * Double(GiB)), pid: Int32(101 + i))
        }
        let topMemSorted = topCPU.sorted { ($0.memBytes ?? 0) > ($1.memBytes ?? 0) }
        let topMem: [ProcEntry] = topMemSorted.enumerated().map { i, e in
            var e2 = e; e2.rank = i + 1; return e2
        }

        // SOC-DETAILS D5: 61 samples at 2 s reach the left edge of the 2-minute chart; the GPU series steps 0...30.
        var cpuHistory: [(Date, Double)] = []
        var gpuHistory: [(Date, Int?)] = []
        for i in 0..<61 {
            let t = referenceDate.addingTimeInterval(-Double(60 - i) * 2)
            cpuHistory.append((t, 12 + Double((i * 7) % 23)))
            gpuHistory.append((t, (i * 5) % 31))
        }

        var report = FullReport()
        report.createdAt = referenceDate
        report.system = SystemInfo(
            osName: "macOS", osVersion: "26.1", osBuild: "25B78",
            modelName: "MacBook Air", modelId: "Mac15,12", chip: "Apple M3",
            cores: "8 (4 performance and 4 efficiency)", memBytes: 16 * GiB,
            uptimeSeconds: 3 * 86_400 + 4 * 3600
        )
        let counted = folderSizes()
        report.homeDirs = counted.homeDirs
        report.homeCaches = counted.homeCaches
        report.serviceDirs = counted.serviceDirs
        report.security = SecurityState(fileVault: true, gatekeeper: true, sip: true, firewall: false)
        report.tmDest = .some(nil)
        report.updates = []
        // REDESIGN-SECURITY: Security page — «checked 5 min ago», one third-party crash row and a Hidden group of two (no attention, not on the Home tile).
        report.updatesCheckedAt = referenceDate.addingTimeInterval(-5 * 60)
        report.folderSizesCountedAt = nil
        report.crashes = [CrashGroup(process: "Xcode", count: 1, directory: home + "/Library/Logs/DiagnosticReports",
                                     lastReportAt: referenceDate.addingTimeInterval(-3 * 86_400 - 2 * 3600),
                                     newestReportPath: home + "/Library/Logs/DiagnosticReports/Xcode-2026-01-12-083000.ips",
                                     reportPaths: [home + "/Library/Logs/DiagnosticReports/Xcode-2026-01-12-083000.ips"])]
        report.crashesHidden = securityHiddenCrashes(home: home, now: referenceDate)
        report.brewStatus = .installed(version: "Homebrew 4.6.0")
        report.brewOutdated = ["git", "node", "python@3.13"]
        // REDESIGN-SYSTEM: versions and the installed count for the System page's Homebrew card.
        report.brewOutdatedDetail = [BrewOutdatedPackage(name: "git", current: "2.46.0", latest: "2.47.0"),
                                     BrewOutdatedPackage(name: "node", current: "22.9.0", latest: "22.11.0"),
                                     BrewOutdatedPackage(name: "python@3.13", current: "3.13.0", latest: "3.13.1")]
        report.brewInstalledCount = 48
        report.autostart = autostart(home: home)
        report.energy = energy
        // REDESIGN-HOME: the Home "You can" chips — local snapshots (Backups) and the Full Disk Access notice.
        report.snapshots = ["com.apple.TimeMachine.2026-01-15-090000.local",
                            "com.apple.TimeMachine.2026-01-15-080000.local",
                            "com.apple.TimeMachine.2026-01-15-070000.local"]
        report.homeDirsUnreadable = [home + "/Library/Mail"]
        report.smart = [SmartDisk(device: "internal", title: "APPLE SSD AP0512Z", status: .verified, health: internalHealth)]
        report.progress = ["homeDirs": true, "serviceDirs": true]
        report.battery = battery

        let wakeHolders = [WakeHolder(owner: "caffeinate", requester: "Terminal", ageSeconds: 5400)]

        // VISUAL-HARNESS-STALE: fresh Claude backup, 2 h before the reference date, so the
        // Settings Backups row and the Backups page's Claude card are in the baseline. Age is pinned by
        // assessing at `now: referenceDate` here and by AppModel.fixtureNow in the views.
        let claudeBackup = ClaudeBackupStatus.lastSuccess(referenceDate.addingTimeInterval(-2 * 3600))
        let claudeAttempt = ClaudeBackupAttempt(at: referenceDate.addingTimeInterval(-2 * 3600), result: .ok, mount: "/Volumes/Backup SSD")
        let claudeSize = ClaudeBackupSize(snapshotBytes: 28_548_000_000, addedBytes: 467_000_000, totalBytes: 38_654_000_000)
        let claudeJob = ClaudeBackupJob(label: "com.example.claude-backup", appPath: home + "/Applications/ClaudeBackup.app",
                                        schedule: [.init(minute: 0, hour: 13)], startsOnMount: true)

        let live = LiveSnapshot(
            t: referenceDate, load: load, cpu: cpu,
            topCPU: topCPU, topMem: topMem, mem: mem, swap: swap, disk: disk, battery: battery
        )
        let assessment = Assess.assess(report: report, live: live, language: L10nStore.shared.language, memPressure: nil, topApps: [], wakeHolders: wakeHolders,
                                       claudeBackup: claudeBackup, claudeAttempt: claudeAttempt, now: referenceDate)

        var history = HistoryState()
        var entries: [MacHistoryEntry] = []
        let dayFormatter = DateFormatter()
        dayFormatter.dateFormat = "yyyy-MM-dd"
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.timeZone = .current
        let refDay = Calendar.current.startOfDay(for: referenceDate)
        for i in 0..<500 {
            let date = Calendar.current.date(byAdding: .day, value: -(499 - i), to: refDay)!
            let used = 300 + i / 5 + (i * 7) % 9
            entries.append(MacHistoryEntry(
                date: dayFormatter.string(from: date),
                disk_used_gb: used,
                disk_free_gb: 460 - used,
                battery_pct: 100 - i / 40,
                cycles: 100 + i * 2 / 3,
                // CHART-RANGE-START: Swap starts 60 days before the reference date, so Swap at 3M, 1Y and All show the «since» note.
                swap: i < 440 ? nil : "\((i * 37) % 1500 + 200)MB/2048MB",
                macos: i < 250 ? "15.6" : "26.1"
            ))
        }
        history.mac_history = entries
        history.last_run = entries.last?.date

        let fixtureTasks = HomeModel.tasks(assessment, report: report, disk: disk, battery: battery)
        let reportInput = ReportSummaryInput(
            generatedAt: referenceDate, system: report.system,
            status: HomeModel.status(scan: .ok(at: referenceDate), tasks: fixtureTasks), tasks: fixtureTasks,
            cpu: cpu, load: load, ncpu: 8, socTempC: socTempC,
            mem: mem, memPressure: .normal, swap: swap, disk: disk,
            hasBattery: true, battery: BatteryInfo.merged(live: battery, report: report.battery),
            security: report.security, claudeBackup: claudeBackup, claudeAttempt: claudeAttempt, snapshotCount: report.snapshots?.count,
            now: referenceDate, parseFailures: [],
            details: ReportDetails(report: report, live: live))
        let reportText = ReportWriter.render(reportInput, language: L10nStore.shared.language)

        return Dataset(
            load: load, cpu: cpu, mem: mem, swap: swap, disk: disk, battery: battery,
            socTempC: socTempC, gpuUtil: gpuUtil, topCPU: topCPU, topMem: topMem, cpuHistory: cpuHistory,
            gpuHistory: gpuHistory, socLive: referenceSocLive(),
            report: report, assessment: assessment,
            history: history, reportText: reportText, reportInput: reportInput, claudeBackup: claudeBackup,
            claudeAttempt: claudeAttempt, claudeSize: claudeSize, claudeJob: claudeJob
        )
    }
}

// MARK: - SoC page states (SOC-DETAILS Stage 2, design/mockups SoC.dc.html fixture bar)

extension VisualFixture {
    /// The reference page-tick state: 4P + 4E, P 3.95 GHz and E 1.27 GHz, five GPU rows at rest, 6.8 W, 8 GPU cores.
    /// Placeholder values from the reference Mac (logic 3.1, 3.5, 3.6, 3.8).
    static func referenceSocLive() -> SocLiveFixture { socLive(SocFixtureOptions()) }

    private static func performanceGroup(count: Int, firstIndex: Int) -> CoreGroup {
        CoreGroup(name: "Performance", count: count, coreIndices: Array(firstIndex..<(firstIndex + count)))
    }

    private static func efficiencyGroup(count: Int) -> CoreGroup {
        CoreGroup(name: "Efficiency", count: count, coreIndices: Array(0..<count))
    }

    /// Rows with pids 108, 101, 105, 109, 110 for the reference five (any other name gets 200...). A nil share is the
    /// "above 101 %" row, shown as "—".
    private static func gpuRows(_ rows: [(String, Double?)]) -> [GPUProcessRow] {
        let pids: [Int32] = [108, 101, 105, 109, 110]
        return rows.enumerated().map { i, r in
            GPUProcessRow(id: i < pids.count ? pids[i] : Int32(200 + i), name: r.0, sharePct: r.1)
        }
    }

    /// REDESIGN-INFO-RESTORE: launch-argument variants of the Backups and Security pages, read only under `-visualFixture`
    /// (pattern `SocFixtureOptions`): `-fixtureTM local | network | unknownkind`, `-fixtureSecurity mixed`. The snapshot
    /// suite uses `edgeTMDestination(_:)` / `mixedSecurity` directly. The Home assessment stays the reference one.
    struct EdgeOptions: Equatable {
        enum TM: String { case reference, local, network, unknownKind = "unknownkind" }
        enum Security: String { case reference, mixed }
        var tm: TM = .reference
        var security: Security = .reference

        /// Unknown or missing values keep the reference state.
        static func fromLaunchArguments(_ args: [String] = ProcessInfo.processInfo.arguments) -> EdgeOptions {
            func value(_ flag: String) -> String? {
                guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
                return args[i + 1]
            }
            var o = EdgeOptions()
            if let v = value("-fixtureTM").flatMap(TM.init(rawValue:)) { o.tm = v }
            if let v = value("-fixtureSecurity").flatMap(Security.init(rawValue:)) { o.security = v }
            return o
        }
    }

    /// A connected destination backed up 50 min before the reference time; nil for `.reference` (the fixture's «not set up»).
    static func edgeTMDestination(_ v: EdgeOptions.TM) -> TMDestination? {
        let last = referenceDate.addingTimeInterval(-50 * 60)
        func dest(_ name: String, kind: String?, quota: Int64?) -> TMDestination {
            TMDestination(name: name, kind: kind, mountPoint: "/Volumes/" + name, quotaBytes: quota,
                          lastBackup: Parsers.formatTMBackupDate(last), lastBackupDate: last, freeBytes: GB(612),
                          schedule: .automatic(intervalSeconds: 3600))
        }
        switch v {
        case .reference: return nil
        case .local: return dest("Backup SSD", kind: "Local", quota: nil)
        case .network: return dest("Office NAS", kind: "Network", quota: GB(500))
        case .unknownKind: return dest("Backup SSD", kind: nil, quota: nil)
        }
    }

    /// FileVault and SIP on, Gatekeeper unknown, Firewall off: one tile per explanation state on one page.
    static let mixedSecurity = SecurityState(fileVault: true, gatekeeper: nil, sip: true, firewall: false)

    /// Launch-argument variants (read only under `-visualFixture`, pattern `gpuUnavailableRequested`) and the same
    /// values the snapshot suite sets directly. `AppModel.applySocFixture(_:)` applies them.
    struct SocFixtureOptions: Equatable {
        /// `-fixtureCores 16P+4E | 3types | unknown | notyet | unavailable`
        enum Cores: String { case reference, p16e4 = "16P+4E", threeTypes = "3types", unknown, notYet = "notyet", unavailable }
        /// `-fixtureFreq idle | unavailable | notyet`
        enum Freq: String { case reference, idle, unavailable, notYet = "notyet" }
        /// `-fixtureGPUList load | idle | longnames | empty | unavailable | notyet`
        enum GPUList: String { case reference, load, idle, longNames = "longnames", empty, unavailable, notYet = "notyet" }
        /// `-fixtureTemp warm | hot | unavailable` (warm 102 °C at nominal, hot 104 °C with thermal fair unless `-fixtureThermal` is given)
        enum Temp: String { case reference, warm, hot, unavailable }
        /// `-fixtureThermal elevated | high | critical | unknown`
        enum Thermal: String { case reference, elevated, high, critical, unknown }
        /// `-fixtureCPU high | failed | notyet`
        enum CPU: String { case reference, high, failed, notYet = "notyet" }
        /// `-fixtureChart partial | gap | gpumissing | collecting | unavailable`
        enum Chart: String { case reference, partial, gap, gpuMissing = "gpumissing", collecting, unavailable }

        /// `-fixtureSensors gpuIdle | partial | chiponly | otheronly | nodata | unavailable | notyet` (partial = a Mac without Battery and Charger, nodata = SSD without a valid reading)
        enum Sensors: String { case reference, gpuIdle, partial, chipOnly = "chiponly", otherOnly = "otheronly", noData = "nodata", unavailable, notYet = "notyet" }

        var cores: Cores = .reference
        var freq: Freq = .reference
        var gpuList: GPUList = .reference
        var temp: Temp = .reference
        var thermal: Thermal = .reference
        var cpu: CPU = .reference
        var chart: Chart = .reference
        /// `-fixturePower unavailable`
        var powerUnavailable = false
        /// `-fixtureWide 1`: 3-digit values (128.00 load, 128 GPU cores, 128.4 W).
        var wide = false
        var sensors: Sensors = .reference

        /// Unknown or missing values keep the reference state.
        static func fromLaunchArguments(_ args: [String] = ProcessInfo.processInfo.arguments) -> SocFixtureOptions {
            func value(_ flag: String) -> String? {
                guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
                return args[i + 1]
            }
            var o = SocFixtureOptions()
            if let v = value("-fixtureCores").flatMap(Cores.init(rawValue:)) { o.cores = v }
            if let v = value("-fixtureFreq").flatMap(Freq.init(rawValue:)) { o.freq = v }
            if let v = value("-fixtureGPUList").flatMap(GPUList.init(rawValue:)) { o.gpuList = v }
            if let v = value("-fixtureTemp").flatMap(Temp.init(rawValue:)) { o.temp = v }
            if let v = value("-fixtureThermal").flatMap(Thermal.init(rawValue:)) { o.thermal = v }
            if let v = value("-fixtureCPU").flatMap(CPU.init(rawValue:)) { o.cpu = v }
            if let v = value("-fixtureChart").flatMap(Chart.init(rawValue:)) { o.chart = v }
            if let v = value("-fixtureSensors").flatMap(Sensors.init(rawValue:)) { o.sensors = v }
            o.powerUnavailable = value("-fixturePower") == "unavailable"
            o.wide = args.contains("-fixtureWide")
            return o
        }
    }

    /// Chip temperature of a variant; the reference is the dataset's 48 °C.
    static func socTempC(_ o: SocFixtureOptions, reference: Int?) -> Int? {
        switch o.temp {
        case .reference: return reference
        case .warm: return 102
        case .hot: return 104
        case .unavailable: return nil
        }
    }

    /// macOS thermal state of a variant; the reference is nominal, `.unknown` shows no thermal segment. Hot needs a
    /// thermal state of fair or above (`CPULoad.socLevel`), so `-fixtureTemp hot` without `-fixtureThermal` means fair.
    static func thermal(_ o: SocFixtureOptions) -> ThermalLevel? {
        switch o.thermal {
        case .reference: return o.temp == .hot ? .fair : .nominal
        case .elevated: return .fair
        case .high: return .serious
        case .critical: return .critical
        case .unknown: return nil
        }
    }

    /// The page-tick state of a variant. Under `-fixtureCPU high` the cores, the E frequency and the power follow the
    /// mockup's high-load numbers (a busy Mac).
    static func socLive(_ o: SocFixtureOptions) -> SocLiveFixture {
        let high = o.cpu == .high
        func groups(_ spec: [(CoreGroup, [Int?], [Int?], Double)]) -> [CoreGroupLoad] {
            spec.map { CoreGroupLoad(group: $0.0, loads: high ? $0.2 : $0.1, frequency: frequency(o, mhz: $0.3, group: $0.0)) }
        }
        /// Deterministic busy loads for the layout the mockup has no numbers for.
        func busy(_ n: Int) -> [Int?] { (0..<n).map { 88 + ($0 * 5) % 12 } }
        let eMHz = high ? 2420.0 : 1270.0
        var f = SocLiveFixture()
        switch o.cores {
        case .reference, .notYet, .unavailable:
            f.cores = groups([(performanceGroup(count: 4, firstIndex: 4), [13, 1, 2, 1], [98, 96, 99, 97], 3950),
                              (efficiencyGroup(count: 4), [14, 14, 9, 6], [91, 88, 93, 90], eMHz)])
        case .p16e4:
            f.cores = groups([(performanceGroup(count: 16, firstIndex: 4),
                               [62, 8, 3, 41, 12, 0, 5, 1, 77, 2, nil, 9, 4, 15, 1, 6], busy(16), 3950),
                              (efficiencyGroup(count: 4), [21, 17, 9, 11], [93, 90, 88, 95], eMHz)])
        case .threeTypes:
            f.cores = groups([(CoreGroup(name: "Super", count: 2, coreIndices: [8, 9]), [41, 7], [97, 95], 4100),
                              (performanceGroup(count: 4, firstIndex: 4), [13, 1, 2, 1], [98, 96, 99, 97], 3950),
                              (efficiencyGroup(count: 4), [14, 14, 9, 6], [91, 88, 93, 90], eMHz)])
        case .unknown:
            // Type unknown (logic 3.1): one unnamed group, no frequency channel.
            f.cores = [CoreGroupLoad(group: CoreGroup(name: nil, count: 8, coreIndices: Array(0..<8)),
                                     loads: high ? [91, 88, 93, 90, 98, 96, 99, 97] : [14, 14, 9, 6, 13, 1, 2, 1],
                                     frequency: .unavailable)]
        }
        if o.cores == .notYet || o.cores == .unavailable {
            f.cores = f.cores?.map { CoreGroupLoad(group: $0.group, loads: Array(repeating: nil, count: $0.group.count),
                                                    frequency: $0.frequency) }
            f.hasCoreReading = o.cores != .notYet
            f.coreLoadsFailed = o.cores == .unavailable
        }
        switch o.gpuList {
        case .reference:
            f.gpuRows = .rows(gpuRows([("Terminal", 0.2), ("WindowServer", 0.2), ("Finder", 0), ("Dock", 0), ("loginwindow", 0)]))
        case .load:
            f.gpuRows = .rows(gpuRows([("gpu-bench", 61.4), ("WindowServer", 8.2), ("Terminal", 0.6), ("Dock", 0.1), ("Finder", 0)]))
        case .idle:
            f.gpuRows = .rows(gpuRows([("WindowServer", 0), ("Terminal", 0), ("Finder", 0), ("Dock", 0), ("loginwindow", 0)]))
        case .longNames:
            f.gpuRows = .rows(gpuRows([("com.apple.appkit.xpc.openAndSavePanelService", 1.2), ("ThemeWidgetContr", 0.4),
                                       ("WindowServer", nil), ("Terminal", 0.2), ("Finder", 0)]))
        case .empty: f.gpuRows = .empty
        case .unavailable: f.gpuRows = .unavailable
        case .notYet: f.gpuRows = .notYet
        }
        f.powerW = o.powerUnavailable ? nil : (o.wide ? 128.4 : (high ? 14.1 : 6.8))
        f.gpuCoreCount = o.wide ? 128 : 8
        // TEMP-SENSORS-DETAIL: synthetic placeholder temperatures (not measured values).
        let sensors = [SensorReading(kind: .eCores, celsius: 47), SensorReading(kind: .pCores, celsius: 58),
                       SensorReading(kind: .gpu, celsius: 46), SensorReading(kind: .battery, celsius: 31),
                       SensorReading(kind: .wireless, celsius: 39), SensorReading(kind: .ssd, celsius: 37),
                       SensorReading(kind: .charger, celsius: 39)]
        switch o.sensors {
        case .reference: f.sensors = .rows(sensors)
        case .gpuIdle: f.sensors = .rows(sensors.map { $0.kind == .gpu ? SensorReading(kind: .gpu, celsius: nil) : $0 })
        case .partial: f.sensors = .rows(sensors.filter { $0.kind != .battery && $0.kind != .charger })
        case .chipOnly: f.sensors = .rows(sensors.filter { SocSensorsModel.chipKinds.contains($0.kind) })
        case .otherOnly: f.sensors = .rows(sensors.filter { !SocSensorsModel.chipKinds.contains($0.kind) })
        case .noData: f.sensors = .rows(sensors.map { $0.kind == .ssd ? SensorReading(kind: .ssd, celsius: nil) : $0 })
        case .unavailable: f.sensors = .unavailable
        case .notYet: f.sensors = .notYet
        }
        return f
    }

    /// Frequency of one group in a variant. The reference E is 1.27 GHz, P 3.95 GHz; `-fixtureFreq idle` idles P only
    /// (the E cores are active even at rest, logic 3.8). A group of unknown type has no channel.
    private static func frequency(_ o: SocFixtureOptions, mhz: Double, group: CoreGroup) -> FrequencyState {
        switch o.freq {
        case .reference: return .mhz(mhz)
        case .idle: return group.name?.hasPrefix("Efficiency") == true ? .mhz(mhz) : .idle
        case .unavailable: return .unavailable
        case .notYet: return .notYet
        }
    }

    /// Load average of a variant (3 digits before the decimal point under `wide`).
    static func loadAverage(_ o: SocFixtureOptions, reference: [Double]) -> [Double] {
        if o.wide { return [128.00, 96.41, 64.12] }
        return o.cpu == .high ? [3.13, 2.50, 2.04] : reference
    }

    /// The history of a variant: `partial` keeps the newest 20 samples, `gap` removes 10 in the middle, `collecting`
    /// keeps one, `gpumissing` turns every GPU value into nil, `unavailable` has no CPU value and nil GPU values.
    static func socHistory(_ o: SocFixtureOptions, cpu: [(Date, Double)], gpu: [(Date, Int?)])
        -> (cpu: [(Date, Double)], gpu: [(Date, Int?)]) {
        func shape<T>(_ a: [T]) -> [T] {
            switch o.chart {
            case .reference, .gpuMissing, .unavailable: return a
            case .partial: return Array(a.suffix(20))
            case .gap: return Array(a.prefix(20)) + Array(a.dropFirst(30))
            case .collecting: return Array(a.suffix(1))
            }
        }
        let gpuShaped = shape(gpu)
        let gpuNil = o.chart == .gpuMissing || o.chart == .unavailable
        return (o.chart == .unavailable ? [] : shape(cpu), gpuNil ? gpuShaped.map { ($0.0, nil) } : gpuShaped)
    }
}

extension VisualFixture {
    /// Use the same identifiers after "-visualFixture -fixtureStorage" and in the offscreen matrix.
    static let storageStates = [
        "ok", "low", "critical", "loading", "bars", "disk-pin", "disk-preview", "disk-missing", "disk-zero",
        "disk-invalid", "disk-partial", "disk-conflict", "disk-tiny", "disk-collapsed", "folders-system",
        "folders-counting", "folders-timeout", "fda-missing", "folders-cached-failed", "folders-empty",
        "folders-refresh", "folders-cached-timeout", "folders-fda-unknown", "folders-long", "folders-rerank",
        "trash-confirm", "trash-counting", "trash-unknown", "trash-busy", "trash-denied", "trash-error", "trash-recount",
        "smart-one", "smart-many", "smart-many-open", "smart-wear", "smart-failing", "smart-unavailable",
        "tools-installable", "tools-installing", "tools-failed", "tools-needsbrew", "smart-partial", "smart-temp",
        "smart-empty", "smart-loading", "smart-three", "smart-four", "smart-five", "smart-long", "smart-verified",
        "smart-unknown", "smart-reserved", "smart-fallback", "smart-mixed", "smart-empty-tools", "smart-partial-tools",
        "smart-read-failed", "status-visible", "status-hidden", "status-focus", "status-other", "status-loading",
        "narrow", "medium", "wide", "contrast", "reduced", "opaque",
    ]

    static var storageScenario: String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-fixtureStorage"), i + 1 < args.count,
              storageStates.contains(args[i + 1]) else { return nil }
        return args[i + 1]
    }

    static func storageDrives(_ state: String) -> [SmartDisk]? {
        var first = SmartDisk(device: "internal", title: "APPLE SSD AP0256Z", status: .ok, health: internalHealth)
        let external = SmartDisk(device: "/dev/disk4", title: "External SSD", status: .ok,
                                 health: SmartHealth(temperatureC: 36, percentageUsed: 12, availableSpare: 98, spareThreshold: 10,
                                                     powerOnHours: 703, powerCycles: 407, unsafeShutdowns: 8,
                                                     dataUnitsRead: 17_000_000, dataUnitsWritten: 12_000_000,
                                                     mediaErrors: 0, errorLogEntries: 1, criticalWarning: 0))
        let absent = SmartDisk(device: external.device, title: external.title, status: .noAccess)
        func withConnections(_ disks: [SmartDisk], externalLinks: [(StorageConnectionInfo.Transport, UInt64?)] = []) -> [SmartDisk] {
            var drives = disks
            drives[0].connection = StorageConnectionInfo(location: .internal, transport: .appleFabric,
                                                         negotiatedBitsPerSecond: nil, storageProtocol: .nvme)
            for (offset, link) in externalLinks.enumerated() {
                let index = offset + 1
                drives[index].connection = StorageConnectionInfo(location: .external, transport: link.0,
                                                                 negotiatedBitsPerSecond: link.1,
                                                                 storageProtocol: drives[index].health.map { _ in .nvme })
            }
            return drives
        }
        switch state {
        case "smart-loading", "status-loading": return nil
        case "smart-empty", "smart-empty-tools": return []
        case "smart-one": return withConnections([first])
        case "smart-wear":
            first.health?.percentageUsed = 82
            return withConnections([first, external], externalLinks: [(.usb4, 40_000_000_000)])
        case "smart-fallback": first.health?.percentageUsed = nil; first.status = .wearHigh
        case "smart-failing", "status-other": return [first, externalFailingDisk]
        case "smart-unavailable", "smart-read-failed": return [first, absent]
        case "smart-verified": first.status = .verified; first.health = nil
        case "smart-temp": first.health?.criticalWarning = 2; first.health?.temperatureC = 73
        case "smart-partial", "smart-partial-tools":
            first.status = .statusUnavailable
            first.health = SmartHealth(temperatureC: -2, availableSpare: 40, powerOnHours: 0, dataUnitsWritten: 0)
        case "smart-unknown": first.status = .diskutil("Unknown"); first.health = nil
        case "smart-reserved": first.health?.criticalWarning = 128
        case "smart-three", "smart-four", "smart-five", "smart-many", "smart-many-open", "smart-long", "smart-mixed":
            let count = ["smart-three": 3, "smart-four": 4, "smart-five": 5, "smart-long": 22][state] ?? 8
            let many = count >= 5
            var drives = [first, many ? externalFailingDisk : external]
            for i in 2..<count {
                var drive = external
                drive.device = "/dev/disk\(i + 3)"
                drive.title = state == "smart-long" ? "External solid state media drive with a very long model name \(i)" : "Archive \(i)"
                if many {
                    if i == 2 { drive.health?.percentageUsed = 90 }
                    if i == 3 { drive.status = .noAccess; drive.health = nil }
                    if i == 4 && state == "smart-mixed" { drive.health?.mediaErrors = 1 }
                }
                drives.append(drive)
            }
            if state == "smart-four" {
                return withConnections(drives, externalLinks: [(.usb4, 40_000_000_000), (.usb4, nil), (.usb, 5_000_000_000)])
            }
            if state == "smart-many-open" {
                return withConnections(drives, externalLinks: [(.usb4, 40_000_000_000), (.usb4, nil), (.usb, 480_000_000),
                                                               (.usb, 5_000_000_000), (.usb, nil)])
            }
            return drives
        default:
            if state.hasPrefix("tools-") {
                return [SmartDisk(device: "internal", title: first.title, status: .noAccessNoTools),
                        SmartDisk(device: external.device, title: external.title, status: .noAccessNoTools)]
            }
        }
        return [first, external]
    }
}
