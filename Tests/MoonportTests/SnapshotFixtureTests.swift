import AppKit
import SwiftUI
import Synchronization
import Testing
@testable import Moonport

private let fixtureModes = ["dark", "light"]
private let processFixtureFilters = SnapshotProcessCards.Card.allCases.flatMap { card in
    fixtureModes.map { card.name(in: $0) }
}

extension SerialTests {
    @Suite
    struct SnapshotFixtureTests {
        @Test @MainActor
        func cleanupRestoresInReverseOnce() {
            let cleanup = SnapshotFixtureCleanup()
            cleanup.restore()
            var order: [Int] = []
            cleanup.register { order.append(1) }
            cleanup.register { order.append(2) }
            cleanup.restore()
            #expect(order == [2, 1])
            cleanup.restore()
            #expect(order == [2, 1])
        }

        @Test(.enabled(if: ProcessInfo.processInfo.environment[SnapshotReadiness.environmentKey] == "candidate"
                       && ProcessInfo.processInfo.environment["MACDASH_SNAPSHOTS_ONLY"] == "fixture-selected-*"))
        @MainActor
        func selectedSetupFailureStopsRun() throws {
            try checkFixtureFailure(.setup)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACDASH_LIVE"] == "1"
                   && ProcessInfo.processInfo.environment[SnapshotReadiness.environmentKey] == "candidate"))
    @MainActor
    func liveCanarySnapshotFixtureFailures() throws {
        let environment = ProcessInfo.processInfo.environment
        try #require(environment["MACDASH_SNAPSHOTS_ONLY"] == nil, "inherited snapshot filter")
        try #require(environment["MACDASH_SNAPSHOTS"] == nil, "inherited snapshot output")
        try checkFixtureFailure(.placement)
        try checkFixtureFailure(.write)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACDASH_LIVE"] == "1"
                   && ProcessInfo.processInfo.environment[SnapshotReadiness.environmentKey] == "candidate"
                   && SnapshotEnv.outDir != nil && SnapshotEnv.onlyPatterns == processFixtureFilters))
    @MainActor
    func liveCanarySnapshotFixtureOrder() throws {
        let environment = ProcessInfo.processInfo.environment
        let out = try #require(SnapshotEnv.outDir)
        let fixedHome = try #require(environment["CFFIXED_USER_HOME"])
        let realHome = try #require(getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) })
        let home = NSHomeDirectory()
        func canonical(_ path: String) -> URL {
            URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        }
        try #require(fixedHome.hasPrefix("/") && canonical(fixedHome) == canonical(home), "fixed home is ineffective")
        try #require(!realHome.isEmpty && canonical(home) != canonical(realHome) && canonical(home) != canonical(out.path),
                     "isolated home must differ from the account home and snapshot output")
        let prior = NSApplication.shared.appearance
        let priorScope = FixtureScope()
        let probe = ProcessFixtureProbe()
        try SnapshotProcessCards.$observer.withValue(probe) {
            try SnapshotLifetime.$probe.withValue(probe) {
                try SerialTests.SnapshotTests().contentStates()
            }
        }
        let expected = fixtureModes.flatMap { mode in
            SnapshotProcessCards.Card.allCases.reversed().map { $0.name(in: mode) }
        }
        #expect(probe.states == expected)
        #expect(probe.prepares == 4 && probe.builds == 4 && probe.cleanups == 4)
        #expect(probe.placements == 4 && probe.writes == 4)
        #expect(probe.scales == [2, 2, 2, 2])
        #expect(probe.model == nil && probe.host == nil && probe.window == nil)
        #expect(NSApplication.shared.appearance === prior)
        #expect(FixtureScope() == priorScope)
        let expectedRows = expected.map { "\($0)\tok" } + processFixtureFilters.map { "# only: \($0)" }
            + ["# complete 4 states (filtered)"]
        let rows = try String(contentsOf: out.appendingPathComponent("rendered.tsv"), encoding: .utf8)
        #expect(rows == expectedRows.joined(separator: "\n") + "\n")
        let current = out.appendingPathComponent("current")
        let filenames = try FileManager.default.contentsOfDirectory(atPath: current.path)
        #expect(filenames.sorted() == expected.map { "\($0).png" }.sorted())
        print("FIXTURE-ORDER readiness=candidate home=\(home) fixed_home=\(fixedHome) filters=\(processFixtureFilters) "
              + "scale=\(probe.scales) \(SnapshotEnv.localeReport())")
        for state in expected {
            let file = current.appendingPathComponent("\(state).png")
            let bytes = try Data(contentsOf: file).count
            let fileSize = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
            #expect(bytes > 0 && bytes == fileSize)
            print("FIXTURE-ORDER state=\(state) bytes=\(bytes) file_bytes=\(fileSize ?? 0)")
        }
    }
}

private struct FixtureScope: Equatable {
    let appearance: NSAppearance.Name?
    let state: String?
    let mode: SnapshotReadiness.Mode?

    @MainActor
    init() {
        appearance = NSApplication.shared.appearance?.name
        state = SnapshotReadiness.current?.state
        mode = SnapshotReadiness.current?.mode
    }
}

private enum FixtureFailure: String {
    case setup = "error"
    case placement, write

    var injectedCause: String? {
        switch self {
        case .setup: "fixture canary deliberate throw after partial preparation"
        case .placement: "fixture canary deliberate throw after attached placement"
        case .write: nil
        }
    }
}

private final class SyntheticSnapshotFixture {
    let accent = Color.yellow
}

@MainActor
private final class FixtureFailureProbe: SnapshotLifetime.Probe {
    let failure: FixtureFailure
    let countingCallback: Bool
    var events: [String] = []
    var incomingHits = 0
    var replacementHits = 0
    var callbackRestoredAtCleanup = false
    var marker = false
    var fixtureLiveAtWrite = false
    var markerActiveAtWrite = false
    var markerActiveAtRestore = false
    var survivors: [Int] = []
    var prepareScope: FixtureScope?
    var writeScope: FixtureScope?
    var restoreScope: FixtureScope?
    var placementAttached = false
    var placementScale: CGFloat?
    var placementScope: FixtureScope?
    private weak var fixture: SyntheticSnapshotFixture?
    private weak var host: NSView?
    private weak var window: NSWindow?

    init(_ failure: FixtureFailure, settings: AppSettings) {
        self.failure = failure
        countingCallback = failure != .placement
        if countingCallback {
            settings.onAssessmentSettingsChange = { _ in self.incomingHits += 1 }
        }
    }

    func prepare(_ cleanup: SnapshotFixtureCleanup, settings: AppSettings) throws -> SyntheticSnapshotFixture {
        events.append("prepare")
        prepareScope = FixtureScope()
        let incomingMarker = marker
        cleanup.register {
            self.events.append("cleanup")
            self.marker = incomingMarker
            self.callbackRestoredAtCleanup = self.checkRestoredCallback(of: settings)
        }
        cleanup.preserveAssessmentCallback(of: settings)
        settings.onAssessmentSettingsChange = { _ in self.replacementHits += 1 }
        marker = true
        if failure == .setup, let cause = failure.injectedCause {
            throw WindowCaptureError(description: cause)
        }
        let fixture = SyntheticSnapshotFixture()
        self.fixture = fixture
        return fixture
    }

    func checkRestoredCallback(of settings: AppSettings) -> Bool {
        let hits = incomingHits
        let restored = settings.onAssessmentSettingsChange
        restored?(settings.assessmentSettings)
        return (restored != nil) == countingCallback && incomingHits - hits == (countingCallback ? 1 : 0)
    }

    func didPlace(_ host: NSView, _ window: NSWindow) throws {
        events.append("place")
        self.host = host
        self.window = window
        placementAttached = host.window === window && host.superview === window.contentView
        placementScale = window.backingScaleFactor
        placementScope = FixtureScope()
        if failure == .placement, let cause = failure.injectedCause {
            throw WindowCaptureError(description: cause)
        }
    }

    func willWrite() {
        events.append("write")
        writeScope = FixtureScope()
        fixtureLiveAtWrite = fixture != nil
        markerActiveAtWrite = marker
    }

    func willRestore() {
        events.append("restore")
        restoreScope = FixtureScope()
        markerActiveAtRestore = marker
        survivors = [fixture == nil ? 0 : 1, host == nil ? 0 : 1, window == nil ? 0 : 1]
    }
}

@MainActor
private func checkFixtureFailure(_ failure: FixtureFailure) throws {
    let out = FileManager.default.temporaryDirectory.appendingPathComponent("moonport-fixture-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: out) }
    let (defaults, name) = makeIsolatedDefaults()
    defer { removeIsolatedDefaults(defaults, name) }
    let settings = AppSettings(defaults: defaults)
    let original = NSApplication.shared.appearance
    defer { NSApplication.shared.appearance = original }
    let prior = try #require(NSAppearance(named: .aqua))
    NSApplication.shared.appearance = prior
    let run = try SnapshotRun(out: out)
    let base = "fixture-selected-\(failure.rawValue)"
    let state = "\(base)-dark"
    let target = out.appendingPathComponent("current/\(state).png")
    if failure == .write {
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
    }
    let probe = FixtureFailureProbe(failure, settings: settings)
    func snap(_ base: String, _ mode: String) {
        SnapshotLifetime.$probe.withValue(probe) {
            run.snap(base, mode, width: 140, control: {
                probe.events.append("control")
                return SyntheticSnapshotFixture()
            }, prepare: { cleanup in
                try probe.prepare(cleanup, settings: settings)
            }) { fixture in
                let _ = probe.events.append("build")
                HStack(spacing: 0) {
                    fixture.accent
                    Color.blue
                }
                .frame(width: 100, height: 60)
            }
        }
    }

    let outerScope = FixtureScope()
    try SnapshotReadiness.withState("fixture-prior", modeValue: "legacy") {
        let priorScope = FixtureScope()
        if failure == .setup {
            snap("fixture-unmatched", "light")
            #expect(probe.events.isEmpty)
            #expect(NSApplication.shared.appearance === prior && FixtureScope() == priorScope)
        }
        let diagnostic = try recordFixtureIssue(state: state, injected: failure.injectedCause, target: target) {
            snap(base, "dark")
        }
        let captureEvents = failure == .setup ? [] : ["build", "place"]
        let writeEvents = failure == .write ? ["write"] : []
        let expected = ["prepare"] + captureEvents + writeEvents + ["cleanup", "restore"]
        #expect(probe.events == expected)
        snap("fixture-selected-later", "light")
        #expect(probe.events == expected)
        #expect(probe.prepareScope?.appearance == .darkAqua && probe.restoreScope == probe.prepareScope)
        #expect(probe.prepareScope?.state == priorScope.state && probe.prepareScope?.mode == priorScope.mode)
        if failure != .setup {
            #expect(probe.placementAttached && probe.placementScale == 2)
            #expect(probe.placementScope?.appearance == .darkAqua)
            #expect(probe.placementScope?.state == state && probe.placementScope?.mode == .candidate)
        }
        if failure == .write {
            #expect(probe.fixtureLiveAtWrite && probe.markerActiveAtWrite)
            #expect(probe.writeScope == probe.prepareScope)
        }
        #expect(probe.callbackRestoredAtCleanup && probe.checkRestoredCallback(of: settings))
        #expect(probe.replacementHits == 0 && probe.incomingHits == (probe.countingCallback ? 2 : 0))
        #expect(!probe.markerActiveAtRestore && !probe.marker && probe.survivors == [0, 0, 0])
        #expect(NSApplication.shared.appearance === prior && FixtureScope() == priorScope)
        let error = #expect(throws: WindowCaptureError.self) { try run.finishIfCandidateStopped() }
        #expect(error?.description == "snapshot run stopped at \(state): \(diagnostic); rendered.tsv not written")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: out.path)
        #expect(leftovers.isEmpty)
        print("FIXTURE-FAILURE state=\(state) events=\(probe.events) scale=\(probe.placementScale ?? 0) "
              + "cause=\(diagnostic) survivors=\(probe.survivors) leftovers=\(leftovers)")
    }
    #expect(FixtureScope() == outerScope)
    #expect(NSApplication.shared.appearance === prior)
}

@MainActor
private func recordFixtureIssue(state: String, injected: String?, target: URL, _ operation: () -> Void) throws -> String {
    let prefix = "\(state): snapshot failed, run stopped: "
    let cause = Mutex<String?>(nil)
    withKnownIssue("The selected state records its deliberate fixture failure") {
        operation()
    } matching: { issue in
        guard case .unconditional = issue.kind, let message = issue.comments.first?.rawValue,
              issue.comments.count == 1, message.hasPrefix(prefix) else { return false }
        let diagnostic = String(message.dropFirst(prefix.count))
        if let injected {
            guard diagnostic == injected else { return false }
        } else {
            guard diagnostic.hasPrefix("Error Domain=NSCocoaErrorDomain Code=512 "),
                  SnapshotWriteCause.matches(diagnostic, finalPath: target.path),
                  diagnostic.contains(#/NSUnderlyingError=[^{]*\{Error Domain=NSPOSIXErrorDomain Code=21 /#)
            else { return false }
        }
        return cause.withLock { first in
            guard first == nil else { return false }
            first = diagnostic
            return true
        }
    }
    return try #require(cause.withLock { $0 })
}

@MainActor
private final class ProcessFixtureProbe: SnapshotProcessCards.Observer, SnapshotLifetime.Probe {
    let reversesOrder = true
    var prepares = 0
    var builds = 0
    var placements = 0
    var writes = 0
    var cleanups = 0
    var states: [String] = []
    var scales: [CGFloat] = []
    weak var model: AppModel?
    weak var host: NSView?
    weak var window: NSWindow?
    private weak var control: AppModel?
    private var state = ""
    private var sentinelHits = 0

    func willPrepare(_ state: String, control: AppModel, settings: AppSettings, cleanup: SnapshotFixtureCleanup) {
        #expect(model == nil && host == nil && window == nil)
        #expect(SnapshotReadiness.current == nil)
        #expect(prepares == states.count)
        self.state = state
        self.control = control
        prepares += 1
        let counting = prepares.isMultiple(of: 2)
        sentinelHits = 0
        cleanup.preserveAssessmentCallback(of: settings)
        if counting {
            settings.onAssessmentSettingsChange = { _ in self.sentinelHits += 1 }
        } else {
            settings.onAssessmentSettingsChange = nil
        }
        cleanup.register {
            let restored = settings.onAssessmentSettingsChange
            #expect((restored != nil) == counting)
            #expect(self.sentinelHits == 0)
            restored?(settings.assessmentSettings)
            #expect(self.sentinelHits == (counting ? 1 : 0))
            self.cleanups += 1
        }
    }

    func didPrepare(_ model: AppModel) {
        builds += 1
        #expect(model !== control)
        #expect(model.settings.onAssessmentSettingsChange != nil)
        self.model = model
    }

    func didPlace(_ host: NSView, _ window: NSWindow) {
        placements += 1
        #expect(placements == prepares && builds == prepares)
        #expect(model != nil && host.window === window && host.superview === window.contentView)
        #expect(SnapshotReadiness.current?.state == state && SnapshotReadiness.current?.mode == .candidate)
        self.host = host
        self.window = window
        scales.append(window.backingScaleFactor)
    }

    func willWrite() {
        writes += 1
        #expect(writes == prepares && placements == prepares)
        #expect(model != nil && cleanups == states.count)
        #expect(SnapshotReadiness.current == nil)
    }

    func willRestore() {
        #expect(model == nil && host == nil && window == nil)
        #expect(cleanups == prepares && writes == prepares)
        #expect(SnapshotReadiness.current == nil)
        #expect(NSApplication.shared.appearance?.name == (state.hasSuffix("-dark") ? .darkAqua : .aqua))
        states.append(state)
    }
}
