import AppKit
import SwiftUI
import Synchronization
import Testing
@testable import Moonport

private let r18OrderFilters = [
    "content-soc-r18-light-dark", "content-soc-r18-en-dark", "content-soc-r18-ru-dark",
    "content-soc-r18-long-dark", "content-soc-control-memory-ranking-dark", "content-soc-control-home-neighbors-dark",
    "content-soc-r18-light-light", "content-soc-r18-home-tile-light", "content-soc-r18-failure-light",
    "content-soc-r18-confirm-light", "content-soc-control-home-neighbors-light",
]
private let r18FailureFilters = ["content-soc-r18-en-dark", "content-soc-r18-ru-dark"]
private let r18SetupCause = "injected R18 setup failure"

extension SerialTests {
    @Suite @MainActor
    struct SnapshotSocR18Tests {
        @Test func inventoryPreservesNamesWidthsAndLanguages() throws {
            let states = SocR18Fixture.states
            try #require(states.count == 79)
            let bases = states.map { "content-soc-r18-\($0)" } +
                ["content-soc-control-memory-ranking", "content-soc-control-home-neighbors"]
            let kinds = states.map(SnapshotSocR18.Entry.Kind.r18) + [.memoryRanking, .homeNeighbors]
            let widths: [String: CGFloat] = ["narrow": 900, "long": 900, "middle": 1000, "wide": 1280]
            var fullNames: [String] = []
            for mode in ["dark", "light"] {
                let filters = ["en", "ru", "light", "long"].map { "content-soc-r18-\($0)-\(mode)" }
                for reversed in [false, true] {
                    let entries = SnapshotSocR18.inventory(reversed: reversed)
                    try #require(entries.count == 81)
                    let indexes = reversed ? Array(bases.indices.reversed()) : Array(bases.indices)
                    let names = entries.map { $0.name(in: mode) }
                    #expect(names == indexes.map { "\(bases[$0])-\(mode)" })
                    for (entry, index) in zip(entries, indexes) {
                        #expect(entry.base == bases[index] && entry.kind == kinds[index])
                        if index < states.count {
                            let state = states[index]
                            let width = widths[state, default: 1150]
                            #expect(entry.contentWidth == width && entry.captureWidth == width + 40)
                            #expect(entry.seedLanguage == (state == "light" || state == "ru" ? .en : .ru))
                            #expect(entry.displayLanguage == (state == "en" ? .en : .ru))
                        } else {
                            #expect(entry.contentWidth == 1094 && entry.captureWidth == 1094)
                            #expect(entry.seedLanguage == .en && entry.displayLanguage == .en)
                        }
                    }
                    let selected = entries.filter { SnapshotEnv.selects($0.name(in: mode), patterns: filters) }
                    let selectedStates = reversed ? ["long", "ru", "en", "light"] : ["light", "en", "ru", "long"]
                    #expect(selected.map(\.kind) == selectedStates.map(SnapshotSocR18.Entry.Kind.r18))
                    #expect(selected.map(\.seedLanguage) == (reversed ? [.ru, .en, .ru, .en] : [.en, .ru, .en, .ru]))
                    #expect(selected.map(\.displayLanguage) == (reversed ? [.ru, .ru, .en, .ru] : [.ru, .en, .ru, .ru]))
                    if !reversed { fullNames += names }
                }
            }
            #expect(fullNames.count == 162 && Set(fullNames).count == 162)
        }

        @Test(.enabled(if: ProcessInfo.processInfo.environment[SnapshotReadiness.environmentKey] == "candidate"
                       && ProcessInfo.processInfo.environment["MACDASH_SNAPSHOTS_ONLY"] == "fixture-selected-*"))
        func unmatchedR18DispatchDoesNoFixtureWork() throws {
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("moonport-r18-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: out) }
            let run = try SnapshotRun(out: out)
            let probe = R18DispatchProbe()
            let appearance = NSApplication.shared.appearance
            let outerTrial = SnapshotReadiness.current
            try SnapshotReadiness.withState("r18-prior", modeValue: "legacy") {
                try SnapshotSocR18.$observer.withValue(probe) {
                    try SnapshotLifetime.$probe.withValue(probe) {
                        for mode in ["dark", "light"] {
                            try SnapshotSocR18.render(in: run, mode: mode, makeModel: probe.makeModel, homeControl: probe.homeControl,
                                                      content: probe.content)
                        }
                        try run.finishIfCandidateStopped()
                    }
                }
                #expect(NSApplication.shared.appearance === appearance)
                #expect(SnapshotReadiness.current?.state == "r18-prior" && SnapshotReadiness.current?.mode == .legacy)
            }
            #expect(SnapshotReadiness.current?.state == outerTrial?.state && SnapshotReadiness.current?.mode == outerTrial?.mode)
            #expect(probe.events.isEmpty, "unmatched SoC R18 fixture events: \(probe.events)")
            #expect(try FileManager.default.contentsOfDirectory(atPath: out.path) == ["current"])
            #expect(try FileManager.default.contentsOfDirectory(atPath: out.appendingPathComponent("current").path).isEmpty)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment[SnapshotReadiness.environmentKey] == "candidate"
                   && ProcessInfo.processInfo.environment["MACDASH_SNAPSHOTS_ONLY"] == "content-soc-*"))
    @MainActor
    func selectedInvalidR18StopsRun() throws {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("moonport-r18-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: out) }
        let run = try SnapshotRun(out: out)
        let invalid = SnapshotSocR18.Entry(kind: .r18("invalid-fixture"), base: "content-soc-r18-invalid-fixture",
                                          contentWidth: 1150, captureWidth: 1190, seedLanguage: .en, displayLanguage: .ru)
        let next = try #require(SnapshotSocR18.inventory().first { $0.kind == .r18("en") })
        let state = invalid.name(in: "dark")
        let cause = "invalid SocR18Fixture state invalid-fixture"
        let probe = R18DispatchProbe(expected: state)
        let appearance = NSApplication.shared.appearance
        let outerTrial = SnapshotReadiness.current
        try SnapshotReadiness.withState("r18-prior", modeValue: "legacy") {
            expectR18Issue(state: state, cause: cause) {
                do {
                    try SnapshotSocR18.$observer.withValue(probe) {
                        try SnapshotLifetime.$probe.withValue(probe) {
                            for entry in [invalid, next] {
                                try SnapshotSocR18.dispatch(entry, in: run, mode: "dark", makeModel: probe.makeModel,
                                                            homeControl: probe.homeControl, content: probe.content)
                            }
                        }
                    }
                } catch {
                    Issue.record("SoC R18 dispatch escaped the runner: \(error)")
                }
            }
            #expect(probe.events == ["prepare \(state)", "cleanup", "restore"])
            #expect(NSApplication.shared.appearance === appearance)
            #expect(SnapshotReadiness.current?.state == "r18-prior" && SnapshotReadiness.current?.mode == .legacy)
            let error = #expect(throws: WindowCaptureError.self) { try run.finishIfCandidateStopped() }
            #expect(error?.description == "snapshot run stopped at \(state): \(cause); rendered.tsv not written")
            print("R18-INVALID state=\(state) events=\(probe.events) diagnostic=\(error?.description ?? "missing")")
        }
        #expect(NSApplication.shared.appearance === appearance)
        #expect(SnapshotReadiness.current?.state == outerTrial?.state && SnapshotReadiness.current?.mode == outerTrial?.mode)
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
    }

    @Test(.enabled(if: r18LiveEnabled(filters: r18OrderFilters)))
    @MainActor
    func liveCanarySnapshotSocR18Order() throws {
        let out = try guardedR18Output(filters: r18OrderFilters)
        let expected = Array(r18OrderFilters.prefix(6).reversed()) + Array(r18OrderFilters.suffix(5).reversed())
        let probe = R18RenderProbe(expected: expected, reversesOrder: true)
        try probe.runContent()
        #expect(probe.preparing == expected && probe.seeded == expected && probe.prepared == expected)
        #expect(probe.built == expected && probe.placed == expected && probe.written == expected)
        #expect(probe.cleaned == expected && probe.restored == expected)
        #expect(probe.scales == Array(repeating: 2, count: 11))
        let rows = expected.map { "\($0)\tok" } + r18OrderFilters.map { "# only: \($0)" } + ["# complete 11 states (filtered)"]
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
            print("R18-FILE state=\(name) bytes=\(bytes) file_bytes=\(length)")
        }
        probe.verifyTotals()
    }

    @Test(.enabled(if: r18LiveEnabled(filters: r18FailureFilters)))
    @MainActor
    func liveCanarySnapshotSocR18Failure() throws {
        let out = try guardedR18Output(filters: r18FailureFilters)
        let expected = Array(r18FailureFilters.prefix(1))
        let state = try #require(expected.first)
        let probe = R18RenderProbe(expected: expected, reversesOrder: false)
        var diagnostic: String?
        expectR18Issue(state: state, cause: r18SetupCause) {
            do {
                try probe.runContent()
            } catch let error as WindowCaptureError {
                diagnostic = error.description
            } catch {
                Issue.record("unexpected SoC R18 failure: \(error)")
            }
        }
        #expect(diagnostic == "snapshot run stopped at \(state): \(r18SetupCause); rendered.tsv not written")
        #expect(probe.preparing == expected && probe.seeded == expected && probe.prepared == expected)
        #expect(probe.cleaned == expected && probe.restored == expected)
        #expect(probe.built.isEmpty && probe.placed.isEmpty && probe.written.isEmpty && probe.scales.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
        probe.verifyTotals()
        print("R18-FAILURE state=\(state) diagnostic=\(diagnostic ?? "missing")")
    }
}

@MainActor
private func expectR18Issue(state: String, cause: String, _ operation: () -> Void) {
    let consumed = Mutex(false)
    withKnownIssue("The selected SoC R18 fixture records its deliberate setup failure") {
        operation()
    } matching: { issue in
        guard case .unconditional = issue.kind, issue.comments.count == 1,
              issue.comments.first?.rawValue == "\(state): snapshot failed, run stopped: \(cause)"
        else { return false }
        return consumed.withLock { matched in
            guard !matched else { return false }
            matched = true
            return true
        }
    }
    #expect(consumed.withLock { $0 })
}

@MainActor
private final class R18DispatchProbe: SnapshotSocR18.Observer, SnapshotLifetime.Probe {
    let reversesOrder = false
    let expected: String?
    private(set) var events: [String] = []

    init(expected: String? = nil) {
        self.expected = expected
    }

    func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws {
        events.append("prepare \(name)")
        guard name == expected else { throw WindowCaptureError(description: "unexpected SoC R18 preparation: \(name)") }
        cleanup.register { self.events.append("cleanup") }
    }

    func willSeed() { events.append("seed") }
    func didPrepare(_ model: AppModel) throws { events.append("prepared") }
    func didBuild(_ model: AppModel) { events.append("build") }
    func didPlace(_ host: NSView, _ window: NSWindow) throws { events.append("place") }
    func willWrite() { events.append("write") }
    func willRestore() { events.append("restore") }

    func makeModel() -> AppModel {
        preconditionFailure("unexpected SoC R18 model construction")
    }

    func homeControl() -> AppModel {
        preconditionFailure("unexpected SoC R18 Home control")
    }

    func content(_ model: AppModel, _ state: String, _ width: CGFloat) -> Color {
        events.append("content")
        return .clear
    }
}

private func r18LiveEnabled(filters: [String]) -> Bool {
    let environment = ProcessInfo.processInfo.environment
    return environment["MACDASH_LIVE"] == "1" && environment[SnapshotReadiness.environmentKey] == "candidate"
        && SnapshotEnv.outDir != nil && SnapshotEnv.onlyPatterns == filters
}

@MainActor
private func guardedR18Output(filters: [String]) throws -> URL {
    try #require(r18LiveEnabled(filters: filters))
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
    print("R18-ENV readiness=candidate home=\(home) fixed_home=\(fixedHome) filters=\(filters) \(SnapshotEnv.localeReport())")
    return out
}

private struct R18Inputs: Equatable {
    let language: AppLanguage
    let choice: LanguageChoice
    let rawLanguage: NSObject?
    let rawChoice: NSObject?

    @MainActor
    init() {
        language = L10nStore.shared.language
        choice = L10nStore.shared.choice
        let defaults = UserDefaults.standard
        rawLanguage = defaults.object(forKey: L10nStore.defaultsKey) as? NSObject
        rawChoice = defaults.object(forKey: L10nStore.choiceKey) as? NSObject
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
private final class R18RenderProbe: SnapshotSocR18.Observer, SnapshotLifetime.Probe {
    let expected: [String]
    let reversesOrder: Bool
    private(set) var preparing: [String] = []
    private(set) var seeded: [String] = []
    private(set) var prepared: [String] = []
    private(set) var built: [String] = []
    private(set) var placed: [String] = []
    private(set) var written: [String] = []
    private(set) var cleaned: [String] = []
    private(set) var restored: [String] = []
    private(set) var scales: [CGFloat] = []
    private var name = ""
    private var callbackHits = 0
    private weak var model: AppModel?
    private weak var host: NSView?
    private weak var window: NSWindow?

    init(expected: [String], reversesOrder: Bool) {
        self.expected = expected
        self.reversesOrder = reversesOrder
    }

    private var seed: AppLanguage {
        name.hasPrefix("content-soc-control-") || name.hasPrefix("content-soc-r18-light-")
            || name.hasPrefix("content-soc-r18-ru-") ? .en : .ru
    }
    private var display: AppLanguage {
        name.hasPrefix("content-soc-control-") || name.hasPrefix("content-soc-r18-en-") ? .en : .ru
    }
    private var appearance: NSAppearance.Name { name.hasSuffix("-dark") ? .darkAqua : .aqua }
    private var released: Bool { model == nil && host == nil && window == nil }

    func runContent() throws {
        let appearance = NSApplication.shared.appearance
        let outerTrial = SnapshotReadiness.current
        defer {
            #expect(NSApplication.shared.appearance === appearance)
            #expect(SnapshotReadiness.current?.state == outerTrial?.state && SnapshotReadiness.current?.mode == outerTrial?.mode)
            #expect(released)
        }
        try SnapshotReadiness.withState("r18-prior", modeValue: "legacy") {
            defer {
                #expect(SnapshotReadiness.current?.state == "r18-prior" && SnapshotReadiness.current?.mode == .legacy)
            }
            try SnapshotSocR18.$observer.withValue(self) {
                try SnapshotLifetime.$probe.withValue(self) {
                    try SerialTests.SnapshotTests().contentStates()
                }
            }
        }
    }

    func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws {
        #expect(released && restored == preparing)
        #expect(SnapshotReadiness.current?.state == "r18-prior" && SnapshotReadiness.current?.mode == .legacy)
        try #require(preparing.count < expected.count, "unexpected SoC R18 preparation: \(name)")
        #expect(name == expected[preparing.count])
        self.name = name
        preparing.append(name)
        callbackHits = 0
        #expect(NSApplication.shared.appearance?.name == appearance)
        #expect(VisualFixture.forced && NSScroller.preferredScrollerStyle == .overlay)

        let settings = AppSettings.shared
        let original = R18Inputs()
        let originalCallback = settings.onAssessmentSettingsChange
        cleanup.register {
            original.restore()
            settings.onAssessmentSettingsChange = originalCallback
        }

        let counting = !reversesOrder || preparing.count.isMultiple(of: 2)
        if counting {
            settings.onAssessmentSettingsChange = { _ in self.callbackHits += 1 }
        } else {
            settings.onAssessmentSettingsChange = nil
        }
        let store = L10nStore.shared
        let defaults = UserDefaults.standard
        store.language = counting ? .en : .ru
        if counting {
            defaults.set(AppLanguage.ru.rawValue, forKey: L10nStore.defaultsKey)
            defaults.set(LanguageChoice.system.rawValue, forKey: L10nStore.choiceKey)
        } else {
            defaults.removeObject(forKey: L10nStore.defaultsKey)
            defaults.removeObject(forKey: L10nStore.choiceKey)
        }
        let incoming = R18Inputs()
        cleanup.register {
            let actual = R18Inputs()
            #expect(actual == incoming, "SoC R18 inputs differ after cleanup for \(name)")
            let callback = settings.onAssessmentSettingsChange
            #expect((callback != nil) == counting && self.callbackHits == 0)
            callback?(settings.assessmentSettings)
            #expect(self.callbackHits == (counting ? 1 : 0))
            self.cleaned.append(name)
            print("R18-CLEANUP state=\(name) language=\(actual.language.rawValue) choice=\(actual.choice.rawValue) "
                  + "raw_language=\(String(describing: actual.rawLanguage)) raw_choice=\(String(describing: actual.rawChoice)) "
                  + "callback_hits=\(self.callbackHits)")
        }
    }

    func willSeed() {
        #expect(seeded.count + 1 == preparing.count)
        seeded.append(name)
        let store = L10nStore.shared
        #expect(store.language == seed && store.choice == .en)
        print("R18-SEED state=\(name) language=\(store.language.rawValue) choice=\(store.choice.rawValue)")
    }

    func didPrepare(_ model: AppModel) throws {
        #expect(prepared.count + 1 == seeded.count && released)
        #expect(model.lastReportRender?.language == seed)
        #expect(model.settings === AppSettings.shared && model.settings.onAssessmentSettingsChange != nil)
        if name.hasPrefix("content-soc-r18-confirm-") {
            #expect(model.socInitialConfirmation && model.socInitialProcessPID == 31001 && model.socFixtureTransport?.mode == .fixture)
            print("R18-CONFIRM state=\(name) pid=\(model.socInitialProcessPID ?? 0) transport=\(String(describing: model.socFixtureTransport?.mode))")
        }
        if name.hasPrefix("content-soc-r18-failure-") {
            #expect(model.socCurrentCPU == nil)
            print("R18-READING state=\(name) cpu_missing=\(model.socCurrentCPU == nil)")
        }
        if name.hasPrefix("content-soc-control-memory-ranking-") {
            #expect(model.topCPU.map(\.pid) == [101, 102, 103] && model.topMem.map(\.pid) == [101, 102, 103])
            print("R18-RANKING state=\(name) cpu=\(model.topCPU.map(\.pid)) memory=\(model.topMem.map(\.pid))")
        }
        self.model = model
        prepared.append(name)
        verifyDisplay(at: "PREPARED")
        if !reversesOrder { throw WindowCaptureError(description: r18SetupCause) }
    }

    func didBuild(_ model: AppModel) {
        #expect(built.count + 1 == prepared.count && written.count == built.count)
        #expect(model === self.model)
        #expect(SnapshotReadiness.current?.state == name && SnapshotReadiness.current?.mode == .candidate)
        built.append(name)
        verifyDisplay(at: "BUILD")
    }

    func didPlace(_ host: NSView, _ window: NSWindow) {
        #expect(placed.count + 1 == built.count && model != nil)
        #expect(host.window === window && host.superview === window.contentView && window.backingScaleFactor == 2)
        #expect(SnapshotReadiness.current?.state == name && SnapshotReadiness.current?.mode == .candidate)
        placed.append(name)
        scales.append(window.backingScaleFactor)
        self.host = host
        self.window = window
        print("R18-PLACE state=\(name) attached=\(host.window === window) scale=\(window.backingScaleFactor)")
    }

    func willWrite() {
        #expect(written.count + 1 == placed.count && cleaned.count == written.count)
        #expect(model != nil)
        #expect(SnapshotReadiness.current?.state == "r18-prior" && SnapshotReadiness.current?.mode == .legacy)
        written.append(name)
        verifyDisplay(at: "WRITE")
    }

    func willRestore() {
        #expect(released && cleaned == preparing)
        #expect(SnapshotReadiness.current?.state == "r18-prior" && SnapshotReadiness.current?.mode == .legacy)
        #expect(NSApplication.shared.appearance?.name == appearance)
        restored.append(name)
        print("R18-RESTORE state=\(name) model_released=\(model == nil) host_released=\(host == nil) window_released=\(window == nil)")
    }

    func verifyTotals() {
        #expect(released)
        print("R18-TOTAL prepared=\(prepared) seeded=\(seeded.count) built=\(built.count) placed=\(placed.count) "
              + "written=\(written.count) cleaned=\(cleaned.count) restored=\(restored.count) scale=\(scales)")
    }

    private func verifyDisplay(at phase: String) {
        let store = L10nStore.shared
        #expect(store.language == display && store.choice == .en)
        print("R18-\(phase) state=\(name) language=\(store.language.rawValue) choice=\(store.choice.rawValue)")
    }
}
