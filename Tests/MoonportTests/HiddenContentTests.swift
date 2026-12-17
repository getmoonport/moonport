// HiddenContentTests.swift
// HIDDEN-CONTENT-WORK (R1, R2, R8): only the shown page is mounted and registered with the pointer tracker.
// Runs frozen (fixture mode), so every transition is `.identity` and no removing view is left in the tree.
// Repeating animations are out of reach here (frozen runs create no shimmer); EndlessAnimationTests covers the «All good» line and collapsed process rows.

import SwiftUI
import AppKit
import Testing
@testable import Moonport

/// Covers the `ZStack`/frame wrapper of `MacContentView` (first run: every delta was 0, so 8 is headroom, not a fitted value); the controls below need ≥ 50.
private let slack = 8

@MainActor private let width = LiveWindowWidth(1150)
@MainActor private let tier = WidthTier.initial(width: 1150)
private let breakpoints = PageBreakpoints(width: 1150)

@MainActor
private final class Host {
    let tracker = DS3PointerTracker()
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1150, height: 700), styleMask: .borderless, backing: .buffered, defer: false)
    init<V: View>(_ view: V) async {
        _ = NSApplication.shared
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: view.frame(width: 1150, height: 700).ds3PointerTracking(tracker))
        hosting.frame = NSRect(x: 0, y: 0, width: 1150, height: 700)
        window.contentView = hosting
        await settle()
    }
    func settle(_ s: TimeInterval = 0.6) async {
        window.contentView?.layoutSubtreeIfNeeded()
        do {
            // Explicit observation windows and live animations need their full duration.
            if VisualFixture.forced && s == 0.6 {
                let deadline = ContinuousClock.now + .seconds(s)
                var previous = (views, rims)
                var stable = 0
                while ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                    window.contentView?.layoutSubtreeIfNeeded()
                    let current = (views, rims)
                    stable = current == previous ? stable + 1 : 0
                    if stable >= 3 { break }
                    previous = current
                }
            } else {
                try await Task.sleep(for: .seconds(s))
            }
        } catch {
            Issue.record(error)
        }
        window.contentView?.layoutSubtreeIfNeeded()
    }
    var rims: Int { tracker.registeredCount }
    /// Presence metric (R1): every NSView under the hosting view, recursively.
    var views: Int {
        func count(_ v: NSView) -> Int { 1 + v.subviews.reduce(0) { $0 + count($1) } }
        return window.contentView.map(count) ?? 0
    }
    var stills: [NSImageView] {
        func collect(_ v: NSView) -> [NSImageView] {
            let image = v.identifier?.rawValue == "mac-viewport-still" ? v as? NSImageView : nil
            return (image.map { [$0] } ?? []) + v.subviews.flatMap(collect)
        }
        return window.contentView.map(collect) ?? []
    }
    var hasViewportBitmap: Bool {
        guard stills.count == 1, let view = stills.first, !view.bounds.isEmpty, !view.isHiddenOrHasHiddenAncestor,
              let image = view.image, let bitmap = image.representations.first as? NSBitmapImageRep,
              image.size == bitmap.size, bitmap.pixelsWide > 0, bitmap.pixelsHigh > 0, let bytes = bitmap.bitmapData else { return false }
        return UnsafeBufferPointer(start: bytes, count: bitmap.bytesPerPlane).contains { $0 != 0 }
    }
    func close() { window.contentView = nil; window.close(); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1)) }
}

/// Each page alone; no `default:`, so a new `Page` case fails to compile until this test is extended.
@MainActor @ViewBuilder
private func pageAlone(_ p: Page, _ m: AppModel, _ r: NavigationRouter) -> some View {
    switch p {
    case .home: HomeView(model: m, router: r, width: width, tier: tier)
    case .cpu: CPUPage(model: m, router: r)
    case .memory: MemoryPage(model: m, router: r)
    case .storage: StoragePage(model: m, router: r, breakpoints: breakpoints)
    case .battery: BatteryPage(model: m, router: r, width: width)
    case .security: SecurityPage(model: m, router: r, narrow: breakpoints.narrow)
    case .backups: BackupsPage(model: m, router: r, narrow: breakpoints.narrow)
    case .system: SystemPage(model: m, router: r)
    case .history: HistoryPage(model: m, router: r, narrow: breakpoints.narrow)
    }
}

@MainActor
private func router(_ p: Page) -> NavigationRouter {
    let r = NavigationRouter()
    if p != .home { r.navigate(to: Destination(p)) }
    return r
}

extension SerialTests {
    @Suite struct HiddenContentTests {
        @MainActor @Test func onlyTheShownPageIsMountedAndTracked() async throws {
            VisualFixture.forced = true
            defer { VisualFixture.forced = false }
            let savedLanguage = L10nStore.shared.language
            L10nStore.shared.language = .en
            defer { L10nStore.shared.language = savedLanguage }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("md-hidden-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let m = AppModel(dataDirectory: dir)
            m.applyVisualFixture()

            // 1. Expected counts: each page hosted alone.
            var expectedRims: [Page: Int] = [:]
            var expectedViews: [Page: Int] = [:]
            for p in Page.allCases {
                let h = await Host(pageAlone(p, m, router(p)))
                expectedRims[p] = h.rims
                expectedViews[p] = h.views
                h.close()
            }

            // 2. Controls: a Home left mounted must change both metrics.
            #expect(expectedRims[.home]! > 0, "Home registers rims, so a Home left mounted changes the rim count")
            #expect(expectedViews[.home]! >= 50, "Home is about 100 NSViews (findings C5), so a Home left mounted changes the view count")
            #expect(expectedRims[.cpu]! > 0, "Visible SoC registers rims")

            func check(_ h: Host, _ p: Page, _ label: String) {
                #expect(h.rims == expectedRims[p], "\(label): only the page's rims")
                #expect(h.views <= expectedViews[p]! + slack, "\(label): nothing else mounted")
            }

            // The gate controls the real page. Change a narrow input while hidden and
            // use the same input again after activation as a positive control.
            let storage = await Host(pageAlone(.storage, m, router(.storage)))
            #expect(storage.rims > 0)
            let disk = m.disk
            m.applyVisibility(windows: [], appActive: false)
            await storage.settle(0.1)
            #expect(storage.rims == 0)
            let hidden = StoragePageBar.bodyUpdates
            m.disk = nil
            await storage.settle(0.1)
            #expect(StoragePageBar.bodyUpdates == hidden)
            #expect(storage.rims == 0)
            m.applyVisibility(windows: [.init(isPanel: false, isVisible: true, isOnScreen: true)], appActive: true)
            await storage.settle(0.2)
            #expect(storage.rims > 0)
            let resumed = StoragePageBar.bodyUpdates
            #expect(resumed > hidden)
            m.disk = disk
            await storage.settle(0.2)
            #expect(StoragePageBar.bodyUpdates > resumed)
            storage.close()

            // 3. One MacContentView at Home.
            let r = NavigationRouter()
            let h = await Host(MacContentView(model: m, router: r, width: width, tier: tier, breakpoints: breakpoints))
            check(h, .home, "home")

            // 4. Every page, with the report over it, then Back.
            for p in Page.allCases where p != .home {
                r.navigate(to: Destination(p))
                await h.settle()
                check(h, p, "\(p)")
                r.isReportShown = true
                await h.settle(0.3)
                if p == .storage {
                    #expect(h.rims == 0, "The sheet unmounts Storage's interactive content")
                } else if p == .cpu {
                    #expect(h.rims == 0, "Report unmounts SoC's interactive content")
                    #expect(h.views <= expectedViews[p]! + slack, "SoC + report: nothing else mounted")
                    #expect(h.hasViewportBitmap)
                } else {
                    check(h, p, "\(p) + report")
                }
                r.isReportShown = false
                if p == .cpu {
                    await h.settle()
                    check(h, p, "SoC after Report dismissal")
                    #expect(h.stills.isEmpty)
                }
                r.back()
                await h.settle()
                check(h, .home, "Back from \(p)")
            }

            // 5. Report over Home retains a visible still.
            r.isReportShown = true
            await h.settle(0.3)
            #expect(h.hasViewportBitmap)
            #expect(h.views < 50)
            #expect(h.rims == 0)
            r.isReportShown = false
            await h.settle()
            check(h, .home, "Home after Report dismissal")
            #expect(h.stills.isEmpty)
            h.close()
        }

        @MainActor @Test func coverAwaitsUsableBoundsWithoutParkingAnEmptyViewport() async throws {
            let viewport = MacViewport()
            viewport.select(.cpu)
            viewport.resume()
            #expect(viewport.mountsPage && viewport.presenting)
            let generation = viewport.generation
            viewport.captureIfMounted()
            #expect(viewport.still == nil, "no native anchor supplies a bitmap")
            viewport.park()
            #expect(!viewport.mountsPage && !viewport.presenting && !viewport.waitingForCapture)
            #expect(viewport.generation == generation + 1)
            viewport.park()
            #expect(viewport.generation == generation + 1)
            viewport.select(.cpu)
            viewport.resume()
            let h = await Host(HStack(spacing: 0) { Color.blue; Color.green })
            defer { h.close() }
            let content = try #require(h.window.contentView)
            let anchor = NSView(frame: content.bounds.insetBy(dx: -0.2, dy: -0.2))
            content.addSubview(anchor)
            viewport.anchor = anchor
            viewport.noteLayout()
            anchor.frame = .zero
            // A resize can clear the anchor before it clears the laid-out host backing.
            viewport.captureIfMounted()
            viewport.park()
            #expect(viewport.still?.size == content.bounds.size)
            #expect(!viewport.mountsPage && !viewport.presenting && !viewport.waitingForCapture)
            let parked = viewport.generation
            viewport.park()
            #expect(viewport.generation == parked)
            viewport.resume()
            #expect(viewport.mountsPage && viewport.presenting && viewport.restoring)
            viewport.finishRestore()
            #expect(!viewport.restoring && viewport.still == nil)
        }

        @MainActor @Test func coverUsesTheSameViewportWhenThePrimaryCacheFails() async throws {
            VisualFixture.forced = true
            defer { VisualFixture.forced = false }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let model = AppModel(dataDirectory: dir)
            model.applyVisualFixture()
            let router = NavigationRouter()
            var primaryAttempts = 0
            var coverReady = false
            let host = await Host(MacContentView(model: model, router: router, width: width, tier: tier, breakpoints: breakpoints,
                                           cacheViewportBitmap: { view, rect in
                primaryAttempts += 1
                return primaryAttempts == 1 ? nil : view.bitmapImageRepForCachingDisplay(in: rect)
            }, coverReady: { coverReady = $0 }))
            defer { host.close() }
            try #require(host.rims > 0 && !coverReady && primaryAttempts == 0)
            router.isReportShown = true
            await host.settle()
            #expect(coverReady && host.hasViewportBitmap && host.rims == 0 && primaryAttempts == 1)
            let size = try #require(host.stills.first?.image?.size)
            #expect(size == host.stills.first?.bounds.size)
            router.isReportShown = false
            await host.settle()
            #expect(!coverReady && host.stills.isEmpty && host.rims > 0 && primaryAttempts == 1)
        }

        /// The notice replaces the Home tree with a still. Measure that replacement
        /// separately so the positive overlay control compares equivalent content slots.
        @MainActor @Test func noLegacyNoticeOverlayWithoutNotice() async throws {
            VisualFixture.forced = true
            defer { VisualFixture.forced = false }
            let savedLanguage = L10nStore.shared.language
            L10nStore.shared.language = .en
            defer { L10nStore.shared.language = savedLanguage }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("md-legacy-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let m = AppModel(dataDirectory: dir)
            m.applyVisualFixture()

            /// Presence metric (R1): NSView count of the main window after the 0.6 s present delay and the entrance start.
            /// Waits with `Task.sleep` (not the run loop) so the view's own 0.6 s `Task.sleep` can resume on the main actor.
            func viewCount(_ notice: LegacyNotice?) async throws -> Int {
                let h = await Host(MainWindowView(model: m, legacyNoticeOverride: notice, pendingURL: dir.appendingPathComponent("welcome-pending.json")))
                defer { h.close() }
                try await Task.sleep(for: .seconds(1.6))
                await h.settle(0.2)
                return h.views
            }
            func viewportCount(covered: Bool) async throws -> Int {
                var ready = false
                let h = await Host(MacContentView(model: m, router: NavigationRouter(), width: width, tier: tier,
                                            breakpoints: breakpoints, tracksWindow: true, noticeCovers: covered,
                                            coverReady: { ready = $0 }))
                defer { h.close() }
                try await Task.sleep(for: .milliseconds(50))
                await h.settle(0.1)
                #expect(ready == covered && h.hasViewportBitmap == covered)
                return h.views
            }
            let parkedViews = try await viewportCount(covered: true)
            let visibleViews = try await viewportCount(covered: false)
            #expect(parkedViews < visibleViews)
            let without = try await viewCount(nil)
            let with = try await viewCount(VisualFixture.legacyNotice)
            #expect(with - without + visibleViews - parkedViews >= 10,
                    "control: a notice adds the overlay while parking Home (\(without) -> \(with) views)")
            #expect(try await viewCount(nil) == without, "no notice, no overlay: the view count is the plain window's")
        }

        /// APPEAR-COST R3/R8: Home's staggered entrance starts once per window; Back to Home mounts Home without `DS3Appear`.
        @MainActor @Test func homeEntrancePlaysOncePerWindow() async throws {
            VisualFixture.forced = false
            #expect(!DS3Motion.isFrozen, "the check needs live motion (same precondition as EndlessAnimationTests)")
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("md-entrance-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let m = AppModel(dataDirectory: dir)
            m.applyVisualFixture()
            let r = NavigationRouter()
            let n0 = DS3Appear.entranceStarts
            let h = await Host(MacContentView(model: m, router: r, width: width, tier: tier, breakpoints: breakpoints))
            await h.settle(1.0)
            let homeStarts = DS3Appear.entranceStarts - n0
            #expect(homeStarts >= 9, "first Home: attention slot + Now card + 7-8 tiles start an entrance each (got \(homeStarts))")
            r.navigate(to: Destination(.memory))
            await h.settle(1.0)
            let afterMemory = DS3Appear.entranceStarts
            #expect(afterMemory > n0 + homeStarts, "Memory's cards and slide start entrances")
            r.back()
            await h.settle(1.0)
            #expect(DS3Appear.entranceStarts == afterMemory, "Back from Memory starts no Home entrance")

            r.navigate(to: Destination(.cpu))
            await h.settle(1.0)
            #expect(h.rims > 0, "SoC mounts and registers rims")
            let afterSoC = DS3Appear.entranceStarts
            r.back()
            await h.settle(1.0)
            #expect(DS3Appear.entranceStarts == afterSoC, "Back from SoC starts no Home entrance")
            // A fresh window starts fresh.
            let h2 = await Host(MacContentView(model: m, router: NavigationRouter(), width: width, tier: tier, breakpoints: breakpoints))
            await h2.settle(1.0)
            #expect(DS3Appear.entranceStarts - afterSoC >= 9, "a new window plays the first-open entrance again")
            h.close(); h2.close()
        }
    }
}

@MainActor
private func withStorageHostModel(time: TimeSource = .live, passCollect: AppModel.PassCollect? = nil,
                                  folderCache: FolderSizes? = nil,
                                  _ run: @MainActor (AppModel) async throws -> Void) async throws {
    let (defaults, name) = makeIsolatedDefaults()
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    VisualFixture.forced = true
    defer {
        VisualFixture.forced = false
        removeIsolatedDefaults(defaults, name)
        try? FileManager.default.removeItem(at: dir)
    }
    if let folderCache {
        try FolderSizesCacheStore.save(folderCache, to: dir.appendingPathComponent("folder_sizes_cache.json"))
    }
    let settings = AppSettings(defaults: defaults)
    settings.notifyEnabled = []
    try await run(AppModel(dataDirectory: dir, settings: settings, time: time, passCollect: passCollect,
                           readClaudeStatus: { _, _ in nil }))
}

@MainActor
private func setStorageHostPaused(_ paused: Bool, model: AppModel, host: Host) async {
    let windows: [WindowFacts] = paused ? [] : [.init(isPanel: false, isVisible: true, isOnScreen: true)]
    model.applyVisibility(windows: windows, appActive: !paused)
    await host.settle(0.15)
}

private struct InactiveStorageHost: View {
    let model: AppModel
    let ui: StorageInteraction

    var body: some View {
        let live = !model.isPaused
        ScrollView {
            StorageCards(model: model, ui: ui, width: 1050, active: live, visibleInactive: !live)
        }
        .safeAreaInset(edge: .top) {
            StorageSlot(mounted: true, activity: live) {
                StoragePageBar(model: model, ui: ui) {}
            }
        }
    }
}

private struct TrashCardsHost: View {
    let model: AppModel
    let ui: StorageInteraction

    var body: some View {
        StorageCards(model: model, ui: ui, width: 1050, active: !model.isPaused)
    }
}

@MainActor
private final class FolderCountGate {
    var hold = false
    var parked: CheckedContinuation<Void, Never>?
}

extension SerialTests.HiddenContentTests {
    @MainActor @Test func storageTrashReplyAcrossPausedFolderPublications() async throws {
        try await withStorageHostModel { model in
            model.applyStorageFixture("trash-confirm")
            let storage = model.storage
            let ui = StorageInteraction(router: router(.storage))
            let panel = ui.trash
            let path = FileManager.default.homeDirectoryForCurrentUser.path + "/.Trash"
            let card = StorageFoldersCard(model: model, ui: ui, width: 1050, proxy: nil)
            let context: @MainActor () -> StorageTrashPanel.Context? = { card.trashContext }
            var reply: (@MainActor (StorageTrashOutcome) -> Void)?
            var submissions = 0, reads = 0, counts = 0
            var sizes = VisualFixture.folderSizes()
            let actions = StorageTrashActions(count: { $0(7) }, empty: { submissions += 1; reply = $0 })
            let countGate = FolderCountGate()
            storage.applyStorageActions(actions, count: {
                counts += 1
                if countGate.hold {
                    await withCheckedContinuation { countGate.parked = $0 }
                }
                return sizes
            }, install: {})
            storage.applyFixture(folderSizes: sizes)
            let host = await Host(TrashCardsHost(model: model, ui: ui))
            defer { host.close() }
            @MainActor func pause(_ paused: Bool) async {
                model.applyVisibility(windows: paused ? [] : [.init(isPanel: false, isVisible: true, isOnScreen: true)],
                                      appActive: !paused)
                await host.settle(0.1)
                #expect(model.isPaused == paused && (host.rims == 0) == paused)
            }
            @MainActor func submit() {
                panel.submit(controller: storage, actions: actions, context: context, release: {},
                             requestDiskRead: { reads += 1 })
            }
            for (index, outcome) in [StorageTrashOutcome.failed(detail: "locked"), .notPermitted].enumerated() {
                panel.begin(controller: storage, actions: actions, context: context)
                submit()
                countGate.hold = true
                storage.refreshNow()
                await settle { countGate.parked != nil }
                countGate.hold = false
                await pause(true)
                reply?(outcome)
                #expect(panel.open && panel.count == 7)
                sizes.homeDirs.removeAll { $0.path == path }
                countGate.parked?.resume()
                countGate.parked = nil
                await storage.sizeCountTask?.value
                #expect(!ui.ownsEscape && panel.error == nil && panel.count == nil)
                if index == 0 { await pause(false) }
                #expect(!ui.ownsEscape)
                sizes.homeDirs.append(DirSize(path: path, bytes: 3_000_000_000))
                storage.refreshNow()
                await storage.sizeCountTask?.value
                if index == 1 { await pause(false) }
                submit()
                #expect(!ui.ownsEscape && submissions == index + 1)
            }
            panel.begin(controller: storage, actions: actions, context: context)
            for outcome in [StorageTrashOutcome.failed(detail: "locked"), .notPermitted] {
                submit()
                await pause(true)
                reply?(outcome)
                storage.refreshNow()
                await storage.sizeCountTask?.value
                await pause(false)
                #expect(ui.ownsEscape && panel.error == outcome && panel.count == 7)
            }
            submit()
            await pause(true)
            let before = counts
            reply?(.emptied)
            reply?(.emptied)
            await storage.sizeCountTask?.value
            await pause(false)
            #expect(submissions == 5 && reads == 1 && counts == before + 1 && !ui.ownsEscape)
        }
    }

    @MainActor @Test func storageColdCacheShowsActionableTrashUntilAuthoritativeRemoval() async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let trash = home + "/.Trash"
        let cached = VisualFixture.folderSizes(unreadable: [])
        var recounted = cached
        recounted.homeDirs.removeAll { $0.path == trash }
        recounted.countedAt = cached.countedAt.addingTimeInterval(60)

        try await withStorageHostModel(folderCache: cached) { model in
            let controller = model.storage
            let ui = StorageInteraction(router: router(.storage))
            let card = StorageFoldersCard(model: model, ui: ui, width: 1050, proxy: nil)
            let context: @MainActor () -> StorageTrashPanel.Context? = { card.trashContext }
            var counts = 0
            let actions = StorageTrashActions(count: { counts += 1; $0(7) }, empty: { _ in
                Issue.record("The test only opens the question")
            })
            controller.applyStorageActions(actions, count: { recounted }, install: {})
            #expect(model.report.homeDirs == nil, "The report has not received its first overlay")
            let host = await Host(card)
            defer { host.close() }
            let rows = StoragePageModel.homeRows(homeDirs: cached.homeDirs, homeCaches: cached.homeCaches,
                                                 home: home, trash: cached.storageTrashMeasurement(at: trash))
            #expect(rows.contains { $0.id == trash })
            #expect(host.storageFills.count == rows.count)
            #expect(context()?.row == trash)

            ui.trash.begin(controller: controller, actions: actions, context: context)
            await host.settle(0.1)
            #expect(counts == 1 && ui.ownsEscape && ui.trash.count == 7)

            controller.refreshNow()
            let count = try #require(controller.sizeCountTask)
            await count.value
            #expect(model.report.homeDirs == recounted.homeDirs)
            #expect(model.report.folderSizesCountedAt == recounted.countedAt)
            #expect(context() == nil && !ui.ownsEscape)
            await host.settle(0.1)
            #expect(host.storageFills.count == rows.count - 1)
            ui.trash.begin(controller: controller, actions: actions, context: context)
            #expect(counts == 1)
        }
    }

    @MainActor @Test func storagePauseDiscardsQuestionAndReleasesEscape() async throws {
        try await withStorageHostModel { model in
            model.applyStorageFixture("trash-confirm")
            let r = router(.storage)
            let host = await Host(pageAlone(.storage, model, r))
            defer { host.close() }
            #expect(r.isInlineConfirmOpen)
            model.applyVisibility(windows: [], appActive: false)
            await host.settle(0.1)
            #expect(!r.isInlineConfirmOpen && host.rims == 0)
            var sizes = VisualFixture.folderSizes()
            sizes.homeDirs.removeAll { $0.path.hasSuffix("/.Trash") }
            model.storage.applyFixture(folderSizes: sizes)
            await host.settle(0.1)
            model.applyVisibility(windows: [.init(isPanel: false, isVisible: true, isOnScreen: true)], appActive: true)
            await host.settle(0.15)
            #expect(!r.isInlineConfirmOpen && host.rims > 0)
            model.storage.applyFixture(folderSizes: VisualFixture.folderSizes())
            await host.settle(0.1)
            #expect(!r.isInlineConfirmOpen)
        }
    }

    @MainActor @Test func storageTopologyObservationFollowsTheActiveInteraction() async throws {
        try await withStorageHostModel { model in
            let internalDrive = SmartDisk(device: "internal", title: "Internal", status: .verified)
            let original = SmartDisk(device: "/dev/disk7", title: "Original", status: .verified)
            let replacement = SmartDisk(device: original.device, title: "Replacement", status: .verified)
            model.reportHost.write(\.smart, [internalDrive, original])
            let monitor = model.storage.topologyMonitor

            let first = StorageInteraction(router: router(.storage))
            first.selection.id = original.id
            monitor.start(model, recipient: first)
            monitor.stop(first)
            monitor.start(model, recipient: first)
            model.reportHost.write(\.smart, [internalDrive])
            monitor.stop(first)
            model.reportHost.write(\.smart, [internalDrive, replacement])

            var remounted: StorageInteraction? = StorageInteraction(router: router(.storage))
            remounted?.selection.id = replacement.id
            monitor.start(model, recipient: try #require(remounted))
            monitor.stop(first)  // An older view's teardown cannot detach the new one.
            #expect(remounted?.selection.id == replacement.id)
            model.reportHost.write(\.smart, [internalDrive])
            await settle { remounted?.selection.id == internalDrive.id }
            #expect(first.selection.id == original.id)

            model.reportHost.write(\.smart, [internalDrive, replacement])
            weak let released = remounted
            remounted = nil
            #expect(released == nil, "Pending reconciliation must not retain the active interaction")
        }
    }

    @MainActor @Test func storageSuspendedTopologyBelongsToOneInteraction() async throws {
        try await withStorageHostModel { model in
            let internalDrive = SmartDisk(device: "internal", title: "Internal", status: .verified)
            let external = SmartDisk(device: "/dev/disk7", title: "External", status: .verified)
            let before = [internalDrive, external]
            let monitor = model.storage.topologyMonitor
            model.reportHost.write(\.smart, before)

            let first = StorageInteraction(router: router(.storage))
            first.selection.id = external.id
            monitor.start(model, recipient: first)
            monitor.suspend(model, recipient: first)
            model.reportHost.write(\.smart, [internalDrive])
            model.reportHost.write(\.smart, before)
            monitor.stop(first)
            monitor.start(model, recipient: first)
            #expect(first.selection.id == external.id, "Explicit stop discards suspended continuity")

            monitor.suspend(model, recipient: first)
            model.reportHost.write(\.smart, [internalDrive])
            model.reportHost.write(\.smart, before)
            var next: StorageInteraction? = StorageInteraction(router: router(.storage))
            next?.selection.id = external.id
            monitor.start(model, recipient: try #require(next))
            monitor.stop(first)
            #expect(next?.selection.id == external.id && first.selection.id == external.id)

            monitor.suspend(model, recipient: try #require(next))
            monitor.stop(first)
            model.reportHost.write(\.smart, [internalDrive])
            model.reportHost.write(\.smart, before)
            monitor.start(model, recipient: try #require(next))
            #expect(next?.selection.id == internalDrive.id)

            monitor.suspend(model, recipient: try #require(next))
            weak let released = next
            next = nil
            #expect(released == nil, "Suspended topology tracking must release the interaction")
        }
    }

    @MainActor @Test func smartLowerPanelPairUsesTheHeightOfWrappedContentAtItsAssignedWidth() async {
        let width: CGFloat = 704
        let columns = StorageHealthPairLayout.widths(for: width)
        var reliability = CGSize.zero
        var lifetime = CGSize.zero
        let host = await Host(StorageHealthPairLayout(width: width) {
            Text(String(repeating: "Reliability information ", count: 9))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .onGeometryChange(for: CGSize.self, of: { $0.size }) { reliability = $0 }
            Text("Lifetime")
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .onGeometryChange(for: CGSize.self, of: { $0.size }) { lifetime = $0 }
        }.frame(width: width))
        defer { host.close() }
        #expect(abs(reliability.width - columns.reliability) < 1)
        #expect(abs(lifetime.width - columns.lifetime) < 1)
        #expect(reliability.height > 36)
        #expect(abs(lifetime.height - reliability.height) < 1)
    }

    @MainActor @Test func storageStatusMountsAnOffscreenDestinationUntilScrollCommits() async throws {
        try await withStorageHostModel { model in
            model.applyStorageFixture("critical")
            let route = router(.storage)
            route.navigate(to: Destination(.storage, focus: .smart))
            let ui = StorageInteraction(router: route, presentation: model.storage.presentation)
            let host = await Host(StoragePage(model: model, ui: ui, breakpoints: breakpoints))
            defer { host.close() }

            #expect(!ui.viewportCards.contains(.disk), "The destination must begin offscreen")
            #expect(!ui.visible.contains(.diskNote))
            let bottom = try #require(ui.scrollExtent?.offset)
            ui.activate(model)
            #expect(ui.jump?.target == .diskNote)
            await host.settle(0.2)
            #expect(ui.jump == nil)
            #expect(ui.visible.contains(.diskNote))
            #expect(ui.scrollExtent.map { $0.offset < bottom } == true)
            let disk = try #require(ui.scrollExtent?.offset)
            await host.settle(0.2)
            #expect(ui.scrollExtent?.offset == disk, "Focus must not scroll the note a second time")

            model.applyStorageFixture("smart-failing")
            await host.settle(0.1)
            let target = try #require(model.storageStatus(selected: ui.selection.id).navigationTarget)
            #expect(!ui.visible.contains(target), "The SMART diagnostic must begin offscreen")
            ui.activate(model)
            #expect(ui.jump?.target == target)
            await host.settle(0.2)
            #expect(ui.jump == nil)
            #expect(ui.visible.contains(target))
            #expect(ui.scrollExtent.map { $0.offset > disk } == true)

            model.applyStorageFixture("ok")
            await host.settle(0.1)
            #expect(!ui.viewportCards.contains(.disk))
            ui.activate(model)
            #expect(ui.jump?.target == .diskTop)
            await host.settle(0.2)
            #expect(ui.jump == nil && ui.visible.contains(.occupancy))
            let healthy = try #require(ui.scrollExtent)
            #expect(abs(healthy.offset - healthy.minimum) <= 1)
            await host.settle(0.2)
            #expect(ui.scrollExtent == healthy, "Heading focus must preserve the top of Disk")
        }
    }

    @MainActor @Test func cachedFolderSegmentsSwapWithoutTheCountingPlaceholder() async throws {
        try await withStorageHostModel { model in
            model.applyStorageFixture("ok")
            let ui = StorageInteraction(router: router(.storage))
            let host = await Host(StorageFoldersCard(model: model, ui: ui, width: 1050, proxy: nil))
            defer { host.close() }
            let home = host.storageFillWidths
            #expect(!home.isEmpty)
            let switches: [FoldersSegment] = [.system, .home, .system, .home]
            for segment in switches {
                ui.segment = segment
                await host.settle(0.05)
                let current = host.storageFillWidths
                #expect(!current.isEmpty, "The segment has a cached list")
                #expect((current == home) == (segment == .home))
                #expect(model.storage.sizeCountTask == nil)
            }
        }
    }

    @MainActor @Test func storageReconcilesDriveWhileSmartIsUnmounted() async throws {
        try await withStorageHostModel { model in
            model.applyStorageFixture("smart-many")
            let ui = StorageInteraction(router: router(.storage))
            let all = try #require(model.homeReport.smart)
            let original = try #require(all.first { $0.id == "/dev/disk7" })
            let internalDrive = try #require(all.first { $0.id == "internal" })
            ui.selection.id = original.id
            let host = await Host(ScrollViewReader { proxy in
                ScrollView { StorageCards(model: model, ui: ui, width: 1050, proxy: proxy) }
                    .coordinateSpace(.named(StoragePage.space))
            })
            defer { host.close() }
            let mounted = host.rims
            ui.selection.pickerOpen = true
            await host.settle(0.1)
            #expect(ui.selection.pickerOpen)
            ui.viewport = CGRect(x: 0, y: 0, width: 1150, height: 200)
            await host.settle(0.15)
            #expect(host.rims < mounted && !ui.selection.pickerOpen)
            #expect(ui.selection.id == original.id)
            var replacement = original
            replacement.title = "Replacement"
            replacement.health?.mediaErrors = 1
            model.reportHost.write(\.smart, [replacement, internalDrive])
            await host.settle(0.1)
            #expect(ui.selection.id == original.id)
            for viewport in [ui.viewport, .zero] {
                ui.viewport = viewport
                model.reportHost.write(\.smart, all)
                await host.settle(0.1)
                ui.selection.id = original.id
                ui.selection.pickerOpen = true
                ui.selection.focusID = original.id
                model.reportHost.write(\.smart, all.reversed())
                model.reportHost.write(\.smart, all.map { $0.id == original.id ? replacement : $0 })
                await host.settle(0.1)
                #expect(ui.selection.id == original.id && ui.selection.pickerOpen)
                // Same final IDs, no intermediate layout. The removed choice and
                // picker focus must not transfer to the replacement.
                model.reportHost.write(\.smart, [internalDrive])
                model.reportHost.write(\.smart, all.map { $0.id == original.id ? replacement : $0 })
                await host.settle(0.1)
                #expect(ui.selection.id == internalDrive.id && !ui.selection.pickerOpen && ui.selection.focusID == nil)

                ui.selection.id = original.id
                await host.settle(0.1)
                model.reportHost.write(\.smart, [internalDrive])
                // The observer reconciles the final commit in a queued main-actor task.
                await settle { ui.selection.id == "internal" }
                #expect(ui.selection.id == "internal")
                model.reportHost.write(\.smart, [internalDrive, replacement])
                await host.settle(0.1)
                #expect(ui.selection.id == "internal")
                ui.viewport = .zero
                await host.settle(0.1)
                #expect(ui.selection.id == "internal")
            }
        }
    }

    @MainActor @Test func storagePassRemovalPrecedesQueuedSmartReplacement() async throws {
        let pass = FakePass()
        let clock = VirtualClock()
        try await withStorageHostModel(time: clock.source, passCollect: pass.collect) { model in
            model.applyStorageFixture("smart-many")
            let all = try #require(model.homeReport.smart)
            let original = try #require(all.first { $0.id == "/dev/disk7" })
            let internalDrive = try #require(all.first { $0.id == "internal" })
            var replacement = original
            replacement.title = "Replacement"
            replacement.health?.mediaErrors = 1
            model.reportHost.write(\.smart, [internalDrive, original])
            pass.final.smart = [internalDrive]
            let fake = FakeSmart()
            fake.disks = [internalDrive, replacement]
            var reportHost = model.reportHost
            reportHost.refreshClaudeBackup = {}
            let smart = SmartToolsController(host: reportHost, time: clock.source, deps: fake.deps)
            let ui = StorageInteraction(router: router(.storage))
            ui.selection.id = original.id
            let host = await Host(ScrollViewReader { proxy in
                ScrollView { StorageCards(model: model, ui: ui, width: 1050, proxy: proxy) }
                    .coordinateSpace(.named(StoragePage.space))
            })
            defer { host.close() }
            let mountedRims = host.rims
            ui.viewport = CGRect(x: 0, y: 0, width: 1150, height: 200)
            await host.settle(0.2)
            #expect(host.rims < mountedRims)

            model.beginPass(trigger: .automatic)
            await settle { pass.parked }
            #expect(model.report.smart == nil)
            #expect(model.homeReport.smart?.map(\.id) == [internalDrive.id, original.id])
            await host.settle(0.2)
            #expect(ui.selection.id == original.id, "The partial blank is not a committed removal")

            var committedIDs: [[String]] = []
            model.reportHost.afterPass { committedIDs.append(model.homeReport.smart?.map(\.id) ?? []) }
            smart.refreshNow()
            await smart.refreshTask?.value
            model.reportHost.afterPass { committedIDs.append(model.homeReport.smart?.map(\.id) ?? []) }
            #expect(fake.collectCalls == 1 && smart.updatedAt == nil && committedIDs.isEmpty)
            pass.release()
            await settle { committedIDs.count == 2 }
            #expect(committedIDs == [[internalDrive.id], [internalDrive.id, original.id]])
            #expect(smart.updatedAt == clock.now && model.homeReport.smart?.last?.title == replacement.title)
            await host.settle(0.2)
            #expect(ui.selection.id == internalDrive.id)
            ui.viewport = .zero
            await host.settle(0.2)
            #expect(host.rims == mountedRims)
            #expect(ui.selection.id == internalDrive.id)
        }
    }

    @MainActor @Test func storagePausedPassRemovalPrecedesQueuedSmartReplacement() async throws {
        let pass = FakePass()
        let clock = VirtualClock()
        try await withStorageHostModel(time: clock.source, passCollect: pass.collect) { model in
            let internalDrive = SmartDisk(device: "internal", title: "Internal", status: .verified)
            let original = SmartDisk(device: "/dev/disk7", title: "Original", status: .verified)
            let replacement = SmartDisk(device: original.device, title: "Replacement", status: .mediaErrors)
            let before = [internalDrive, original]
            let removal = [internalDrive]
            let after = [internalDrive, replacement]
            model.applyStorageFixture("smart-many")
            model.reportHost.write(\.smart, before)
            pass.final.smart = removal

            let fake = FakeSmart()
            fake.disks = after
            let smart = SmartToolsController(host: model.reportHost, time: clock.source, deps: fake.deps)
            let ui = StorageInteraction(router: router(.storage))
            ui.selection.id = original.id
            let host = await Host(StoragePage(model: model, ui: ui, breakpoints: breakpoints))
            defer { host.close() }
            let mountedRims = host.rims
            #expect(mountedRims > 0)

            model.beginPass(trigger: .automatic)
            defer { pass.release() }
            await settle { pass.parked }
            #expect(model.report.smart == nil && model.homeReport.smart == before)
            await host.settle(0.15)
            #expect(ui.selection.id == original.id, "The partial blank is not a committed removal")

            var commits: [[SmartDisk]] = []
            model.reportHost.afterPass { commits.append(model.homeReport.smart ?? []) }
            smart.refreshNow()
            await smart.refreshTask?.value
            model.reportHost.afterPass { commits.append(model.homeReport.smart ?? []) }
            #expect(fake.collectCalls == 1 && smart.updatedAt == nil && commits.isEmpty)

            await setStorageHostPaused(true, model: model, host: host)
            #expect(model.isPaused && host.rims == 0 && ui.selection.id == original.id)
            let hiddenViews = host.views
            let hiddenBarUpdates = StoragePageBar.bodyUpdates
            let hiddenSelection = ui.selection
            pass.release()
            await settle { commits.count == 2 }
            await host.settle(0.15)
            #expect(commits == [removal, after] && model.homeReport.smart == after)
            #expect(smart.updatedAt == clock.now && fake.collectCalls == 1 && pass.calls == 1)
            #expect(ui.selection == hiddenSelection && host.rims == 0 && host.views == hiddenViews)
            #expect(StoragePageBar.bodyUpdates == hiddenBarUpdates)

            await setStorageHostPaused(false, model: model, host: host)
            #expect(ui.selection.id == internalDrive.id)
            #expect(!ui.selection.pickerOpen && ui.selection.focusID == nil && host.rims == mountedRims)
        }
    }

    @MainActor @Test(arguments: [false, true])
    func storagePausedRemovalKeepsTheFallbackFromTheRemovalCommit(removalBeforePause: Bool) async throws {
        try await withStorageHostModel { model in
            let internalDrive = SmartDisk(device: "internal", title: "Internal", status: .verified)
            let original = SmartDisk(device: "/dev/disk7", title: "Original", status: .verified)
            let replacement = SmartDisk(device: original.device, title: "Replacement", status: .verified)
            let survivingDrive = SmartDisk(device: "/dev/disk8", title: "Survivor", status: .verified)
            var failingSurvivor = survivingDrive
            failingSurvivor.status = .mediaErrors
            let removal = [internalDrive, failingSurvivor]
            let after = [internalDrive, replacement, survivingDrive]
            model.applyStorageFixture("smart-many")
            model.reportHost.write(\.smart, [internalDrive, original, survivingDrive])
            let ui = StorageInteraction(router: router(.storage))
            ui.selection.id = original.id
            let host = await Host(StoragePage(model: model, ui: ui, breakpoints: breakpoints))
            defer { host.close() }
            #expect(host.rims > 0)

            if removalBeforePause {
                model.reportHost.write(\.smart, removal)
                #expect(model.homeReport.smart == removal && ui.selection.id == original.id)
            }
            await setStorageHostPaused(true, model: model, host: host)
            #expect(model.isPaused && host.rims == 0 && ui.selection.id == original.id)
            let hiddenViews = host.views
            let hiddenBarUpdates = StoragePageBar.bodyUpdates
            let hiddenSelection = ui.selection

            if !removalBeforePause {
                model.reportHost.write(\.smart, removal)
            }
            await Task.yield()
            await host.settle(0.15)
            #expect(model.homeReport.smart == removal && ui.selection == hiddenSelection)
            #expect(host.rims == 0 && host.views == hiddenViews && StoragePageBar.bodyUpdates == hiddenBarUpdates)

            model.reportHost.write(\.smart, after)
            await Task.yield()
            await host.settle(0.15)
            #expect(model.homeReport.smart == after && ui.selection == hiddenSelection)
            #expect(host.rims == 0 && host.views == hiddenViews && StoragePageBar.bodyUpdates == hiddenBarUpdates)

            await setStorageHostPaused(false, model: model, host: host)
            #expect(ui.selection.id == survivingDrive.id && host.rims > 0)
            #expect(!ui.selection.pickerOpen && ui.selection.focusID == nil)
        }
    }

    @MainActor @Test func storagePausedTopologyKeepsASurvivorAndAppliesTheLastCommit() async throws {
        try await withStorageHostModel { model in
            let internalDrive = SmartDisk(device: "internal", title: "Internal", status: .verified)
            let external = SmartDisk(device: "/dev/disk7", title: "External", status: .verified)
            let before = [internalDrive, external]
            model.applyStorageFixture("smart-many")
            model.reportHost.write(\.smart, before)
            let ui = StorageInteraction(router: router(.storage))
            ui.selection.id = external.id
            let host = await Host(StoragePage(model: model, ui: ui, breakpoints: breakpoints))
            defer { host.close() }

            await setStorageHostPaused(true, model: model, host: host)
            let hiddenViews = host.views
            let hiddenBarUpdates = StoragePageBar.bodyUpdates
            var failingInternal = internalDrive
            failingInternal.status = .mediaErrors
            model.reportHost.write(\.smart, before)
            model.reportHost.write(\.smart, [external, internalDrive])
            model.reportHost.write(\.smart, [external, failingInternal])
            await host.settle(0.15)
            #expect(ui.selection.id == external.id && host.rims == 0 && host.views == hiddenViews)
            #expect(StoragePageBar.bodyUpdates == hiddenBarUpdates)
            await setStorageHostPaused(false, model: model, host: host)
            #expect(ui.selection.id == external.id && host.rims > 0)

            await setStorageHostPaused(true, model: model, host: host)
            model.reportHost.write(\.smart, [])
            #expect(ui.selection.id == external.id)
            await setStorageHostPaused(false, model: model, host: host)
            #expect(ui.selection.id == nil && host.rims > 0)

            await setStorageHostPaused(true, model: model, host: host)
            model.reportHost.write(\.smart, before)
            #expect(ui.selection.id == nil)
            await setStorageHostPaused(false, model: model, host: host)
            #expect(ui.selection.id == internalDrive.id && host.rims > 0)
        }
    }

    @MainActor @Test func storagePickerReservesItsLastRowBelowTheTrigger() async {
        var trigger = CGRect.zero, panel = CGRect.zero, last = CGRect.zero, card = CGRect.zero
        let host = await Host(ScrollViewReader { outer in
            ScrollView {
                Color.clear.frame(height: 700)
                StoragePickerOverlay {
                    StorageCard(title: "SMART") { EmptyView() } content: {
                        HStack {
                            Spacer()
                            Color.clear.frame(width: 123, height: 43)
                                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("picker")) }) { trigger = $0 }
                                .alignmentGuide(.storagePicker) { $0[.bottom] }
                                .alignmentGuide(.storagePickerEdge) { $0[.trailing] }
                        }
                        Text("Tools")
                    }
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("picker")) }) { card = $0 }
                } menu: {
                    ScrollViewReader { inner in
                        ScrollView {
                            VStack {
                                Color.clear.frame(height: 400)
                                Text("Last drive").frame(height: 48).id(8)
                                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("picker")) }) { last = $0 }
                            }
                        }
                        .onAppear { inner.scrollTo(8, anchor: .bottom) }
                    }
                    .frame(width: 370, height: 270)
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("picker")) }) { panel = $0 }
                    .id("menu")
                }
            }
            .frame(width: 664, height: 540)
            .coordinateSpace(.named("picker"))
            .onAppear { outer.scrollTo("menu", anchor: .bottom) }
        })
        defer { host.close() }
        #expect(trigger.height == 43 && panel.height == 270 && last.height == 48)
        #expect(panel.minY == trigger.maxY + 7 && panel.maxX == trigger.maxX)
        #expect(card.maxY < last.minY && panel.contains(last))
        #expect(last.maxY <= 540 && trigger.minY >= 72)
    }

    @MainActor @Test func storagePickerExtendsOnlyShortContent() async throws {
        try await withStorageHostModel { model in
            model.applyStorageFixture("tools-needsbrew")
            var drives = [SmartDisk(device: "internal", title: "Internal", status: .verified)]
            drives += (1...7).map { SmartDisk(device: "/dev/disk\($0)", title: "Disk \($0)", status: .noAccessNoTools) }
            for width: CGFloat in [1050, 800, 621, 620, 619] {
                model.report.smart = drives
                let ui = StorageInteraction(router: router(.storage), presentation: model.storage.presentation)
                var height: CGFloat = 0
                let host = await Host(ScrollViewReader { proxy in
                    ScrollView {
                        StorageSmartCard(model: model, ui: ui, width: width, proxy: proxy)
                            .frame(width: width + 44)
                            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height = $0 }
                    }
                })
                defer { host.close() }
                let short = height
                ui.selection.pickerOpen = true
                await host.settle(0.15)
                #expect(short > 0 && height > short + 36, "The menu extends past the original scroll padding at width \(width)")
                let extended = height
                ui.escape()
                await host.settle(0.1)
                #expect(height == short)
                model.report.smart?[0].health = SmartHealth(temperatureC: 41)
                await host.settle(0.1)
                let tall = height
                ui.selection.pickerOpen = true
                await host.settle(0.15)
                #expect(height == tall && tall > extended)
            }
        }
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}

private extension Host {
    var storageFills: [BarFillLayerView] {
        func collect(_ view: NSView) -> [BarFillLayerView] {
            if let fill = view as? BarFillLayerView, fill.storageStyle { return [fill] }
            return view.subviews.flatMap(collect)
        }
        return window.contentView.map(collect) ?? []
    }

    var storageFillWidths: [CGFloat] {
        storageFills.compactMap { $0.layer?.sublayers?.first?.bounds.width }.sorted()
    }
}

@MainActor @Observable
private final class StorageRailSample {
    var fraction = 0.4
}

private struct StorageRailHost: View {
    let ui: StorageInteraction
    let sample: StorageRailSample

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Color.clear.frame(height: 95)
                StorageRail(fraction: sample.fraction, color: .blue, height: 8)
                    .frame(width: 300)
                Color.clear.frame(height: 900)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: ui.viewport.isEmpty ? 700 : ui.viewport.height)
        .coordinateSpace(.named(StoragePage.space))
        .frame(maxHeight: .infinity, alignment: .top)
        .environment(\.storageFillViewport, ui)
    }
}

extension SerialTests.HiddenContentTests {
    @MainActor @Test func storageRailRemountsAtLatestTargetAtBothViewportEdges() async throws {
        let wasFrozen = VisualFixture.forced
        VisualFixture.forced = false
        defer { VisualFixture.forced = wasFrozen }
        #expect(!DS3Motion.isFrozen)
        let ui = StorageInteraction(router: router(.storage))
        let sample = StorageRailSample()
        #if DEBUG
        var submissions: [String] = []
        BarFillLayerView.storageAnimationSubmitted = { _, _, animation in
            submissions.append(animation.keyPath ?? "")
        }
        defer { BarFillLayerView.storageAnimationSubmitted = nil }
        #endif

        let host = await Host(StorageRailHost(ui: ui, sample: sample))
        defer { host.close() }
        #expect(host.storageFills.isEmpty, "An unmeasured page viewport must wait")
        ui.stickyBottom = 103
        ui.viewport = CGRect(x: 0, y: 0, width: 1150, height: 700)
        await host.settle(0.1)
        #expect(host.storageFills.isEmpty, "Top edge contact has no overlap")
        ui.stickyBottom = 102
        await host.settle(0.1)
        let first = try #require(host.storageFills.only)
        #expect(first.layer?.sublayers?.first?.bounds.width == 120)
        ui.stickyBottom = 72
        await host.settle(0.05)
        #expect(host.storageFills.only === first, "Full overlap retains the partially visible rail")

        sample.fraction = 0.55
        await host.settle(0.05)
        #expect(first.layer?.sublayers?.first?.bounds.width == 165)
        #if DEBUG
        #expect(submissions == ["bounds"])
        submissions.removeAll()
        #endif
        ui.stickyBottom = 103
        await host.settle(0.1)
        #expect(host.storageFills.isEmpty)
        #expect(first.layer?.sublayers?.first?.animationKeys()?.isEmpty ?? true)
        sample.fraction = 0.7
        await host.settle(0.1)
        #expect(host.storageFills.isEmpty)

        ui.stickyBottom = 72
        ui.viewport.size.height = 96
        await host.settle(0.1)
        let second = try #require(host.storageFills.only)
        #expect(second !== first && second.layer?.sublayers?.first?.bounds.width == 210)
        ui.viewport.size.height = 95
        await host.settle(0.1)
        #expect(host.storageFills.isEmpty, "Bottom edge contact has no overlap")
        #if DEBUG
        #expect(submissions.isEmpty)
        #endif
    }

    @MainActor @Test func storageStatusKeepsMatchingCompactFormOnFirstLivePresentation() async throws {
        try await withStorageHostModel { model in
            model.applyStorageFixture("critical")
            let ui = StorageInteraction(router: router(.storage))
            let bar = StoragePageBar(model: model, ui: ui) {}
            let target = try #require(model.storageStatus(selected: nil).target)
            #expect(target == .diskNote)
            ui.recordDiagnosticVisibility(target, readable: true)
            #expect(bar.presented(live: true)?.compact == true)

            ui.suspend(preservingPresentation: true)
            ui.visible.remove(target)
            #expect(bar.presented(live: false)?.compact == true)
            #expect(bar.presented(live: true)?.compact == true, "The matching tag starts compact before fresh geometry")
            ui.recordDiagnosticVisibility(target, readable: true)
            #expect(bar.presented(live: true)?.compact == true)
            ui.recordDiagnosticVisibility(target, readable: false)
            #expect(bar.presented(live: true)?.compact == false)

            ui.recordDiagnosticVisibility(target, readable: true)
            #expect(bar.presented(live: true)?.compact == true)
            ui.suspend(preservingPresentation: true)
            ui.visible.remove(target)
            model.applyStorageFixture("ok")
            #expect(bar.presented(live: false)?.status.target == target)
            let changed = try #require(bar.presented(live: true))
            #expect(changed.status.target == .occupancy && !changed.compact)
            ui.statusTargetChanged(changed.status.target)
            model.applyStorageFixture("critical")
            #expect(bar.presented(live: true)?.compact == false, "The prior target needs a fresh measurement after retargeting")
        }
    }

    #if DEBUG
    @MainActor @Test func storageVisibleInactiveDetachesLiveWorkAndResumesAtPublishedValues() async throws {
        try await withStorageHostModel { model in
            VisualFixture.forced = false
            model.applyStorageFixture("smart-one")
            let ui = StorageInteraction(router: router(.storage), presentation: model.storage.presentation)
            var evaluations = 0
            StorageFoldersCard.testTimelineDate = VisualFixture.referenceDate
            StorageFoldersCard.contentEvaluated = { evaluations += 1 }
            defer {
                StorageFoldersCard.testTimelineDate = nil
                StorageFoldersCard.contentEvaluated = nil
            }
            let host = await Host(InactiveStorageHost(model: model, ui: ui))
            defer { host.close() }
            let liveWidths = host.storageFillWidths
            #expect(!liveWidths.isEmpty && host.rims > 0 && evaluations > 0)

            let visibleWindow = WindowFacts(isPanel: false, isVisible: true, isOnScreen: true)
            model.applyVisibility(windows: [visibleWindow], appActive: false)
            await host.settle(0.15)
            #expect(host.rims == 0 && host.storageFills.isEmpty)
            let inactiveBar = StoragePageBar.bodyUpdates
            let inactiveFolders = evaluations
            var changed = try #require(model.disk)
            changed.avail = 17_000_000_000
            changed.dataUsed = 170_000_000_000
            model.disk = changed
            model.reportHost.write(\.smart, VisualFixture.storageDrives("smart-failing"))
            await host.settle(0.15)
            #expect(StoragePageBar.bodyUpdates == inactiveBar && evaluations == inactiveFolders)
            #expect(host.rims == 0 && host.storageFills.isEmpty)

            model.applyVisibility(windows: [visibleWindow], appActive: true)
            await host.settle(0.15)
            #expect(StoragePageBar.bodyUpdates > inactiveBar && evaluations > inactiveFolders)
            #expect(host.rims > 0 && !host.storageFills.isEmpty)
            #expect(host.storageFillWidths != liveWidths)
        }
    }

    @MainActor @Test func storageLiveFoldersSkipSmartReportsAndResumeWithoutRedundantLayerSubmissions() async throws {
        try await withStorageHostModel { model in
            VisualFixture.forced = false
            #expect(!DS3Motion.isFrozen)
            model.applyStorageFixture("smart-one")
            let ui = StorageInteraction(router: router(.storage), presentation: model.storage.presentation)
            ui.stickyBottom = 72
            ui.viewport = CGRect(x: 0, y: 0, width: 1150, height: 700)
            var evaluations = 0
            var submissions: [(key: String, duration: TimeInterval)] = []
            // Keep the timeline mounted while omitting wall-clock minute ticks.
            StorageFoldersCard.testTimelineDate = VisualFixture.referenceDate
            StorageFoldersCard.contentEvaluated = { evaluations += 1 }
            BarFillLayerView.storageAnimationSubmitted = { _, _, animation in
                submissions.append((animation.keyPath ?? "", animation.duration))
            }
            defer {
                StorageFoldersCard.testTimelineDate = nil
                StorageFoldersCard.contentEvaluated = nil
                BarFillLayerView.storageAnimationSubmitted = nil
            }

            let host = await Host(ScrollView {
                TrashCardsHost(model: model, ui: ui)
                    .padding(.top, 88)
                    .environment(\.storageFillViewport, ui)
            }.coordinateSpace(.named(StoragePage.space)))
            defer { host.close() }
            #expect(host.storageFills.count > 3 && evaluations > 0)
            #expect(submissions.isEmpty, "Initial mount submits no rail animations")

            let oldEvaluations = evaluations
            var drives = try #require(model.report.smart)
            drives[0].health?.spareThreshold = nil
            model.reportHost.write(\.smart, drives)
            await host.settle(0.1)
            #expect(evaluations == oldEvaluations, "A SMART-only commit skips the Folders minute content")
            #expect(submissions.isEmpty)

            let smartHost = await Host(StorageSmartCard(model: model, ui: ui, width: 1050, proxy: nil))
            defer { smartHost.close() }
            #expect(submissions.isEmpty)
            let spare = try #require(smartHost.storageFills.first { view in
                guard let layer = view.layer?.sublayers?.only else { return false }
                return layer.bounds.width == view.bounds.width
            })
            let spareLayer = try #require(spare.layer?.sublayers?.only)
            let spareColor = spareLayer.backgroundColor
            let spareWidth = spareLayer.bounds.width
            drives[0].health?.spareThreshold = 99
            model.reportHost.write(\.smart, drives)
            await smartHost.settle(0.1)
            #expect(evaluations == oldEvaluations)
            #expect(spareLayer.backgroundColor != spareColor && spareLayer.bounds.width == spareWidth)
            #expect(submissions.count == 1 && submissions.first?.key == "backgroundColor")
            #expect(submissions.first?.duration == 0.12)
            submissions.removeAll()

            let disk = try #require(model.disk)
            var sample = disk
            // Keep the narrow Other rail unchanged so its radius stays constant.
            sample.dataUsed = 140_000_000_000
            sample.sysUsed = 38_000_000_000
            model.disk = sample
            await host.settle(0.1)
            #expect(!submissions.isEmpty && submissions.allSatisfy { $0.key == "bounds" && $0.duration == 0.45 })
            submissions.removeAll()

            let beforeFolders = evaluations
            var folders = try #require(model.storage.folderSizes)
            let documents = try #require(folders.homeDirs.firstIndex { $0.path.hasSuffix("/Documents") })
            folders.homeDirs[documents].bytes += 2_000_000_000
            model.storage.applyStorageActions(StorageTrashActions(count: { $0(0) }, empty: { _ in }),
                                             count: { folders }, install: {})
            model.storage.refreshNow()
            let count = try #require(model.storage.sizeCountTask)
            await count.value
            #expect(model.report.homeDirs == folders.homeDirs)
            await host.settle(0.1)
            #expect(evaluations > beforeFolders, "A real Folders update reaches the minute content")
            #expect(submissions.contains { $0.key == "bounds" && $0.duration == 0.45 })
            submissions.removeAll()

            let afterFolders = evaluations
            var unrelatedSmart = try #require(model.report.smart)
            #expect(unrelatedSmart[0].health?.availableSpare == 100 && unrelatedSmart[0].health?.spareThreshold == 99)
            unrelatedSmart[0].health?.spareThreshold = 97
            model.reportHost.write(\.smart, unrelatedSmart)
            await smartHost.settle(0.1)
            #expect(evaluations == afterFolders, "A SMART-only commit skips Folders after a count")
            #expect(submissions.isEmpty, "A threshold change with the same semantic color submits no rail animations")
            submissions.removeAll()

            let updatedWidths = host.storageFillWidths
            await setStorageHostPaused(true, model: model, host: host)
            #expect(host.storageFills.isEmpty)
            await setStorageHostPaused(false, model: model, host: host)
            #expect(host.storageFillWidths == updatedWidths)
            #expect(submissions.isEmpty, "Unchanged resume submits no rail animations")

            await setStorageHostPaused(true, model: model, host: host)
            let whileHidden = evaluations
            model.disk = disk
            await host.settle(0.1)
            #expect(host.storageFills.isEmpty && evaluations == whileHidden && submissions.isEmpty)
            await setStorageHostPaused(false, model: model, host: host)
            let resumed = host.storageFillWidths
            #expect(resumed.count == updatedWidths.count && resumed != updatedWidths)
            #expect(submissions.isEmpty, "Changed hidden data mounts at its latest target without replay")
        }
    }
    #endif
}

@MainActor @Observable
private final class MarkerSamples {
    var fraction = 0.93
    var mounts: [Double] = []
    var removals = 0
    var glides = 0
}

private struct MarkerHost: View {
    let ui: StorageInteraction
    let samples: MarkerSamples
    var body: some View {
        let fraction = samples.fraction
        StorageMarkerSlot(ui: ui, fraction: fraction, moves: true) {
            Color.clear.offset(x: fraction * 300)
                .transaction { if $0.animation != nil { samples.glides += 1 } }
                .onAppear { samples.mounts.append(fraction) }
                .onDisappear { samples.removals += 1 }
        }
        .frame(width: 300, height: 15)
        .frame(width: 1150, height: 700, alignment: .topLeading)
        .coordinateSpace(.named(StoragePage.space))
    }
}

extension SerialTests.HiddenContentTests {
    @MainActor @Test func storageMarkerUnmountsDuringAGlideAndResumesAtCurrentFraction() async {
        let ui = StorageInteraction(router: router(.storage))
        ui.viewport = CGRect(x: 0, y: 0, width: 1150, height: 700)
        let samples = MarkerSamples()
        let host = await Host(MarkerHost(ui: ui, samples: samples))
        defer { host.close() }
        #expect(samples.mounts == [0.93])
        samples.fraction = 0.975
        await host.settle(0.05)
        #expect(samples.glides > 0)
        ui.stickyBottom = 15
        await host.settle(0.05)
        #expect(samples.removals == 1)
        let prior = samples.glides
        samples.fraction = 0.95
        await host.settle(0.1)
        #expect(samples.glides == prior)
        ui.stickyBottom = 14
        await host.settle(0.1)
        #expect(samples.mounts == [0.93, 0.95] && samples.glides == prior)
        samples.fraction = 0.94
        await host.settle(0.05)
        #expect(samples.glides > prior)
        ui.viewport.origin.y = 16
        await host.settle(0.1)
        #expect(samples.removals == 2)
    }
}
