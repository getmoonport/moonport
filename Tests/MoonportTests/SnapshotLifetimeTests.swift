import AppKit
import SwiftUI
import Synchronization
import Testing

private final class WeakLifetimeSentinel {
    weak var object: NSObject?

    init(_ object: NSObject) { self.object = object }
}

@inline(never)
private func makeAutoreleasedSentinel() -> WeakLifetimeSentinel {
    let object = NSObject()
    let sentinel = WeakLifetimeSentinel(object)
    _ = Unmanaged.passRetained(object).autorelease()
    return sentinel
}

@MainActor
private final class PoolBoundaryProbe: SnapshotLifetime.Probe {
    var operations = 0
    var placements = 0
    var writes = 0
    var restores = 0
    var operationAppearance: NSAppearance.Name?
    var restoreAppearance: NSAppearance.Name?
    var operationSentinel: WeakLifetimeSentinel?
    var restoreSentinel: WeakLifetimeSentinel?
    var operationInitiallyLive = false
    var operationLiveAtRestore = false
    var restoreInitiallyLive = false

    func run() {
        operations += 1
        operationAppearance = NSApplication.shared.appearance?.name
        operationSentinel = makeAutoreleasedSentinel()
        operationInitiallyLive = operationSentinel?.object != nil
    }

    func didPlace(_ host: NSView, _ window: NSWindow) { placements += 1 }
    func willWrite() { writes += 1 }

    func willRestore() {
        restores += 1
        restoreAppearance = NSApplication.shared.appearance?.name
        operationLiveAtRestore = operationSentinel?.object != nil
        restoreSentinel = makeAutoreleasedSentinel()
        restoreInitiallyLive = restoreSentinel?.object != nil
    }
}

extension SerialTests {
    @Suite
    struct SnapshotLifetimeTests {
        @Test @MainActor
        func drainsOperationAndRestorationOnlyForCandidate() {
            let original = NSApplication.shared.appearance
            defer { NSApplication.shared.appearance = original }
            for previous in [nil, NSAppearance(named: .darkAqua), NSAppearance(named: .aqua)] {
                NSApplication.shared.appearance = previous
                for readiness in [nil, "legacy", "candidate"] {
                    let probe = PoolBoundaryProbe()
                    let candidate = readiness == "candidate"
                    autoreleasepool {
                        SnapshotLifetime.$probe.withValue(probe) {
                            SnapshotLifetime.withAppearance("dark", readiness: readiness, operation: probe.run)
                        }
                        #expect(probe.operations == 1)
                        #expect(probe.operationAppearance == .darkAqua)
                        #expect(probe.operationInitiallyLive)
                        #expect(probe.placements == 0 && probe.writes == 0)
                        #expect(probe.restores == (candidate ? 1 : 0))
                        #expect((probe.operationSentinel?.object != nil) == !candidate)
                        #expect(NSApplication.shared.appearance === previous)
                        if candidate {
                            #expect(probe.restoreAppearance == .darkAqua)
                            #expect(!probe.operationLiveAtRestore)
                            #expect(probe.restoreInitiallyLive)
                            #expect(probe.restoreSentinel?.object == nil)
                        }
                    }
                    #expect(probe.operationSentinel?.object == nil)
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACDASH_LIVE"] == "1"
                   && ProcessInfo.processInfo.environment[SnapshotReadiness.environmentKey] == "candidate"))
    @MainActor
    func liveCanarySnapshotLifetime() throws {
        let environment = ProcessInfo.processInfo.environment
        try #require(environment["MACDASH_SNAPSHOTS_ONLY"] == nil, "inherited snapshot filter")
        let original = NSApplication.shared.appearance
        defer { NSApplication.shared.appearance = original }
        let prior = try #require(NSAppearance(named: .darkAqua))
        NSApplication.shared.appearance = prior
        print("LIFETIME-LIVE readiness=\(environment[SnapshotReadiness.environmentKey] ?? "unset") prior=\(prior.name.rawValue)")
        try checkSuccessfulLifetimeRun(prior: prior)
        try checkFailedLifetimeRun(.placement, prior: prior)
        try checkFailedLifetimeRun(.write, prior: prior)
    }
}

private enum LifetimeFailure {
    case placement, write

    var injectedError: String? {
        self == .placement ? "lifetime canary deliberate throw after attachment" : nil
    }
}

@MainActor
private final class LiveLifetimeProbe: SnapshotLifetime.Probe {
    struct Placement {
        let attached: Bool
        let visible: Bool
        let scale: CGFloat
        let points: CGSize
        let appearance: NSAppearance.Name?
        let trialState: String?
        let trialMode: SnapshotReadiness.Mode?
    }

    struct Boundary {
        let liveHosts: Int
        let liveWindows: Int
        let liveSentinels: Int
        let appearance: NSAppearance.Name?
        let trialState: String?
        let bodies: Int
    }

    let base: String
    let mode: String
    let failure: LifetimeFailure?
    var state: String { "\(base)-\(mode)" }
    var appearance: NSAppearance.Name { mode == "dark" ? .darkAqua : .aqua }
    private(set) var events: [String] = []
    private(set) var placement: Placement?
    private(set) var restoration: Boundary?
    private(set) var darkBodies = 0
    private(set) var lightBodies = 0
    private(set) var placementSentinelInitiallyLive = false
    private(set) var writeSentinelInitiallyLive = false
    private weak var host: NSView?
    private weak var window: NSWindow?
    private var placementSentinel: WeakLifetimeSentinel?
    private var writeSentinel: WeakLifetimeSentinel?

    init(_ base: String, _ mode: String, failure: LifetimeFailure? = nil) {
        self.base = base
        self.mode = mode
        self.failure = failure
    }

    func build() -> some View {
        events.append("build")
        return LifetimeColourView(probe: self)
    }

    func recordBody(_ scheme: ColorScheme) {
        if scheme == .dark { darkBodies += 1 } else { lightBodies += 1 }
    }

    func didPlace(_ host: NSView, _ window: NSWindow) throws {
        events.append("place")
        self.host = host
        self.window = window
        placement = Placement(attached: host.window === window && host.superview === window.contentView,
                              visible: window.isVisible, scale: window.backingScaleFactor, points: window.frame.size,
                              appearance: NSApplication.shared.appearance?.name,
                              trialState: SnapshotReadiness.current?.state, trialMode: SnapshotReadiness.current?.mode)
        placementSentinel = makeAutoreleasedSentinel()
        placementSentinelInitiallyLive = placementSentinel?.object != nil
        if let error = failure?.injectedError { throw WindowCaptureError(description: error) }
    }

    func willWrite() {
        events.append("write")
        writeSentinel = makeAutoreleasedSentinel()
        writeSentinelInitiallyLive = writeSentinel?.object != nil
    }

    func willRestore() {
        events.append("restore")
        restoration = boundary()
    }

    func boundary() -> Boundary {
        Boundary(liveHosts: host == nil ? 0 : 1, liveWindows: window == nil ? 0 : 1,
                 liveSentinels: (placementSentinel?.object == nil ? 0 : 1) + (writeSentinel?.object == nil ? 0 : 1),
                 appearance: NSApplication.shared.appearance?.name, trialState: SnapshotReadiness.current?.state,
                 bodies: darkBodies + lightBodies)
    }
}

private struct LifetimeColourView: View {
    @Environment(\.colorScheme) private var scheme
    let probe: LiveLifetimeProbe

    var body: some View {
        let _ = probe.recordBody(scheme)
        HStack(spacing: 0) {
            scheme == .dark ? Color.yellow : Color.red
            Color.blue
        }
        .frame(width: 100, height: 60)
    }
}

@MainActor
private func renderLifetimeState(_ probe: LiveLifetimeProbe, in run: SnapshotRun) {
    SnapshotLifetime.$probe.withValue(probe) {
        run.snap(probe.base, probe.mode, width: 140) { probe.build() }
    }
}

@MainActor
private func checkRelease(_ boundary: LiveLifetimeProbe.Boundary) {
    #expect(boundary.liveHosts == 0 && boundary.liveWindows == 0 && boundary.liveSentinels == 0)
    #expect(boundary.trialState == nil)
}

@MainActor
private func checkLifetimeState(_ probe: LiveLifetimeProbe, prior: NSAppearance, writes: Bool) throws {
    let returned = probe.boundary()
    let restoredExactly = NSApplication.shared.appearance === prior
    let placed = try #require(probe.placement)
    let restoring = try #require(probe.restoration)
    print("LIFETIME-LIVE state=\(probe.state) mode=\(placed.trialMode?.rawValue ?? "unset") trial=\(placed.trialState ?? "unset") "
          + "attached=\(placed.attached) visible=\(placed.visible) scale=\(placed.scale) points=\(placed.points) "
          + "events=\(probe.events) dark_bodies=\(probe.darkBodies) light_bodies=\(probe.lightBodies) "
          + "at_restore=\(restoring) on_return=\(returned) restored_exactly=\(restoredExactly)")
    #expect(probe.events == (writes ? ["build", "place", "write", "restore"] : ["build", "place", "restore"]))
    #expect(placed.attached && !placed.visible && placed.scale == 2)
    #expect(placed.points.width.isFinite && placed.points.width > 0)
    #expect(placed.points.height.isFinite && placed.points.height > 0)
    #expect(placed.appearance == probe.appearance && placed.trialState == probe.state && placed.trialMode == .candidate)
    #expect(probe.placementSentinelInitiallyLive)
    #expect(probe.writeSentinelInitiallyLive == writes)
    #expect((probe.mode == "dark" ? probe.darkBodies : probe.lightBodies) > 0)
    #expect(restoring.appearance == probe.appearance)
    #expect(restoredExactly)
    checkRelease(restoring)
    checkRelease(returned)
    #expect(returned.bodies == restoring.bodies)
}

@MainActor
private func checkRetiredStates(_ probes: [LiveLifetimeProbe], phase: String) {
    for probe in probes {
        let observed = probe.boundary()
        print("LIFETIME-LIVE state=\(probe.state) phase=\(phase) boundary=\(observed)")
        checkRelease(observed)
        #expect(observed.bodies == probe.restoration?.bodies)
    }
}

@MainActor
private func changeAppearanceAfterRetirement(_ probes: [LiveLifetimeProbe]) throws {
    let previous = NSApplication.shared.appearance
    defer { NSApplication.shared.appearance = previous }
    let opposite = try #require(NSAppearance(named: .aqua))
    NSApplication.shared.appearance = opposite
    let slice = Double(SnapshotReadiness.nanoseconds(SnapshotReadiness.slice)) / 1_000_000_000
    for _ in 0..<3 { CFRunLoopRunInMode(.defaultMode, slice, true) }
    checkRetiredStates(probes, phase: "opposite appearance plus three turns")
}

private func lifetimeOutputURL() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("snapshot-lifetime-\(UUID().uuidString)")
}

@MainActor
private func checkLifetimePNG(_ probe: LiveLifetimeProbe, in out: URL) throws -> Data {
    let placed = try #require(probe.placement)
    let bytes = try Data(contentsOf: out.appendingPathComponent("current/\(probe.state).png"))
    let image = try #require(NSBitmapImageRep(data: bytes)?.cgImage)
    let width = try #require(Int(exactly: (placed.points.width * placed.scale).rounded()))
    let height = try #require(Int(exactly: (placed.points.height * placed.scale).rounded()))
    print("LIFETIME-LIVE state=\(probe.state) pixels=\(image.width)x\(image.height) bytes=\(bytes.count)")
    #expect(!bytes.isEmpty && !cgImageIsUniform(image))
    #expect(abs(image.width - width) <= 1 && abs(image.height - height) <= 1)
    return bytes
}

@MainActor
private func checkSuccessfulLifetimeRun(prior: NSAppearance) throws {
    let out = lifetimeOutputURL()
    defer { try? FileManager.default.removeItem(at: out) }
    let run = try SnapshotRun(out: out)
    let probes = [LiveLifetimeProbe("lifetime-first", "dark"), LiveLifetimeProbe("lifetime-second", "light"),
                  LiveLifetimeProbe("lifetime-third", "dark")]
    for (index, probe) in probes.enumerated() {
        renderLifetimeState(probe, in: run)
        try checkLifetimeState(probe, prior: prior, writes: true)
        checkRetiredStates(Array(probes.prefix(index)), phase: "after \(probe.state)")
    }
    try run.finish()
    let rows = try String(contentsOf: out.appendingPathComponent("rendered.tsv"), encoding: .utf8)
    #expect(rows == probes.map { "\($0.state)\tok\n" }.joined() + "# complete 3 states\n")
    let names = try FileManager.default.contentsOfDirectory(atPath: out.appendingPathComponent("current").path)
    #expect(names.sorted() == probes.map { "\($0.state).png" }.sorted())
    let files = try probes.map { try checkLifetimePNG($0, in: out) }
    #expect(files[0] == files[2])
    #expect(files[0] != files[1] && files[2] != files[1])
    try changeAppearanceAfterRetirement(probes)
    #expect(NSApplication.shared.appearance === prior)
    checkRetiredStates(probes, phase: "after opposite appearance restored")
}

@MainActor
private func checkFailedLifetimeRun(_ failure: LifetimeFailure, prior: NSAppearance) throws {
    let out = lifetimeOutputURL()
    defer { try? FileManager.default.removeItem(at: out) }
    let run = try SnapshotRun(out: out)
    let probe = LiveLifetimeProbe("lifetime-\(failure)-failure", "dark", failure: failure)
    var retired: [LiveLifetimeProbe] = []
    let filename = "\(probe.state).png"
    if failure == .write {
        let earlier = LiveLifetimeProbe("lifetime-before-write-failure", "light")
        renderLifetimeState(earlier, in: run)
        try checkLifetimeState(earlier, prior: prior, writes: true)
        _ = try checkLifetimePNG(earlier, in: out)
        retired.append(earlier)
        try FileManager.default.createDirectory(at: out.appendingPathComponent("current/\(filename)"),
                                                withIntermediateDirectories: false)
    }

    let prefix = "\(probe.state): snapshot failed, run stopped: "
    let injected = failure.injectedError
    let cause = Mutex<String?>(nil)
    withKnownIssue("The selected state records its deliberate \(failure) failure") {
        renderLifetimeState(probe, in: run)
    } matching: { issue in
        guard case .unconditional = issue.kind, let message = issue.comments.first?.rawValue,
              issue.comments.count == 1, message.hasPrefix(prefix) else { return false }
        let diagnostic = String(message.dropFirst(prefix.count))
        if let injected {
            guard diagnostic == injected else { return false }
        } else {
            let target = out.appendingPathComponent("current/\(filename)").path
            guard diagnostic.hasPrefix("Error Domain=NSCocoaErrorDomain Code=512 "),
                  SnapshotWriteCause.matches(diagnostic, finalPath: target),
                  diagnostic.contains(#/NSUnderlyingError=[^{]*\{Error Domain=NSPOSIXErrorDomain Code=21 /#)
            else { return false }
        }
        return cause.withLock { first in
            guard first == nil else { return false }
            first = diagnostic
            return true
        }
    }
    try checkLifetimeState(probe, prior: prior, writes: failure == .write)
    retired.append(probe)
    let diagnostic = try #require(cause.withLock { $0 })

    let skipped = LiveLifetimeProbe("lifetime-after-\(failure)-failure", "light")
    renderLifetimeState(skipped, in: run)
    #expect(skipped.events.isEmpty)
    #expect(NSApplication.shared.appearance === prior)
    checkRetiredStates(retired, phase: "after stopped state")
    let finishError = #expect(throws: WindowCaptureError.self) { try run.finish() }
    let expected = "snapshot run stopped at \(probe.state): \(diagnostic); rendered.tsv not written"
    #expect(finishError?.description == expected)
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: out.path)
    #expect(leftovers.isEmpty)
    print("LIFETIME-LIVE state=\(probe.state) skipped_events=\(skipped.events) "
          + "finish=\(finishError?.description ?? "no error") leftovers=\(leftovers)")
    try changeAppearanceAfterRetirement(retired)
    #expect(NSApplication.shared.appearance === prior)
    checkRetiredStates(retired, phase: "after opposite appearance restored")
}
