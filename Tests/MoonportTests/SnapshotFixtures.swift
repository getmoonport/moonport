import SwiftUI
@testable import Moonport

@MainActor
final class SnapshotFixtureCleanup {
    private var actions: [@MainActor () -> Void] = []

    func register(_ action: @escaping @MainActor () -> Void) {
        actions.append(action)
    }

    func restore() {
        let pending = actions
        actions.removeAll()
        for action in pending.reversed() { action() }
    }

    func preserveAssessmentCallback(of settings: AppSettings) {
        let previous = settings.onAssessmentSettingsChange
        register { settings.onAssessmentSettingsChange = previous }
    }
}

@MainActor
enum SnapshotProcessCards {
    enum Card: String, CaseIterable {
        case cpu = "content-processes-cpu"
        case memory = "content-processes-mem"

        func name(in mode: String) -> String { "\(rawValue)-\(mode)" }

        @MainActor
        func makeView(model: AppModel) -> SocProcessCard {
            switch self {
            case .cpu: SocProcessCard(model: model)
            case .memory: SocProcessCard(model: model, initialMetric: .mem)
            }
        }
    }

    @MainActor
    protocol Observer: AnyObject, Sendable {
        var reversesOrder: Bool { get }
        func willPrepare(_ state: String, control: AppModel, settings: AppSettings, cleanup: SnapshotFixtureCleanup)
        func didPrepare(_ model: AppModel)
    }

    @TaskLocal static var observer: (any Observer)?

    static func render(in run: SnapshotRun, mode: String, control: @MainActor () -> AppModel, makeModel: @MainActor () -> AppModel) {
        let observer = Self.observer
        let cards = observer?.reversesOrder == true ? Array(Card.allCases.reversed()) : Card.allCases
        for card in cards {
            run.snap(card.rawValue, mode, width: 589, control: { control() }, prepare: { cleanup in
                let model = SnapshotContentInputs.prepareProcess(card.name(in: mode), observer: observer, cleanup: cleanup, makeModel: makeModel)
                try SnapshotD2.current?.prepared(card: card, mode: mode, model: model)
                return model
            }) { fixture in
                let _ = SnapshotD2.current?.building(card: card, mode: mode, model: fixture)
                card.makeView(model: fixture)
            }
        }
    }
}
