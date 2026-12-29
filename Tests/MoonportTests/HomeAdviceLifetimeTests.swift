import Foundation
import Testing
@testable import Moonport

@MainActor
struct HomeAdviceLifetimeTests {
    @Test func modelAndCachedDispatchReleaseTogether() throws {
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        weak var releasedModel: AppModel?
        weak var releasedDispatch: AdviceActionDispatch?
        do {
            let model = AppModel(dataDirectory: directory)
            releasedModel = model
            releasedDispatch = model.homeAdviceDispatch
            #expect(releasedModel != nil)
            #expect(releasedDispatch != nil)
        }
        #expect(releasedModel == nil)
        #expect(releasedDispatch == nil)
    }

    @Test func retainedDispatchDoesNotKeepModelAlive() throws {
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        weak var releasedModel: AppModel?
        let dispatch: AdviceActionDispatch
        do {
            let model = AppModel(dataDirectory: directory)
            releasedModel = model
            dispatch = model.homeAdviceDispatch
            #expect(dispatch.model === model)
        }
        #expect(releasedModel == nil)
        #expect(dispatch.model == nil)
        #expect(!dispatch.busy(for: .enableFirewall))
        #expect(!dispatch.busy(for: .enableGatekeeper))
        #expect(!dispatch.busy(for: .emptyTrash))
    }

    @Test func liveModelKeepsDispatchAndStateBetweenCardInstances() throws {
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(dataDirectory: directory)
        weak var firstDispatch: AdviceActionDispatch?
        do {
            let card = HomeAttentionCard(model: model, router: NavigationRouter(), width: LiveWindowWidth(1150))
            firstDispatch = card.dispatch
            card.dispatch.completedAdviceIDs.insert("Trash")
            card.dispatch.trashError = "Fixture error"
        }
        #expect(firstDispatch != nil)
        let remounted = HomeAttentionCard(model: model, router: NavigationRouter(), width: LiveWindowWidth(1150))
        #expect(remounted.dispatch === firstDispatch)
        #expect(remounted.dispatch.done("Trash|1.4 GB"))
        #expect(remounted.dispatch.trashError == "Fixture error")
    }

    private func makeDataDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("md-home-advice-lifetime-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
