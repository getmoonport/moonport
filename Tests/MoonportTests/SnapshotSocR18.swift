import SwiftUI
import Testing
@testable import Moonport

@MainActor
enum SnapshotSocR18 {
    struct Entry: Equatable {
        enum Kind: Equatable {
            case r18(String)
            case memoryRanking
            case homeNeighbors
        }

        let kind: Kind
        let base: String
        let contentWidth: CGFloat
        let captureWidth: CGFloat
        let seedLanguage: AppLanguage
        let displayLanguage: AppLanguage

        func name(in mode: String) -> String { "\(base)-\(mode)" }
    }

    @MainActor
    protocol Observer: AnyObject, Sendable {
        var reversesOrder: Bool { get }
        func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws
        func willSeed()
        func didPrepare(_ model: AppModel) throws
        func didBuild(_ model: AppModel)
    }

    @TaskLocal static var observer: (any Observer)?

    static func inventory(reversed: Bool = false) -> [Entry] {
        // A filtered declaration still set the language used to seed the next model in the original loop.
        var seed: AppLanguage = .en
        var entries = SocR18Fixture.states.map { state in
            let width: CGFloat = switch state {
            case "narrow", "long": 900
            case "middle": 1000
            case "wide": 1280
            default: 1150
            }
            let display: AppLanguage = state == "en" ? .en : .ru
            let entry = Entry(kind: .r18(state), base: "content-soc-r18-\(state)",
                              contentWidth: width, captureWidth: width + 40,
                              seedLanguage: seed, displayLanguage: display)
            seed = display
            return entry
        }
        entries.append(Entry(kind: .memoryRanking, base: "content-soc-control-memory-ranking",
                             contentWidth: 1094, captureWidth: 1094, seedLanguage: .en, displayLanguage: .en))
        entries.append(Entry(kind: .homeNeighbors, base: "content-soc-control-home-neighbors",
                             contentWidth: 1094, captureWidth: 1094, seedLanguage: .en, displayLanguage: .en))
        return reversed ? Array(entries.reversed()) : entries
    }

    static func render<Content: View>(in run: SnapshotRun, mode: String, makeModel: () -> AppModel,
                                      homeControl: () -> AppModel, content: (AppModel, String, CGFloat) -> Content) throws {
        let candidate = SnapshotFixtureReadiness.current == "candidate"
        for entry in inventory(reversed: candidate && observer?.reversesOrder == true) {
            try dispatch(entry, in: run, mode: mode, makeModel: makeModel, homeControl: homeControl, content: content)
        }
    }

    static func dispatch<Content: View>(_ entry: Entry, in run: SnapshotRun, mode: String,
                                        makeModel: () -> AppModel, homeControl: () -> AppModel,
                                        content: (AppModel, String, CGFloat) -> Content) throws {
        let readiness = SnapshotFixtureReadiness.current
        let eager = readiness == nil || readiness == "legacy"
        let observer = readiness == "candidate" ? Self.observer : nil

        func snap<Body: View>(control: () -> AppModel, @ViewBuilder body: (AppModel) -> Body) {
            run.snap(entry.base, mode, width: entry.captureWidth, control: control, prepare: { cleanup in
                try prepare(entry, name: entry.name(in: mode), cleanup: cleanup, observer: observer, makeModel: makeModel)
            }) { model in
                let _ = observer?.didBuild(model)
                body(model)
            }
        }

        switch entry.kind {
        case .r18(let state):
            if eager {
                let fixture = try #require(SocR18Fixture(state: state))
                let model = makeModel()
                model.applySocR18Fixture(fixture, pinLocale: false)
                L10nStore.shared.language = entry.displayLanguage
                run.snap(entry.base, mode, width: entry.captureWidth) {
                    content(model, state, entry.contentWidth)
                }
            } else {
                snap(control: { preconditionFailure("SoC R18 requires candidate preparation") }) { model in
                    content(model, state, entry.contentWidth)
                }
            }
        case .memoryRanking:
            if eager { L10nStore.shared.language = .en }
            snap(control: {
                let model = makeModel()
                applyRanking(to: model)
                return model
            }) { model in
                MemoryRankingCard(model: model)
            }
        case .homeNeighbors:
            snap(control: homeControl) { model in
                homeNeighbors(model)
            }
        }
    }

    private static func prepare(_ entry: Entry, name: String, cleanup: SnapshotFixtureCleanup,
                                observer: (any Observer)?, makeModel: () -> AppModel) throws -> AppModel {
        try observer?.willPrepare(name, cleanup: cleanup)
        let fixture: SocR18Fixture?
        if case .r18(let state) = entry.kind {
            guard let valid = SocR18Fixture(state: state) else {
                throw WindowCaptureError(description: "invalid SocR18Fixture state \(state)")
            }
            fixture = valid
        } else {
            fixture = nil
        }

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
        observer?.willSeed()
        let model = makeModel()
        if let fixture { model.applySocR18Fixture(fixture, pinLocale: false) }
        if entry.kind == .memoryRanking { applyRanking(to: model) }
        store.language = entry.displayLanguage
        try observer?.didPrepare(model)
        return model
    }

    private static func applyRanking(to model: AppModel) {
        let entries = [ProcEntry(name: "Orbit", cpu: 0.04, memBytes: 400, pid: 101),
                       ProcEntry(name: "Relay", cpu: 0, memBytes: 400, pid: 102),
                       ProcEntry(name: "Harbor", cpu: nil, memBytes: nil, pid: 103)]
        model.topCPU = entries.rankedByCPU()
        model.topMem = entries.rankedByMem()
    }

    private static func homeNeighbors(_ model: AppModel) -> some View {
        let input = HomeInput.make(model)
        let tasks = HomeModel.tasks(input.assessment, report: input.report, disk: input.disk, battery: model.battery)
        let cells = HomeModel.nowCells(input, tasks: tasks, memPressure: model.memPressure,
                                       socTempC: model.socTempC, thermal: model.thermal, gpuUtil: model.gpuUtil,
                                       cpu: model.socCurrentCPU, short: true, narrow: false)
        return EqualColumnsLayout(columns: 3, spacing: 8) {
            ForEach(cells.filter { $0.kind != .cpu }) { cell in HomeNowCellView(cell: cell) {} }
        }
    }
}
