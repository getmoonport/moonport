import Foundation
import Testing
@testable import Moonport

extension SerialTests {
    @MainActor struct DiskConnectionRefreshTests {
        private let internalDisk = SmartDisk(device: "internal", title: "Internal SSD", status: .verified,
                                             connection: StorageConnectionInfo(location: .internal, transport: .appleFabric,
                                                                               negotiatedBitsPerSecond: nil, storageProtocol: nil))

        private func externalDisk(rate: UInt64? = 40_000_000_000) -> SmartDisk {
            let json = Data(#"{"nvme_smart_health_information_log":{"temperature":35}}"#.utf8)
            return SmartDisk(device: "/dev/disk4", title: "External SSD", status: .ok,
                             attrs: Parsers.smartctlAttrs(json: json), health: Parsers.smartctlHealth(json: json),
                             connection: StorageConnectionInfo(location: .external, transport: .usb4,
                                                               negotiatedBitsPerSecond: rate, storageProtocol: .nvme))
        }

        @Test func invalidatesCurrentAndCommittedCopiesWhilePausedAndEmptyReadsKeepHealthAndStamp() async {
            let host = FakeHost(), fake = FakeSmart(), clock = VirtualClock()
            let seed = [internalDisk, externalDisk()]
            var cleared = seed
            cleared[1].connection = nil
            host.report.smart = seed
            var committed = host.report
            var invalidations = 0
            var deps = fake.deps
            deps.invalidateCommittedConnections = {
                invalidations += 1
                committed.smart = SmartToolsController.withoutExternalConnections(committed.smart)
            }
            let controller = SmartToolsController(host: host.host, time: clock.source, deps: deps)
            controller.markUpdated()
            let stamp = controller.updatedAt
            host.paused = true
            controller.volumesChanged()
            #expect(host.report.smart == cleared && committed.smart == cleared)
            #expect(host.updateCalls == 1 && invalidations == 1 && host.reassessCalls == 0)
            #expect(controller.updatedAt == stamp && controller.volumeReadTask == nil && fake.collectCalls == 0)

            fake.disks = []
            fake.tmDest = nil
            host.paused = false
            controller.resumeVolumeRead()
            await controller.volumeReadTask?.value
            #expect(fake.collectCalls == 2 && controller.updatedAt == stamp)
            #expect(host.report.smart == cleared && host.updateCalls == 1 && fake.recorded.isEmpty)
        }

        enum ReadSource: CaseIterable { case sampler, install, volume }

        @Test(arguments: ReadSource.allCases)
        func supersededQueuedReadCannotLandSMARTOrStamp(_ source: ReadSource) async {
            let host = FakeHost(), fake = FakeSmart(), clock = VirtualClock()
            let stale = [internalDisk, externalDisk()]
            var cleared = stale
            cleared[1].connection = nil
            host.report.smart = stale
            host.collecting = true
            fake.disks = stale
            fake.holdCollect = true
            let controller = SmartToolsController(host: host.host, time: clock.source, deps: fake.deps)
            switch source {
            case .sampler:
                clock.onSleep = { [weak controller] n in if n == 2 { controller?.stop() } }
                controller.startSampling()
            case .install: controller.installNow()
            case .volume: controller.volumesChanged()
            }
            await settle { fake.collectCalls == 1 }
            fake.holdCollect = false
            fake.releaseCollect()
            switch source {
            case .sampler: await controller.samplerTask?.value
            case .install: await controller.refreshTask?.value
            case .volume: await controller.volumeReadTask?.value
            }
            let expectedQueued = source == .volume ? 2 : 1
            #expect(host.queued.count == expectedQueued && controller.updatedAt == nil && fake.recorded.isEmpty)

            host.paused = true
            controller.volumesChanged()
            host.endPass()
            #expect(host.report.smart == cleared && host.updateCalls == 1 && controller.updatedAt == nil)
            #expect(fake.recorded.count == (source == .volume ? 0 : 1))
            #expect(host.claudeRefreshCalls == expectedQueued && host.reassessCalls == 0)
            controller.stop()
        }

        @Test func freshSameNameReadLandsAfterStalePassCommit() async {
            let host = FakeHost(), fake = FakeSmart(), clock = VirtualClock()
            let old = externalDisk()
            let replacement = externalDisk(rate: nil)
            var cleared = old
            cleared.connection = nil
            host.report.smart = [old]
            host.collecting = true
            let controller = SmartToolsController(host: host.host, time: clock.source, deps: fake.deps)
            let passGeneration = controller.topologyGeneration
            var partial = host.report
            controller.clearStaleConnections(in: &partial, generation: passGeneration)
            #expect(partial.smart == [old])

            host.paused = true
            controller.volumesChanged()
            fake.disks = [replacement]
            controller.refreshNow()
            await controller.refreshTask?.value
            #expect(host.queued.count == 1 && controller.updatedAt == nil)

            controller.clearStaleConnections(in: &partial, generation: passGeneration)
            #expect(partial.smart == [cleared])
            var final = FullReport()
            final.smart = [old]
            controller.clearStaleConnections(in: &final, generation: passGeneration)
            #expect(final.smart == [cleared])
            host.report = final
            host.endPass()
            #expect(replacement.id == old.id && host.report.smart == [replacement] && controller.updatedAt == clock.now)
            controller.stop()
        }

        @Test func unchangedConnectionAvoidsAWriteAndRateOnlyChangeWritesOnce() async {
            let host = FakeHost(), fake = FakeSmart(), clock = VirtualClock()
            let old = externalDisk(rate: nil)
            host.report.smart = [old]
            fake.disks = [old]
            let controller = SmartToolsController(host: host.host, time: clock.source, deps: fake.deps)
            controller.refreshNow()
            await controller.refreshTask?.value
            #expect(host.updateCalls == 0 && controller.updatedAt == clock.now)

            fake.disks = [externalDisk()]
            controller.refreshNow()
            await controller.refreshTask?.value
            #expect(host.updateCalls == 1 && host.report.smart == fake.disks)
            #expect(SmartToolsController.withoutExternalConnections(nil) == nil)
            #expect(SmartToolsController.withoutExternalConnections([]) == [])
        }

        @Test func appModelFiltersBothPublicationsAndInvalidatesHomeCopy() async throws {
            let (defaults, name) = makeIsolatedDefaults()
            let dir = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
                .appendingPathComponent("disk-connection-test-\(UUID().uuidString)", isDirectory: true)
            defer { removeIsolatedDefaults(defaults, name); try? FileManager.default.removeItem(at: dir) }
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let settings = AppSettings(defaults: defaults)
            settings.notifyEnabled = []
            var old = FullReport()
            old.smart = [internalDisk, externalDisk()]
            var cleared = old.smart
            cleared?[1].connection = nil
            var publish: (@MainActor (FullReport) -> Void)?
            var finish: CheckedContinuation<Void, Never>?
            let model = AppModel(dataDirectory: dir, settings: settings, time: VirtualClock().source,
                                 passCollect: { _, _, onSection in
                                     publish = onSection
                                     await withCheckedContinuation { finish = $0 }
                                     return old
                                 })
            model.applyVisibility(windows: [], appActive: false)
            model.report = old
            model.beginPass(trigger: .automatic)
            await settle { finish != nil }
            publish?(old)
            #expect(model.report.smart == old.smart && model.homeReport.smart == old.smart)
            model.smart.volumesChanged()
            #expect(model.report.smart == cleared && model.homeReport.smart == cleared)
            #expect(model.smart.volumeReadTask == nil)
            publish?(old)
            #expect(model.report.smart == cleared)
            finish?.resume()
            await settle { !model.isCollectingReport }
            #expect(model.report.smart == cleared && model.homeReport.smart == cleared)
            model.stop()
        }
    }
}
