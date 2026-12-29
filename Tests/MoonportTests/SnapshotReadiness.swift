import AppKit
import SwiftUI

enum SnapshotReadiness {
    enum Mode: String, Sendable {
        case legacy, candidate
    }

    @MainActor
    final class Measurement {
        var elapsed: Duration?
        var captures: [Duration] = []
    }

    struct Trial: Sendable {
        let mode: Mode
        let state: String
        fileprivate let measurement: Measurement

        @MainActor
        func recordLegacy(elapsed: Duration) {
            measurement.elapsed = elapsed
        }

        @MainActor
        func captureLegacy(now: () -> ContinuousClock.Instant = { .now }, _ read: () throws -> Data) rethrows -> Data {
            let start = now()
            let data = try read()
            let end = now()
            measurement.captures = [start.duration(to: end)]
            return data
        }
    }

    @TaskLocal static var current: Trial?
    static let environmentKey = "MACDASH_SNAPSHOT_READINESS"
    static let budget = Duration.milliseconds(1200)
    static let slice = Duration.seconds(1.0 / 60)

    @MainActor
    static func withState<T>(
        _ state: String, modeValue: String? = ProcessInfo.processInfo.environment[environmentKey],
        _ render: () throws -> T
    ) throws -> T {
        guard let modeValue else { return try render() }
        guard let mode = Mode(rawValue: modeValue) else {
            throw WindowCaptureError(description: "invalid \(environmentKey)=\(modeValue) for \(state)")
        }
        let measurement = Measurement()
        let result = try $current.withValue(Trial(mode: mode, state: state, measurement: measurement), operation: render)
        if let elapsed = measurement.elapsed {
            let count = mode == .legacy ? 1 : 2
            let columns = ["SNAPSHOT-READINESS", state, mode.rawValue, String(nanoseconds(elapsed)), String(count)]
                + measurement.captures.map { String(nanoseconds($0)) }
            print(columns.joined(separator: "\t"))
        }
        return result
    }

    static func nanoseconds(_ duration: Duration) -> Int64 {
        let parts = duration.components
        return parts.seconds * 1_000_000_000 + parts.attoseconds / 1_000_000_000
    }

    struct Geometry: Equatable {
        let fitting: CGSize
        var windowFrame: CGRect
        let hostBounds: CGRect
        let scale: CGFloat
        // Entries in subtree order include the child count so a changed hierarchy also invalidates a turn.
        let views: [[CGFloat]]
        let layers: [[CGFloat]]

        var pixels: (width: Int, height: Int)? {
            guard scale == 2, windowFrame.width > 0, windowFrame.height > 0,
                  hostBounds.width > 0, hostBounds.height > 0,
                  let width = Int(exactly: (windowFrame.width * scale).rounded()),
                  let height = Int(exactly: (windowFrame.height * scale).rounded()),
                  width > 0, height > 0 else { return nil }
            return (width, height)
        }

        var isFinite: Bool {
            (Self.values(windowFrame) + Self.values(hostBounds) + [fitting.width, fitting.height, scale])
                .allSatisfy(\.isFinite)
                && views.allSatisfy { $0.allSatisfy(\.isFinite) }
                && layers.allSatisfy { $0.allSatisfy(\.isFinite) }
        }

        func difference(from previous: Self) -> String? {
            if fitting != previous.fitting { return "fitting size changed" }
            if windowFrame != previous.windowFrame { return "window frame changed" }
            if hostBounds != previous.hostBounds { return "hosting bounds changed" }
            if scale != previous.scale { return "backing scale changed" }
            if views != previous.views { return "descendant view geometry changed" }
            if layers != previous.layers { return "descendant layer geometry changed" }
            return nil
        }

        static func values(_ rect: CGRect) -> [CGFloat] {
            [rect.origin.x, rect.origin.y, rect.size.width, rect.size.height]
        }
    }

    /// Created only after a complete, guarded capture and successful cleanup.
    struct ValidatedSample {
        let window: Int
        let width: Int
        let height: Int
        let bytes: Data

        fileprivate init(window: Int, width: Int, height: Int, bytes: Data) {
            self.window = window
            self.width = width
            self.height = height
            self.bytes = bytes
        }
    }

    struct Observation {
        let turn: Int
        let geometry: Geometry
        let dirty: Bool
    }

    struct Verified {
        let stableTurns: Int
        let geometry: Geometry
        let first: Data
        let second: Data
        let readiness: Duration
        let captureTimes: [Duration]
    }

    @MainActor
    static func verify(
        start: ContinuousClock.Instant, now: () -> ContinuousClock.Instant,
        next: (Duration) throws -> Observation, refit: (CGSize) -> Void,
        position: () throws -> Void, readSample: (Int, Int) throws -> Data
    ) throws -> Verified {
        var captureTimes: [Duration] = []
        var phase = "initial layout"
        var lastDifference = "no observations yet"
        let origin = CGPoint(x: 50, y: 50)
        func elapsed() -> Duration {
            start.duration(to: now()) - captureTimes.reduce(.zero, +)
        }
        func failure(_ reason: String) -> WindowCaptureError {
            WindowCaptureError(description: "snapshot readiness \(phase) at \(nanoseconds(elapsed())) ns: \(reason)"
                + " (last difference: \(lastDifference))")
        }
        func remaining() throws -> Duration {
            let time = budget - elapsed()
            guard time > .zero else { throw failure("readiness deadline expired") }
            return time
        }
        func observe() throws -> Observation {
            let time = try remaining()
            let observation: Observation
            do { observation = try next(min(time, slice)) }
            catch { throw failure("observation failed: \(error)") }
            _ = try remaining()
            guard observation.geometry.isFinite else { throw failure("nonfinite geometry") }
            _ = try remaining()
            return observation
        }
        func validate(_ observation: Observation, after turn: Int, against expected: Geometry) -> String? {
            if observation.turn <= turn { return "no new run-loop turn" }
            if observation.dirty { return "layout or display invalidated" }
            return observation.geometry.difference(from: expected)
        }
        func sample(_ geometry: Geometry) throws -> Data {
            guard let pixels = geometry.pixels else { throw failure("invalid final dimensions or scale") }
            _ = try remaining()
            let began = now()
            let data: Data
            do {
                data = try readSample(pixels.width, pixels.height)
            } catch {
                captureTimes.append(began.duration(to: now()))
                throw failure("guarded capture failed: \(error)")
            }
            captureTimes.append(began.duration(to: now()))
            _ = try remaining()
            return data
        }

        var fit: CGSize?
        var previous: Observation?
        var stableTurns = 0
        while true {
            phase = "stabilizing layout"
            let observed = try observe()
            let geometry = observed.geometry
            if geometry.fitting != fit {
                lastDifference = "refit for fitting size \(geometry.fitting)"
                _ = try remaining()
                refit(geometry.fitting)
                _ = try remaining()
                fit = geometry.fitting
                stableTurns = 0
            } else if observed.dirty {
                lastDifference = "layout or display invalidated"
                stableTurns = 0
            } else if let previous {
                if let difference = geometry.difference(from: previous.geometry) {
                    lastDifference = difference
                    stableTurns = observed.turn > previous.turn ? 1 : 0
                } else if observed.turn > previous.turn {
                    stableTurns += 1
                } else {
                    lastDifference = "no new run-loop turn"
                }
            }
            previous = observed
            guard stableTurns >= 3 else { continue }
            guard geometry.pixels != nil else { throw failure("invalid final dimensions or scale") }

            phase = "committing final position"
            _ = try remaining()
            do { try position() }
            catch { throw failure("positioning failed: \(error)") }
            _ = try remaining()
            var expected = geometry
            expected.windowFrame.origin = origin
            let committed = try observe()
            if let difference = validate(committed, after: observed.turn, against: expected) {
                lastDifference = difference
                previous = committed
                stableTurns = 0
                continue
            }

            phase = "sample one"
            let first = try sample(committed.geometry)
            phase = "between samples"
            let between = try observe()
            if let difference = validate(between, after: committed.turn, against: expected) {
                lastDifference = difference
                throw failure("geometry unstable after sample one")
            }
            phase = "sample two"
            let second = try sample(between.geometry)
            phase = "after sample two"
            let final = try observe()
            if let difference = validate(final, after: between.turn, against: expected) {
                lastDifference = difference
                throw failure("geometry unstable after sample two")
            }
            phase = "comparing samples"
            _ = try remaining()
            guard first == second else {
                lastDifference = "guarded PNG bytes differ"
                throw failure("captures differ")
            }
            let readiness = budget - (try remaining())
            return Verified(stableTurns: stableTurns, geometry: final.geometry, first: first, second: second,
                            readiness: readiness, captureTimes: captureTimes)
        }
    }

    @MainActor
    static func capture<Content: View>(
        hosting: NSHostingView<Content>, window: NSWindow, place: (CGSize) -> Void,
        report: ((Verified) -> Void)? = nil, stripAnimations: () -> Void
    ) throws -> Data {
        let start = ContinuousClock.now
        guard let content = window.contentView else {
            throw WindowCaptureError(description: "snapshot readiness initial layout at 0 ns: missing content view")
        }
        var turn = 0
        var positioned = false

        func visitLayer(_ layer: CALayer, _ visit: (CALayer, [CALayer]) -> Void) {
            let children = layer.sublayers ?? []
            visit(layer, children)
            for child in children { visitLayer(child, visit) }
        }
        func visitView(_ view: NSView, _ visit: (NSView, [NSView]) -> Void) {
            let children = view.subviews
            visit(view, children)
            for child in children { visitView(child, visit) }
        }
        func hasPendingWork() -> Bool {
            func pendingView(_ view: NSView) -> Bool {
                if view.needsLayout || view.needsDisplay { return true }
                for child in view.subviews where pendingView(child) { return true }
                return false
            }
            func pendingLayer(_ layer: CALayer) -> Bool {
                if layer.needsLayout() || layer.needsDisplay() { return true }
                for child in layer.sublayers ?? [] where pendingLayer(child) { return true }
                return false
            }
            if pendingView(content) { return true }
            if let layer = content.layer { return pendingLayer(layer) }
            return false
        }
        func serviceLayoutAndDisplay() {
            content.layoutSubtreeIfNeeded()
            if let layer = content.layer {
                visitLayer(layer) { layer, _ in layer.layoutIfNeeded() }
            }
            window.displayIfNeeded()
            if let layer = content.layer {
                visitLayer(layer) { layer, _ in layer.displayIfNeeded() }
            }
        }
        func transform(_ t: CATransform3D) -> [CGFloat] {
            [t.m11, t.m12, t.m13, t.m14, t.m21, t.m22, t.m23, t.m24,
             t.m31, t.m32, t.m33, t.m34, t.m41, t.m42, t.m43, t.m44]
        }
        func geometry() -> Geometry {
            let fitting = hosting.fittingSize
            var views: [[CGFloat]] = []
            visitView(content) { view, children in
                let origin = view.convert(CGPoint.zero, to: view.superview)
                let x = view.convert(CGPoint(x: 1, y: 0), to: view.superview)
                let y = view.convert(CGPoint(x: 0, y: 1), to: view.superview)
                views.append(Geometry.values(view.frame) + Geometry.values(view.bounds)
                    + [origin.x, origin.y, x.x, x.y, y.x, y.y, CGFloat(children.count)])
            }
            var layers: [[CGFloat]] = []
            if let layer = content.layer {
                visitLayer(layer) { layer, children in
                    let point = layer.position
                    let anchor = layer.anchorPoint
                    layers.append(Geometry.values(layer.bounds)
                        + [point.x, point.y, layer.zPosition, anchor.x, anchor.y, layer.anchorPointZ, CGFloat(children.count)]
                        + transform(layer.transform) + transform(layer.sublayerTransform))
                }
            }
            return Geometry(fitting: fitting, windowFrame: window.frame, hostBounds: hosting.bounds,
                            scale: window.backingScaleFactor, views: views, layers: layers)
        }
        let number = window.windowNumber
        var previousSample: ValidatedSample?
        let verified = try verify(start: start, now: { .now }, next: { slice in
            // A handled source can return before AppKit drains the current turn.
            // Count only this invocation's progress, excluding nested event loops.
            var depth = 0
            var drained = false
            let phases = CFRunLoopActivity.entry.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
                | CFRunLoopActivity.exit.rawValue
            guard let observer = CFRunLoopObserverCreateWithHandler(nil, phases, true, 0, { _, phase in
                MainActor.assumeIsolated {
                    if phase == .entry { depth += 1 }
                    if depth == 1 && phase == .beforeWaiting { drained = true }
                    if phase == .exit { depth -= 1 }
                }
            }) else {
                throw WindowCaptureError(description: "cannot observe the main run loop")
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .defaultMode)
            defer { CFRunLoopObserverInvalidate(observer) }
            let result = CFRunLoopRunInMode(.defaultMode, Double(nanoseconds(slice)) / 1_000_000_000, false)
            guard result == .timedOut && depth == 0 else {
                throw WindowCaptureError(description: "readiness run loop interrupted")
            }
            if drained { turn += 1 }
            let dirty = hasPendingWork() || !drained
            CATransaction.begin()
            serviceLayoutAndDisplay()
            CATransaction.commit()
            if positioned { CATransaction.flush() }
            let observed = geometry()
            let stillDirty = hasPendingWork()
            return Observation(turn: turn, geometry: observed, dirty: dirty || stillDirty)
        }, refit: place, position: {
            window.setFrameOrigin(CGPoint(x: 50, y: 50))
            guard content.layer != nil else {
                throw WindowCaptureError(description: "missing content layer before animation removal")
            }
            CATransaction.begin()
            stripAnimations()
            serviceLayoutAndDisplay()
            CATransaction.commit()
            CATransaction.flush()
            positioned = true
        }, readSample: { width, height in
            let bytes = try captureWindowPNG(windowNumber: number, pixelWidth: width, pixelHeight: height,
                                             previous: previousSample)
            if previousSample == nil {
                previousSample = ValidatedSample(window: number, width: width, height: height, bytes: bytes)
            }
            return bytes
        })
        current?.measurement.elapsed = verified.readiness
        current?.measurement.captures = verified.captureTimes
        report?(verified)
        return verified.second
    }
}
