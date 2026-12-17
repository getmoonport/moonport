// Tests/MoonportTests/NavigationTests.swift
// REDESIGN-FOUNDATION: router and destination rules. Each test makes its own router.
import Foundation
import SwiftUI
import Testing
@testable import Moonport

@MainActor
struct NavigationTests {
    @Test func destinationNormalization() {
        #expect(Destination(.cpu, focus: .tm).focus == nil, "foreign focus dropped")
        #expect(Destination(.cpu, focus: .procs).focus == .procs, "cpu has procs")
        #expect(Destination(.memory, focus: .procs).focus == .procs, "memory has procs")
        #expect(Destination(.storage, focus: .folders, foldersSegment: .system).foldersSegment == .system, "storage keeps segment")
        #expect(Destination(.cpu, foldersSegment: .home).foldersSegment == nil, "segment dropped off storage")
        #expect(Destination(.history, historyMetric: .battery).historyMetric == .battery, "history keeps metric")
        #expect(Destination(.battery, historyMetric: .battery).historyMetric == nil, "metric dropped off history")
        #expect(Destination.home == Destination(.home), "home constant")
        #expect(Destination(.home, focus: .cpu).focus == nil, "home has no cards")
    }

    @Test func routerDefaults() {
        let r = NavigationRouter()
        #expect(r.mode == .mac, "mode mac")
        #expect(!r.isReportShown, "report hidden")
        #expect(r.destination == .home, "home")
        #expect(r.navigationSerial == 0, "serial 0")
        #expect(!r.canGoBack, "no back on home")
    }

    @Test func socRestorationConsumesOnlyTheCurrentLinkOnce() {
        let router = NavigationRouter()
        router.navigate(to: Destination(.cpu, focus: .procs))
        let restoration = router.socRouteRestoration
        #expect(restoration.consumeFocus(in: router.destination, serial: router.navigationSerial) == .procs)
        restoration.appeared = true
        restoration.scrollY = 180
        router.isReportShown = true
        router.isReportShown = false
        #expect(restoration.pendingFocus(in: router.destination, serial: router.navigationSerial) == nil)
        #expect(restoration.scrollY == 180)

        router.isReportShown = true
        router.navigate(to: Destination(.cpu, focus: .cpu))
        #expect(router.socRouteRestoration === restoration)
        #expect(restoration.consumeFocus(in: router.destination, serial: router.navigationSerial) == .cpu)
        router.navigate(to: Destination(.cpu, focus: .cpu))
        #expect(restoration.consumeFocus(in: router.destination, serial: router.navigationSerial) == .cpu)
        #expect(restoration.consumeFocus(in: router.destination, serial: router.navigationSerial) == nil)
    }

    @Test func navigateShowsThisMacPage() {
        let r = NavigationRouter()
        r.mode = .iphone
        r.isReportShown = true
        r.navigate(to: Destination(.backups, focus: .claude))
        #expect(r.mode == .mac, "mode reset to mac")
        #expect(!r.isReportShown, "report closed")
        #expect(r.destination.page == .backups, "page")
        #expect(r.destination.focus == .claude, "focus")
        #expect(r.navigationSerial == 1, "serial 1")
        #expect(r.canGoBack, "can go back")
        r.navigate(to: Destination(.backups, focus: .claude))
        #expect(r.navigationSerial == 2, "repeat increments serial")
    }

    @Test func back() {
        let r = NavigationRouter()
        #expect(r.back() == false, "back on home is false")
        #expect(r.navigationSerial == 0, "serial unchanged")
        r.navigate(to: Destination(.storage))
        #expect(r.back() == true, "back from storage")
        #expect(r.destination == .home, "home after back")
        #expect(r.navigationSerial == 2, "serial 2")
        #expect(!r.canGoBack, "no back on home")
    }

    @Test func reportBack() {
        let r = NavigationRouter()
        r.isReportShown = true
        #expect(r.canGoBack, "report on Home can go back")
        #expect(r.back() == true, "back closes the report")
        #expect(!r.isReportShown, "report hidden")
        #expect(r.destination == .home, "still home")
        #expect(!r.canGoBack, "nothing left to go back to")
        r.navigate(to: Destination(.storage))
        r.isReportShown = true
        #expect(r.back() == true, "back closes the report over a page")
        #expect(!r.isReportShown, "report hidden over storage")
        #expect(r.destination.page == .storage, "the page underneath stays")
        #expect(r.back() == true, "second back leaves the page")
        #expect(r.destination == .home, "home after the second back")
    }

    @Test func inlineConfirmFlagResetsOnNavigate() {
        let r = NavigationRouter()
        #expect(!r.isInlineConfirmOpen, "closed by default")
        r.isInlineConfirmOpen = true
        r.navigate(to: .home)
        #expect(!r.isInlineConfirmOpen, "navigate(to:) closes it")
    }

    @Test(arguments: [SocHomeReturn.Origin.now, .sections])
    func socHomeReturnIsConsumedForItsNavigationSerial(origin: SocHomeReturn.Origin) {
        let r = NavigationRouter()
        r.homeScrollY = 182
        r.openSocFromHome(origin, keyboard: origin == .sections)
        #expect(r.destination == Destination(.cpu, focus: .cpu))
        r.isReportShown = true
        #expect(r.keyboardBack(escape: true) && r.destination.page == .cpu)
        #expect(r.keyboardBack(escape: false) && r.destination == .home)
        #expect(r.consumeSocHomeReturn(serial: r.navigationSerial - 1) == nil)
        #expect(r.consumeSocHomeReturn(serial: r.navigationSerial) ==
                SocHomeReturn(origin: origin, scrollY: 182, keyboard: origin == .sections))
        #expect(r.consumeSocHomeReturn(serial: r.navigationSerial) == nil)
    }

    @Test func repeatedDeepLinkRetiresOriginAndLocalEscapePrecedesBack() {
        let r = NavigationRouter()
        r.openSocFromHome(.now, keyboard: false)
        r.navigate(to: Destination(.cpu, focus: .procs))
        r.isInlineConfirmOpen = true
        r.socEscape = { r.isInlineConfirmOpen = false; return true }
        let saved = r.socRouteRestoration
        r.navigate(to: Destination(.cpu, focus: .procs))
        #expect(r.isInlineConfirmOpen && r.socRouteRestoration === saved)
        #expect(!r.keyboardBack(escape: false) && r.destination.focus == .procs)
        #expect(r.keyboardBack(escape: true) && r.destination.focus == .procs)
        r.socEscape = nil
        #expect(r.keyboardBack(escape: true) && r.destination == .home)
        #expect(r.consumeSocHomeReturn(serial: r.navigationSerial) == nil)
    }

    @Test func hidingSocPreservesOnlyTheWindowRouteValues() {
        let r = NavigationRouter()
        r.navigate(to: Destination(.cpu))
        let saved = r.socRouteRestoration
        saved.scrollY = 187
        saved.metric = .mem
        saved.coresExpanded = true
        r.isReportShown = true
        #expect(r.keyboardBack(escape: true))
        #expect(r.socRouteRestoration === saved && saved.scrollY == 187)
        r.mode = .iphone
        r.mode = .mac
        #expect(r.socRouteRestoration.metric == .mem && r.socRouteRestoration.coresExpanded == true)
        #expect(r.back() && r.socRouteRestoration !== saved)
    }

    @Test func socScrollRestoreKeepsItsTargetAcrossIntermediateLimits() {
        var restore = SocScrollRestore(target: 940)
        let initial = restore.update(y: 0, limit: 490, settled: false)
        #expect(initial == 490)
        let firstLanding = restore.update(y: 490, limit: 490, settled: false)
        #expect(firstLanding == nil)
        #expect(restore.target == 940)
        let intermediate = restore.update(y: 490, limit: 810, settled: false)
        #expect(intermediate == 810)
        let final = restore.update(y: 810, limit: 980, settled: true)
        #expect(final == 940)
        let finalLanding = restore.update(y: 940, limit: 980, settled: true)
        #expect(finalLanding == nil)
        #expect(restore.target == nil)

        restore = SocScrollRestore(target: 940)
        let partial = restore.update(y: 0, limit: 810, settled: false)
        #expect(partial == 810)
        restore.cancel()
        let cancelled = restore.update(y: 300, limit: 980, settled: true)
        #expect(cancelled == nil, "a deliberate scroll or link supersedes restoration")
    }

    @Test func socScrollRestoreConsumesAnUnreachableTargetWhenTheLimitSettles() {
        var restore = SocScrollRestore(target: 940)
        let command = restore.update(y: 0, limit: 810, settled: false)
        #expect(command == 810)
        let landing = restore.update(y: 810, limit: 810, settled: false)
        #expect(landing == nil && restore.target == 940)
        let settlement = restore.update(y: 810, limit: 810, settled: true)
        #expect(settlement == nil && restore.target == nil)
        let expanded = restore.update(y: 810, limit: 980, settled: true)
        #expect(expanded == nil)
    }

    @Test func socWarningFocusConsumesOnlyTheMountedCurrentWarning() {
        let since = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let next = since.addingTimeInterval(120)
        var focus = SocWarningFocus()

        focus.activate(serial: 1, since: since)
        let absent = focus.take(serial: 1, since: since, revealed: nil, visible: true)
        #expect(!absent)
        #expect(focus.request != nil, "an obscured or absent note leaves the request pending")
        let wrongNote = focus.take(serial: 1, since: since, revealed: next, visible: true)
        #expect(!wrongNote)
        let mounted = focus.take(serial: 1, since: since, revealed: since, visible: true)
        #expect(mounted)
        let duplicate = focus.take(serial: 1, since: since, revealed: since, visible: true)
        #expect(!duplicate)

        let obsoleted: [(Int, Date?, Bool)] = [(2, since, true), (1, next, true), (1, nil, true), (1, since, false)]
        for (serial, warning, visible) in obsoleted {
            focus.activate(serial: 1, since: since)
            let obsolete = focus.take(serial: serial, since: warning, revealed: since, visible: visible)
            #expect(!obsolete)
            #expect(focus.request == nil)
        }
        focus.activate(serial: 1, since: since)
        focus.cancel()
        let cancelled = focus.take(serial: 1, since: since, revealed: since, visible: true)
        #expect(!cancelled)
    }

    @Test func cardMap() {
        for c in CardID.allCases {
            #expect(Page.allCases.contains { $0.cards.contains(c) }, "card \(c) is on a page")
        }
        #expect(Page.home.cards.isEmpty, "home has no cards")
        let procsPages = Page.allCases.filter { $0.cards.contains(.procs) }
        #expect(procsPages == [.cpu, .memory], "procs on cpu and memory")
        for c in CardID.allCases where c != .procs {
            #expect(Page.allCases.filter { $0.cards.contains(c) }.count == 1, "card \(c) on exactly one page")
        }
        #expect(Page.allCases.map(\.cards.count).reduce(0, +) == 21, "21 page-card slots")
        #expect(CardID.allCases.count == 20, "20 card ids")
        #expect(Page.allCases.count == 9, "9 pages")
    }
}

extension NavigationTests {
    @Test func storageStatusRequiresMatchingHalfVisibleDiagnostic() {
        let viewport = CGRect(x: 0, y: 0, width: 600, height: 500)
        for percent in [49, 50, 51] {
            for y in [72 + percent - 100, 500 - percent] {
                let frame = CGRect(x: 0, y: y, width: 100, height: 100)
                #expect(StorageVisibility.readable(frame, viewport: viewport, stickyBottom: 72) == (percent >= 50))
            }
        }
        #expect(!StorageVisibility.readable(.zero, viewport: viewport, stickyBottom: 72))
        let drive = StorageStatus.Target.drive("internal", .failure)
        #expect(StorageVisibility.compact(drive, visible: [drive]))
        #expect(!StorageVisibility.compact(nil, visible: [drive]))
        #expect(!StorageVisibility.compact(drive, visible: [.occupancy, .drive("internal", .wear)]))
        #expect(!StorageVisibility.compact(drive, visible: [drive], focused: true))
        #expect(!StorageVisibility.compact(drive, visible: [drive], hovering: true))
        #expect(!StorageVisibility.compact(drive, visible: [drive], increased: true))
    }

    @Test func storageJumpWaitsForClearanceOrAReadableRangeClamp() {
        let viewport = CGRect(x: 0, y: 0, width: 1100, height: 700)
        func landing(_ y: CGFloat, offset: CGFloat, clearance: CGFloat = 12) -> Bool {
            StorageJumpLanding(focusFrame: CGRect(x: 28, y: y, width: 800, height: 56), anchorTop: y,
                               viewport: viewport, stickyBottom: 72, clearance: clearance,
                               scroll: .init(offset: offset, minimum: 0, maximum: 500)).hasLanded
        }
        #expect(!landing(-200, offset: 500))
        #expect(!landing(310, offset: 88))
        #expect(landing(84, offset: 150))
        #expect(landing(78, offset: 0))
        #expect(landing(112, offset: 500))
        #expect(!landing(698, offset: 500))
        #expect(landing(72, offset: 42, clearance: 0))
        let displaced = StorageJumpLanding(focusFrame: CGRect(x: 28, y: -40, width: 800, height: 56),
                                           anchorTop: -40, viewport: viewport, stickyBottom: 72, clearance: 12,
                                           scroll: .init(offset: 300, minimum: -88, maximum: 500))
        #expect(displaced.scrollY == 264)
    }

    @Test func storageJumpRequestsBothFocusChannelsOnlyForTheMatchingDiagnostic() throws {
        let (defaults, name) = makeIsolatedDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { removeIsolatedDefaults(defaults, name); try? FileManager.default.removeItem(at: dir) }
        let model = AppModel(dataDirectory: dir, settings: AppSettings(defaults: defaults))
        let router = NavigationRouter()
        router.navigate(to: Destination(.storage))
        let ui = StorageInteraction(router: router)
        var keyboard = 0, accessibility = 0
        func finish(_ request: StorageJump, at target: StorageStatus.Target, y: CGFloat = 84) {
            let landing = StorageJumpLanding(focusFrame: CGRect(x: 10, y: y, width: 100, height: 50),
                anchorTop: target == .diskTop ? 72 : y, viewport: CGRect(x: 0, y: 0, width: 1100, height: 700),
                stickyBottom: 72, clearance: target == .diskTop ? 0 : 12, scroll: .init(offset: 150, minimum: 0, maximum: 500))
            ui.finishJump(request, at: target, landing: landing, model: model, keyboard: { keyboard += 1 },
                          accessibility: { accessibility += 1 })
        }
        for state in ["ok", "low", "critical", "smart-wear", "smart-failing"] {
            model.applyStorageFixture(state)
            ui.activate(model)
            let request = try #require(ui.jump)
            if state == "ok" {
                #expect(request.target == .diskTop)
                #expect(model.storageStatus(selected: ui.selection.id).target == .occupancy)
            }
            ui.viewportCards.remove(request.target.card)
            finish(request, at: request.target, y: -100)
            #expect(ui.jump == request && !ui.viewportCards.contains(request.target.card))
            #expect(ui.takeScrollCommand(request, y: 150, model: model))
            #expect(!ui.takeScrollCommand(request, y: 150, model: model))
            finish(request, at: request.target)
            #expect(ui.viewportCards.contains(request.target.card))
            #expect(ui.jump == nil)
            finish(request, at: request.target)
        }
        #expect(keyboard == 5 && accessibility == 5)
        ui.activate(model)
        let failing = try #require(ui.jump)
        finish(failing, at: .occupancy)
        model.reportHost.write(\.smart, [])
        finish(failing, at: failing.target)
        ui.activate(model)
        let normal = try #require(ui.jump)
        model.disk?.avail = 0
        finish(normal, at: normal.target)
        ui.activate(model)
        let superseded = try #require(ui.jump)
        ui.activate(model)
        finish(superseded, at: superseded.target)
        let last = try #require(ui.jump)
        _ = router.back()
        finish(last, at: last.target)
        #expect(keyboard == 5 && accessibility == 5)
    }

    @Test func storageJumpRetargetsAfterTheFoldersCardChangesHeight() throws {
        let (defaults, name) = makeIsolatedDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { removeIsolatedDefaults(defaults, name); try? FileManager.default.removeItem(at: dir) }
        let model = AppModel(dataDirectory: dir, settings: AppSettings(defaults: defaults))
        model.applyStorageFixture("smart-failing")
        let router = NavigationRouter()
        router.navigate(to: Destination(.storage))
        let ui = StorageInteraction(router: router)
        ui.viewportCards.remove(.smart)
        ui.activate(model)
        let request = try #require(ui.jump)
        #expect(request.target.card == .smart)

        func reading(y: CGFloat, offset: CGFloat) -> StorageJumpLanding {
            StorageJumpLanding(focusFrame: CGRect(x: 28, y: y, width: 800, height: 56), anchorTop: y,
                viewport: CGRect(x: 0, y: 0, width: 1100, height: 700),
                stickyBottom: 72, clearance: 12, scroll: .init(offset: offset, minimum: -88, maximum: 1000))
        }
        let first = reading(y: 440, offset: 280)
        #expect(ui.pendingScrollY(request, landing: first) == 724)
        #expect(ui.takeScrollCommand(request, y: first.scrollY, model: model))
        let scrolling = reading(y: 140, offset: 580)
        #expect(scrolling.scrollY == first.scrollY)
        #expect(!ui.takeScrollCommand(request, y: scrolling.scrollY, model: model))

        // Folders grows by 90 points before the first command lands. The SMART
        // note is readable at that offset, but its clearance is still wrong.
        let relocated = reading(y: 174, offset: 636)
        #expect(ui.pendingScrollY(request, landing: relocated) == 814)
        #expect(!relocated.hasLanded)
        var keyboard = 0, accessibility = 0
        func finish(_ request: StorageJump, _ landing: StorageJumpLanding) {
            ui.finishJump(request, at: request.target, landing: landing, model: model,
                          keyboard: { keyboard += 1 }, accessibility: { accessibility += 1 })
        }
        finish(request, relocated)
        #expect(ui.jump == request && keyboard == 0 && accessibility == 0)
        #expect(ui.takeScrollCommand(request, y: relocated.scrollY, model: model))
        #expect(!ui.takeScrollCommand(request, y: relocated.scrollY, model: model))
        finish(request, reading(y: 84, offset: 726))
        #expect(ui.jump == nil && keyboard == 1 && accessibility == 1)
        #expect(ui.viewportCards.contains(.smart))

        ui.viewportCards.remove(.smart)
        ui.activate(model)
        let fractional = try #require(ui.jump)
        let fractionalStart = reading(y: 440.4, offset: 280)
        let firstY = try #require(ui.pendingScrollY(fractional, landing: fractionalStart))
        #expect(abs(firstY - 724.4) < 0.0001)
        #expect(ui.takeScrollCommand(fractional, y: firstY, model: model))
        #expect(!ui.takeScrollCommand(fractional, y: firstY, model: model))

        // The settled note is 1.2 points outside its clearance.
        // Its corrected command differs by only 0.8 points.
        let settledMiss = reading(y: 85.2, offset: 636)
        finish(fractional, settledMiss)
        #expect(ui.jump == fractional && keyboard == 1 && accessibility == 1)
        let correctedY = try #require(ui.pendingScrollY(fractional, landing: settledMiss))
        #expect(abs(correctedY - 725.2) < 0.0001)
        #expect(ui.takeScrollCommand(fractional, y: correctedY, model: model))
        #expect(!ui.takeScrollCommand(fractional, y: correctedY, model: model))
        finish(fractional, reading(y: 84, offset: 637.2))
        #expect(ui.jump == nil && keyboard == 2 && accessibility == 2)
        #expect(ui.viewportCards.contains(.smart))

        ui.viewportCards.remove(.smart)
        ui.activate(model)
        let interrupted = try #require(ui.jump)
        #expect(ui.takeScrollCommand(interrupted, y: first.scrollY, model: model))
        ui.scrollPhaseChanged(.animating)
        #expect(ui.jump == interrupted)
        ui.scrollPhaseChanged(.interacting)
        #expect(ui.jump == nil && !ui.viewportCards.contains(.smart))
        #expect(!ui.takeScrollCommand(interrupted, y: relocated.scrollY, model: model))

        ui.activate(model)
        let unreachable = try #require(ui.jump)
        let atStart = reading(y: 1100, offset: 280)
        let clampedY = try #require(ui.pendingScrollY(unreachable, landing: atStart))
        #expect(clampedY == 1088)
        #expect(ui.takeScrollCommand(unreachable, y: clampedY, model: model))
        let atEnd = reading(y: 380, offset: 1000)
        #expect(atEnd.hasLanded)
        let belowViewport = reading(y: 680, offset: 1000)
        #expect(!belowViewport.hasLanded)
        #expect(ui.pendingScrollY(unreachable, landing: belowViewport) == nil)
        #expect(ui.jump == nil && !ui.viewportCards.contains(.smart))
    }

    @Test func storageNavigationRevalidatesRouteSeverityAndIdentity() {
        let router = NavigationRouter()
        for card in [CardID.disk, .smart, .folders] {
            router.navigate(to: Destination(.storage, focus: card, foldersSegment: .system))
            #expect(router.destination.focus == card && router.destination.foldersSegment == .system)
        }
        let disk = StorageDisk(DiskInfo(size: 100, avail: 40, dataUsed: nil, sysUsed: nil), lowPercent: 20)
        let drives = StorageInventory(VisualFixture.storageDrives("smart-mixed"), smartctlPresent: true)
        let status = StorageStatus(disk: disk, inventory: drives, selected: "internal")
        let request = StorageJump(route: router.navigationSerial, target: .drive("/dev/disk4", .failure), kind: .driveFailing)
        #expect(request.matches(status, route: router.navigationSerial, active: true))
        #expect(!request.matches(status, route: router.navigationSerial, active: false))
        let second = StorageStatus(disk: disk, inventory: drives, selected: "/dev/disk7")
        #expect(!request.matches(second, route: router.navigationSerial, active: true))
        let removed = StorageStatus(disk: disk, inventory: StorageInventory([], smartctlPresent: true), selected: nil)
        #expect(!request.matches(removed, route: router.navigationSerial, active: true))
        #expect(!StorageJump(route: router.navigationSerial, target: .occupancy, kind: .lowSpace)
            .matches(removed, route: router.navigationSerial, active: true))
        _ = router.back()
        router.navigate(to: Destination(.storage))
        #expect(!request.matches(status, route: router.navigationSerial, active: true))
    }
}
