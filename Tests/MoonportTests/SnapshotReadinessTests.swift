import AppKit
import SwiftUI
import Testing

private struct ReadinessProbeError: Error {}

@MainActor
private final class ReadinessProbe {
    enum Sample {
        case bytes(Data)
        case failure
    }

    var instant = ContinuousClock.now
    var observationCount = 0
    var positionCount = 0
    var captureCount = 0
    var refits: [CGSize] = []
    var dirtyTurns: Set<Int> = []
    var fitChanges: [Int: CGFloat] = [:]
    var childChanges: [Int: CGFloat] = [:]
    var turnIDs: [Int: Int] = [:]
    var positionTurns: [Int] = []
    var sampleTurns: [Int] = []
    var samples: [Sample] = [.bytes(Data([1])), .bytes(Data([1]))]
    var churn = false
    var turnTime = Duration.milliseconds(10)
    let captureIntervals: [Duration] = [.seconds(5), .seconds(7)]

    func run() throws -> SnapshotReadiness.Verified {
        try SnapshotReadiness.verify(start: instant, now: { self.instant }, next: { slice in
            #expect(slice > .zero && slice <= SnapshotReadiness.slice)
            self.observationCount += 1
            let index = self.observationCount
            self.instant = self.instant.advanced(by: self.turnTime)
            let point: CGFloat = self.positionCount > 0 ? 50 : 0
            let fit = self.fitChanges.keys.filter { $0 <= index }.max().flatMap { self.fitChanges[$0] } ?? 100
            let child = self.churn ? CGFloat(index)
                : self.childChanges.keys.filter { $0 <= index }.max().flatMap { self.childChanges[$0] } ?? 1
            let geometry = SnapshotReadiness.Geometry(
                fitting: CGSize(width: fit, height: 100),
                windowFrame: CGRect(x: point, y: point, width: 100, height: 100),
                hostBounds: CGRect(x: 0, y: 0, width: 100, height: 100),
                scale: 2, views: [[child]], layers: [[0]]
            )
            return SnapshotReadiness.Observation(turn: self.turnIDs[index] ?? index, geometry: geometry,
                                                 dirty: self.dirtyTurns.contains(index))
        }, refit: { self.refits.append($0) }, position: {
            self.positionCount += 1
            self.positionTurns.append(self.observationCount)
        }, readSample: { width, height in
            #expect(width == 200 && height == 200)
            let index = self.captureCount
            self.captureCount += 1
            self.sampleTurns.append(self.observationCount)
            self.instant = self.instant.advanced(by: self.captureIntervals[index])
            switch self.samples[index] {
            case .bytes(let bytes): return bytes
            case .failure: throw ReadinessProbeError()
            }
        })
    }
}

extension SerialTests {
    @Suite
    struct SnapshotReadinessTests {
        @Test @MainActor
        func fittingChangeResetsStreak() throws {
            let probe = ReadinessProbe()
            probe.fitChanges[4] = 101
            _ = try probe.run()
            #expect(probe.refits.map(\.width) == [100, 101])
            #expect(probe.positionTurns == [7])
        }

        @Test @MainActor
        func childOnlyChangeResetsStreak() throws {
            let probe = ReadinessProbe()
            probe.childChanges[4] = 10
            _ = try probe.run()
            #expect(probe.refits.count == 1)
            #expect(probe.positionTurns == [6])
        }

        @Test @MainActor
        func repeatedTurnCannotAdvanceStreak() throws {
            let probe = ReadinessProbe()
            probe.turnIDs = [3: 2, 4: 2]
            _ = try probe.run()
            #expect(probe.positionTurns == [6])
        }

        @Test @MainActor
        func cleanTreeReturnsSecondSampleAndExcludesCaptureTimes() throws {
            let probe = ReadinessProbe()
            probe.dirtyTurns = [1, 2, 3]
            let value = try probe.run()
            #expect(probe.positionTurns == [6])
            #expect(probe.sampleTurns == [7, 8])
            #expect(probe.captureCount == 2)
            #expect(value.stableTurns == 3)
            #expect(value.first == value.second && value.second == Data([1]))
            #expect(value.captureTimes == probe.captureIntervals)
            #expect(value.readiness == .milliseconds(90))
        }

        @Test @MainActor
        func invalidationAfterPositionRestartsStabilization() throws {
            let probe = ReadinessProbe()
            probe.dirtyTurns = [5]
            _ = try probe.run()
            #expect(probe.positionTurns == [4, 8])
            #expect(probe.sampleTurns == [9, 10])
        }

        @Test @MainActor
        func churnExpiresWithoutCapture() {
            let probe = ReadinessProbe()
            probe.churn = true
            probe.turnTime = .milliseconds(100)
            #expect(throws: WindowCaptureError.self) { try probe.run() }
            #expect(probe.captureCount == 0)
            #expect(probe.observationCount == 12)
        }

        @Test @MainActor
        func changedGeometryAfterEitherSampleFails() {
            for change in [6, 7] {
                let probe = ReadinessProbe()
                probe.childChanges[change] = 2
                #expect(throws: WindowCaptureError.self) { try probe.run() }
                #expect(probe.captureCount == change - 5)
                #expect(probe.observationCount == change)
            }
        }

        @Test @MainActor
        func unequalSamplesFailWithoutRetry() {
            let probe = ReadinessProbe()
            probe.samples[1] = .bytes(Data([2]))
            #expect(throws: WindowCaptureError.self) { try probe.run() }
            #expect(probe.sampleTurns == [5, 6])
        }

        @Test @MainActor
        func deadlineBetweenSamplesSuppressesSecondCapture() {
            let probe = ReadinessProbe()
            probe.turnTime = .milliseconds(200)
            #expect(throws: WindowCaptureError.self) { try probe.run() }
            #expect(probe.sampleTurns == [5])
            #expect(probe.observationCount == 6)
        }

        @Test @MainActor
        func failedCaptureSuppressesFurtherReads() {
            for index in 0...1 {
                let probe = ReadinessProbe()
                probe.samples[index] = .failure
                #expect(throws: WindowCaptureError.self) { try probe.run() }
                #expect(probe.captureCount == index + 1)
                #expect(probe.observationCount == 5 + index)
            }
        }

        @Test @MainActor
        func trialBindingValidatesAndRestoresState() throws {
            #expect(SnapshotReadiness.current == nil)
            let unbound = try SnapshotReadiness.withState("unbound", modeValue: nil) {
                SnapshotReadiness.current?.state
            }
            #expect(unbound == nil)
            for invalid in ["invalid", ""] {
                #expect(throws: WindowCaptureError.self) {
                    try SnapshotReadiness.withState("invalid", modeValue: invalid) {
                        Issue.record("invalid trial ran its render")
                    }
                }
            }
            try SnapshotReadiness.withState("outer", modeValue: "legacy") {
                #expect(SnapshotReadiness.current?.mode == .legacy)
                #expect(throws: ReadinessProbeError.self) {
                    try SnapshotReadiness.withState("inner", modeValue: "candidate") {
                        #expect(SnapshotReadiness.current?.mode == .candidate)
                        #expect(SnapshotReadiness.current?.state == "inner")
                        throw ReadinessProbeError()
                    }
                }
                #expect(SnapshotReadiness.current?.state == "outer")
            }
            #expect(SnapshotReadiness.current == nil)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACDASH_LIVE"] == "1"))
    @MainActor
    func liveCanarySnapshotReadiness() throws {
        let view = HStack(spacing: 0) { Color.red; Color.blue }
            .frame(width: 140, height: 100)
            .transaction { $0.disablesAnimations = true }
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.hasShadow = false
        let content = NSView(frame: .zero)
        window.contentView = content
        content.addSubview(hosting)
        func place(_ size: CGSize) {
            window.setContentSize(size)
            hosting.frame = CGRect(origin: .zero, size: size)
            hosting.layoutSubtreeIfNeeded()
        }
        func strip(_ layer: CALayer) {
            layer.removeAllAnimations()
            for child in layer.sublayers ?? [] { strip(child) }
        }
        let fitting = hosting.fittingSize
        place(fitting)
        var report: SnapshotReadiness.Verified?
        let png = try SnapshotReadiness.capture(hosting: hosting, window: window, place: place,
                                                report: { report = $0 }) {
            strip(content.layer!)
        }
        let evidence = try #require(report)
        let first = try #require(NSBitmapImageRep(data: evidence.first)?.cgImage)
        let second = try #require(NSBitmapImageRep(data: evidence.second)?.cgImage)
        let geometry = evidence.geometry
        let points = geometry.windowFrame.size
        let pixels = try #require(geometry.pixels)
        let times = evidence.captureTimes.map(SnapshotReadiness.nanoseconds)
        print("READINESS-LIVE scale=\(geometry.scale) fit=\(geometry.fitting) points=\(points) "
            + "stable_turns=\(evidence.stableTurns) pixels=\(first.width)x\(first.height),\(second.width)x\(second.height) "
            + "bytes=\(evidence.first.count),\(evidence.second.count) "
            + "readiness_ns=\(SnapshotReadiness.nanoseconds(evidence.readiness)) capture_ns=\(times)")
        #expect(geometry.scale == 2 && geometry.isFinite)
        #expect(geometry.fitting.width > 0 && geometry.fitting.height > 0)
        #expect(points.width > 0 && points.height > 0)
        #expect(evidence.stableTurns >= 3)
        for image in [first, second] {
            #expect(abs(image.width - pixels.width) <= 1 && abs(image.height - pixels.height) <= 1)
            #expect(!cgImageIsUniform(image))
        }
        #expect(!png.isEmpty && png == evidence.second && evidence.first == evidence.second)
        #expect(evidence.readiness >= .zero && evidence.readiness <= SnapshotReadiness.budget)
        #expect(times.count == 2 && times.allSatisfy { $0 >= 0 })

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["swift", "tools/visual/SnapshotReadinessCheck.swift", "--live-canary"]
        process.currentDirectoryURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        print(String(decoding: bytes, as: UTF8.self))
        #expect(process.terminationReason == .exit && process.terminationStatus == 0)
    }
}
