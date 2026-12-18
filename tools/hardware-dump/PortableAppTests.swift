import Darwin
import Foundation

@MainActor
private final class WindowSpy {
    var active = true
    var hidden = false
    var minimized = false
    var covered = false
    var closed = false
    var progress: [Bool] = []
    var presentations: [CapturePresentation] = []
    var reveals: [URL] = []
    var focuses = 0
    var exits = 0

    var effects: CaptureController.Effects {
        .init(isVisible: { self.active && !self.hidden && !self.minimized && !self.covered && !self.closed },
              focus: { self.focuses += 1 }, progress: { self.progress.append($0) },
              present: { self.presentations.append($0) }, reveal: { folder in
                  self.reveals.append(folder)
                  self.active = false
              }, exit: { self.exits += 1 })
    }
}

@MainActor
private final class HeldLaunch {
    private var reply: CheckedContinuation<HelperReply, Never>?
    private var didLaunch: CheckedContinuation<Void, Never>?
    private var didStop: CheckedContinuation<Void, Never>?
    private(set) var invocations: [(URL, [String])] = []
    private(set) var stops = 0
    private(set) var reaps = 0

    func run(_ helper: URL, _ arguments: [String]) async -> HelperReply {
        await withTaskCancellationHandler {
            let result = await withCheckedContinuation { continuation in
                invocations.append((helper, arguments))
                reply = continuation
                didLaunch?.resume()
                didLaunch = nil
            }
            reaps += 1
            return result
        } onCancel: {
            Task { @MainActor in
                self.stops += 1
                self.didStop?.resume()
                self.didStop = nil
            }
        }
    }

    func waitForLaunch() async {
        guard invocations.isEmpty else { return }
        await withCheckedContinuation { didLaunch = $0 }
    }

    func waitForStop() async {
        guard stops == 0 else { return }
        await withCheckedContinuation { didStop = $0 }
    }

    func release(_ result: HelperReply) {
        reply?.resume(returning: result)
        reply = nil
    }
}

private struct Fixture {
    let folder: URL
    var path: String { folder.path }
    var manifest: String { path + "/manifest.json" }

    init() throws {
        var name = Array("/private/tmp/moonport-hardware-XXXXXX".utf8CString)
        try PortableAppTests.check(mkdtemp(&name) != nil)
        let path = String(decoding: name.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
        folder = URL(fileURLWithPath: path, isDirectory: true)
        do { try writeManifest(Data("{}".utf8)) }
        catch { remove(); throw error }
    }

    func writeManifest(_ bytes: Data) throws {
        try bytes.write(to: URL(fileURLWithPath: manifest))
        try PortableAppTests.check(chmod(manifest, 0o600) == 0)
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    func reply(_ status: Int32 = 0, state: String = "complete", sources: String = "3", payloads: String = "2",
               path: String? = nil, ending: String = "\n") -> HelperReply {
        .exited(status, Data("\(path ?? self.path)\n\(state) sources=\(sources) payloads=\(payloads)\(ending)".utf8))
    }
}

@main
struct PortableAppTests {
    private struct Failure: Error { let line: UInt }
    private static let fakeBundle = URL(fileURLWithPath: "/private/tmp/portable app fixture/HardwareDump.app", isDirectory: true)

    static func check(_ condition: @autoclosure () -> Bool, line: UInt = #line) throws {
        if !condition() { throw Failure(line: line) }
    }

    @MainActor
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard geteuid() != 0 else { exit(64) }
        let label: String
        if arguments == ["check"] { label = "V9" }
        else if arguments.count == 2, arguments[0] == "liveCanary", arguments[1].hasPrefix("/"),
                ProcessInfo.processInfo.environment["MACDASH_LIVE"] == "1" { label = "V10" }
        else { exit(64) }
        do {
            if label == "V9" {
                try await offline()
                try await PortableDesktopTests.offline()
            }
            else { try await live(URL(fileURLWithPath: arguments[1], isDirectory: true)) }
            print("\(label) passed")
        } catch let error as Failure {
            print("\(label) failed at line \(error.line)")
            exit(1)
        } catch {
            print("\(label) failed")
            exit(1)
        }
    }

    @MainActor
    private static func session(_ window: WindowSpy, _ launch: HeldLaunch) -> CaptureController {
        CaptureController(bridge: CaptureBridge(bundleURL: fakeBundle, launch: launch.run), effects: window.effects)
    }

    @MainActor
    private static func offline() async throws {
        try await PortableOutcomeTests.offline()
        let fixture = try Fixture()
        defer { fixture.remove() }
        let window = WindowSpy()
        let held = HeldLaunch()
        let consent = session(window, held)
        consent.reopen()
        consent.visibilityChanged()
        consent.close()
        consent.close()
        try check(consent.confirm() == nil && held.invocations.isEmpty && window.exits == 1 && window.progress.isEmpty)

        let runningWindow = WindowSpy()
        let runningLaunch = HeldLaunch()
        let running = session(runningWindow, runningLaunch)
        let job = running.confirm()
        try check(job != nil && running.confirm() == nil)
        running.reopen()
        await runningLaunch.waitForLaunch()
        let responsive = await Task { @MainActor in
            running.isCapturing && runningWindow.progress == [true] && runningLaunch.reaps == 0
        }.value
        try check(responsive && runningWindow.focuses == 1 && runningLaunch.invocations.count == 1)
        try check(running.confirm() == nil)
        running.reopen()
        try check(runningWindow.focuses == 2 && runningLaunch.invocations.count == 1 && runningLaunch.reaps == 0)
        try check(runningLaunch.invocations[0].0.path == fakeBundle.path + "/Contents/Helpers/hardware-dump"
                  && runningLaunch.invocations[0].1 == ["capture"])

        // Each visibility input suspends animation. Further obscured notifications do no work.
        let flags: [(ReferenceWritableKeyPath<WindowSpy, Bool>, Bool)] = [
            (\.hidden, true), (\.minimized, true), (\.covered, true), (\.active, false),
        ]
        for (flag, obscured) in flags {
            let count = runningWindow.progress.count
            runningWindow[keyPath: flag] = obscured
            running.visibilityChanged()
            running.visibilityChanged()
            try check(Array(runningWindow.progress.dropFirst(count)) == [false])
            try check(runningWindow.presentations.isEmpty && runningWindow.reveals.isEmpty)
            runningWindow[keyPath: flag] = !obscured
            running.visibilityChanged()
            try check(Array(runningWindow.progress.dropFirst(count)) == [false, true])
        }

        runningWindow.hidden = true
        running.visibilityChanged()
        let stoppedProgress = runningWindow.progress
        try fixture.writeManifest(PortableOutcomeTests.partialManifest)
        runningLaunch.release(fixture.reply(2, state: "partial"))
        await job?.value
        running.visibilityChanged()
        try check(runningWindow.progress == stoppedProgress && runningWindow.presentations.isEmpty && runningWindow.reveals.isEmpty)
        runningWindow.hidden = false
        await running.visibilityChanged()?.value
        runningWindow.active = true
        running.reopen()
        try check(runningWindow.presentations.map(\.message) == ["Собрано частично. Не все данные получены (датчики SMC)."])
        try check(runningWindow.presentations.map(\.path) == [fixture.path] && runningWindow.reveals == [fixture.folder])
        try check(runningWindow.progress == stoppedProgress)

        try fixture.writeManifest(PortableOutcomeTests.completeManifest)
        let complete = try await present(fixture.reply())
        try check(complete.presentations.map(\.message) == ["Готово\nБез smartctl данные SMART недоступны."])
        try check(complete.presentations.map(\.path) == [fixture.path] && complete.reveals == [fixture.folder])

        for duringLaunch in [true, false] {
            let closingWindow = WindowSpy()
            let closingLaunch = HeldLaunch()
            let closing = session(closingWindow, closingLaunch)
            let task = closing.confirm()
            if !duringLaunch { await closingLaunch.waitForLaunch() }
            closingWindow.closed = true
            closing.close()
            closing.close()
            closing.reopen()
            closing.visibilityChanged()
            await closingLaunch.waitForLaunch()
            await closingLaunch.waitForStop()
            try check(closingWindow.progress == [true, false] && closingWindow.exits == 0 && closingLaunch.reaps == 0)
            try check(closingWindow.focuses == 0 && closing.isCapturing && closingLaunch.stops == 1)
            closingLaunch.release(fixture.reply())
            await task?.value
            closing.close()
            try check(closingWindow.exits == 1 && closingLaunch.stops == 1 && closingLaunch.reaps == 1)
            try check(closingWindow.presentations.isEmpty && closingWindow.reveals.isEmpty)
        }

        let marker = "/Users/fixture/portable-private-marker"
        let invalidReplies: [HelperReply] = [
            .launchFailed, .signaled, .exited(1, Data(marker.utf8)), .exited(64, Data()),
            fixture.reply(2), fixture.reply(0, state: "partial"), fixture.reply(0, ending: "\n" + marker),
            fixture.reply(0, ending: ""), fixture.reply(0, ending: "\r\n"),
            fixture.reply(0, sources: String(repeating: "9", count: 128)),
            fixture.reply(0, sources: "0", payloads: "0"), fixture.reply(0, payloads: "0"),
            fixture.reply(0, sources: String(Int.max) + "0"), fixture.reply(0, payloads: "4"),
            fixture.reply(0, sources: "03"), fixture.reply(0, path: fixture.path + "/../" + fixture.folder.lastPathComponent),
            fixture.reply(0, path: "/private/tmp/moonport-hardware-ABCDEñ"),
        ]
        for reply in invalidReplies { try await failure(reply) }

        let unsafe = try Fixture()
        defer { unsafe.remove() }
        try check(chmod(unsafe.path, 0o755) == 0)
        try await failure(unsafe.reply())
        try check(chmod(unsafe.path, 0o700) == 0 && chmod(unsafe.manifest, 0o644) == 0)
        try await failure(unsafe.reply())
        try check(unlink(unsafe.manifest) == 0)
        try await failure(unsafe.reply())
        try check(symlink(fixture.manifest, unsafe.manifest) == 0)
        try await failure(unsafe.reply())
        try check(unlink(unsafe.manifest) == 0 && mkfifo(unsafe.manifest, 0o600) == 0)
        try await failure(unsafe.reply())
        try check(unlink(unsafe.manifest) == 0)
        try unsafe.writeManifest(Data())
        try await failure(unsafe.reply())

        try unsafe.writeManifest(PortableOutcomeTests.completeManifest)
        let deferred = WindowSpy()
        deferred.covered = true
        let controller = CaptureController(bridge: CaptureBridge(bundleURL: fakeBundle, launch: { _, _ in unsafe.reply() }),
                                           effects: deferred.effects)
        await controller.confirm()?.value
        try check(deferred.progress.isEmpty && deferred.presentations.isEmpty && deferred.reveals.isEmpty)
        try check(unlink(unsafe.manifest) == 0)
        deferred.covered = false
        await controller.visibilityChanged()?.value
        try check(deferred.presentations == [.failure] && deferred.reveals.isEmpty)
        try check(rmdir(unsafe.path) == 0 && symlink(fixture.path, unsafe.path) == 0)
        try await failure(unsafe.reply())
    }

    @MainActor
    private static func present(_ reply: HelperReply) async throws -> WindowSpy {
        let window = WindowSpy()
        let controller = CaptureController(bridge: CaptureBridge(bundleURL: fakeBundle, launch: { _, _ in reply }),
                                           effects: window.effects)
        await controller.confirm()?.value
        window.active = true
        controller.reopen()
        try check(window.progress == [true, false])
        return window
    }

    @MainActor
    private static func failure(_ reply: HelperReply) async throws {
        let window = try await present(reply)
        try check(window.presentations == [.failure] && window.presentations[0].path == nil && window.reveals.isEmpty)
    }

    @MainActor
    private static func live(_ bundle: URL) async throws {
        let window = WindowSpy()
        let root = try PortableDesktopTests.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = CaptureController(bridge: CaptureBridge(bundleURL: bundle, destination: .desktop(root)), effects: window.effects)
        await controller.confirm()?.value
        try check(window.reveals.count == 1 && window.presentations.count == 1)
        let folder = window.reveals[0]
        try PortableDesktopTests.live(folder, in: root)
        defer { try? FileManager.default.removeItem(at: folder) }
        let presentation = window.presentations[0]
        try check(presentation.path == folder.path)
        let manifestURL = folder.appendingPathComponent("manifest.json")
        let fm = FileManager.default
        let dirAttrs = try fm.attributesOfItem(atPath: folder.path)
        let manifestAttrs = try fm.attributesOfItem(atPath: manifestURL.path)
        let uid = Int(geteuid())
        try check(dirAttrs[.type] as? FileAttributeType == .typeDirectory && dirAttrs[.ownerAccountID] as? Int == uid
                  && dirAttrs[.posixPermissions] as? Int == 0o700)
        try check(manifestAttrs[.type] as? FileAttributeType == .typeRegular && manifestAttrs[.ownerAccountID] as? Int == uid
                  && manifestAttrs[.posixPermissions] as? Int == 0o600)
        let bytes = try Data(contentsOf: manifestURL)
        let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
        guard let object, let rows = object["sources"] as? [[String: Any]], let result = object["result"] as? String,
              let kind = PublishedCapture.Kind(rawValue: result) else { throw Failure(line: #line) }
        try check(bytes.count > 0 && manifestAttrs[.size] as? Int == bytes.count && object["schemaVersion"] as? Int == 1)
        // Observe the same typed bridge result that drove the controller, without a second capture.
        guard let capture = controller.presentedCapture else { throw Failure(line: #line) }
        try check(capture.folder == folder && capture.kind == kind && presentation == CapturePresentation(capture))
        let payloads = rows.compactMap { $0["path"] as? String }
        try check(rows.count == capture.sources && payloads.count == capture.payloads && !payloads.isEmpty)
        try check(Set(payloads).count == payloads.count && payloads.contains("ioreport.json"))
        for payload in payloads {
            let parts = payload.split(separator: "/", omittingEmptySubsequences: false)
            try check(parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." })
            let attrs = try fm.attributesOfItem(atPath: folder.appendingPathComponent(payload).path)
            try check(attrs[.type] as? FileAttributeType == .typeRegular && (attrs[.size] as? Int ?? 0) > 0)
        }
        let ioreport = try Data(contentsOf: folder.appendingPathComponent("ioreport.json"))
        try check(!ioreport.isEmpty)
        try PortableOutcomeTests.live(rows, capture, presentation)
        print("exit=\(capture.kind.status) result=\(result) schema=1 rows=\(rows.count) payloads=\(payloads.count) owner=match folder=0700 manifest=0600 manifestBytes=\(bytes.count) ioreportBytes=\(ioreport.count)")
    }
}
