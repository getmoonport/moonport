import AppKit
import Observation
import SwiftUI
import Testing
@testable import Moonport

extension SerialTests {
    @MainActor @Suite struct ViewportRevealTests {
        struct Access: Equatable {
            let leaf: String
            let held: Bool
        }

        @MainActor @Observable final class State {
            var visibleInput = false
            var notice = false
            var viewport: MacViewport?
            @ObservationIgnored var currentNotice = false
            @ObservationIgnored var events: [Access] = []
        }

        private struct Root: View {
            let state: State
            let model: AppModel
            let router: NavigationRouter

            var body: some View {
                MacContentView(model: model, router: router, width: LiveWindowWidth(1150),
                               tier: .initial(width: 1150), breakpoints: PageBreakpoints(width: 1150),
                               socVisible: state.visibleInput, tracksWindow: true, noticeCovers: state.notice,
                               noticeNow: { state.currentNotice },
                               pointerViewport: Binding(get: { state.viewport }, set: { state.viewport = $0 }),
                               onPageAccess: { leaf, held in state.events.append(Access(leaf: leaf, held: held)) })
            }
        }

        @MainActor private final class Host {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1150, height: 2200), styleMask: .borderless,
                                  backing: .buffered, defer: false)

            init(_ root: Root) {
                window.isReleasedWhenClosed = false
                let hosting = NSHostingView(rootView: root.frame(width: 1150, height: 2200))
                hosting.frame = NSRect(x: 0, y: 0, width: 1150, height: 2200)
                window.contentView = hosting
            }

            func settle() async throws {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .seconds(0.6))
                window.contentView?.layoutSubtreeIfNeeded()
            }

            var views: [NSView] {
                func collect(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(collect) }
                return window.contentView.map(collect) ?? []
            }

            var scrollCount: Int { views.count { $0 is NSScrollView } }
            var stills: [NSImageView] {
                views.compactMap { $0.identifier?.rawValue == "mac-viewport-still" ? $0 as? NSImageView : nil }
            }

            func close() {
                window.contentView = nil
                window.close()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
            }
        }

        @Test func heldUntilNonKeyCommit() async throws {
            let saved = VisualFixture.forced
            VisualFixture.forced = true
            defer { VisualFixture.forced = saved }
            _ = NSApplication.shared
            for page in [Page.home, .cpu] { try await exerciseReveal(page) }
        }

        private func exerciseReveal(_ page: Page) async throws {
            let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let (defaults, suite) = makeIsolatedDefaults()
            defer { removeIsolatedDefaults(defaults, suite) }
            let settings = AppSettings(defaults: defaults)
            let model = AppModel(dataDirectory: directory, settings: settings)
            model.applyVisualFixture()
            model.applySocR18Fixture(try #require(SocR18Fixture(state: "per-core")))
            if page == .home {
                model.disk = DiskInfo(size: 100 * GIB, avail: 12 * GIB)
                settings.lowSpacePercent = 15
                try #require(model.assessment.items.contains { $0.kind == .diskFullSoon })
            }
            let pid: Int32 = 31005
            let sampler = model.socLive
            var fixture = SocLiveFixture(cores: sampler.cores, groupMeans: sampler.groupMeans,
                                         coreLoadsFailed: sampler.coreLoadsFailed, hasCoreReading: sampler.hasCoreReading,
                                         gpuRows: .rows([GPUProcessRow(id: pid, name: "Synthetic GPU", sharePct: 10)]),
                                         powerW: sampler.powerW, gpuCoreCount: sampler.gpuCoreCount, sensors: sampler.sensors)
            sampler.applyFixture(fixture)
            let router = NavigationRouter()
            if page == .cpu { router.navigate(to: Destination(.cpu)) }
            let state = State()
            let host = Host(Root(state: state, model: model, router: router))
            defer { host.close() }
            try await host.settle()
            let viewport = try #require(state.viewport)
            let consumers: Set<String> = page == .home
                ? ["scan", "attention", "tasks", "now", "header", "sections"]
                : ["bar", "chip", "usage", "figures", "chart", "register", "gpu", "gpuRow",
                   "cores", "heading", "cell", "sensors", "processes"]
            func names(_ held: Bool) -> Set<String> {
                Set(state.events.filter { $0.held == held }.map(\.leaf))
            }
            #expect(viewport.mountsPage && !viewport.presenting && !viewport.restoring && viewport.still == nil)
            #expect(host.scrollCount == 1 && names(false).isEmpty && !names(true).isEmpty)
            let initialScroll = try #require(host.views.compactMap { $0 as? NSScrollView }.first)
            #expect(!host.views.contains { $0 is SocLiveScrollPhaseView })

            state.events.removeAll()
            viewport.windowVisible = true
            viewport.allowsCollection = true
            viewport.windowKey = false
            viewport.allowsInput = false
            state.visibleInput = true
            try await host.settle()
            try #require(consumers.isSubset(of: names(false)))
            if page == .home { #expect(names(false).contains("battery")) }
            #expect(viewport.presenting && !viewport.windowKey && !viewport.allowsInput)
            #expect(host.scrollCount == 1 && host.views.contains { $0 === initialScroll })
            let phases = host.views.compactMap { $0 as? SocLiveScrollPhaseView }
            if page == .cpu {
                try #require(phases.count == 1)
                #expect(phases[0].observedScroll === initialScroll)
            } else {
                #expect(phases.isEmpty)
            }
            let values = try #require(viewport.values)

            router.isReportShown = true
            try await host.settle()
            let still = try #require(viewport.still)
            try #require(!viewport.mountsPage && host.scrollCount == 0 && host.stills.first?.image === still)
            let previousHome = values.home
            let previousChip = values.chip
            let previousChart = values.chart
            let previousRegister = values.register
            let previousRow = values.rows[pid]
            let group = fixture.cores?.first?.group.coreIndices ?? []
            let core = group.first
            let previousHeading = values.headings[group]
            let previousLoad = core.flatMap { values.loads[$0] }
            let previousSensors = values.sensors
            let previousRank = values.processes?.rank
            if page == .home {
                let home = try #require(previousHome)
                #expect(home.gpu == model.gpuUtil && home.input.load == model.load && home.input.socTempC == model.socTempC)
            } else {
                try #require(previousChart != nil && previousHeading?.mean != nil && previousLoad != nil
                             && previousSensors?.tiers != nil && previousRank?.rows.isEmpty == false)
                #expect(previousChip?.temperature == model.socTempC && previousChip?.watts == sampler.powerW)
                #expect(previousRegister?.load == model.load && previousRow?.sharePct == 10)
            }

            state.events.removeAll()
            state.currentNotice = true
            router.isReportShown = false
            try await host.settle()
            try #require(viewport.restoring && viewport.still === still && host.scrollCount == 1)
            #expect(!host.views.contains { $0 is SocLiveScrollPhaseView })
            #expect(host.stills.first?.image === still && names(false).isEmpty)
            try #require(consumers.isSubset(of: names(true)))
            #expect(!names(true).contains("battery"))
            #expect(router.socEscape == nil && !router.isInlineConfirmOpen)
            #expect(!host.views.contains { $0 is SocChartHoverView || $0 is SocInspectionSurface.Surface
                    || $0 is SocPowerPulseView || $0 is DS3PointerInputView })

            state.events.removeAll()
            model.gpuUtil = 79
            model.load = [4.25, 3.5, 2.75]
            model.socTempC = 82
            model.topCPU = Array(model.topCPU.dropFirst())
            model.gpuHistory = model.gpuHistory.map { ($0.0, 79) }
            fixture.powerW = 17.5
            fixture.gpuRows = .rows([GPUProcessRow(id: pid, name: "Synthetic GPU", sharePct: 61)])
            fixture.sensors = .rows([SensorReading(kind: .pCores, celsius: 83)])
            sampler.applyFixture(fixture)
            try await host.settle()
            #expect(state.events.isEmpty && viewport.values === values && viewport.still === still)
            if page == .home {
                #expect(values.home?.gpu == previousHome?.gpu && values.home?.input.load == previousHome?.input.load
                        && values.home?.input.socTempC == previousHome?.input.socTempC)
            } else {
                #expect(values.chip?.temperature == previousChip?.temperature && values.chip?.watts == previousChip?.watts)
                #expect(values.chart == previousChart && values.register == previousRegister && values.rows[pid] == previousRow)
                #expect(values.headings[group]?.mean == previousHeading?.mean
                        && values.headings[group]?.frequency == previousHeading?.frequency
                        && core.flatMap { values.loads[$0] } == previousLoad)
                #expect(values.sensors?.tiers == previousSensors?.tiers && values.processes?.rank == previousRank)
            }

            state.notice = true
            try await host.settle()
            try #require(!viewport.mountsPage && viewport.still === still && host.scrollCount == 0)
            state.events.removeAll()
            state.currentNotice = false
            state.notice = false
            try await host.settle()
            let commit = Access(leaf: "commit", held: false)
            let index = try #require(state.events.firstIndex(of: commit))
            #expect(state.events.count { $0 == commit } == 1)
            #expect(consumers.isSubset(of: Set(state.events[..<index].map(\.leaf))))
            #expect(state.events[..<index].allSatisfy { $0.held })
            #expect(consumers.isSubset(of: Set(state.events.dropFirst(index + 1).filter { !$0.held }.map(\.leaf))))
            #expect(viewport.presenting && !viewport.restoring && viewport.still == nil && host.stills.isEmpty)
            let resumedScroll = try #require(host.views.compactMap { $0 as? NSScrollView }.first)
            #expect(host.scrollCount == 1)
            let resumedPhases = host.views.compactMap { $0 as? SocLiveScrollPhaseView }
            if page == .cpu {
                try #require(resumedPhases.count == 1)
                #expect(resumedPhases[0].observedScroll === resumedScroll)
            } else {
                #expect(resumedPhases.isEmpty)
            }
            #expect(!viewport.windowKey && !viewport.allowsInput && router.socEscape == nil)
            if page == .home {
                #expect(names(false).contains("battery"))
                #expect(values.home?.gpu == 79 && values.home?.input.load == model.load && values.home?.input.socTempC == 82)
            } else {
                #expect(values.chip?.temperature == 82 && values.chip?.watts == 17.5)
                #expect(values.chart != previousChart && values.register?.load == model.load && values.rows[pid]?.sharePct == 61)
                #expect(values.sensors?.state == fixture.sensors && values.sensors?.tiers != previousSensors?.tiers)
                #expect(values.processes?.rank.rows.map(\.entry) == model.topCPU)
            }
        }

        @Test func obsoleteLandingCannotCommit() throws {
            let router = NavigationRouter()
            router.navigate(to: Destination(.cpu, focus: .procs))
            let viewport = MacViewport()
            viewport.select(.cpu)
            viewport.resume()
            viewport.park()
            viewport.resume()
            viewport.allowsCollection = true
            let token = viewport.generation
            let serial = router.navigationSerial
            func canPlace(_ page: Page = .cpu, _ candidateToken: Int? = nil, _ candidateSerial: Int? = nil,
                          visible: Bool = true, notice: Bool = false) -> Bool {
                viewport.canPlace(page, token: candidateToken ?? token, serial: candidateSerial ?? serial, restoring: true,
                                  router: router, visible: visible, notice: notice, tracked: true)
            }
            try #require(!viewport.windowKey && canPlace())
            viewport.allowsCollection = false
            #expect(!canPlace())
            viewport.allowsCollection = true
            #expect(canPlace())
            viewport.interrupted = true
            #expect(!canPlace())
            viewport.interrupted = false
            #expect(canPlace() && !canPlace(notice: true) && !canPlace(visible: false))
            router.isReportShown = true
            #expect(!canPlace())
            router.isReportShown = false
            #expect(canPlace())
            router.mode = .iphone
            #expect(!canPlace())
            router.mode = .mac
            #expect(canPlace())

            viewport.park()
            viewport.resume()
            let fresh = viewport.generation
            #expect(!canPlace() && canPlace(.cpu, fresh))
            router.navigate(to: Destination(.cpu, focus: .cpu))
            let latest = router.navigationSerial
            #expect(!canPlace(.cpu, fresh, serial) && canPlace(.cpu, fresh, latest))
            #expect(router.socRouteRestoration.pendingFocus(in: router.destination, serial: latest) == .cpu)
            viewport.finishRestore()
            #expect(!canPlace(.cpu, fresh, latest))

            router.navigate(to: .home)
            router.homeScrollY = 148
            router.openSocFromHome(.sections, keyboard: true)
            try #require(router.back())
            let entry = try #require(router.socHomeReturn)
            viewport.select(.home)
            let savedFixture = VisualFixture.forced
            VisualFixture.forced = true
            defer { VisualFixture.forced = savedFixture }
            _ = NSApplication.shared
            let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let (defaults, suite) = makeIsolatedDefaults()
            defer { removeIsolatedDefaults(defaults, suite) }
            let model = AppModel(dataDirectory: directory, settings: AppSettings(defaults: defaults))
            model.gpuUtil = 79
            let prepared = viewport.prepareValues(for: .home, model: model, inactive: true)
            viewport.resume()
            viewport.park()
            viewport.resume()
            let home = viewport.generation
            let back = router.navigationSerial
            #expect(!canPlace(.cpu, fresh, latest))
            try #require(canPlace(.home, home, back))
            viewport.interrupted = true
            #expect(!canPlace(.home, home, back) && router.socHomeReturn == entry)
            viewport.interrupted = false
            #expect(canPlace(.home, home, back))
            let retained = try #require(viewport.values)
            try #require(retained === prepared && retained.page == .home)
            let payload = try #require(retained.home)
            try #require(payload.gpu == 79)
            viewport.close()
            #expect(!canPlace(.home, home, back) && viewport.values == nil)
        }
    }
}
