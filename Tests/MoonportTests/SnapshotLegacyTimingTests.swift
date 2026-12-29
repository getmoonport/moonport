import Foundation
import Testing

private enum LegacyCaptureError: Error {
    case sentinel
}

extension SerialTests {
    @Suite
    struct SnapshotLegacyTimingTests {
        @Test @MainActor
        func legacyCaptureSuccess() throws {
            let state = "fixture-legacy-ok"
            let sentinel = Data([0x11, 0x22, 0x33])
            var instant = ContinuousClock.now
            var calls: [String] = []

            #expect(SnapshotReadiness.current == nil)
            let result = try SnapshotReadiness.withState(state, modeValue: "legacy") {
                let trial = try #require(SnapshotReadiness.current)
                #expect(trial.mode == .legacy && trial.state == state)
                trial.recordLegacy(elapsed: .nanoseconds(1_234_567_890))
                return trial.captureLegacy(now: {
                    calls.append("clock")
                    return instant
                }) {
                    calls.append("read")
                    instant = instant.advanced(by: .nanoseconds(250_000_007))
                    return sentinel
                }
            }
            #expect(result == sentinel)
            #expect(calls == ["clock", "read", "clock"])
            #expect(SnapshotReadiness.current == nil)
        }

        @Test @MainActor
        func legacyCaptureFailure() {
            let state = "fixture-legacy-fail"
            let instant = ContinuousClock.now
            let sentinel = LegacyCaptureError.sentinel
            var calls: [String] = []

            #expect(SnapshotReadiness.current == nil)
            do {
                _ = try SnapshotReadiness.withState(state, modeValue: "legacy") {
                    let trial = try #require(SnapshotReadiness.current)
                    #expect(trial.mode == .legacy && trial.state == state)
                    trial.recordLegacy(elapsed: .nanoseconds(1_234_567_890))
                    return try trial.captureLegacy(now: {
                        calls.append("clock")
                        return instant
                    }) {
                        calls.append("read")
                        throw sentinel
                    }
                }
                Issue.record("legacy capture returned after the injected read threw")
            } catch {
                #expect(error as? LegacyCaptureError == sentinel)
            }
            #expect(calls == ["clock", "read"])
            #expect(SnapshotReadiness.current == nil)
        }
    }
}
