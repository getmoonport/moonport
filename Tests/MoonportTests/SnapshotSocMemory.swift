import SwiftUI
@testable import Moonport

@MainActor
enum SnapshotSocMemory {
    enum Site: Equatable { case cards, rows }
    enum Hover: Equatable { case top, left, right }

    enum Role: Hashable {
        case base, socHigh, socFailed
        case chartPartial, chartGap, chartGPUMissing, chartCollecting, chartUnavailable
        case notYet, cores16, cores3, coresUnknown, coresUnavailable, freqIdle
        case listLoad, listIdle, listLong, listEmpty, listUnavailable, privateUnavailable, wide
        case sensorsPartial, sensorsGpuIdle, sensorsChipOnly, sensorsUnavailable, sensorsOtherOnly, sensorsNoData, sensorsNotYet
        case ruCritical, warm, hotElevated, hotCritical, barUnavailable
        case memMedium, memHigh, memUnknown, memFail, memLoading, memInvalid, memEdge, memTiny, swapMissing, swapZero
        case rankPending, rankEmpty, rankPartial, rankShort
        case cpu(String)
        case row(Int)
    }

    struct Entry: Equatable {
        enum Kind: Equatable {
            case page(width: CGFloat)
            case chart(Hover?)
            case cores(width: CGFloat)
            case gpuList
            case sensors(width: CGFloat)
            case russianPage(width: CGFloat)
            case bars(compactWidth: CGFloat)
            case overview(MemoryGraphMode, contrast: Bool, pin: MemorySegmentKey?)
            case swap
            case ranking(contrast: Bool)
            case header
            case memoryPage
            case cpu(quitting: Bool)
            case grid(columns: Int, narrow: Bool)
        }

        let site: Site
        let base: String
        let captureWidth: CGFloat
        let kind: Kind
        let roles: [Role]
        let seedLanguage: AppLanguage = .en
        let displayLanguage: AppLanguage

        func name(in mode: String) -> String { "\(base)-\(mode)" }
    }

    struct RowInput {
        let label: String
        let temperature: Int
        let thermal: ThermalLevel?
        var high = false
    }

    struct Row {
        enum Projection {
            case atBuild
            case prepared(HomeTile)
        }

        let label: String
        let model: AppModel
        let projection: Projection

        @MainActor func tile(narrow: Bool) -> HomeTile {
            switch projection {
            case .atBuild: HomeInput.tiles(model, narrow: narrow)[0]
            case .prepared(let tile): tile
            }
        }
    }

    struct Fixture {
        let entry: Entry
        let models: [AppModel]
        var hoverIndex: Int?
        var processPID: Int32?
        var transport: SocActionTransport?
        var processRow: ProcessRowFixture?
        var rows: [Row] = []
    }

    struct Controls {
        let models: [Role: AppModel]
        let sampleCount: Int
        let top: Int
    }

    @MainActor
    protocol Observer: AnyObject, Sendable {
        var reversesOrder: Bool { get }
        func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws
        func willSeed(_ role: Role)
        func didPrepare(_ fixture: Fixture) throws
        func didBuild(_ fixture: Fixture)
    }

    @TaskLocal static var observer: (any Observer)?

    static let rowInputs: [RowInput] = [
        .init(label: "normal · 58", temperature: 58, thermal: .nominal),
        .init(label: "elevated · 58", temperature: 58, thermal: .fair),
        .init(label: "normal · 103", temperature: 103, thermal: .nominal),
        .init(label: "elevated · 103", temperature: 103, thermal: .fair),
        .init(label: "high · 58", temperature: 58, thermal: .serious),
        .init(label: "high · 103", temperature: 103, thermal: .serious),
        .init(label: "critical · 104", temperature: 104, thermal: .critical),
        .init(label: "high load", temperature: 58, thermal: .nominal, high: true),
        .init(label: "thermal unknown, load normal (empty)", temperature: 58, thermal: nil),
    ]

    static func inventory(_ site: Site, reversed: Bool = false) -> [Entry] {
        let entries: [Entry]
        switch (site, reversed) {
        case (.cards, false), (.rows, true): entries = cards
        case (.rows, false), (.cards, true): entries = rows
        }
        return reversed ? Array(entries.reversed()) : entries
    }

    private static let rows: [Entry] = [
        Entry(site: .rows, base: "content-home-soc-rows", captureWidth: 1094,
              kind: .grid(columns: 4, narrow: false), roles: rowInputs.indices.map(Role.row), displayLanguage: .en),
        Entry(site: .rows, base: "content-home-soc-rows-narrow", captureWidth: 844,
              kind: .grid(columns: 2, narrow: true), roles: rowInputs.indices.map(Role.row), displayLanguage: .en),
        Entry(site: .rows, base: "content-home-soc-rows-narrow-ru", captureWidth: 844,
              kind: .grid(columns: 2, narrow: true), roles: rowInputs.indices.map(Role.row), displayLanguage: .ru),
    ]

    private static let cards: [Entry] = {
        func card(_ suffix: String, _ kind: Entry.Kind, _ role: Role = .base,
                  width: CGFloat = 1094, display: AppLanguage = .en) -> Entry {
            Entry(site: .cards, base: "content-\(suffix)", captureWidth: width, kind: kind,
                  roles: [role], displayLanguage: display)
        }

        func overview(_ suffix: String, _ role: Role = .base, _ graph: MemoryGraphMode = .ring,
                      width: CGFloat = 1094, display: AppLanguage = .en,
                      contrast: Bool = false, pin: MemorySegmentKey? = nil) -> Entry {
            card("memory-overview-\(suffix)", .overview(graph, contrast: contrast, pin: pin),
                 role, width: width, display: display)
        }

        func ranking(_ suffix: String, _ role: Role = .base, width: CGFloat = 1094,
                     display: AppLanguage = .en, contrast: Bool = false) -> Entry {
            card("memory-ranking-\(suffix)", .ranking(contrast: contrast), role, width: width, display: display)
        }

        let soc: [Entry] = [
            card("soc-live", .page(width: 1150)),
            card("soc-narrow", .page(width: 900), width: 844),
            card("soc-wide", .page(width: 1800), width: 1744),
            card("soc-high", .page(width: 1150), .socHigh),
            card("soc-failed", .page(width: 1150), .socFailed),
            card("soc-notyet", .page(width: 1150), .notYet),
            card("soc-chart-full", .chart(nil)),
            card("soc-chart-narrow", .chart(nil), width: 844),
            card("soc-chart-wide", .chart(nil), width: 1744),
            card("soc-chart-partial", .chart(nil), .chartPartial),
            card("soc-chart-gap", .chart(nil), .chartGap),
            card("soc-chart-gpu-missing", .chart(nil), .chartGPUMissing),
            card("soc-chart-collecting", .chart(nil), .chartCollecting),
            card("soc-chart-unavailable", .chart(nil), .chartUnavailable),
            card("soc-chart-hover-top", .chart(.top)),
            card("soc-chart-hover-left", .chart(.left)),
            card("soc-chart-hover-right", .chart(.right)),
            card("soc-cores-16p4e", .cores(width: 1150), .cores16),
            card("soc-cores-16p4e-narrow", .cores(width: 900), .cores16, width: 844),
            card("soc-cores-3types", .cores(width: 1150), .cores3),
            card("soc-cores-unknown", .cores(width: 1150), .coresUnknown),
            card("soc-cores-unavailable", .cores(width: 1150), .coresUnavailable),
            card("soc-freq-idle", .cores(width: 1150), .freqIdle),
            card("soc-gpu-list-load", .gpuList, .listLoad),
            card("soc-gpu-list-idle", .gpuList, .listIdle),
            card("soc-gpu-list-longnames", .gpuList, .listLong),
            card("soc-gpu-list-empty", .gpuList, .listEmpty),
            card("soc-gpu-list-unavailable", .gpuList, .listUnavailable),
            card("soc-all-private-unavailable", .page(width: 1150), .privateUnavailable),
            card("soc-wide-values", .page(width: 900), .wide, width: 844),
            card("soc-sensors", .sensors(width: 1150)),
            card("soc-sensors-narrow", .sensors(width: 900), width: 844),
            card("soc-sensors-partial", .sensors(width: 1150), .sensorsPartial),
            card("soc-sensors-gpu-idle", .sensors(width: 1150), .sensorsGpuIdle),
            card("soc-sensors-chip-only", .sensors(width: 1150), .sensorsChipOnly),
            card("soc-sensors-unavailable", .sensors(width: 1150), .sensorsUnavailable),
            card("soc-sensors-other-only", .sensors(width: 1150), .sensorsOtherOnly),
            card("soc-sensors-no-reading", .sensors(width: 1150), .sensorsNoData),
            card("soc-sensors-notyet", .sensors(width: 1150), .sensorsNotYet),
            card("soc-sensors-ru-narrow", .sensors(width: 900), width: 844, display: .ru),
            card("soc-ru-narrow", .russianPage(width: 900), .ruCritical, width: 900, display: .ru),
            Entry(site: .cards, base: "content-soc-bars", captureWidth: 1150, kind: .bars(compactWidth: 900),
                  roles: [.base, .warm, .hotCritical, .hotElevated, .barUnavailable, .socHigh], displayLanguage: .en),
        ]

        let overviewWidths = [844, 944, 1094, 1224].flatMap { width in
            [overview("ring-\(width)", width: CGFloat(width)),
             overview("spectrum-\(width)", .base, .spectrum, width: CGFloat(width))]
        }
        let overviewStates: [Entry] = [
            overview("medium", .memMedium), overview("high", .memHigh), overview("unknown", .memUnknown),
            overview("loading", .memLoading), overview("failed", .memFail),
            Entry(site: .cards, base: "content-memory-overview-swap", captureWidth: 1094, kind: .swap,
                  roles: [.swapMissing, .swapZero], displayLanguage: .en),
            overview("invalid-ring", .memInvalid), overview("invalid-spectrum", .memInvalid, .spectrum),
            overview("edge-ring", .memEdge), overview("edge-spectrum", .memEdge, .spectrum),
            overview("contrast-ring", contrast: true), overview("contrast-spectrum", .base, .spectrum, contrast: true),
            overview("pinned-ring", pin: .wired), overview("pinned-spectrum", .base, .spectrum, pin: .wired),
            overview("contrast-tiny", .memTiny, contrast: true),
        ]
        let rankingWidths = [844, 1094, 1224].map { ranking("\($0)", width: CGFloat($0)) }
        let memory: [Entry] = [
            ranking("loading", .rankPending), ranking("empty", .rankEmpty), ranking("partial", .rankPartial),
            ranking("short", .rankShort), ranking("contrast", contrast: true),
            overview("ru-ring-844", width: 844, display: .ru),
            overview("ru-spectrum-844", .base, .spectrum, width: 844, display: .ru),
            overview("ru-ring-1094", display: .ru),
            overview("ru-failed-844", .memFail, width: 844, display: .ru),
            ranking("ru-844", width: 844, display: .ru),
            Entry(site: .cards, base: "content-memory-header", captureWidth: 1150, kind: .header,
                  roles: [.base, .memMedium, .memHigh, .memUnknown, .memFail, .memLoading], displayLanguage: .en),
            card("memory-page-900", .memoryPage, width: 900),
        ]
        let cpu = [
            card("processes-cpu-open", .cpu(quitting: false), .cpu("open"), width: 589),
            card("processes-cpu-confirm", .cpu(quitting: false), .cpu("confirm"), width: 589),
            card("processes-cpu-quitting", .cpu(quitting: true), .cpu("open"), width: 589),
        ]
        return soc + overviewWidths + overviewStates + rankingWidths + memory + cpu
    }()
}

extension SnapshotSocMemory {
    private static var readiness: String? { SnapshotFixtureReadiness.current }

    static func makeControls(base: () -> AppModel, makeModel: () -> AppModel,
                             makeRow: (Int?, ThermalLevel?, Bool) -> AppModel, reference: Date) -> Controls? {
        guard readiness == nil || readiness == "legacy" else { return nil }
        var models: [Role: AppModel] = [:]
        func make(_ roles: [Role], failedMemory: BlockState? = nil) {
            for role in roles {
                models[role] = makeRole(role, makeModel: makeModel, makeRow: makeRow,
                                        reference: reference, failedMemory: failedMemory)
            }
        }

        make([.socHigh, .socFailed, .chartPartial, .chartGap, .chartGPUMissing, .chartCollecting, .chartUnavailable])
        let model = base()
        models[.base] = model
        let samples = model.socChartSeries.hoverSamples
        let top = SocChartModel.topCPUIndex(samples) ?? 0
        make([.notYet, .cores16, .cores3, .coresUnknown, .coresUnavailable, .freqIdle,
              .listLoad, .listIdle, .listLong, .listEmpty, .listUnavailable, .privateUnavailable, .wide,
              .sensorsPartial, .sensorsGpuIdle, .sensorsChipOnly, .sensorsUnavailable, .sensorsOtherOnly, .sensorsNoData,
              .sensorsNotYet, .ruCritical, .warm, .hotElevated, .hotCritical])
        make(rowInputs.indices.map(Role.row))
        make([.barUnavailable])
        let failedMemory = memoryFailure(at: reference)
        make([.memMedium, .memHigh, .memUnknown, .memFail, .memLoading, .memInvalid, .memEdge, .memTiny,
              .swapMissing, .swapZero, .rankPending, .rankEmpty, .rankPartial, .rankShort], failedMemory: failedMemory)
        return Controls(models: models, sampleCount: samples.count, top: top)
    }

    static func render<Page: View, Grid: View>(_ site: Site, in run: SnapshotRun, mode: String, controls: Controls?,
                                               makeModel: () -> AppModel, makeRow: (Int?, ThermalLevel?, Bool) -> AppModel,
                                               reference: Date, page: (AppModel, CGFloat) -> Page,
                                               grid: ([Row], Int, Bool) -> Grid) {
        let eager = readiness == nil || readiness == "legacy"
        let entries = inventory(site, reversed: readiness == "candidate" && observer?.reversesOrder == true)
        var cpu: (open: AppModel, confirm: AppModel)?
        for (index, entry) in entries.enumerated() {
            let russianControl = eager && entry.displayLanguage == .ru
            if russianControl && (index == 0 || entries[index - 1].displayLanguage == .en) {
                L10nStore.shared.language = .ru
            }
            if eager, case .cpu = entry.kind, cpu == nil {
                cpu = (makeCPU(SocR18Fixture(state: "open")!, makeModel: makeModel),
                       makeCPU(SocR18Fixture(state: "confirm")!, makeModel: makeModel))
            }
            dispatch(entry, in: run, mode: mode, controls: controls, cpu: cpu, makeModel: makeModel, makeRow: makeRow,
                     reference: reference, page: page, grid: grid)
            if russianControl && (index == entries.count - 1 || entries[index + 1].displayLanguage == .en) {
                L10nStore.shared.language = .en
            }
        }
    }

    static func dispatch<Page: View, Grid: View>(_ entry: Entry, in run: SnapshotRun, mode: String,
                                                 controls: Controls?, cpu: (open: AppModel, confirm: AppModel)? = nil,
                                                 makeModel: () -> AppModel, makeRow: (Int?, ThermalLevel?, Bool) -> AppModel,
                                                 reference: Date, page: (AppModel, CGFloat) -> Page,
                                                 grid: ([Row], Int, Bool) -> Grid) {
        let observer = readiness == "candidate" ? Self.observer : nil

        func snap<Body: View>(_ body: (Fixture) -> Body) {
            run.snap(entry.base, mode, width: entry.captureWidth, control: {
                controlFixture(entry, controls: controls!, cpu: cpu)
            }, prepare: { cleanup in
                try prepare(entry, name: entry.name(in: mode), cleanup: cleanup, observer: observer,
                            makeModel: makeModel, makeRow: makeRow, reference: reference)
            }) { fixture in
                let _ = observer?.didBuild(fixture)
                body(fixture)
            }
        }

        switch entry.kind {
        case .page(let width): snap { page($0.models[0], width) }
        case .chart: snap { SocChartCard(model: $0.models[0], initialHover: $0.hoverIndex) }
        case .cores(let width): snap { SocCoresCard(model: $0.models[0], width: width) }
        case .gpuList: snap { SoCCards(model: $0.models[0]) }
        case .sensors(let width): snap { SocSensorsCard(model: $0.models[0], width: width) }
        case .russianPage(let width):
            snap { fixture in
                VStack(spacing: 16) {
                    CPUPageBar(model: fixture.models[0], narrow: true) {}
                    page(fixture.models[0], width).padding(.horizontal, 28)
                }
            }
        case .bars(let compactWidth):
            snap { fixture in
                VStack(spacing: 12) {
                    CPUPageBar(model: fixture.models[0], narrow: false) {}
                    CPUPageBar(model: fixture.models[1], narrow: false) {}
                    CPUPageBar(model: fixture.models[2], narrow: false) {}
                    CPUPageBar(model: fixture.models[3], narrow: false) {}
                    CPUPageBar(model: fixture.models[4], narrow: false) {}
                    CPUPageBar(model: fixture.models[5], narrow: true) {}.frame(width: compactWidth)
                }
            }
        case .overview(let graph, let contrast, let pin):
            if contrast {
                snap {
                    MemoryOverviewCard(model: $0.models[0], graphModeOverride: graph)
                        .environment(\.ds3ContrastOverride, .increased)
                }
            } else {
                snap {
                    MemoryOverviewCard(model: $0.models[0], graphModeOverride: graph,
                                       inspectionOverride: pin.map { MemoryInspection(pin: $0) })
                }
            }
        case .swap:
            snap { fixture in
                VStack(spacing: 16) {
                    MemoryOverviewCard(model: fixture.models[0], graphModeOverride: .ring)
                    MemoryOverviewCard(model: fixture.models[1], graphModeOverride: .ring)
                }
            }
        case .ranking(let contrast):
            if contrast {
                snap { MemoryRankingCard(model: $0.models[0]).environment(\.ds3ContrastOverride, .increased) }
            } else {
                snap { MemoryRankingCard(model: $0.models[0]) }
            }
        case .header: snap { memoryHeader($0.models) }
        case .memoryPage:
            snap { fixture in
                VStack(spacing: 16) {
                    MemoryPageBar(model: fixture.models[0], onBack: {}, onPressure: {})
                    VStack(spacing: 16) {
                        MemoryOverviewCard(model: fixture.models[0], graphModeOverride: .ring)
                        MemoryRankingCard(model: fixture.models[0])
                    }
                    .padding(.horizontal, 28)
                }
            }
        case .cpu:
            snap { SocProcessCard(model: $0.models[0], transport: $0.transport, rowFixture: $0.processRow) }
        case .grid(let columns, let narrow):
            snap { grid($0.rows, columns, narrow) }
        }
    }

    private static func memoryHeader(_ models: [AppModel]) -> some View {
        VStack(spacing: 12) {
            MemoryPageBar(model: models[0]) {}
            MemoryPageBar(model: models[1]) {}
            MemoryPageBar(model: models[2]) {}
            MemoryPageBar(model: models[3]) {}
            MemoryPageBar(model: models[4]) {}
            MemoryPageBar(model: models[5]) {}
            HStack(spacing: 16) {
                DS3StatusTag(tone: .green, text: "Pressure: low", action: {})
                DS3StatusTag(tone: .amber, text: "Pressure: medium", form: .compact, action: {})
                DS3StatusTag(tone: .hot, text: "Pressure: high")
                DS3StatusTag(tone: .neutral, text: "Pressure: unknown")
                DS3StatusTag(tone: .green, text: "Pressure: low", form: .compact, action: {})
                    .environment(\.ds3ContrastOverride, .increased)
                DS3StatusTag(tone: .hot, text: "Pressure: high", action: {})
                    .environment(\.ds3ContrastOverride, .increased)
            }
            .padding(.horizontal, 28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private static func controlFixture(_ entry: Entry, controls: Controls,
                                       cpu: (open: AppModel, confirm: AppModel)?) -> Fixture {
        let models = entry.roles.map { role in
            if case .cpu(let state) = role { return state == "confirm" ? cpu!.confirm : cpu!.open }
            return controls.models[role]!
        }
        var fixture = Fixture(entry: entry, models: models)
        switch entry.kind {
        case .chart(let hover?):
            fixture.hoverIndex = proposedHover(hover, sampleCount: controls.sampleCount, top: controls.top)
        case .cpu(let quitting):
            let model = models[0]
            fixture.transport = model.socFixtureTransport
            if quitting { fixture.processRow = quittingRow(pid: model.socInitialProcessPID!) }
        case .grid:
            fixture.rows = zip(rowInputs, models).map { Row(label: $0.label, model: $1, projection: .atBuild) }
        default: break
        }
        return fixture
    }

    private static func prepare(_ entry: Entry, name: String, cleanup: SnapshotFixtureCleanup,
                                observer: (any Observer)?, makeModel: () -> AppModel,
                                makeRow: (Int?, ThermalLevel?, Bool) -> AppModel, reference: Date) throws -> Fixture {
        try observer?.willPrepare(name, cleanup: cleanup)
        let cpu = try entry.roles.compactMap { role -> SocR18Fixture? in
            if case .cpu(let state) = role { return try cpuFixture(state) }
            return nil
        }.first

        let store = L10nStore.shared
        let defaults = UserDefaults.standard
        let savedLanguage = store.language
        let savedRawLanguage = defaults.object(forKey: L10nStore.defaultsKey)
        cleanup.register {
            store.language = savedLanguage
            if let savedRawLanguage {
                defaults.set(savedRawLanguage, forKey: L10nStore.defaultsKey)
            } else {
                defaults.removeObject(forKey: L10nStore.defaultsKey)
            }
        }
        cleanup.preserveAssessmentCallback(of: AppSettings.shared)
        store.language = entry.seedLanguage
        let models = entry.roles.map { role in
            observer?.willSeed(role)
            if let cpu { return makeCPU(cpu, makeModel: makeModel) }
            return makeRole(role, makeModel: makeModel, makeRow: makeRow, reference: reference)
        }

        var fixture = Fixture(entry: entry, models: models)
        store.language = entry.displayLanguage
        switch entry.kind {
        case .chart(let hover?):
            let samples = models[0].socChartSeries.hoverSamples
            let top = hover == .top ? SocChartModel.topCPUIndex(samples) : nil
            fixture.hoverIndex = try validateHover(proposedHover(hover, sampleCount: samples.count, top: top),
                                                   sampleCount: samples.count)
        case .cpu(let quitting):
            let model = models[0]
            let transport = model.socFixtureTransport
            let pid = try validateProcess(pid: model.socInitialProcessPID, mode: transport?.mode)
            fixture.processPID = pid
            fixture.transport = transport
            if quitting { fixture.processRow = quittingRow(pid: pid) }
        case .grid(_, let narrow):
            fixture.rows = try zip(rowInputs, models).map { input, model in
                let tile = try requireFirstTile(HomeInput.tiles(model, narrow: narrow).first, label: input.label)
                return Row(label: input.label, model: model, projection: .prepared(tile))
            }
        default: break
        }
        try observer?.didPrepare(fixture)
        return fixture
    }

    static func cpuFixture(_ state: String) throws -> SocR18Fixture {
        guard let fixture = SocR18Fixture(state: state) else {
            throw WindowCaptureError(description: "invalid SocR18Fixture state \(state)")
        }
        return fixture
    }

    static func validateProcess(pid: Int32?, mode: SocActionTransport.Mode?) throws -> Int32 {
        guard let pid else { throw WindowCaptureError(description: "missing initial CPU process PID") }
        guard mode == .fixture else { throw WindowCaptureError(description: "missing fixture CPU process transport") }
        return pid
    }

    static func requireFirstTile<T>(_ first: T?, label: String) throws -> T {
        guard let first else { throw WindowCaptureError(description: "missing first Home tile for \(label)") }
        return first
    }

    static func proposedHover(_ hover: Hover, sampleCount: Int, top: Int?) -> Int {
        switch hover {
        case .top: top ?? 0
        case .left: 0
        case .right: sampleCount - 1
        }
    }

    static func validateHover(_ index: Int, sampleCount: Int) throws -> Int {
        guard sampleCount > 0 else { throw WindowCaptureError(description: "empty SoC hover samples") }
        guard (0..<sampleCount).contains(index) else {
            throw WindowCaptureError(description: "SoC hover index \(index) outside \(sampleCount) samples")
        }
        return index
    }

    private static func quittingRow(pid: Int32) -> ProcessRowFixture {
        ProcessRowFixture(pid: pid, detail: VisualFixture.procDetailXcode, phase: .quitting)
    }

    private static func makeCPU(_ fixture: SocR18Fixture, makeModel: () -> AppModel) -> AppModel {
        let model = makeModel()
        model.applySocR18Fixture(fixture, pinLocale: false)
        return model
    }

    private static func memoryFailure(at reference: Date) -> BlockState {
        var state = BlockState(.memory, createdAt: reference.addingTimeInterval(-60))
        state.begin(at: reference.addingTimeInterval(-40), showsLoading: false)
        state.succeed(at: reference.addingTimeInterval(-38))
        state.begin(at: reference.addingTimeInterval(-5), showsLoading: false)
        state.fail(.timedOut)
        return state
    }

    private static func makeRole(_ role: Role, makeModel: () -> AppModel, makeRow: (Int?, ThermalLevel?, Bool) -> AppModel,
                                 reference: Date, failedMemory: BlockState? = nil) -> AppModel {
        if case .row(let index) = role {
            let input = rowInputs[index]
            return makeRow(input.temperature, input.thermal, input.high)
        }

        let model = makeModel()
        typealias Options = VisualFixture.SocFixtureOptions
        switch role {
        case .base: break
        case .socHigh: model.applySocFixture(Options(cpu: .high))
        case .socFailed: model.applySocFixture(Options(cpu: .failed))
        case .chartPartial: model.applySocFixture(Options(chart: .partial))
        case .chartGap: model.applySocFixture(Options(chart: .gap))
        case .chartGPUMissing: model.applySocFixture(Options(chart: .gpuMissing))
        case .chartCollecting: model.applySocFixture(Options(chart: .collecting))
        case .chartUnavailable: model.applySocFixture(Options(chart: .unavailable))
        case .notYet: model.applySocFixture(Options(cores: .notYet, freq: .notYet, gpuList: .notYet, sensors: .notYet))
        case .cores16: model.applySocFixture(Options(cores: .p16e4))
        case .cores3: model.applySocFixture(Options(cores: .threeTypes))
        case .coresUnknown: model.applySocFixture(Options(cores: .unknown))
        case .coresUnavailable: model.applySocFixture(Options(cores: .unavailable))
        case .freqIdle: model.applySocFixture(Options(freq: .idle))
        case .listLoad: model.applySocFixture(Options(gpuList: .load))
        case .listIdle: model.applySocFixture(Options(gpuList: .idle))
        case .listLong: model.applySocFixture(Options(gpuList: .longNames))
        case .listEmpty: model.applySocFixture(Options(gpuList: .empty))
        case .listUnavailable: model.applySocFixture(Options(gpuList: .unavailable))
        case .privateUnavailable:
            model.applySocFixture(Options(freq: .unavailable, gpuList: .unavailable, chart: .gpuMissing, powerUnavailable: true))
            model.gpuUtil = nil
        case .wide: model.applySocFixture(Options(wide: true))
        case .sensorsPartial: model.applySocFixture(Options(sensors: .partial))
        case .sensorsGpuIdle: model.applySocFixture(Options(sensors: .gpuIdle))
        case .sensorsChipOnly: model.applySocFixture(Options(sensors: .chipOnly))
        case .sensorsUnavailable: model.applySocFixture(Options(sensors: .unavailable))
        case .sensorsOtherOnly: model.applySocFixture(Options(sensors: .otherOnly))
        case .sensorsNoData: model.applySocFixture(Options(sensors: .noData))
        case .sensorsNotYet: model.applySocFixture(Options(sensors: .notYet))
        case .ruCritical, .hotCritical: model.applySocFixture(Options(temp: .hot, thermal: .critical))
        case .warm: model.applySocFixture(Options(temp: .warm))
        case .hotElevated: model.applySocFixture(Options(thermal: .elevated))
        case .barUnavailable: model.applySocFixture(Options(temp: .unavailable, thermal: .unknown, powerUnavailable: true))
        case .memMedium:
            model.applyFixturePressure(.warn)
            let used = Int64(5.2 * Double(1 << 30))
            model.swap = SwapInfo(total: 8 << 30, used: used, free: (8 << 30) - used)
        case .memHigh: model.applyFixturePressure(.critical)
        case .memUnknown: model.applyFixturePressure(nil)
        case .memFail: model.applyFixtureMemory(failedMemory ?? memoryFailure(at: reference))
        case .memLoading: model.applyFixtureMemory(BlockState(.memory, createdAt: reference))
        case .memInvalid: model.mem = VisualFixture.MemoryCanvas.composition(.mismatch)
        case .memEdge: model.mem = VisualFixture.MemoryCanvas.composition(.zeroAndHalf)
        case .memTiny:
            var snapshot = VisualFixture.MemoryCanvas.composition(.normal)
            let tiny = Int64(0.02 * Double(1 << 30))
            snapshot.free += snapshot.speculative - tiny
            snapshot.speculative = tiny
            model.mem = snapshot
        case .swapMissing: model.swap = nil
        case .swapZero: model.swap = SwapInfo(total: 0, used: 100 << 20, free: 0)
        case .rankPending: model.topMem = []; model.processesSampled = false
        case .rankEmpty: model.topMem = []; model.processesSampled = true
        case .rankPartial: model.topMem = VisualFixture.MemoryCanvas.partial
        case .rankShort: model.topMem = VisualFixture.MemoryCanvas.short
        case .row, .cpu: preconditionFailure("row and CPU roles use their dedicated fixture factories")
        }
        return model
    }
}
