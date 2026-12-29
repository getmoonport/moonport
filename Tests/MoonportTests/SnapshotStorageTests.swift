import AppKit
import SwiftUI
import Synchronization
import Testing
@testable import Moonport

private let storageOrderFilters = [
    "content-storage-bars-dark", "content-storage-disk-pin-dark", "content-storage-opaque-dark",
    "content-storage-content-620-dark", "content-storage-bars-ru-dark",
    "content-storage-bars-light", "content-storage-opaque-ru-light", "content-storage-window-1008-ru-light",
    "content-storage-narrow-924-ru-light",
]
private let storageFailureFilters = ["content-storage-opaque-ru-dark", "content-storage-narrow-924-ru-dark"]
private let storageSetupCause = "injected Storage setup failure after Russian opaque preparation"

extension SerialTests {
    @Suite @MainActor
    struct SnapshotStorageTests {
        @Test func inventoryPreservesNamesOrderAndSeeds() throws {
            let sources = VisualFixture.storageStates
            try #require(sources.count == 69)
            let originalWidths: [String: CGFloat] = ["narrow": 900, "medium": 1000, "wide": 1280]
            var localizedNames: [String] = []
            for language in [AppLanguage.en, .ru] {
                let entries = SnapshotStorage.inventory(for: language)
                try #require(entries.count == 103)
                let suffix = language == .ru ? "-ru" : ""
                for (index, state) in sources.enumerated() {
                    let entry = entries[index]
                    #expect(entry.state == state && entry.name == state + suffix)
                    #expect(entry.width == originalWidths[state, default: 1150] && !entry.constrained)
                }
                for (group, boundary) in [720, 700, 620, 600, 540, 480, 440].enumerated() {
                    for offset in -1...1 {
                        let entry = entries[69 + group * 3 + offset + 1]
                        let content = boundary + offset
                        #expect(entry.name == "content-\(content)" + suffix)
                        #expect(entry.state == (boundary == 620 ? "smart-many-open" : "trash-confirm"))
                        #expect(entry.width == CGFloat(content + 44) && entry.constrained)
                    }
                }
                for (group, boundary) in [1000, 1008, 1200, 1208].enumerated() {
                    for offset in -1...1 {
                        let entry = entries[90 + group * 3 + offset + 1]
                        let width = boundary + offset
                        #expect(entry.state == "ok" && entry.name == "window-\(width)" + suffix)
                        #expect(entry.width == CGFloat(width) && !entry.constrained)
                    }
                }
                let last = entries[102]
                #expect(last.state == "smart-failing" && last.name == "narrow-924" + suffix)
                #expect(last.width == 924 && last.constrained)
                #expect(entries.allSatisfy { SnapshotStorage.language(for: $0.name) == language })
                localizedNames += entries.map(\.name)
            }
            var fullNames: [String] = []
            for mode in ["dark", "light"] {
                let names = localizedNames.map { "\(SnapshotStorage.baseName(for: $0))-\(mode)" }
                #expect(names.count == 206 && Set(names).count == 206)
                #expect(zip(names, localizedNames).allSatisfy { $0 == "content-storage-\($1)-\(mode)" })
                fullNames += names
            }
            #expect(fullNames.count == 412 && Set(fullNames).count == 412)
            #expect(SnapshotStorage.barKinds == ["low", "critical", "smart-wear", "smart-failing", "status-loading"])
        }

        @Test(.enabled(if: ProcessInfo.processInfo.environment[SnapshotReadiness.environmentKey] == "candidate"
                       && ProcessInfo.processInfo.environment["MACDASH_SNAPSHOTS_ONLY"] == "fixture-selected-*"))
        func unmatchedDispatchDoesNoFixtureWork() throws {
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("moonport-storage-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: out) }
            let run = try SnapshotRun(out: out)
            let probe = UnmatchedStorageProbe()
            let appearance = NSApplication.shared.appearance
            let outerTrial = SnapshotReadiness.current
            let names = ["dark", "light"].flatMap { mode in
                [AppLanguage.en, .ru].flatMap { language in
                    SnapshotStorage.inventory(for: language).map { "\(SnapshotStorage.baseName(for: $0.name))-\(mode)" }
                }
            }
            var visited: [String] = []
            try SnapshotReadiness.withState("storage-prior", modeValue: "legacy") {
                try SnapshotStorage.$observer.withValue(probe) {
                    try SnapshotLifetime.$probe.withValue(probe) {
                        for mode in ["dark", "light"] {
                            SnapshotStorage.forEach(in: mode) { entry in
                                visited.append("\(SnapshotStorage.baseName(for: entry.name))-\(mode)")
                                SnapshotStorage.render(in: run, state: entry.state, name: entry.name, mode: mode,
                                                       width: entry.width, makeBar: { _ -> (Color, AppModel) in
                                    probe.events.append("bar")
                                    preconditionFailure("an unmatched Storage bar factory ran")
                                }) { _ in
                                    let _ = probe.events.append("content")
                                    Color.clear
                                }
                            }
                        }
                        try run.finishIfCandidateStopped()
                    }
                }
                #expect(NSApplication.shared.appearance === appearance)
                #expect(SnapshotReadiness.current?.state == "storage-prior" && SnapshotReadiness.current?.mode == .legacy)
            }
            #expect(SnapshotReadiness.current?.state == outerTrial?.state && SnapshotReadiness.current?.mode == outerTrial?.mode)
            #expect(visited == names && visited.count == 412)
            #expect(probe.events.isEmpty, "unmatched Storage fixture events: \(probe.events)")
            #expect(try FileManager.default.contentsOfDirectory(atPath: out.appendingPathComponent("current").path).isEmpty)
        }
    }

    @Test(.enabled(if: storageLiveEnabled(filters: storageOrderFilters)))
    @MainActor
    func liveCanarySnapshotStorageOrder() throws {
        let out = try guardedStorageOutput(filters: storageOrderFilters)
        let expected = Array(storageOrderFilters.prefix(5).reversed()) + Array(storageOrderFilters.suffix(4).reversed())
        let probe = StorageRenderProbe(expected: expected, reversesOrder: true)
        try probe.runContent()
        #expect(probe.prepared == expected && probe.built == expected && probe.placed == expected)
        #expect(probe.written == expected && probe.cleaned == expected && probe.restored == expected)
        #expect(probe.childCount == 15 && probe.scales == Array(repeating: 2, count: 9))
        let rows = expected.map { "\($0)\tok" } + storageOrderFilters.map { "# only: \($0)" } + ["# complete 9 states (filtered)"]
        #expect(try String(contentsOf: out.appendingPathComponent("rendered.tsv"), encoding: .utf8)
                == rows.joined(separator: "\n") + "\n")
        let current = out.appendingPathComponent("current")
        #expect(try FileManager.default.contentsOfDirectory(atPath: current.path).sorted() == expected.map { "\($0).png" }.sorted())
        for name in expected {
            let file = current.appendingPathComponent("\(name).png")
            let bytes = try Data(contentsOf: file).count
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            let length = try #require(attributes[.size] as? NSNumber)
            #expect(attributes[.type] as? FileAttributeType == .typeRegular && bytes > 0 && length.intValue == bytes)
            print("STORAGE-FILE state=\(name) bytes=\(bytes) file_bytes=\(length)")
        }
        probe.verifyTotals()
    }

    @Test(.enabled(if: storageLiveEnabled(filters: storageFailureFilters)))
    @MainActor
    func liveCanarySnapshotStorageFailure() throws {
        let out = try guardedStorageOutput(filters: storageFailureFilters)
        let expected = Array(storageFailureFilters.prefix(1))
        let state = try #require(expected.first)
        let probe = StorageRenderProbe(expected: expected, reversesOrder: false)
        let consumed = Mutex(false)
        var diagnostic: String?
        withKnownIssue("The Russian opaque Storage fixture records its deliberate setup failure") {
            do {
                try probe.runContent()
            } catch let error as WindowCaptureError {
                diagnostic = error.description
            } catch {
                Issue.record("unexpected Storage failure: \(error)")
            }
        } matching: { issue in
            guard case .unconditional = issue.kind, issue.comments.count == 1,
                  issue.comments.first?.rawValue == "\(state): snapshot failed, run stopped: \(storageSetupCause)"
            else { return false }
            return consumed.withLock { matched in
                guard !matched else { return false }
                matched = true
                return true
            }
        }
        #expect(consumed.withLock { $0 })
        #expect(diagnostic == "snapshot run stopped at \(state): \(storageSetupCause); rendered.tsv not written")
        #expect(probe.prepared == expected && probe.cleaned == expected && probe.restored == expected)
        #expect(probe.built.isEmpty && probe.placed.isEmpty && probe.written.isEmpty && probe.childCount == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
        probe.verifyTotals()
        print("STORAGE-FAILURE state=\(state) cause=\(diagnostic ?? "missing")")
    }
}

private func storageLiveEnabled(filters: [String]) -> Bool {
    let environment = ProcessInfo.processInfo.environment
    return environment["MACDASH_LIVE"] == "1" && environment[SnapshotReadiness.environmentKey] == "candidate"
        && SnapshotEnv.outDir != nil && SnapshotEnv.onlyPatterns == filters
}

@MainActor
private func guardedStorageOutput(filters: [String]) throws -> URL {
    try #require(storageLiveEnabled(filters: filters))
    let out = try #require(SnapshotEnv.outDir)
    let fixedHome = try #require(ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"])
    let accountHome = try #require(getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) })
    let home = NSHomeDirectory()
    func canonical(_ path: String) -> URL {
        URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
    }
    try #require(fixedHome.hasPrefix("/") && canonical(fixedHome) == canonical(home), "fixed home is ineffective")
    try #require(!accountHome.isEmpty && canonical(home) != canonical(accountHome) && canonical(home) != canonical(out.path),
                 "isolated home must differ from the account home and snapshot output")
    try #require(SnapshotEnv.formattingLocaleIsPinned(), "missing effective pins: \(SnapshotEnv.localeReport())")
    print("STORAGE-ENV readiness=candidate home=\(home) fixed_home=\(fixedHome) filters=\(filters) \(SnapshotEnv.localeReport())")
    return out
}

@MainActor
private final class UnmatchedStorageProbe: SnapshotStorage.Observer, SnapshotLifetime.Probe {
    let reversesOrder = false
    var events: [String] = []

    func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws {
        events.append("prepare \(name)")
        throw WindowCaptureError(description: "an unmatched Storage fixture reached preparation")
    }
    func willSeed(_ state: String, barKind: String?) { events.append("seed") }
    func didPrepareBar(_ model: AppModel, kind: String) { events.append("prepared bar \(kind)") }
    func didPrepare(_ model: AppModel, ui: StorageInteraction) throws { events.append("prepared") }
    func didBuild(_ model: AppModel, ui: StorageInteraction) { events.append("build") }
    func didPlace(_ host: NSView, _ window: NSWindow) throws { events.append("place") }
    func willWrite() { events.append("write") }
    func willRestore() { events.append("restore") }
}

private struct StorageInputs: Equatable {
    let language: AppLanguage
    let choice: LanguageChoice
    let rawLanguage: NSObject?
    let rawChoice: NSObject?
    let rawOpacity: NSObject?

    @MainActor
    init() {
        language = L10nStore.shared.language
        choice = L10nStore.shared.choice
        let defaults = UserDefaults.standard
        rawLanguage = defaults.object(forKey: L10nStore.defaultsKey) as? NSObject
        rawChoice = defaults.object(forKey: L10nStore.choiceKey) as? NSObject
        rawOpacity = defaults.object(forKey: GlassTint.fixtureReduceTransparencyKey) as? NSObject
    }

    @MainActor
    func restore() {
        let store = L10nStore.shared
        store.choice = choice
        store.language = language
        let defaults = UserDefaults.standard
        for (key, value) in [(L10nStore.defaultsKey, rawLanguage), (L10nStore.choiceKey, rawChoice)] {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
    }
}

@MainActor
private final class StorageRenderProbe: SnapshotStorage.Observer, SnapshotLifetime.Probe {
    private struct Child {
        weak var model: AppModel?
        let kind: String
    }

    let expected: [String]
    let reversesOrder: Bool
    private(set) var prepared: [String] = []
    private(set) var built: [String] = []
    private(set) var placed: [String] = []
    private(set) var written: [String] = []
    private(set) var cleaned: [String] = []
    private(set) var restored: [String] = []
    private(set) var childCount = 0
    private(set) var scales: [CGFloat] = []
    private var name = ""
    private var seeds: [String?] = []
    private var children: [Child] = []
    private var callbackHits = 0
    private weak var model: AppModel?
    private weak var ui: StorageInteraction?
    private weak var host: NSView?
    private weak var window: NSWindow?

    init(expected: [String], reversesOrder: Bool) {
        self.expected = expected
        self.reversesOrder = reversesOrder
    }

    private var language: AppLanguage { name.hasSuffix("-ru-dark") || name.hasSuffix("-ru-light") ? .ru : .en }
    private var opaque: Bool { name.hasPrefix("content-storage-opaque-") }
    private var bars: Bool { name.hasPrefix("content-storage-bars-") }
    private var appearance: NSAppearance.Name { name.hasSuffix("-dark") ? .darkAqua : .aqua }
    private var liveChildren: Int { children.compactMap(\.model).count }
    private var released: Bool { model == nil && ui == nil && liveChildren == 0 && host == nil && window == nil }

    func runContent() throws {
        let previous = NSApplication.shared.appearance
        let trial = SnapshotReadiness.current
        defer {
            #expect(NSApplication.shared.appearance === previous)
            #expect(SnapshotReadiness.current?.state == trial?.state && SnapshotReadiness.current?.mode == trial?.mode)
            #expect(released)
        }
        try SnapshotStorage.$observer.withValue(self) {
            try SnapshotLifetime.$probe.withValue(self) {
                try SerialTests.SnapshotTests().contentStates()
            }
        }
    }

    func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws {
        #expect(released && restored == prepared)
        #expect(SnapshotReadiness.current == nil)
        try #require(prepared.count < expected.count, "unexpected Storage preparation: \(name)")
        #expect(name == expected[prepared.count])
        self.name = name
        prepared.append(name)
        seeds.removeAll()
        children.removeAll()
        callbackHits = 0
        #expect(NSApplication.shared.appearance?.name == appearance)
        #expect(VisualFixture.forced && NSScroller.preferredScrollerStyle == .overlay)

        let settings = AppSettings.shared
        let original = StorageInputs()
        let key = GlassTint.fixtureReduceTransparencyKey
        let originalArgument = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[key] as? NSObject
        let originalCallback = settings.onAssessmentSettingsChange
        cleanup.register {
            original.restore()
            SnapshotStorageOpacity.replace(originalArgument)
            settings.onAssessmentSettingsChange = originalCallback
            let restoredArgument = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[key] as? NSObject
            #expect(restoredArgument == originalArgument)
            #expect(StorageInputs() == original)
        }
        let counting = prepared.count.isMultiple(of: 2) || !reversesOrder
        if counting {
            settings.onAssessmentSettingsChange = { _ in self.callbackHits += 1 }
        } else {
            settings.onAssessmentSettingsChange = nil
        }
        if opaque {
            L10nStore.shared.language = language == .en ? .ru : .en
            let defaults = UserDefaults.standard
            if language == .en {
                defaults.removeObject(forKey: L10nStore.defaultsKey)
            } else {
                defaults.set(AppLanguage.ru.rawValue, forKey: L10nStore.defaultsKey)
            }
        }
        let expectedArgument: Bool? = opaque ? (language == .en ? nil : false) : true
        SnapshotStorageOpacity.replace(expectedArgument)
        let incomingArgument = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[key] as? NSObject
        let expectedObject: NSObject? = expectedArgument.map { NSNumber(value: $0) }
        #expect(incomingArgument == expectedObject)
        let incoming = StorageInputs()
        if let expectedArgument {
            #expect(incoming.rawOpacity == NSNumber(value: expectedArgument))
        }
        cleanup.register {
            let actual = StorageInputs()
            let argument = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[key] as? NSObject
            #expect(argument == incomingArgument)
            print("STORAGE-ARGUMENT state=\(name) incoming=\(String(describing: incomingArgument)) restored=\(String(describing: argument))")
            #expect(actual == incoming, "Storage inputs differ after cleanup for \(name)")
            let callback = settings.onAssessmentSettingsChange
            #expect((callback != nil) == counting && self.callbackHits == 0)
            callback?(settings.assessmentSettings)
            #expect(self.callbackHits == (counting ? 1 : 0))
            self.cleaned.append(name)
            print("STORAGE-CLEANUP state=\(name) language=\(actual.language.rawValue) choice=\(actual.choice.rawValue) "
                  + "raw_language=\(String(describing: actual.rawLanguage)) raw_opacity=\(String(describing: actual.rawOpacity)) "
                  + "callback_hits=\(self.callbackHits)")
        }
    }

    func willSeed(_ state: String, barKind: String?) {
        seeds.append(barKind)
        let store = L10nStore.shared
        let activeOpacity = UserDefaults.standard.bool(forKey: GlassTint.fixtureReduceTransparencyKey)
        #expect(store.language == language && store.choice == .en && activeOpacity == opaque)
        #expect((state == "opaque") == opaque && (state == "bars") == bars)
        print("STORAGE-SEED state=\(name) fixture=\(barKind ?? state) language=\(store.language.rawValue) "
              + "choice=\(store.choice.rawValue) opacity=\(activeOpacity)")
    }

    func didPrepareBar(_ model: AppModel, kind: String) {
        #expect(children.allSatisfy { $0.model != nil && $0.model !== model })
        #expect(model.settings === AppSettings.shared && model.settings.onAssessmentSettingsChange != nil)
        children.append(Child(model: model, kind: kind))
        childCount += 1
    }

    func didPrepare(_ model: AppModel, ui: StorageInteraction) throws {
        let kinds = bars ? SnapshotStorage.barKinds : []
        #expect(seeds == [nil] + kinds.map(Optional.some))
        #expect(children.map(\.kind) == kinds && liveChildren == kinds.count)
        #expect(children.allSatisfy { $0.model !== model })
        #expect(model.settings === AppSettings.shared && model.settings.onAssessmentSettingsChange != nil)
        #expect(ui.router.destination.page == .storage && ui.selection.id == model.storage.presentation.selected)
        self.model = model
        self.ui = ui
        if !reversesOrder { throw WindowCaptureError(description: storageSetupCause) }
    }

    func didBuild(_ model: AppModel, ui: StorageInteraction) {
        #expect(built.count + 1 == prepared.count && written.count == built.count)
        #expect(model === self.model && ui === self.ui)
        #expect(SnapshotReadiness.current?.state == name && SnapshotReadiness.current?.mode == .candidate)
        built.append(name)
    }

    func didPlace(_ host: NSView, _ window: NSWindow) {
        #expect(placed.count + 1 == built.count && model != nil && ui != nil)
        #expect(host.window === window && host.superview === window.contentView && window.backingScaleFactor == 2)
        #expect(SnapshotReadiness.current?.state == name && SnapshotReadiness.current?.mode == .candidate)
        placed.append(name)
        scales.append(window.backingScaleFactor)
        self.host = host
        self.window = window
    }

    func willWrite() {
        #expect(written.count + 1 == placed.count && cleaned.count == written.count)
        #expect(model != nil && ui != nil && liveChildren == (bars ? 5 : 0))
        #expect(SnapshotReadiness.current == nil)
        written.append(name)
    }

    func willRestore() {
        #expect(released && cleaned == prepared)
        #expect(SnapshotReadiness.current == nil && NSApplication.shared.appearance?.name == appearance)
        restored.append(name)
        print("STORAGE-RESTORE state=\(name) released=\(released)")
    }

    func verifyTotals() {
        #expect(released)
        print("STORAGE-TOTAL prepared=\(prepared) built=\(built.count) placed=\(placed.count) written=\(written.count) "
              + "cleaned=\(cleaned.count) restored=\(restored.count) children=\(childCount) scale=\(scales)")
    }
}
