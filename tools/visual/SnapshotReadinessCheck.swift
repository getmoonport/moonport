import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import IOKit.ps
import os
import UniformTypeIdentifiers

private struct CheckError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private let files = FileManager.default
private let modeKey = "MACDASH_SNAPSHOT_READINESS"
private let trialPrefix = "SNAPSHOT-READINESS"
private let resultHeader = "state\talpha\thole_px\tbbox_pt\tregions\tdiff_pct\tthreshold\tverdict\ttext"
private let filters = ["content-history-disk-*", "content-soc-chart-hover-left-*", "content-memory-page-900-*"]
private let themes = ["dark", "light"]
private let focusedNames = Set([
    "content-history-disk", "content-history-disk-quarter", "content-history-disk-year", "content-history-disk-all",
    "content-soc-chart-hover-left", "content-memory-page-900"
].flatMap { base in themes.map { "\(base)-\($0)" } })

private enum Mode: String {
    case unset, legacy, candidate
}

private struct Run {
    let label: String
    let mode: Mode
    let output: URL
    let exit: Int32
    let wall: Double
}

private struct Trial {
    let readiness: Int64
    let captureTimes: [Int64]
}

private struct Arm {
    let run: Run
    let names: Set<String>
    let results: [String: [String]]
    let trials: [String: Trial]
    let render: Double
    let compare: Double
    let environment: [String: String]

    var readiness: Double { trials.values.reduce(0) { $0 + Double($1.readiness) } / 1e9 }
    var capture: Double {
        trials.values.flatMap(\.captureTimes).reduce(0) { $0 + Double($1) } / 1e9
    }

    func png(_ name: String) -> URL { run.output.appendingPathComponent("current/\(name).png") }
}

private func armTiming(_ arm: Arm) -> String {
    switch arm.run.mode {
    case .unset: return "timing=unset"
    case .legacy: return "legacy_readiness_s=\(arm.readiness), legacy_capture_s=\(arm.capture)"
    case .candidate: return "candidate_readiness_s=\(arm.readiness), candidate_capture_s=\(arm.capture)"
    }
}

private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw CheckError(message) }
}

private func read(_ directory: URL, _ name: String) throws -> String {
    try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
}

private func lines(_ text: String) -> [String] {
    var rows = text.components(separatedBy: "\n")
    if rows.last == "" { rows.removeLast() }
    return rows
}

private func validName(_ name: String) -> Bool {
    name.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil
}

private func fields(_ row: String) -> [String] {
    row.components(separatedBy: "\t")
}

private func rows(
    _ contents: String, file: String, filters: [String], count: Int, header: String? = nil
) throws -> [String] {
    try require(contents.hasSuffix("\n"), "\(file): truncated file")
    let all = lines(contents)
    let trailer = filters.map { "# only: \($0)" } + ["# complete \(count) states" + (filters.isEmpty ? "" : " (filtered)")]
    let headerCount = header == nil ? 0 : 1
    try require(all.count == count + headerCount + trailer.count && Array(all.suffix(trailer.count)) == trailer,
                "\(file): wrong row count, filter or complete trailer")
    if let header { try require(all.first == header, "\(file): unexpected header") }
    return Array(all.dropFirst(headerCount).dropLast(trailer.count))
}

private func pngNames(_ directory: URL, exclusive: Bool) throws -> Set<String> {
    let entries = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])
    var names = Set<String>()
    for entry in entries {
        if !exclusive && entry.pathExtension != "png" { continue }
        let name = entry.deletingPathExtension().lastPathComponent
        let regular = try entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile
        try require(entry.pathExtension == "png" && regular == true && validName(name),
                    "unexpected file \(entry.path)")
        try require(names.insert(name).inserted, "duplicate file \(entry.path)")
    }
    return names
}

private func verifyPNG(_ url: URL) throws {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          CGImageSourceGetType(source) as String? == UTType.png.identifier,
          CGImageSourceGetStatus(source) == .statusComplete,
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.width > 0, image.height > 0 else {
        throw CheckError("unreadable PNG \(url.path)")
    }
}

private func keyValues(_ contents: String, _ name: String) throws -> [String: String] {
    var values: [String: String] = [:]
    for line in lines(contents) {
        guard let separator = line.range(of: ": ") else { throw CheckError("\(name): malformed row \(line)") }
        let key = String(line[..<separator.lowerBound])
        let value = String(line[separator.upperBound...])
        try require(!key.isEmpty && !value.isEmpty && values.updateValue(value, forKey: key) == nil,
                    "\(name): empty or duplicate field \(key)")
    }
    return values
}

private func testLog(_ log: String, mode: Mode, names: Set<String>) throws -> [String: Trial] {
    let logLines = lines(log)
    let starts = logLines.indices.filter { logLines[$0].hasPrefix("◇ Test run started") }
    let suites = logLines.indices.filter { logLines[$0].hasPrefix("✔ Suite SnapshotTests passed") }
    let endings = logLines.indices.filter { logLines[$0].contains("Test run with ") }
    let failed = logLines.contains { line in
        line.hasPrefix("✘") || line.contains("failed after ") || line.contains("recorded an issue")
            || line.contains("Issue recorded") || line.range(of: #" with [1-9][0-9]* issues?"#, options: .regularExpression) != nil
    }
    let duration = #"[0-9]+(?:\.[0-9]+)? seconds\.\z"#
    guard let start = starts.first, let suite = suites.first, let end = endings.first,
          starts.count == 1, suites.count == 1, endings.count == 1,
          start < suite, suite < end, end == logLines.count - 1, log.hasSuffix("\n"), !failed,
          logLines[start] == "◇ Test run started.",
          logLines[suite].range(of: "^✔ Suite SnapshotTests passed after " + duration,
                                options: .regularExpression) != nil,
          logLines[end].range(of: #"^✔ Test run with [1-9][0-9]* tests?( in [1-9][0-9]* suites?)? passed after "# + duration,
                              options: .regularExpression) != nil else {
        throw CheckError("swift-test.log: missing or unsuccessful Swift Testing completion")
    }
    let exactPrefix = trialPrefix + "\t"
    let trialRows = logLines.filter { $0.hasPrefix(trialPrefix) }
    if mode == .unset {
        try require(trialRows.isEmpty, "unset arm emitted trial rows")
        return [:]
    }
    let candidate = mode == .candidate
    var trials: [String: Trial] = [:]
    for line in trialRows {
        let columns = fields(line)
        guard line.hasPrefix(exactPrefix), columns.count == (candidate ? 7 : 6),
              names.contains(columns[1]), columns[2] == mode.rawValue, columns[4] == (candidate ? "2" : "1"),
              let readiness = Int64(columns[3]), readiness >= 0, !candidate || readiness <= 1_200_000_000 else {
            throw CheckError("swift-test.log: invalid \(mode.rawValue) timing or sample count: \(line)")
        }
        let captureColumns = columns.dropFirst(5)
        let captures = captureColumns.compactMap(Int64.init)
        let legacyCaptureIsDecimal = !columns[5].isEmpty && columns[5].utf8.allSatisfy { (48...57).contains($0) }
        try require(captures.count == captureColumns.count && captures.allSatisfy { $0 >= 0 }
                    && (candidate || legacyCaptureIsDecimal),
                    "swift-test.log: invalid capture duration for \(columns[1])")
        try require(trials.updateValue(Trial(readiness: readiness, captureTimes: captures), forKey: columns[1]) == nil,
                    "swift-test.log: duplicate timing for \(columns[1])")
    }
    try require(Set(trials.keys) == names, "swift-test.log: missing trial timings for \(names.subtracting(trials.keys).sorted())")
    return trials
}

private func validate(_ run: Run, filters: [String], count: Int, expected: Set<String>?, references: Set<String>) throws -> Arm {
    let out = run.output
    try require(run.exit == 0 || run.exit == 2, "\(run.label): snapshots.sh failed with exit \(run.exit)")
    let rendered = try rows(read(out, "rendered.tsv"), file: "rendered.tsv", filters: filters, count: count)
    var names = Set<String>()
    for row in rendered {
        let columns = fields(row)
        try require(columns.count == 2 && validName(columns[0]) && columns[1] == "ok",
                    "rendered.tsv: invalid row \(row)")
        let name = columns[0]
        try require(names.insert(name).inserted, "rendered.tsv: duplicate name \(name)")
        try require(filters.isEmpty || filters.contains { fnmatch($0, name, 0) == 0 },
                    "rendered.tsv: \(name) does not match requested filters")
    }
    if let expected {
        try require(names == expected, "wrong inventory, missing \(expected.subtracting(names).sorted()), extra \(names.subtracting(expected).sorted())")
    }
    let current = out.appendingPathComponent("current")
    let stems = try pngNames(current, exclusive: true)
    try require(stems == names, "current PNG inventory differs from rendered.tsv")
    for name in names.sorted() { try verifyPNG(current.appendingPathComponent("\(name).png")) }

    let resultRows = try rows(read(out, "results.tsv"), file: "results.tsv", filters: filters,
                              count: count, header: resultHeader)
    var results: [String: [String]] = [:]
    for row in resultRows {
        let f = fields(row)
        try require(f.count == 9 && names.contains(f[0]), "results.tsv: extra or malformed row \(row)")
        let verdict = f[7]
        let pct = Double(f[5])
        let valid: Bool
        switch verdict {
        case "same": valid = pct == 0
        case "CHANGED": valid = pct.map { $0.isFinite && $0 >= 0 && $0 <= 100 } ?? false
        case "SIZE-CHANGED": valid = pct == 100
        case "NO-REF": valid = f[5] == "-"
        default: valid = false
        }
        try require(valid && (verdict == "NO-REF") == !references.contains(f[0]), "results.tsv: invalid verdict row \(row)")
        try require(f[1] == "n/a" && f[2] == "0" && f[3] == "-" && f[4] == "-" && f[6] == "0 px" && f[8] == "-",
                    "results.tsv: unexpected columns \(row)")
        try require(results.updateValue(f, forKey: f[0]) == nil, "results.tsv: duplicate name \(f[0])")
    }
    try require(Set(results.keys) == names, "results.tsv: missing states")
    let orphans = try read(out, "manifest-orphans.txt")
    try require(orphans.isEmpty, "manifest orphan rows: \(orphans)")
    let difference = results.values.contains { $0[7] != "same" }
    try require(run.exit == (difference ? 2 : 0), "results.tsv: exit status disagrees with recorded differences")
    if difference { try verifyPNG(out.appendingPathComponent("contact-sheet.png")) }
    let trials = try testLog(read(out, "swift-test.log"), mode: run.mode, names: names)
    let timings = try keyValues(read(out, "timing.txt"), "timing.txt")
    guard timings.count == 2, let render = Double(timings["render_seconds"] ?? ""), render.isFinite, render >= 0,
          let compare = Double(timings["compare_seconds"] ?? ""), compare.isFinite, compare >= 0 else {
        throw CheckError("timing.txt: missing or invalid render_seconds or compare_seconds")
    }
    var environment = try keyValues(read(out, "build-info.txt"), "build-info.txt")
    environment.removeValue(forKey: "date")
    let filter = filters.isEmpty ? "none (full suite)" : "only \(filters.joined(separator: " "))"
    try require(environment["filter"] == filter && environment["rule"] == "channel_tolerance=24 max_changed_pixels=0",
                "build-info.txt: comparator rule or filter changed")
    try require(["git_commit", "macos", "xcodebuild_version", "swift_version", "screen_wh_scale_vx_vy_vw_vh",
                 "process_name", "scrollbars", "locale", "reduce_transparency", "increase_contrast", "accent_color"]
        .allSatisfy { environment[$0] != nil }, "build-info.txt: incomplete environment")
    let display = environment["screen_wh_scale_vx_vy_vw_vh"]?.split(separator: " ") ?? []
    try require(display.count == 7 && Double(display[2]) == 2, "build-info.txt: missing 2× display")
    return Arm(run: run, names: names, results: results, trials: trials, render: render, compare: compare,
               environment: environment)
}

private func bytesMatch(_ lhs: URL, _ rhs: URL) throws -> Bool {
    try Data(contentsOf: lhs, options: .mappedIfSafe) == Data(contentsOf: rhs, options: .mappedIfSafe)
}

private func compare(_ lhs: Arm, _ rhs: Arm, report: (String) -> Void) throws -> Bool {
    let pair = "\(lhs.run.label) vs \(rhs.run.label)"
    try require(lhs.environment == rhs.environment, "\(pair): build environment or revision changed")
    try require(lhs.names == rhs.names, "\(pair): state inventory changed")
    var equal = true
    for name in lhs.names.sorted() {
        if try !bytesMatch(lhs.png(name), rhs.png(name)) {
            equal = false
            report("\(pair): different original PNG bytes for \(name)")
        }
        if lhs.results[name] != rhs.results[name] {
            equal = false
            report("\(pair): different comparator row for \(name)")
        }
    }
    report("\(pair): compared \(lhs.names.count) names byte for byte and by comparator row")
    return equal
}

private func savings(_ legacy: [Arm], _ candidate: [Arm], report: (String) -> Void, requireTarget: Bool) throws {
    let legacyWait = legacy.reduce(0) { $0 + $1.readiness }
    let candidateWait = candidate.reduce(0) { $0 + $1.readiness }
    let legacyWall = legacy.reduce(0) { $0 + $1.run.wall }
    let candidateWall = candidate.reduce(0) { $0 + $1.run.wall }
    try require(legacyWait > 0 && legacyWall > 0 && candidateWall > 0, "missing positive timing denominator")
    let waitSaving = 1 - candidateWait / legacyWait
    let wallSaving = 1 - candidateWall / legacyWall
    let speedup = legacyWall / candidateWall
    report("legacy_readiness_s=\(legacyWait), legacy_capture_s=\(legacy.reduce(0) { $0 + $1.capture }), "
        + "candidate_readiness_s=\(candidateWait), candidate_capture_s=\(candidate.reduce(0) { $0 + $1.capture })")
    if legacy.first?.names.count == 1020 { report("nominal legacy wait_s per run=1224") }
    report("legacy render_seconds=\(legacy.reduce(0) { $0 + $1.render }), "
        + "candidate render_seconds=\(candidate.reduce(0) { $0 + $1.render }), "
        + "legacy compare_seconds=\(legacy.reduce(0) { $0 + $1.compare }), "
        + "candidate compare_seconds=\(candidate.reduce(0) { $0 + $1.compare })")
    report("wait seconds saved=\(legacyWait - candidateWait), wait saving=\(waitSaving), "
        + "legacy wall_s=\(legacyWall), candidate wall_s=\(candidateWall), wall seconds saved=\(legacyWall - candidateWall), "
        + "wall saving=\(wallSaving), wall speedup=\(speedup)")
    if requireTarget {
        try require(waitSaving >= 0.75 && candidateWall < legacyWall,
                    "pooled readiness must save at least 75% and pooled wall time must decrease")
    }
}

private struct Power: Equatable, Sendable, CustomStringConvertible {
    let source: String
    let low: Bool

    var description: String { "source=\(source) low_power=\(low ? 1 : 0)" }
    var recognized: Bool { source == "AC Power" || source == "Battery Power" }
}

private func readPower() -> Power {
    let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue()
    let source = snapshot.flatMap { IOPSGetProvidingPowerSourceType($0)?.takeUnretainedValue() as String? }
    return Power(source: source ?? "unknown", low: ProcessInfo.processInfo.isLowPowerModeEnabled)
}

private struct PowerEvent: Sendable {
    let time: ContinuousClock.Instant
    let power: Power
    let reason: String
}

private func verifyPower(initial: Power, final: Power, events: [PowerEvent], night: Bool) throws {
    try require(initial.recognized && final.recognized, "unknown power source")
    try require(!initial.low && !final.low, "Low Power Mode blocks measurement")
    try require(events.isEmpty && initial == final, "power source or mode transitioned during the experiment")
    if night { try require(initial.source == "AC Power", "night run requires AC power") }
}

private final class PowerMonitor {
    let start = ContinuousClock.now
    let initial: Power
    private let events = OSAllocatedUnfairLock(initialState: [PowerEvent]())
    private var source: CFRunLoopSource?
    private var observer: NSObjectProtocol?
    private var last: Power

    init() throws {
        let power = readPower()
        initial = power
        last = power
        guard let source = IOPSCreateLimitedPowerNotification({ context in
            guard let context else { return }
            let monitor = Unmanaged<PowerMonitor>.fromOpaque(context).takeUnretainedValue()
            monitor.record(readPower(), reason: "power-source notification")
        }, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue() else {
            throw CheckError("cannot register IOKit power-source notifications")
        }
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        observer = NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange,
                                                          object: nil, queue: nil) { [events] _ in
            let event = PowerEvent(time: .now, power: readPower(), reason: "power-mode notification")
            events.withLock { $0.append(event) }
        }
    }

    deinit {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode) }
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    private func record(_ power: Power, reason: String) {
        let event = PowerEvent(time: .now, power: power, reason: reason)
        events.withLock { $0.append(event) }
    }

    func service(_ interval: Double) {
        CFRunLoopRunInMode(.defaultMode, interval, true)
        probe()
    }

    func probe() {
        let power = readPower()
        if power != last {
            record(power, reason: "observed power change")
            last = power
        }
    }

    func boundary() -> (Power, [PowerEvent]) {
        while CFRunLoopRunInMode(.defaultMode, 0, true) == .handledSource {}
        probe()
        return (last, events.withLock { $0 })
    }
}

private func pmset(_ args: String...) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
    process.arguments = args
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    try require(process.terminationStatus == 0, "pmset \(args.joined(separator: " ")) failed")
    return String(decoding: data, as: UTF8.self)
}

private func liveCanary() throws {
    try require(ProcessInfo.processInfo.environment["MACDASH_LIVE"] == "1", "--live-canary requires MACDASH_LIVE=1")
    let power = readPower()
    try require(power.recognized, "IOKit returned unknown power source \(power.source)")
    let batteryStatus = try pmset("-g", "batt")
    let sourceRows = lines(batteryStatus).filter { $0.hasPrefix("Now drawing from ") }
    try require(sourceRows == ["Now drawing from '\(power.source)'"], "IOKit disagrees with pmset -g batt: \(batteryStatus)")
    let profiles = try pmset("-g", "custom")
    var active = false
    var flags: [String] = []
    for row in lines(profiles) {
        if row.hasSuffix(":") { active = row == "\(power.source):" }
        let f = row.split(whereSeparator: \.isWhitespace)
        if active && f.count == 2 && f[0] == "lowpowermode" { flags.append(String(f[1])) }
    }
    try require(flags == [power.low ? "1" : "0"], "ProcessInfo disagrees with the active pmset -g custom profile")
    try require(readPower() == power, "power changed during live canary")
    print("READINESS-POWER-LIVE \(power) pmset_source=\(power.source) pmset_low_power=\(flags[0])")
}

private func seconds(_ elapsed: Duration) -> Double {
    let parts = elapsed.components
    return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
}

private func launch(
    _ label: String, mode: Mode, root: URL, directory: URL, filters: [String],
    environment: [String: String], power: PowerMonitor, report: (String) -> Void
) throws -> Run {
    let out = directory.appendingPathComponent(label)
    try require(!files.fileExists(atPath: out.path), "arm output path already exists: \(out.path)")
    let process = Process()
    process.currentDirectoryURL = root
    process.executableURL = root.appendingPathComponent("tools/visual/snapshots.sh")
    let args = ["--out", out.path] + filters.flatMap { ["--only", $0] }
    process.arguments = args
    var childEnvironment = environment
    childEnvironment[modeKey] = mode == .unset ? nil : mode.rawValue
    process.environment = childEnvironment
    let stdout = directory.appendingPathComponent("\(label).stdout.log")
    let stderr = directory.appendingPathComponent("\(label).stderr.log")
    try require(files.createFile(atPath: stdout.path, contents: nil)
        && files.createFile(atPath: stderr.path, contents: nil), "cannot create child logs")
    let output = try FileHandle(forWritingTo: stdout)
    defer { try? output.close() }
    let errors = try FileHandle(forWritingTo: stderr)
    defer { try? errors.close() }
    process.standardOutput = output
    process.standardError = errors
    report("\(label): mode=\(mode.rawValue), snapshots.sh \(args), stdout=\(stdout.path), stderr=\(stderr.path)")
    let start = ContinuousClock.now
    try process.run()
    while process.isRunning { power.service(0.1) }
    process.waitUntilExit()
    let wall = seconds(start.duration(to: .now))
    let exit = process.terminationStatus
    report("\(label): exit=\(exit) reason=\(process.terminationReason.rawValue) child_wall_s=\(wall)")
    let stdoutText = try String(contentsOf: stdout, encoding: .utf8)
    for line in lines(stdoutText) where line.hasPrefix("SNAPSHOTS:") || line.hasPrefix("contact sheet:") {
        report(line)
    }
    try require(process.terminationReason == .exit, "\(label) terminated by signal")
    return Run(label: label, mode: mode, output: out, exit: exit, wall: wall)
}

private func inventory(_ reference: URL, night: Bool) throws -> Set<String> {
    let names = try pngNames(reference, exclusive: false)
    if night {
        var manifest = Set<String>()
        for row in lines(try read(reference, "manifest.txt")) where !row.hasPrefix("#") {
            let f = fields(row)
            try require(f.count == 5 && validName(f[0]) && manifest.insert(f[0]).inserted, "invalid manifest row \(row)")
        }
        try require(manifest == names && names.count == 580, "580 reference PNG stems must exactly match the manifest")
    }
    return names
}

private func inputFingerprint(_ root: URL) throws -> [String: SHA256.Digest] {
    let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
    var digests: [String: SHA256.Digest] = [:]
    func add(_ path: String) throws {
        let url = root.appendingPathComponent(path)
        let info = try url.resourceValues(forKeys: keys)
        try require(info.isSymbolicLink != true, "symbolic link in snapshot inputs: \(path)")
        if info.isDirectory == true {
            for child in try files.contentsOfDirectory(atPath: url.path) {
                try add("\(path)/\(child)")
            }
        } else {
            try require(info.isRegularFile == true, "unexpected snapshot input file: \(path)")
            digests[path] = SHA256.hash(data: try Data(contentsOf: url))
        }
    }
    // Tests contains the render fixtures, snapshot manifest and reference PNGs.
    for path in ["Sources", "Tests", "Package.swift", "tools/visual/SnapshotReadinessCheck.swift",
                 "tools/visual/snapshots.sh", "tools/visual/vbtool.swift", "tools/keep-latest.sh"] {
        try add(path)
    }
    for path in try files.contentsOfDirectory(atPath: root.path)
        where path == "Package.resolved" || (path.hasPrefix("Package@swift-") && path.hasSuffix(".swift")) {
        try add(path)
    }
    return digests
}

private func verifyInputFingerprint(_ root: URL, matches expected: [String: SHA256.Digest], at boundary: String) throws {
    let actual = try inputFingerprint(root)
    if actual != expected {
        let changed = Set(expected.keys).union(actual.keys).filter { expected[$0] != actual[$0] }.sorted()
        throw CheckError("\(boundary): snapshot inputs changed: \(changed.joined(separator: ", "))")
    }
}

private func experiment(night: Bool) throws {
    let started = ContinuousClock.now
    let root = URL(fileURLWithPath: files.currentDirectoryPath, isDirectory: true)
    let directory = URL(fileURLWithPath: "/private/tmp/snapshot-readiness-\(UUID().uuidString)", isDirectory: true)
    try files.createDirectory(at: directory, withIntermediateDirectories: false)
    let reportURL = directory.appendingPathComponent("report.md")
    print("Snapshot readiness evidence: \(directory.path)")
    var reportLines = ["# Snapshot readiness \(night ? "night" : "focused") experiment"]
    func report(_ line: String) {
        print(line)
        reportLines.append(line)
    }
    let selectedFilters = night ? [] : filters
    let environment = ProcessInfo.processInfo.environment
    let reference = root.appendingPathComponent("Tests/Snapshots")
    let sequence: [(String, Mode)] = night
        ? [("legacy-1", .legacy), ("candidate-1", .candidate), ("candidate-2", .candidate), ("legacy-2", .legacy)]
        : [("unset", .unset), ("legacy", .legacy), ("candidate", .candidate)]
    var failure: Error?
    var monitor: PowerMonitor?
    do {
        if night { report("Connect the power adapter for the unattended run (planned duration exceeds 15 minutes).") }
        report("Run sequence: \(sequence.map(\.0).joined(separator: ", ")); filters: \(selectedFilters)")
        let power = try PowerMonitor()
        monitor = power
        report("Power initial: \(power.initial)")
        let (before, priorEvents) = power.boundary()
        try verifyPower(initial: power.initial, final: before, events: priorEvents, night: night)
        let inputs = try inputFingerprint(root)
        let references = try inventory(reference, night: night)
        var arms: [Arm] = []
        for (label, mode) in sequence {
            try verifyInputFingerprint(root, matches: inputs, at: "before \(label)")
            let (before, events) = power.boundary()
            try verifyPower(initial: power.initial, final: before, events: events, night: night)
            let run = try launch(label, mode: mode, root: root, directory: directory, filters: selectedFilters,
                                 environment: environment, power: power, report: report)
            let (after, transitions) = power.boundary()
            try verifyPower(initial: power.initial, final: after, events: transitions, night: night)
            if run.exit == 2 {
                report("\(label) contact sheet: \(run.output.appendingPathComponent("contact-sheet.png").path)")
            }
            try verifyInputFingerprint(root, matches: inputs, at: "after \(label)")
            let arm = try validate(run, filters: selectedFilters, count: night ? 1020 : focusedNames.count,
                                   expected: night ? arms.first?.names : focusedNames, references: references)
            if night {
                for theme in themes {
                    try require(arm.names.filter { $0.hasSuffix("-\(theme)") }.count == 510,
                                "\(label): expected 510 \(theme) states")
                }
                try require(references.isSubset(of: arm.names) && arm.names.subtracting(references).count == 440,
                            "\(label): expected 580 referenced and 440 NO-REF states")
            }
            report("\(label): revision=\(arm.environment["git_commit"] ?? "unknown"), render_seconds=\(arm.render), "
                + "compare_seconds=\(arm.compare), \(armTiming(arm))")
            arms.append(arm)
        }
        let finalReferences = try inventory(reference, night: night)
        try require(finalReferences == references, "reference inventory changed")
        let pairs = night ? [(0, 3), (1, 2), (0, 1), (3, 2)] : [(0, 1), (1, 2), (0, 2)]
        var equivalent = true
        for (left, right) in pairs {
            if try !compare(arms[left], arms[right], report: report) { equivalent = false }
        }
        if !night {
            for arm in arms {
                let match = try bytesMatch(arm.png("content-memory-page-900-dark"), arm.png("content-memory-page-900-light"))
                report("\(arm.run.label): raw Memory dark/light mismatch \(match ? "FAILED" : "confirmed")")
                if match { equivalent = false }
            }
        }
        for name in arms[0].names.sorted() {
            let result = arms[0].results[name]!
            guard result[7] != "same" else { continue }
            if arms.allSatisfy({ $0.results[name] == result }) {
                report("Shared pre-existing reference result: \(name) \(result[7]) diff_pct=\(result[5])")
            }
        }
        if night {
            for (legacy, candidate) in [(0, 1), (3, 2)] {
                report("Timing for \(arms[legacy].run.label) / \(arms[candidate].run.label)")
                try savings([arms[legacy]], [arms[candidate]], report: report, requireTarget: false)
            }
            report("Pooled timing")
            try savings([arms[0], arms[3]], [arms[1], arms[2]], report: report, requireTarget: true)
        } else {
            report("Focused timing (diagnostic)")
            try savings([arms[1]], [arms[2]], report: report, requireTarget: false)
        }
        try require(equivalent, "independent renders or reference verdicts disagree")
    } catch {
        failure = error
        report("Failed: \(error)")
    }
    if let monitor {
        let (final, events) = monitor.boundary()
        report("Power final: \(final)")
        for event in events {
            report("Power transition at \(seconds(monitor.start.duration(to: event.time))) s: \(event.reason), \(event.power)")
        }
        if failure == nil {
            do { try verifyPower(initial: monitor.initial, final: final, events: events, night: night) }
            catch { failure = error; report("Failed: \(error)") }
        }
    }
    report("Driver wall seconds: \(seconds(started.duration(to: .now)))")
    try (reportLines.joined(separator: "\n\n") + "\n").write(to: reportURL, atomically: true, encoding: .utf8)
    print("Report: \(reportURL.path)")
    if let failure { throw failure }
}

private func selfTest() throws {
    let root = files.temporaryDirectory.appendingPathComponent("snapshot-readiness-check-\(UUID().uuidString)")
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: root) }
    let first = "fixture-a-dark"
    let second = "fixture-b-dark"
    let names: Set<String> = [first, second]
    let refs: Set<String> = [first]
    let patterns = ["fixture-*"]
    let tail = "# only: fixture-*\n# complete 2 states (filtered)\n"
    let startLine = "◇ Test run started.\n"
    let suiteLine = "✔ Suite SnapshotTests passed after 1.000 seconds.\n"
    let finishLog = suiteLine + "✔ Suite SerialTests passed after 1.000 seconds.\n"
        + "✔ Test run with 1 test in 2 suites passed after 1.000 seconds.\n"
    let passedLog = startLine + finishLog
    guard let context = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
          let image = context.makeImage() else { throw CheckError("cannot create fixture image") }
    let data = NSMutableData()
    guard let encoder = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
        throw CheckError("cannot create fixture PNG")
    }
    CGImageDestinationAddImage(encoder, image, nil)
    try require(CGImageDestinationFinalize(encoder), "cannot finalize fixture PNG")
    let png = data as Data
    let changedPNG = png + Data([1])
    let firstChanged = "\(first)\tn/a\t0\t-\t-\t25.0000\t0 px\tCHANGED\t-"
    let firstSame = "\(first)\tn/a\t0\t-\t-\t0.0000\t0 px\tsame\t-"
    let secondNoRef = "\(second)\tn/a\t0\t-\t-\t-\t0 px\tNO-REF\t-"
    let resultTable = "\(resultHeader)\n\(firstChanged)\n\(secondNoRef)\n\(tail)"
    let renderedTable = "\(first)\tok\n\(second)\tok\n\(tail)"
    func write(_ text: String, _ name: String, at out: URL) throws {
        try text.write(to: out.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
    func make(_ mode: Mode, readNS: Int = 1_000_000_000, image: Data? = nil, wall: Double = 10) throws -> Run {
        let label = "\(mode.rawValue)-\(UUID().uuidString)"
        let out = root.appendingPathComponent(label)
        try files.createDirectory(at: out.appendingPathComponent("current"), withIntermediateDirectories: true)
        try png.write(to: out.appendingPathComponent("current/\(first).png"))
        try (image ?? png).write(to: out.appendingPathComponent("current/\(second).png"))
        try png.write(to: out.appendingPathComponent("contact-sheet.png"))
        try write(renderedTable, "rendered.tsv", at: out)
        try write(resultTable, "results.tsv", at: out)
        try write("", "manifest-orphans.txt", at: out)
        try write("render_seconds: 1.0\ncompare_seconds: 1\n", "timing.txt", at: out)
        try write("""
            date: now
            git_commit: b74dbbd-dirty
            macos: test
            xcodebuild_version: test
            swift_version: test
            screen_wh_scale_vx_vy_vw_vh: 100 100 2 0 0 100 100
            reduce_transparency: 0
            increase_contrast: 0
            accent_color: multicolor
            scrollbars: WhenScrolling
            locale: pinned
            process_name: swiftpm-testing-helper
            rule: channel_tolerance=24 max_changed_pixels=0
            filter: only fixture-*

            """, "build-info.txt", at: out)
        let suffix = mode == .candidate ? "2\t80000000\t90000000" : "1\t125000000"
        let trials = mode == .unset ? "" : names.sorted().map {
            "\(trialPrefix)\t\($0)\t\(mode.rawValue)\t\(readNS)\t\(suffix)\n"
        }.joined()
        try write(startLine + trials + finishLog, "swift-test.log", at: out)
        return Run(label: label, mode: mode, output: out, exit: 2, wall: wall)
    }
    func checked(_ run: Run) throws -> Arm {
        try validate(run, filters: patterns, count: 2, expected: names, references: refs)
    }
    func equal(_ a: Arm, _ b: Arm) throws -> Bool {
        try compare(a, b, report: { _ in })
    }
    var checks = 0
    func accept(_ label: String, _ result: Bool) throws {
        try require(result, "self-test failed: \(label)")
        checks += 1
        print("PASS \(label)")
    }
    func reject(_ label: String, reason: String, _ check: () throws -> Void) throws {
        do { try check() }
        catch {
            try accept(label, String(describing: error).contains(reason))
            return
        }
        throw CheckError("self-test unexpectedly accepted \(label)")
    }
    func invalid(_ label: String, file: String, reason: String, replace: (String) -> String) throws {
        let run = try make(.candidate, readNS: 200_000_000)
        try write(replace(read(run.output, file)), file, at: run.output)
        try reject(label, reason: reason) { _ = try checked(run) }
    }
    func trialFields(_ reports: [String]) -> [String] {
        reports.flatMap { $0.components(separatedBy: ", ") }.filter { field in
            let key = field.prefix { $0 != "=" }
            return key.hasSuffix("readiness_s") || key.hasSuffix("capture_s") || key == "timing"
        }
    }
    func matchesTiming(_ reports: [String], _ expected: [String: Double]) -> Bool {
        var actual: [String: Double] = [:]
        for field in trialFields(reports) {
            let pair = field.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, let value = Double(pair[1]),
                  actual.updateValue(value, forKey: String(pair[0])) == nil else { return false }
        }
        return actual == expected
    }

    let unset = try checked(make(.unset))
    let legacy1 = try checked(make(.legacy))
    let legacy2 = try checked(make(.legacy))
    let candidate = try checked(make(.candidate, readNS: 200_000_000, wall: 5))
    let driftCandidate1 = try checked(make(.candidate, readNS: 200_000_000, image: changedPNG))
    let driftCandidate2 = try checked(make(.candidate, readNS: 200_000_000, image: changedPNG))
    let driftLegacy = try checked(make(.legacy, image: changedPNG))
    let producerRow = "SNAPSHOT-READINESS\tfixture-legacy-ok\tlegacy\t1234567890\t1\t250000007\n"
    let producerTrials = try testLog(startLine + producerRow + finishLog, mode: .legacy, names: ["fixture-legacy-ok"])
    let producerTrial = producerTrials["fixture-legacy-ok"]
    let legacyTrialsMatch = [legacy1, legacy2].allSatisfy { arm in
        names.allSatisfy { name in
            arm.trials[name]?.readiness == 1_000_000_000 && arm.trials[name]?.captureTimes == [125_000_000]
        }
    }
    let candidateTrialsMatch = names.allSatisfy { candidate.trials[$0]?.captureTimes == [80_000_000, 90_000_000] }
    try accept("legacy and candidate trial values, including the legacy producer row",
               legacyTrialsMatch && candidateTrialsMatch && producerTrial?.readiness == 1_234_567_890
                   && producerTrial?.captureTimes == [250_000_007])
    let legacyTiming = ["legacy_readiness_s": 2.0, "legacy_capture_s": 0.25]
    let candidateTiming = ["candidate_readiness_s": 0.4, "candidate_capture_s": 0.34]
    try accept("arm timing values and engine labels",
               matchesTiming([armTiming(legacy1)], legacyTiming)
                   && matchesTiming([armTiming(candidate)], candidateTiming)
                   && armTiming(unset) == "timing=unset")
    try accept("complete arms with shared CHANGED and NO-REF", equal(unset, legacy1) && equal(legacy1, candidate))
    try accept("one-byte mismatch with identical comparator rows",
               candidate.results == driftCandidate1.results && !equal(candidate, driftCandidate1))
    try accept("stable modes with different bytes",
               equal(legacy1, legacy2) && equal(driftCandidate1, driftCandidate2) && !equal(legacy1, driftCandidate1))
    try accept("legacy drift", !equal(legacy1, driftLegacy))
    try invalid("missing unreferenced state", file: "rendered.tsv", reason: "wrong inventory") {
        $0.replacingOccurrences(of: second, with: "fixture-extra-dark")
    }
    try invalid("duplicate name", file: "rendered.tsv", reason: "duplicate name") {
        $0.replacingOccurrences(of: second, with: first)
    }
    try invalid("truncated rendered trailer", file: "rendered.tsv", reason: "truncated file") { String($0.dropLast()) }
    try invalid("truncated results trailer", file: "results.tsv", reason: "truncated file") { String($0.dropLast()) }
    try invalid("wrong filters", file: "results.tsv", reason: "wrong row count, filter or complete trailer") {
        $0.replacingOccurrences(of: "fixture-*", with: "other-*")
    }
    let verdictRun = try make(.candidate)
    try write(resultTable.replacingOccurrences(of: firstChanged, with: firstSame), "results.tsv", at: verdictRun.output)
    try accept("changed verdict at equal bytes", !equal(candidate, checked(verdictRun)))
    try invalid("missing timing.txt value", file: "timing.txt", reason: "missing or invalid") { _ in "render_seconds: 1.0\n" }
    try invalid("missing trial timing", file: "swift-test.log", reason: "missing trial timings") { _ in passedLog }
    try invalid("wrong trial mode", file: "swift-test.log", reason: "invalid candidate timing") {
        $0.replacingOccurrences(of: "\tcandidate\t", with: "\tlegacy\t")
    }
    try invalid("wrong candidate sample count", file: "swift-test.log", reason: "invalid candidate timing") {
        $0.replacingOccurrences(of: "\t2\t80000000\t90000000", with: "\t1")
    }
    let legacyLog = try read(legacy1.run.output, "swift-test.log")
    let legacyRow = "\(trialPrefix)\t\(first)\tlegacy\t1000000000\t"
    let legacyTimingError = "invalid legacy timing or sample count"
    let legacyCaptureError = "invalid capture duration for \(first)"
    for (label, suffix, reason) in [
        ("five-field legacy row", "1", legacyTimingError),
        ("seven-field legacy row", "1\t125000000\t1", legacyTimingError),
        ("wrong legacy sample count", "2\t125000000", legacyTimingError),
        ("empty legacy capture duration", "1\t", legacyCaptureError),
        ("negative legacy capture duration", "1\t-1", legacyCaptureError),
        ("fractional legacy capture duration", "1\t1.5", legacyCaptureError),
        ("overflowing legacy capture duration", "1\t9223372036854775808", legacyCaptureError)
    ] {
        let log = legacyLog.replacingOccurrences(of: legacyRow + "1\t125000000\n", with: legacyRow + suffix + "\n")
        try reject(label, reason: reason) { _ = try testLog(log, mode: .legacy, names: names) }
    }
    try invalid("failed Swift test behind exit 2", file: "swift-test.log", reason: "unsuccessful Swift Testing completion") {
        $0.replacingOccurrences(of: suiteLine, with: "✘ Test contentStates() recorded an issue\n" + suiteLine)
    }
    try invalid("truncated SnapshotTests success", file: "swift-test.log", reason: "unsuccessful Swift Testing completion") {
        $0.replacingOccurrences(of: suiteLine, with: "✔ Suite SnapshotTests passed after \n")
    }
    try invalid("truncated terminal success", file: "swift-test.log", reason: "unsuccessful Swift Testing completion") {
        $0.replacingOccurrences(of: "1 test in 2 suites passed after 1.000 seconds.", with: "1 test in 2 suites passed after ")
    }
    try invalid("malformed Swift Testing start", file: "swift-test.log", reason: "unsuccessful Swift Testing completion") {
        $0.replacingOccurrences(of: startLine, with: "◇ Test run started. extra text\n")
    }
    try invalid("reordered Swift Testing start and suite", file: "swift-test.log", reason: "unsuccessful Swift Testing completion") {
        $0.replacingOccurrences(of: suiteLine, with: "").replacingOccurrences(of: startLine, with: suiteLine + startLine)
    }
    try invalid("trailing Swift Testing output", file: "swift-test.log", reason: "unsuccessful Swift Testing completion") {
        $0 + "late console output\n"
    }
    let inputRoot = root.appendingPathComponent("inputs")
    let referencePath = "Tests/Snapshots/\(first).png"
    let sourcePath = "Sources/Moonport.swift"
    let dirtySource = Data("// Existing uncommitted change\n".utf8)
    let inputFiles = [sourcePath: dirtySource, referencePath: png, "Tests/Snapshots/manifest.txt": Data(),
                      "Tests/MoonportTests.swift": Data(), "Package.swift": Data(),
                      "tools/visual/SnapshotReadinessCheck.swift": Data(), "tools/visual/snapshots.sh": Data(),
                      "tools/visual/vbtool.swift": Data(), "tools/keep-latest.sh": Data()]
    for (path, contents) in inputFiles {
        let url = inputRoot.appendingPathComponent(path)
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url)
    }
    let inputs = try inputFingerprint(inputRoot)
    let refURL = inputRoot.appendingPathComponent(referencePath)
    try changedPNG.write(to: refURL)
    try reject("same-name reference byte change", reason: "snapshot inputs changed: \(referencePath)") {
        try verifyInputFingerprint(inputRoot, matches: inputs, at: "self-test")
    }
    try png.write(to: refURL)
    try (dirtySource + Data("// Further change\n".utf8)).write(to: inputRoot.appendingPathComponent(sourcePath))
    try reject("source change in an already dirty checkout", reason: "snapshot inputs changed: \(sourcePath)") {
        try verifyInputFingerprint(inputRoot, matches: inputs, at: "self-test")
    }
    let ac = Power(source: "AC Power", low: false)
    let battery = Power(source: "Battery Power", low: false)
    try reject("power transition returning to initial source", reason: "transitioned") {
        try verifyPower(initial: ac, final: ac,
                        events: [PowerEvent(time: .now, power: battery, reason: "observed")], night: true)
    }
    let slow = try checked(make(.candidate, readNS: 400_000_000, wall: 5))
    try reject("false readiness savings claim", reason: "75%") {
        try savings([legacy1], [slow], report: { _ in }, requireTarget: true)
    }
    var matchedTiming: [String] = []
    try savings([legacy1], [candidate], report: { matchedTiming.append($0) }, requireTarget: true)
    try accept("matched timing values and engine labels", matchesTiming(matchedTiming, [
        "legacy_readiness_s": 2, "legacy_capture_s": 0.25,
        "candidate_readiness_s": 0.4, "candidate_capture_s": 0.34
    ]))
    let candidate2 = try checked(make(.candidate, readNS: 200_000_000, wall: 5))
    var pooledTiming: [String] = []
    try savings([legacy1, legacy2], [candidate, candidate2], report: { pooledTiming.append($0) }, requireTarget: true)
    try accept("pooled timing values and engine labels", matchesTiming(pooledTiming, [
        "legacy_readiness_s": 4, "legacy_capture_s": 0.5,
        "candidate_readiness_s": 0.8, "candidate_capture_s": 0.68
    ]))
    print("Snapshot readiness driver self-test: \(checks) checks passed")
}

do {
    switch Array(CommandLine.arguments.dropFirst()) {
    case ["--self-test"]: try selfTest()
    case ["--live-canary"]: try liveCanary()
    case ["--focused"]: try experiment(night: false)
    case ["--night"]: try experiment(night: true)
    default: throw CheckError("usage: swift tools/visual/SnapshotReadinessCheck.swift --self-test|--live-canary|--focused|--night")
    }
} catch {
    FileHandle.standardError.write(Data("Snapshot readiness check failed: \(error)\n".utf8))
    exit(1)
}
