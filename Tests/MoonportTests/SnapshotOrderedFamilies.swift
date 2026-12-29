import CoreFoundation
import Darwin
import Foundation
import Testing
@testable import Moonport

@MainActor
enum SnapshotOrderedCatalog {
    typealias Object = BatteryWorkerJSON.Object
    static let limit = 3

    static func rows(_ theme: String) throws -> [Object] {
        let storage = [.en, .ru].flatMap { (language: AppLanguage) in
            SnapshotStorage.inventory(for: language)
        }
        let seeds = Dictionary(uniqueKeysWithValues: storage.map {
            (SnapshotStorage.baseName(for: $0.name) + "-" + theme, $0.state)
        })
        let phones = Dictionary(uniqueKeysWithValues: SnapshotIPhone.inventory().map { ($0.name(in: theme), $0) })
        let battery = Dictionary(uniqueKeysWithValues: SnapshotBattery.inventory().map { ($0.name(in: theme), $0) })
        return try SnapshotFamilyInventory.entries(theme).map { entry in
            let seed = seeds[entry.name]
            let phone = phones[entry.name]
            let batteryEntry = battery[entry.name]
            try batteryWorkerRequire((seed != nil) == (entry.family == .storageEnglish || entry.family == .storageRussian)
                                     && (phone != nil) == (entry.family == .iphone)
                                     && (batteryEntry != nil) == (entry.family == .battery), "missing typed family catalog entry")
            return ["state": entry.name, "family": String(describing: entry.family),
                    "storageSeed": seed as Any? ?? NSNull(), "phoneRoles": phone.map { $0.roles.map(\.rawValue) } as Any? ?? NSNull(),
                    "imports": phone?.kind == .imports, "raw": batteryEntry?.roles.contains(.raw) == true]
        }
    }

    static func bytes() throws -> Data {
        try JSONSerialization.data(withJSONObject: ["version": 1, "limit": limit, "dark": rows("dark"), "light": rows("light")],
                                   options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func validate(_ plan: SnapshotFamilyPlan, authority: Object) throws {
        let standard = try bytes()
        let declared = authority["catalogSHA"] as? String
        let admittedLimit: Int
        if declared == batteryWorkerSHA(standard) {
            admittedLimit = limit
        } else {
            admittedLimit = 12
            guard var expanded = try JSONSerialization.jsonObject(with: standard) as? Object else {
                throw BatteryWorkerError("invalid ordered catalog")
            }
            expanded["limit"] = admittedLimit
            let data = try JSONSerialization.data(withJSONObject: expanded, options: [.sortedKeys, .withoutEscapingSlashes])
            guard declared == batteryWorkerSHA(data) else {
                throw BatteryWorkerError("ordered family authority differs from the plan or catalog")
            }
        }
        guard let theme = authority["theme"] as? String, let states = authority["states"] as? [String],
              (1...admittedLimit).contains(states.count), states.count == plan.items.count,
              zip(plan.items, states).allSatisfy({ $0.theme == theme && $0.state.utf8.elementsEqual($1.utf8) }) else {
            throw BatteryWorkerError("ordered family authority differs from the plan or catalog")
        }
    }
}

@MainActor
final class SnapshotOrderedEvidence: SnapshotBattery.Observer {
    private final class WeakModel {
        weak var model: AppModel?
        init(_ model: AppModel) { self.model = model }
    }

    private let item: SnapshotFamilyPlan.Item
    private let family: SnapshotFamilyInventory.Family
    private let entry: SnapshotBattery.Entry?
    private var prepared = false
    private var blocks = 0
    private var seeds: [SnapshotBattery.Role] = []
    private var models: [WeakModel] = []
    private var builds = 0
    private var failure: BatteryWorkerError?
    private var raw: BatteryWorkerJSON.Object?
    private var rawDirectory: URL?
    private var rawSuite: String?
    private weak var rawOwner: SnapshotBattery.RawOwner<AppSettings>?
    private weak var privateSettings: AppSettings?
    let reversesOrder = false

    init(item: SnapshotFamilyPlan.Item, entry: SnapshotFamilyInventory.Entry) {
        self.item = item
        family = entry.family
        self.entry = entry.family == .battery ? SnapshotBattery.inventory().first {
            $0.name(in: item.theme).utf8.elementsEqual(item.state.utf8)
        } : nil
    }

    func withObservers(_ draw: () throws -> Void) throws {
        if family == .battery {
            try SnapshotBattery.$observer.withValue(self, operation: draw)
        } else {
            try draw()
        }
    }

    func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws {
        try batteryWorkerRequire(!prepared && entry != nil && name.utf8.elementsEqual(item.state.utf8),
                                 "wrong or repeated ordered Battery preparation")
        prepared = true
    }

    func willMakeBlock() {
        if !prepared || blocks != seeds.count || !models.isEmpty {
            failure = failure ?? BatteryWorkerError("unexpected ordered Battery block")
        }
        blocks += 1
    }

    func willSeed(_ role: SnapshotBattery.Role) {
        if blocks != seeds.count + 1 || entry?.roles.dropFirst(seeds.count).first != role
            || L10nStore.shared.language != entry?.seedLanguage {
            failure = failure ?? BatteryWorkerError("wrong ordered Battery seed or language")
        }
        seeds.append(role)
    }

    func didPrepare(_ fixture: SnapshotBattery.Fixture) throws {
        if let failure { throw failure }
        guard let entry else { throw BatteryWorkerError("missing ordered Battery entry") }
        try batteryWorkerRequire(prepared && models.isEmpty && blocks == seeds.count && seeds == entry.roles
                                 && fixture.entry == entry && fixture.models.count == seeds.count
                                 && Set(fixture.models.map(ObjectIdentifier.init)).count == seeds.count
                                 && L10nStore.shared.language == entry.displayLanguage, "wrong ordered Battery fixture")
        for (role, model) in zip(seeds, fixture.models) where role != .raw {
            try batteryWorkerRequire(model.settings === AppSettings.shared, "unexpected private Battery settings")
        }
        if let index = seeds.firstIndex(of: .raw) {
            guard let owner = fixture.raw, let identity = owner.identity, let settings = owner.settings else {
                throw BatteryWorkerError("Raw owner acquisition not proved")
            }
            let model = fixture.models[index]
            let prefix = "MoonportTests.settings.\(getpid())."
            let suffix = String(owner.suite.dropFirst(prefix.count))
            let stored = owner.storedRaw as? NSNumber
            try batteryWorkerRequire(owner.suite.hasPrefix(prefix) && UUID(uuidString: suffix)?.uuidString == suffix
                                     && owner.directory.lastPathComponent == "md-snap-batraw-\(getpid()).\(suffix)"
                                     && identity.isDirectory && model.reportFileURL.deletingLastPathComponent() == owner.directory
                                     && settings !== AppSettings.shared && model.settings === settings && settings.batteryShowsRawMac
                                     && stored.map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } == true,
                                     "Raw settings, model or directory binding")
            let held = try BatteryWorkerDirectory(path: owner.directory.path)
            try batteryWorkerRequire(held.identity.device == Int64(identity.device) && held.identity.inode == identity.inode,
                                     "Raw directory identity differs")
            rawOwner = owner
            privateSettings = settings
            rawDirectory = owner.directory
            rawSuite = owner.suite
            raw = ["suite": owner.suite, "directory": owner.directory.path, "device": Int64(identity.device),
                   "inode": identity.inode, "stored": true, "privateSettings": true]
        } else {
            try batteryWorkerRequire(fixture.raw == nil, "unexpected Raw owner")
        }
        models = fixture.models.map(WeakModel.init)
    }

    func didBuild(_ fixture: SnapshotBattery.Fixture) {
        if builds != 0 || fixture.entry != entry || fixture.models.count != models.count
            || !zip(fixture.models, models).allSatisfy({ $0 === $1.model }) {
            failure = failure ?? BatteryWorkerError("wrong ordered Battery build owners")
        }
        builds += 1
    }

    func finish() throws -> BatteryWorkerJSON.Object {
        if let failure { throw failure }
        if family == .battery {
            try batteryWorkerRequire(prepared && builds == 1 && models.allSatisfy { $0.model == nil }
                                     && rawOwner == nil && privateSettings == nil, "ordered Battery retirement is unproved")
        }
        if let rawDirectory, let rawSuite {
            try SnapshotContentInputs.requireAbsent(rawDirectory, context: "Raw directory removal")
            try batteryWorkerRequire(UserDefaults.standard.persistentDomain(forName: rawSuite)?.isEmpty != false,
                                     "Raw suite removal unproved")
        }
        return ["family": String(describing: family), "raw": raw as Any? ?? NSNull()]
    }
}

extension SerialTests {
    @Test @MainActor
    func orderedFamilyCatalog() throws {
        let bytes = try SnapshotOrderedCatalog.bytes()
        let catalog = try #require(JSONSerialization.jsonObject(with: bytes) as? BatteryWorkerJSON.Object)
        #expect(try SnapshotOrderedCatalog.bytes() == bytes)
        #expect(catalog["version"] as? Int == 1)
        #expect(catalog["limit"] as? Int == SnapshotOrderedCatalog.limit)
        var names: Set<Data> = []
        for theme in ["dark", "light"] {
            let rows = try #require(catalog[theme] as? [BatteryWorkerJSON.Object])
            let entries = SnapshotFamilyInventory.entries(theme)
            #expect(rows.count == 510)
            #expect(rows.compactMap { $0["state"] as? String } == entries.map(\.name))
            #expect(rows.compactMap { $0["family"] as? String } == entries.map { String(describing: $0.family) })
            for row in rows {
                let state = try #require(row["state"] as? String)
                #expect(names.insert(Data(state.utf8)).inserted)
                #expect(state.hasSuffix("-" + theme))
            }
            for (language, family) in [(AppLanguage.en, "storageEnglish"), (.ru, "storageRussian")] {
                let storage = rows.filter { $0["family"] as? String == family }
                #expect(storage.compactMap { $0["storageSeed"] as? String } == SnapshotStorage.inventory(for: language).map(\.state))
            }
            let phones = rows.filter { $0["family"] as? String == "iphone" }
            #expect(phones.compactMap { $0["phoneRoles"] as? [String] } == SnapshotIPhone.inventory().map { $0.roles.map(\.rawValue) })
            #expect(phones.compactMap { $0["imports"] as? Bool } == SnapshotIPhone.inventory().map { $0.kind == .imports })
            #expect(rows.filter { $0["raw"] as? Bool == true }.compactMap { $0["state"] as? String } ==
                    SnapshotBattery.inventory().filter { $0.roles.contains(.raw) }.map { $0.name(in: theme) })
        }
        #expect(names.count == 1_020)
        if ProcessInfo.processInfo.environment["SNAPSHOT_EXPORT_ORDERED"] == "1" {
            print("ORDERED-CATALOG " + String(decoding: bytes, as: UTF8.self))
        }
    }
}
