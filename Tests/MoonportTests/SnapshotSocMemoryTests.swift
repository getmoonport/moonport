import AppKit
import SwiftUI
import Synchronization
import Testing
@testable import Moonport

private typealias Family = SnapshotSocMemory
private let orderFilters = [
    "content-soc-chart-hover-top-dark", "content-soc-chart-hover-left-dark", "content-soc-chart-hover-right-dark",
    "content-soc-ru-narrow-dark", "content-soc-bars-dark", "content-memory-overview-swap-dark",
    "content-memory-overview-ru-failed-844-dark", "content-processes-cpu-open-dark",
    "content-home-soc-rows-narrow-dark", "content-home-soc-rows-narrow-ru-dark",
    "content-soc-chart-hover-right-light", "content-memory-overview-pinned-spectrum-light",
    "content-memory-overview-contrast-tiny-light", "content-memory-ranking-partial-light",
    "content-memory-header-light", "content-memory-page-900-light", "content-processes-cpu-confirm-light",
    "content-processes-cpu-quitting-light", "content-home-soc-rows-light",
]
private let failureFilters = ["content-home-soc-rows-narrow-ru-dark", "content-processes-cpu-open-light"]
private let injectedSetupCause = "injected SoC Memory setup failure"

extension SerialTests {
    @Suite @MainActor
    struct SnapshotSocMemoryTests {
        @Test func inventoryPreservesOrderAndInputs() throws {
            let soc = """
                live narrow wide high failed notyet chart-full chart-narrow chart-wide chart-partial chart-gap
                chart-gpu-missing chart-collecting chart-unavailable chart-hover-top chart-hover-left chart-hover-right
                cores-16p4e cores-16p4e-narrow cores-3types cores-unknown cores-unavailable freq-idle gpu-list-load
                gpu-list-idle gpu-list-longnames gpu-list-empty gpu-list-unavailable all-private-unavailable wide-values
                sensors sensors-narrow sensors-partial sensors-gpu-idle sensors-chip-only sensors-unavailable
                sensors-other-only sensors-no-reading sensors-notyet sensors-ru-narrow ru-narrow bars
                """.split(whereSeparator: \.isWhitespace).map { "content-soc-\($0)" }
            let overview = [844, 944, 1094, 1224].flatMap { ["ring-\($0)", "spectrum-\($0)"] } + """
                medium high unknown loading failed swap invalid-ring invalid-spectrum edge-ring edge-spectrum contrast-ring
                contrast-spectrum pinned-ring pinned-spectrum contrast-tiny
                """.split(whereSeparator: \.isWhitespace).map(String.init)
            let ranking = [844, 1094, 1224].map(String.init) + ["loading", "empty", "partial", "short", "contrast"]
            let memory = overview.map { "content-memory-overview-\($0)" } + ranking.map { "content-memory-ranking-\($0)" } + [
                "content-memory-overview-ru-ring-844", "content-memory-overview-ru-spectrum-844",
                "content-memory-overview-ru-ring-1094", "content-memory-overview-ru-failed-844", "content-memory-ranking-ru-844",
                "content-memory-header", "content-memory-page-900",
            ]
            let cpu = ["open", "confirm", "quitting"].map { "content-processes-cpu-\($0)" }
            let rows = ["content-home-soc-rows", "content-home-soc-rows-narrow", "content-home-soc-rows-narrow-ru"]
            let bases = soc + memory + cpu + rows
            let familyCounts = [soc.count, memory.count, cpu.count, rows.count]
            #expect(familyCounts == [42, 38, 3, 3])

            var allNames: [String] = []
            for mode in ["dark", "light"] {
                let selected = mode == "dark" ? Array(orderFilters.prefix(10)) : Array(orderFilters.suffix(9))
                for reversed in [false, true] {
                    let first = Family.inventory(.cards, reversed: reversed)
                    let second = Family.inventory(.rows, reversed: reversed)
                    let siteCounts = [first.count, second.count]
                    #expect(siteCounts == (reversed ? [3, 83] : [83, 3]))
                    let entries = first + second
                    let indexes = reversed ? Array(bases.indices.reversed()) : Array(bases.indices)
                    let names = entries.map { $0.name(in: mode) }
                    #expect(names == indexes.map { "\(bases[$0])-\(mode)" })
                    #expect(names.filter { SnapshotEnv.selects($0, patterns: orderFilters) }
                            == (reversed ? Array(selected.reversed()) : selected))
                    for (entry, index) in zip(entries, indexes) {
                        checkEntry(entry, at: index)
                    }
                    #expect(entries.filter { $0.displayLanguage == .ru }.count == 8)
                    if !reversed { allNames += names }
                }
            }
            #expect(allNames.count == 172 && Set(allNames).count == 172)
            #expect(Family.rowInputs.map(\.label) == expectedRows.map(\.label))
            #expect(Family.rowInputs.map(\.temperature) == expectedRows.map(\.temperature))
            #expect(Family.rowInputs.map(\.thermal) == expectedRows.map(\.thermal))
            #expect(Family.rowInputs.map(\.high) == expectedRows.map(\.high))
        }

        @Test func validationRejectsMissingOrInvalidInputs() throws {
            for state in ["open", "confirm"] {
                #expect(try Family.cpuFixture(state).state == state)
            }
            #expect(try Family.validateProcess(pid: 31001, mode: .fixture) == 31001)
            #expect(try Family.requireFirstTile(17, label: "normal") == 17)
            let sample = SocChartSample(t: VisualFixture.referenceDate, cpu: nil, gpu: 0)
            let top = SocChartModel.topCPUIndex([sample])
            #expect(top == nil && sample.cpu == nil)
            #expect(try Family.validateHover(Family.proposedHover(.top, sampleCount: 1, top: top), sampleCount: 1) == 0)
            #expect(try Family.validateHover(Family.proposedHover(.right, sampleCount: 1, top: nil), sampleCount: 1) == 0)

            func fails(_ description: String, _ check: () throws -> Void) {
                let error = #expect(throws: WindowCaptureError.self) { try check() }
                #expect(error?.description == description)
            }
            fails("invalid SocR18Fixture state invalid-fixture") { _ = try Family.cpuFixture("invalid-fixture") }
            fails("missing initial CPU process PID") { _ = try Family.validateProcess(pid: nil, mode: .fixture) }
            for mode: SocActionTransport.Mode? in [nil, .native] {
                fails("missing fixture CPU process transport") { _ = try Family.validateProcess(pid: 31001, mode: mode) }
            }
            fails("missing first Home tile for normal") { _ = try Family.requireFirstTile(nil as HomeTile?, label: "normal") }
            fails("empty SoC hover samples") {
                _ = try Family.validateHover(Family.proposedHover(.top, sampleCount: 0, top: nil), sampleCount: 0)
            }
            for index in [-1, 1] {
                fails("SoC hover index \(index) outside 1 samples") { _ = try Family.validateHover(index, sampleCount: 1) }
            }
        }

        @Test(.enabled(if: candidateFilter("fixture-selected-*")))
        func unmatchedSocMemoryDoesNoFixtureWork() throws {
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("moonport-soc-memory-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: out) }
            let run = try SnapshotRun(out: out)
            let probe = DispatchProbe()
            let appearance = NSApplication.shared.appearance
            let trial = SnapshotReadiness.current
            try SnapshotReadiness.withState("soc-memory-prior", modeValue: "legacy") {
                try Family.$observer.withValue(probe) {
                    try SnapshotLifetime.$probe.withValue(probe) {
                        let controls = probe.makeControls()
                        #expect(controls == nil)
                        for mode in ["dark", "light"] {
                            for site: Family.Site in [.cards, .rows] {
                                Family.render(site, in: run, mode: mode, controls: controls, makeModel: probe.makeModel,
                                              makeRow: probe.makeRow, reference: VisualFixture.referenceDate,
                                              page: probe.page, grid: probe.grid)
                                try run.finishIfCandidateStopped()
                            }
                        }
                    }
                }
                #expect(NSApplication.shared.appearance === appearance)
                #expect(SnapshotReadiness.current?.state == "soc-memory-prior" && SnapshotReadiness.current?.mode == .legacy)
            }
            #expect(NSApplication.shared.appearance === appearance)
            #expect(SnapshotReadiness.current?.state == trial?.state && SnapshotReadiness.current?.mode == trial?.mode)
            #expect(probe.events.isEmpty, "unmatched SoC Memory fixture events: \(probe.events)")
            #expect(try FileManager.default.contentsOfDirectory(atPath: out.path) == ["current"])
            #expect(try FileManager.default.contentsOfDirectory(atPath: out.appendingPathComponent("current").path).isEmpty)
        }

        private func checkEntry(_ entry: Family.Entry, at index: Int) {
            let russian = [39, 40, 73, 74, 75, 76, 77, 85].contains(index)
            #expect(entry.seedLanguage == .en && entry.displayLanguage == (russian ? .ru : .en))
            #expect(entry.site == (index < 83 ? .cards : .rows))

            switch index {
            case 0..<42:
                let primary: [Family.Role] = [
                    .base, .base, .base, .socHigh, .socFailed, .notYet,
                    .base, .base, .base, .chartPartial, .chartGap, .chartGPUMissing, .chartCollecting, .chartUnavailable,
                    .base, .base, .base, .cores16, .cores16, .cores3, .coresUnknown, .coresUnavailable, .freqIdle,
                    .listLoad, .listIdle, .listLong, .listEmpty, .listUnavailable, .privateUnavailable, .wide,
                    .base, .base, .sensorsPartial, .sensorsGpuIdle, .sensorsChipOnly, .sensorsUnavailable, .sensorsOtherOnly,
                    .sensorsNoData, .sensorsNotYet, .base, .ruCritical, .base,
                ]
                let width: CGFloat = [1, 7, 18, 29, 31, 39].contains(index) ? 844 : [2, 8].contains(index) ? 1744
                    : index == 40 ? 900 : index == 41 ? 1150 : 1094
                let bodyWidth: CGFloat = [1, 18, 29, 31, 39, 40].contains(index) ? 900 : index == 2 ? 1800 : 1150
                let kind: Family.Entry.Kind = switch index {
                case 0...5, 28, 29: .page(width: bodyWidth)
                case 6...13: .chart(nil)
                case 14: .chart(.top)
                case 15: .chart(.left)
                case 16: .chart(.right)
                case 17...22: .cores(width: bodyWidth)
                case 23...27: .gpuList
                case 30...39: .sensors(width: bodyWidth)
                case 40: .russianPage(width: bodyWidth)
                default: .bars(compactWidth: 900)
                }
                let roles: [Family.Role] = index == 41 ? [.base, .warm, .hotCritical, .hotElevated, .barUnavailable, .socHigh]
                    : [primary[index]]
                #expect(entry.captureWidth == width && entry.kind == kind && entry.roles == roles)
            case 42..<80:
                checkMemory(entry, at: index - 42)
            case 80..<83:
                #expect(entry.captureWidth == 589 && entry.kind == .cpu(quitting: index == 82))
                #expect(entry.roles == [.cpu(index == 81 ? "confirm" : "open")])
            default:
                #expect(entry.captureWidth == (index == 83 ? 1094 : 844))
                #expect(entry.kind == .grid(columns: index == 83 ? 4 : 2, narrow: index != 83))
                #expect(entry.roles == (0..<9).map(Family.Role.row))
            }
        }

        private func checkMemory(_ entry: Family.Entry, at index: Int) {
            let roles: [Family.Role] = switch index {
            case 8: [.memMedium]
            case 9: [.memHigh]
            case 10: [.memUnknown]
            case 11: [.memLoading]
            case 12, 34: [.memFail]
            case 13: [.swapMissing, .swapZero]
            case 14, 15: [.memInvalid]
            case 16, 17: [.memEdge]
            case 22: [.memTiny]
            case 26: [.rankPending]
            case 27: [.rankEmpty]
            case 28: [.rankPartial]
            case 29: [.rankShort]
            case 36: [.base, .memMedium, .memHigh, .memUnknown, .memFail, .memLoading]
            default: [.base]
            }
            let width: CGFloat = switch index {
            case 0..<8: [844, 944, 1094, 1224][index / 2]
            case 23...25: [844, 1094, 1224][index - 23]
            case 31, 32, 34, 35: 844
            case 36: 1150
            case 37: 900
            default: 1094
            }
            let spectrum = [1, 3, 5, 7, 15, 17, 19, 21, 32].contains(index)
            let kind: Family.Entry.Kind = switch index {
            case 13: .swap
            case 23...30, 35: .ranking(contrast: index == 30)
            case 36: .header
            case 37: .memoryPage
            default: .overview(spectrum ? .spectrum : .ring, contrast: [18, 19, 22].contains(index),
                               pin: [20, 21].contains(index) ? .wired : nil)
            }
            #expect(entry.captureWidth == width && entry.kind == kind && entry.roles == roles)
        }
    }

    @Test(.enabled(if: candidateFilter("content-processes-cpu-*")))
    @MainActor
    func selectedInvalidSocMemoryStopsRun() throws {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("moonport-soc-memory-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: out) }
        let run = try SnapshotRun(out: out)
        let invalid = Family.Entry(site: .cards, base: "content-processes-cpu-invalid", captureWidth: 589,
                                   kind: .cpu(quitting: false), roles: [.cpu("invalid-fixture")], displayLanguage: .en)
        let open = try #require(Family.inventory(.cards).first { $0.base == "content-processes-cpu-open" })
        let state = invalid.name(in: "dark")
        let cause = "invalid SocR18Fixture state invalid-fixture"
        let probe = DispatchProbe(expected: state)
        let appearance = NSApplication.shared.appearance
        let trial = SnapshotReadiness.current
        try SnapshotReadiness.withState("soc-memory-prior", modeValue: "legacy") {
            expectSetupIssue(state: state, cause: cause) {
                Family.$observer.withValue(probe) {
                    SnapshotLifetime.$probe.withValue(probe) {
                        for entry in [invalid, open] {
                            Family.dispatch(entry, in: run, mode: "dark", controls: nil, makeModel: probe.makeModel,
                                            makeRow: probe.makeRow, reference: VisualFixture.referenceDate,
                                            page: probe.page, grid: probe.grid)
                        }
                    }
                }
            }
            #expect(probe.events == ["prepare \(state)", "cleanup", "restore"])
            #expect(NSApplication.shared.appearance === appearance)
            #expect(SnapshotReadiness.current?.state == "soc-memory-prior" && SnapshotReadiness.current?.mode == .legacy)
            let error = #expect(throws: WindowCaptureError.self) { try run.finishIfCandidateStopped() }
            #expect(error?.description == stopDiagnostic(state: state, cause: cause))
            print("SOC-MEMORY-INVALID state=\(state) events=\(probe.events) diagnostic=\(error?.description ?? "missing")")
        }
        #expect(NSApplication.shared.appearance === appearance)
        #expect(SnapshotReadiness.current?.state == trial?.state && SnapshotReadiness.current?.mode == trial?.mode)
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
    }
}

private let expectedRows: [(label: String, temperature: Int, thermal: ThermalLevel?, high: Bool)] = [
    ("normal · 58", 58, .nominal, false), ("elevated · 58", 58, .fair, false),
    ("normal · 103", 103, .nominal, false), ("elevated · 103", 103, .fair, false),
    ("high · 58", 58, .serious, false), ("high · 103", 103, .serious, false),
    ("critical · 104", 104, .critical, false), ("high load", 58, .nominal, true),
    ("thermal unknown, load normal (empty)", 58, nil, false),
]

private func candidateFilter(_ filter: String) -> Bool {
    let env = ProcessInfo.processInfo.environment
    return env[SnapshotReadiness.environmentKey] == "candidate" && env["MACDASH_SNAPSHOTS_ONLY"] == filter
}

private func stopDiagnostic(state: String, cause: String) -> String {
    "snapshot run stopped at \(state): \(cause); rendered.tsv not written"
}

@MainActor
private func expectSetupIssue(state: String, cause: String, _ operation: () -> Void) {
    let consumed = Mutex(false)
    withKnownIssue("The selected SoC Memory fixture records its deliberate setup failure") {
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
private final class DispatchProbe: Family.Observer, SnapshotLifetime.Probe {
    let reversesOrder = false
    let expected: String?
    private(set) var events: [String] = []

    init(expected: String? = nil) {
        self.expected = expected
    }

    func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws {
        events.append("prepare \(name)")
        guard name == expected else { throw WindowCaptureError(description: "unexpected SoC Memory preparation: \(name)") }
        cleanup.register { self.events.append("cleanup") }
    }

    func willSeed(_ role: Family.Role) { events.append("seed \(role)") }
    func didPrepare(_ fixture: Family.Fixture) throws { events.append("prepared") }
    func didBuild(_ fixture: Family.Fixture) { events.append("build") }
    func didPlace(_ host: NSView, _ window: NSWindow) throws { events.append("place") }
    func willWrite() { events.append("write") }
    func willRestore() { events.append("restore") }

    func makeControls() -> Family.Controls? {
        Family.makeControls(base: base, makeModel: makeModel, makeRow: makeRow, reference: VisualFixture.referenceDate)
    }

    func base() -> AppModel { preconditionFailure("unexpected SoC Memory base access") }
    func makeModel() -> AppModel { preconditionFailure("unexpected SoC Memory model construction") }
    func makeRow(_ temperature: Int?, _ thermal: ThermalLevel?, _ high: Bool) -> AppModel {
        preconditionFailure("unexpected SoC Memory row construction")
    }

    func page(_ model: AppModel, _ width: CGFloat) -> Color {
        events.append("page")
        return .clear
    }

    func grid(_ rows: [Family.Row], _ columns: Int, _ narrow: Bool) -> Color {
        events.append("grid")
        return .clear
    }
}

extension SerialTests {
    @Test(.enabled(if: socMemoryLiveEnabled(filters: orderFilters)))
    @MainActor
    func liveCanarySnapshotSocMemoryOrder() throws {
        let out = try guardedSocMemoryOutput(filters: orderFilters)
        let expected = Array(orderFilters.prefix(10).reversed()) + Array(orderFilters.suffix(9).reversed())
        let probe = SocMemoryRenderProbe(expected: expected, reversesOrder: true)
        try probe.runContent()
        probe.verifyTotals(success: true)

        let trailer = orderFilters.map { "# only: \($0)" } + ["# complete 19 states (filtered)"]
        let rows = expected.map { "\($0)\tok" } + trailer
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
            print("SOC-MEMORY-FILE state=\(name) bytes=\(bytes) file_bytes=\(length)")
        }
    }

    @Test(.enabled(if: socMemoryLiveEnabled(filters: failureFilters)))
    @MainActor
    func liveCanarySnapshotSocMemoryFailure() throws {
        let out = try guardedSocMemoryOutput(filters: failureFilters)
        let state = try #require(failureFilters.first)
        let probe = SocMemoryRenderProbe(expected: [state], reversesOrder: false)
        var diagnostic: String?
        expectSetupIssue(state: state, cause: injectedSetupCause) {
            do {
                try probe.runContent()
            } catch let error as WindowCaptureError {
                diagnostic = error.description
            } catch {
                Issue.record("unexpected SoC Memory failure: \(error)")
            }
        }
        #expect(diagnostic == stopDiagnostic(state: state, cause: injectedSetupCause))
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
        probe.verifyTotals(success: false)
        print("SOC-MEMORY-FAILURE state=\(state) diagnostic=\(diagnostic ?? "missing")")
    }
}

private func socMemoryLiveEnabled(filters: [String]) -> Bool {
    let env = ProcessInfo.processInfo.environment
    return env["MACDASH_LIVE"] == "1" && env[SnapshotReadiness.environmentKey] == "candidate"
        && SnapshotEnv.outDir != nil && SnapshotEnv.onlyPatterns == filters
}

@MainActor
private func guardedSocMemoryOutput(filters: [String]) throws -> URL {
    try #require(socMemoryLiveEnabled(filters: filters))
    let out = try #require(SnapshotEnv.outDir)
    let fixed = try #require(ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"])
    let home = NSHomeDirectory()
    let account = try #require(getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) })
    func canonical(_ path: String) -> URL {
        URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
    }
    try #require(fixed.hasPrefix("/") && canonical(fixed) == canonical(home), "fixed home is ineffective")
    try #require(!account.isEmpty && canonical(home) != canonical(account) && canonical(home) != canonical(out.path),
                 "isolated home must differ from the account home and snapshot output")
    try #require(SnapshotEnv.formattingLocaleIsPinned(), "missing effective pins: \(SnapshotEnv.localeReport())")
    print("SOC-MEMORY-ENV readiness=candidate home=\(home) fixed_home=\(fixed) filters=\(filters) \(SnapshotEnv.localeReport())")
    return out
}

private struct SocMemoryInputs: Equatable {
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
private final class SocMemoryRenderProbe: Family.Observer, SnapshotLifetime.Probe {
    private final class WeakModel {
        weak var model: AppModel?
        init(_ model: AppModel) { self.model = model }
    }

    let expected: [String]
    let reversesOrder: Bool
    private var preparing: [String] = []
    private var seeded: [String] = []
    private var prepared: [String] = []
    private var built: [String] = []
    private var placed: [String] = []
    private var written: [String] = []
    private var cleaned: [String] = []
    private var restored: [String] = []
    private var roles: [Family.Role] = []
    private var scales: [CGFloat] = []
    private var models: [WeakModel] = []
    private weak var host: NSView?
    private weak var window: NSWindow?
    private var name = ""
    private var callbackHits = 0

    init(expected: [String], reversesOrder: Bool) {
        self.expected = expected
        self.reversesOrder = reversesOrder
    }

    private var appearance: NSAppearance.Name { name.hasSuffix("-dark") ? .darkAqua : .aqua }
    private var released: Bool { models.allSatisfy { $0.model == nil } && host == nil && window == nil }

    func runContent() throws {
        let appearance = NSApplication.shared.appearance
        let outer = SnapshotReadiness.current
        defer {
            #expect(NSApplication.shared.appearance === appearance && released)
            #expect(SnapshotReadiness.current?.state == outer?.state && SnapshotReadiness.current?.mode == outer?.mode)
        }
        try SnapshotReadiness.withState("soc-memory-prior", modeValue: "legacy") {
            defer { verifyPriorTrial() }
            try Family.$observer.withValue(self) {
                try SnapshotLifetime.$probe.withValue(self) {
                    try SerialTests.SnapshotTests().contentStates()
                }
            }
        }
    }

    func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws {
        #expect(released && restored == preparing)
        verifyPriorTrial()
        try #require(preparing.count < expected.count, "unexpected SoC Memory preparation: \(name)")
        #expect(name == expected[preparing.count])
        self.name = name
        preparing.append(name)
        roles.removeAll()
        callbackHits = 0
        #expect(NSApplication.shared.appearance?.name == appearance)
        #expect(VisualFixture.forced && NSScroller.preferredScrollerStyle == .overlay)
        print("SOC-MEMORY-PREPARE state=\(name) appearance=\(appearance.rawValue)")

        let settings = AppSettings.shared
        let original = SocMemoryInputs()
        let originalCallback = settings.onAssessmentSettingsChange
        cleanup.register {
            original.restore()
            settings.onAssessmentSettingsChange = originalCallback
        }

        let counting = !reversesOrder || preparing.count.isMultiple(of: 2)
        let defaults = UserDefaults.standard
        let store = L10nStore.shared
        #expect(store.choice == .en)
        store.language = counting ? .en : .ru
        if counting {
            settings.onAssessmentSettingsChange = { _ in self.callbackHits += 1 }
            defaults.set(AppLanguage.ru.rawValue, forKey: L10nStore.defaultsKey)
            defaults.set(LanguageChoice.system.rawValue, forKey: L10nStore.choiceKey)
        } else {
            settings.onAssessmentSettingsChange = nil
            defaults.removeObject(forKey: L10nStore.defaultsKey)
            defaults.removeObject(forKey: L10nStore.choiceKey)
        }
        let incoming = SocMemoryInputs()
        #expect(incoming.language == (counting ? .en : .ru) && incoming.choice == .en)
        #expect(incoming.rawLanguage == (counting ? AppLanguage.ru.rawValue as NSString : nil))
        #expect(incoming.rawChoice == (counting ? LanguageChoice.system.rawValue as NSString : nil))
        cleanup.register {
            let actual = SocMemoryInputs()
            #expect(actual == incoming, "SoC Memory inputs differ after cleanup for \(name)")
            let callback = settings.onAssessmentSettingsChange
            #expect((callback != nil) == counting && self.callbackHits == 0)
            callback?(settings.assessmentSettings)
            #expect(self.callbackHits == (counting ? 1 : 0))
            self.cleaned.append(name)
            print("SOC-MEMORY-CLEANUP state=\(name) language=\(actual.language.rawValue) choice=\(actual.choice.rawValue) "
                  + "raw_language=\(String(describing: actual.rawLanguage)) raw_choice=\(String(describing: actual.rawChoice)) "
                  + "callback_hits=\(self.callbackHits)")
        }
    }

    func willSeed(_ role: Family.Role) {
        roles.append(role)
        seeded.append(name)
        let store = L10nStore.shared
        #expect(store.language == .en && store.choice == .en && NSApplication.shared.appearance?.name == appearance)
        print("SOC-MEMORY-SEED state=\(name) role=\(role) language=\(store.language.rawValue) choice=\(store.choice.rawValue)")
    }

    func didPrepare(_ fixture: Family.Fixture) throws {
        #expect(prepared.count + 1 == preparing.count && released)
        verifyPriorTrial()
        let expected = expectedRoles()
        #expect(roles == expected && fixture.entry.roles == expected)
        #expect(fixture.entry.name(in: name.hasSuffix("-dark") ? "dark" : "light") == name)
        try #require(fixture.models.count == expected.count)
        #expect(Set(fixture.models.map(ObjectIdentifier.init)).count == expected.count)
        for (role, model) in zip(expected, fixture.models) {
            #expect(model.lastReportRender?.language == .en && model.settings === AppSettings.shared)
            print("SOC-MEMORY-REPORT state=\(name) role=\(role) language=\(model.lastReportRender?.language.rawValue ?? "missing") shared_settings=\(model.settings === AppSettings.shared)")
        }
        try verifyInputs(fixture)
        models = fixture.models.map(WeakModel.init)
        prepared.append(name)
        verifyDisplay(at: "PREPARED")
        if !reversesOrder { throw WindowCaptureError(description: injectedSetupCause) }
    }

    func didBuild(_ fixture: Family.Fixture) {
        #expect(built.count + 1 == prepared.count && written.count == built.count)
        #expect(fixture.entry.roles == roles && fixture.models.count == models.count)
        for (actual, expected) in zip(fixture.models, models) { #expect(actual === expected.model) }
        if name.hasPrefix("content-home-soc-rows") {
            #expect(fixture.rows.count == models.count)
            for (row, expected) in zip(fixture.rows, models) { #expect(row.model === expected.model) }
        }
        verifyCandidateTrial()
        built.append(name)
        verifyDisplay(at: "BUILD")
    }

    func didPlace(_ host: NSView, _ window: NSWindow) {
        #expect(placed.count + 1 == built.count && models.allSatisfy { $0.model != nil })
        #expect(host.window === window && host.superview === window.contentView && window.backingScaleFactor == 2)
        #expect(NSApplication.shared.appearance?.name == appearance)
        verifyCandidateTrial()
        placed.append(name)
        scales.append(window.backingScaleFactor)
        self.host = host
        self.window = window
        print("SOC-MEMORY-PLACE state=\(name) attached=\(host.window === window) scale=\(window.backingScaleFactor)")
    }

    func willWrite() {
        #expect(written.count + 1 == placed.count && cleaned.count == written.count)
        #expect(!models.isEmpty && models.allSatisfy { $0.model != nil })
        verifyPriorTrial()
        written.append(name)
        verifyDisplay(at: "WRITE")
    }

    func willRestore() {
        #expect(released && cleaned == preparing)
        verifyPriorTrial()
        #expect(NSApplication.shared.appearance?.name == appearance)
        restored.append(name)
        print("SOC-MEMORY-RESTORE state=\(name) model_survivors=\(models.filter { $0.model != nil }.count) "
              + "host_released=\(host == nil) window_released=\(window == nil)")
    }

    func verifyTotals(success: Bool) {
        #expect(preparing == expected && prepared == expected && cleaned == expected && restored == expected)
        let rendered = success ? expected : []
        #expect(built == rendered && placed == rendered && written == rendered)
        #expect(scales == Array(repeating: 2, count: rendered.count) && released)
        let darkSeeds = seeded.filter { $0.hasSuffix("-dark") }.count
        let lightSeeds = seeded.filter { $0.hasSuffix("-light") }.count
        let themeSeedCounts = [darkSeeds, lightSeeds]
        #expect(themeSeedCounts == (success ? [32, 22] : [9, 0]))
        print("SOC-MEMORY-TOTAL prepare=\(preparing) complete=\(prepared) build=\(built) place=\(placed) write=\(written) "
              + "cleanup=\(cleaned) restore=\(restored) dark_seeds=\(darkSeeds) light_seeds=\(lightSeeds) scales=\(scales)")
    }

    private func verifyPriorTrial() {
        #expect(SnapshotReadiness.current?.state == "soc-memory-prior" && SnapshotReadiness.current?.mode == .legacy)
    }

    private func verifyCandidateTrial() {
        #expect(SnapshotReadiness.current?.state == name && SnapshotReadiness.current?.mode == .candidate)
    }

    private func verifyDisplay(at phase: String) {
        let russian = ["content-soc-ru-narrow-dark", "content-memory-overview-ru-failed-844-dark",
                       "content-home-soc-rows-narrow-ru-dark"].contains(name)
        let store = L10nStore.shared
        #expect(store.language == (russian ? .ru : .en) && store.choice == .en)
        #expect(NSApplication.shared.appearance?.name == appearance)
        print("SOC-MEMORY-\(phase) state=\(name) language=\(store.language.rawValue) choice=\(store.choice.rawValue)")
    }

    private func expectedRoles() -> [Family.Role] {
        switch name {
        case "content-soc-ru-narrow-dark": [.ruCritical]
        case "content-soc-bars-dark": [.base, .warm, .hotCritical, .hotElevated, .barUnavailable, .socHigh]
        case "content-memory-overview-swap-dark": [.swapMissing, .swapZero]
        case "content-memory-overview-ru-failed-844-dark": [.memFail]
        case "content-memory-overview-contrast-tiny-light": [.memTiny]
        case "content-memory-ranking-partial-light": [.rankPartial]
        case "content-memory-header-light": [.base, .memMedium, .memHigh, .memUnknown, .memFail, .memLoading]
        case "content-processes-cpu-confirm-light": [.cpu("confirm")]
        case "content-processes-cpu-open-dark", "content-processes-cpu-quitting-light": [.cpu("open")]
        case "content-home-soc-rows-narrow-dark", "content-home-soc-rows-narrow-ru-dark", "content-home-soc-rows-light":
            (0..<9).map(Family.Role.row)
        default: [.base]
        }
    }

    private func verifyInputs(_ fixture: Family.Fixture) throws {
        let models = fixture.models
        let model = try #require(models.first)
        let reference = VisualFixture.referenceDate
        let timeout = BlockPhase.failed(.timedOut, lastGoodAt: reference.addingTimeInterval(-38))
        switch name {
        case "content-soc-chart-hover-top-dark", "content-soc-chart-hover-left-dark",
             "content-soc-chart-hover-right-dark", "content-soc-chart-hover-right-light":
            let samples = model.socChartSeries.hoverSamples
            try #require(!samples.isEmpty)
            let expected = name.contains("-top-") ? SocChartModel.topCPUIndex(samples) ?? 0
                : name.contains("-left-") ? 0 : samples.count - 1
            #expect(fixture.hoverIndex == expected)
            print("SOC-MEMORY-HOVER state=\(name) index=\(fixture.hoverIndex ?? -1) samples=\(samples.count)")
        case "content-memory-overview-swap-dark":
            #expect(models[0].swap == nil)
            #expect(models[1].swap?.total == 0 && models[1].swap?.used == 100 << 20 && models[1].swap?.free == 0)
            print("SOC-MEMORY-SWAP missing=\(models[0].swap == nil) zero_total=\(models[1].swap?.total ?? -1) "
                  + "zero_used=\(models[1].swap?.used ?? -1)")
        case "content-memory-overview-ru-failed-844-dark":
            #expect(model.memoryBlock.phase == timeout)
        case "content-memory-ranking-partial-light":
            #expect(model.topMem == VisualFixture.MemoryCanvas.partial)
            #expect(model.topMem.contains { $0.cpu == nil } && model.topMem.contains { $0.memBytes == nil })
            print("SOC-MEMORY-RANKING state=\(name) pids=\(model.topMem.map(\.pid)) missing_memory=\(model.topMem.filter { $0.memBytes == nil }.map(\.pid))")
        case "content-memory-header-light":
            #expect(models.map(\.memPressure) == [.normal, .warn, .critical, nil, .normal, .normal])
            #expect(models[4].memoryBlock.phase == timeout && models[5].memoryBlock.phase == .loading(since: reference))
            print("SOC-MEMORY-HEADER pressure=\(models.map(\.memPressure)) phases=\(models.map { $0.memoryBlock.phase })")
        case "content-processes-cpu-open-dark", "content-processes-cpu-confirm-light", "content-processes-cpu-quitting-light":
            let confirm = name == "content-processes-cpu-confirm-light"
            let quitting = name == "content-processes-cpu-quitting-light"
            let source = try #require(SocR18Fixture(state: confirm ? "confirm" : "open"))
            let pid = try #require(source.processRows.first?.id.pid)
            #expect(model.socInitialProcessPID == pid && fixture.processPID == pid)
            #expect(model.socFixtureTransport?.mode == .fixture && fixture.transport?.mode == .fixture)
            #expect(model.socInitialConfirmation == confirm)
            if quitting {
                #expect(fixture.processRow?.phase == .quitting && fixture.processRow?.pid == pid)
                #expect(fixture.processRow?.detail == VisualFixture.procDetailXcode)
            } else {
                #expect(fixture.processRow == nil)
            }
            print("SOC-MEMORY-CPU state=\(name) pid=\(pid) transport=\(String(describing: fixture.transport?.mode)) confirm=\(confirm) quitting=\(quitting)")
        case "content-home-soc-rows-narrow-dark", "content-home-soc-rows-narrow-ru-dark", "content-home-soc-rows-light":
            try verifyRows(fixture)
        default: break
        }
    }

    private func verifyRows(_ fixture: Family.Fixture) throws {
        let narrow = name != "content-home-soc-rows-light"
        #expect(fixture.entry.kind == .grid(columns: narrow ? 2 : 4, narrow: narrow))
        try #require(fixture.rows.count == expectedRows.count)
        let referenceCPU = VisualFixture.make().cpu
        for (index, expected) in expectedRows.enumerated() {
            let row = fixture.rows[index]
            let model = fixture.models[index]
            #expect(row.model === model && row.label == expected.label)
            #expect(model.socTempC == expected.temperature && model.thermal == expected.thermal)
            #expect(model.socCurrentCPU == (expected.high ? CPUUsage(user: 78.6, sys: 12.6, idle: 8.8) : referenceCPU))
            let first = try #require(HomeInput.tiles(model, narrow: narrow).first)
            switch row.projection {
            case .prepared(let tile):
                #expect(tile == first && tile.page == .cpu)
                print("SOC-MEMORY-TILE state=\(name) index=\(index) label=\(row.label) temp=\(expected.temperature) "
                      + "thermal=\(String(describing: model.thermal)) high=\(expected.high) narrow=\(narrow) tile=\(tile.name)")
            case .atBuild:
                Issue.record("candidate SoC Memory row did not retain its first tile")
            }
        }
    }
}
