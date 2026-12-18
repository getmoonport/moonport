import Darwin
import Foundation

@MainActor
enum PortableDesktopTests {
    private static let fm = FileManager.default
    private static let bundle = URL(fileURLWithPath: "/private/tmp/portable app fixture/Moonport Lens.app", isDirectory: true)
    private static let basename = "Moonport Lens 2025-02-03 04-05-06"
    private static let nestedPath = "commands/gpu.json"
    private static let payload = Data("{\"fixture\":true}\n".utf8)

    @MainActor
    private final class Window {
        var visible = true
        var progress: [Bool] = []
        var presentations: [CapturePresentation] = []
        var reveals: [URL] = []
        var exits = 0

        var effects: CaptureController.Effects {
            .init(isVisible: { self.visible }, focus: {}, progress: { self.progress.append($0) },
                  present: { self.presentations.append($0) }, reveal: { self.reveals.append($0) },
                  exit: { self.exits += 1 })
        }
    }

    @MainActor
    private final class HeldLaunch {
        private var reply: CheckedContinuation<HelperReply, Never>?
        private var started: CheckedContinuation<Void, Never>?

        func run(_ helper: URL, _ arguments: [String]) async -> HelperReply {
            await withCheckedContinuation { continuation in
                reply = continuation
                started?.resume()
                started = nil
            }
        }

        func waitForLaunch() async {
            if reply == nil { await withCheckedContinuation { started = $0 } }
        }

        func release(_ result: HelperReply) {
            reply?.resume(returning: result)
            reply = nil
        }
    }

    private struct Fixture {
        let folder: URL
        let kind: PublishedCapture.Kind
        let data: Data
        var manifest: URL { folder.appendingPathComponent("manifest.json") }
        var reply: HelperReply {
            .exited(kind.status, Data("\(folder.path)\n\(kind.rawValue) sources=3 payloads=2\n".utf8))
        }

        @MainActor
        init(_ kind: PublishedCapture.Kind = .complete, staging: Bool = true) throws {
            self.kind = kind
            folder = try PortableDesktopTests.makeDirectory(staging ? "moonport-hardware" : "moonport-lens-fixture")
            let original = kind == .complete ? PortableOutcomeTests.completeManifest : PortableOutcomeTests.partialManifest
            data = Data(String(decoding: original, as: UTF8.self).replacingOccurrences(of: "gpu.json", with: nestedPath).utf8)
            do {
                try fm.createDirectory(at: folder.appendingPathComponent("commands"), withIntermediateDirectories: false)
                try payload.write(to: folder.appendingPathComponent(nestedPath))
                try payload.write(to: folder.appendingPathComponent("cpu.json"))
                try data.write(to: manifest)
                try PortableAppTests.check(chmod(manifest.path, 0o600) == 0)
            } catch {
                try? fm.removeItem(at: folder)
                throw error
            }
        }
    }

    private enum Replacement {
        case directory, manifest
    }

    static func offline() async throws {
        try await success(.complete)
        try await success(.partial)
        try await success(.complete, collision: true)
        try await unsafeDestinations()
        try await deferred()
        try await deferred(replace: .directory)
        try await deferred(replace: .manifest)
        try await cancelled()
    }

    static func makeRoot() throws -> URL {
        try makeDirectory("moonport-lens-desktop")
    }

    private static func makeDirectory(_ prefix: String) throws -> URL {
        var template = Array("/private/tmp/\(prefix)-XXXXXX".utf8CString)
        try PortableAppTests.check(mkdtemp(&template) != nil)
        let path = String(decoding: template.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    static func live(_ folder: URL, in root: URL) throws {
        let rootInfo = try info(root)
        let childInfo = try info(folder)
        let children = try fm.contentsOfDirectory(atPath: root.path)
        let name = folder.lastPathComponent
        let pattern = #"\AMoonport Lens [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}-[0-9]{2}-[0-9]{2}\z"#
        try PortableAppTests.check(folder.deletingLastPathComponent().path == root.path && children == [name]
            && name.range(of: pattern, options: .regularExpression) != nil)
        try checkMode(rootInfo, type: S_IFDIR, mode: 0o700)
        try checkMode(childInfo, type: S_IFDIR, mode: 0o700)
        print(String(format: "desktopChildren=%d desktopRoot=%04o desktopChild=%04o",
                     children.count, rootInfo.st_mode & 0o7777, childInfo.st_mode & 0o7777))
    }

    private static func info(_ item: URL) throws -> stat {
        var info = stat()
        try PortableAppTests.check(lstat(item.path, &info) == 0)
        return info
    }

    private static func checkMode(_ info: stat, type: mode_t, mode: mode_t) throws {
        try PortableAppTests.check(info.st_uid == geteuid() && info.st_mode & S_IFMT == type && info.st_mode & 0o7777 == mode)
    }

    private static func sameIdentity(_ first: stat, _ second: stat) -> Bool {
        first.st_dev == second.st_dev && first.st_ino == second.st_ino
    }

    private static func checkAbsent(_ item: URL) throws {
        var info = stat()
        try PortableAppTests.check(lstat(item.path, &info) == -1 && errno == ENOENT)
    }

    private static func controller(_ root: URL, _ window: Window,
                                   launch: @escaping CaptureBridge.Launch) throws -> CaptureController {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let components = DateComponents(year: 2025, month: 2, day: 3, hour: 4, minute: 5, second: 6)
        guard let date = calendar.date(from: components) else { throw CocoaError(.formatting) }
        return CaptureController(bridge: CaptureBridge(bundleURL: bundle, destination: .desktop(root), launch: launch,
                                                       now: { date }), effects: window.effects)
    }

    private static func verifyPresentation(_ window: Window, folder: URL, kind: PublishedCapture.Kind) throws {
        let message = kind == .complete ? "Готово\nБез smartctl данные SMART недоступны."
            : "Собрано частично. Не все данные получены (датчики SMC)."
        try PortableAppTests.check(window.presentations.map(\.message) == [message]
            && window.presentations.map(\.path) == [folder.path] && window.reveals == [folder])
    }

    private static func success(_ kind: PublishedCapture.Kind, collision: Bool = false) async throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let fixture = try Fixture(kind)
        defer { try? fm.removeItem(at: fixture.folder) }
        let originalDirectory = try info(fixture.folder)
        let originalManifest = try info(fixture.manifest)
        let occupant = root.appendingPathComponent(basename, isDirectory: true)
        let sentinel = occupant.appendingPathComponent("sentinel")
        var occupantInfo: stat?
        if collision {
            try fm.createDirectory(at: occupant, withIntermediateDirectories: false)
            try payload.write(to: sentinel)
            occupantInfo = try info(occupant)
        }
        let window = Window()
        let reply = fixture.reply
        let capture = try controller(root, window, launch: { _, _ in reply })
        await capture.confirm()?.value
        await capture.visibilityChanged()?.value
        try PortableAppTests.check(window.reveals.count == 1 && window.progress == [true, false])
        let folder = window.reveals[0]
        try PortableAppTests.check(folder.deletingLastPathComponent().path == root.path)
        let name = folder.lastPathComponent
        let children = try fm.contentsOfDirectory(atPath: root.path)
        if let occupantInfo {
            let prefix = basename + " "
            try PortableAppTests.check(name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil)
            try PortableAppTests.check(Set(children) == Set([name, basename]))
            let current = try info(occupant)
            let sentinelBytes = try Data(contentsOf: sentinel)
            try PortableAppTests.check(sameIdentity(occupantInfo, current) && sentinelBytes == payload)
        } else {
            try PortableAppTests.check(name == basename && children == [basename])
        }
        try checkAbsent(fixture.folder)
        let manifest = folder.appendingPathComponent("manifest.json")
        let finalDirectory = try info(folder)
        let finalManifest = try info(manifest)
        try checkMode(finalDirectory, type: S_IFDIR, mode: 0o700)
        try checkMode(finalManifest, type: S_IFREG, mode: 0o600)
        try PortableAppTests.check(sameIdentity(finalDirectory, originalDirectory) && sameIdentity(finalManifest, originalManifest))
        let manifestBytes = try Data(contentsOf: manifest)
        let nestedBytes = try Data(contentsOf: folder.appendingPathComponent(nestedPath))
        try PortableAppTests.check(manifestBytes == fixture.data && nestedBytes == payload)
        try verifyPresentation(window, folder: folder, kind: kind)
    }

    private static func unsafeDestinations() async throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let staging = try Fixture()
        defer { try? fm.removeItem(at: staging.folder) }
        let nonStaging = try Fixture(staging: false)
        defer { try? fm.removeItem(at: nonStaging.folder) }
        try PortableAppTests.check(chmod(staging.folder.path, 0o755) == 0)
        try await failure(staging, root)
        try PortableAppTests.check(chmod(staging.folder.path, 0o700) == 0)
        try await failure(nonStaging, root)

        let linkedRoot = try makeRoot()
        defer { try? fm.removeItem(at: linkedRoot) }
        let link = linkedRoot.appendingPathComponent("linked Desktop", isDirectory: true)
        try PortableAppTests.check(symlink(root.path, link.path) == 0)
        try await failure(staging, link)
        try PortableAppTests.check(chmod(root.path, 0o500) == 0)
        defer { _ = chmod(root.path, 0o700) }
        try await failure(staging, root)
    }

    private static func failure(_ fixture: Fixture, _ destination: URL) async throws {
        let window = Window()
        let reply = fixture.reply
        let original = try info(fixture.folder)
        let capture = try controller(destination, window, launch: { _, _ in reply })
        await capture.confirm()?.value
        let current = try info(fixture.folder)
        let children = try fm.contentsOfDirectory(atPath: destination.path)
        try PortableAppTests.check(window.presentations == [.failure] && window.reveals.isEmpty
            && sameIdentity(original, current) && children.isEmpty)
    }

    private static func deferred(replace: Replacement? = nil) async throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let fixture = try Fixture()
        defer { try? fm.removeItem(at: fixture.folder) }
        let held = HeldLaunch()
        let window = Window()
        let capture = try controller(root, window, launch: held.run)
        let job = capture.confirm()
        await held.waitForLaunch()
        window.visible = false
        capture.visibilityChanged()
        held.release(fixture.reply)
        await job?.value
        await capture.visibilityChanged()?.value
        try PortableAppTests.check(window.progress == [true, false] && window.presentations.isEmpty && window.reveals.isEmpty)
        try checkAbsent(fixture.folder)
        let folder = root.appendingPathComponent(basename, isDirectory: true)
        let manifest = folder.appendingPathComponent("manifest.json")
        if let replace {
            let target = replace == .directory ? folder : manifest
            let original = try info(target)
            let retained = root.appendingPathComponent("original")
            try fm.moveItem(at: target, to: retained)
            try fm.copyItem(at: retained, to: target)
            let replacement = try info(target)
            let manifestBytes = try Data(contentsOf: manifest)
            try PortableAppTests.check(!sameIdentity(original, replacement) && manifestBytes == fixture.data
                && original.st_mode == replacement.st_mode && original.st_uid == replacement.st_uid)
        }
        window.visible = true
        let reveal = capture.visibilityChanged()
        let repeated = capture.visibilityChanged()
        await reveal?.value
        await repeated?.value
        try PortableAppTests.check(window.progress == [true, false])
        if replace == nil {
            try verifyPresentation(window, folder: folder, kind: .complete)
        } else {
            try PortableAppTests.check(window.presentations == [.failure] && window.reveals.isEmpty)
        }
    }

    private static func cancelled() async throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let fixture = try Fixture()
        defer { try? fm.removeItem(at: fixture.folder) }
        let original = try info(fixture.folder)
        let held = HeldLaunch()
        let window = Window()
        let capture = try controller(root, window, launch: held.run)
        let job = capture.confirm()
        await held.waitForLaunch()
        capture.close()
        let waitsForLaunch = window.exits == 0 && capture.isCapturing
        held.release(fixture.reply)
        await job?.value
        let current = try info(fixture.folder)
        let children = try fm.contentsOfDirectory(atPath: root.path)
        try PortableAppTests.check(waitsForLaunch && window.exits == 1 && window.progress == [true, false]
            && window.presentations.isEmpty && window.reveals.isEmpty && sameIdentity(original, current) && children.isEmpty)
    }
}
