import Foundation
import Testing

@MainActor
func waitForSocView(_ pump: (TimeInterval) -> Void, until ready: () -> Bool) {
    let deadline = ContinuousClock.now + .seconds(0.6)
    var consecutive = 0
    repeat {
        pump(0.02)
        consecutive = ready() ? consecutive + 1 : 0
        if consecutive == 2 { return }
    } while ContinuousClock.now < deadline
    Issue.record("Timed out waiting for the SoC view")
}
