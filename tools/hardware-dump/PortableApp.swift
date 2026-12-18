import AppKit
import Darwin
import Foundation

enum HelperReply: Sendable {
    case exited(Int32, Data)
    case signaled
    case launchFailed
    case failed
}

struct PublishedCapture: Equatable, Sendable {
    enum Kind: String, Decodable, Sendable {
        case complete, partial

        var status: Int32 { self == .complete ? 0 : 2 }
    }

    enum Category: String, CaseIterable, Decodable, Sendable {
        case cpu, gpu, storage, sysctl, ioreport, smc, os, battery
        case hardware = "sp-hardware", power = "sp-power", batt = "pmset-batt"
        case custom = "pmset-custom", general = "pmset-general"
        case diskList = "diskutil-list", diskInfo = "diskutil-info", smartctl

        var title: String {
            switch self {
            case .cpu: "процессор"
            case .gpu: "графика"
            case .storage: "накопители"
            case .sysctl: "параметры системы"
            case .ioreport: "каналы IOReport"
            case .smc: "датчики SMC"
            case .os: "версия macOS"
            case .battery: "аккумулятор"
            case .hardware: "модель Mac"
            case .power: "питание"
            case .batt: "заряд"
            case .custom: "профили питания"
            case .general: "настройки питания"
            case .diskList: "список дисков"
            case .diskInfo: "сведения о дисках"
            case .smartctl: "SMART"
            }
        }
    }

    enum Note: String, CaseIterable, Decodable, Sendable {
        case labelsHidden = "labels-hidden"
        case linesHidden = "lines-hidden"
        case sensorsOmitted = "sensors-omitted"
        case onBattery = "on-battery"
        case smartctlAbsent = "smartctl-absent"

        var sentence: String {
            switch self {
            case .labelsHidden: "Часть названий каналов скрыта."
            case .linesHidden: "Часть строк скрыта."
            case .sensorsOmitted: "Некоторые показания датчиков пропущены."
            case .onBattery: "При работе от батареи мощность адаптера не указана."
            case .smartctlAbsent: "Без smartctl данные SMART недоступны."
            }
        }

        func applies(to id: Category) -> Bool {
            switch self {
            case .labelsHidden: id == .ioreport
            case .linesHidden: [.power, .batt, .custom, .general].contains(id)
            case .sensorsOmitted: id == .smc
            case .onBattery: id == .battery
            case .smartctlAbsent: id == .smartctl
            }
        }
    }

    private struct Manifest: Decodable {
        private struct Field: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
        }

        struct Row: Decodable {
            enum Status: String, Decodable { case ok, partial, missing, denied, unsupported, invalid, failed, skipped }
            enum CodingKeys: String, CodingKey { case id, status, path, notes, disk, reason }

            let id: Category
            let status: Status
            let path: String?
            let notes: [Note]
            let absentTool: Bool

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                id = try fields.decode(Category.self, forKey: .id)
                status = try fields.decode(Status.self, forKey: .status)
                path = try fields.decodeIfPresent(String.self, forKey: .path)
                notes = try fields.decodeIfPresent([Note].self, forKey: .notes) ?? []
                if id == .smartctl && status == .missing && notes == [.smartctlAbsent],
                   Set(try decoder.container(keyedBy: Field.self).allKeys.map(\.stringValue)) == ["id", "status", "disk", "reason", "notes"] {
                    let disk = try fields.decode(String.self, forKey: .disk)
                    let reason = try fields.decode(String.self, forKey: .reason)
                    absentTool = reason == "tool" && disk.range(of: #"\Adisk[0-9]+\z"#, options: .regularExpression) != nil
                } else { absentTool = false }
            }

            var valid: Bool {
                guard notes.allSatisfy({ $0.applies(to: id) }) else { return false }
                if notes.contains(.smartctlAbsent) { return absentTool }
                if let path { return !path.isEmpty }
                return status != .ok && notes.isEmpty
            }
        }

        let schemaVersion: Int
        let result: Kind
        let sources: [Row]
    }

    let folder: URL
    let kind: Kind
    let sources: Int
    let payloads: Int
    let affected: [Category]
    let notes: [Note]
    private let parentIdentity: FileIdentity
    private let directoryIdentity: FileIdentity
    private let manifestIdentity: ManifestIdentity

    private struct FileIdentity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let owner: uid_t
        let mode: mode_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            owner = info.st_uid
            mode = info.st_mode
        }
    }

    private struct ManifestIdentity: Equatable, Sendable {
        let file: FileIdentity
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ info: stat) {
            file = FileIdentity(info)
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    private final class OpenCapture {
        let directory: Int32
        let manifest: Int32
        let directoryIdentity: FileIdentity
        let manifestIdentity: ManifestIdentity

        init?(parent: Int32, name: String) {
            let directory = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { return nil }
            var folderInfo = stat()
            let uid = geteuid()
            guard fstat(directory, &folderInfo) == 0, folderInfo.st_uid == uid, folderInfo.st_mode & 0o7777 == 0o700 else {
                close(directory)
                return nil
            }
            let manifest = openat(directory, "manifest.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard manifest >= 0 else { close(directory); return nil }
            var info = stat()
            guard fstat(manifest, &info) == 0, info.st_uid == uid, info.st_size > 0, info.st_size <= Int64(manifestLimit),
                  info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o7777 == 0o600 else {
                close(manifest)
                close(directory)
                return nil
            }
            self.directory = directory
            self.manifest = manifest
            directoryIdentity = FileIdentity(folderInfo)
            manifestIdentity = ManifestIdentity(info)
        }

        deinit {
            close(manifest)
            close(directory)
        }

        func matches(parent: Int32, name: String) -> Bool {
            var current = stat()
            return fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0
                && FileIdentity(current) == directoryIdentity
                && fstatat(directory, "manifest.json", &current, AT_SYMLINK_NOFOLLOW) == 0
                && ManifestIdentity(current) == manifestIdentity
        }

        func manifestData() -> Data? {
            var remaining = Int(manifestIdentity.size)
            var bytes = Data()
            bytes.reserveCapacity(remaining)
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while remaining > 0 {
                let count = read(manifest, &buffer, min(remaining, buffer.count))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return nil }
                bytes.append(contentsOf: buffer.prefix(count))
                remaining -= count
            }
            return bytes
        }
    }

    static let summaryLimit = 128
    private static let manifestLimit = 64 * 1024 * 1024

    private static func stagingSummary(_ reply: HelperReply) -> (folder: URL, kind: Kind, sources: Int, payloads: Int)? {
        guard case let .exited(status, bytes) = reply, status == 0 || status == 2,
              bytes.count <= summaryLimit, let summary = String(data: bytes, encoding: .utf8) else { return nil }
        let pattern = #"\A(/private/tmp/moonport-hardware-[a-zA-Z0-9]{6})\n(complete|partial) sources=([1-9][0-9]*) payloads=([1-9][0-9]*)\n\z"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: summary, range: NSRange(summary.startIndex..., in: summary)) else { return nil }
        let fields = (1...4).compactMap { Range(match.range(at: $0), in: summary).map { String(summary[$0]) } }
        guard fields.count == 4, let kind = Kind(rawValue: fields[1]), kind.status == status,
              let sources = Int(fields[2]), let payloads = Int(fields[3]), payloads <= sources else { return nil }
        return (URL(fileURLWithPath: fields[0], isDirectory: true), kind, sources, payloads)
    }

    static func verified(_ reply: HelperReply, destination: CaptureBridge.Destination,
                         now: () -> Date) -> PublishedCapture? {
        guard !Task.isCancelled, let summary = stagingSummary(reply) else { return nil }
        let staging = openParent(summary.folder.deletingLastPathComponent())
        guard staging >= 0 else { return nil }
        defer { close(staging) }
        guard let files = OpenCapture(parent: staging, name: summary.folder.lastPathComponent),
              let capture = verified(folder: summary.folder, parent: staging, files: files,
                                     kind: summary.kind, sources: summary.sources, payloads: summary.payloads) else { return nil }
        switch destination {
        case .staging: return capture
        case .desktop(let desktop): return capture.publish(to: desktop, from: staging, files: files, now: now)
        }
    }

    func isPublished() -> Bool {
        let parent = Self.openParent(folder.deletingLastPathComponent())
        guard parent >= 0 else { return false }
        defer { close(parent) }
        guard Self.identity(of: parent) == parentIdentity,
              let files = OpenCapture(parent: parent, name: folder.lastPathComponent),
              files.directoryIdentity == directoryIdentity, files.manifestIdentity == manifestIdentity else { return false }
        return Self.verified(folder: folder, parent: parent, files: files, kind: kind, sources: sources, payloads: payloads) == self
    }

    private static func verified(folder: URL, parent: Int32, files: OpenCapture,
                                 kind: Kind, sources: Int, payloads: Int) -> PublishedCapture? {
        guard let parentIdentity = identity(of: parent), let data = files.manifestData(),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifest.schemaVersion == 1, manifest.result == kind, manifest.sources.count == sources,
              manifest.sources.allSatisfy(\.valid) else { return nil }
        let paths = manifest.sources.compactMap(\.path)
        guard paths.count == payloads, Set(paths).count == payloads else { return nil }
        let affected = Set(manifest.sources.filter { $0.status != .ok && !$0.absentTool }.map(\.id))
        guard affected.isEmpty == (kind == .complete) else { return nil }
        let notes = Set(manifest.sources.flatMap(\.notes))
        guard parentMatches(folder.deletingLastPathComponent(), identity: parentIdentity),
              files.matches(parent: parent, name: folder.lastPathComponent) else { return nil }
        return PublishedCapture(folder: folder, kind: kind, sources: sources, payloads: payloads,
                                affected: Category.allCases.filter(affected.contains), notes: Note.allCases.filter(notes.contains),
                                parentIdentity: parentIdentity, directoryIdentity: files.directoryIdentity,
                                manifestIdentity: files.manifestIdentity)
    }

    private static func openParent(_ url: URL) -> Int32 {
        open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    }

    private static func identity(of fd: Int32) -> FileIdentity? {
        var info = stat()
        guard fstat(fd, &info) == 0 else { return nil }
        return FileIdentity(info)
    }

    private static func parentMatches(_ url: URL, identity: FileIdentity) -> Bool {
        let fd = openParent(url)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return Self.identity(of: fd) == identity
    }

    private func publish(to desktop: URL, from staging: Int32, files: OpenCapture, now: () -> Date) -> PublishedCapture? {
        guard !Task.isCancelled else { return nil }
        let destination = Self.openParent(desktop)
        guard destination >= 0 else { return nil }
        defer { close(destination) }
        guard let destinationIdentity = Self.identity(of: destination), destinationIdentity.owner == geteuid() else { return nil }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let basename = "Moonport Lens " + formatter.string(from: now())
        let sourceName = folder.lastPathComponent
        var name = basename
        for attempt in 0...1 {
            guard Self.parentMatches(desktop, identity: destinationIdentity),
                  Self.parentMatches(folder.deletingLastPathComponent(), identity: parentIdentity),
                  files.matches(parent: staging, name: sourceName), !Task.isCancelled else { return nil }
            if renameatx_np(staging, sourceName, destination, name, UInt32(RENAME_EXCL)) == 0 {
                let moved = PublishedCapture(folder: desktop.appendingPathComponent(name, isDirectory: true),
                                             kind: kind, sources: sources, payloads: payloads, affected: affected, notes: notes,
                                             parentIdentity: destinationIdentity, directoryIdentity: directoryIdentity,
                                             manifestIdentity: manifestIdentity)
                // Keep the source descriptors pinned until the reopened names have been checked.
                return withExtendedLifetime(files) { moved.isPublished() ? moved : nil }
            }
            guard errno == EEXIST, attempt == 0 else { return nil }
            name = basename + " " + UUID().uuidString
        }
        return nil
    }
}

struct CaptureBridge: Sendable {
    typealias Launch = @Sendable (URL, [String]) async -> HelperReply
    enum Destination: Sendable {
        case staging
        case desktop(URL)
    }

    let bundleURL: URL
    var destination: Destination = .staging
    var launch: Launch = HelperInvocation.run
    var now: @Sendable () -> Date = { Date() }

    @concurrent
    func capture() async -> PublishedCapture? {
        guard geteuid() != 0, bundleURL.isFileURL, bundleURL.path.hasPrefix("/") else { return nil }
        let helper = bundleURL.appendingPathComponent("Contents/Helpers/hardware-dump", isDirectory: false)
        let reply = await launch(helper, ["capture"])
        return PublishedCapture.verified(reply, destination: destination, now: now)
    }
}

// Process state and the two completion events are confined to the serial queue.
private final class HelperInvocation: @unchecked Sendable {
    private let queue = DispatchQueue(label: "hardware-dump.helper")
    private var process: Process?
    private var stopping = false
    private var status: Int32?
    private var output: Data?

    static func run(_ executable: URL, _ arguments: [String]) async -> HelperReply {
        let job = HelperInvocation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                job.queue.async { job.start(executable, arguments, continuation) }
            }
        } onCancel: {
            job.queue.async {
                guard !job.stopping else { return }
                job.stopping = true
                if let process = job.process, process.isRunning { process.terminate() }
            }
        }
    }

    private func start(_ executable: URL, _ arguments: [String], _ continuation: CheckedContinuation<HelperReply, Never>) {
        guard !stopping else { continuation.resume(returning: .failed); return }
        let child = Process()
        let pipe = Pipe()
        let done = DispatchGroup()
        child.executableURL = executable
        child.arguments = arguments
        child.currentDirectoryURL = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        child.environment = [:]
        child.standardInput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        child.standardOutput = pipe
        done.enter()
        child.terminationHandler = { child in
            let status = child.terminationReason == .exit ? child.terminationStatus : nil
            self.queue.async {
                self.status = status
                self.process = nil
                done.leave()
            }
        }
        do {
            try child.run()
        } catch {
            child.terminationHandler = nil
            done.leave()
            continuation.resume(returning: .launchFailed)
            return
        }
        process = child

        done.enter()
        let reader = pipe.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async {
            let bytes = Self.drain(reader)
            self.queue.async {
                self.output = bytes
                done.leave()
            }
        }
        done.notify(queue: queue) {
            let reply: HelperReply
            if self.stopping || self.output == nil { reply = .failed }
            else if let status = self.status, let output = self.output { reply = .exited(status, output) }
            else { reply = .signaled }
            continuation.resume(returning: reply)
        }
    }

    private static func drain(_ reader: FileHandle) -> Data? {
        defer { try? reader.close() }
        let limit = PublishedCapture.summaryLimit
        var bytes = Data()
        var overflow = false
        var buffer = [UInt8](repeating: 0, count: limit)
        while true {
            let count = read(reader.fileDescriptor, &buffer, limit)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { return overflow ? nil : bytes }
            if !overflow && count <= limit - bytes.count { bytes.append(contentsOf: buffer.prefix(count)) }
            else { overflow = true }
        }
    }
}

struct CapturePresentation: Equatable {
    static let failure = CapturePresentation(message: "Не удалось собрать данные или проверить папку. Не передавайте неполные файлы",
                                             path: nil)
    static let review = "Перед передачей проверьте все файлы."
    let message: String
    let path: String?

    init(_ capture: PublishedCapture?) {
        guard let capture else { self = Self.failure; return }
        let names = capture.affected.map(\.title).joined(separator: ", ")
        let title = capture.kind == .complete ? "Готово" : "Собрано частично. Не все данные получены (\(names))."
        self.init(message: ([title] + capture.notes.map(\.sentence)).joined(separator: "\n"), path: capture.folder.path)
    }

    private init(message: String, path: String?) {
        self.message = message
        self.path = path
    }
}

@MainActor
final class CaptureController {
    struct Effects {
        var isVisible: () -> Bool
        var focus: () -> Void
        var progress: (Bool) -> Void
        var present: (CapturePresentation) -> Void
        var reveal: (URL) -> Void
        var exit: () -> Void
    }

    private enum Phase {
        case consent, running, stopping, pending(PublishedCapture?), presented(PublishedCapture?), finished
    }

    private let bridge: CaptureBridge
    private let effects: Effects
    private var phase: Phase = .consent
    private var progressVisible = false
    private var job: Task<Void, Never>?
    private var recheck: Task<Void, Never>?

    init(bridge: CaptureBridge, effects: Effects) {
        self.bridge = bridge
        self.effects = effects
    }

    var isCapturing: Bool {
        switch phase {
        case .running, .stopping: true
        default: false
        }
    }

    #if PORTABLE_APP_TEST
    var presentedCapture: PublishedCapture? {
        if case .presented(let capture) = phase { return capture }
        return nil
    }
    #endif

    @discardableResult
    func confirm() -> Task<Void, Never>? {
        guard case .consent = phase else { return nil }
        phase = .running
        let job = Task {
            let capture = await bridge.capture()
            completed(capture)
        }
        self.job = job
        visibilityChanged()
        return job
    }

    @discardableResult
    func visibilityChanged() -> Task<Void, Never>? {
        guard effects.isVisible() else {
            setProgress(false)
            recheck?.cancel()
            recheck = nil
            return nil
        }
        if case .running = phase { setProgress(true) }
        guard case .pending(let capture) = phase else { return nil }
        guard let capture else { present(nil); return nil }
        if let recheck { return recheck }
        let task = Task {
            let verified = await Task.detached { capture.isPublished() }.value
            guard !Task.isCancelled else { return }
            recheck = nil
            if effects.isVisible() { present(verified ? capture : nil) }
            else if !verified { phase = .pending(nil) }
        }
        recheck = task
        return task
    }

    func reopen() {
        switch phase {
        case .stopping, .finished: return
        default: effects.focus(); visibilityChanged()
        }
    }

    func close() {
        switch phase {
        case .running:
            phase = .stopping
            setProgress(false)
            job?.cancel()
        case .stopping, .finished: break
        default: finish()
        }
    }

    private func completed(_ capture: PublishedCapture?) {
        job = nil
        if case .stopping = phase { finish(); return }
        guard case .running = phase else { return }
        setProgress(false)
        if effects.isVisible() { present(capture) }
        else { phase = .pending(capture) }
    }

    private func present(_ capture: PublishedCapture?) {
        // Finder may deactivate the app and trigger visibility callbacks synchronously.
        phase = .presented(capture)
        effects.present(CapturePresentation(capture))
        if let capture { effects.reveal(capture.folder) }
    }

    private func setProgress(_ visible: Bool) {
        guard visible != progressVisible else { return }
        progressVisible = visible
        effects.progress(visible)
    }

    private func finish() {
        phase = .finished
        recheck?.cancel()
        recheck = nil
        effects.exit()
    }
}

@MainActor
final class PortableWindow: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 216),
                                  styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    private let message = NSTextField(wrappingLabelWithString:
        "Модель Mac, версия macOS и данные оборудования будут сохранены в папке на Рабочем столе. Приложение ничего не отправляет. Перед передачей проверьте все файлы")
    private let path = NSTextField(wrappingLabelWithString: "")
    private let review = NSTextField(wrappingLabelWithString: CapturePresentation.review)
    private let spinner = NSProgressIndicator()
    private let confirmButton = NSButton(title: "Собрать", target: nil, action: nil)
    private let closeButton = NSButton(title: "Отмена", target: nil, action: nil)
    private lazy var content = NSStackView(views: [message, spinner, path, review, NSStackView(views: [closeButton, confirmButton])])
    private var awaitingTermination = false
    private lazy var controller = CaptureController(bridge: CaptureBridge(
        bundleURL: Bundle.main.bundleURL,
        destination: .desktop(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true))
    ), effects: .init(
        isVisible: { [unowned self] in self.isVisible },
        focus: { [unowned self] in self.focus() },
        progress: { [unowned self] in self.setProgress($0) },
        present: { [unowned self] in self.present($0) },
        reveal: { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
        exit: { [unowned self] in self.exit() }))

    private var isVisible: Bool {
        NSApp.isActive && !NSApp.isHidden && window.isVisible && !window.isMiniaturized
            && window.occlusionState.contains(.visible)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.title = "Moonport Lens"
        window.isReleasedWhenClosed = false
        window.delegate = self
        confirmButton.target = self
        confirmButton.action = #selector(confirm)
        confirmButton.keyEquivalent = "\r"
        closeButton.target = self
        closeButton.action = #selector(close)
        closeButton.keyEquivalent = "\u{1b}"
        installContent()

        // A regular app needs menu actions for system hide and quit shortcuts.
        let menuBar = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Скрыть", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Завершить", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        menuBar.addItem(appItem)
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Правка")
        editMenu.addItem(withTitle: "Копировать", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editItem.submenu = editMenu
        menuBar.addItem(editItem)
        NSApp.mainMenu = menuBar

        window.center()
        focus()
        NSApp.activate()
    }

    private func installContent() {
        path.isSelectable = true
        path.isHidden = true
        review.isHidden = true
        for label in [message, path, review] { label.preferredMaxLayoutWidth = 472 }
        spinner.style = .spinning
        spinner.isIndeterminate = true
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true

        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        content.translatesAutoresizingMaskIntoConstraints = false
        window.contentView?.addSubview(content)
        if let view = window.contentView {
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
                content.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
                content.topAnchor.constraint(equalTo: view.topAnchor, constant: 24),
                content.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -24),
            ])
        }
    }

    private func focus() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        controller.reopen()
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) { controller.visibilityChanged() }
    func applicationDidResignActive(_ notification: Notification) { controller.visibilityChanged() }
    func applicationDidHide(_ notification: Notification) { controller.visibilityChanged() }
    func applicationDidUnhide(_ notification: Notification) { controller.visibilityChanged() }
    func windowDidChangeOcclusionState(_ notification: Notification) { controller.visibilityChanged() }
    func windowDidMiniaturize(_ notification: Notification) { controller.visibilityChanged() }
    func windowDidDeminiaturize(_ notification: Notification) { controller.visibilityChanged() }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        controller.close()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard controller.isCapturing else { return .terminateNow }
        awaitingTermination = true
        controller.close()
        return .terminateLater
    }

    @objc private func confirm() {
        guard controller.confirm() != nil else { return }
        confirmButton.isEnabled = false
        confirmButton.isHidden = true
    }

    @objc private func close() { window.performClose(nil) }

    private func setProgress(_ visible: Bool) {
        if visible {
            message.stringValue = "Собираем данные…"
            message.isHidden = false
            spinner.isHidden = false
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            message.isHidden = true
        }
    }

    private func present(_ presentation: CapturePresentation) {
        message.stringValue = presentation.message
        message.isHidden = false
        closeButton.title = "Закрыть"
        if let folder = presentation.path {
            path.stringValue = folder
            path.isHidden = false
            review.isHidden = false
        }
        let minimumHeight = ceil(content.fittingSize.height) + 48
        let frame = window.contentRect(forFrameRect: window.frame)
        if minimumHeight > frame.height {
            window.setContentSize(NSSize(width: frame.width, height: minimumHeight))
        }
    }

    #if PORTABLE_APP_TEST
    func fits(_ presentation: CapturePresentation) -> Bool {
        installContent()
        confirmButton.isHidden = true
        present(presentation)
        guard let view = window.contentView else { return false }
        view.layoutSubtreeIfNeeded()
        return view.bounds.width == 520 && view.bounds.height > 216 && path.isSelectable && closeButton.title == "Закрыть" &&
            [message, path, review, closeButton].allSatisfy {
                !$0.isHiddenOrHasHiddenAncestor && view.bounds.contains($0.convert($0.bounds, to: view)) &&
                    $0.bounds.height >= floor($0.fittingSize.height)
            }
    }
    #endif

    private func exit() {
        if awaitingTermination { NSApp.reply(toApplicationShouldTerminate: true) }
        else { NSApp.terminate(nil) }
    }
}

#if !PORTABLE_APP_TEST
@main
private struct HardwareDumpApp {
    @MainActor
    static func main() {
        guard geteuid() != 0 else { Darwin.exit(64) }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let window = PortableWindow()
        app.delegate = window
        withExtendedLifetime(window) { app.run() }
    }
}
#endif
