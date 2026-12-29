import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO

struct FreshError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func freshRequire(_ condition: Bool, _ message: String) throws {
    guard condition else { throw FreshError(message) }
}

func freshSHA(_ data: Data) -> String {
    freshHex(Data(SHA256.hash(data: data)))
}

func freshHex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

func freshMatches(_ text: String, _ pattern: String) -> Bool {
    text.range(of: "\\A" + pattern + "\\z", options: .regularExpression) != nil
}

func freshLines(_ data: Data) throws -> [String] {
    guard data.last == 10, !data.contains(13), !data.contains(0),
          let text = String(data: data, encoding: .utf8) else {
        throw FreshError("expected strict UTF-8 with LF endings and final LF")
    }
    return text.dropLast().split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
}

func freshFields(_ row: String) -> [String] {
    row.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
}

func freshDecimal(_ text: String) -> Int64? {
    guard let value = Int64(text), value >= 0, String(value) == text else { return nil }
    return value
}

struct FreshPlanSlot {
    let ordinal: Int
    let family: String
    let state: String
    let side: String

    var fields: [String] { [String(ordinal), family, state, side] }
}

enum FreshPlan {
    static let inventory = """
    battery content-battery-normal-dark
    battery content-battery-raw-dark
    battery content-battery-adapter-wide-dark
    battery content-battery-partial-dark
    battery content-battery-failed-empty-dark
    battery content-battery-serial-dark
    battery content-battery-contrast-details-dark
    battery content-battery-ru-844-dark
    battery content-battery-bars-dark
    battery content-battery-page-844-light
    battery content-battery-details-light
    battery content-battery-raw-light
    battery content-battery-minimal-light
    battery content-battery-service-light
    battery content-battery-reading-light
    battery content-battery-failed-saved-light
    battery content-battery-inspect-light
    battery content-battery-inspect-low-light
    battery content-battery-contrast-light
    battery content-battery-ru-844-light
    phone content-iphone-tiles-dark
    phone content-iphone-menu-dark
    phone content-iphone-battery-dark
    phone content-iphone-history-ranges-dark
    phone content-iphone-logs-dark
    phone content-iphone-logs-actions-dark
    phone content-iphone-import-dark
    phone content-iphone-identity-dark
    phone content-iphone-firmware-download-dark
    phone content-iphone-firmware-confirm-dark
    phone content-iphone-tile-health-light
    phone content-iphone-menu-narrow-light
    phone content-iphone-notices-light
    phone content-iphone-history-light
    phone content-iphone-history-sparse-light
    phone content-iphone-import-light
    phone content-iphone-firmware-light
    phone content-iphone-firmware-download-light
    phone content-iphone-firmware-download-resume-light
    phone content-iphone-firmware-narrow-light
    phone content-iphone-dialogs-light
    soc content-soc-chart-hover-top-dark
    soc content-soc-chart-hover-left-dark
    soc content-soc-chart-hover-right-dark
    soc content-soc-ru-narrow-dark
    soc content-soc-bars-dark
    soc content-memory-overview-swap-dark
    soc content-memory-overview-ru-failed-844-dark
    soc content-processes-cpu-open-dark
    soc content-home-soc-rows-narrow-dark
    soc content-home-soc-rows-narrow-ru-dark
    soc content-soc-chart-hover-right-light
    soc content-memory-overview-pinned-spectrum-light
    soc content-memory-overview-contrast-tiny-light
    soc content-memory-ranking-partial-light
    soc content-memory-header-light
    soc content-memory-page-900-light
    soc content-processes-cpu-confirm-light
    soc content-processes-cpu-quitting-light
    soc content-home-soc-rows-light
    history content-history-tooltip-dark
    history content-history-states-dark
    history content-history-since-states-dark
    history content-history-tooltip-light
    history content-history-narrow-light
    history content-history-bars-light
    """

    static let slots: [FreshPlanSlot] = inventory.split(separator: "\n").enumerated().flatMap { index, line in
        let fields = line.split(separator: " ").map(String.init)
        return ["A", "B"].enumerated().map { offset, side in
            FreshPlanSlot(ordinal: 2 * index + offset + 1, family: fields[0], state: fields[1], side: side)
        }
    }
    static let bytes = Data(slots.map { $0.fields.joined(separator: "\t") + "\n" }.joined().utf8)
}

struct FreshIdentity: Hashable, Encodable {
    let device: Int32
    let inode: UInt64

    init(_ stat: stat) {
        device = stat.st_dev
        inode = stat.st_ino
    }
}

func freshComponents(_ path: String, absolute: Bool) throws -> [String] {
    let value = absolute ? String(path.dropFirst()) : path
    let components = value.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    try freshRequire(path.hasPrefix("/") == absolute && !path.contains("\0")
                     && components.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." },
                     "noncanonical path \(path)")
    return components
}

func freshDescends(_ path: String, from parent: String) -> Bool {
    path.utf8.starts(with: (parent + "/").utf8)
}

func freshOverlaps(_ first: String, _ second: String) -> Bool {
    first == second || freshDescends(first, from: second) || freshDescends(second, from: first)
}

func freshHasPath(_ descriptor: Int32, _ path: String) -> Bool {
    var canonical = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    let result = canonical.withUnsafeMutableBytes { fcntl(descriptor, F_GETPATH, $0.baseAddress!) }
    let bytes = canonical.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    return result == 0 && bytes.elementsEqual(path.utf8)
}

final class FreshDirectory {
    let path: String
    let descriptor: Int32
    let identity: FreshIdentity

    init(path: String, base: FreshDirectory? = nil) throws {
        let suffix: String
        if let base {
            try freshRequire(freshDescends(path, from: base.path), "path outside approved root: \(path)")
            suffix = String(decoding: path.utf8.dropFirst(base.path.utf8.count + 1), as: UTF8.self)
        } else {
            suffix = path
        }
        let components = try freshComponents(suffix, absolute: base == nil)
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = base.map { dup($0.descriptor) } ?? open("/", flags)
        guard fd >= 0 else { throw FreshError("cannot open parent of \(path) (errno \(errno))") }
        var keep = false
        defer { if !keep { close(fd) } }
        for component in components {
            let next = openat(fd, component, flags)
            guard next >= 0 else {
                throw FreshError("directory missing, symlink or unsafe component \(component) in \(path) (errno \(errno))")
            }
            close(fd)
            fd = next
        }
        try freshRequire(freshHasPath(fd, path), "directory is an alias or noncanonical: \(path)")
        var details = stat()
        try freshRequire(fstat(fd, &details) == 0, "cannot stat directory \(path)")
        self.path = path
        descriptor = fd
        identity = FreshIdentity(details)
        keep = true
    }

    deinit { close(descriptor) }

    func info(_ name: String) throws -> stat? {
        var result = stat()
        if fstatat(descriptor, name, &result, AT_SYMLINK_NOFOLLOW) == 0 { return result }
        if errno == ENOENT { return nil }
        throw FreshError("cannot stat \(path)/\(name) (errno \(errno))")
    }

    func entries() throws -> Set<String> {
        let copy = dup(descriptor)
        guard copy >= 0 else { throw FreshError("cannot open membership at \(path)") }
        guard let directory = fdopendir(copy) else {
            close(copy)
            throw FreshError("cannot read membership at \(path)")
        }
        defer { closedir(directory) }
        var names = Set<String>()
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                try freshRequire(errno == 0, "incomplete directory membership at \(path)")
                return names
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                String(bytes: bytes.prefix(Int(entry.pointee.d_namlen)), encoding: .utf8)
            }
            guard let name else { throw FreshError("invalid UTF-8 member at \(path)") }
            if name != "." && name != ".." {
                try freshRequire(names.insert(name).inserted, "ambiguous membership at \(path)")
            }
        }
    }
}

struct FreshArtifact: Encodable {
    let path: String
    let filesystemBytes: Int64
    let dataBytes: Int
    let identity: FreshIdentity
    let sha256: String
}

final class FreshFiles {
    var identities: [FreshIdentity: String] = [:]

    func read(_ directory: FreshDirectory, _ name: String) throws -> (Data, FreshArtifact)? {
        let path = directory.path + "/" + name
        guard let listed = try directory.info(name) else { return nil }
        func ordinary(_ details: stat) -> Bool {
            details.st_mode & S_IFMT == S_IFREG && details.st_nlink == 1
        }
        try freshRequire(ordinary(listed), "expected an ordinary single-link file: \(path)")
        let fd = openat(directory.descriptor, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw FreshError("cannot open \(path) (errno \(errno))") }
        defer { close(fd) }
        try freshRequire(freshHasPath(fd, path), "file is an alias or noncanonical: \(path)")
        var before = stat()
        func same(_ a: stat, _ b: stat) -> Bool {
            FreshIdentity(a) == FreshIdentity(b) && ordinary(b) && a.st_size == b.st_size
                && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
                && a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
        }
        try freshRequire(fstat(fd, &before) == 0 && same(listed, before), "file changed before read: \(path)")
        let identity = FreshIdentity(before)
        if let other = identities[identity] { throw FreshError("shared file identity: \(other) and \(path)") }
        identities[identity] = path
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
        var after = stat()
        let current = try directory.info(name)
        try freshRequire(fstat(fd, &after) == 0 && same(before, after) && data.count == before.st_size
                         && current.map { same(before, $0) } == true, "file changed across read: \(path)")
        return (data, FreshArtifact(path: path, filesystemBytes: before.st_size, dataBytes: data.count,
                                    identity: identity, sha256: freshSHA(data)))
    }
}

struct FreshIssue: Encodable {
    let location: String
    let cause: String

    init(_ location: String, _ cause: String) {
        self.location = location
        self.cause = cause
    }
}

enum FreshFormat {
    static let indexNames = ["plan.tsv", "context.tsv", "source.tsv", "references.tsv", "environment.tsv", "receipts.tsv"]
    static let artifactNames = ["swift-test.log", "rendered.tsv", "png", "results.tsv", "timing.txt"]
    static let columns = ["state", "alpha", "hole_px", "bbox_pt", "regions", "diff_pct", "threshold", "verdict", "text"]
    static let environmentKeys = [
        "host", "account", "macos", "xcode", "swift", "helper", "helperSHA", "process", "screen",
        "reduceTransparency", "increaseContrast", "accent", "scrollbars", "localeGlobal", "dateFormatGlobal",
        "frameworks", "libraries", "pins", "mode", "live", "rule", "processLine", "localeLine", "pinLine", "restoreLine"
    ]
    static let pinTokens = [
        "-AppleLocale", "en_US", "-AppleLanguages", "(en-US)",
        "-AppleICUDateFormatStrings", "{ 1 = \"dd.MM.y\"; }", "-AppleICUTimeFormatStrings", "{ }",
        "-AppleICUForce24HourTime", "NO", "-AppleICUForce12HourTime", "NO",
        "-AppleFirstWeekday", "{ }", "-AppleMinDaysInFirstWeek", "{ }", "-AppleICUNumberSymbols", "{ }"
    ]
    static let pins = pinTokens.map { freshHex(Data($0.utf8)) }.joined(separator: ",")
    static let processLine = "SNAPSHOT-ENV: process=swiftpm-testing-helper effective AppleLocale=en_US app-domain AppleLocale=unset"
    static let pinLine = "SNAPSHOT-ENV: language choice was en, pinned to en"
    static let restoreLine = "SNAPSHOT-ENV: language choice restored to en"

    static func hash(_ value: String) -> Bool { freshMatches(value, "[0-9a-f]{64}") }
    static func uuid(_ value: String) -> UUID? {
        guard let uuid = UUID(uuidString: value), uuid.uuidString.lowercased() == value.lowercased() else { return nil }
        return uuid
    }

    static func tsv(_ data: Data, columns: Int) throws -> [[String]] {
        try freshLines(data).map {
            let fields = freshFields($0)
            try freshRequire(fields.count == columns && fields.allSatisfy { !$0.isEmpty }, "malformed TSV row: \($0)")
            return fields
        }
    }

    static func inventory(_ data: Data, references: Bool) throws -> Set<String> {
        var paths = Set<String>()
        var previous: String?
        for row in try tsv(data, columns: 2) {
            let path = row[1]
            _ = try freshComponents(path, absolute: false)
            let acceptable = references ? path.hasPrefix("Tests/Snapshots/")
                : path == "Package.swift" || path == "Package.resolved" || path == "tools/visual/vbtool.swift"
                    || path.hasPrefix("Sources/") || (path.hasPrefix("Tests/") && path != "Tests/Snapshots"
                        && !path.hasPrefix("Tests/Snapshots/"))
            try freshRequire(hash(row[0]) && acceptable && paths.insert(path).inserted
                             && previous.map { $0.utf8.lexicographicallyPrecedes(path.utf8) } != false,
                             "invalid inventory digest, scope, identity or order for \(path)")
            previous = path
        }
        for path in paths {
            let components = path.split(separator: "/")
            for end in 1..<components.count {
                try freshRequire(!paths.contains(components.prefix(end).joined(separator: "/")),
                                 "inventory file is also a directory: \(path)")
            }
        }
        if !references {
            try freshRequire(paths.contains("Package.swift") && paths.contains("tools/visual/vbtool.swift")
                             && paths.contains { $0.hasPrefix("Sources/") } && paths.contains { $0.hasPrefix("Tests/") },
                             "incomplete source inventory")
        } else {
            try freshRequire(paths.contains("Tests/Snapshots/manifest.txt"), "missing reference manifest")
        }
        return paths
    }

    static func environment(_ data: Data) throws -> [String] {
        let rows = try tsv(data, columns: 2)
        try freshRequire(rows.map { $0[0] } == environmentKeys, "missing, extra or unordered environment keys")
        let values = Dictionary(uniqueKeysWithValues: rows.map { ($0[0], $0[1]) })
        let helper = values["helper"]!
        let frameworks = values["frameworks"]!
        let libraries = values["libraries"]!
        let helperComponents = try freshComponents(helper, absolute: true)
        let libraryComponents = try freshComponents(libraries, absolute: true)
        let platform = "/" + libraryComponents.dropLast(2).joined(separator: "/")
        let expectedFrameworks = platform + "/Library/Frameworks:" + platform + "/Library/PrivateFrameworks"
        try freshRequire(helperComponents.last == "swiftpm-testing-helper" && hash(values["helperSHA"]!)
                         && values["process"] == helperComponents.last, "invalid direct helper identity")
        try freshRequire(platform != "/" && libraries == platform + "/usr/lib" && frameworks == expectedFrameworks,
                         "invalid direct invocation frameworks or libraries")
        try freshRequire(values["pins"] == pins && values["mode"] == "candidate" && values["live"] == "0"
                         && values["rule"] == "channel_tolerance=24 max_changed_pixels=0",
                         "changed pins, mode, live value or comparator rule")
        let locale = values["localeLine"]!
        let prefix = #"SNAPSHOT-ENV: current=en_US autoupdating=en_US languages=["en-US"] time="#
        try freshRequire(values["processLine"] == processLine && values["pinLine"] == pinLine
                         && values["restoreLine"] == restoreLine && locale.hasPrefix(prefix)
                         && freshMatches(String(locale.dropFirst(prefix.count)),
                                         #"[^\t]+ date=[^\t]+ firstWeekday=1 decimal=\. grouping=,"#),
                         "invalid predeclared SNAPSHOT-ENV lines")
        return [processLine, locale, pinLine, restoreLine]
    }

    static func footer(_ state: String) -> String { "# only: \(state)\n# complete 1 states (filtered)\n" }

    static func result(_ data: Data, state: String, reference: Bool?) throws -> (Data, String) {
        let lines = try freshLines(data)
        try freshRequire(lines.first == columns.joined(separator: "\t"), "bad results.tsv header")
        try freshRequire(lines.count == 4 && lines[2] == "# only: \(state)" && lines[3] == "# complete 1 states (filtered)",
                         "unexpected results.tsv row count, filter or trailer")
        let fields = freshFields(lines[1])
        try freshRequire(fields.count == 9 && fields[0] == state, "wrong results.tsv state or field count")
        try freshRequire(fields[1] == "n/a" && fields[2] == "0" && fields[3] == "-" && fields[4] == "-"
                         && fields[6] == "0 px" && fields[8] == "-", "unexpected results.tsv fixed columns")
        let verdict = fields[7]
        let percentage = fields[5]
        let valid: Bool
        switch verdict {
        case "same": valid = percentage == "0.0000"
        case "CHANGED":
            valid = freshMatches(percentage, #"[0-9]+\.[0-9]{4}"#) && Double(percentage).map { (0...100).contains($0) } == true
        case "SIZE-CHANGED": valid = percentage == "100.0000"
        case "NO-REF": valid = percentage == "-"
        default: valid = false
        }
        try freshRequire(valid, "invalid results.tsv percentage or reference verdict: \(lines[1])")
        if let reference {
            try freshRequire((verdict == "NO-REF") != reference, "results.tsv disagrees with reference membership")
        }
        let start = data.index(after: data.firstIndex(of: 10)!)
        let end = data.index(after: data[start...].firstIndex(of: 10)!)
        return (Data(data[start..<end]), verdict)
    }

    static func timing(_ data: Data) throws {
        let lines = try freshLines(data)
        let prefix = "render_seconds: "
        try freshRequire(lines.count == 1 && lines[0].hasPrefix(prefix)
                         && Double(lines[0].dropFirst(prefix.count)).map { $0.isFinite && $0 >= 0 } == true,
                         "missing or invalid single render_seconds entry")
    }
}

struct FreshLog {
    static let suites = ["SerialTests", "SnapshotTests", "IPhoneTileMenuGlyphSnapshotTests", "IPhoneTileMenuLayoutTests"]
    static let owners = [
        "contentStates()": "SnapshotTests", "scrollerStyleIsOverlay()": "SnapshotTests",
        "formattingLocaleIsEnUS()": "SnapshotTests", "captureOfMissingWindowThrows()": "SnapshotTests",
        "flatImageCountsAsBlank()": "SnapshotTests", "inkIsCentredAndSized()": "IPhoneTileMenuGlyphSnapshotTests",
        "panelAnchorAtRest()": "IPhoneTileMenuLayoutTests", "panelAnchorLiftedFollowsTilePose()": "IPhoneTileMenuLayoutTests"
    ]
    static let duration = #"[0-9]+(?:\.[0-9]+)? seconds"#
    static let content = "contentStates()"
    static let primaryMarker = ": snapshot failed, run stopped: snapshot readiness "
    static let issuePrefix = "✘ Test contentStates() recorded an issue"

    let samples: Int?
    let stop: String?

    static func diagnostic(_ data: Data) -> String? {
        String(decoding: data, as: UTF8.self).split(separator: "\n")
            .first { $0.contains(primaryMarker) }.map {
                $0.hasPrefix("↳ ") ? String($0.dropFirst(2)) : String($0)
            }
    }

    static func failureEvidence(_ data: Data, path: String) -> [FreshIssue] {
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        var evidence: [FreshIssue] = []
        var afterIssue = false
        for (index, line) in lines.enumerated() {
            if line.hasPrefix("✘ ") || (afterIssue && line.hasPrefix("↳ ")) {
                evidence.append(FreshIssue("\(path):\(index + 1)", String(line)))
            }
            afterIssue = line.contains("recorded an issue")
        }
        return evidence
    }

    static func stopReason(_ line: String, state: String) -> String? {
        let prefix = state + primaryMarker
        let detailMarker = " (last difference: "
        guard line.hasPrefix(prefix), line.hasSuffix(")") else { return nil }
        let body = line.dropFirst(prefix.count).dropLast()
        guard let at = body.range(of: " at "), let ns = body.range(of: " ns: ", range: at.upperBound..<body.endIndex),
              let detail = body.range(of: detailMarker, options: .backwards, range: ns.upperBound..<body.endIndex),
              detail.upperBound < body.endIndex,
              freshDecimal(String(body[at.upperBound..<ns.lowerBound])) != nil else { return nil }
        let phase = String(body[..<at.lowerBound])
        let reason = String(body[ns.upperBound..<detail.lowerBound])
        let general = reason == "readiness deadline expired"
        let observation = reason == "nonfinite geometry" || (reason.hasPrefix("observation failed: ") && reason.count > 20)
        let dimensions = reason == "invalid final dimensions or scale"
        let capture = reason.hasPrefix("guarded capture failed: ") && reason.count > 24
        let real: Bool
        switch phase {
        case "stabilizing layout": real = general || observation || dimensions
        case "committing final position": real = general || observation
                || (reason.hasPrefix("positioning failed: ") && reason.count > 20)
        case "sample one", "sample two": real = general || dimensions || capture
        case "between samples": real = general || observation || reason == "geometry unstable after sample one"
        case "after sample two": real = general || observation || reason == "geometry unstable after sample two"
        case "comparing samples": real = general
                || (reason == "captures differ" && body[detail.upperBound...] == "guarded PNG bytes differ")
        default: real = false
        }
        return real ? String(line.dropFirst(state.count + ": snapshot failed, run stopped: ".count)) : nil
    }

    static func parse(_ data: Data, state: String, pins: [String]?, stopping: Bool) throws -> FreshLog {
        let lines = try freshLines(data)
        let issuesPattern = #" with [1-9][0-9]* issues?\."#
        guard lines.first == "◇ Test run started.", let end = lines.last else {
            throw FreshError("missing Swift Testing start or terminal line")
        }
        if stopping {
            try freshRequire(freshMatches(end, "✘ Test run with [1-9][0-9]* tests? in [1-9][0-9]* suites? failed after "
                                         + duration + issuesPattern), "missing terminal failed Swift Testing run")
        } else {
            try freshRequire(freshMatches(end, "✔ Test run with 8 tests in 4 suites passed after " + duration + #"\."#),
                             "missing terminal successful Swift Testing run")
        }
        var openSuites = Set<String>()
        var startedSuites = Set<String>()
        var openTests = Set<String>()
        var startedTests = Set<String>()
        var failedSuites = Set<String>()
        var metadata = Set<String>()
        var records: [String] = []
        var stop: String?
        var awaitingPrimary = false
        var caught = false
        var contentFailed = false
        var sampleCount: Int?
        var events = lines.dropFirst().dropLast()
        while let line = events.popFirst() {
            let inContent = openTests.contains(content)
            if awaitingPrimary {
                guard line.hasPrefix("↳ "), let reason = stopReason(String(line.dropFirst(2)), state: state) else {
                    throw FreshError("contentStates issue has wrong state or no matching readiness stop: \(line)")
                }
                stop = reason
                awaitingPrimary = false
                continue
            }
            if line.hasPrefix("SNAPSHOT-ENV") || line.hasPrefix("SNAPSHOT-READINESS") {
                try freshRequire(inContent, "environment or readiness trial outside contentStates: \(line)")
                if line.hasPrefix("SNAPSHOT-READINESS") {
                    let fields = freshFields(line)
                    try freshRequire(!stopping && sampleCount == nil && fields.count == 7
                                     && Array(fields.prefix(3)) == ["SNAPSHOT-READINESS", state, "candidate"]
                                     && fields[4] == "2" && freshDecimal(fields[3]).map { $0 <= 1_200_000_000 } == true
                                     && freshDecimal(fields[5]) != nil && freshDecimal(fields[6]) != nil,
                                     "wrong readiness trial, state, durations or sample count: \(line)")
                    sampleCount = 2
                    records.append("trial")
                } else {
                    records.append(line)
                }
                continue
            }
            if line.hasPrefix("◇ Suite ") && line.hasSuffix(" started.") {
                let name = String(line.dropFirst("◇ Suite ".count).dropLast(" started.".count))
                try freshRequire(suites.contains(name) && startedSuites.insert(name).inserted
                                 && (name != "SnapshotTests" || openSuites.contains("SerialTests")),
                                 "extra, duplicate or misplaced suite start: \(line)")
                openSuites.insert(name)
                continue
            }
            if line.hasPrefix("◇ Test ") && line.hasSuffix(" started.") {
                let name = String(line.dropFirst("◇ Test ".count).dropLast(" started.".count))
                try freshRequire(owners[name].map { openSuites.contains($0) } == true && startedTests.insert(name).inserted,
                                 "extra, duplicate or misplaced test start: \(line)")
                openTests.insert(name)
                continue
            }
            if line.hasPrefix(issuePrefix) {
                try freshRequire(stopping && inContent, "unexpected contentStates issue: \(line)")
                if line.hasSuffix(": Issue recorded"), stop == nil {
                    awaitingPrimary = true
                } else if let marker = line.range(of: ": Issue recorded: "), stop == nil,
                          let reason = stopReason(String(line[marker.upperBound...]), state: state) {
                    stop = reason
                } else if let marker = line.range(of: ": Caught error: "), let stop, !caught {
                    try freshRequire(line[marker.upperBound...] == "snapshot run stopped at \(state): \(stop); rendered.tsv not written",
                                     "caught stop disagrees with the primary state or reason: \(line)")
                    caught = true
                } else {
                    throw FreshError("unrelated or repeated contentStates issue: \(line)")
                }
                continue
            }
            let passed = line.hasPrefix("✔ ") && line.contains(" passed after ")
            let failed = line.hasPrefix("✘ ") && line.contains(" failed after ")
            if passed || failed {
                let marker = passed ? " passed after " : " failed after "
                let split = line.range(of: marker)!
                let label = line.dropFirst(2)[..<split.lowerBound]
                let suffix = String(line[split.upperBound...])
                try freshRequire(freshMatches(suffix, duration + (passed ? #"\."# : issuesPattern)),
                                 "invalid completion duration or issue count: \(line)")
                if label.hasPrefix("Test ") {
                    let name = String(label.dropFirst(5))
                    try freshRequire(openTests.remove(name) != nil && (passed ? name != content || stop == nil
                                     : stopping && name == content && stop != nil),
                                     "unexpected test completion or unrelated failure: \(line)")
                    if failed {
                        try freshRequire(freshMatches(suffix, duration + failureCount(caught: caught)),
                                         "contentStates failure total disagrees with recorded issues: \(line)")
                        contentFailed = true
                    }
                } else if label.hasPrefix("Suite ") {
                    let name = String(label.dropFirst(6))
                    let containsOpen = openTests.contains { owners[$0] == name }
                        || (name == "SerialTests" && openSuites.contains("SnapshotTests"))
                    let expectedFailure = contentFailed && ["SnapshotTests", "SerialTests"].contains(name)
                    try freshRequire(openSuites.remove(name) != nil && !containsOpen && failed == expectedFailure,
                                     "unexpected suite completion or unrelated failure: \(line)")
                    if failed {
                        try freshRequire(freshMatches(suffix, duration + failureCount(caught: caught)),
                                         "suite failure total disagrees with recorded issues: \(line)")
                        failedSuites.insert(name)
                        // Swift Testing prints the suite's documentation immediately after its failed completion.
                        events = events.drop { $0 == "↳ ///" || $0.hasPrefix("↳ /// ") }
                    }
                } else {
                    throw FreshError("unexpected Swift Testing completion: \(line)")
                }
                continue
            }
            if line.hasPrefix("↳ Testing Library Version: ") || line.hasPrefix("↳ Target Platform: ") {
                let key = String(line.prefix { $0 != ":" })
                try freshRequire(metadata.insert(key).inserted && !line.hasSuffix(": "),
                                 "duplicate or empty Swift Testing metadata: \(line)")
                continue
            }
            try freshRequire(!line.hasPrefix("◇") && !line.hasPrefix("✔") && !line.hasPrefix("✘")
                             && !line.hasPrefix("↳") && !line.contains("recorded an issue")
                             && !(line.contains(" skipped") && (line.contains("Test ") || line.contains("Suite ")))
                             && !line.contains("failed after ") && !line.contains("Test run with ")
                             && !line.contains("Issue recorded"), "unexpected Swift Testing event: \(line)")
        }
        try freshRequire(openSuites.isEmpty && openTests.isEmpty && !awaitingPrimary, "incomplete or truncated Swift Testing events")
        guard let pins else { throw FreshError("effective pins have no valid predeclared environment") }
        let expected = stopping ? pins : Array(pins.prefix(3)) + ["trial", pins[3]]
        try freshRequire(records.map { Data($0.utf8) } == expected.map { Data($0.utf8) },
                         "changed, missing, duplicate or unordered effective pins or readiness trial")
        if stopping {
            try freshRequire(contentFailed && stop != nil && failedSuites == ["SnapshotTests", "SerialTests"],
                             "missing matching contentStates readiness failure")
            let testNoun = startedTests.count == 1 ? "test" : "tests"
            let prefix = "✘ Test run with \(startedTests.count) \(testNoun) in \(startedSuites.count) suites failed after "
            try freshRequire(freshMatches(end, prefix + duration + failureCount(caught: caught)),
                             "terminal failed run totals disagree with observed tests, suites or issues")
        } else {
            try freshRequire(startedSuites == Set(suites) && startedTests == Set(owners.keys) && sampleCount == 2,
                             "missing expected Swift Testing suite, test or trial")
        }
        return FreshLog(samples: sampleCount, stop: stop)
    }

    static func failureCount(caught: Bool) -> String {
        caught ? #" with 2 issues\."# : #" with 1 issue\."#
    }
}

struct FreshProfile: Equatable, Encodable {
    let kind: String
    let data: Data?
    let declarations: [String: String]?

    static let absent = FreshProfile(kind: "absent", data: nil, declarations: nil)
    static let unreadable = FreshProfile(kind: "unreadable", data: nil, declarations: nil)
}

struct FreshImage {
    let image: CGImage
    let profile: FreshProfile

    init(_ data: Data) throws {
        let signature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard data.starts(with: signature), let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.png", CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let image = CGImageSourceCreateImageAtIndex(source, 0, options), image.width > 0, image.height > 0 else {
            throw FreshError("incomplete or undecodable PNG")
        }
        self.image = image
        profile = try Self.profile(data)
    }

    // ImageIO can synthesize a color space for untagged PNGs. Look at the original color chunks.
    static func profile(_ data: Data) throws -> FreshProfile {
        var offset = 8
        var embedded: FreshProfile?
        var declarations: [String: String] = [:]
        while data.count - offset >= 12 {
            let count = data[offset..<offset + 4].reduce(0) { ($0 << 8) | Int($1) }
            try freshRequire(count <= data.count - offset - 12, "truncated PNG chunk")
            let name = String(decoding: data[offset + 4..<offset + 8], as: UTF8.self)
            let contents = data[offset + 8..<offset + 8 + count]
            offset += count + 12
            if name == "IEND" {
                try freshRequire(count == 0 && offset == data.count, "unexpected bytes after PNG IEND")
                return embedded ?? (declarations.isEmpty ? .absent
                    : FreshProfile(kind: "declared", data: nil, declarations: declarations))
            }
            if name == "iCCP" {
                if embedded != nil {
                    embedded = .unreadable
                } else {
                    embedded = embeddedProfile(contents)
                }
            }
            if let length = ["sRGB": 1, "gAMA": 4, "cHRM": 32, "cICP": 4][name] {
                if declarations[name] != nil || count != length {
                    embedded = .unreadable
                } else {
                    declarations[name] = freshHex(Data(contents))
                }
            }
        }
        throw FreshError("missing PNG IEND")
    }

    static func embeddedProfile(_ contents: Data.SubSequence) -> FreshProfile {
        guard let zero = contents.firstIndex(of: 0), (1...79).contains(zero - contents.startIndex),
              contents.endIndex - zero >= 9, contents[zero + 1] == 0 else { return .unreadable }
        let zlib = contents[(zero + 2)...]
        let first = zlib[zlib.startIndex]
        let second = zlib[zlib.startIndex + 1]
        guard first & 15 == 8, first >> 4 <= 7, second & 32 == 0,
              (Int(first) * 256 + Int(second)) % 31 == 0 else { return .unreadable }
        // Foundation's zlib algorithm takes the raw DEFLATE stream inside the PNG zlib frame.
        let deflate = Data(zlib.dropFirst(2).dropLast(4))
        guard let profile = try? (deflate as NSData).decompressed(using: .zlib) as Data,
              CGColorSpace(iccData: profile as CFData) != nil else { return .unreadable }
        var low: UInt32 = 1
        var high: UInt32 = 0
        for byte in profile {
            low = (low + UInt32(byte)) % 65521
            high = (high + low) % 65521
        }
        let checksum = zlib.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard checksum == (high << 16) | low else { return .unreadable }
        return FreshProfile(kind: "embedded", data: profile, declarations: nil)
    }

    func rgba() throws -> CGContext {
        let (stride, strideOverflow) = image.width.multipliedReportingOverflow(by: 4)
        let (_, sizeOverflow) = stride.multipliedReportingOverflow(by: image.height)
        guard !strideOverflow, !sizeOverflow, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: stride, space: space,
                                      bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue
                                          | CGImageAlphaInfo.premultipliedLast.rawValue),
              context.data != nil else { throw FreshError("cannot allocate sRGB RGBA8 PNG decode") }
        context.setBlendMode(.copy)
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context
    }
}

struct FreshReceipt {
    let fields: [String]
    let line: Int
    let terminated: Bool
    let unreadableFields: Set<Int>

    var location: String { "receipts.tsv:\(line)" }
    var raw: String { fields.joined(separator: "\t") }
    var context: [String] { Array(fields[4..<10]) }
    var launch: String { fields[10] }
    var pid: String { fields[11] }
    var out: String { fields[12] }
    var home: String { fields[13] }
    var guardStatus: String { fields[14] }
    var childStatus: String { fields[15] }
    var compareStatus: String { fields[16] }
    var reference: String { fields[17] }
    var hashes: [String] { Array(fields[18..<23]) }

    func reservationField(_ index: Int) -> String? {
        guard fields.indices.contains(index), !unreadableFields.contains(index),
              !fields[index].utf8.contains(13) else { return nil }
        return fields[index]
    }
}

enum FreshOutcome: String, Encodable {
    case invalid, different, equal, valid
    case childFailed = "child-failed"
}

struct FreshSlotReport: Encodable {
    let ordinal: Int
    let side: String
    var observed = false
    var spawned = false
    var out: String?
    var home: String?
    var launch: String?
    var pid: Int64?
    var guardStatus: String?
    var childStatus: String?
    var comparatorStatus: String?
    var referencePresent: Bool?
    var referenceVerdict: String?
    var receiptAlternatives: [String]?
    var artifacts: [String: FreshArtifact] = [:]
    var sampleCount: Int?
    var width: Int?
    var height: Int?
    var readinessDiagnostic: String?
    var outcome: FreshOutcome = .invalid
    var firstError: FreshIssue?
    var additionalIssues: [FreshIssue] = []

    mutating func record(_ issue: FreshIssue) {
        if firstError == nil { firstError = issue }
        else { additionalIssues.append(issue) }
    }
}

struct FreshSlot {
    var report: FreshSlotReport
    var png: Data?
    var image: FreshImage?
    var row: Data?
}

struct FreshPairReport: Encodable {
    let family: String
    let state: String
    let slots: [FreshSlotReport]
    let outcome: FreshOutcome
    let fileEqual: Bool?
    let rowEqual: Bool?
    let rawRows: [String?]
    let differentColumns: [String]
    let pngDifference: FreshPNGDiff?

    enum CodingKeys: String, CodingKey {
        case family, state, slots, outcome, fileEqual, rowEqual, rawRows, differentColumns, pngDifference
    }

    func encode(to encoder: Encoder) throws {
        var output = encoder.container(keyedBy: CodingKeys.self)
        try output.encode(family, forKey: .family)
        try output.encode(state, forKey: .state)
        try output.encode(slots, forKey: .slots)
        try output.encode(outcome, forKey: .outcome)
        try output.encode(fileEqual, forKey: .fileEqual)
        try output.encode(rowEqual, forKey: .rowEqual)
        try output.encode(rawRows, forKey: .rawRows)
        try output.encode(differentColumns, forKey: .differentColumns)
        try output.encodeIfPresent(pngDifference, forKey: .pngDifference)
    }
}

struct FreshPNGDiff: Encodable {
    struct Box: Encodable {
        let minX: Int
        let minY: Int
        let maxX: Int
        let maxY: Int
    }

    let kind: String
    let profiles: [FreshProfile]
    let profileEqual: Bool?
    let differentPixels: Int?
    let bounds: Box?
    let diagnosticError: String?

    enum CodingKeys: String, CodingKey { case kind, profiles, profileEqual, differentPixels, bounds, diagnosticError }

    func encode(to encoder: Encoder) throws {
        var output = encoder.container(keyedBy: CodingKeys.self)
        try output.encode(kind, forKey: .kind)
        try output.encode(profiles, forKey: .profiles)
        try output.encode(profileEqual, forKey: .profileEqual)
        try output.encode(differentPixels, forKey: .differentPixels)
        try output.encode(bounds, forKey: .bounds)
        try output.encodeIfPresent(diagnosticError, forKey: .diagnosticError)
    }

    static func compare(_ a: FreshImage?, _ b: FreshImage?) -> FreshPNGDiff {
        let profiles = [a?.profile ?? .unreadable, b?.profile ?? .unreadable]
        let profileEqual = profiles.contains { $0.kind == "unreadable" } ? nil : profiles[0] == profiles[1]
        func report(_ kind: String, pixels: Int? = nil, bounds: Box? = nil, error: String? = nil) -> FreshPNGDiff {
            FreshPNGDiff(kind: kind, profiles: profiles, profileEqual: profileEqual,
                         differentPixels: pixels, bounds: bounds, diagnosticError: error)
        }
        guard let a, let b else { return report("invalid-side") }
        let width = a.image.width
        let height = a.image.height
        guard width == b.image.width && height == b.image.height else { return report("size-mismatch") }
        do {
            let left = try a.rgba()
            let right = try b.rgba()
            let stride = left.bytesPerRow
            let p = left.data!.assumingMemoryBound(to: UInt8.self)
            let q = right.data!.assumingMemoryBound(to: UInt8.self)
            var minX = width, minY = height, maxX = 0, maxY = 0
            var count = 0
            for y in 0..<height {
                for x in 0..<width {
                    let i = y * stride + x * 4
                    if p[i] != q[i] || p[i + 1] != q[i + 1] || p[i + 2] != q[i + 2] || p[i + 3] != q[i + 3] {
                        count += 1
                        minX = min(minX, x)
                        minY = min(minY, y)
                        maxX = max(maxX, x)
                        maxY = max(maxY, y)
                    }
                }
            }
            return count == 0 ? report("equal-decoded-pixels", pixels: 0)
                : report("pixel-mismatch", pixels: count, bounds: Box(minX: minX, minY: minY, maxX: maxX, maxY: maxY))
        } catch {
            return report("invalid-side", error: String(describing: error))
        }
    }
}

struct FreshCounts: Encodable {
    struct Slots: Encodable {
        var planned = 0
        var observed = 0
        var spawned = 0
        var valid = 0
        var childFailed = 0
        var invalid = 0
    }

    struct Pairs: Encodable {
        var planned = 0
        var valid = 0
        var fileEqual = 0
        var rowEqual = 0
        var equal = 0
        var different = 0
        var childFailed = 0
        var invalid = 0
    }

    var slots = Slots()
    var pairs = Pairs()

    mutating func add(_ pair: FreshPairReport) {
        for slot in pair.slots {
            slots.planned += 1
            if slot.observed { slots.observed += 1 }
            if slot.spawned { slots.spawned += 1 }
            switch slot.outcome {
            case .valid: slots.valid += 1
            case .childFailed: slots.childFailed += 1
            default: slots.invalid += 1
            }
        }
        pairs.planned += 1
        switch pair.outcome {
        case .equal: pairs.equal += 1
        case .different: pairs.different += 1
        case .childFailed: pairs.childFailed += 1
        default: pairs.invalid += 1
        }
        if pair.outcome == .equal || pair.outcome == .different {
            pairs.valid += 1
            if pair.fileEqual == true { pairs.fileEqual += 1 }
            if pair.rowEqual == true { pairs.rowEqual += 1 }
        }
    }
}

struct FreshReport: Encodable {
    var cohort: String?
    var inputErrors: [FreshIssue] = []
    var states: [FreshPairReport] = []
    var families: [String: FreshCounts] = [:]
    var overall = FreshCounts()

    var status: Int32 {
        if !inputErrors.isEmpty || overall.pairs.invalid > 0 { return 2 }
        if overall.pairs.different > 0 || overall.pairs.childFailed > 0 { return 1 }
        return overall.pairs.equal == 66 ? 0 : 2
    }
}

final class FreshVerifier {
    let files = FreshFiles()
    var roots: [FreshDirectory] = []
    var context: [String]?
    var pins: [String]?
    var references: Set<String>?
    var contextValid = true
    var receiptRows: [Int: [FreshReceipt]] = [:]
    var slotIssues: [Int: [FreshIssue]] = [:]
    var ambiguous = Set<Int>()
    var outIdentities: [Int: FreshIdentity] = [:]
    var report = FreshReport()

    func error(_ location: String, _ error: Error) {
        report.inputErrors.append(FreshIssue(location, String(describing: error)))
    }

    func verify(root: String, enroll: [String]) -> FreshReport {
        for path in [root] + enroll {
            do {
                let directory = try FreshDirectory(path: path)
                try freshRequire(!roots.contains { $0.identity == directory.identity }, "aliased or duplicate approved root")
                roots.append(directory)
            } catch {
                self.error(path, error)
            }
        }
        if let directory = roots.first(where: { $0.path == root }) {
            readIndex(directory)
            checkReservations()
        }
        for i in stride(from: 0, to: FreshPlan.slots.count, by: 2) {
            let plan = FreshPlan.slots[i]
            let pair = compare(plan, slot(plan), slot(FreshPlan.slots[i + 1]))
            report.states.append(pair)
            report.families[plan.family, default: FreshCounts()].add(pair)
            report.overall.add(pair)
        }
        return report
    }

    func readIndex(_ directory: FreshDirectory) {
        var documents: [String: Data] = [:]
        for name in FreshFormat.indexNames {
            do {
                guard let (data, _) = try files.read(directory, name) else { throw FreshError("missing index file") }
                documents[name] = data
            } catch {
                self.error(directory.path + "/" + name, error)
            }
        }
        if let bytes = documents["plan.tsv"], bytes != FreshPlan.bytes {
            error("plan.tsv", FreshError("saved plan differs from the exact fixed expansion"))
        }
        do {
            if let bytes = documents["context.tsv"] {
                let rows = try FreshFormat.tsv(bytes, columns: 6)
                try freshRequire(rows.count == 1 && FreshFormat.uuid(rows[0][0]) != nil
                                 && rows[0].dropFirst().allSatisfy(FreshFormat.hash), "invalid cohort UUID or context digests")
                context = rows[0]
                report.cohort = rows[0][0]
            } else {
                contextValid = false
            }
        } catch {
            contextValid = false
            self.error("context.tsv", error)
        }
        for (name, column) in [("source.tsv", 1), ("references.tsv", 4), ("environment.tsv", 5)] {
            guard let bytes = documents[name] else {
                contextValid = false
                continue
            }
            if let context, freshSHA(bytes) != context[column] {
                contextValid = false
                self.error(name, FreshError("digest differs from context.tsv"))
            }
            do {
                switch name {
                case "source.tsv": _ = try FreshFormat.inventory(bytes, references: false)
                case "references.tsv": references = try FreshFormat.inventory(bytes, references: true)
                default: pins = try FreshFormat.environment(bytes)
                }
            } catch {
                contextValid = false
                self.error(name, error)
            }
        }
        if let bytes = documents["receipts.tsv"] { readReceipts(bytes) }
    }

    func readReceipts(_ data: Data) {
        let terminated = data.last == 10
        if !terminated {
            error("receipts.tsv", FreshError("receipts are empty or missing final LF"))
        }
        var previous = 0
        // The final fragment can contradict complete receipts even without a final LF.
        let lines = data.split(separator: 10, omittingEmptySubsequences: false).dropLast(terminated ? 1 : 0)
        for (index, bytes) in lines.enumerated() {
            let completeLine = terminated || index < lines.count - 1
            let location = "receipts.tsv:\(index + 1)"
            let split = bytes.split(separator: 9, omittingEmptySubsequences: false)
            guard let first = split.first, let ordinal = String(data: Data(first), encoding: .utf8).flatMap(freshDecimal),
                  (1...Int64(FreshPlan.slots.count)).contains(ordinal) else {
                if completeLine { error(location, FreshError("extra or malformed receipt ordinal")) }
                continue
            }
            let id = Int(ordinal)
            if id <= previous { error(location, FreshError("duplicate or out-of-order receipt ordinal \(id)")) }
            previous = max(previous, id)
            let decoded = split.map { String(bytes: $0, encoding: .utf8) }
            let unreadable = Set(decoded.indices.filter { decoded[$0] == nil })
            let columns = zip(split, decoded).map { raw, value in value ?? String(decoding: raw, as: UTF8.self) }
            receiptRows[id, default: []].append(FreshReceipt(fields: columns, line: index + 1,
                                                            terminated: completeLine, unreadableFields: unreadable))
            if !completeLine {
                ambiguous.insert(id)
            } else if bytes.contains(13) || bytes.contains(0) || !unreadable.isEmpty
                || columns.count != 23 || columns.contains("") {
                ambiguous.insert(id)
                slotIssues[id, default: []].append(FreshIssue(location, "malformed receipt fields"))
            }
        }
    }

    func approvedRoot(_ path: String) throws -> FreshDirectory {
        _ = try freshComponents(path, absolute: true)
        guard !roots.contains(where: { $0.path == path || freshDescends($0.path, from: path) }),
              let parent = roots.filter({ freshDescends(path, from: $0.path) })
                .max(by: { $0.path.utf8.count < $1.path.utf8.count }) else {
            throw FreshError("path outside approved roots or overlaps an approved root: \(path)")
        }
        return parent
    }

    func checkReservations() {
        var launches: [UUID: Int] = [:]
        var pids: [Int64: Int] = [:]
        var paths: [(id: Int, path: String)] = []
        var directories: [FreshIdentity: (id: Int, path: String)] = [:]
        var unsafe = Set<Int>()
        func conflict(_ a: Int, _ b: Int, _ label: String, unsafePath: Bool = false) {
            ambiguous.formUnion([a, b])
            slotIssues[a, default: []].append(FreshIssue("receipts.tsv", "\(label), conflicting ordinal \(b)"))
            if a != b {
                slotIssues[b, default: []].append(FreshIssue("receipts.tsv", "\(label), conflicting ordinal \(a)"))
            }
            if unsafePath { unsafe.formUnion([a, b]) }
        }
        for plan in FreshPlan.slots {
            let id = plan.ordinal
            guard let rows = receiptRows[id] else { continue }
            if rows.count != 1 {
                ambiguous.insert(id)
                slotIssues[id, default: []].append(FreshIssue("receipts.tsv", "duplicate or third receipt for planned slot"))
            } else if rows[0].terminated && Array(rows[0].fields.prefix(4)) != plan.fields {
                ambiguous.insert(id)
                slotIssues[id, default: []].append(FreshIssue(rows[0].location, "wrong family, state or reserved side in receipt"))
            }
            let safeReceipt = !ambiguous.contains(id)
            // Invalid planned rows can conflict with other reservations, but cannot grant access to their paths.
            for receipt in rows {
                if let launch = receipt.reservationField(10).flatMap(FreshFormat.uuid),
                   let prior = launches.updateValue(id, forKey: launch), prior != id {
                    conflict(id, prior, "repeated launch UUID")
                }
                if let pid = receipt.reservationField(11).flatMap(freshDecimal), pid > 0,
                   let prior = pids.updateValue(id, forKey: pid), prior != id {
                    conflict(id, prior, "repeated helper PID")
                }
                let reservedPaths = [receipt.reservationField(12), receipt.reservationField(13)].compactMap { $0 }
                for path in reservedPaths where (try? freshComponents(path, absolute: true)) != nil {
                    for other in paths where freshOverlaps(path, other.path) && (other.id != id || safeReceipt) {
                        conflict(id, other.id, "repeated or overlapping reserved path \(path)", unsafePath: true)
                    }
                    paths.append((id, path))
                }
            }
            guard safeReceipt else { continue }
            let receipt = rows[0]
            for path in [receipt.out, receipt.home] {
                do {
                    let parent = try approvedRoot(path)
                    let directory = try FreshDirectory(path: path, base: parent)
                    if let other = directories.updateValue((id, path), forKey: directory.identity), other.path != path {
                        conflict(id, other.id, "aliased reserved directories \(path) and \(other.path)", unsafePath: true)
                    }
                    if path == receipt.out { outIdentities[id] = directory.identity }
                } catch {
                    slotIssues[id, default: []].append(FreshIssue(path, String(describing: error)))
                }
            }
        }
        for id in unsafe { outIdentities[id] = nil }
    }

    static func status(_ value: String) -> Bool {
        if value == "spawn-error" { return true }
        if value.hasPrefix("signal:") { return freshDecimal(String(value.dropFirst(7))).map { $0 > 0 } == true }
        return freshDecimal(value).map { $0 <= 255 } == true
    }

    func slot(_ plan: FreshPlanSlot) -> FreshSlot {
        let id = plan.ordinal
        var slot = FreshSlot(report: FreshSlotReport(ordinal: id, side: plan.side))
        guard let rows = receiptRows[id], rows.count != 1 || rows[0].terminated else {
            slot.report.record(FreshIssue("receipts.tsv", "missing receipt for planned slot \(id) \(plan.side)"))
            for issue in slotIssues[id] ?? [] { slot.report.record(issue) }
            return slot
        }
        guard rows.count == 1, rows[0].fields.count == 23 else {
            for issue in slotIssues[id] ?? [] { slot.report.record(issue) }
            slot.report.receiptAlternatives = rows.map(\.raw)
            return slot
        }
        let receipt = rows[0]
        slot.report.observed = !ambiguous.contains(id)
        slot.report.out = receipt.out
        slot.report.home = receipt.home
        slot.report.launch = receipt.launch
        slot.report.pid = freshDecimal(receipt.pid).flatMap { $0 > 0 ? $0 : nil }
        slot.report.guardStatus = receipt.guardStatus
        slot.report.childStatus = receipt.childStatus
        slot.report.comparatorStatus = receipt.compareStatus
        let ref = references.map { $0.contains("Tests/Snapshots/\(plan.state).png") }
        slot.report.referencePresent = ref
        let guardPassed = receipt.guardStatus == "0"
        let spawned = guardPassed && Self.status(receipt.childStatus) && receipt.childStatus != "spawn-error"
        slot.report.spawned = slot.report.observed && spawned && slot.report.pid != nil
        let childSucceeded = guardPassed && receipt.childStatus == "0"
        let success = childSucceeded && receipt.compareStatus == "0"
        let normalFailure = guardPassed && slot.report.pid != nil && (1...255).contains(freshDecimal(receipt.childStatus) ?? 0)
        let logPath = receipt.out + "/swift-test.log"
        var primary: FreshIssue?
        var issues = slotIssues[id] ?? []
        func add(_ location: String, _ cause: String) { issues.append(FreshIssue(location, cause)) }

        if !guardPassed {
            primary = FreshIssue(receipt.location, "lock or guard refusal/status \(receipt.guardStatus)")
        } else if !normalFailure && receipt.childStatus != "0" {
            primary = FreshIssue(receipt.location, "child status \(receipt.childStatus)")
        } else if receipt.childStatus == "0" && receipt.compareStatus != "0" {
            primary = FreshIssue(receipt.location, "comparator status \(receipt.compareStatus == "-" ? "(missing)" : receipt.compareStatus)")
        }
        if !contextValid || receipt.context != context {
            add(receipt.location, "receipt context is stale, mixed or unverified")
        }
        if FreshFormat.uuid(receipt.launch) == nil { add(receipt.location, "invalid reservation launch UUID") }
        if !Self.status(receipt.guardStatus) { add(receipt.location, "invalid guard status") }
        if guardPassed {
            if !Self.status(receipt.childStatus) { add(receipt.location, "invalid child status") }
            if spawned ? slot.report.pid == nil : receipt.pid != "-" { add(receipt.location, "invalid helper PID for child phase") }
        } else if receipt.pid != "-" || receipt.childStatus != "-" {
            add(receipt.location, "child or PID recorded after lock or guard refusal")
        }
        if receipt.compareStatus != "-" && (!guardPassed || receipt.childStatus != "0" || !Self.status(receipt.compareStatus)) {
            add(receipt.location, "invalid comparator status or launch phase")
        }
        if receipt.reference != "0" && receipt.reference != "1" || ref.map({ $0 != (receipt.reference == "1") }) != false {
            add(receipt.location, "invalid, unknown or wrong reference membership")
        }
        let hashes = receipt.hashes
        for (name, hash) in zip(FreshFormat.artifactNames, hashes) where hash != "-" && !FreshFormat.hash(hash) {
            add(receipt.location, "malformed \(name) digest")
        }
        let noPublications = !guardPassed || receipt.childStatus == "spawn-error"
        if noPublications && hashes.contains(where: { $0 != "-" }) {
            add(receipt.location, "artifact recorded without a spawned child")
        }
        var readiness: String?
        if let identity = outIdentities[id] {
            do {
                let directory = try FreshDirectory(path: receipt.out, base: approvedRoot(receipt.out))
                try freshRequire(directory.identity == identity, "output directory identity changed")
                func read(_ parent: FreshDirectory, _ name: String, _ index: Int) -> Data? {
                    let path = parent.path + "/" + name
                    do {
                        guard let (data, artifact) = try files.read(parent, name) else {
                            if success || hashes[index] != "-" { add(path, "missing artifact") }
                            return nil
                        }
                        slot.report.artifacts[FreshFormat.artifactNames[index]] = artifact
                        if data.isEmpty { add(path, "empty artifact") }
                        if noPublications { add(path, "artifact present without a spawned child") }
                        if hashes[index] != artifact.sha256 { add(path, "artifact digest absent or changed since receipt") }
                        return data
                    } catch {
                        add(path, String(describing: error))
                        return nil
                    }
                }
                if let data = read(directory, "swift-test.log", 0) {
                    slot.report.readinessDiagnostic = FreshLog.diagnostic(data)
                    if childSucceeded || normalFailure {
                        do {
                            let log = try FreshLog.parse(data, state: plan.state, pins: pins, stopping: normalFailure)
                            slot.report.sampleCount = log.samples
                            readiness = log.stop
                        } catch {
                            add(logPath, String(describing: error))
                            issues.append(contentsOf: FreshLog.failureEvidence(data, path: logPath))
                        }
                    } else {
                        issues.append(contentsOf: FreshLog.failureEvidence(data, path: logPath))
                    }
                } else if normalFailure && hashes[0] == "-" {
                    add(logPath, "missing readiness failure log")
                }
                if let data = read(directory, "rendered.tsv", 1),
                   data != Data(("\(plan.state)\tok\n" + FreshFormat.footer(plan.state)).utf8) {
                    add(receipt.out + "/rendered.tsv", "wrong state, filter or complete trailer")
                }
                let pngName = "\(plan.state).png"
                let pngPath = receipt.out + "/current/" + pngName
                do {
                    if try directory.info("current") != nil {
                        let current = try FreshDirectory(path: receipt.out + "/current", base: directory)
                        let names = try current.entries()
                        if names != [pngName] && (success || !names.isEmpty) {
                            add(current.path, "wrong current PNG membership: \(names.sorted())")
                        }
                        if names.contains(pngName) { slot.png = read(current, pngName, 2) }
                        else if success || hashes[2] != "-" { add(pngPath, "missing exact current PNG name") }
                        if let png = slot.png {
                            do {
                                let image = try FreshImage(png)
                                slot.image = image
                                slot.report.width = image.image.width
                                slot.report.height = image.image.height
                            } catch {
                                add(pngPath, String(describing: error))
                            }
                        }
                    } else if success || hashes[2] != "-" {
                        add(pngPath, "missing current PNG")
                    }
                } catch {
                    add(pngPath, String(describing: error))
                }
                if let data = read(directory, "results.tsv", 3) {
                    do {
                        let (row, verdict) = try FreshFormat.result(data, state: plan.state, reference: ref)
                        slot.row = row
                        slot.report.referenceVerdict = verdict
                    } catch {
                        add(receipt.out + "/results.tsv", String(describing: error))
                    }
                }
                if let data = read(directory, "timing.txt", 4) {
                    do { try FreshFormat.timing(data) }
                    catch { add(receipt.out + "/timing.txt", String(describing: error)) }
                }
            } catch {
                add(receipt.out, String(describing: error))
            }
        }
        if normalFailure {
            if let readiness {
                primary = FreshIssue(logPath, "\(plan.state): snapshot failed, run stopped: \(readiness)")
                if slot.report.artifacts.keys.contains(where: { $0 != "swift-test.log" })
                    || hashes.dropFirst().contains(where: { $0 != "-" }) {
                    add(receipt.out, "unexpected readiness-stop publications")
                }
            } else {
                primary = FreshIssue(receipt.location, "child exit \(receipt.childStatus) without a proved readiness stop")
                if let diagnostic = slot.report.readinessDiagnostic { add(logPath, diagnostic) }
            }
        }
        if let primary { slot.report.record(primary) }
        for issue in issues { slot.report.record(issue) }
        if readiness != nil && issues.isEmpty {
            slot.report.outcome = .childFailed
        } else if success && slot.report.firstError == nil && slot.png != nil && slot.row != nil {
            slot.report.outcome = .valid
        } else if slot.report.firstError == nil {
            slot.report.record(FreshIssue(receipt.location, "incomplete execution or artifact evidence"))
        }
        if ambiguous.contains(id) {
            slot.png = nil
            slot.image = nil
            slot.row = nil
        }
        return slot
    }

    func compare(_ plan: FreshPlanSlot, _ a: FreshSlot, _ b: FreshSlot) -> FreshPairReport {
        var reports = [a.report, b.report]
        let fileEqual = a.png.flatMap { left in b.png.map { left == $0 } }
        let rowEqual = a.row.flatMap { left in b.row.map { left == $0 } }
        let rawRows = [a.row, b.row].map { $0.map { String(decoding: $0, as: UTF8.self) } }
        var differentColumns: [String] = []
        if rowEqual == false, let left = a.row, let right = b.row {
            let values = zip(freshFields(String(decoding: left.dropLast(), as: UTF8.self)),
                             freshFields(String(decoding: right.dropLast(), as: UTF8.self)))
            differentColumns = zip(FreshFormat.columns, values).compactMap { name, columns in
                Data(columns.0.utf8) == Data(columns.1.utf8) ? nil : name
            }
        }
        let pngDifference = fileEqual == false ? FreshPNGDiff.compare(a.image, b.image) : nil
        if let error = pngDifference?.diagnosticError {
            for i in reports.indices {
                reports[i].outcome = .invalid
                reports[i].record(FreshIssue(reports[i].out ?? "receipts.tsv", error))
            }
        }
        let outcome: FreshOutcome
        if reports.contains(where: { $0.outcome == .invalid }) { outcome = .invalid }
        else if reports.contains(where: { $0.outcome == .childFailed }) { outcome = .childFailed }
        else if fileEqual == false || rowEqual == false { outcome = .different }
        else { outcome = .equal }
        return FreshPairReport(family: plan.family, state: plan.state, slots: reports, outcome: outcome,
                               fileEqual: fileEqual, rowEqual: rowEqual, rawRows: rawRows,
                               differentColumns: differentColumns, pngDifference: pngDifference)
    }
}

@main
enum SnapshotEngineFresh {
    static func main() {
        // A closed stdout pipe must be reported as an output error, not terminate on SIGPIPE.
        signal(SIGPIPE, SIG_IGN)
        exit(run(Array(CommandLine.arguments.dropFirst()), environment: ProcessInfo.processInfo.environment,
                 output: .standardOutput, diagnostics: .standardError))
    }

    static func run(_ args: [String], environment: [String: String],
                    output: FileHandle, diagnostics: FileHandle) -> Int32 {
        do {
            if args == ["--plan"] {
                try output.write(contentsOf: FreshPlan.bytes)
                return 0
            }
            if args.count == 2 && args[0] == "--self-test" {
                try SnapshotEngineFreshSelfTest.run(args[1], output: output)
                return 0
            }
            let usage = "usage: fresh --plan | --verify ROOT [--enroll DIR]… | --liveCanary ROOT [--enroll DIR]… | --self-test DIR"
            try freshRequire(args.count >= 2 && ["--verify", "--liveCanary"].contains(args[0])
                             && args.count.isMultiple(of: 2), usage)
            if args[0] == "--liveCanary" {
                try freshRequire(environment["MACDASH_LIVE"] == "1", "--liveCanary requires MACDASH_LIVE=1")
            }
            var enrolled: [String] = []
            for i in stride(from: 2, to: args.count, by: 2) {
                try freshRequire(args[i] == "--enroll", usage)
                enrolled.append(args[i + 1])
            }
            let report = FreshVerifier().verify(root: args[1], enroll: enrolled)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            var data = try encoder.encode(report)
            data.append(10)
            try output.write(contentsOf: data)
            return report.status
        } catch {
            try? diagnostics.write(contentsOf: Data("fresh: \(error)\n".utf8))
            return 2
        }
    }
}
