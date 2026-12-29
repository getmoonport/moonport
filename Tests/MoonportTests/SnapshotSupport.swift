// Tests/MoonportTests/SnapshotSupport.swift
// HARNESS-REDESIGN-RETARGET: offscreen snapshot rendering and comparison for ContentSnapshotTests.
// Enabled only when MACDASH_SNAPSHOTS=<absolute output dir> is set (tools/visual/snapshots.sh sets it);
// references live in <package>/Tests/Snapshots/<state>.png, change only through `snapshots.sh --bless`, and are compared by vbtool.
import AppKit
import SwiftUI
import Testing
@testable import Moonport

enum SnapshotEnv {
    static var outDir: URL? {
        guard let p = ProcessInfo.processInfo.environment["MACDASH_SNAPSHOTS"], !p.isEmpty else { return nil }
        return URL(fileURLWithPath: p, isDirectory: true)
    }

    /// SNAPSHOT-FILTER: shell-glob patterns from MACDASH_SNAPSHOTS_ONLY (one per line, set by snapshots.sh --only);
    /// empty = every state. Read once per process.
    @TaskLocal static var onlyPatterns: [String] = (ProcessInfo.processInfo.environment["MACDASH_SNAPSHOTS_ONLY"] ?? "")
        .split(separator: "\n").map(String.init).filter { !$0.isEmpty }

    /// SNAPSHOT-FILTER: true when `state` (full name incl. -dark/-light) matches one of `patterns` as a whole-name
    /// fnmatch(3) glob, or `patterns` is empty. Same rule as vbtool `snapSelects` and snapshots.sh `matches_any`.
    static func selects(_ state: String, patterns: [String]) -> Bool {
        patterns.isEmpty || patterns.contains { fnmatch($0, state, 0) == 0 }
    }

    /// Overlay scrollers regardless of whether a mouse is connected (same pin as tools/visual/smoke.sh); argument
    /// domain, in-process only, no system setting changes. Idempotent; call before the first render.
    static let scrollerPinValue = "WhenScrolling"
    static func pinOverlayScrollers() {
        var d = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        d["AppleShowScrollBars"] = scrollerPinValue
        UserDefaults.standard.setVolatileDomain(d, forName: UserDefaults.argumentDomain)
    }

    /// SNAPSHOT-DRIFT-HUNT: the formatting pins are launch arguments of the test process, set by
    /// tools/visual/snapshots.sh (`PIN_ARGS`): Foundation resolves the current locale before any test code runs, so an
    /// in-process pin is too late. These checks prove the pins arrived; keep them in step with `PIN_ARGS`.
    /// Short time and short date of 1970-01-01 03:00 UTC in the process's formatting locale; ICU's narrow and
    /// no-break spaces become plain spaces. The pins give ("3:00 AM", "01.01.1970").
    static func localeProbe() -> (time: String, date: String) {
        let f = DateFormatter()
        f.locale = .autoupdatingCurrent
        f.timeZone = TimeZone(secondsFromGMT: 0)
        let instant = Date(timeIntervalSince1970: 3 * 3600)
        f.dateStyle = .none
        f.timeStyle = .short
        let time = f.string(from: instant)
        f.dateStyle = .short
        f.timeStyle = .none
        let date = f.string(from: instant)
        func plain(_ s: String) -> String {
            s.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ")
        }
        return (plain(time), plain(date))
    }

    /// True when the process formats as snapshots.sh pins it: en_US, 12-hour, short date dd.MM.y, Sunday first,
    /// "." decimal and "," grouping.
    static func formattingLocaleIsPinned() -> Bool {
        let l = Locale.autoupdatingCurrent
        let p = localeProbe()
        return l.language.languageCode?.identifier == "en" && l.region?.identifier == "US"
            && p.time == "3:00 AM" && p.date == "01.01.1970"
            && Calendar.autoupdatingCurrent.firstWeekday == 1
            && l.decimalSeparator == "." && l.groupingSeparator == ","
    }

    /// One line for swift-test.log: the formatting locale this process renders with.
    static func localeReport() -> String {
        let l = Locale.autoupdatingCurrent
        let p = localeProbe()
        return "current=\(Locale.current.identifier) autoupdating=\(l.identifier) languages=\(Locale.preferredLanguages) "
            + "time=\(p.time) date=\(p.date) firstWeekday=\(Calendar.autoupdatingCurrent.firstWeekday) "
            + "decimal=\(l.decimalSeparator ?? "nil") grouping=\(l.groupingSeparator ?? "nil")"
    }
}

/// Red caption above a section (copy of tools/harness/HarnessKit.swift `HarnessLabel`/`HarnessSection`).
struct HarnessLabel: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .bold, design: .monospaced))
            .foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Color.red)
    }
}
struct HarnessSection<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HarnessLabel(text: label)
            content
        }
    }
}

/// Layout and settle exactly as tools/harness/HarnessKit.swift `harnessRender`, captured at 2x (D4).
/// The view is hosted in a borderless window that is never ordered in (nothing shows on screen): a window-less
/// `NSHostingView` reports `displayScale` 1 and snaps frames to whole points while the capture is 2x, so hairlines would
/// render as a 1x picture scaled up. A window gets the main screen's backing scale (nothing can force 2 on another
/// screen), so a non-2 main screen fails the render instead of producing a reference that no Retina window shows.
/// SNAPSHOT-DARK-OFFSCREEN: the PNG is a window-server capture of that window (`captureWindowPNG`), not `cacheDisplay`.
/// `cacheDisplay` draws the layer tree on the CPU, which turns ds3Elevation's `.destinationOut` punch inside a
/// `compositingGroup` white and drops `.blur`; the window server composites both as the real window does.
@MainActor
func renderSnapshotPNG<Content: View>(width: CGFloat, @ViewBuilder content: () -> Content) throws -> Data {
    guard SnapshotReadiness.current?.mode == .candidate else {
        throw WindowCaptureError(description: "snapshot capture requires candidate readiness")
    }
    let rootView = VStack(alignment: .leading, spacing: 20) { content() }
        .padding(20)
        .frame(width: width)
        .background(Color(nsColor: .windowBackgroundColor))
        .transaction { $0.disablesAnimations = true }
    let hosting = NSHostingView(rootView: rootView)
    let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.hasShadow = false   // a window capture would include the shadow
    window.contentView = NSView(frame: .zero)
    window.contentView?.addSubview(hosting)
    defer {
        hosting.removeFromSuperview()
        window.contentView = nil
        window.close()
        BatteryWorkerStage.current?.detached(hosting, window)
    }
    guard window.backingScaleFactor == 2 else {
        throw WindowCaptureError(description: "offscreen window backing scale is \(window.backingScaleFactor), snapshots need 2")
    }
    func place(_ fit: CGSize) {
        let frame = NSRect(x: 0, y: 0, width: max(fit.width, width), height: max(fit.height, 100))
        window.setContentSize(frame.size)
        hosting.frame = frame
        hosting.layoutSubtreeIfNeeded()
    }
    place(hosting.fittingSize)
    try SnapshotLifetime.probe?.didPlace(hosting, window)
    try SnapshotD2.current?.bind(hosting, window)
    return try SnapshotReadiness.capture(hosting: hosting, window: window, place: place, report: { verified in
        SnapshotFamilyScope.current?.evidence.receive(verified)
    }) {
        removeAllLayerAnimations(window.contentView!.layer!)
    }
}

/// Removes every CA animation from `layer` and all its descendants (SNAPSHOT-DARK-OFFSCREEN amendment 1).
/// Copy in tools/harness/HarnessKit.swift (the harness cannot compile test-target files); keep the two in step.
fileprivate func removeAllLayerAnimations(_ layer: CALayer) {
    layer.removeAllAnimations()
    for sub in layer.sublayers ?? [] { removeAllLayerAnimations(sub) }
}

/// A window capture that produced no usable image (SNAPSHOT-DARK-OFFSCREEN R4/R5).
struct WindowCaptureError: Error, CustomStringConvertible {
    let description: String
}

/// PNG bytes of a window captured by the window server: `/usr/sbin/screencapture -x -l <windowNumber>`
/// (SNAPSHOT-DARK-OFFSCREEN, findings C6). It renders a window that was never ordered in exactly like the real
/// on-screen window and shows nothing on screen. Throws instead of returning a blank, partial or wrong-size image.
/// Copy in tools/harness/HarnessKit.swift (the harness cannot compile test-target files); keep the two in step.
/// The harness copy keeps the plain waitUntilExit (harness not rebuilt in INTERNAL-LEFTOVERS).
func captureWindowPNG(
    windowNumber: Int, pixelWidth: Int, pixelHeight: Int, previous: SnapshotReadiness.ValidatedSample? = nil
) throws -> Data {
    guard CGPreflightScreenCaptureAccess() else {
        throw WindowCaptureError(description: "Screen Recording permission is missing for the app that started this run "
            + "(Terminal, iTerm, Xcode, ...). Turn it on in System Settings > Privacy & Security > "
            + "Screen & System Audio Recording, quit and reopen that app, then run again.")
    }
    return try BatteryEnginePaths.withCapture { tmp, read in
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        proc.arguments = ["-x", "-l", String(windowNumber), tmp.path]
        let request = try SnapshotD2.begin(proc, windowNumber: windowNumber, destination: tmp)
        let output = Pipe()
        proc.standardOutput = output
        proc.standardError = output
        let done = DispatchSemaphore(value: 0); proc.terminationHandler = { _ in done.signal() }
        do { try proc.run() } catch {
            throw WindowCaptureError(description: "cannot launch /usr/sbin/screencapture: \(error)")
        }
        if done.wait(timeout: .now() + 20) == .timedOut {
            proc.terminate(); _ = done.wait(timeout: .now() + 2)
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            throw WindowCaptureError(description: "screencapture -l \(windowNumber) did not exit within 20 s")
        }
        let toolText = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard proc.terminationStatus == 0 else {
            throw WindowCaptureError(description: "screencapture -l \(windowNumber) exited \(proc.terminationStatus): \(toolText)")
        }
        guard let png = try read() else {
            throw WindowCaptureError(description: "screencapture -l \(windowNumber) wrote no readable image")
        }
        try SnapshotD2.end(request, process: proc, bytes: png)
        // Reuse only the successful decode and blank-image check. Always return the fresh read.
        if let previous, previous.window == windowNumber, previous.width == pixelWidth,
           previous.height == pixelHeight, previous.bytes == png {
            return png
        }
        guard let image = NSBitmapImageRep(data: png)?.cgImage else {
            throw WindowCaptureError(description: "screencapture -l \(windowNumber) wrote no readable image")
        }
        guard abs(image.width - pixelWidth) <= 1, abs(image.height - pixelHeight) <= 1 else {
            throw WindowCaptureError(description: "capture of window \(windowNumber) is \(image.width)x\(image.height) px, "
                + "the window is \(pixelWidth)x\(pixelHeight) px")
        }
        guard !cgImageIsUniform(image) else {
            throw WindowCaptureError(description: "capture of window \(windowNumber) is one flat colour (blank)")
        }
        return png
    }
}

/// True when every pixel of `image` has the same RGBA value, i.e. a blank capture. The whole image is drawn into an
/// sRGB buffer first; the scan then stops at the first differing pixel, so only a blank image is scanned whole.
func cgImageIsUniform(_ image: CGImage) -> Bool {
    let w = image.width, h = image.height
    guard w > 0, h > 0 else { return true }
    var pixels = [UInt32](repeating: 0, count: w * h)
    let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
        guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    guard drawn else { return true }
    let first = pixels[0]
    return !pixels.contains { $0 != first }
}

/// One snapshot run: renders each state to <out>/current/<state>.png and, in `finish()`, writes <out>/rendered.tsv
/// (state, ok | RENDER-FAILED) and <out>/timing.txt; current/ is removed when the run stopped on a failure.
/// The comparison with the references is done by `vbtool snap-compare` (built with -O by tools/visual/snapshots.sh):
/// the unoptimised test build is ~50x slower per pixel.
/// States not selected by MACDASH_SNAPSHOTS_ONLY are skipped, and a filtered rendered.tsv carries `# only:` lines.
@MainActor
final class SnapshotRun {
    let out: URL
    var contentInputs: SnapshotContentInputs?
    private var rows: [String] = []
    let writtenPNGs = SnapshotRunPNGs()
    private var renderSeconds = 0.0
    /// First setup, render or write failure of this run (D5): later states are skipped and `finish()` throws, so no
    /// rendered.tsv is written and snapshots.sh stops with exit 70 instead of comparing a broken run.
    private var stopReason: String?

    private var runReadiness: String? {
        SnapshotFixtureReadiness.current ?? (SnapshotFamilyScope.current == nil ? nil : contentInputs?.readiness)
    }

    var familyCandidateStopReason: String? {
        guard SnapshotFamilyScope.current != nil,
              runReadiness == "candidate" else { return nil }
        return stopReason
    }

    func finishAfterCleanup(_ cleanup: () throws -> Void, report: (String) -> Void = { print($0) }) throws {
        do {
            try cleanup()
        } catch {
            guard stopReason != nil else { throw error }
            report("SNAPSHOT-CLEANUP secondary: \(error)")
        }
        try finish()
    }

    func finishIfCandidateStopped() throws {
        guard stopReason != nil, runReadiness == "candidate" else { return }
        try finish()
    }

    func snap<Fixture, Content: View>(_ base: String, _ mode: String, width: CGFloat,
                                     control: () -> Fixture, prepare: (SnapshotFixtureCleanup) throws -> Fixture,
                                     @ViewBuilder content: (Fixture) -> Content) {
        let state = "\(base)-\(mode)"
        let worker = BatteryWorkerStage.current
        if let worker {
            do { try worker.admit(self, state: state) }
            catch {
                worker.failed(error)
                if stopReason == nil { stopReason = "\(state): \(error)" }
                Issue.record("\(state): snapshot failed, run stopped: \(error)")
                return
            }
        } else {
            if let scope = SnapshotFamilyScope.current {
                scope.evidence.selectionTrace?.offer(state)
                guard SnapshotFamilyScope.selects(state, only: scope.state), stopReason == nil else { return }
                do {
                    try scope.admit(self, state: state)
                    if let trace = scope.evidence.selectionTrace {
                        trace.admitted(state)
                        return
                    }
                }
                catch {
                    stopReason = "\(state): \(error)"
                    Issue.record("\(state): snapshot failed, run stopped: \(error)")
                    return
                }
            } else {
                guard SnapshotEnv.selects(state, patterns: SnapshotEnv.onlyPatterns) else { return }   // SNAPSHOT-FILTER: skipped before the view is built
            }
        }
        guard stopReason == nil else { return }
        let readiness = runReadiness
        let inputs = readiness == "candidate" ? contentInputs : nil
        defer { inputs?.leave() }
        SnapshotLifetime.withAppearance(mode, readiness: readiness) {
            let cur = out.appendingPathComponent("current/\(state).png")
            do {
                try BatteryWorkerBoundary.withFixture(worker) { cleanup in
                    try inputs?.enter(state)
                    let fixture: Fixture? = readiness == "candidate" ? .some(try prepare(cleanup)) : nil
                    defer { withExtendedLifetime(fixture) {} }
                    let t0 = Date()
                    let png = try SnapshotReadiness.withState(state, modeValue: readiness) {
                        if let worker {
                            return try renderSnapshotPNG(width: width) {
                                BatteryWorkerBody(stage: worker, content: content(fixture ?? control()))
                            }
                        }
                        if let scope = SnapshotFamilyScope.current {
                            return try renderSnapshotPNG(width: width) {
                                SnapshotFamilyBody(scope: scope, content: content(fixture ?? control()))
                            }
                        }
                        return try renderSnapshotPNG(width: width) { content(fixture ?? control()) }
                    }
                    renderSeconds += Date().timeIntervalSince(t0)
                    if readiness == "candidate" { SnapshotLifetime.probe?.willWrite() }
                    if let worker { try worker.write(png, to: cur) }
                    else if let scope = SnapshotFamilyScope.current { try scope.publish(self, to: cur, png: png) }
                    else { try writtenPNGs.write(png, to: cur) }
                }
            } catch {
                stopReason = "\(state): \(error)"
                Issue.record("\(state): snapshot failed, run stopped: \(error)")
                return
            }
            rows.append("\(state)\tok")
        }
    }

    init(out: URL) throws {
        self.out = out
        if let worker = BatteryWorkerStage.current {
            try worker.attach(self)
        } else {
            try FileManager.default.createDirectory(at: out.appendingPathComponent("current"), withIntermediateDirectories: true)
        }
    }

    func snap<Content: View>(_ base: String, _ mode: String, width: CGFloat, @ViewBuilder content: () -> Content) {
        snap(base, mode, width: width, control: { () }, prepare: { _ in () }) { _ in content() }
    }

    func finish() throws {
        if let worker = BatteryWorkerStage.current {
            try worker.finish(self, rows: rows, renderSeconds: renderSeconds, stopReason: stopReason)
            return
        }
        if let scope = SnapshotFamilyScope.current {
            try scope.finish(self, rows: rows, renderSeconds: renderSeconds, stopReason: stopReason)
            return
        }
        if let stopReason {
            try? FileManager.default.removeItem(at: out.appendingPathComponent("current"))   // D11: no half-set of PNGs
            throw WindowCaptureError(description: "snapshot run stopped at \(stopReason); rendered.tsv not written")
        }
        let only = SnapshotEnv.onlyPatterns
        let tail = only.map { "# only: \($0)" } + ["# complete \(rows.count) states" + (only.isEmpty ? "" : " (filtered)")]
        let body = (rows + tail).joined(separator: "\n") + "\n"
        try body.write(to: out.appendingPathComponent("rendered.tsv"), atomically: true, encoding: .utf8)
        let timing = String(format: "render_seconds: %.1f\n", renderSeconds)
        try timing.write(to: out.appendingPathComponent("timing.txt"), atomically: true, encoding: .utf8)
    }
}

// SNAPSHOT-DARK-OFFSCREEN R9: failure paths of the window capture. In the gated suite (D9): they need a window server.
extension SerialTests.SnapshotTests {
    /// Fails loudly if the scroller pin stops working (content-iphone-logs changes with the scroller style).
    @Test @MainActor func scrollerStyleIsOverlay() throws {
        let restoreScroller = SnapshotContentInputs.saveScroller()
        defer { restoreScroller() }
        SnapshotEnv.pinOverlayScrollers()
        #expect(NSScroller.preferredScrollerStyle == .overlay, "scroller pin did not take effect in this process")
    }
    /// Fails loudly if the formatting pins of tools/visual/snapshots.sh did not reach this process.
    @Test @MainActor func formattingLocaleIsEnUS() throws {
        #expect(SnapshotEnv.formattingLocaleIsPinned(),
                "formatting pins missing or overridden (run through tools/visual/snapshots.sh): \(SnapshotEnv.localeReport())")
    }
    @Test func captureOfMissingWindowThrows() {
        #expect(throws: WindowCaptureError.self) {
            try captureWindowPNG(windowNumber: Int(Int32.max), pixelWidth: 10, pixelHeight: 10)
        }
    }

    @Test func flatImageCountsAsBlank() throws {
        func image(twoColours: Bool) throws -> CGImage {
            let ctx = try #require(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
            if twoColours {
                ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
                ctx.fill(CGRect(x: 3, y: 3, width: 1, height: 1))
            }
            return try #require(ctx.makeImage())
        }
        #expect(cgImageIsUniform(try image(twoColours: false)))
        #expect(!cgImageIsUniform(try image(twoColours: true)))
    }
}

/// SNAPSHOT-FILTER: the --only glob rule. Pure (patterns passed in), not gated: runs in plain `swift test` and CI.
@Suite struct SnapshotFilterTests {
    @Test func globSelectsByWholeName() {
        #expect(SnapshotEnv.selects("content-memory-header-dark", patterns: []))
        #expect(SnapshotEnv.selects("content-memory-header-dark", patterns: ["content-memory-*"]))
        #expect(!SnapshotEnv.selects("content-soc-header-dark", patterns: ["content-memory-*"]))
        #expect(SnapshotEnv.selects("content-soc-x-light", patterns: ["content-memory-*", "*-light"]))
        #expect(!SnapshotEnv.selects("content-soc-x-dark", patterns: ["*-light"]))
        #expect(SnapshotEnv.selects("content-memory-overview-ru-ring-844-dark", patterns: ["*-ru-*"]))
        #expect(!SnapshotEnv.selects("content-memory-header-dark", patterns: ["content-memory"]))   // whole name, not prefix
    }
}
