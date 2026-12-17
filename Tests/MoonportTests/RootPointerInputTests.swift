import AppKit
import SwiftUI
import Testing
@testable import Moonport

extension SerialTests {
    @Suite struct RootPointerInputTests {
        @MainActor @Observable final class Scenario {
            let tracker = DS3PointerTracker()
            let router = NavigationRouter()
            var notice = false
            var viewport: MacViewport? = nil
            var facts = DS3PointerFacts(active: true, visible: true, minimized: false, exposed: true, key: true)
            var mounted: [UUID] = []
        }

        @MainActor struct Root: View {
            let scenario: Scenario
            let phone: IPhoneModel?
            @State private var identity = UUID()

            var body: some View {
                ZStack {
                    if scenario.router.mode == .mac {
                        HStack(spacing: 0) { Color.blue; Color.green }
                            .overlay { DS3Rim(cornerRadius: 18) }
                    } else if let phone {
                        IPhoneModeView(model: phone)
                    }
                }
                .onAppear { scenario.mounted.append(identity) }
                .frame(width: 1150, height: 700)
                .modifier(MainWindowPointerInput(tracker: scenario.tracker, router: scenario.router,
                    notice: Binding(get: { scenario.notice }, set: { scenario.notice = $0 }),
                    viewport: Binding(get: { scenario.viewport }, set: { scenario.viewport = $0 }),
                    facts: { _ in scenario.facts }))
            }
        }

        @MainActor private func window(style: NSWindow.StyleMask = .borderless) -> NSWindow {
            _ = NSApplication.shared
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1150, height: 700), styleMask: style,
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            return window
        }

        @MainActor private func move(_ source: DS3PointerInputView, in window: NSWindow, to point: CGPoint) throws {
            let event = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: source.convert(point, to: nil),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 0, pressure: 0))
            source.mouseMoved(with: event)
        }

        @MainActor private func expectStopped(_ tracker: DS3PointerTracker, _ source: DS3PointerInputView, aims: UInt64,
                                              sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(tracker.session == nil && tracker.source == nil && source.area == nil, sourceLocation: sourceLocation)
            #expect(source.trackingAreas.count == 0, sourceLocation: sourceLocation)
            #expect(!tracker.hasMonitor && tracker.registeredCount == 0 && tracker.location == nil, sourceLocation: sourceLocation)
            #expect(tracker.pending == nil && !tracker.hasSettle && !tracker.scrolling, sourceLocation: sourceLocation)
            #expect(tracker.aims == aims, sourceLocation: sourceLocation)
        }

        @MainActor @Test func windowOwnsHoverAndSettle() async throws {
            let scenario = Scenario()
            scenario.router.navigate(to: Destination(.memory))
            let tracker = scenario.tracker
            let owner = window()
            let other = window()
            let hosting = NSHostingView(rootView: Root(scenario: scenario, phone: nil))
            hosting.frame = NSRect(x: 0, y: 0, width: 1150, height: 700)
            owner.contentView = hosting
            defer {
                owner.contentView = nil
                other.contentView = nil
                owner.close()
                other.close()
            }
            @MainActor func drain() async throws {
                hosting.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .seconds(2 * DS3Motion.rimScrollSettle))
                hosting.layoutSubtreeIfNeeded()
            }
            func post(_ name: Notification.Name, _ object: AnyObject) {
                NotificationCenter.default.post(name: name, object: object)
            }

            try await drain()
            let source = try #require(tracker.source)
            let identity = try #require(scenario.mounted.first)
            let originalSession = try #require(tracker.session)
            let area = try #require(source.area)
            #expect(source.window === owner && source.trackingAreas.filter { $0 === area }.count == 1)
            #expect(source.trackingAreas.count == 1)
            #expect(tracker.installs == 1 && tracker.hasMonitor && tracker.registeredCount == 1)

            let first = CGPoint(x: 100, y: 125)
            let second = CGPoint(x: 220, y: 240)
            let initialAims = tracker.aims
            try move(source, in: owner, to: first)
            #expect(tracker.location == first && tracker.aims == initialAims + 1)
            try move(source, in: owner, to: first)
            #expect(tracker.aims == initialAims + 1)

            tracker.scrolled(in: nil, session: originalSession)
            tracker.scrolled(in: other, session: originalSession)
            #expect(tracker.pending == nil && !tracker.hasSettle && !tracker.scrolling)
            tracker.scrolled(in: owner, session: originalSession)
            let firstJob = try #require(tracker.pending)
            #expect(tracker.hasSettle && tracker.scrolling)
            tracker.scrolled(in: owner, session: originalSession)
            let replacement = try #require(tracker.pending)
            #expect(replacement != firstJob)
            tracker.scrollEnded(firstJob)
            tracker.scrolled(in: other, session: originalSession)
            #expect(tracker.pending == replacement && tracker.hasSettle && tracker.scrolling)
            try move(source, in: owner, to: second)
            #expect(tracker.location == second && tracker.aims == initialAims + 1)
            try await drain()
            #expect(tracker.aims == initialAims + 2 && !tracker.scrolling && tracker.pending == nil && !tracker.hasSettle)

            let goodFacts = scenario.facts
            let occlusion = NSWindow.didChangeOcclusionStateNotification
            let keyLoss = NSWindow.didResignKeyNotification
            let keyGain = NSWindow.didBecomeKeyNotification
            let transitions: [(Notification.Name, Notification.Name, AnyObject)] = [
                (keyLoss, keyGain, owner),
                (NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification, owner),
                (NSApplication.didResignActiveNotification, NSApplication.didBecomeActiveNotification, NSApplication.shared),
                (occlusion, occlusion, owner)
            ]
            for (loss, gain, object) in transitions {
                let session = try #require(tracker.session)
                tracker.scrolled(in: owner, session: session)
                let job = try #require(tracker.pending)
                let aims = tracker.aims
                let installs = tracker.installs
                if loss == keyLoss {
                    let ownerArea = try #require(source.area)
                    post(loss, other)
                    #expect(tracker.source === source && source.area != nil && tracker.hasMonitor && tracker.pending == job)
                    #expect(source.trackingAreas.count == 1 && source.trackingAreas.first === ownerArea && source.area === ownerArea)
                }
                if loss == occlusion {
                    scenario.facts = DS3PointerFacts(active: true, visible: true, minimized: false, exposed: false, key: true)
                }
                post(loss, object)
                expectStopped(tracker, source, aims: aims)
                post(loss, object)
                tracker.scrollEnded(job)
                tracker.scrolled(in: owner, session: session)
                try await drain()
                expectStopped(tracker, source, aims: aims)
                #expect(tracker.installs == installs)
                scenario.facts = goodFacts
                post(gain, object)
                post(gain, object)
                try await drain()
                #expect(tracker.source === source && source.area != nil && tracker.hasMonitor && tracker.registeredCount == 1)
                #expect(source.trackingAreas.count == 1 && source.trackingAreas.first === source.area)
                #expect(tracker.installs == installs + 1 && tracker.location == nil)
                let restoredAims = tracker.aims
                try move(source, in: owner, to: first)
                #expect(tracker.location == first && tracker.aims == restoredAims + 1)
            }

            let beforeRapid = try #require(tracker.session)
            tracker.scrolled(in: owner, session: beforeRapid)
            let oldJob = try #require(tracker.pending)
            let rapidAims = tracker.aims
            let rapidInstalls = tracker.installs
            let priorStart = try #require(tracker.sessionStartedAt)
            try #require(source.bounds.contains(second))
            let queuedMove = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: source.convert(second, to: nil),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: owner.windowNumber, context: nil,
                eventNumber: 0, clickCount: 0, pressure: 0))
            try #require(queuedMove.timestamp >= priorStart)
            post(keyLoss, owner)
            expectStopped(tracker, source, aims: rapidAims)
            #expect(tracker.sessionStartedAt == nil)
            post(keyGain, owner)
            let afterRapid = try #require(tracker.session)
            #expect(afterRapid != beforeRapid && tracker.installs == rapidInstalls + 1)
            #expect(source.trackingAreas.count == 1 && source.trackingAreas.first === source.area)
            let restartedAt = try #require(tracker.sessionStartedAt)
            try #require(queuedMove.timestamp < restartedAt)
            try #require(tracker.source === source && source.window === owner && queuedMove.window === owner)
            try #require(source.area != nil && tracker.location == nil)
            source.mouseMoved(with: queuedMove)
            #expect(tracker.location == nil && tracker.aims == rapidAims)
            tracker.scrolled(in: owner, session: afterRapid)
            let newJob = try #require(tracker.pending)
            try move(source, in: owner, to: second)
            #expect(tracker.location == second && tracker.aims == rapidAims)
            tracker.scrollEnded(oldJob)
            tracker.scrolled(in: owner, session: beforeRapid)
            #expect(tracker.pending == newJob && tracker.aims == rapidAims && tracker.scrolling)
            try await drain()
            #expect(tracker.source === source && tracker.registeredCount == 1 && tracker.aims == rapidAims + 1)
            #expect(source.trackingAreas.count == 1 && source.trackingAreas.first === source.area)
            #expect(tracker.pending == nil && !tracker.hasSettle && !tracker.scrolling)

            let ineligibleFacts = [
                DS3PointerFacts(active: false, visible: true, minimized: false, exposed: true, key: true),
                DS3PointerFacts(active: true, visible: false, minimized: false, exposed: true, key: true),
                DS3PointerFacts(active: true, visible: true, minimized: true, exposed: true, key: true),
                DS3PointerFacts(active: true, visible: true, minimized: false, exposed: false, key: true),
                DS3PointerFacts(active: true, visible: true, minimized: false, exposed: true, key: false)
            ]
            for facts in ineligibleFacts {
                let aims = tracker.aims
                let installs = tracker.installs
                scenario.facts = facts
                post(occlusion, owner)
                expectStopped(tracker, source, aims: aims)
                try await drain()
                expectStopped(tracker, source, aims: aims)
                scenario.facts = goodFacts
                post(occlusion, owner)
                try await drain()
                #expect(tracker.installs == installs + 1 && tracker.source === source && source.area != nil)
                #expect(source.trackingAreas.count == 1 && source.trackingAreas.first === source.area)
                #expect(tracker.hasMonitor && tracker.registeredCount == 1 && tracker.location == nil)
            }
            #expect(scenario.mounted == [identity])

            let beforeDetach = try #require(tracker.session)
            tracker.scrolled(in: owner, session: beforeDetach)
            let detachedJob = try #require(tracker.pending)
            let detachAims = tracker.aims
            let detachInstalls = tracker.installs
            owner.contentView = nil
            expectStopped(tracker, source, aims: detachAims)
            other.contentView = hosting
            try await drain()
            let reattached = try #require(tracker.source)
            let reattachedSession = try #require(tracker.session)
            #expect(reattached.window === other && reattached.area != nil && tracker.installs == detachInstalls + 1)
            #expect(reattached.trackingAreas.count == 1 && reattached.trackingAreas.first === reattached.area)
            if source !== reattached { #expect(source.trackingAreas.count == 0) }
            #expect(tracker.hasMonitor && tracker.registeredCount == 1 && tracker.location == nil)
            tracker.scrollEnded(detachedJob)
            tracker.scrolled(in: owner, session: reattachedSession)
            #expect(tracker.pending == nil && !tracker.hasSettle)
            tracker.scrolled(in: other, session: reattachedSession)
            let closeJob = try #require(tracker.pending)
            let closeAims = tracker.aims
            let closeInstalls = tracker.installs
            post(NSWindow.willCloseNotification, other)
            expectStopped(tracker, reattached, aims: closeAims)
            post(keyGain, other)
            post(occlusion, other)
            tracker.scrollEnded(closeJob)
            tracker.scrolled(in: other, session: reattachedSession)
            try await drain()
            expectStopped(tracker, reattached, aims: closeAims)
            #expect(tracker.installs == closeInstalls)
        }

        @MainActor @Test func coversPlacementAndDevicesUseRootGate() async throws {
            let savedFixture = VisualFixture.forced
            VisualFixture.forced = true
            defer { VisualFixture.forced = savedFixture }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let model = AppModel(dataDirectory: dir)
            model.applyVisualFixture()
            let phone = IPhoneModel(store: IPhoneStore(url: dir.appendingPathComponent("iphones.json")),
                                    archiveRoot: dir.appendingPathComponent("archive", isDirectory: true),
                                    oldDefaultArchiveRoot: dir.appendingPathComponent("old-archive", isDirectory: true),
                                    logTypeStore: IPhoneLogTypeStore(url: dir.appendingPathComponent(IPhoneLogTypeStore.fileName)))
            phone.applyVisualFixture()
            phone.selectedDeviceKey = nil

            let scenario = Scenario()
            let tracker = scenario.tracker
            let owner = window()
            let hosting = NSHostingView(rootView: Root(scenario: scenario, phone: phone))
            hosting.frame = NSRect(x: 0, y: 0, width: 1150, height: 700)
            owner.contentView = hosting
            defer { owner.contentView = nil; owner.close() }
            @MainActor func drain() async throws {
                hosting.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .seconds(2 * DS3Motion.rimScrollSettle))
                hosting.layoutSubtreeIfNeeded()
            }

            let header = MacHeaderActions(model: model, router: scenario.router, compact: false, pointer: tracker)
            let point = CGPoint(x: 120, y: 170)
            var installs: UInt64 = 0
            for page in [Page.home, .cpu] {
                scenario.router.navigate(to: Destination(page))
                let viewport = MacViewport()
                viewport.select(page)
                viewport.windowVisible = true
                viewport.windowKey = true
                viewport.resume()
                scenario.viewport = viewport
                try await drain()
                let source = try #require(tracker.source)
                let session = try #require(tracker.session)
                installs += 1
                #expect(tracker.installs == installs && tracker.hasMonitor && tracker.registeredCount == 1)
                #expect(source.window === owner && source.area != nil)
                #expect(source.trackingAreas.count == 1 && source.trackingAreas.first === source.area)
                tracker.scrolled(in: owner, session: session)
                let coveredJob = try #require(tracker.pending)
                let coveredAims = tracker.aims
                header.showReport()
                #expect(scenario.router.isReportShown)
                expectStopped(tracker, source, aims: coveredAims)
                tracker.scrollEnded(coveredJob)
                tracker.scrolled(in: owner, session: session)
                scenario.notice = true
                scenario.router.isReportShown = false
                try await drain()
                expectStopped(tracker, source, aims: coveredAims)
                #expect(tracker.installs == installs)
                header.showReport()
                scenario.notice = false
                try await drain()
                expectStopped(tracker, source, aims: coveredAims)
                #expect(tracker.installs == installs)

                viewport.anchor = source
                viewport.captureIfMounted()
                viewport.park()
                let still = try #require(viewport.still)
                #expect(!viewport.mountsPage && !viewport.presenting && !viewport.waitingForCapture)
                let bitmap = try #require(still.representations.first as? NSBitmapImageRep)
                #expect(bitmap.pixelsWide > 1 && bitmap.pixelsHigh > 1)
                let left = bitmap.colorAt(x: bitmap.pixelsWide / 4, y: bitmap.pixelsHigh / 2)
                let right = bitmap.colorAt(x: bitmap.pixelsWide * 3 / 4, y: bitmap.pixelsHigh / 2)
                #expect(left != nil && right != nil && left != right)
                viewport.resume()
                scenario.router.isReportShown = false
                scenario.notice = false
                try await drain()
                #expect(viewport.restoring)
                expectStopped(tracker, source, aims: coveredAims)
                #expect(tracker.installs == installs)
                header.showReport()
                viewport.finishRestore()
                try await drain()
                expectStopped(tracker, source, aims: coveredAims)
                #expect(tracker.installs == installs)
                scenario.router.isReportShown = false
                try await drain()
                installs += 1
                #expect(tracker.source === source && tracker.installs == installs && tracker.hasMonitor && tracker.registeredCount == 1)
                #expect(source.area != nil && tracker.location == nil)
                #expect(source.trackingAreas.count == 1 && source.trackingAreas.first === source.area)
                let freshAims = tracker.aims
                try move(source, in: owner, to: point)
                #expect(tracker.location == point && tracker.aims == freshAims + 1)

                tracker.scrolled(in: owner, session: try #require(tracker.session))
                _ = try #require(tracker.pending)
                let noticeAims = tracker.aims
                tracker.beginCover { scenario.notice = true }
                expectStopped(tracker, source, aims: noticeAims)
                viewport.windowKey = false
                scenario.notice = false
                try await drain()
                expectStopped(tracker, source, aims: noticeAims)
                #expect(tracker.installs == installs)
                viewport.windowKey = true
                try await drain()
                installs += 1
                #expect(tracker.installs == installs && tracker.hasMonitor && tracker.registeredCount == 1)
                #expect(tracker.source === source)
                #expect(source.trackingAreas.count == 1 && source.trackingAreas.first === source.area)

                let beforeRapid = try #require(tracker.session)
                tracker.scrolled(in: owner, session: beforeRapid)
                let rapidJob = try #require(tracker.pending)
                let rapidAims = tracker.aims
                header.showReport()
                expectStopped(tracker, source, aims: rapidAims)
                scenario.router.isReportShown = false
                try await drain()
                installs += 1
                #expect(tracker.installs == installs && tracker.source === source && tracker.registeredCount == 1)
                #expect(tracker.hasMonitor && source.area != nil && tracker.location == nil)
                #expect(source.trackingAreas.count == 1 && source.trackingAreas.first === source.area)
                let restartedAims = tracker.aims
                tracker.scrollEnded(rapidJob)
                tracker.scrolled(in: owner, session: beforeRapid)
                #expect(tracker.pending == nil && !tracker.hasSettle && tracker.aims == restartedAims)

                // A retained page can only track with its own live viewport.
                scenario.viewport = nil
                try await drain()
                expectStopped(tracker, source, aims: restartedAims)
                #expect(tracker.installs == installs)
            }

            scenario.router.mode = .iphone
            try await drain()
            installs += 1
            let source = try #require(tracker.source)
            let deviceRims = tracker.registeredCount
            #expect(tracker.installs == installs && tracker.hasMonitor && source.area != nil && deviceRims > 0)
            #expect(source.trackingAreas.count == 1 && source.trackingAreas.first === source.area)
            let deviceAims = tracker.aims
            try move(source, in: owner, to: CGPoint(x: 250, y: 390))
            #expect(tracker.aims == deviceAims + UInt64(deviceRims))
            let coverAims = tracker.aims
            tracker.beginCover { scenario.notice = true }
            expectStopped(tracker, source, aims: coverAims)
            try await drain()
            expectStopped(tracker, source, aims: coverAims)
            #expect(tracker.installs == installs)
            scenario.notice = false
            try await drain()
            installs += 1
            #expect(tracker.installs == installs && tracker.source === source && tracker.hasMonitor && tracker.registeredCount == deviceRims)
            #expect(source.trackingAreas.count == 1 && source.trackingAreas.first === source.area)
            scenario.router.navigate(to: Destination(.memory))
            try await drain()
            #expect(tracker.installs == installs && tracker.source === source && source.area != nil && tracker.registeredCount == 1)
            #expect(source.trackingAreas.count == 1 && source.trackingAreas.first === source.area)

            let mismatched = MacViewport()
            mismatched.select(.cpu)
            mismatched.windowVisible = true
            mismatched.windowKey = true
            mismatched.resume()
            scenario.viewport = mismatched
            scenario.router.navigate(to: .home)
            let memoryAims = tracker.aims
            try await drain()
            expectStopped(tracker, source, aims: memoryAims)
            #expect(tracker.installs == installs)
            mismatched.close()
            scenario.router.navigate(to: Destination(.cpu))
            try await drain()
            expectStopped(tracker, source, aims: memoryAims)
            #expect(tracker.installs == installs && scenario.mounted.count == 1)
        }

        @Test(.enabled(if: ProcessInfo.processInfo.environment["MACDASH_LIVE"] == "1"))
        @MainActor func liveCanaryRootPointerWindow() async throws {
            let app = NSApplication.shared
            let foreground = NSWorkspace.shared.frontmostApplication
            let previousPolicy = NSApplication.shared.activationPolicy()
            let tracker = DS3PointerTracker()
            let owner = window(style: .titled)
            let hosting = NSHostingView(rootView: Color.blue.overlay { DS3Rim(cornerRadius: 18) }
                .frame(width: 1150, height: 700)
                .ds3PointerTracking(tracker, facts: DS3PointerFacts.read))
            owner.contentView = hosting
            defer {
                owner.contentView = nil
                owner.close()
                #expect(app.setActivationPolicy(previousPolicy))
                if let foreground, foreground.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                    _ = foreground.activate(options: [])
                }
            }
            @MainActor func drain() async throws {
                hosting.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .seconds(2 * DS3Motion.rimScrollSettle))
                hosting.layoutSubtreeIfNeeded()
            }
            func read(_ phase: String, source: DS3PointerInputView?, expected: Bool) {
                let facts = DS3PointerFacts.read(owner)
                let area = source?.area != nil
                func bit(_ value: Bool) -> Int { value ? 1 : 0 }
                print("liveCanary root pointer \(phase) active=\(bit(facts.active)) visible=\(bit(facts.visible)) minimized=\(bit(facts.minimized)) exposed=\(bit(facts.exposed)) key=\(bit(facts.key)) monitor=\(bit(tracker.hasMonitor)) area=\(bit(area)) registered=\(tracker.registeredCount)")
                #expect(facts.active == app.isActive && facts.visible == owner.isVisible && facts.minimized == owner.isMiniaturized)
                #expect(facts.exposed == owner.occlusionState.contains(.visible) && facts.key == (app.keyWindow === owner))
                #expect(facts.eligible == expected && tracker.hasMonitor == facts.eligible && area == facts.eligible)
                #expect(tracker.registeredCount == bit(expected))
                if let source {
                    print("liveCanary root pointer \(phase) nativeAreas=\(source.trackingAreas.count)")
                    #expect(source.trackingAreas.count == bit(expected))
                    if expected { #expect(source.trackingAreas.first === source.area) }
                }
            }

            try await drain()
            read("before ordering", source: tracker.source, expected: false)
            try #require(app.setActivationPolicy(.regular))
            app.activate()
            owner.makeKeyAndOrderFront(nil)
            try await drain()
            read("key and visible", source: tracker.source, expected: true)
            let source = try #require(tracker.source)
            try #require(source.window === owner && owner.isKeyWindow && owner.isVisible)
            try #require(source.trackingAreas.count == 1 && source.trackingAreas.first === source.area)
            try #require(tracker.registeredCount == 1 && tracker.pending == nil && !tracker.scrolling)
            let first = CGPoint(x: 100, y: 125)
            let point = tracker.location == first ? CGPoint(x: 220, y: 240) : first
            try #require(source.bounds.contains(point))
            let event = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: source.convert(point, to: nil),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: owner.windowNumber, context: nil,
                eventNumber: 0, clickCount: 0, pressure: 0))
            try #require(event.window === owner)
            let startedAt = try #require(tracker.sessionStartedAt)
            let observedAt = ProcessInfo.processInfo.systemUptime
            print("liveCanary root pointer sessionStart=\(startedAt) eventTimestamp=\(event.timestamp) uptime=\(observedAt)")
            #expect(startedAt > 0 && startedAt <= event.timestamp && event.timestamp <= observedAt)
            let before = tracker.aims
            owner.sendEvent(event)
            print("liveCanary root pointer delivery eventTimestamp=\(event.timestamp) uptime=\(ProcessInfo.processInfo.systemUptime)")
            print("liveCanary root pointer sent=\(point) received=\(String(describing: tracker.location)) aimsBefore=\(before) aimsAfter=\(tracker.aims)")
            #expect(tracker.location == point && tracker.aims == before + 1)
            owner.sendEvent(event)
            #expect(tracker.location == point && tracker.aims == before + 1)
            owner.orderOut(nil)
            try await drain()
            read("ordered out", source: source, expected: false)
        }
    }
}
