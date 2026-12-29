import SwiftUI
@testable import Moonport

@MainActor
enum SnapshotStorage {
    struct Entry {
        let state: String
        let name: String
        let width: CGFloat
        let constrained: Bool
    }

    struct Fixture<Sample: View> {
        let model: AppModel
        let ui: StorageInteraction
        let sample: @MainActor (String) -> Sample

        @MainActor
        func bar(for kind: String) -> Sample { sample(kind) }
    }

    @MainActor
    protocol Observer: AnyObject, Sendable {
        var reversesOrder: Bool { get }
        func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws
        func willSeed(_ state: String, barKind: String?)
        func didPrepareBar(_ model: AppModel, kind: String)
        func didPrepare(_ model: AppModel, ui: StorageInteraction) throws
        func didBuild(_ model: AppModel, ui: StorageInteraction)
    }

    @TaskLocal static var observer: (any Observer)?
    static let barKinds = ["low", "critical", "smart-wear", "smart-failing", "status-loading"]

    static func inventory(for language: AppLanguage) -> [Entry] {
        let suffix = language == .ru ? "-ru" : ""
        var entries = VisualFixture.storageStates.map { state in
            let width: CGFloat = switch state {
            case "narrow": 900
            case "medium": 1000
            case "wide": 1280
            default: 1150
            }
            return Entry(state: state, name: state + suffix, width: width, constrained: false)
        }
        for boundary in [720, 700, 620, 600, 540, 480, 440] {
            for content in (boundary - 1)...(boundary + 1) {
                let state = boundary == 620 ? "smart-many-open" : "trash-confirm"
                entries.append(Entry(state: state, name: "content-\(content)" + suffix,
                                     width: CGFloat(content + 44), constrained: true))
            }
        }
        for boundary in [1000, 1008, 1200, 1208] {
            for width in (boundary - 1)...(boundary + 1) {
                entries.append(Entry(state: "ok", name: "window-\(width)" + suffix,
                                     width: CGFloat(width), constrained: false))
            }
        }
        entries.append(Entry(state: "smart-failing", name: "narrow-924" + suffix, width: 924, constrained: true))
        return entries
    }

    static func baseName(for name: String) -> String { "content-storage-" + name }
    static func language(for name: String) -> AppLanguage { name.hasSuffix("-ru") ? .ru : .en }

    static func forEach(in mode: String, _ visit: (Entry) -> Void) {
        let readiness = SnapshotFixtureReadiness.current
        let languages: [AppLanguage] = [.en, .ru]
        if readiness == nil || readiness == "legacy" {
            let store = L10nStore.shared
            let saved = store.language
            defer { store.language = saved }
            for language in languages {
                store.language = language
                inventory(for: language).forEach(visit)
            }
        } else if readiness == "candidate" && observer?.reversesOrder == true {
            for language in languages.reversed() {
                inventory(for: language).reversed().forEach(visit)
            }
        } else {
            for language in languages {
                inventory(for: language).forEach(visit)
            }
        }
    }

    static func render<Sample: View, Content: View>(
        in run: SnapshotRun, state: String, name: String, mode: String, width: CGFloat,
        makeBar: @escaping @MainActor (String) -> (Sample, AppModel),
        @ViewBuilder content: (Fixture<Sample>) -> Content
    ) {
        let base = baseName(for: name)
        let fullName = "\(base)-\(mode)"
        let readiness = SnapshotFixtureReadiness.current
        if readiness == nil || readiness == "legacy" {
            guard SnapshotEnv.selects(fullName, patterns: SnapshotEnv.onlyPatterns) else { return }
            let opacity = SnapshotStorageOpacity()
            defer { opacity.restore() }
            SnapshotStorageOpacity.pin(state: state)
            let (model, ui) = makeParent(state)
            let fixture = Fixture(model: model, ui: ui, sample: { makeBar($0).0 })
            run.snap(base, mode, width: width) { content(fixture) }
            return
        }

        let observer = Self.observer
        run.snap(base, mode, width: width, control: { () -> Fixture<Sample> in
            preconditionFailure("Storage fixture requires candidate preparation")
        }, prepare: { cleanup in
            try observer?.willPrepare(fullName, cleanup: cleanup)
            let defaults = UserDefaults.standard
            let store = L10nStore.shared
            let savedLanguage = store.language
            let savedRawLanguage = defaults.object(forKey: L10nStore.defaultsKey)
            cleanup.register {
                store.language = savedLanguage
                restore(savedRawLanguage, forKey: L10nStore.defaultsKey, in: defaults)
            }
            let opacity = SnapshotStorageOpacity()
            cleanup.register { opacity.restore() }
            cleanup.preserveAssessmentCallback(of: AppSettings.shared)
            store.language = language(for: name)
            SnapshotStorageOpacity.pin(state: state)

            guard let inputs = run.contentInputs, inputs.readiness == "candidate" else {
                throw WindowCaptureError(description: "missing candidate Storage inputs")
            }
            observer?.willSeed(state, barKind: nil)
            let (model, ui) = makeParent(state, inputs: inputs)
            var samples: [String: Sample] = [:]
            if state == "bars" {
                for kind in barKinds {
                    observer?.willSeed(state, barKind: kind)
                    let (sample, child) = makeBar(kind)
                    samples[kind] = sample
                    observer?.didPrepareBar(child, kind: kind)
                }
                guard samples.count == barKinds.count else {
                    throw WindowCaptureError(description: "incomplete prepared Storage bar samples")
                }
            }
            try observer?.didPrepare(model, ui: ui)
            return Fixture(model: model, ui: ui, sample: { [samples] kind in
                guard let sample = samples[kind] else {
                    preconditionFailure("unexpected prepared Storage bar kind: \(kind)")
                }
                return sample
            })
        }) { fixture in
            let _ = observer?.didBuild(fixture.model, ui: fixture.ui)
            content(fixture)
        }
    }

    private static func makeParent(_ state: String, inputs: SnapshotContentInputs? = nil) -> (AppModel, StorageInteraction) {
        let model: AppModel
        if let inputs {
            model = inputs.makeModel()
        } else {
            model = AppModel()
            model.applyVisualFixture()
        }
        model.applyStorageFixture(state)
        let router = NavigationRouter()
        router.navigate(to: Destination(.storage))
        return (model, StorageInteraction(router: router, presentation: model.storage.presentation))
    }

    private static func restore(_ value: Any?, forKey key: String, in defaults: UserDefaults) {
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
    }
}
