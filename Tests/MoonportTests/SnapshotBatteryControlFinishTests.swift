import AppKit
import SwiftUI
import Synchronization
import Testing
@testable import Moonport

extension SerialTests {
    @Test(.enabled(if: batteryControlFinishEnabled()))
    @MainActor
    func batteryControlFinishPreservesFirstFailure() throws {
        for stopped in [false, true] {
            for cleanupThrows in [false, true] {
                try checkBatteryControlFinish(stopped: stopped, cleanupThrows: cleanupThrows)
            }
        }
    }
}

private func batteryControlFinishEnabled() -> Bool {
    let env = ProcessInfo.processInfo.environment
    return env[SnapshotReadiness.environmentKey] == "invalid"
        && env["MACDASH_SNAPSHOTS_ONLY"] == "fixture-selected-*"
        && env["MACDASH_LIVE"] == nil && env["MACDASH_SNAPSHOTS"] == nil
}

@MainActor
private func checkBatteryControlFinish(stopped: Bool, cleanupThrows: Bool) throws {
    let files = FileManager.default
    let out = files.temporaryDirectory.appendingPathComponent("moonport-battery-control-\(UUID().uuidString)")
    try files.createDirectory(at: out, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: out) }

    let run = try SnapshotRun(out: out)
    let current = out.appendingPathComponent("current")
    let sentinel = current.appendingPathComponent("sentinel")
    let contents = "Battery control finish sentinel"
    try contents.write(to: sentinel, atomically: true, encoding: .utf8)

    let state = "fixture-selected-control-dark"
    let cause = "invalid MACDASH_SNAPSHOT_READINESS=invalid for fixture-selected-control-dark"
    if stopped {
        try stopBatteryControlRun(run, state: state, cause: cause)
    }

    let cleanupCause = "Battery raw directory sentinel: injected removal failure"
    var closeCalls = 0
    var reports: [String] = []
    var error: (any Error)?
    do {
        try run.finishAfterCleanup({
            closeCalls += 1
            #expect(try files.contentsOfDirectory(atPath: out.path) == ["current"])
            #expect(try String(contentsOf: sentinel, encoding: .utf8) == contents)
            if cleanupThrows {
                throw WindowCaptureError(description: cleanupCause)
            }
        }, report: { reports.append($0) })
    } catch let failure {
        error = failure
    }

    let remaining = try files.contentsOfDirectory(atPath: out.path).sorted()
    print("BATTERY-CONTROL-FINISH stopped=\(stopped) cleanupThrows=\(cleanupThrows) diagnostic=\(error.map { String(describing: $0) } ?? "none") reports=\(reports) remaining=\(remaining)")
    #expect(closeCalls == 1)
    #expect(reports == (stopped && cleanupThrows ? ["SNAPSHOT-CLEANUP secondary: \(cleanupCause)"] : []))
    let diagnostic = (error as? WindowCaptureError)?.description
    if stopped {
        #expect(diagnostic == "snapshot run stopped at \(state): \(cause); rendered.tsv not written")
        #expect(remaining.isEmpty)
    } else {
        #expect(try files.contentsOfDirectory(atPath: current.path) == ["sentinel"])
        #expect(try String(contentsOf: sentinel, encoding: .utf8) == contents)
        if cleanupThrows {
            #expect(diagnostic == cleanupCause)
            #expect(remaining == ["current"])
        } else {
            #expect(error == nil)
            #expect(remaining == ["current", "rendered.tsv", "timing.txt"])
            let rendered = try String(contentsOf: out.appendingPathComponent("rendered.tsv"), encoding: .utf8)
            #expect(rendered == "# only: fixture-selected-*\n# complete 0 states (filtered)\n")
            let timing = try String(contentsOf: out.appendingPathComponent("timing.txt"), encoding: .utf8)
            #expect(timing.hasPrefix("render_seconds: "))
            #expect(timing.split(separator: "\n", omittingEmptySubsequences: false).count == 2 && timing.hasSuffix("\n"))
        }
    }
}

@MainActor
private func stopBatteryControlRun(_ run: SnapshotRun, state: String, cause: String) throws {
    let appearance = NSApplication.shared.appearance
    let trial = SnapshotReadiness.current
    defer {
        #expect(NSApplication.shared.appearance === appearance)
        #expect(SnapshotReadiness.current?.state == trial?.state && SnapshotReadiness.current?.mode == trial?.mode)
    }
    var builds = 0
    let consumed = Mutex(false)
    try SnapshotReadiness.withState("battery-control-prior", modeValue: "legacy") {
        withKnownIssue("The selected control fixture records its deliberate invalid readiness failure") {
            run.snap("fixture-selected-control", "dark", width: 320) {
                builds += 1
                Issue.record("The invalid control fixture must fail before it builds")
                return EmptyView()
            }
        } matching: { issue in
            guard case .unconditional = issue.kind, issue.comments.count == 1,
                  issue.comments.first?.rawValue == "\(state): snapshot failed, run stopped: \(cause)"
            else { return false }
            return consumed.withLock { matched in
                guard !matched else { return false }
                matched = true
                return true
            }
        }
        #expect(NSApplication.shared.appearance === appearance)
        #expect(SnapshotReadiness.current?.state == "battery-control-prior" && SnapshotReadiness.current?.mode == .legacy)
    }
    #expect(consumed.withLock { $0 })
    #expect(builds == 0)
}
