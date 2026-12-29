import AppKit
import Darwin
import Foundation
@testable import Moonport

@MainActor
enum SnapshotFamilyInventory {
    enum Family: CaseIterable {
        case process, socCards, socR18, storageEnglish, storageRussian, battery, pages, home, socRows, iphone, settings
    }

    struct Entry {
        let family: Family
        let name: String
    }

    static func entries(_ theme: String) -> [Entry] {
        Family.allCases.flatMap { family in
            let names: [String] = switch family {
            case .process: SnapshotProcessCards.Card.allCases.map { $0.name(in: theme) }
            case .socCards: SnapshotSocMemory.inventory(.cards).map { $0.name(in: theme) }
            case .socR18: SnapshotSocR18.inventory().map { $0.name(in: theme) }
            case .storageEnglish, .storageRussian:
                SnapshotStorage.inventory(for: family == .storageEnglish ? .en : .ru).map {
                    "\(SnapshotStorage.baseName(for: $0.name))-\(theme)"
                }
            case .battery: SnapshotBattery.inventory().map { $0.name(in: theme) }
            case .pages: SnapshotPages.inventory().map { $0.name(in: theme) }
            case .home: SnapshotHome.inventory().map { $0.name(in: theme) }
            case .socRows: SnapshotSocMemory.inventory(.rows).map { $0.name(in: theme) }
            case .iphone: SnapshotIPhone.inventory().map { $0.name(in: theme) }
            case .settings: SnapshotSettings.inventory(reversed: false).map { $0.name(in: theme) }
            }
            return names.map { Entry(family: family, name: $0) }
        }
    }
}

struct SnapshotFamilyPlan {
    typealias Object = BatteryWorkerJSON.Object
    struct Item {
        let ordinal: Int
        let occurrence: String
        let theme: String
        let state: String

        func json(prefix: [String]) -> Object {
            ["ordinal": ordinal, "occurrence": occurrence, "theme": theme, "state": state, "prefix": prefix]
        }
    }

    static let request = "families-v1"
    static let order = ["content-storage-bars-dark", "content-iphone-import-dark", "content-storage-bars-dark"]
    let run: String
    let context: String
    let launch: String
    let generation: String
    let home: String
    let out: String
    let items: [Item]

    init(_ object: Object, selector: String) throws {
        try BatteryWorkerJSON.fields(object, "version run context request selector launch slot generation attempt theme batch home out items controls")
        guard let run = object["run"] as? String, let context = object["context"] as? String,
              let launch = object["launch"] as? String, let generation = object["generation"] as? String,
              let home = object["home"] as? String, let out = object["out"] as? String,
              let theme = object["theme"] as? String, let entries = object["items"] as? [Object],
              let controls = object["controls"] as? [Object], controls.isEmpty, !entries.isEmpty,
              object["request"] as? String == Self.request, object["selector"] as? String == selector,
              ["version", "slot", "attempt", "batch"].allSatisfy({ BatteryWorkerJSON.integer(object[$0]) == 1 }),
              ["dark", "light"].contains(theme), BatteryWorkerJSON.sha(context), out.hasSuffix("/worker"),
              home == String(out.dropLast("/worker".count)) + "/worker-home", out.hasPrefix("/private/tmp/"),
              out.split(separator: "/", omittingEmptySubsequences: false).dropFirst().allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".."
              }) else { throw BatteryWorkerError("invalid family worker plan envelope") }
        var ids: Set<String> = []
        func identity(_ value: String) throws {
            try batteryWorkerRequire(BatteryWorkerJSON.uuid(value) && ids.insert(value).inserted,
                                     "noncanonical or duplicate family identity")
        }
        try [run, launch, generation].forEach(identity)
        items = try entries.enumerated().map { index, entry in
            try BatteryWorkerJSON.fields(entry, "ordinal occurrence state")
            guard BatteryWorkerJSON.integer(entry["ordinal"]) == index + 1,
                  let occurrence = entry["occurrence"] as? String, let state = entry["state"] as? String else {
                throw BatteryWorkerError("invalid family item ordinal or fields")
            }
            try identity(occurrence)
            return Item(ordinal: index + 1, occurrence: occurrence, theme: theme, state: state)
        }
        self.run = run
        self.context = context
        self.launch = launch
        self.generation = generation
        self.home = home
        self.out = out
    }

    @MainActor
    func resolve(_ catalog: [SnapshotFamilyInventory.Entry]? = nil) throws -> [SnapshotFamilyInventory.Entry] {
        let inventory = catalog ?? SnapshotFamilyInventory.entries(items[0].theme)
        let indexed = Dictionary(grouping: inventory, by: { Data($0.name.utf8) })
        try batteryWorkerRequire(inventory.count == 510 && indexed.count == 510
                                 && inventory.allSatisfy { $0.name.hasSuffix("-" + items[0].theme) },
                                 "family catalog multiplicity or theme differs")
        return try items.map { item in
            guard let matches = indexed[Data(item.state.utf8)], matches.count == 1, let entry = matches.first else {
                throw BatteryWorkerError("unknown or ambiguous family state \(item.state)")
            }
            return entry
        }
    }
}

@MainActor
final class SnapshotFamilyWorker {
    typealias Object = BatteryWorkerJSON.Object

    static func run(_ admission: BatteryWorkerAdmission, read: () throws -> Data,
                    send: (Object) throws -> Void, check: () throws -> Void, ordered: Bool = false) throws {
        let bytes = try read()
        let authority = try BatteryWorkerJSON.object(read())
        try BatteryWorkerJSON.fields(authority, ordered ? "planSHA catalogSHA theme states" : "planSHA")
        let digest = batteryWorkerSHA(bytes)
        try batteryWorkerRequire(admission.request == .draw && authority["planSHA"] as? String == digest,
                                 "family plan raw digest or admission mismatch")
        let plan = try SnapshotFamilyPlan(BatteryWorkerJSON.object(bytes), selector: admission.selector)
        if ordered {
            try SnapshotOrderedCatalog.validate(plan, authority: authority)
        } else {
            try batteryWorkerRequire(plan.items.map(\.state) == SnapshotFamilyPlan.order
                                     && plan.items.allSatisfy { $0.theme == "dark" }, "wrong live family diagnostic order")
        }
        let worker = SnapshotFamilyWorker(plan: plan, digest: digest)
        try SnapshotD2.$ordered.withValue(ordered) {
        try worker.execute(read: read, send: send, check: check, validateProcess: {
            try BatteryEnginePaths.verifyWorkerHome(home: plan.home, output: plan.out, launch: plan.launch, digest: digest)
            let account = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? ""
            try SnapshotContentInputs.validateProcess(home: plan.home, account: account,
                output: worker.output ?? URL(fileURLWithPath: plan.out))
        }, validateTemporary: {
            try BatteryEnginePaths.verifyWorkerTemp(home: plan.home, output: plan.out, launch: plan.launch, digest: digest)
            worker.familyTemporary = try BatteryEnginePaths.familyTemp(run: plan.run)
        }, draw: { _ in
            try SerialTests.SnapshotTests().contentStates()
        }, ordered: ordered)
        }
    }

    private let plan: SnapshotFamilyPlan
    private let digest: String
    private var familyTemporary: BatteryWorkerDirectory?
    private let pid = getpid()
    private var sequence = 0
    private(set) var prefix: [String] = []
    private var output: URL?
    private var retired: [SnapshotFamilyScope] = []
    private var failures = SnapshotFamilyEvidence.Failures()
    private var began = false

    init(plan: SnapshotFamilyPlan, digest: String) {
        self.plan = plan
        self.digest = digest
    }

    func execute(read: () throws -> Data, send: (Object) throws -> Void, check: () throws -> Void,
                 validateProcess: () throws -> Void, validateTemporary: () throws -> Void,
                 draw: (SnapshotFamilyScope) throws -> Void,
                 ordered: Bool = false, retirement: (() throws -> Int)? = nil) throws {
        try batteryWorkerRequire(!began && SnapshotFamilyScope.isUnbound, "overlapping or repeated family worker")
        began = true
        let entries = try plan.resolve()
        func emit(_ event: String, _ item: SnapshotFamilyPlan.Item? = nil, _ data: Object = [:]) throws {
            sequence += 1
            try send(["event": event, "seq": sequence, "request": SnapshotFamilyPlan.request, "planSHA": digest,
                      "pid": pid, "run": plan.run, "launch": plan.launch, "slot": 1, "generation": plan.generation,
                      "attempt": 1, "batch": 1, "context": plan.context,
                      "item": item.map { $0.json(prefix: prefix) as Any } ?? NSNull(), "data": data])
        }
        func reply(_ expected: String, _ item: SnapshotFamilyPlan.Item) throws {
            let object = try BatteryWorkerJSON.object(read())
            try BatteryWorkerJSON.fields(object, "reply seq planSHA pid generation occurrence")
            try batteryWorkerRequire(object["reply"] as? String == expected
                                     && BatteryWorkerJSON.integer(object["seq"]) == sequence
                                     && object["planSHA"] as? String == digest
                                     && BatteryWorkerJSON.integer(object["pid"]) == Int(pid)
                                     && object["generation"] as? String == plan.generation
                                     && object["occurrence"] as? String == item.occurrence, "mismatched \(expected) for \(item.ordinal)")
        }
        var phase = "body"
        var scope: SnapshotFamilyScope?
        do {
            try emit("body")
            phase = "process"
            try validateProcess()
            try validateTemporary()
            let root = try BatteryWorkerDirectory(path: plan.out)
            let rootEntries = try FileManager.default.contentsOfDirectory(atPath: root.path)
            try batteryWorkerRequire(rootEntries.isEmpty, "nonempty family worker root")
            let home = try BatteryWorkerDirectory(path: plan.home)
            var attempt: BatteryWorkerDirectory?
            for (item, entry) in zip(plan.items, entries) {
                phase = "retire"
                for prior in retired { try prior.verifyRetired() }
                phase = "start"
                try emit("start", item)
                try reply("begin", item)
                phase = "setup"
                if attempt == nil { attempt = try root.create(plan.run).create(plan.generation).create("1") }
                let stage = try attempt!.create(item.occurrence)
                let occurrence = try SnapshotFamilyScope(item: item, entry: entry, stage: stage)
                let evidence = ordered ? SnapshotOrderedEvidence(item: item, entry: entry) : nil
                let source = SnapshotD2.ordered ? SnapshotD2.Source(item: item, planSHA: digest) : nil
                scope = occurrence
                output = URL(fileURLWithPath: stage.path, isDirectory: true)
                try home.verify()
                try validateProcess()
                phase = "draw"
                try occurrence.perform {
                    try occurrence.evidence.withArchiveWitness(temporary: familyTemporary, witness: { facts in
                        try emit("archive", item, facts)
                        try reply("archive-observed", item)
                    }) {
                        if let evidence {
                            try SnapshotD2.$current.withValue(source) {
                                try evidence.withObservers { try draw(occurrence) }
                            }
                        } else {
                            try draw(occurrence)
                        }
                    }
                }
                phase = "cleanup"
                var data = try occurrence.finalize()
                if let evidence { data["ordered"] = try evidence.finish() }
                if let source { data["d2"] = try source.finish() }
                retired.append(occurrence)
                if item.ordinal == plan.items.count {
                    data["retirementTurns"] = try (retirement ?? { try Self.retirementTurns(theme: item.theme) })()
                } else {
                    data["retirementTurns"] = 0
                }
                for prior in retired { try prior.verifyRetired() }
                try home.verify()
                try validateProcess()
                phase = "footprint"
                let sample = BatteryWorkerFootprint.current(ordinal: item.ordinal)
                try batteryWorkerRequire(sample.status == 0 && sample.error == nil && sample.pid == pid
                                         && sample.ordinal == item.ordinal && (sample.bytes ?? 0) > 0,
                                         "invalid family footprint")
                print("BATTERY-WORKER-FOOTPRINT source=\(BatteryWorkerFootprint.source) pid=\(sample.pid) ordinal=\(sample.ordinal) status=\(sample.status) bytes=\(sample.bytes.map(String.init) ?? "-") errno=\(sample.error.map(String.init) ?? "-")")
                data["sample"] = sample.json
                phase = "ready"
                try emit("ready", item, data)
                phase = "observed"
                try reply("observed", item)
                prefix.append(item.occurrence)
                scope = nil
            }
            phase = "terminal"
            try check()
            for prior in retired { try prior.verifyRetired() }
        } catch {
            if let scope, scope.failures.first != nil {
                for cause in scope.failures.causes { failures.record(BatteryWorkerError(cause.reason), phase: cause.phase) }
                if !(error is SnapshotFamilyEvidence.Propagated) { failures.record(error, phase: phase) }
            } else {
                failures.record(error, phase: phase)
            }
            do {
                try emit("terminal", nil, ["result": "stopped", "first": failures.first.map { $0.json as Any } ?? NSNull(),
                                           "secondary": failures.causes.dropFirst().map(\.json)])
            } catch {
                failures.record(error, phase: "transport")
            }
            throw BatteryWorkerError(failures.causes.map { "\($0.phase): \($0.reason)" }.joined(separator: "; "))
        }
        try emit("terminal", nil, ["result": "complete", "first": NSNull(), "secondary": []])
    }

    private static func retirementTurns(theme: String) throws -> Int {
        let application = NSApplication.shared
        let previous = application.appearance
        let opposite = NSAppearance(named: theme == "dark" ? .aqua : .darkAqua)
        try batteryWorkerRequire(opposite != nil, "missing retirement appearance")
        defer { application.appearance = previous }
        application.appearance = opposite
        let slice = Double(SnapshotReadiness.nanoseconds(SnapshotReadiness.slice)) / 1_000_000_000
        for _ in 0..<3 { CFRunLoopRunInMode(.defaultMode, slice, true) }
        return 3
    }
}
