import AppKit
import SwiftUI
import Testing
@testable import Moonport

extension SerialTests {
    @MainActor @Suite struct ViewportCoverTests {
        enum Failure: CaseIterable { case allocation, missing, flat }

        fileprivate struct Commit {
            let page: Page?
            let mounted: Bool?
            let generation: Int?
            let still: NSImage?
        }

        @MainActor @Observable final class State {
            var notice = false
            var viewport: MacViewport?
            var ready: [Bool] = []
            @ObservationIgnored fileprivate var commits: [Commit] = []
            @ObservationIgnored var primaryAllocations = 0
            @ObservationIgnored var backingAllocations = 0
            @ObservationIgnored var fills = 0
            @ObservationIgnored var layers = 0
            let tracker = DS3PointerTracker()
        }

        struct Root: View {
            let state: State
            let model: AppModel
            let router: NavigationRouter
            let failure: Failure

            var body: some View {
                MacContentView(model: model, router: router, width: LiveWindowWidth(1150),
                               tier: .initial(width: 1150), breakpoints: PageBreakpoints(width: 1150),
                               noticeCovers: state.notice,
                               pointerViewport: Binding(get: { state.viewport }, set: { state.viewport = $0 }),
                               cacheViewportBitmap: { host, rect in
                    state.primaryAllocations += 1
                    return failure == .allocation ? nil : host.bitmapImageRepForCachingDisplay(in: rect)
                }, allocateBacking: { host, rect in
                    state.backingAllocations += 1
                    return failure == .allocation ? nil : MacViewport.backingScaleBitmap(host, rect: rect)
                }, fillCache: { _, _, bitmap in
                    state.fills += 1
                    return failure == .missing ? nil : Self.cleared(bitmap)
                }, layerBitmap: { host, rect in
                    state.layers += 1
                    switch failure {
                    case .allocation: return nil
                    case .missing: return MacViewport.backingScaleBitmap(host, rect: rect).flatMap(Self.cleared)
                    case .flat: return MacViewport.layerBitmap(host, rect)
                    }
                }, coverReady: { ready in
                    let viewport = state.viewport
                    state.ready.append(ready)
                    state.commits.append(Commit(page: viewport?.page, mounted: viewport?.mountsPage,
                                                generation: viewport?.generation, still: viewport?.still))
                })
            }

            private static func cleared(_ bitmap: NSBitmapImageRep) -> NSBitmapImageRep? {
                guard let bytes = bitmap.bitmapData else { return nil }
                memset(bytes, 0, bitmap.bytesPerPlane)
                return bitmap
            }
        }

        @MainActor private final class Host {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1150, height: 700), styleMask: .borderless,
                                  backing: .buffered, defer: false)

            init(_ root: Root) {
                window.isReleasedWhenClosed = false
                let hosting = NSHostingView(rootView: root.frame(width: 1150, height: 700)
                    .ds3PointerTracking(root.state.tracker))
                hosting.frame = NSRect(x: 0, y: 0, width: 1150, height: 700)
                window.contentView = hosting
            }

            func settle() async throws {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .seconds(0.6))
                window.contentView?.layoutSubtreeIfNeeded()
            }

            private var views: [NSView] {
                func collect(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(collect) }
                return window.contentView.map(collect) ?? []
            }

            var stills: [NSImageView] {
                views.compactMap { $0.identifier?.rawValue == "mac-viewport-still" ? $0 as? NSImageView : nil }
            }

            var scrolls: [NSScrollView] { views.compactMap { $0 as? NSScrollView } }

            func close() {
                window.contentView = nil
                window.close()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
            }
        }

        @Test func coldAndPermanentLoss() async throws {
            let savedFixture = VisualFixture.forced
            VisualFixture.forced = true
            defer { VisualFixture.forced = savedFixture }
            _ = NSApplication.shared
            for page in [Page.home, .cpu] {
                for report in [true, false] {
                    for failure in Failure.allCases {
                        try await exerciseLoss(page: page, report: report, failure: failure)
                    }
                }
            }
        }

        private func exerciseLoss(page: Page, report: Bool, failure: Failure) async throws {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let (defaults, suite) = makeIsolatedDefaults()
            defer { removeIsolatedDefaults(defaults, suite) }
            let settings = AppSettings(defaults: defaults)
            let model = AppModel(dataDirectory: dir, settings: settings)
            #expect(model.settings === settings)
            model.applyVisualFixture()
            if page == .home && report && failure == .allocation {
                model.disk = DiskInfo(size: 100 * GIB, avail: 12 * GIB)
                settings.lowSpacePercent = 15
                #expect(model.assessment.items.contains { $0.kind == .diskFullSoon })
            }
            let router = NavigationRouter()
            if page != .home { router.navigate(to: Destination(page)) }
            let state = State()
            func setCover(report: Bool, active: Bool) {
                if report { router.isReportShown = active }
                else { state.notice = active }
            }
            setCover(report: report, active: true)
            let host = Host(Root(state: state, model: model, router: router, failure: failure))
            defer { host.close() }
            func requireFirstPark() async throws {
                if state.commits.isEmpty { try await Task.sleep(for: .seconds(0.6)) }
                let first = try #require(state.commits.first)
                let bound = try #require(state.viewport)
                let image = try #require(first.still)
                try #require(state.ready.first == true && first.page == page && first.mounted == false)
                try #require(first.generation == bound.generation && image === bound.still)
            }
            try await requireFirstPark()
            try await host.settle()

            let viewport = try #require(state.viewport)
            let cold = try #require(state.commits.first)
            let coldStill = try #require(cold.still)
            #expect(state.ready.first == true && cold.page == page && cold.mounted == false && cold.generation == viewport.generation)
            #expect(isNonflatBitmap(coldStill) && coldStill.size.width > 0 && coldStill.size.height > 0)
            #expect(host.stills.count == 1 && host.stills.first?.image === coldStill)
            #expect(state.primaryAllocations == 0 && state.backingAllocations == 0 && state.fills == 0 && state.layers == 0)
            #expect(!viewport.mountsPage && !viewport.presenting && !viewport.waitingForCapture)
            #expect(state.tracker.registeredCount == 0 && host.scrolls.isEmpty)

            func requirePresented() throws {
                try #require(viewport.mountsPage && viewport.presenting && !viewport.restoring && viewport.still == nil)
                try #require(state.ready.last == false && host.stills.isEmpty && state.tracker.registeredCount > 0)
                try #require(!host.scrolls.isEmpty)
            }
            setCover(report: report, active: false)
            try await host.settle()
            try requirePresented()

            for cycle in 1...2 {
                state.ready.removeAll()
                state.commits.removeAll()
                let checkInput = cycle == 1 && report && failure == .allocation
                var reads = 0
                let route = router.socRouteRestoration
                if checkInput && page == .home {
                    let mounted = try #require(router.homeCoverDisclosure)
                    #expect(!mounted())
                    try #require(HomeModel.tasks(model.assessment, report: model.homeReport, disk: model.disk, battery: model.battery).count > 4)
                    router.homeCoverDisclosure = {
                        reads += 1
                        return true
                    }
                } else if checkInput && page == .cpu {
                    let mounted = try #require(route.processCover)
                    #expect(mounted().rank.metric == .cpu)
                    let fixture = try #require(SocR18Fixture(state: "open", step: 1))
                    let entries = fixture.processRows.map(\.entry)
                    let id = try #require(entries.first?.instance)
                    let info = try #require(fixture.transport.inspect(id))
                    let held = Array(entries.compactMap(\.instance).reversed())
                    var rank = SocRankState()
                    _ = rank.reduce(.update(cpu: entries, memory: entries, sampledCount: 412))
                    _ = rank.reduce(.sort(.mem))
                    _ = rank.reduce(.more)
                    _ = rank.reduce(.restore(id, held: held))
                    _ = rank.reduce(.inspected(.verified(id), rank.requestGeneration, info))
                    _ = rank.reduce(.action(.force))
                    try #require(rank.confirmsForce && rank.visibleRows.count == 8)
                    let display = SocProcessCover(rank: rank, sampled: true, panel: .regular, outcome: nil, showingSeedResult: false, loading: false)
                    #expect(display.rank.metric == .mem && display.rank.showsAll)
                    #expect(display.rank.visibleRows.map(\.entry) == Array(entries.reversed()))
                    #expect(display.rank.inspectedID == .verified(id) && display.detail == info.detail)
                    #expect(display.rank.inspection == nil && display.rank.request == nil && !display.rank.confirmsForce)
                    #expect(route.metric != .mem && route.showsAllProcesses != true && route.inspectedProcess == nil)
                    route.processCover = {
                        reads += 1
                        return display
                    }
                }
                setCover(report: report, active: true)
                try await requireFirstPark()
                if checkInput { #expect(reads == 1) }
                try await host.settle()
                #expect(router.homeCoverDisclosure == nil && route.processCover == nil)
                let commit = try #require(state.commits.first)
                let still = try #require(viewport.still)
                let generation = viewport.generation
                let owner = viewport.owner
                let readCount = model.socLive.readCount
                let fills = failure == .allocation ? 0 : 2 * cycle
                #expect(state.ready.first == true && commit.page == page && commit.mounted == false)
                #expect(commit.generation == generation && commit.still === still && !viewport.waitingForCapture)
                #expect(state.primaryAllocations == cycle && state.backingAllocations == cycle && state.fills == fills && state.layers == cycle)
                let visible = try #require(host.stills.first)
                #expect(host.stills.count == 1 && visible.image === still && !visible.isHiddenOrHasHiddenAncestor)
                #expect(isNonflatBitmap(still) && still.size == visible.bounds.size && still.size == host.window.contentView?.bounds.size)
                #expect(state.tracker.registeredCount == 0 && host.scrolls.isEmpty)

                model.load = [80, 40, 20]
                model.gpuUtil = cycle == 1 ? nil : 24
                setCover(report: !report, active: true)
                try await host.settle()
                setCover(report: report, active: false)
                for _ in 0..<2 {
                    host.window.contentView?.needsLayout = true
                    try await host.settle()
                }
                #expect(state.ready.allSatisfy { $0 } && viewport.still === still && host.stills.first?.image === still)
                #expect(viewport.generation == generation && viewport.owner == owner && model.socLive.readCount == readCount)
                #expect(state.primaryAllocations == cycle && state.backingAllocations == cycle && state.fills == fills && state.layers == cycle)
                #expect(!model.socLive.isRunning && !viewport.mountsPage && !viewport.presenting)
                #expect(state.tracker.registeredCount == 0 && host.scrolls.isEmpty)

                setCover(report: !report, active: false)
                try await host.settle()
                try requirePresented()
            }
        }

        private func isNonflatBitmap(_ image: NSImage) -> Bool {
            guard let bitmap = image.representations.first as? NSBitmapImageRep, bitmap.size == image.size,
                  bitmap.pixelsWide > 1, bitmap.pixelsHigh > 1, let first = bitmap.colorAt(x: 0, y: 0) else { return false }
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: max(1, bitmap.pixelsHigh / 16)) {
                for x in stride(from: 0, to: bitmap.pixelsWide, by: max(1, bitmap.pixelsWide / 16)) {
                    if let color = bitmap.colorAt(x: x, y: y), color.alphaComponent > 0, color != first { return true }
                }
            }
            return false
        }

        @Test func layerCropAndInterruptedRestore() async throws {
            _ = NSApplication.shared
            let bounds = NSRect(x: 0, y: 0, width: 100, height: 100)
            let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.contentView = nil; window.close() }
            let host = NSView(frame: bounds)
            let layer = CALayer()
            layer.frame = bounds
            layer.backgroundColor = NSColor.magenta.cgColor
            let quadrants: [(NSColor, CGFloat, CGFloat)] = [(.red, 10, 50), (.green, 50, 50), (.blue, 10, 10), (.yellow, 50, 10)]
            for (color, x, y) in quadrants {
                let square = CALayer()
                square.frame = CGRect(x: x, y: y, width: 40, height: 40)
                square.backgroundColor = color.cgColor
                layer.addSublayer(square)
            }
            host.layer = layer
            host.wantsLayer = true
            window.contentView = host
            let anchor = NSView(frame: NSRect(x: 20, y: 24, width: 62, height: 58))
            host.addSubview(anchor)
            host.layoutSubtreeIfNeeded()

            let viewport = MacViewport()
            viewport.select(.cpu)
            viewport.resume()
            viewport.anchor = anchor
            var primary = 0
            var backing = 0
            var layers = 0
            var staticCalls = 0
            func capture() {
                viewport.captureIfMounted(using: { _, _ in primary += 1; return nil },
                                          allocateBacking: { _, _ in backing += 1; return nil },
                                          layerBitmap: { host, rect in
                    layers += 1
                    return MacViewport.layerBitmap(host, rect)
                }, fallback: { _ in staticCalls += 1; return nil })
            }
            capture()
            viewport.park()
            let still = try #require(viewport.still)
            let bitmap = try #require(still.representations.first as? NSBitmapImageRep)
            #expect(primary == 1 && backing == 1 && layers == 1 && staticCalls == 0)
            #expect(still.size == anchor.frame.size && bitmap.size == anchor.frame.size)
            let right = bitmap.pixelsWide - 1
            let bottom = bitmap.pixelsHigh - 1
            let corners = [(1, 1), (right - 1, 1), (1, bottom - 1), (right - 1, bottom - 1)]
            for ((x, y), (color, _, _)) in zip(corners, quadrants) {
                let actual = try #require(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
                let expected = try #require(color.usingColorSpace(.deviceRGB))
                #expect(abs(actual.redComponent - expected.redComponent) < 0.05)
                #expect(abs(actual.greenComponent - expected.greenComponent) < 0.05)
                #expect(abs(actual.blueComponent - expected.blueComponent) < 0.05)
            }

            viewport.resume()
            #expect(viewport.restoring && viewport.still === still)
            let resumed = viewport.generation
            capture()
            viewport.park()
            #expect(viewport.still === still && viewport.generation == resumed + 1)
            #expect(!viewport.restoring && !viewport.mountsPage && !viewport.presenting)
            #expect(primary == 1 && backing == 1 && layers == 1 && staticCalls == 0)
            viewport.select(.home)
            #expect(viewport.still == nil && !viewport.restoring)
            viewport.resume()
            capture()
            viewport.park()
            try #require(viewport.still != nil)
            viewport.close()
            #expect(viewport.closed && viewport.still == nil)
        }
    }
}
