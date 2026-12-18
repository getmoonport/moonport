import Darwin
import Foundation

enum DumpError: Error { case validation, publication, interrupted }

enum SourceID: String, CaseIterable {
    case cpu, gpu, storage, sysctl, ioreport, smc, os, battery
    case hardware = "sp-hardware", power = "sp-power", batt = "pmset-batt"
    case custom = "pmset-custom", general = "pmset-general"
    case diskList = "diskutil-list", diskInfo = "diskutil-info", smartctl

    func path(disk: String?) -> String? {
        switch self {
        case .cpu, .gpu, .storage, .sysctl, .ioreport, .smc: return rawValue + ".json"
        case .os: return nil
        case .battery: return "battery.plist"
        case .diskInfo, .smartctl:
            guard let disk, diskName(disk) else { return nil }
            return "commands/\(rawValue)-\(disk).txt"
        default: return "commands/\(rawValue).txt"
        }
    }
}

func diskName(_ value: String) -> Bool {
    matches(value, "disk[0-9]+") && value.utf8.count <= 255 - "diskutil-info-.txt".utf8.count
}

enum Status: String { case ok, partial, missing, denied, unsupported, invalid, failed, skipped }

enum CaptureNote: String, CaseIterable {
    case labelsHidden = "labels-hidden"
    case linesHidden = "lines-hidden"
    case sensorsOmitted = "sensors-omitted"
    case onBattery = "on-battery"
    case smartctlAbsent = "smartctl-absent"
}

struct Issue {
    let status: Status
    let reason: String
    var operation: String? = nil
    var index: Int? = nil
    var errnoCode: Int32? = nil
    var kernel: Int32? = nil
    var smc: UInt8? = nil
    var exit: Int32? = nil
    var signal: Int32? = nil
    var key: String? = nil
    var note: CaptureNote? = nil

    var withheldSensorRead: Bool {
        status == .invalid && reason == "withheld" && operation == "read" && index != nil && key != nil
    }

    var object: Object {
        var row: Object = ["status": status.rawValue, "reason": reason]
        row["operation"] = operation
        row["index"] = index
        row["errno"] = errnoCode
        row["kernel"] = kernel
        row["smc"] = smc
        row["exit"] = exit
        row["signal"] = signal
        row["key"] = key
        return row
    }

    static func posix(_ code: Int32, operation: String) -> Issue {
        let status: Status
        switch code {
        case ENOENT, ENXIO: status = .missing
        case EACCES, EPERM: status = .denied
        default: status = .failed
        }
        return Issue(status: status, reason: "errno", operation: operation, errnoCode: code)
    }
}

struct Source {
    let id: SourceID
    var disk: String? = nil
    var issue: Issue? = nil
    var subreads: [Issue] = []
    var payload: Any? = nil
    var format: Encoding = .json

    func prepared() throws -> (Object, Artifact?) {
        var row = issue?.object ?? [:]
        row["id"] = id.rawValue
        if let disk {
            guard diskName(disk) else { throw DumpError.validation }
            row["disk"] = disk
        }
        if !subreads.isEmpty { row["issues"] = subreads.map(\.object) }
        guard let payload else {
            if let issue, id == .smartctl, disk != nil, issue.note == .smartctlAbsent,
               issue.status == .missing, issue.reason == "tool", issue.object.count == 2, subreads.isEmpty {
                row["notes"] = [CaptureNote.smartctlAbsent.rawValue]
            } else if issue == nil || issue?.status == .ok {
                row["status"] = Status.invalid.rawValue
                row["reason"] = "missing-payload"
            }
            return (row, nil)
        }
        guard let path = id.path(disk: disk) else { throw DumpError.validation }
        do {
            let bytes = try format.encode(payload)
            guard !bytes.isEmpty else { throw DumpError.validation }
            let omissions = subreads.compactMap(omission)
            let notes = Set(omissions)
            if !notes.isEmpty { row["notes"] = CaptureNote.allCases.filter(notes.contains).map(\.rawValue) }
            if issue == nil || issue?.status == .ok {
                row["status"] = issue == nil && omissions.count == subreads.count ? Status.ok.rawValue : Status.partial.rawValue
            }
            row["path"] = path
            row["format"] = format.rawValue
            return (row, Artifact(path: path, bytes: bytes))
        } catch {
            row["status"] = "invalid"
            row["reason"] = "round-trip"
            return (row, nil)
        }
    }

    private func omission(_ issue: Issue) -> CaptureNote? {
        guard let index = issue.index, index >= 0 else { return nil }
        switch (id, issue.note) {
        case (.ioreport, .labelsHidden):
            guard issue.status == .partial, issue.operation == "channel",
                  ["group-withheld", "subgroup-withheld", "channel-withheld"].contains(issue.reason) else { return nil }
        case (.power, .linesHidden), (.batt, .linesHidden), (.custom, .linesHidden), (.general, .linesHidden):
            guard issue.status == .invalid, issue.reason == "withheld", issue.operation == "line" else { return nil }
        case (.smc, .sensorsOmitted):
            guard issue.withheldSensorRead else { return nil }
        case (.battery, .onBattery):
            guard issue.status == .missing, issue.reason == "field", issue.operation == "Watts" else { return nil }
        default:
            return nil
        }
        return issue.note
    }
}

struct Artifact {
    let path: String
    let bytes: Data
}

struct Capture {
    let directory: String
    let complete: Bool
    let payloads: Int
    let sources: Int

    var status: Int32 { complete ? 0 : 2 }
    var summary: String {
        "\(directory)\n\(complete ? "complete" : "partial") sources=\(sources) payloads=\(payloads)"
    }
}

struct PrivateFolder {
    let path: String
    private let root: Int32
    private let commands: Int32

    init() throws {
        var template = Array("/private/tmp/moonport-hardware-XXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { throw DumpError.publication }
        path = String(decoding: template.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard fchmodat(AT_FDCWD, path, 0o700, AT_SYMLINK_NOFOLLOW) == 0 else { throw DumpError.publication }
        root = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw DumpError.publication }
        guard mkdirat(root, "commands", 0o700) == 0 else {
            close(root)
            throw DumpError.publication
        }
        commands = openat(root, "commands", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard commands >= 0 else {
            close(root)
            throw DumpError.publication
        }
    }

    func closeHandles() {
        close(commands)
        close(root)
    }

    func write(_ artifact: Artifact) throws {
        let parts = artifact.path.split(separator: "/", omittingEmptySubsequences: false)
        guard let last = parts.last, matches(String(last), "[a-z0-9-]+\\.(json|plist|txt)"),
              parts.count == 1 || (parts.count == 2 && parts[0] == "commands"),
              artifact.path != "manifest.json" else { throw DumpError.validation }
        try write(artifact.bytes, name: String(last), in: parts.count == 1 ? root : commands)
    }

    func commit(_ manifest: Data) throws {
        try write(manifest, name: ".inventory", in: root)
        guard !Task.isCancelled else { throw DumpError.interrupted }
        guard renameatx_np(root, ".inventory", root, "manifest.json", UInt32(RENAME_EXCL)) == 0 else {
            throw DumpError.publication
        }
    }

    private func write(_ data: Data, name: String, in directory: Int32) throws {
        guard !Task.isCancelled else { throw DumpError.interrupted }
        let fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DumpError.publication }
        let written = data.withUnsafeBytes { bytes -> Bool in
            guard let start = bytes.baseAddress else { return false }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, start.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return fsync(fd) == 0
        }
        let closed = close(fd)
        guard written, closed == 0 else { throw DumpError.publication }
    }
}

@MainActor
struct Session {
    let redaction: Redaction
    let osVersion: OperatingSystemVersion
    let logicalCount: Int
    let activeCount: Int
    let registry: RegistryReading
    let sysctl: (String, Int?) -> SysctlReply
    let smc: SMCTransport
    let run: CommandInvocation.Run
    let report: (ReportScope) async -> CommandOutcome
    let smartTool: () -> SmartTool

    static func live() -> Session {
        let info = ProcessInfo.processInfo
        return Session(redaction: Redaction(identity: ReportIdentityReader.current()),
                       osVersion: info.operatingSystemVersion,
                       logicalCount: info.processorCount, activeCount: info.activeProcessorCount,
                       registry: LiveRegistry(), sysctl: SysctlReply.live, smc: LiveSMC(),
                       run: CommandInvocation.live, report: ReportScope.live, smartTool: SmartTool.live)
    }

    func collect() async throws -> [Source] {
        var sources: [Source] = []
        try Task.checkCancellation()
        sources.append(registry.cpu(activeCount: activeCount, redaction: redaction))
        try Task.checkCancellation()
        sources.append(registry.gpu())
        try Task.checkCancellation()
        sources.append(SysctlCapture.capture(read: sysctl, logicalCount: logicalCount, redaction: redaction))
        try Task.checkCancellation()
        sources.append(await IOReportInventory.capture(query: report, redaction: redaction))
        try Task.checkCancellation()
        sources.append(SMCCapture.capture(smc, redaction: redaction))
        try Task.checkCancellation()
        sources += try await Commands(redaction: redaction, run: run, registry: registry, smartTool: smartTool).capture()
        try Task.checkCancellation()
        return sources
    }

    func publish(_ sources: [Source], folder: () throws -> PrivateFolder = { try PrivateFolder() },
                 beforeWrite: (PrivateFolder, String) throws -> Void = { _, _ in }) throws -> Capture {
        var os: Object = [:]
        var rows: [Object] = []
        var artifacts: [Artifact] = []
        for (field, component) in [("major", osVersion.majorVersion), ("minor", osVersion.minorVersion),
                                   ("patch", osVersion.patchVersion)] {
            if component >= 0 { os[field] = component }
            else { rows.append(["id": "os", "status": "missing", "reason": "component", "operation": field]) }
        }
        for source in sources {
            let (row, artifact) = try source.prepared()
            rows.append(row)
            if let artifact { artifacts.append(artifact) }
        }
        guard !artifacts.isEmpty else { throw DumpError.validation }
        let complete = rows.allSatisfy {
            $0["status"] as? String == Status.ok.rawValue ||
                ($0["status"] as? String == Status.missing.rawValue && $0["path"] == nil &&
                 $0["notes"] as? [String] == [CaptureNote.smartctlAbsent.rawValue])
        }
        let manifest = try Encoding.json.encode([
            "schemaVersion": 1, "macOS": os, "result": complete ? "complete" : "partial", "sources": rows
        ] as Object)
        try Task.checkCancellation()
        let folder = try folder()
        defer { folder.closeHandles() }
        for artifact in artifacts {
            try beforeWrite(folder, artifact.path)
            try folder.write(artifact)
        }
        try beforeWrite(folder, "manifest.json")
        try folder.commit(manifest)
        return Capture(directory: folder.path, complete: complete, payloads: artifacts.count, sources: rows.count)
    }
}

@main
struct HardwareDump {
    enum Mode: String { case capture, test, liveCanary, reportAll = "_report-all", reportCPU = "_report-cpu" }

    static func mode(_ args: [String], uid: uid_t, live: Bool, child: Bool) -> Mode? {
        guard uid != 0, args.count == 1, let mode = Mode(rawValue: args[0]) else { return nil }
        switch mode {
        case .liveCanary: return live ? mode : nil
        case .reportAll, .reportCPU: return child ? mode : nil
        default: return mode
        }
    }

    @MainActor
    static func main() async {
        let environment = ProcessInfo.processInfo.environment
        guard let mode = mode(Array(CommandLine.arguments.dropFirst()), uid: geteuid(),
                              live: environment["MACDASH_LIVE"] == "1",
                              child: environment["MOONPORT_HARDWARE_REPORT_CHILD"] == "1") else { exit(64) }
        if mode == .reportAll || mode == .reportCPU {
            exit(IOReportInventory.child(mode == .reportAll ? .all : .cpu))
        }
        let task = Task { @MainActor () -> Int32 in
            do {
                switch mode {
                case .test: try await HardwareDumpTests.offline(); return 0
                case .liveCanary: try await HardwareDumpTests.live(Session.live()); return 0
                case .capture:
                    let session = Session.live()
                    let capture = try session.publish(try await session.collect())
                    print(capture.summary)
                    return capture.status
                default: return 64
                }
            } catch {
                print("hardware-dump failed")
                return 1
            }
        }
        let signals = [SIGINT, SIGTERM, SIGHUP].map { code in
            Darwin.signal(code, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: code, queue: .global())
            source.setEventHandler { task.cancel() }
            source.resume()
            return source
        }
        let status = await task.value
        for source in signals { source.cancel() }
        exit(status)
    }
}
