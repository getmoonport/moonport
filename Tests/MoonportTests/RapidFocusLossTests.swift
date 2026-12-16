import AppKit
import Testing
@testable import Moonport

extension SerialTests {
    @MainActor @Suite struct RapidFocusLossTests {
        @Test func revokeWithoutRender() throws {
            _ = NSApplication.shared
            let interactions = SocPageInteractions()
            let first = SocPageInput()
            let second = SocPageInput()
            var stops: [CGFloat?] = []
            defer {
                interactions.detach(first)
                interactions.detach(second)
            }

            interactions.attach(first) { stops.append($0) }
            let geometry = SocPageScroll(y: 37, limit: 80, laidOut: true)
            interactions.scrollY = 37
            interactions.scrollGeometry = geometry
            let old = interactions.inputLoss
            let since = Date(timeIntervalSince1970: 100)
            let request = SocWarningFocus.Request(serial: 7, since: since)
            first.beginPulse(.procs, interactions: interactions, loss: old)
            first.monitorPulse(.procs, interactions: interactions, loss: old, eligible: { true })
            first.requestWarning(serial: 7, since: since, interactions: interactions, loss: old)
            let expansion = UUID()
            first.expansionScroll = expansion
            interactions.scrollAnimation = expansion
            interactions.scrolling = true

            try #require(interactions.accepts(first, loss: old))
            try #require(first.pulse == .procs)
            let originalTask = try #require(first.pulseTask)
            try #require(!originalTask.isCancelled)
            try #require(first.pulseMonitor != nil && first.warningInputMonitor != nil)
            try #require(first.warningFocus.request == request)
            try #require(first.expansionScroll == expansion && interactions.scrollAnimation == expansion)
            try #require(interactions.scrolling && !interactions.userScrolling && stops.isEmpty)

            interactions.revokeInput()

            #expect(interactions.inputLoss == old &+ 1)
            #expect(interactions.pageInput === first && !interactions.accepts(first, loss: old))
            #expect(first.pulse == nil && first.pulseTask == nil && originalTask.isCancelled)
            #expect(first.pulseMonitor == nil && first.warningInputMonitor == nil)
            #expect(first.warningFocus.request == nil && first.expansionScroll == nil)
            #expect(interactions.scrollAnimation == nil && !interactions.scrolling && !interactions.userScrolling)
            #expect(stops == [37])
            #expect(interactions.scrollY == 37 && interactions.scrollGeometry == geometry)

            first.beginPulse(.procs, interactions: interactions, loss: old)
            first.monitorPulse(.procs, interactions: interactions, loss: old, eligible: { true })
            first.requestWarning(serial: 7, since: since, interactions: interactions, loss: old)
            #expect(first.pulse == nil && first.pulseTask == nil && first.pulseMonitor == nil)
            #expect(first.warningFocus.request == nil && first.warningInputMonitor == nil)

            let current = interactions.inputLoss
            first.beginPulse(.procs, interactions: interactions, loss: current)
            first.monitorPulse(.procs, interactions: interactions, loss: current, eligible: { true })
            first.requestWarning(serial: 7, since: since, interactions: interactions, loss: current)
            let freshTask = try #require(first.pulseTask)
            try #require(!freshTask.isCancelled && first.pulse == .procs)
            try #require(first.pulseMonitor != nil && first.warningInputMonitor != nil)
            try #require(first.warningFocus.request == request)
            first.monitorPulse(nil, interactions: interactions, loss: old, eligible: { true })
            try #require(first.pulseMonitor != nil)
            let delivered = first.warningFocus.take(serial: 7, since: since, revealed: since, visible: true)
            try #require(delivered)
            let repeated = first.warningFocus.take(serial: 7, since: since, revealed: since, visible: true)
            #expect(!repeated)
            first.cancelWarning()

            interactions.userScrolling = true
            interactions.scrolling = true
            first.expansionScroll = UUID()
            interactions.scrollAnimation = nil
            interactions.revokeInput()

            #expect(first.expansionScroll == nil && interactions.scrollAnimation == nil)
            #expect(stops == [37, nil])
            #expect(interactions.scrolling && interactions.userScrolling)
            #expect(interactions.scrollY == 37 && interactions.scrollGeometry == geometry)
            #expect(first.pulse == nil && first.pulseTask == nil && freshTask.isCancelled)
            #expect(first.pulseMonitor == nil && first.warningInputMonitor == nil)

            interactions.attach(second) { _ in }
            let successorLoss = interactions.inputLoss
            second.requestWarning(serial: 7, since: since, interactions: interactions, loss: successorLoss)
            let successorAnimation = UUID()
            interactions.scrollAnimation = successorAnimation
            interactions.scrolling = true
            interactions.userScrolling = false
            interactions.detach(first)
            first.requestWarning(serial: 7, since: since, interactions: interactions, loss: successorLoss)
            try #require(first.warningFocus.request == nil && first.warningInputMonitor == nil)
            try #require(interactions.accepts(second, loss: successorLoss))
            try #require(second.warningFocus.request == request && second.warningInputMonitor != nil)
            try #require(interactions.scrollAnimation == successorAnimation)
            try #require(interactions.scrolling && !interactions.userScrolling)

            interactions.revokeInput()

            #expect(second.warningFocus.request == nil && second.warningInputMonitor == nil)
            #expect(interactions.scrollAnimation == nil && !interactions.scrolling && !interactions.userScrolling)
        }
    }
}
