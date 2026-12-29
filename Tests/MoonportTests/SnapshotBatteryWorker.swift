import AppKit
import Darwin
import Foundation
import Testing
@testable import Moonport

enum BatteryWorkerJSON {
    typealias Object = [String: Any]

    static func object(_ bytes: Data) throws -> Object {
        try batteryWorkerRequire(bytes.last == 10 && !bytes.dropLast().contains(10)
                                 && String(data: bytes, encoding: .utf8) != nil, "expected one UTF-8 LF object")
        var scanner = Scanner(bytes: Array(bytes.dropLast()))
        try scanner.value()
        scanner.space()
        try batteryWorkerRequire(scanner.index == scanner.bytes.count, "trailing JSON data")
        guard let result = try JSONSerialization.jsonObject(with: bytes) as? Object else {
            throw BatteryWorkerError("expected JSON object")
        }
        return result
    }

    static func fields(_ object: Object, _ keys: String) throws {
        try batteryWorkerRequire(Set(object.keys) == Set(keys.split(separator: " ").map(String.init)),
                                 "missing or unknown JSON keys for \(keys)")
    }

    static func frame(_ object: Object) throws -> Data {
        var bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        bytes.append(10)
        return bytes
    }

    static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID() else { return nil }
        return Int(number.stringValue)
    }

    static func sha(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func uuid(_ value: String) -> Bool {
        UUID(uuidString: value)?.uuidString.lowercased() == value
    }

    private struct Scanner {
        let bytes: [UInt8]
        var index = 0
        var current: UInt8? { index < bytes.count ? bytes[index] : nil }

        mutating func space() {
            while current == 32 || current == 9 { index += 1 }
        }

        mutating func take(_ byte: UInt8) -> Bool {
            space()
            guard current == byte else { return false }
            index += 1
            return true
        }

        mutating func string() throws -> String {
            space()
            let start = index
            guard take(34) else { throw BatteryWorkerError("expected JSON string") }
            while let byte = current {
                index += 1
                if byte == 92 {
                    guard current != nil else { break }
                    index += 1
                } else if byte == 34 {
                    let data = Data(bytes[start..<index])
                    guard let value = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? String else {
                        throw BatteryWorkerError("invalid JSON string")
                    }
                    return value
                }
            }
            throw BatteryWorkerError("unterminated JSON string")
        }

        mutating func value() throws {
            space()
            switch current {
            case 123:
                index += 1
                if take(125) { return }
                var keys: Set<String> = []
                repeat {
                    let key = try string()
                    guard keys.insert(key).inserted, take(58) else { throw BatteryWorkerError("duplicate or malformed JSON key \(key)") }
                    try value()
                } while take(44)
                guard take(125) else { throw BatteryWorkerError("unclosed JSON object") }
            case 91:
                index += 1
                if take(93) { return }
                repeat { try value() } while take(44)
                guard take(93) else { throw BatteryWorkerError("unclosed JSON array") }
            case 34: _ = try string()
            case 116, 102, 110:
                let token = current == 116 ? "true" : current == 102 ? "false" : "null"
                for byte in token.utf8 {
                    guard current == byte else { throw BatteryWorkerError("invalid JSON literal") }
                    index += 1
                }
            case 48: index += 1
            case .some(49...57):
                while let byte = current, (48...57).contains(byte) { index += 1 }
            default: throw BatteryWorkerError("expected canonical JSON value")
            }
        }
    }
}

struct BatteryWorkerAdmission {
    enum Request: String { case select = "select-v1", deliberateThrow = "throw-v1", draw = "draw-v1" }
    let request: Request
    let descriptor: Int32
    let selector: String

    static func filterID(_ id: Test.ID) -> String {
        id.description
    }

    static func enabled(_ environment: [String: String]) -> Bool {
        environment["MACDASH_LIVE"] == "1" && environment["MACDASH_SNAPSHOT_READINESS"] == "candidate"
            && environment["MACDASH_BATTERY_WORKER"].flatMap(Request.init(rawValue:)) != nil
    }

    static let pins = [
        "-AppleLocale", "en_US", "-AppleLanguages", "(en-US)",
        "-AppleICUDateFormatStrings", "{ 1 = \"dd.MM.y\"; }", "-AppleICUTimeFormatStrings", "{ }",
        "-AppleICUForce24HourTime", "NO", "-AppleICUForce12HourTime", "NO",
        "-AppleFirstWeekday", "{ }", "-AppleMinDaysInFirstWeek", "{ }", "-AppleICUNumberSymbols", "{ }"
    ]

    init(environment: [String: String], argv: [String], testID: String) throws {
        guard Self.enabled(environment), let request = environment["MACDASH_BATTERY_WORKER"].flatMap(Request.init(rawValue:)),
              let fdValue = environment["MACDASH_WORKER_FD"], let fd = Int32(fdValue), fd > 2, String(fd) == fdValue else {
            throw BatteryWorkerError("missing explicit candidate worker admission or descriptor")
        }
        let forbidden = ["MACDASH_SNAPSHOTS", "MACDASH_SNAPSHOTS_ONLY",
                         "MACDASH_FIXTURE_IPHONE", "MACDASH_FIXTURE_REQUEST", "MACDASH_FIXTURE_IPSW"]
        try batteryWorkerRequire(forbidden.allSatisfy { environment[$0] == nil }
                                 && environment.keys.filter { $0.hasPrefix("MACDASH_WORKER_") } == ["MACDASH_WORKER_FD"],
                                 "inherited snapshot or fixture controls")
        let parts = testID.split(separator: ":", omittingEmptySubsequences: false)
        try batteryWorkerRequire(parts.count == 3 && parts[0] == "MoonportTests.SerialTests/liveCanaryIsolatedWorker()/SnapshotBatteryWorker.swift"
                                 && parts.dropFirst().allSatisfy { field in
                                     guard let value = Int(field) else { return false }
                                     return value > 0 && String(value) == field
                                 }, "invalid source-qualified worker identity")
        let selector = "^" + NSRegularExpression.escapedPattern(for: testID) + "$"
        try batteryWorkerRequire(!testID.isEmpty && argv.count == 10 + Self.pins.count, "wrong helper argv length")
        let bundle = argv[2]
        let alias = environment["SNAPSHOT_DRAW_PROCESS"]
        if let alias {
            try batteryWorkerRequire(request == .draw && environment["MACDASH_FAMILY_WORKER"] == "families-ordered-v1"
                                     && alias.range(of: #"\AMoonportTests\.[A-Za-z0-9._-]+\z"#, options: .regularExpression) != nil,
                                     "invalid ordered draw process name")
        }
        let expected = [alias ?? "swiftpm-testing-helper", "--test-bundle-path", bundle, "--skip-build", "--filter", selector,
                        "--no-parallel", bundle, "--testing-library", "swift-testing"] + Self.pins
        try batteryWorkerRequire(argv == expected && bundle.hasPrefix("/"), "expected exact anchored Swift Testing helper argv")
        self.request = request
        self.descriptor = fd
        self.selector = selector
    }
}

struct BatteryWorkerPlan {
    typealias Object = BatteryWorkerJSON.Object
    struct Item {
        let ordinal: Int
        let occurrence: String
        let state: String
        func json(prefix: [String]) -> Object {
            ["ordinal": ordinal, "occurrence": occurrence, "state": state, "theme": "dark", "prefix": prefix]
        }
    }

    static let raw = "content-battery-raw-dark"
    static let normal = "content-battery-normal-dark"
    static let order = [raw, normal, raw]
    static let controls = [(normal, "A"), (normal, "B"), (raw, "A"), (raw, "B")]

    let run: String
    let context: String
    let launch: String
    let generation: String
    let home: String
    let out: String
    let items: [Item]

    init(_ object: Object, admission: BatteryWorkerAdmission) throws {
        try BatteryWorkerJSON.fields(object, "version run context request selector launch slot generation attempt theme batch home out items controls")
        guard let run = object["run"] as? String, let context = object["context"] as? String,
              let launch = object["launch"] as? String, let generation = object["generation"] as? String,
              let home = object["home"] as? String, let out = object["out"] as? String,
              let items = object["items"] as? [Object], let controls = object["controls"] as? [Object],
              object["selector"] as? String == admission.selector, object["request"] as? String == admission.request.rawValue,
              ["version", "slot", "attempt", "batch"].allSatisfy({ BatteryWorkerJSON.integer(object[$0]) == 1 }),
              object["theme"] as? String == "dark", BatteryWorkerJSON.sha(context), items.count == Self.order.count else {
            throw BatteryWorkerError("invalid worker plan envelope")
        }
        var ids: Set<String> = []
        func identity(_ value: String) throws {
            try batteryWorkerRequire(BatteryWorkerJSON.uuid(value) && ids.insert(value).inserted, "noncanonical or duplicate identity")
        }
        try [run, launch, generation].forEach(identity)
        try batteryWorkerRequire(out.hasSuffix("/worker"), "worker path must be ROOT/worker")
        let root = String(out.dropLast("/worker".count))
        try batteryWorkerRequire(root.hasPrefix("/private/tmp/"), "worker root outside canonical scratch")
        var paths: [String] = []
        func path(_ value: String) throws {
            let components = value.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
            try batteryWorkerRequire(value.hasPrefix(root + "/") && components.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
                                     && paths.allSatisfy { value != $0 && !value.hasPrefix($0 + "/") && !$0.hasPrefix(value + "/") },
                                     "escaping, noncanonical or overlapping plan path")
            paths.append(value)
        }
        try path(home)
        try path(out)
        let entries = try items.enumerated().map { index, item in
            try BatteryWorkerJSON.fields(item, "ordinal occurrence state")
            guard BatteryWorkerJSON.integer(item["ordinal"]) == index + 1,
                  let occurrence = item["occurrence"] as? String,
                  item["state"] as? String == Self.order[index] else { throw BatteryWorkerError("wrong ordered Battery item") }
            try identity(occurrence)
            return Item(ordinal: index + 1, occurrence: occurrence, state: Self.order[index])
        }
        try batteryWorkerRequire(controls.count == (admission.request == .draw ? Self.controls.count : 0),
                                 "wrong control reservations")
        for (index, control) in controls.enumerated() {
            try BatteryWorkerJSON.fields(control, "launch home out state side")
            guard let launch = control["launch"] as? String, let home = control["home"] as? String,
                  let out = control["out"] as? String, control["state"] as? String == Self.controls[index].0,
                  control["side"] as? String == Self.controls[index].1 else { throw BatteryWorkerError("wrong control order") }
            try identity(launch)
            try path(home)
            try path(out)
        }
        self.run = run
        self.context = context
        self.launch = launch
        self.generation = generation
        self.home = home
        self.out = out
        self.items = entries
    }

    @MainActor
    func resolve() throws -> [SnapshotBattery.Entry] {
        let inventory = SnapshotBattery.inventory()
        return try items.map { item in
            let entries = inventory.filter { $0.name(in: "dark") == item.state }
            let role: SnapshotBattery.Role = item.state == Self.raw ? .raw : .normal
            guard entries.count == 1, let entry = entries.first, entry.roles == [role],
                  entry.seedLanguage == .en, entry.displayLanguage == .en,
                  case .page = entry.kind else { throw BatteryWorkerError("invalid inventory resolution \(item.state)") }
            return entry
        }
    }
}

private struct BatteryWorkerChannel {
    let fd: Int32

    init(_ fd: Int32) throws {
        var peer = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let status = withUnsafeMutablePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &length) }
        }
        var type: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        var one: Int32 = 1
        try batteryWorkerRequire(status == 0 && Int32(peer.ss_family) == AF_UNIX
                                 && getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &size) == 0 && type == SOCK_STREAM
                                 && setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, size) == 0,
                                 "expected connected duplex worker socket")
        self.fd = fd
    }

    func read() throws -> Data {
        var data = Data()
        while true {
            var byte: UInt8 = 0
            let count = recv(fd, &byte, 1, 0)
            guard count == 1 else { throw BatteryWorkerError("worker socket read failed or EOF (\(count), errno \(errno))") }
            data.append(byte)
            if byte == 10 { return data }
        }
    }

    func send(_ object: BatteryWorkerJSON.Object) throws {
        let data = try BatteryWorkerJSON.frame(object)
        let count = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!, $0.count, 0) }
        try batteryWorkerRequire(count == data.count, "short or failed worker socket write (\(count), errno \(errno))")
    }

    func requireNoPendingFrame() throws {
        var byte: UInt8 = 0
        let count = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        let code = errno
        try batteryWorkerRequire(count == -1 && (code == EAGAIN || code == EWOULDBLOCK),
                                 "trailing frame or closed worker socket")
    }
}

struct BatteryWorkerFootprint {
    static let source = "proc_pid_rusage/RUSAGE_INFO_V0/ri_phys_footprint"
    let pid: Int32
    let ordinal: Int
    let status: Int32
    let bytes: UInt64?
    let error: Int32?

    static func current(ordinal: Int) -> Self {
        let pid = getpid()
        var info = rusage_info_v0()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V0, $0) }
        }
        let code = result == 0 ? nil : errno
        return Self(pid: pid, ordinal: ordinal, status: result, bytes: result == 0 ? info.ri_phys_footprint : nil, error: code)
    }

    func retire(expectedPID: Int32, expectedOrdinal: Int, testLimit: UInt64? = nil) throws -> Bool {
        guard status == 0, error == nil, pid == expectedPID, ordinal == expectedOrdinal, (1...3).contains(ordinal),
              let bytes, bytes > 0 else {
            throw BatteryWorkerError("invalid footprint pid=\(pid) ordinal=\(ordinal) status=\(status) errno=\(String(describing: error))")
        }
        return ordinal == 3 || testLimit.map { bytes >= $0 } == true
    }

    var json: BatteryWorkerJSON.Object {
        ["source": Self.source, "pid": pid, "ordinal": ordinal, "status": status,
         "bytes": bytes.map { $0 as Any } ?? NSNull(), "errno": error.map { $0 as Any } ?? NSNull()]
    }
}

struct BatteryWorkerOrder {
    private(set) var prefix: [String] = []
    private(set) var retired = false
    private var awaiting: String?

    mutating func ready(_ item: BatteryWorkerPlan.Item, evidence: BatteryWorkerDispatchEvidence,
                        sample: BatteryWorkerFootprint, pid: Int32, testLimit: UInt64? = nil) throws -> Bool {
        try batteryWorkerRequire(!retired && awaiting == nil && prefix.count < BatteryWorkerPlan.order.count
                                 && item.ordinal == prefix.count + 1 && item.state == BatteryWorkerPlan.order[prefix.count]
                                 && !prefix.contains(item.occurrence), "unexpected occurrence at cleanup")
        try evidence.verify(item.state)
        let retire = try sample.retire(expectedPID: pid, expectedOrdinal: item.ordinal, testLimit: testLimit)
        awaiting = item.occurrence
        retired = retire
        return retire
    }

    mutating func observed(_ item: BatteryWorkerPlan.Item) throws {
        try batteryWorkerRequire(awaiting == item.occurrence && item.ordinal == prefix.count + 1,
                                 "receipt without observed dispatch")
        prefix.append(item.occurrence)
        awaiting = nil
    }
}

struct BatteryWorkerOwners {
    private var rawSuites: Set<String> = []
    private var rawPaths: Set<String> = []
    private var rawIdentities: [SnapshotBattery.DirectoryIdentity] = []
    private var normalPaths: Set<String> = []

    mutating func addRaw(suite: String, path: String, identity: SnapshotBattery.DirectoryIdentity) throws {
        try batteryWorkerRequire(!rawSuites.contains(suite) && !rawPaths.contains(path)
                                 && !rawIdentities.contains(identity), "repeated Raw ownership")
        rawSuites.insert(suite)
        rawPaths.insert(path)
        rawIdentities.append(identity)
    }

    mutating func addNormal(path: String) throws {
        try batteryWorkerRequire(normalPaths.insert(path).inserted, "repeated Normal model namespace")
    }
}

extension SerialTests {
    @Test(.enabled(if: BatteryWorkerAdmission.enabled(ProcessInfo.processInfo.environment)))
    @MainActor
    func liveCanaryIsolatedWorker() throws {
        let process = ProcessInfo.processInfo
        guard let test = Test.current else { throw BatteryWorkerError("no current Swift Testing body") }
        let access = try BatteryWorkerAdmission(environment: process.environment, argv: CommandLine.arguments,
                                                testID: BatteryWorkerAdmission.filterID(test.id))
        if let marker = process.environment["MACDASH_FAMILY_WORKER"] {
            try batteryWorkerRequire((marker == "families-v1" || marker == "families-ordered-v1") && access.request == .draw, "invalid family worker admission")
            let channel = try BatteryWorkerChannel(access.descriptor)
            try SnapshotFamilyWorker.run(access, read: channel.read, send: channel.send, check: channel.requireNoPendingFrame, ordered: marker == "families-ordered-v1")
        } else {
            try BatteryWorker(admission: access).run()
        }
    }
}

@MainActor
private final class BatteryWorker {
    typealias Object = BatteryWorkerJSON.Object
    let admission: BatteryWorkerAdmission
    let channel: BatteryWorkerChannel
    let plan: BatteryWorkerPlan
    let planSHA: String
    let pid = getpid()
    private var sequence = 0
    private var order = BatteryWorkerOrder()
    private var retired: [BatteryWorkerStage] = []
    private var owners = BatteryWorkerOwners()
    private var failures = BatteryWorkerFailures()
    private var terminalAttempted = false

    init(admission: BatteryWorkerAdmission) throws {
        self.admission = admission
        channel = try BatteryWorkerChannel(admission.descriptor)
        let bytes = try channel.read()
        let authority = try BatteryWorkerJSON.object(channel.read())
        try BatteryWorkerJSON.fields(authority, "planSHA")
        planSHA = batteryWorkerSHA(bytes)
        try batteryWorkerRequire(authority["planSHA"] as? String == planSHA, "plan raw digest mismatch")
        plan = try BatteryWorkerPlan(BatteryWorkerJSON.object(bytes), admission: admission)
    }

    func run() throws {
        var phase = "body"
        do {
            try send("body", data: [:])
            let entries = try plan.resolve()
            try batteryWorkerRequire(BatteryWorkerStage.current == nil && SnapshotContentInputs.observer == nil
                                     && SnapshotBattery.observer == nil && SnapshotLifetime.probe == nil
                                     && SnapshotReadiness.current == nil && SnapshotSettingsEvidence.current == nil,
                                     "overlapping snapshot scope")
            if admission.request == .select {
                try channel.requireNoPendingFrame()
                try sendTerminal("selected")
                return
            }
            if admission.request == .deliberateThrow { throw BatteryWorkerError("deliberate worker throw-v1") }
            phase = "process"
            try validateProcess(out: plan.out)
            try validateTemporary()
            let worker = try BatteryWorkerDirectory(path: plan.out)
            try batteryWorkerRequire(tryEmpty(worker.path), "nonempty worker parent")
            var attempt: BatteryWorkerDirectory?
            try BatteryWorkerBoundary.forEach(plan.items, entries) { item, entry in
                phase = "start"
                try send("start", item: item, data: [:])
                try reply("begin", item: item)
                phase = "setup"
                if attempt == nil { attempt = try worker.create(plan.run).create(plan.generation).create("1") }
                let stageDirectory = try attempt!.create(item.occurrence)
                let files = BatteryWorkerFiles(stage: stageDirectory)
                let stage = BatteryWorkerStage(entry: entry, files: files, report: { [unowned self] hook, observations in
                    try self.send("phase", item: item, data: ["hook": hook, "observations": observations])
                }, retireCheck: { [unowned self] in try self.checkRetired() })
                try BatteryWorkerBoundary.withStage(stage, failed: { failures = $0 }) {
                    try validateProcess(out: stageDirectory.path)
                    try files.openCurrent()
                    try perform(stage)
                    try bindDistinctOwners(stage)
                    let proofs = try stage.finalize()
                    retired.append(stage)
                    let retirementTurns = item.ordinal == 3 ? try finalRetirement() : 0
                    try validateProcess(out: stageDirectory.path)
                    phase = "footprint"
                    let sample = BatteryWorkerFootprint.current(ordinal: item.ordinal)
                    print("BATTERY-WORKER-FOOTPRINT source=\(BatteryWorkerFootprint.source) pid=\(sample.pid) ordinal=\(sample.ordinal) status=\(sample.status) bytes=\(sample.bytes.map(String.init) ?? "-") errno=\(sample.error.map(String.init) ?? "-")")
                    let retire = try order.ready(item, evidence: stage.dispatchEvidence, sample: sample, pid: pid)
                    phase = "ready"
                    try send("ready", item: item, data: ["hooks": stage.phases.seen, "sample": sample.json,
                                                         "counts": stage.cleanupCounts, "retirementTurns": retirementTurns,
                                                         "files": proofs.map(\.json), "retire": retire])
                    try reply("observed", item: item)
                    try order.observed(item)
                }
            }
            phase = "terminal"
            try batteryWorkerRequire(order.prefix.count == 3 && order.retired && retired.count == 3, "worker did not retire at three")
            try checkRetired()
            try channel.requireNoPendingFrame()
        } catch {
            failures.record(error, phase: phase)
            if !terminalAttempted {
                do { try sendTerminal("stopped") } catch {
                    failures.record(error, phase: "transport")
                    print("BATTERY-WORKER-TRANSPORT-FAILED \(error)")
                }
            }
            throw BatteryWorkerError(failures.causes.map { "\($0.phase): \($0.reason)" }.joined(separator: "; "))
        }
        try sendTerminal("complete")
    }

    private func tryEmpty(_ path: String) -> Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: path).isEmpty) == true
    }

    private func validateProcess(out: String) throws {
        let account = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? ""
        try BatteryEnginePaths.verifyWorkerHome(home: plan.home, output: plan.out, launch: plan.launch, digest: planSHA)
        _ = try BatteryWorkerDirectory(path: plan.home)
        try SnapshotContentInputs.validateProcess(home: plan.home, account: account, output: URL(fileURLWithPath: out))
    }

    private func validateTemporary() throws {
        try BatteryEnginePaths.verifyWorkerTemp(home: plan.home, output: plan.out, launch: plan.launch, digest: planSHA)
    }

    private func perform(_ stage: BatteryWorkerStage) throws {
        try stage.begin()
        defer { stage.restoreCallback() }
        let restoreScroller = SnapshotContentInputs.saveScroller()
        defer { restoreScroller() }
        SnapshotEnv.pinOverlayScrollers()
        try batteryWorkerRequire(NSScroller.preferredScrollerStyle == .overlay && SnapshotEnv.formattingLocaleIsPinned(),
                                 "scroller or formatting pin ineffective")
        let rawLocale = CFPreferencesCopyValue("AppleLocale" as CFString, kCFPreferencesCurrentApplication,
                                               kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? String
        print("SNAPSHOT-ENV: process=\(ProcessInfo.processInfo.processName) "
              + "effective AppleLocale=\(UserDefaults.standard.string(forKey: "AppleLocale") ?? "unset") "
              + "app-domain AppleLocale=\(rawLocale ?? "unset")")
        print("SNAPSHOT-ENV: \(SnapshotEnv.localeReport())")
        try stage.phase("setup", ["overlay": true, "localePinned": true, "homeVerified": true,
                                  "directories": stage.files.current!.bindings])
        let output = URL(fileURLWithPath: stage.files.stage.path, isDirectory: true)
        try BatteryWorkerStage.$current.withValue(stage) {
            try SnapshotContentInputs.$observer.withValue(stage) {
                try SnapshotBattery.$observer.withValue(stage) {
                    try SnapshotLifetime.$probe.withValue(stage) {
                        let inputs = try SnapshotContentInputs(output: output)
                        try BatteryWorkerBoundary.withInputs(inputs, output: output, stage: stage) { run in
                            try SnapshotBattery.dispatch(stage.entry, in: run, mode: "dark", controls: nil,
                                                         reference: VisualFixture.referenceDate,
                                                         rawOperations: stage.observingRawOperations(), makeModel: inputs.makeModel)
                        }
                    }
                }
            }
        }
    }

    private func bindDistinctOwners(_ stage: BatteryWorkerStage) throws {
        if let suite = stage.rawSuite, let path = stage.rawDirectory?.path, let identity = stage.rawIdentity {
            try owners.addRaw(suite: suite, path: path, identity: identity)
        } else if let path = stage.normalDirectory?.path {
            try owners.addNormal(path: path)
        } else {
            throw BatteryWorkerError("missing model ownership")
        }
    }

    private func checkRetired() throws {
        for stage in retired { try stage.verifyRetired() }
    }

    private func finalRetirement() throws -> Int {
        let previous = NSApplication.shared.appearance
        guard let opposite = NSAppearance(named: .aqua) else { throw BatteryWorkerError("missing opposite appearance") }
        var turns = 0
        do {
            defer { NSApplication.shared.appearance = previous }
            NSApplication.shared.appearance = opposite
            let slice = Double(SnapshotReadiness.nanoseconds(SnapshotReadiness.slice)) / 1_000_000_000
            for _ in 0..<3 {
                CFRunLoopRunInMode(.defaultMode, slice, true)
                turns += 1
            }
            try checkRetired()
        }
        try batteryWorkerRequire(NSApplication.shared.appearance === previous, "opposite appearance not restored")
        try checkRetired()
        return turns
    }

    private func terminal(_ result: String) -> Object {
        ["result": result, "first": failures.first.map { $0.json as Any } ?? NSNull(),
         "secondary": failures.causes.dropFirst().map(\.json)]
    }

    private func sendTerminal(_ result: String) throws {
        terminalAttempted = true
        try send("terminal", data: terminal(result))
    }

    private func send(_ event: String, item: BatteryWorkerPlan.Item? = nil, data: Object) throws {
        sequence += 1
        let itemValue = item.map { $0.json(prefix: order.prefix) as Any } ?? NSNull()
        try channel.send(["event": event, "seq": sequence, "request": admission.request.rawValue, "planSHA": planSHA,
                          "pid": pid, "run": plan.run, "launch": plan.launch, "slot": 1, "generation": plan.generation,
                          "attempt": 1, "batch": 1, "context": plan.context, "item": itemValue, "data": data])
    }

    private func reply(_ reply: String, item: BatteryWorkerPlan.Item) throws {
        let object = try BatteryWorkerJSON.object(channel.read())
        try BatteryWorkerJSON.fields(object, "reply seq planSHA pid generation occurrence")
        try batteryWorkerRequire(object["reply"] as? String == reply && BatteryWorkerJSON.integer(object["seq"]) == sequence
                                 && object["planSHA"] as? String == planSHA && BatteryWorkerJSON.integer(object["pid"]) == Int(pid)
                                 && object["generation"] as? String == plan.generation
                                 && object["occurrence"] as? String == item.occurrence, "mismatched \(reply) for \(item.ordinal)")
    }
}
