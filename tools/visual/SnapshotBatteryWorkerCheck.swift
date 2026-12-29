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
        let copy = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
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


enum BatteryWorkerJSON {
    typealias Object = [String: Any]

    static func object(_ bytes: Data) throws -> Object {
        try freshRequire(bytes.last == 10 && !bytes.dropLast().contains(10)
                                 && String(data: bytes, encoding: .utf8) != nil, "expected one UTF-8 LF object")
        var scanner = Scanner(bytes: Array(bytes.dropLast()))
        try scanner.value()
        scanner.space()
        try freshRequire(scanner.index == scanner.bytes.count, "trailing JSON data")
        guard let result = try JSONSerialization.jsonObject(with: bytes) as? Object else {
            throw FreshError("expected JSON object")
        }
        return result
    }

    static func fields(_ object: Object, _ keys: String) throws {
        try freshRequire(Set(object.keys) == Set(keys.split(separator: " ").map(String.init)),
                                 "missing or unknown JSON keys for \(keys)")
    }

    static func frame(_ object: Object) throws -> Data {
        var bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        bytes.append(10)
        return bytes
    }

    static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID() else { return nil }
        return Int(number.stringValue)
    }

    static func sha(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func uuid(_ value: String) -> Bool {
        UUID(uuidString: value)?.uuidString.lowercased() == value
    }

    private struct Scanner {
        let bytes: [UInt8]
        var index = 0
        var current: UInt8? { index < bytes.count ? bytes[index] : nil }

        mutating func space() {
            while current == 32 || current == 9 { index += 1 }
        }

        mutating func take(_ byte: UInt8) -> Bool {
            space()
            guard current == byte else { return false }
            index += 1
            return true
        }

        mutating func string() throws -> String {
            space()
            let start = index
            guard take(34) else { throw FreshError("expected JSON string") }
            while let byte = current {
                index += 1
                if byte == 92 {
                    guard current != nil else { break }
                    index += 1
                } else if byte == 34 {
                    let data = Data(bytes[start..<index])
                    guard let value = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? String else {
                        throw FreshError("invalid JSON string")
                    }
                    return value
                }
            }
            throw FreshError("unterminated JSON string")
        }

        mutating func value() throws {
            space()
            switch current {
            case 123:
                index += 1
                if take(125) { return }
                var keys: Set<String> = []
                repeat {
                    let key = try string()
                    guard keys.insert(key).inserted, take(58) else { throw FreshError("duplicate or malformed JSON key \(key)") }
                    try value()
                } while take(44)
                guard take(125) else { throw FreshError("unclosed JSON object") }
            case 91:
                index += 1
                if take(93) { return }
                repeat { try value() } while take(44)
                guard take(93) else { throw FreshError("unclosed JSON array") }
            case 34: _ = try string()
            case 116, 102, 110:
                let token = current == 116 ? "true" : current == 102 ? "false" : "null"
                for byte in token.utf8 {
                    guard current == byte else { throw FreshError("invalid JSON literal") }
                    index += 1
                }
            case 48: index += 1
            case .some(49...57):
                while let byte = current, (48...57).contains(byte) { index += 1 }
            default: throw FreshError("expected canonical JSON value")
            }
        }
    }
}

struct BatteryWorkerAdmission {
    enum Request: String { case select = "select-v1", deliberateThrow = "throw-v1", draw = "draw-v1" }
    let request: Request
    let selector: String
}

struct BatteryWorkerPlan {
    typealias Object = BatteryWorkerJSON.Object
    struct Item {
        let ordinal: Int
        let occurrence: String
        let state: String
        func json(prefix: [String]) -> Object {
            ["ordinal": ordinal, "occurrence": occurrence, "state": state, "theme": "dark", "prefix": prefix]
        }
    }

    static let raw = "content-battery-raw-dark"
    static let normal = "content-battery-normal-dark"
    static let order = [raw, normal, raw]
    static let controls = [(normal, "A"), (normal, "B"), (raw, "A"), (raw, "B")]

    let run: String
    let context: String
    let launch: String
    let generation: String
    let home: String
    let out: String
    let items: [Item]

    init(_ object: Object, admission: BatteryWorkerAdmission) throws {
        try BatteryWorkerJSON.fields(object, "version run context request selector launch slot generation attempt theme batch home out items controls")
        guard let run = object["run"] as? String, let context = object["context"] as? String,
              let launch = object["launch"] as? String, let generation = object["generation"] as? String,
              let home = object["home"] as? String, let out = object["out"] as? String,
              let items = object["items"] as? [Object], let controls = object["controls"] as? [Object],
              object["selector"] as? String == admission.selector, object["request"] as? String == admission.request.rawValue,
              ["version", "slot", "attempt", "batch"].allSatisfy({ BatteryWorkerJSON.integer(object[$0]) == 1 }),
              object["theme"] as? String == "dark", BatteryWorkerJSON.sha(context), items.count == Self.order.count else {
            throw FreshError("invalid worker plan envelope")
        }
        var ids: Set<String> = []
        func identity(_ value: String) throws {
            try freshRequire(BatteryWorkerJSON.uuid(value) && ids.insert(value).inserted, "noncanonical or duplicate identity")
        }
        try [run, launch, generation].forEach(identity)
        try freshRequire(out.hasSuffix("/worker"), "worker path must be ROOT/worker")
        let root = String(out.dropLast("/worker".count))
        try freshRequire(root.hasPrefix("/private/tmp/"), "worker root outside canonical scratch")
        var paths: [String] = []
        func path(_ value: String) throws {
            let components = value.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
            try freshRequire(value.hasPrefix(root + "/") && components.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
                                     && paths.allSatisfy { value != $0 && !value.hasPrefix($0 + "/") && !$0.hasPrefix(value + "/") },
                                     "escaping, noncanonical or overlapping plan path")
            paths.append(value)
        }
        try path(home)
        try path(out)
        let entries = try items.enumerated().map { index, item in
            try BatteryWorkerJSON.fields(item, "ordinal occurrence state")
            guard BatteryWorkerJSON.integer(item["ordinal"]) == index + 1,
                  let occurrence = item["occurrence"] as? String,
                  item["state"] as? String == Self.order[index] else { throw FreshError("wrong ordered Battery item") }
            try identity(occurrence)
            return Item(ordinal: index + 1, occurrence: occurrence, state: Self.order[index])
        }
        try freshRequire(controls.count == (admission.request == .draw ? Self.controls.count : 0),
                                 "wrong control reservations")
        for (index, control) in controls.enumerated() {
            try BatteryWorkerJSON.fields(control, "launch home out state side")
            guard let launch = control["launch"] as? String, let home = control["home"] as? String,
                  let out = control["out"] as? String, control["state"] as? String == Self.controls[index].0,
                  control["side"] as? String == Self.controls[index].1 else { throw FreshError("wrong control order") }
            try identity(launch)
            try path(home)
            try path(out)
        }
        self.run = run
        self.context = context
        self.launch = launch
        self.generation = generation
        self.home = home
        self.out = out
        self.items = entries
    }
}

typealias WorkerObject = BatteryWorkerJSON.Object

struct WorkerReservation {
    let launch: String
    let occurrence: String?
    let state: String
    let side: String?
    let home: String
    let out: String
    var key: String { occurrence ?? launch }
}

struct WorkerWitness {
    let kind: String
    let launch: String
    let occurrence: String?
    let data: WorkerObject

    init(_ object: WorkerObject, index: Int) throws {
        try BatteryWorkerJSON.fields(object, "seq kind launch occurrence data")
        guard BatteryWorkerJSON.integer(object["seq"]) == index + 1, let kind = object["kind"] as? String,
              ["reserve", "guard", "spawn", "channel", "exit", "artifact", "compare", "close"].contains(kind),
              let launch = object["launch"] as? String, BatteryWorkerJSON.uuid(launch),
              let data = object["data"] as? WorkerObject,
              object["occurrence"] is NSNull || object["occurrence"] is String else {
            throw FreshError("invalid witness record \(index + 1)")
        }
        self.kind = kind
        self.launch = launch
        occurrence = object["occurrence"] as? String
        self.data = data
    }
}

struct WorkerChannelFrame {
    let direction: String
    let bytes: Data
    let object: WorkerObject

    init(_ wrapper: WorkerObject) throws {
        try BatteryWorkerJSON.fields(wrapper, "direction bytes")
        guard let direction = wrapper["direction"] as? String, ["to-worker", "from-worker"].contains(direction),
              let encoded = wrapper["bytes"] as? String, let bytes = Data(base64Encoded: encoded),
              bytes.base64EncodedString() == encoded else { throw FreshError("malformed channel wrapper") }
        self.direction = direction
        self.bytes = bytes
        object = try BatteryWorkerJSON.object(bytes)
    }
}

struct WorkerReplay {
    let plan: BatteryWorkerPlan
    let digest: String
    let pid: Int
    var pending: String?
    var active: String?
    var permitted: Set<String> = []
    var started: Set<String> = []
    var ready: [String: WorkerObject] = [:]
    var phases: [String: [String: WorkerObject]] = [:]
    var events: [WorkerObject] = []
    var prefix: [String] = []
    var terminal: WorkerObject?
    private var number = 0
    private var hooks: [String] = []
    private var suites: Set<String> = []
    private var rawPaths: Set<String> = []
    private var rawIdentities: Set<String> = []

    init(plan: BatteryWorkerPlan, digest: String, pid: Int) {
        self.plan = plan
        self.digest = digest
        self.pid = pid
    }

    static func hookOrder(_ state: String) -> [String] {
        ["setup", "didEnter", "willPrepare", "willMakeBlock", "willSeed"]
        + (state == BatteryWorkerPlan.normal ? ["didSeed"] : [])
        + ["didPrepare", "didBuild", "didPlace", "detached", "willWrite", "write",
           "fixtureCleanup", "willRestore", "didLeave", "dispatch", "runFinish", "cleanup"]
    }

    mutating func read(_ frame: WorkerChannelFrame) throws {
        var next = self
        try next.apply(frame)
        self = next
    }

    private mutating func apply(_ frame: WorkerChannelFrame) throws {
        let object = frame.object
        try freshRequire(terminal == nil, "event after terminal")
        if frame.direction == "to-worker" {
            try BatteryWorkerJSON.fields(object, "reply seq planSHA pid generation occurrence")
            guard let expected = pending, let active, let occurrence = object["occurrence"] as? String,
                  occurrence == active, object["reply"] as? String == expected,
                  object["planSHA"] as? String == digest, object["generation"] as? String == plan.generation,
                  BatteryWorkerJSON.integer(object["pid"]) == pid, BatteryWorkerJSON.integer(object["seq"]) == number else {
                throw FreshError("wrong or late channel permission")
            }
            if expected == "begin" {
                try freshRequire(permitted.insert(active).inserted, "duplicate dispatch permission")
            } else {
                prefix.append(active)
                self.active = nil
            }
            pending = nil
            return
        }
        try BatteryWorkerJSON.fields(object, "event seq request planSHA pid run launch slot generation attempt batch context item data")
        guard let event = object["event"] as? String, let data = object["data"] as? WorkerObject,
              BatteryWorkerJSON.integer(object["seq"]) == number + 1,
              BatteryWorkerJSON.integer(object["pid"]) == pid, object["request"] as? String == "draw-v1",
              object["planSHA"] as? String == digest, object["run"] as? String == plan.run,
              object["launch"] as? String == plan.launch, object["generation"] as? String == plan.generation,
              object["context"] as? String == plan.context,
              ["slot", "attempt", "batch"].allSatisfy({ BatteryWorkerJSON.integer(object[$0]) == 1 }) else {
            throw FreshError("wrong worker event identity or sequence")
        }
        number += 1
        events.append(object)
        if event == "body" {
            try freshRequire(number == 1 && object["item"] is NSNull && data.isEmpty, "duplicate or invalid real body")
            return
        }
        try freshRequire(number > 1 && events.first?["event"] as? String == "body", "missing real body")
        if event == "terminal" {
            try BatteryWorkerJSON.fields(data, "result first secondary")
            try freshRequire(object["item"] is NSNull, "terminal has an item")
            guard let result = data["result"] as? String, let secondary = data["secondary"] as? [WorkerObject] else {
                throw FreshError("invalid terminal")
            }
            if result == "complete" {
                try freshRequire(data["first"] is NSNull && secondary.isEmpty && pending == nil
                                 && active == nil && prefix.count == 3, "forged success or incomplete terminal")
            } else {
                guard result == "stopped", let first = data["first"] as? WorkerObject else { throw FreshError("invalid stop") }
                try freshRequire(pending == nil, "protocol interrupted while awaiting permission or receipt")
                for cause in [first] + secondary {
                    try BatteryWorkerJSON.fields(cause, "phase reason")
                    try freshRequire(["phase", "reason"].allSatisfy { (cause[$0] as? String)?.isEmpty == false },
                                     "missing stop cause")
                }
            }
            terminal = data
            return
        }
        guard prefix.count < plan.items.count, let item = object["item"] as? WorkerObject else {
            throw FreshError("extra worker occurrence")
        }
        let expected = plan.items[prefix.count]
        try BatteryWorkerJSON.fields(item, "ordinal occurrence state theme prefix")
        try freshRequire(BatteryWorkerJSON.integer(item["ordinal"]) == expected.ordinal
                         && item["occurrence"] as? String == expected.occurrence && item["state"] as? String == expected.state
                         && item["theme"] as? String == "dark" && item["prefix"] as? [String] == prefix,
                         "wrong occurrence, order, callback prefix or theme")
        try freshRequire(pending == nil, "start or phase before matching permission")
        switch event {
        case "start":
            try freshRequire(active == nil && data.isEmpty && started.insert(expected.occurrence).inserted, "duplicate start")
            active = expected.occurrence
            hooks.removeAll()
            pending = "begin"
        case "phase":
            try freshRequire(active == expected.occurrence && permitted.contains(expected.occurrence), "phase before dispatch permission")
            try BatteryWorkerJSON.fields(data, "hook observations")
            let order = Self.hookOrder(expected.state)
            guard let hook = data["hook"] as? String, let observed = data["observations"] as? WorkerObject,
                  hooks.count < order.count, hook == order[hooks.count] else { throw FreshError("missing, duplicate or unordered phase") }
            try phase(hook, observed, item: expected)
            hooks.append(hook)
            phases[expected.occurrence, default: [:]][hook] = observed
        case "ready":
            try freshRequire(active == expected.occurrence && hooks == Self.hookOrder(expected.state)
                             && ready[expected.occurrence] == nil && data["hooks"] as? [String] == hooks,
                             "ready without completed ordered cleanup")
            try BatteryWorkerJSON.fields(data, "hooks sample counts files retire retirementTurns")
            guard let sample = data["sample"] as? WorkerObject, let counts = data["counts"] as? WorkerObject,
                  let files = data["files"] as? [WorkerObject], files.count == 3 else { throw FreshError("missing ready proof") }
            try BatteryWorkerJSON.fields(sample, "source pid ordinal status bytes errno")
            try freshRequire(sample["source"] as? String == "proc_pid_rusage/RUSAGE_INFO_V0/ri_phys_footprint"
                             && BatteryWorkerJSON.integer(sample["pid"]) == pid && BatteryWorkerJSON.integer(sample["ordinal"]) == expected.ordinal
                             && BatteryWorkerJSON.integer(sample["status"]) == 0 && (BatteryWorkerJSON.integer(sample["bytes"]) ?? 0) > 0
                             && sample["errno"] is NSNull && truth(data["retire"], expected.ordinal == 3), "invalid footprint or retirement")
            try freshRequire(BatteryWorkerJSON.integer(data["retirementTurns"]) == (expected.ordinal == 3 ? 3 : 0),
                             "missing or premature retired appearance turns")
            let exact = ["attach": 1, "admit": 1, "retiredBodies": 0, "callbackCalls": 1, "survivors": 0,
                         "poolDrains": 2, "fixtureCleanups": 1, "leaves": 1]
            try freshRequire(Set(counts.keys) == Set(exact.keys).union(["bodies"])
                             && exact.allSatisfy { BatteryWorkerJSON.integer(counts[$0.key]) == $0.value }
                             && BatteryWorkerJSON.integer(counts["bodies"]) == BatteryWorkerJSON.integer(
                                phases[expected.occurrence]?["detached"]?["bodies"]), "invalid ready cleanup counts")
            ready[expected.occurrence] = data
            pending = "observed"
        default: throw FreshError("unknown worker event \(event)")
        }
    }

    private func truth(_ value: Any?, _ expected: Bool = true) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue == expected
    }

    private mutating func phase(_ hook: String, _ data: WorkerObject, item: BatteryWorkerPlan.Item) throws {
        let raw = item.state == BatteryWorkerPlan.raw
        func fields(_ keys: String) throws { try BatteryWorkerJSON.fields(data, keys) }
        func flags(_ keys: [String]) throws {
            try freshRequire(keys.allSatisfy { truth(data[$0]) }, "false or mistyped \(hook) evidence")
        }
        switch hook {
        case "setup":
            try fields("overlay localePinned homeVerified directories")
            try flags(["overlay", "localePinned", "homeVerified"])
            try freshRequire((data["directories"] as? [WorkerObject])?.count == 6, "missing stage directory chain")
        case "didEnter":
            try fields("state seed forced")
            try flags(["forced"])
            try freshRequire(data["seed"] as? String == "en", "wrong entry seed")
        case "willPrepare":
            try fields("state sharedEffective sharedStored")
            try freshRequire(truth(data["sharedEffective"]) || truth(data["sharedEffective"], false), "mistyped shared Raw boolean")
            guard let stored = data["sharedStored"] as? String else { throw FreshError("missing shared Raw storage observation") }
            try freshRequire(stored == "nil" || freshMatches(stored, #"Optional\((?:[01]|true|false)\)"#),
                             "mistyped shared Raw stored flag")
        case "didBuild":
            try fields("state")
        case "willSeed":
            try fields("role language")
            try freshRequire(data["role"] as? String == (raw ? "raw" : "normal") && data["language"] as? String == "en",
                             "wrong worker seed role or language")
        case "didSeed":
            try fields("directory sharedSettings")
            try flags(["sharedSettings"])
            let stage = plan.out + "/\(plan.run)/\(plan.generation)/1/\(item.occurrence)"
            let path = data["directory"] as? String ?? ""
            let parts = path.dropFirst(stage.count + 1).split(separator: "/")
            try freshRequire(freshDescends(path, from: stage) && parts.count == 2 && parts[0].hasPrefix("content-")
                             && UUID(uuidString: String(parts[0].dropFirst(8))) != nil
                             && UUID(uuidString: String(parts[1])) != nil, "wrong Normal model namespace")
        case "didPrepare":
            try fields("state models display raw")
            try freshRequire(BatteryWorkerJSON.integer(data["models"]) == 1 && data["display"] as? String == "en", "wrong prepared model")
            if raw {
                guard let owner = data["raw"] as? WorkerObject, let suite = owner["suite"] as? String,
                      let path = owner["directory"] as? String, let device = BatteryWorkerJSON.integer(owner["device"]),
                      let inode = BatteryWorkerJSON.integer(owner["inode"]), inode > 0 else { throw FreshError("missing Raw ownership") }
                try BatteryWorkerJSON.fields(owner, "suite directory device inode stored privateSettings")
                let prefix = "MoonportTests.settings.\(pid)."
                let suffix = String(suite.dropFirst(prefix.count))
                try freshRequire(suite.hasPrefix(prefix) && UUID(uuidString: suffix) != nil && path.hasSuffix("/md-snap-batraw-\(pid).\(suffix)")
                                 && truth(owner["stored"]) && truth(owner["privateSettings"])
                                 && suites.insert(suite).inserted && rawPaths.insert(path).inserted
                                 && rawIdentities.insert("\(device):\(inode)").inserted, "reused or invalid Raw ownership")
            } else { try freshRequire(data["raw"] is NSNull, "Raw owner on Normal") }
        case "didPlace":
            try fields("state appearance scale attached visible trial sentinelLive")
            try flags(["attached", "sentinelLive"])
            try freshRequire(data["appearance"] as? String == "dark" && data["trial"] as? String == "candidate"
                             && BatteryWorkerJSON.integer(data["scale"]) == 2 && truth(data["visible"], false), "wrong actual placement")
        case "detached":
            try fields("bodies hostRemoved windowClosed")
            try flags(["hostRemoved", "windowClosed"])
            try freshRequire((BatteryWorkerJSON.integer(data["bodies"]) ?? 0) > 0, "no active worker body")
        case "willWrite":
            try fields("trialRestored")
            try flags(["trialRestored"])
        case "fixtureCleanup":
            try fields("rawRemoved suiteCleared")
            try freshRequire(truth(data["rawRemoved"], raw) && truth(data["suiteCleared"], raw), "wrong Raw disposal evidence")
        case "willRestore":
            try fields("poolDrained sentinelLive appearance survivors")
            try flags(["poolDrained", "sentinelLive"])
            try freshRequire(data["appearance"] as? String == "dark" && BatteryWorkerJSON.integer(data["survivors"]) == 0,
                             "unproved operation restoration")
        case "didLeave":
            try fields("state poolDrained appearanceRestored rawRestored effectiveRestored callbackCalls")
            try flags(["poolDrained", "appearanceRestored", "rawRestored", "effectiveRestored"])
            try freshRequire(BatteryWorkerJSON.integer(data["callbackCalls"]) == 1, "unproved callback")
        case "dispatch":
            try fields("familyDisposal")
            try flags(["familyDisposal"])
        case "cleanup":
            try fields("scrollerRestored survivors callbackCalls bodies retiredBodies")
            try flags(["scrollerRestored"])
            try freshRequire(BatteryWorkerJSON.integer(data["survivors"]) == 0
                             && BatteryWorkerJSON.integer(data["callbackCalls"]) == 1
                             && BatteryWorkerJSON.integer(data["retiredBodies"]) == 0
                             && BatteryWorkerJSON.integer(data["bodies"]) == BatteryWorkerJSON.integer(
                                phases[item.occurrence]?["detached"]?["bodies"]), "unproved outside cleanup")
        default:
            try fields("")
        }
        if data.keys.contains("state") {
            try freshRequire(data["state"] as? String == item.state, "actual hook state differs")
        }
    }
}

final class WorkerComparisonInput {
    var png: Data?
    var image: FreshImage?
    var row: Data?
    var verdict: String?
    var readinessSamples: Int?
    var artifacts: [String: FreshArtifact] = [:]

    func report() throws -> WorkerObject {
        let proof = try JSONSerialization.jsonObject(with: JSONEncoder().encode(artifacts))
        return ["artifacts": proof, "row": row.map { String(decoding: $0, as: UTF8.self) as Any } ?? NSNull(),
                "referenceVerdict": verdict.map { $0 as Any } ?? NSNull(),
                "readinessSamples": readinessSamples.map { $0 as Any } ?? NSNull(),
                "width": image.map { $0.image.width as Any } ?? NSNull(),
                "height": image.map { $0.image.height as Any } ?? NSNull()]
    }
}

final class WorkerVerifier {
    private let root: FreshDirectory
    private let files = FreshFiles()
    private var directions: [WorkerChannelFrame] = []
    private var records: [WorkerWitness] = []
    private var witnessComplete = false
    private var channelTail: Data?
    private var acceptedFrames = 0
    private var pins: [String]?
    private var environment: [String: String] = [:]
    private var context: [String] = []
    private var references: Set<String>?
    private var issues: [WorkerObject] = []
    private var pids: Set<Int> = []
    private var helperBaseline: (String, String, [String: String])?
    private var comparatorPath: String?
    private var temporaryPaths: Set<String> = []
    private var directories: [String: FreshIdentity] = [:]
    private var different = false
    private let live: Bool
    private let selector: String
    private let bundleSHA: String

    init(root: String, live: Bool, testID: String, bundleSHA: String) throws {
        let location = testID.split(separator: ":", omittingEmptySubsequences: false)
        try freshRequire(location.count == 3
                         && location[0].utf8.elementsEqual("MoonportTests.SerialTests/liveCanaryIsolatedWorker()/SnapshotBatteryWorker.swift".utf8)
                         && location.dropFirst().allSatisfy { coordinate in
                             guard let value = Int(coordinate) else { return false }
                             return value > 0 && coordinate.utf8.elementsEqual(String(value).utf8)
                         }, "invalid source-qualified worker identity")
        try freshRequire(BatteryWorkerJSON.sha(bundleSHA), "invalid frozen bundle SHA-256")
        try freshRequire(root.hasPrefix("/private/tmp/"), "verification root must be an absolute canonical scratch path")
        self.root = try FreshDirectory(path: root)
        self.live = live
        self.selector = "^" + NSRegularExpression.escapedPattern(for: testID) + "$"
        self.bundleSHA = bundleSHA
    }

    @discardableResult
    private func check(_ whereAt: String, _ body: () throws -> Void) -> Bool {
        do {
            try body()
            return true
        } catch {
            issues.append(["at": whereAt, "reason": String(describing: error)])
            return false
        }
    }

    private func read(_ path: String, allowEmpty: Bool = false) throws -> (Data, FreshArtifact) {
        let parts = try freshComponents(path, absolute: false)
        guard let name = parts.last else { throw FreshError("missing artifact path") }
        let parent = parts.count == 1 ? root : try directory(root.path + "/" + parts.dropLast().joined(separator: "/"))
        guard let read = try files.read(parent, name) else { throw FreshError("missing \(path)") }
        try freshRequire(!read.0.isEmpty || (allowEmpty && name == "compare.log"), "empty \(path)")
        return read
    }

    private func directory(_ path: String) throws -> FreshDirectory {
        let directory = try FreshDirectory(path: path, base: root)
        if let previous = directories[path] {
            try freshRequire(previous == directory.identity, "replaced parent \(path)")
        } else {
            try freshRequire(!directories.values.contains(directory.identity), "alias for \(path)")
            directories[path] = directory.identity
        }
        return directory
    }

    private func relative(_ path: String) -> String { String(path.dropFirst(root.path.count + 1)) }

    func verify() throws -> (WorkerObject, Int32) {
        let planBytes = try read("plan.json").0
        let digest = freshSHA(planBytes)
        let object = try BatteryWorkerJSON.object(planBytes)
        try freshRequire((object["selector"] as? String)?.utf8.elementsEqual(selector.utf8) == true,
                         "worker plan selector differs from frozen worker identity")
        let plan = try BatteryWorkerPlan(object, admission: BatteryWorkerAdmission(request: .draw, selector: selector))
        try freshRequire(plan.out == root.path + "/worker", "plan references a different root")
        check("context") {
            let contextBytes = try read("context.tsv").0
            let rows = try FreshFormat.tsv(contextBytes, columns: 6)
            try freshRequire(rows.count == 1 && rows[0][0] == plan.run && rows[0].dropFirst().allSatisfy(FreshFormat.hash)
                             && freshSHA(contextBytes) == plan.context, "wrong or stale worker context")
            context = rows[0]
            check("context bundle pin") {
                try freshRequire(context[2] == bundleSHA, "worker context bundle differs from frozen bundle SHA-256")
            }
            let source = try read("source.tsv").0
            let reference = try read("references.tsv").0
            let env = try read("environment.tsv").0
            try freshRequire(freshSHA(source) == context[1] && freshSHA(reference) == context[4] && freshSHA(env) == context[5],
                             "inventory or environment digest mismatch")
            let sourcePaths = try FreshFormat.inventory(source, references: false)
            let workerSources = ["SnapshotSupport.swift", "SnapshotBatteryWorker.swift", "SnapshotBatteryWorkerStage.swift",
                                 "SnapshotBatteryWorkerOfflineTests.swift", "SnapshotBatteryWorkerBoundary.swift",
                                 "SnapshotBatteryWorkerBoundaryTests.swift"]
            try freshRequire(workerSources.allSatisfy { sourcePaths.contains("Tests/MoonportTests/" + $0) },
                             "worker bundle source inventory incomplete")
            references = try FreshFormat.inventory(reference, references: true)
            pins = try FreshFormat.environment(env)
            environment = Dictionary(uniqueKeysWithValues: try FreshFormat.tsv(env, columns: 2).map { ($0[0], $0[1]) })
        }
        readTrace()
        let controls = (object["controls"] as! [WorkerObject]).map { control in
            WorkerReservation(launch: control["launch"] as! String, occurrence: nil, state: control["state"] as! String,
                              side: control["side"] as? String, home: control["home"] as! String, out: control["out"] as! String)
        }
        let stages = plan.items.map { item in
            WorkerReservation(launch: plan.launch, occurrence: item.occurrence, state: item.state, side: nil,
                              home: plan.home, out: plan.out + "/\(plan.run)/\(plan.generation)/1/\(item.occurrence)")
        }
        let reservationsValid = check("reserved launches") { try reservations(controls, plan: plan, digest: digest) }
        var originalPairs: [String: [(WorkerReservation, WorkerComparisonInput)]] = [:]
        var controlReport: [WorkerObject] = []
        for control in controls {
            let launchRecords = records.filter { $0.launch == control.launch }
            let initialIssueCount = issues.count
            check("control \(control.state) \(control.side ?? "-") helper") {
                try verifyLaunch(launchRecords, work: control, selector: "SnapshotTests", worker: false)
            }
            let original = readComparison(control, requireComparison: true)
            check("control \(control.state) \(control.side ?? "-") log") {
                let log = try artifact("swift-test.log", path: relative(control.out) + "/swift-test.log", records: launchRecords,
                                       seen: original)
                original.readinessSamples = try FreshLog.parse(log, state: control.state, pins: pins, stopping: false).samples
            }
            let valid = issues.count == initialIssueCount
            controlReport.append(try original.report().merging(["state": control.state, "side": control.side!,
                                                                  "launch": control.launch, "home": control.home,
                                                                  "out": control.out, "valid": valid]) { a, _ in a })
            originalPairs[control.state, default: []].append((control, original))
        }
        var controlComparisons: [WorkerObject] = []
        for state in [BatteryWorkerPlan.normal, BatteryWorkerPlan.raw] {
            if let siblings = originalPairs[state], siblings.count == 2 {
                let pair = try compare(state: state, ordinal: nil, side: "A/B", siblings[0].1, siblings[1].1)
                controlComparisons.append(pair)
                if records.contains(where: { $0.launch == plan.launch && $0.kind == "spawn" }),
                   pair["fileEqual"] as? Bool != true || pair["rowEqual"] as? Bool != true {
                    issues.append(["at": state, "reason": "worker launched before the independent controls proved equality"])
                }
            }
        }
        let workerRecords = records.filter { $0.launch == plan.launch }
        let worker = WorkerReservation(launch: plan.launch, occurrence: nil, state: "", side: nil, home: plan.home, out: plan.out)
        let witnessedArtifactPaths = artifactReservations(controls + [worker] + stages)
        var processPID = 0
        var processStatus = ""
        let launchValid = check("worker launch") {
            let launch = try verifyLaunch(workerRecords, work: worker, selector: selector, worker: true)
            processPID = launch.0
            processStatus = launch.1
        }
        if processPID == 0 {
            processPID = workerRecords.first(where: { $0.kind == "spawn" && $0.occurrence == nil
                && $0.data["role"] as? String == "helper" })
                .flatMap { BatteryWorkerJSON.integer($0.data["pid"]) } ?? 0
        }
        var protocolState = WorkerReplay(plan: plan, digest: digest, pid: processPID)
        let replayComplete = check("channel") {
            try replay(&protocolState, planBytes: planBytes)
        }
        let permissionsProved = check("dispatch permission history") {
            let tailAccountedFor = channelTail.map {
                $0.isEmpty || (processStatus.hasPrefix("signal:") && $0 == Data(#"{"direction":"from-worker""#.utf8))
            } == true
            try freshRequire(witnessComplete && reservationsValid && launchValid && replayComplete && tailAccountedFor
                             && workerRecords.last?.kind == "close" && workerRecords.last?.occurrence == nil,
                             "incomplete dispatch permission history")
        }
        let completed = protocolState.terminal?["result"] as? String == "complete"
        let stopped = protocolState.terminal?["result"] as? String == "stopped"
        check("terminal and exit") {
            try freshRequire(completed || stopped, "lost worker or interrupted protocol")
            try freshRequire(completed ? processStatus == "0" : (Int(processStatus).map { $0 > 0 } == true),
                             "terminal disagrees with raw process exit")
        }
        var readinessSamples: [String: Int] = [:]
        check("worker log") {
            let input = WorkerComparisonInput()
            let log = try artifact("swift-test.log", path: "swift-test.log",
                                   records: workerRecords.filter { $0.occurrence == nil }, seen: input)
            readinessSamples = try validateWorkerLog(log, replay: protocolState, complete: completed, stopped: stopped,
                                                     processStatus: processStatus)
        }
        check("occurrence comparator sequence") {
            let launches = workerRecords.filter { $0.kind == "spawn" && $0.data["role"] as? String == "comparator" }
            let exits = workerRecords.filter { $0.kind == "exit" && $0.data["role"] as? String == "comparator" }
            let receipts = workerRecords.filter { $0.kind == "compare" }
            let expected = completed ? plan.items.map(\.occurrence) : []
            try freshRequire(launches.compactMap(\.occurrence) == expected && launches.count == expected.count
                             && exits.compactMap(\.occurrence) == expected && exits.count == expected.count
                             && receipts.compactMap(\.occurrence) == expected && receipts.count == expected.count,
                             "extra, missing or out-of-order occurrence comparator")
            if completed {
                let actions = workerRecords.filter { $0.occurrence != nil && (
                    $0.kind == "compare" || (["spawn", "exit"].contains($0.kind) && $0.data["role"] as? String == "comparator")) }
                try freshRequire(actions.map(\.kind) == Array(repeating: ["spawn", "exit", "compare"], count: 3).flatMap { $0 },
                                 "overlapping occurrence comparisons")
            }
        }
        var stageReport: [WorkerObject] = []
        var comparisons: [WorkerObject] = []
        var members: Set<String>?
        check("worker stage membership") {
            let names = try stageMembers(plan, hasPermission: !protocolState.permitted.isEmpty)
            members = names
            try freshRequire(names.isSubset(of: protocolState.permitted)
                             && (!completed || names == Set(plan.items.map(\.occurrence))),
                             "extra, unpermitted or missing stage")
        }
        for (index, stage) in stages.enumerated() {
            let item = plan.items[index]
            let evidence = protocolState.ready[item.occurrence]
            let provisional = evidence != nil
            let status: String
            var output = WorkerComparisonInput()
            if provisional {
                status = "provisional"
                output = readComparison(stage, requireComparison: completed)
                check("stage \(item.ordinal) worker proof") {
                    try workerProof(evidence!, phases: protocolState.phases[item.occurrence], stage: stage, actual: output)
                }
                check("stage \(item.ordinal) provisional witness") { try observeClosure(stage) }
            } else {
                let noOccurrenceWork = check("stage \(item.ordinal) untouched suffix") {
                    let work = workerRecords.filter { $0.occurrence == item.occurrence && $0.kind != "channel" }
                    let base = relative(stage.out)
                    let witnessedPath = witnessedArtifactPaths.contains {
                        $0 == base || freshDescends($0, from: base)
                        || $0 == stage.out || freshDescends($0, from: stage.out)
                    }
                    try freshRequire(work.isEmpty && !witnessedPath, "file, spawn or comparator for a nonready occurrence")
                }
                if protocolState.started.contains(item.occurrence) {
                    status = stopped && protocolState.active == item.occurrence ? "stopped" : "unresolved"
                } else {
                    let untouched = permissionsProved && noOccurrenceWork && !protocolState.permitted.contains(item.occurrence)
                        && members?.contains(item.occurrence) == false
                    status = untouched ? "unstarted" : "unresolved"
                }
            }
            output.readinessSamples = readinessSamples[item.occurrence]
            var report = try output.report()
            report["ordinal"] = item.ordinal
            report["occurrence"] = item.occurrence
            report["state"] = item.state
            report["out"] = stage.out
            report["disposition"] = status
            report["ready"] = evidence.map { $0 as Any } ?? NSNull()
            report["phases"] = protocolState.phases[item.occurrence] ?? [:]
            stageReport.append(report)
            for (control, other) in originalPairs[item.state] ?? [] {
                comparisons.append(try compare(state: item.state, ordinal: item.ordinal, side: control.side!, output, other))
            }
        }
        let statuses = records.filter { ["guard", "spawn", "exit", "compare"].contains($0.kind) }.map {
            ["kind": $0.kind, "launch": $0.launch, "occurrence": $0.occurrence.map { $0 as Any } ?? NSNull(),
             "data": $0.data.filter { $0.key != "environment" }]
        }
        let worked = completed && protocolState.prefix.count == 3 && comparisons.count == 6
            && comparisons.allSatisfy { $0["fileEqual"] is Bool && $0["rowEqual"] is Bool }
        if completed && !worked { issues.append(["at": "completion", "reason": "incomplete parity evidence"]) }
        if stopped && stageReport.contains(where: { $0["disposition"] as? String == "unresolved" }) {
            issues.append(["at": "completion", "reason": "worker stop has unresolved occurrence work"])
        }
        let status: Int32 = !issues.isEmpty || (!worked && !stopped) ? 2 : (different || stopped ? 1 : 0)
        let report: WorkerObject = ["run": plan.run, "context": plan.context, "controls": controlReport,
                                    "controlComparisons": controlComparisons, "stages": stageReport,
                                    "comparisons": comparisons, "events": protocolState.events,
                                    "prefix": protocolState.prefix, "statuses": statuses,
                                    "terminal": protocolState.terminal.map { $0 as Any } ?? NSNull(),
                                    "errors": issues, "committed": 0, "liveCanary": live, "status": status]
        return (report, status)
    }

    private func stageMembers(_ plan: BatteryWorkerPlan, hasPermission: Bool) throws -> Set<String> {
        var path = plan.out
        for name in [plan.run, plan.generation, "1"] {
            let entries = try directory(path).entries()
            if entries.isEmpty { return [] }
            try freshRequire(hasPermission, "stage created without permission")
            try freshRequire(entries == [name], "unexpected worker run, generation or attempt membership")
            path += "/" + name
        }
        return try directory(path).entries()
    }

    private func readTrace() {
        witnessComplete = check("witness") {
            let data = try read("witness.jsonl").0
            let tail = try scan(data) { line, index in
                let object = try BatteryWorkerJSON.object(line)
                records.append(try WorkerWitness(object, index: index))
            }
            try freshRequire(tail.isEmpty, "truncated or empty record stream")
        }
        check("channel transcript") {
            let data = try read("channel.jsonl").0
            let tail = try scan(data) { line, _ in
                directions.append(try WorkerChannelFrame(BatteryWorkerJSON.object(line)))
            }
            channelTail = tail
            try freshRequire(tail.isEmpty, "truncated or empty record stream")
        }
    }

    private func scan(_ data: Data, append: (Data, Int) throws -> Void) throws -> Data {
        var start = data.startIndex
        var index = 0
        while let end = data[start...].firstIndex(of: 10) {
            try append(Data(data[start...end]), index)
            index += 1
            start = data.index(after: end)
        }
        try freshRequire(index > 0, "truncated or empty record stream")
        return Data(data[start...])
    }

    private func reservations(_ controls: [WorkerReservation], plan: BatteryWorkerPlan, digest: String) throws {
        let launches = controls.map(\.launch) + [plan.launch]
        try freshRequire(records.prefix(5).map(\.kind) == Array(repeating: "reserve", count: 5)
                         && records.filter { $0.kind == "reserve" }.map(\.launch) == launches
                         && records.allSatisfy { launches.contains($0.launch) }, "missing, extra or unordered witness reservations")
        let stageIDs = Set(plan.items.map(\.occurrence))
        try freshRequire(records.allSatisfy { $0.kind != "channel" || $0.launch == plan.launch },
                         "channel witnessed for a different launch")
        for record in records where record.occurrence != nil {
            try freshRequire(record.launch == plan.launch && stageIDs.contains(record.occurrence!),
                             "witness occurrence outside worker plan")
        }
        for (index, record) in records.prefix(5).enumerated() {
            let control = index < controls.count ? controls[index] : nil
            try BatteryWorkerJSON.fields(record.data, "home out state side planSHA")
            try freshRequire(record.occurrence == nil && record.data["home"] as? String == (control?.home ?? plan.home)
                             && record.data["out"] as? String == (control?.out ?? plan.out)
                             && record.data["planSHA"] as? String == digest
                             && (control.map { record.data["state"] as? String == $0.state
                                && record.data["side"] as? String == $0.side } ?? (record.data["state"] is NSNull
                                && record.data["side"] is NSNull)), "changed witness reservation")
        }
        for record in records where ["spawn", "exit"].contains(record.kind) {
            let role = record.data["role"] as? String
            try freshRequire(role == "helper" || role == "comparator", "unexpected helper or comparator role")
            try freshRequire(role != "helper" || record.occurrence == nil, "helper spawn scoped to an occurrence")
            try freshRequire(role != "comparator" || record.launch != plan.launch || record.occurrence != nil,
                             "comparator spawned for worker launch")
        }
        let startWorker = records.firstIndex { $0.kind == "guard" && $0.launch == plan.launch } ?? records.count
        for control in controls {
            let close = records.firstIndex { $0.kind == "close" && $0.launch == control.launch }
            try freshRequire(close.map { $0 < startWorker } == true, "worker launched before closed control")
        }
        for (earlier, later) in zip(controls, controls.dropFirst()) {
            let end = records.firstIndex { $0.launch == earlier.launch && $0.kind == "close" }
            let start = records.firstIndex { $0.launch == later.launch && $0.kind == "guard" }
            if let end, let start { try freshRequire(end < start, "overlapping independent controls") }
        }
    }

    private func artifactReservations(_ reservations: [WorkerReservation]) -> Set<String> {
        let scopes = Dictionary(uniqueKeysWithValues: reservations.map { ($0.key, $0) })
        var paths = Set<String>()
        for record in records where record.kind == "artifact" || record.kind == "close" {
            let at = record.kind == "close" ? "artifact closure scope" : "artifact publication scope"
            let bindings: [WorkerObject]
            if record.kind == "close" {
                let artifacts = record.data["artifacts"] as? [Any]
                bindings = artifacts?.compactMap { $0 as? WorkerObject } ?? []
                check(at) {
                    try BatteryWorkerJSON.fields(record.data, "artifacts")
                    try freshRequire(artifacts?.count == bindings.count, "invalid artifact closure bindings")
                }
            } else {
                bindings = [record.data]
            }
            let scope = scopes[record.occurrence ?? record.launch]
            for binding in bindings {
                let role = binding["role"] as? String ?? ""
                let path = binding["path"] as? String ?? ""
                paths.insert(path)
                check(at) {
                    try BatteryWorkerJSON.fields(binding, "role path device inode length sha256")
                    try freshRequire(scope?.launch == record.launch && scope?.occurrence == record.occurrence
                                     && scope.flatMap { artifactPath(role, in: $0) } == path,
                                     "artifact role or path outside reservation: \(role) \(path)")
                }
            }
        }
        return paths
    }

    private func artifactPath(_ role: String, in scope: WorkerReservation) -> String? {
        if scope.occurrence == nil {
            if role == "guard.log" { return "guards/" + scope.launch + ".log" }
            if scope.side == nil { return role == "swift-test.log" ? role : nil }
            if role == "swift-test.log" { return relative(scope.out) + "/" + role }
        }
        let name: String
        switch role {
        case "png": name = "current/" + scope.state + ".png"
        case "mask": name = "diff/" + scope.state + ".png"
        case "rendered.tsv", "timing.txt", "results.tsv", "compare.log": name = role
        default: return nil
        }
        return relative(scope.out) + "/" + name
    }

    @discardableResult
    private func verifyLaunch(_ launch: [WorkerWitness], work: WorkerReservation, selector: String, worker: Bool) throws -> (Int, String) {
        let own = launch.filter { $0.occurrence == nil }
        let guardRows = own.filter { $0.kind == "guard" }
        let helper = try process(own, role: "helper")
        try freshRequire(guardRows.count == 1 && own.first?.kind == "reserve" && own.dropFirst().first?.kind == "guard",
                         "missing immediate guard")
        try BatteryWorkerJSON.fields(guardRows[0].data, "status phase reason")
        try freshRequire(guardRows[0].data["status"] as? String == "0" && guardRows[0].data["phase"] as? String == "preflight"
                         && (guardRows[0].data["reason"] as? String)?.isEmpty == false, "guard refusal or missing preflight")
        let guardLog = WorkerComparisonInput()
        _ = try artifact("guard.log", path: "guards/" + work.launch + ".log", records: own, seen: guardLog)
        guard let argv = helper.data["argv"] as? [String], argv.count > 2,
              let cwd = helper.data["cwd"] as? String, let env = helper.data["environment"] as? [String: String],
              let temporary = env["TMPDIR"], let fixed = env["CFFIXED_USER_HOME"], fixed == work.home else {
            throw FreshError("missing direct launch evidence")
        }
        _ = try freshComponents(cwd, absolute: true)
        _ = try freshComponents(argv[2], absolute: true)
        _ = try freshComponents(temporary, absolute: true)
        try freshRequire(freshDescends(temporary, from: root.path) && temporary != work.home
                         && !freshOverlaps(temporary, work.out)
                         && temporaryPaths.insert(temporary).inserted, "unsafe or reused launch temporary path")
        _ = try directory(temporary)
        _ = try directory(work.home)
        let bundle = argv[2]
        let base = ["swiftpm-testing-helper", "--test-bundle-path", bundle, "--skip-build", "--filter", selector]
        let expected = base + (worker ? ["--no-parallel"] : []) + [bundle, "--testing-library", "swift-testing"]
            + FreshFormat.pinTokens
        try freshRequire(argv == expected && argv[5].utf8.elementsEqual(selector.utf8), "unexpected helper argv")
        try freshRequire(helper.data["executable"] as? String == environment["helper"]
                         && helper.data["executableSHA"] as? String == environment["helperSHA"]
                         && helper.data["bundleSHA"] as? String == context.dropFirst(2).first
                         && env["DYLD_FRAMEWORK_PATH"] == environment["frameworks"]
                         && env["DYLD_LIBRARY_PATH"] == environment["libraries"]
                         && env["MACDASH_SNAPSHOT_READINESS"] == "candidate"
                         && env["MACDASH_LIVE"] == (worker ? "1" : "0"), "helper, bundle or rendering context differed")
        try freshRequire(helper.data["bundleSHA"] as? String == bundleSHA, "helper bundle differs from frozen bundle SHA-256")
        let changed = Set(["TMPDIR", "CFFIXED_USER_HOME", "MACDASH_LIVE", "MACDASH_BATTERY_WORKER", "MACDASH_WORKER_FD",
                           "MACDASH_SNAPSHOTS", "MACDASH_SNAPSHOTS_ONLY"])
        let shared = env.filter { !changed.contains($0.key) }
        if let baseline = helperBaseline {
            try freshRequire(baseline.0 == cwd && baseline.1 == bundle && baseline.2 == shared, "launch environment or bundle changed")
        } else {
            helperBaseline = (cwd, bundle, shared)
        }
        try freshRequire(env.keys.allSatisfy { !$0.hasPrefix("MACDASH_FIXTURE_") }, "fixture control inherited")
        if worker {
            try freshRequire(env["MACDASH_SNAPSHOTS"] == nil && env["MACDASH_SNAPSHOTS_ONLY"] == nil
                             && env["MACDASH_BATTERY_WORKER"] == "draw-v1"
                             && env["MACDASH_WORKER_FD"].flatMap(freshDecimal).map { $0 > 2 } == true,
                             "inherited worker controls or wrong worker request")
        } else {
            try freshRequire(env["MACDASH_SNAPSHOTS"] == work.out && env["MACDASH_SNAPSHOTS_ONLY"] == work.state
                             && env["MACDASH_BATTERY_WORKER"] == nil && env["MACDASH_WORKER_FD"] == nil
                             && helper.status == "0", "invalid singleton child launch or exit")
        }
        return (helper.pid, helper.status)
    }

    private func process(_ records: [WorkerWitness], role: String) throws -> (pid: Int, status: String, data: WorkerObject) {
        let actors = records.enumerated().filter { $0.element.data["role"] as? String == role
            && ["spawn", "exit"].contains($0.element.kind) }
        guard actors.count == 2, actors[0].element.kind == "spawn", actors[1].element.kind == "exit" else {
            throw FreshError("missing or duplicate \(role) spawn and exit")
        }
        let spawn = actors[0].element.data
        let exit = actors[1].element.data
        try BatteryWorkerJSON.fields(spawn, "role pid cwd argv environment executable executableSHA bundleSHA")
        try BatteryWorkerJSON.fields(exit, "role pid status")
        guard let pid = BatteryWorkerJSON.integer(spawn["pid"]), pid > 0, pids.insert(pid).inserted,
              BatteryWorkerJSON.integer(exit["pid"]) == pid, let status = exit["status"] as? String,
              freshDecimal(status).map({ $0 <= 255 }) == true
                || (status.hasPrefix("signal:") && freshDecimal(String(status.dropFirst(7))).map { $0 > 0 } == true) else {
            throw FreshError("wrong \(role) PID or raw wait status")
        }
        return (pid, status, spawn)
    }

    private func replay(_ state: inout WorkerReplay, planBytes: Data) throws {
        let witnessed = records.enumerated().filter { $0.element.kind == "channel" }
        let helper = records.indices.filter {
            let record = records[$0]
            return record.launch == state.plan.launch && record.occurrence == nil && record.data["role"] as? String == "helper"
        }
        let spawn = helper.first { records[$0].kind == "spawn" }
        let end = helper.first { records[$0].kind == "exit" }
        guard let spawn, state.pid > 0, BatteryWorkerJSON.integer(records[spawn].data["pid"]) == state.pid else {
            throw FreshError("missing worker spawn for channel replay")
        }
        try BatteryWorkerJSON.fields(records[spawn].data, "role pid cwd argv environment executable executableSHA bundleSHA")
        for (index, frame) in directions.enumerated() {
            guard witnessed.indices.contains(index) else { throw FreshError("unwitnessed channel frame") }
            let (offset, witness) = witnessed[index]
            try freshRequire(offset > spawn && (end.map { offset < $0 } ?? true), "channel outside worker process")
            try BatteryWorkerJSON.fields(witness.data, "record direction sha256")
            let occurrence = frame.object["occurrence"] as? String ?? (frame.object["item"] as? WorkerObject)?["occurrence"] as? String
            try freshRequire(BatteryWorkerJSON.integer(witness.data["record"]) == index + 1
                             && witness.data["direction"] as? String == frame.direction
                             && witness.data["sha256"] as? String == freshSHA(frame.bytes)
                             && witness.launch == state.plan.launch && witness.occurrence == occurrence,
                             "trace disagrees with the witness")
            if index == 0 {
                try freshRequire(frame.direction == "to-worker" && frame.bytes == planBytes, "transmitted plan differs")
            } else if index == 1 {
                try BatteryWorkerJSON.fields(frame.object, "planSHA")
                try freshRequire(frame.direction == "to-worker" && frame.object["planSHA"] as? String == state.digest,
                                 "plan digest frame differs")
            } else {
                try state.read(frame)
            }
            acceptedFrames += 1
        }
        try freshRequire(acceptedFrames >= 3 && acceptedFrames == witnessed.count,
                         "missing frame or lost transcript")
    }

    private func artifact(_ role: String, path: String, records: [WorkerWitness], seen: WorkerComparisonInput) throws -> Data {
        let (data, proof) = try read(path)
        seen.artifacts[role] = proof
        try checkArtifact(role, path: path, proof: proof, records: records)
        return data
    }

    private func checkArtifact(_ role: String, path: String, proof: FreshArtifact, records: [WorkerWitness]) throws {
        let publication = records.filter { $0.kind == "artifact" && $0.data["role"] as? String == role }
        let closure = records.filter { $0.kind == "close" }
        guard publication.count == 1, closure.count == 1, records.last?.kind == "close",
              let sealed = closure[0].data["artifacts"] as? [WorkerObject] else { throw FreshError("missing artifact publication or closure \(path)") }
        try BatteryWorkerJSON.fields(closure[0].data, "artifacts")
        let published = records.filter { $0.kind == "artifact" }.map { $0.data["role"] as? String }
        let closed = sealed.map { $0["role"] as? String }
        let roles: Set<String> = ["png", "rendered.tsv", "timing.txt", "results.tsv", "compare.log", "mask", "swift-test.log", "guard.log"]
        try freshRequire(published == closed && Set(published).count == published.count
                         && published.allSatisfy { $0.map(roles.contains) == true }, "unexpected or reordered closed artifact set")
        let copies = sealed.filter { $0["role"] as? String == role }
        try freshRequire(copies.count == 1, "ambiguous artifact closure \(path)")
        try freshRequire(copies[0]["path"] as? String == publication[0].data["path"] as? String,
                         "mismatched artifact closure path \(path)")
        for binding in [publication[0].data, copies[0]] {
            try BatteryWorkerJSON.fields(binding, "role path device inode length sha256")
            try matchProof(binding, path: path, proof: proof)
        }
    }

    private func matchProof(_ binding: WorkerObject, path: String, proof: FreshArtifact) throws {
        try freshRequire(binding["path"] as? String == path
                         && BatteryWorkerJSON.integer(binding["device"]) == Int(proof.identity.device)
                         && BatteryWorkerJSON.integer(binding["inode"]) == Int(exactly: proof.identity.inode)
                         && BatteryWorkerJSON.integer(binding["length"]) == proof.dataBytes
                         && proof.filesystemBytes == proof.dataBytes
                         && binding["sha256"] as? String == proof.sha256, "artifact replacement or changed proof \(path)")
    }

    private func readComparison(_ item: WorkerReservation, requireComparison: Bool) -> WorkerComparisonInput {
        let output = WorkerComparisonInput()
        let own = records.filter { $0.launch == item.launch && $0.occurrence == item.occurrence }
        let base = relative(item.out)
        let state = item.state
        func evidence(_ role: String, _ name: String, validate: (Data) throws -> Void) {
            check("\(item.key) \(role)") {
                let path = base + "/" + name
                let (data, proof) = try read(path, allowEmpty: role == "compare.log" && name == "compare.log")
                output.artifacts[role] = proof
                check("\(item.key) \(role) witness") { try checkArtifact(role, path: path, proof: proof, records: own) }
                try validate(data)
            }
        }
        evidence("png", "current/\(state).png") { data in
            output.png = data
            output.image = try FreshImage(data)
        }
        evidence("rendered.tsv", "rendered.tsv") { data in
            try freshRequire(data == Data(("\(state)\tok\n" + FreshFormat.footer(state)).utf8), "wrong singleton rendered.tsv")
        }
        evidence("timing.txt", "timing.txt", validate: FreshFormat.timing)
        let comparatorFiles: Set<String> = ["results.tsv", "compare.log", "diff"]
        var comparatorEvidence = own.contains { $0.kind == "compare" || ($0.kind == "spawn" && $0.data["role"] as? String == "comparator") }
        if !requireComparison && !comparatorEvidence {
            check("\(item.key) comparator files") {
                comparatorEvidence = try !directory(item.out).entries().isDisjoint(with: comparatorFiles)
            }
        }
        if requireComparison || comparatorEvidence {
            check("\(item.key) comparator") {
                try freshRequire(requireComparison, "comparator ran after an incomplete worker")
                try verifyComparator(own, item: item)
            }
            evidence("results.tsv", "results.tsv") { data in
                let present = references.map { $0.contains("Tests/Snapshots/\(state).png") }
                (output.row, output.verdict) = try FreshFormat.result(data, state: state, reference: present)
                try freshRequire(present != nil, "unproved reference membership")
            }
            evidence("compare.log", "compare.log") { _ in }
        }
        check("\(item.key) stage files") {
            let directory = try self.directory(item.out)
            let current = try self.directory(item.out + "/current")
            let names = try directory.entries()
            let pngs = try current.entries()
            let rendered: Set<String> = ["current", "rendered.tsv", "timing.txt"]
            let compared: Set<String> = requireComparison ? comparatorFiles : []
            let log: Set<String> = item.side == nil ? [] : ["swift-test.log"]
            try freshRequire(rendered.union(log).isSubset(of: names) && names.isSubset(of: rendered.union(log).union(compared))
                             && pngs == [state + ".png"], "extra or missing files in singleton stage")
            if names.contains("diff") {
                let diff = try self.directory(item.out + "/diff")
                let masks = try diff.entries()
                if output.verdict == "CHANGED" {
                    try freshRequire(masks == [state + ".png"], "CHANGED mask missing or has wrong name")
                    let mask = try read(base + "/diff/" + state + ".png")
                    _ = try FreshImage(mask.0)
                    try checkArtifact("mask", path: base + "/diff/" + state + ".png", proof: mask.1, records: own)
                } else { try freshRequire(masks.isEmpty, "unexpected comparator mask") }
            } else { try freshRequire(output.verdict != "CHANGED", "missing CHANGED mask") }
        }
        return output
    }

    private func observeClosure(_ item: WorkerReservation) throws {
        let id = item.occurrence!
        let accepted = directions.prefix(acceptedFrames)
        let ready = accepted.firstIndex { ($0.object["item"] as? WorkerObject)?["occurrence"] as? String == id
            && $0.object["event"] as? String == "ready" }
        let observed = accepted.firstIndex { $0.object["occurrence"] as? String == id
            && $0.object["reply"] as? String == "observed" }
        guard let ready else { throw FreshError("missing provisional receipt") }
        func witnessIndex(_ index: Int) -> Int? {
            records.firstIndex { $0.kind == "channel" && BatteryWorkerJSON.integer($0.data["record"]) == index + 1 }
        }
        guard let start = witnessIndex(ready) else { throw FreshError("missing receipt witness") }
        let end = observed.flatMap(witnessIndex) ?? records.count
        let publications = records.enumerated().filter { $0.element.kind == "artifact" && $0.element.occurrence == id
            && ["png", "rendered.tsv", "timing.txt"].contains($0.element.data["role"] as? String ?? "") }
        try freshRequire(publications.count == 3 && publications.allSatisfy { $0.offset > start && $0.offset < end },
                         "files were unobserved before receipt permission")
    }

    private func verifyComparator(_ own: [WorkerWitness], item: WorkerReservation) throws {
        let compare = try process(own, role: "comparator")
        let receipts = own.filter { $0.kind == "compare" }
        guard let cwd = helperBaseline?.0, receipts.count == 1, let binary = compare.data["executable"] as? String else {
            throw FreshError("missing comparator witness")
        }
        try BatteryWorkerJSON.fields(receipts[0].data, "pid status")
        _ = try freshComponents(binary, absolute: true)
        try freshRequire(compare.status == "0" && receipts[0].data["status"] as? String == compare.status
                         && BatteryWorkerJSON.integer(receipts[0].data["pid"]) == compare.pid
                         && compare.data["cwd"] as? String == cwd && compare.data["executableSHA"] as? String == context.dropFirst(3).first
                         && compare.data["bundleSHA"] is NSNull
                         && compare.data["environment"] is [String: String]
                         && compare.data["argv"] as? [String] == [binary, "snap-compare", "--out", item.out, "--ref", cwd + "/Tests/Snapshots"]
                         && (comparatorPath == nil || comparatorPath == binary), "invalid or failed pinned comparator")
        comparatorPath = binary
        guard let start = records.firstIndex(where: { $0.launch == item.launch && $0.occurrence == item.occurrence
            && $0.kind == "spawn" && $0.data["role"] as? String == "comparator" }),
              let helperExit = records.firstIndex(where: { $0.launch == item.launch && $0.kind == "exit"
                && $0.data["role"] as? String == "helper" }) else { throw FreshError("missing comparator order") }
        try freshRequire(start > helperExit, "comparator ran before helper exit")
    }

    private func workerProof(_ ready: WorkerObject, phases: [String: WorkerObject]?, stage: WorkerReservation,
                             actual: WorkerComparisonInput) throws {
        guard let proof = ready["files"] as? [WorkerObject],
              let chain = phases?["setup"]?["directories"] as? [WorkerObject] else { throw FreshError("incomplete stage proof") }
        let start = stage.out.split(separator: "/").count - 4
        let paths = stage.out.split(separator: "/")
        let expected = (start...paths.count).map { "/" + paths.prefix($0).joined(separator: "/") } + [stage.out + "/current"]
        try freshRequire(chain.count == expected.count, "wrong worker directory chain")
        for (binding, path) in zip(chain, expected) {
            try BatteryWorkerJSON.fields(binding, "path device inode")
            let identity = try directory(path).identity
            try freshRequire(binding["path"] as? String == path && BatteryWorkerJSON.integer(binding["device"]) == Int(identity.device)
                             && BatteryWorkerJSON.integer(binding["inode"]) == Int(exactly: identity.inode),
                             "replaced stage parent")
        }
        let roles = ["png", "rendered.tsv", "timing.txt"]
        let names = ["current/" + stage.state + ".png", "rendered.tsv", "timing.txt"]
        try freshRequire(proof.count == roles.count, "wrong stage file proof count")
        for index in roles.indices {
            let binding = proof[index]
            try BatteryWorkerJSON.fields(binding, "path device inode length sha256")
            guard let artifact = actual.artifacts[roles[index]] else { throw FreshError("missing file in ready proof") }
            try matchProof(binding, path: names[index], proof: artifact)
        }
    }

    private func compare(state: String, ordinal: Int?, side: String, _ left: WorkerComparisonInput,
                         _ right: WorkerComparisonInput) throws -> WorkerObject {
        let file = left.png.flatMap { a in right.png.map { b in a == b } }
        let row = left.row.flatMap { a in right.row.map { b in a == b } }
        if file == false || row == false { different = true }
        let columns: [String]
        if row == false, let a = left.row, let b = right.row {
            let fields = zip(freshFields(String(decoding: a, as: UTF8.self)), freshFields(String(decoding: b, as: UTF8.self)))
            columns = zip(FreshFormat.columns, fields).compactMap { $0.1.0 == $0.1.1 ? nil : $0.0 }
        } else { columns = [] }
        let diagnosis: Any = if file == false {
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(FreshPNGDiff.compare(left.image, right.image)))
        } else { NSNull() }
        return ["state": state, "ordinal": ordinal.map { $0 as Any } ?? NSNull(), "side": side,
                "fileEqual": file.map { $0 as Any } ?? NSNull(), "rowEqual": row.map { $0 as Any } ?? NSNull(),
                "differingColumns": columns, "pngDifference": diagnosis]
    }

    private func validateWorkerLog(_ data: Data, replay: WorkerReplay, complete: Bool, stopped: Bool,
                                   processStatus: String) throws -> [String: Int] {
        let lines = try freshLines(data)
        let start = "◇ Test liveCanaryIsolatedWorker() started."
        let events = lines.indices.filter { ["◇", "✔", "✘", "↷", "➜"].contains(where: lines[$0].hasPrefix) }
        let eventLines = events.map { lines[$0] }
        try freshRequire(lines.first == "◇ Test run started." && eventLines.prefix(3) ==
                         ["◇ Test run started.", "◇ Suite SerialTests started.", start], "wrong worker suite or body start")
        let rangeStart = events[2]
        let rangeEnd: Int
        if complete {
            try freshRequire(eventLines.count == 6
                             && freshMatches(eventLines[3], "✔ Test liveCanaryIsolatedWorker\\(\\) passed after " + FreshLog.duration + #"\."#)
                             && freshMatches(eventLines[4], "✔ Suite SerialTests passed after " + FreshLog.duration + #"\."#)
                             && freshMatches(eventLines[5], "✔ Test run with 1 test in 1 suite passed after " + FreshLog.duration + #"\."#)
                             && lines.last == eventLines[5], "extra, skipped, failed or incomplete worker run")
            rangeEnd = events[3]
        } else if stopped {
            rangeEnd = try validateStoppedWorkerLog(lines, events: events, replay: replay, processStatus: processStatus)
        } else {
            throw FreshError("truncated or unresolved worker log")
        }
        let recognized = ["SNAPSHOT-ENV", "SNAPSHOT-READINESS", "BATTERY-SHARED-RAW", "BATTERY-RAW-", "BATTERY-WORKER-FOOTPRINT"]
        let observed = lines.enumerated().filter { record in recognized.contains { record.element.hasPrefix($0) } }
        try freshRequire(observed.allSatisfy { $0.offset > rangeStart && $0.offset < rangeEnd }, "worker evidence outside test body")
        guard let pins else { throw FreshError("missing worker environment pins") }
        var expected: [String] = []
        for item in replay.plan.items {
            guard let ready = replay.ready[item.occurrence], let sample = ready["sample"] as? WorkerObject else { break }
            expected.append(contentsOf: pins.prefix(3))
            guard let prepare = replay.phases[item.occurrence]?["willPrepare"],
                  let stored = prepare["sharedStored"] as? String,
                  let effective = prepare["sharedEffective"] as? Bool else { throw FreshError("missing shared Raw log observation") }
            expected.append("BATTERY-SHARED-RAW prepare \(item.state) effective=\(effective) stored=\(stored)")
            let raw = replay.phases[item.occurrence]?["didPrepare"]?["raw"] as? WorkerObject
            if let raw, let suite = raw["suite"] as? String, let path = raw["directory"] as? String {
                expected.append("BATTERY-RAW-SETTINGS suite=" + suite + " effective=true")
                let device = BatteryWorkerJSON.integer(raw["device"]) ?? 0
                let inode = BatteryWorkerJSON.integer(raw["inode"]) ?? 0
                expected.append("BATTERY-RAW-ACQUIRE suite=\(suite) directory=\(path) type=16384 device=\(device) inode=\(inode) stored=")
            }
            expected.append("SNAPSHOT-READINESS\t" + item.state)
            if let raw, let suite = raw["suite"] as? String, let path = raw["directory"] as? String {
                let device = BatteryWorkerJSON.integer(raw["device"]) ?? 0
                let inode = BatteryWorkerJSON.integer(raw["inode"]) ?? 0
                expected.append("BATTERY-RAW-BEFORE-REMOVE suite=\(suite) directory=\(path) type=16384 device=\(device) inode=\(inode) stored=")
                expected.append("BATTERY-RAW-REMOVE suite=\(suite) directory=\(path) stored=nil")
            }
            expected.append(pins[3])
            let bytes = BatteryWorkerJSON.integer(sample["bytes"]) ?? 0
            expected.append("BATTERY-WORKER-FOOTPRINT source=proc_pid_rusage/RUSAGE_INFO_V0/ri_phys_footprint "
                            + "pid=\(replay.pid) ordinal=\(item.ordinal) status=0 bytes=\(bytes) errno=-")
        }
        try freshRequire(complete ? observed.count == expected.count : observed.count >= expected.count,
                         "missing or extra worker evidence logs")
        var sampleCounts: [Int] = []
        for ((_, line), prefix) in zip(observed, expected) {
            if prefix.hasPrefix("SNAPSHOT-READINESS") {
                try validateWorkerTrial(line, prefix: prefix)
                sampleCounts.append(2)
            } else if ["BATTERY-RAW-ACQUIRE ", "BATTERY-RAW-BEFORE-REMOVE "].contains(where: { prefix.hasPrefix($0) }) {
                try freshRequire(line.hasPrefix(prefix)
                                 && ["Optional(1)", "Optional(true)"].contains(String(line.dropFirst(prefix.count))),
                                 "Raw log disagrees with worker identity or stored flag")
            } else {
                try freshRequire(line == prefix, "worker log pin, acquisition or footprint disagrees with frame")
            }
        }
        if stopped {
            let suffix = observed.dropFirst(expected.count).map(\.element)
            try validateFailedOccurrenceLog(suffix, replay: replay, pins: pins)
        }
        return Dictionary(uniqueKeysWithValues: zip(replay.plan.items.map(\.occurrence), sampleCounts))
    }

    private func validateWorkerTrial(_ line: String, prefix: String) throws {
        let fields = freshFields(line)
        try freshRequire(fields.count == 7 && fields.prefix(2).joined(separator: "\t") == prefix
                         && fields[2] == "candidate" && fields[4] == "2"
                         && freshDecimal(fields[3]).map { $0 <= 1_200_000_000 } == true
                         && freshDecimal(fields[5]) != nil && freshDecimal(fields[6]) != nil, "invalid worker trial")
    }

    private func validateStoppedWorkerLog(_ lines: [String], events: [Int], replay: WorkerReplay,
                                          processStatus: String) throws -> Int {
        try freshRequire(freshDecimal(processStatus).map { $0 > 0 } == true, "worker stop has no normal positive exit")
        guard let first = replay.terminal?["first"] as? WorkerObject,
              let secondary = replay.terminal?["secondary"] as? [WorkerObject] else {
            throw FreshError("missing witnessed stop reason")
        }
        let causes = try ([first] + secondary).map { cause in
            guard let phase = cause["phase"] as? String, let reason = cause["reason"] as? String else {
                throw FreshError("missing witnessed stop cause")
            }
            return phase + ": " + reason
        }.joined(separator: "; ")
        let issueCount = events.count - 6
        try freshRequire(issueCount == 1 || issueCount == 2, "wrong number of worker stop issue or completion events")
        let issue = #"✘ Test liveCanaryIsolatedWorker\(\) recorded an issue at [^:]+:[1-9][0-9]*:[1-9][0-9]*: "#
        let caught = events[2 + issueCount]
        try freshRequire(freshMatches(lines[caught], issue + NSRegularExpression.escapedPattern(for: "Caught error: " + causes)),
                         "caught worker issue disagrees with witnessed causes")
        var diagnostic: Int?
        if issueCount == 2 {
            let snap = events[3]
            guard let item = replay.plan.items.first(where: { $0.occurrence == replay.active }),
                  let reason = first["reason"] as? String else { throw FreshError("snap issue without an active worker occurrence") }
            try freshRequire(freshMatches(lines[snap], issue + "Issue recorded") && snap + 1 < caught
                             && lines[snap + 1] == "↳ \(item.state): snapshot failed, run stopped: \(reason)",
                             "detached or mismatched worker snap issue")
            diagnostic = snap + 1
        }
        let completion = " failed after " + FreshLog.duration + (issueCount == 1 ? #" with 1 issue\."# : #" with 2 issues\."#)
        let testEnd = events[events.count - 3]
        let suiteEnd = events[events.count - 2]
        let runEnd = events[events.count - 1]
        try freshRequire(freshMatches(lines[testEnd], #"✘ Test liveCanaryIsolatedWorker\(\)"# + completion)
                         && freshMatches(lines[suiteEnd], "✘ Suite SerialTests" + completion)
                         && freshMatches(lines[runEnd], "✘ Test run with 1 test in 1 suite" + completion)
                         && runEnd == lines.count - 1, "wrong worker failure completion order, issue count or trailer")
        let eventOffsets = Set(events)
        var metadata = Set<String>()
        for (index, line) in lines.enumerated() where !eventOffsets.contains(index) && index != diagnostic {
            if index < events[2], let key = ["↳ Testing Library Version: ", "↳ Target Platform: "].first(where: line.hasPrefix) {
                try freshRequire(line.count > key.count && metadata.insert(key).inserted, "invalid worker test metadata")
            } else if index > suiteEnd && (line == "↳ ///" || line.hasPrefix("↳ /// ")) {
                continue
            } else {
                try freshRequire(index > events[2] && index < testEnd && !line.hasPrefix("↳")
                                 && !line.contains("recorded an issue") && !line.contains("Issue recorded")
                                 && !line.contains("snapshot failed, run stopped:")
                                 && !line.contains("failed after ") && !line.contains("Test run with ")
                                 && !(line.contains(" skipped") && (line.contains("Test ") || line.contains("Suite "))),
                                 "orphaned issue or unexpected worker test output")
            }
        }
        return testEnd
    }

    private func validateFailedOccurrenceLog(_ lines: [String], replay: WorkerReplay, pins: [String]) throws {
        guard !lines.isEmpty else { return }
        guard let item = replay.plan.items.first(where: { $0.occurrence == replay.active }),
              replay.permitted.contains(item.occurrence), replay.ready[item.occurrence] == nil else {
            throw FreshError("worker evidence without an active failed occurrence")
        }
        let phases = replay.phases[item.occurrence] ?? [:]
        let owner = phases["didPrepare"]?["raw"] as? WorkerObject
        let earlierOwners = replay.plan.items.prefix { $0.occurrence != item.occurrence }.compactMap {
            replay.phases[$0.occurrence]?["didPrepare"]?["raw"] as? WorkerObject
        }
        let trial = "SNAPSHOT-READINESS\t" + item.state
        let shared = "BATTERY-SHARED-RAW prepare \(item.state) effective="
        let footprint = "BATTERY-WORKER-FOOTPRINT source=proc_pid_rusage/RUSAGE_INFO_V0/ri_phys_footprint "
            + "pid=\(replay.pid) ordinal=\(item.ordinal) "
        let roles = ["BATTERY-RAW-SETTINGS", "BATTERY-RAW-ACQUIRE", "BATTERY-RAW-BEFORE-REMOVE", "BATTERY-RAW-REMOVE"]
        var rawSuite = owner?["suite"] as? String
        var rawDirectory = owner?["directory"] as? String
        var rawIdentity: String?
        if let owner, let device = BatteryWorkerJSON.integer(owner["device"]), let inode = BatteryWorkerJSON.integer(owner["inode"]) {
            rawIdentity = "type=16384 device=\(device) inode=\(inode)"
        }
        let sequence = Array(pins.prefix(3)) + [shared, roles[0] + " ", roles[1] + " ", trial + "\t",
                                                roles[2] + " ", roles[3] + " ", pins[3], footprint]
        var last = -1
        for line in lines {
            guard let index = sequence.firstIndex(where: line.hasPrefix), index > last else {
                throw FreshError("extra or unordered evidence for the failed worker occurrence")
            }
            last = index
            switch index {
            case 0, 1, 2, 9:
                try freshRequire(line == sequence[index], "worker failure environment pins differ")
            case 3:
                guard let prepare = phases["willPrepare"], let stored = prepare["sharedStored"] as? String,
                      let effective = prepare["sharedEffective"] as? Bool else { throw FreshError("unproved failed Raw preparation") }
                try freshRequire(line == shared + "\(effective) stored=\(stored)", "failed shared Raw log differs")
            case 6:
                try freshRequire(phases["detached"] != nil, "failed worker trial without a detached render")
                try validateWorkerTrial(line, prefix: trial)
            case 10:
                try freshRequire(phases["cleanup"] != nil
                                 && freshMatches(String(line.dropFirst(footprint.count)), #"status=-?[0-9]+ bytes=(?:[0-9]+|-) errno=(?:[0-9]+|-)"#),
                                 "invalid footprint for failed worker occurrence")
            default:
                try freshRequire(item.state == BatteryWorkerPlan.raw && phases["willPrepare"] != nil,
                                 "Raw evidence outside failed Raw occurrence")
                let body = line.dropFirst(sequence[index].count)
                let suitePrefix = "MoonportTests.settings.\(replay.pid)."
                guard body.hasPrefix("suite=" + suitePrefix), let end = body.firstIndex(of: " ") else {
                    throw FreshError("invalid failed Raw suite")
                }
                let suite = String(body[body.index(body.startIndex, offsetBy: "suite=".count)..<end])
                let id = String(suite.dropFirst(suitePrefix.count))
                try freshRequire(UUID(uuidString: id) != nil && (rawSuite == nil || rawSuite == suite), "changed failed Raw suite")
                try freshRequire(!earlierOwners.contains { $0["suite"] as? String == suite }, "reused failed Raw suite")
                rawSuite = suite
                let details = body[body.index(after: end)...]
                if index == 4 {
                    try freshRequire(details == "effective=true", "wrong failed Raw settings")
                    continue
                }
                let marker = index == 8 ? " stored=" : " type="
                guard details.hasPrefix("directory="), let separator = details.range(of: marker, options: .backwards) else {
                    throw FreshError("missing failed Raw directory")
                }
                let path = String(details.dropFirst("directory=".count)[..<separator.lowerBound])
                _ = try freshComponents(path, absolute: true)
                try freshRequire(!earlierOwners.contains { $0["directory"] as? String == path }, "reused failed Raw directory")
                try freshRequire(path.hasSuffix("/md-snap-batraw-\(replay.pid).\(id)") && (rawDirectory == nil || rawDirectory == path),
                                 "changed failed Raw directory")
                rawDirectory = path
                if index == 8 {
                    try freshRequire(details[separator.upperBound...] == "nil", "failed Raw removal did not clear its suite")
                } else {
                    let proof = details[details.index(after: separator.lowerBound)...]
                    guard let stored = proof.range(of: " stored=") else { throw FreshError("missing failed Raw stored flag") }
                    let identity = String(proof[..<stored.lowerBound])
                    try freshRequire(freshMatches(identity, #"type=16384 device=[0-9]+ inode=[1-9][0-9]*"#)
                                     && (rawIdentity == nil || rawIdentity == identity), "changed failed Raw identity")
                    let fields = identity.split(separator: " ")
                    let device = Int(fields[1].dropFirst("device=".count))
                    let inode = Int(fields[2].dropFirst("inode=".count))
                    try freshRequire(!earlierOwners.contains {
                        BatteryWorkerJSON.integer($0["device"]) == device && BatteryWorkerJSON.integer($0["inode"]) == inode
                    }, "reused failed Raw identity")
                    let value = String(proof[stored.upperBound...])
                    try freshRequire(value == "nil" || freshMatches(value, #"Optional\((?:[01]|true|false)\)"#),
                                     "wrong failed Raw stored flag")
                    rawIdentity = identity
                }
            }
        }
    }
}

@main
enum SnapshotBatteryWorkerCheck {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let status = run(Array(CommandLine.arguments.dropFirst()), environment: ProcessInfo.processInfo.environment,
                         output: FileHandle.standardOutput)
        exit(status)
    }

    static func run(_ arguments: [String], environment: [String: String], output: FileHandle) -> Int32 {
        var report: WorkerObject
        var status: Int32
        do {
            switch arguments.first {
            case "--self-test":
                try freshRequire(arguments.count == 2, "expected --self-test SCRATCH")
                return try SnapshotBatteryWorkerCheckSelfTest.run(arguments[1], output: output)
            case "--verify", "--liveCanary":
                try freshRequire(arguments.count == 4, "expected --verify ROOT FULL_ID BUNDLE_SHA or --liveCanary ROOT FULL_ID BUNDLE_SHA")
                let live = arguments[0] == "--liveCanary"
                try freshRequire(!live || environment["MACDASH_LIVE"] == "1", "live replay requires explicit opt-in")
                (report, status) = try WorkerVerifier(root: arguments[1], live: live, testID: arguments[2], bundleSHA: arguments[3]).verify()
            default: throw FreshError("unknown worker verifier entry")
            }
        } catch {
            report = ["errors": [["at": "input", "reason": String(describing: error)]], "committed": 0, "status": 2]
            status = 2
        }
        do {
            try output.write(contentsOf: BatteryWorkerJSON.frame(report))
            return status
        } catch {
            return 2
        }
    }
}
