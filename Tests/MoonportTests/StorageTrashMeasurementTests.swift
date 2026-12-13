import Foundation
import Testing
@testable import Moonport

struct StorageTrashMeasurementTests {
    private let home = "/Users/storage-trash-fixture"
    private var trash: String { home + "/.Trash" }
    private let countedAt = Date(timeIntervalSince1970: 1_800_000_000)

    private func assemble(_ rows: [DirSize], names: [String] = [], cut: Bool = false,
                          succeeded: Bool = true, truncatedPath: String? = nil,
                          access: (String) -> DirAccess = { _ in .missing },
                          trashAccess: (String, Bool) -> StorageTrashMeasurement = { _, _ in .unknown }) -> FolderSizes? {
        ReportCollector.assembleFolderSizes(
            home: home, homeWalk: .init(lines: rows, cut: cut), outside: [], outsideRuns: [],
            homeChildNames: names, access: access, trashAccess: trashAccess,
            homeWalkSucceeded: succeeded, truncatedHomePath: truncatedPath, countedAt: countedAt, durationSeconds: 1
        )
    }

    private var rootRow: DirSize { DirSize(path: home, bytes: 500_000) }

    @Test(arguments: [20, 21]) func retainsExactTrashOutsideSharedRanking(rank: Int) throws {
        let larger = (1..<rank).map { DirSize(path: home + "/folder-\($0)", bytes: Int64(40_000 - $0)) }
        let trashRow = DirSize(path: trash, bytes: 1024)
        let smaller = DirSize(path: home + "/small-folder", bytes: 512)
        let nested = DirSize(path: trash + "/ignored", bytes: 2048)
        var trashChecks = 0
        let size = try #require(assemble([rootRow, smaller, trashRow, nested] + larger.reversed(),
                                         names: [".Trash"], cut: true, trashAccess: { _, _ in
            trashChecks += 1
            return .denied
        }))
        #expect(size.homeTrash == .measured(trashRow.bytes))
        #expect(size.storageTrashMeasurement(at: trash).allocatedBytes == trashRow.bytes)
        #expect(size.homeDirs == Array((larger + [trashRow, smaller]).prefix(20)))
        #expect(size.homeDirsUnreadable.isEmpty && size.homeDirsNotMeasured.isEmpty)
        #expect(trashChecks == 0)
    }

    @Test func onlyCleanZeroCanRequestEmptyVerification() throws {
        let zero = DirSize(path: trash, bytes: 0)
        let complete = try #require(assemble([rootRow, zero], trashAccess: { path, verify in
            #expect(path == trash && verify)
            return .empty
        }))
        #expect(complete.homeTrash == .empty)
        #expect(complete.storageTrashMeasurement(at: trash).allocatedBytes == 0)
        #expect(complete.homeDirs.contains(zero))

        let zeroWithContents = try #require(assemble([rootRow, zero], trashAccess: { _, verify in
            #expect(verify)
            return .unknown
        }))
        #expect(zeroWithContents.storageTrashMeasurement(at: trash).allocatedBytes == nil)

        let cases = [
            (rows: [rootRow], cut: false, succeeded: true, truncatedPath: nil as String?),
            (rows: [rootRow, zero], cut: true, succeeded: false, truncatedPath: nil),
            (rows: [rootRow, zero], cut: false, succeeded: false, truncatedPath: nil),
            (rows: [rootRow, DirSize(path: trash, bytes: 1024)], cut: false, succeeded: false, truncatedPath: trash),
        ]
        for item in cases {
            let incomplete = try #require(assemble(item.rows, cut: item.cut, succeeded: item.succeeded,
                                                   truncatedPath: item.truncatedPath, trashAccess: { path, verify in
                #expect(path == trash && !verify)
                return .unknown
            }))
            #expect(incomplete.homeTrash == .unknown)
            #expect(incomplete.storageTrashMeasurement(at: trash).allocatedBytes == nil)
            #expect(incomplete.homeDirs == Array(item.rows.dropFirst()))
        }
    }

    @Test func reusesSharedDenialAndKeepsNewAccessEvidenceLocal() throws {
        let sharedDenial = try #require(assemble([rootRow], names: [".Trash"], access: { path in
            path == trash ? .denied : .missing
        }, trashAccess: { _, _ in
            Issue.record("An existing Trash denial must not trigger a second access check")
            return .unknown
        }))
        #expect(sharedDenial.homeTrash == .denied)
        #expect(sharedDenial.homeDirsUnreadable == [trash])

        let zero = DirSize(path: trash, bytes: 0)
        let targeted = try #require(assemble([rootRow, zero], trashAccess: { path, verify in
            #expect(path == trash && verify)
            return .denied
        }))
        #expect(targeted.homeTrash == .denied)
        #expect(targeted.storageTrashMeasurement(at: trash).allocatedBytes == nil)
        #expect(targeted.homeDirs == [zero] && targeted.homeDirsUnreadable.isEmpty)

        let unlisted = try #require(assemble([rootRow], trashAccess: { path, verify in
            #expect(path == trash && !verify)
            return .denied
        }))
        #expect(unlisted.homeTrash == .denied)
        #expect(unlisted.homeDirs.isEmpty && unlisted.homeDirsUnreadable.isEmpty)

        let readableCut = try #require(assemble([rootRow], names: [".Trash"], cut: true, access: { path in
            path == trash ? .readable : .missing
        }, trashAccess: { _, _ in
            Issue.record("A cut Trash already visited by legacy assembly must stay unknown")
            return .empty
        }))
        #expect(readableCut.homeTrash == .unknown && readableCut.homeDirsNotMeasured == [trash])

        #expect(assemble([], names: [".Trash"], cut: true, trashAccess: { _, _ in
            Issue.record("A Home read with no complete lines must still fail")
            return .denied
        }) == nil)
    }

    @Test func directAccessChecksOnlyAnIsolatedDirectory() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        #expect(DirectoryAccess.trashMeasurement(directory.path, verifyEmpty: true) == .unknown)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        #expect(DirectoryAccess.trashMeasurement(directory.path, verifyEmpty: true) == .empty)
        #expect(DirectoryAccess.trashMeasurement(directory.path, verifyEmpty: false) == .unknown)
        try Data().write(to: directory.appendingPathComponent(".zero-byte-item"))
        #expect(DirectoryAccess.trashMeasurement(directory.path, verifyEmpty: true) == .unknown)
    }

    @Test func cacheFallbackUsesOnlyAPositiveExactLegacyRow() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let otherTrash = DirSize(path: home + "/Other/.Trash", bytes: 8192)
        let positive = DirSize(path: trash, bytes: 2048)
        var legacy = FolderSizes(homeDirs: [otherTrash, positive], homeDirsUnreadable: [], serviceDirs: nil,
                                 serviceDirsUnreadable: [], countedAt: countedAt, durationSeconds: 1)
        try FolderSizesCacheStore.save(legacy, to: url)
        let decodedLegacy = try #require(FolderSizesCacheStore.load(from: url))
        #expect(decodedLegacy.homeTrash == nil)
        #expect(decodedLegacy.storageTrashMeasurement(at: trash) == .measured(positive.bytes))

        legacy.homeDirs = [otherTrash, DirSize(path: trash, bytes: 0)]
        try FolderSizesCacheStore.save(legacy, to: url)
        let decodedZero = try #require(FolderSizesCacheStore.load(from: url))
        #expect(decodedZero.storageTrashMeasurement(at: trash).allocatedBytes == nil)

        for observation in [StorageTrashMeasurement.measured(4096), .empty, .denied, .unknown] {
            // A new explicit state never falls back to a conflicting legacy row.
            legacy.homeDirs = observation == .measured(4096) ? [otherTrash] : [otherTrash, positive]
            legacy.homeTrash = observation
            try FolderSizesCacheStore.save(legacy, to: url)
            let decoded = try #require(FolderSizesCacheStore.load(from: url))
            #expect(decoded == legacy)
            #expect(decoded.storageTrashMeasurement(at: trash) == observation)
        }
    }

    @MainActor
    @Test func homeSuccessClearsRank21AndSuppressesOnlyTheObsoleteStorageMeasurement() async throws {
        let oldTrash = DirSize(path: trash, bytes: 1024)
        let initial = try #require(assemble(
            [rootRow, oldTrash] + (0..<20).map { DirSize(path: home + "/large-\($0)", bytes: 4096) }
        ))
        let obsolete = try #require(assemble([rootRow, oldTrash]))
        let host = FakeHost(), fake = FakeStorage(), clock = VirtualClock()
        fake.storedSizes = initial
        fake.sizesResult = obsolete
        fake.holdCount = true
        let controller = StorageController(host: host.host, time: clock.source, deps: fake.deps)

        controller.refreshNow()
        let inFlight = controller.sizeCountTask
        await settle { fake.countParked }
        controller.trashWasEmptied(trashPath: trash)
        #expect(controller.folderSizes?.homeTrash == .unknown)
        #expect(fake.sizesSaves.map(\.homeDirs) == [initial.homeDirs])
        #expect(controller.trashFreedBytes == nil && controller.trashEmptiedAt == clock.now)

        fake.releaseCount()
        await inFlight?.value
        #expect(fake.countTriggers == [.button] && host.mergeCalls == 2)
        #expect(fake.sizesSaves.map(\.homeDirs) == [initial.homeDirs, obsolete.homeDirs])
        #expect(fake.sizesSaves.last?.homeTrash == .unknown)
        #expect(controller.folderSizes?.storageTrashMeasurement(at: trash) == .unknown)
        var report = FullReport()
        controller.applyBackground(to: &report)
        #expect(report.homeDirs == obsolete.homeDirs)

        fake.holdCount = false
        let fresh = try #require(assemble([rootRow, DirSize(path: trash, bytes: 8192)]))
        fake.sizesResult = fresh
        controller.refreshNow()
        await controller.sizeCountTask?.value
        #expect(controller.folderSizes?.storageTrashMeasurement(at: trash) == .measured(8192))
    }

    @MainActor
    @Test func storageSuccessKeepsLastObservationUntilAuthoritativeCount() async throws {
        let oldTrash = DirSize(path: trash, bytes: 1024)
        let initial = try #require(assemble(
            [rootRow, oldTrash] + (0..<20).map { DirSize(path: home + "/large-\($0)", bytes: 4096) }
        ))
        let obsolete = try #require(assemble([rootRow, DirSize(path: trash, bytes: 2048)]))
        let authoritative = try #require(assemble([rootRow, DirSize(path: trash, bytes: 8192)]))
        let host = FakeHost(), fake = FakeStorage(), clock = VirtualClock()
        fake.storedSizes = initial
        fake.sizesResult = obsolete
        fake.holdCount = true
        let controller = StorageController(host: host.host, time: clock.source, deps: fake.deps)
        let actions = StorageTrashActions(count: { $0(nil) }, empty: { $0(.emptied) })
        var reads = 0

        controller.refreshNow()
        let inFlight = controller.sizeCountTask
        await settle { fake.countParked }
        controller.submitTrash(using: actions, requestDiskRead: { reads += 1 }, completion: { #expect($0 == .emptied) })
        #expect(controller.trashPhase == .refreshing)
        #expect(controller.folderSizes == initial && reads == 1)
        #expect(controller.trashFreedBytes == nil && fake.sizesSaves.isEmpty)

        fake.releaseCount()
        await inFlight?.value
        await settle { fake.countTriggers.count == 2 }
        #expect(controller.trashPhase == .refreshing && controller.folderSizes == initial)
        #expect(fake.sizesSaves.isEmpty && host.mergeCalls == 0)

        fake.sizesResult = authoritative
        fake.releaseCount()
        await controller.sizeCountTask?.value
        #expect(controller.trashPhase == .idle)
        #expect(controller.folderSizes?.storageTrashMeasurement(at: trash) == .measured(8192))
        #expect(fake.countTriggers == [.button, .button] && fake.sizesSaves == [authoritative] && reads == 1)
    }
}
