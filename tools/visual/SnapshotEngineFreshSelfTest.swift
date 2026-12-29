import CoreGraphics
import CryptoKit
import Darwin
import Foundation

enum SnapshotEngineFreshSelfTest {
    typealias Object = [String: Any]

    static let resultHeader = "state\talpha\thole_px\tbbox_pt\tregions\tdiff_pct\tthreshold\tverdict\ttext\n"
    static let process = "SNAPSHOT-ENV: process=swiftpm-testing-helper effective AppleLocale=en_US app-domain AppleLocale=unset"
    static let locale = #"SNAPSHOT-ENV: current=en_US autoupdating=en_US languages=["en-US"] time=3:00 AM date=01.01.1970 firstWeekday=1 decimal=. grouping=,"#
    static let pin = "SNAPSHOT-ENV: language choice was en, pinned to en"
    static let restore = "SNAPSHOT-ENV: language choice restored to en"
    static let indexFiles = ["plan.tsv", "context.tsv", "source.tsv", "references.tsv", "environment.tsv", "receipts.tsv"]
    static let artifacts = ["swift-test.log", "rendered.tsv", "", "results.tsv", "timing.txt"]
    static let stopReason = "snapshot readiness comparing samples at 171360833 ns: captures differ (last difference: guarded PNG bytes differ)"

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func fileBytes(_ path: String) throws -> Data { try Data(contentsOf: URL(fileURLWithPath: path)) }

    static func write(_ data: Data, _ path: String) throws { try data.write(to: URL(fileURLWithPath: path)) }

    static func dir(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
    }

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw FreshError("FV1: \(message)") }
    }

    static func get<T>(_ value: Any?, _ name: String) throws -> T {
        guard let value = value as? T else { throw FreshError("FV1: missing or invalid JSON field \(name)") }
        return value
    }

    static func stdout(_ text: String, _ output: FileHandle) throws {
        try output.write(contentsOf: Data((text + "\n").utf8))
    }

    static func beforeTrial() -> String {
        """
        ◇ Test run started.
        ↳ Testing Library Version: 2403
        ↳ Target Platform: arm64e-apple-macos14.0
        ◇ Suite SerialTests started.
        ◇ Suite IPhoneTileMenuGlyphSnapshotTests started.
        ◇ Suite IPhoneTileMenuLayoutTests started.
        ◇ Test inkIsCentredAndSized() started.
        ◇ Suite SnapshotTests started.
        ◇ Test panelAnchorAtRest() started.
        ◇ Test panelAnchorLiftedFollowsTilePose() started.
        ◇ Test contentStates() started.
        ✔ Test panelAnchorAtRest() passed after 0.001 seconds.
        ✔ Test panelAnchorLiftedFollowsTilePose() passed after 0.001 seconds.
        ✔ Suite IPhoneTileMenuLayoutTests passed after 0.001 seconds.
        ✔ Test inkIsCentredAndSized() passed after 0.079 seconds.
        ✔ Suite IPhoneTileMenuGlyphSnapshotTests passed after 0.079 seconds.
        \(process)
        \(locale)
        \(pin)

        """
    }

    static let guards = """
    ◇ Test scrollerStyleIsOverlay() started.
    ✔ Test scrollerStyleIsOverlay() passed after 0.001 seconds.
    ◇ Test formattingLocaleIsEnUS() started.
    ✔ Test formattingLocaleIsEnUS() passed after 0.001 seconds.
    ◇ Test captureOfMissingWindowThrows() started.
    ✔ Test captureOfMissingWindowThrows() passed after 0.027 seconds.
    ◇ Test flatImageCountsAsBlank() started.
    ✔ Test flatImageCountsAsBlank() passed after 0.001 seconds.

    """

    static func trial(_ state: String) -> String {
        "SNAPSHOT-READINESS\t\(state)\tcandidate\t173548792\t2\t209217250\t180701541\n"
    }

    static func successLog(_ state: String) -> Data {
        Data((beforeTrial() + trial(state) + restore + "\n✔ Test contentStates() passed after 0.759 seconds.\n" + guards
            + """
            ✔ Suite SnapshotTests passed after 0.788 seconds.
            ✔ Suite SerialTests passed after 0.788 seconds.
            ✔ Test run with 8 tests in 4 suites passed after 0.788 seconds.

            """).utf8)
    }

    static func stoppedLog(_ state: String) -> Data {
        Data((beforeTrial()
            + """
            ✘ Test contentStates() recorded an issue at SnapshotSupport.swift:297:29: Issue recorded
            ↳ \(state): snapshot failed, run stopped: \(stopReason)
            \(restore)
            ✘ Test contentStates() recorded an issue: Caught error: snapshot run stopped at \(state): \(stopReason); rendered.tsv not written
            ✘ Test contentStates() failed after 2.595 seconds with 2 issues.

            """
            + guards
            + """
            ✘ Suite SnapshotTests failed after 2.620 seconds with 2 issues.
            ✘ Suite SerialTests failed after 2.620 seconds with 2 issues.
            ✘ Test run with 8 tests in 4 suites failed after 2.621 seconds with 2 issues.

            """).utf8)
    }

    // Independently construct a PNG with an uncompressed zlib payload in top-to-bottom scanline order.
    static func uint32(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24), UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 8),
         UInt8(truncatingIfNeeded: value)]
    }

    static func chunk(_ name: String, _ bytes: [UInt8]) -> [UInt8] {
        let body = Array(name.utf8) + bytes
        var crc = UInt32.max
        for byte in body {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ ((crc & 1) == 1 ? 0xedb88320 : 0) }
        }
        return uint32(UInt32(bytes.count)) + body + uint32(~crc)
    }

    static func zlib(_ bytes: [UInt8]) -> [UInt8] {
        let count = UInt16(bytes.count)
        let complement = ~count
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in bytes {
            a = (a + UInt32(byte)) % 65521
            b = (b + a) % 65521
        }
        let header: [UInt8] = [0x78, 1, 1, UInt8(truncatingIfNeeded: count), UInt8(count >> 8),
                               UInt8(truncatingIfNeeded: complement), UInt8(complement >> 8)]
        return header + bytes + uint32((b << 16) | a)
    }

    static func png(_ seed: UInt8, width: Int = 4, changePixel: Bool = false,
                    extra: [UInt8] = []) -> Data {
        var scanlines: [UInt8] = []
        for y in 0..<4 {
            scanlines.append(0)
            for x in 0..<width {
                let red = changePixel && (x, y) == (2, 1) ? seed + 80 : seed
                scanlines.append(contentsOf: [red, 50, 90, 255])
            }
        }
        var bytes: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
        bytes += chunk("IHDR", uint32(UInt32(width)) + uint32(4) + [8, 6, 0, 0, 0])
        bytes += extra
        bytes += chunk("IDAT", zlib(scanlines))
        bytes += chunk("IEND", [])
        return Data(bytes)
    }

    struct Observation: Equatable {
        let ordinal: Int
        let receipt: String
        let files: [String: FileObservation]
    }

    struct FileObservation: Equatable {
        let device: Int32
        let inode: UInt64
        let bytes: Int64
        let digest: String
    }

    struct Witness {
        let first: [Observation]
        let individual: [String]
        let closed: String

        init(root: String, occurrences: [Observation]) throws {
            var seen = Set<Int>()
            // Occurrences are in observed order, with eligible earlier failures already included.
            first = occurrences.filter { seen.insert($0.ordinal).inserted }.sorted { $0.ordinal < $1.ordinal }
            let input = try indexFiles.map { try fileBytes(root + "/" + $0) }
            individual = input.map(digest)
            closed = digest(input.reduce(into: Data()) { $0.append($1) })
        }

        func discrepancies(root: String) throws -> Set<String> {
            let input = try indexFiles.map { try fileBytes(root + "/" + $0) }
            let actual = try String(decoding: input[5], as: UTF8.self).split(separator: "\n").map {
                try observe(String($0))
            }
            var failures = Set<String>()
            if input.map(digest) != individual { failures.insert("index-digests") }
            if digest(input.reduce(into: Data()) { $0.append($1) }) != closed { failures.insert("closed-digest") }
            if actual.map(\.ordinal) != first.map(\.ordinal) { failures.insert("reservation-order") }
            for (expected, found) in zip(first, actual) {
                let old = expected.receipt.split(separator: "\t")
                let new = found.receipt.split(separator: "\t")
                if old[0...3] != new[0...3] || old[10...13] != new[10...13] { failures.insert("reservation") }
                if old[4...9] != new[4...9] { failures.insert("context") }
                if old[14...17] != new[14...17] { failures.insert("execution") }
                if old[18...22] != new[18...22] || expected.files != found.files { failures.insert("artifact-observation") }
            }
            return failures
        }
    }

    static func observe(_ receipt: String) throws -> Observation {
        let fields = receipt.split(separator: "\t").map(String.init)
        let ordinal = Int(fields[0])!
        var files: [String: FileObservation] = [:]
        for name in ["swift-test.log", "rendered.tsv", "current/\(fields[2]).png", "results.tsv", "timing.txt"] {
            let path = fields[12] + "/" + name
            var details = stat()
            if lstat(path, &details) == 0 {
                files[name] = FileObservation(device: details.st_dev, inode: details.st_ino, bytes: details.st_size,
                                              digest: try digest(fileBytes(path)))
            } else if errno != ENOENT {
                throw FreshError("FV1: independent observation failed at \(path)")
            }
        }
        return Observation(ordinal: ordinal, receipt: receipt, files: files)
    }

    final class Cohort {
        let workspace: String
        let root: String
        let plan: [[String]]
        let familySizes = ["battery": 20, "phone": 21, "soc": 19, "history": 6]
        var receipts: [[String]] = []
        var context: [String] = []
        var baseline: [[String]] = []
        var baseEnvironment = Data()
        var baseContext: [String] = []

        init(_ workspace: String, plan bytes: Data) throws {
            self.workspace = workspace
            root = workspace + "/cohort"
            try dir(root)
            plan = String(decoding: bytes, as: UTF8.self).split(separator: "\n").map { $0.split(separator: "\t").map(String.init) }
            try check(bytes.last == 10 && plan.count == 132 && plan.allSatisfy { $0.count == 4 }, "exact plan shape")
            var found: [String: Int] = [:]
            var states = Set<String>()
            for i in stride(from: 0, to: plan.count, by: 2) {
                try check(plan[i][0] == String(i + 1) && plan[i + 1][0] == String(i + 2)
                          && plan[i][1...2] == plan[i + 1][1...2] && plan[i][3] == "A" && plan[i + 1][3] == "B"
                          && states.insert(plan[i][2]).inserted, "ordered distinct states, A then B")
                found[plan[i][1], default: 0] += 1
            }
            try check(found == familySizes, "fixed family sizes")
            let hash = digest(Data("synthetic inventory".utf8))
            let source = Data(["Package.swift", "Sources/Dummy.swift", "Tests/Dummy.swift", "tools/visual/vbtool.swift"]
                .map { "\(hash)\t\($0)\n" }.joined().utf8)
            let refs = plan.indices.filter { $0.isMultiple(of: 2) && ($0 / 2) % 4 != 3 }
                .map { "Tests/Snapshots/\(plan[$0][2]).png" } + ["Tests/Snapshots/manifest.txt"]
            let reference = Data(refs.sorted().map { "\(hash)\t\($0)\n" }.joined().utf8)
            let args = [
                "-AppleLocale", "en_US", "-AppleLanguages", "(en-US)", "-AppleICUDateFormatStrings", "{ 1 = \"dd.MM.y\"; }",
                "-AppleICUTimeFormatStrings", "{ }", "-AppleICUForce24HourTime", "NO", "-AppleICUForce12HourTime", "NO",
                "-AppleFirstWeekday", "{ }", "-AppleMinDaysInFirstWeek", "{ }", "-AppleICUNumberSymbols", "{ }"
            ].map { $0.utf8.map { String(format: "%02x", $0) }.joined() }.joined(separator: ",")
            baseEnvironment = Data("""
            host	synthetic-host
            account	disposable-synthetic
            macos	synthetic-macos
            xcode	synthetic-xcode
            swift	synthetic-swift
            helper	/synthetic/toolchain/libexec/swift/pm/swiftpm-testing-helper
            helperSHA	\(hash)
            process	swiftpm-testing-helper
            screen	1440 900 2 0 0 1440 900
            reduceTransparency	0
            increaseContrast	0
            accent	multicolor
            scrollbars	unset
            localeGlobal	unset
            dateFormatGlobal	unset
            frameworks	/synthetic/Developer/Library/Frameworks:/synthetic/Developer/Library/PrivateFrameworks
            libraries	/synthetic/Developer/usr/lib
            pins	\(args)
            mode	candidate
            live	0
            rule	channel_tolerance=24 max_changed_pixels=0
            processLine	\(process)
            localeLine	\(locale)
            pinLine	\(pin)
            restoreLine	\(restore)

            """.utf8)
            context = [UUID().uuidString, digest(source), digest(Data("bundle".utf8)), digest(Data("comparator".utf8)),
                       digest(reference), digest(baseEnvironment)]
            baseContext = context
            for (name, data) in [("plan.tsv", bytes), ("source.tsv", source), ("references.tsv", reference),
                                 ("environment.tsv", baseEnvironment)] { try write(data, root + "/" + name) }
            try saveContext()
            for i in plan.indices {
                let out = root + "/out-\(i + 1)"
                let home = root + "/home-\(i + 1)"
                try dir(out)
                try dir(home)
                try dir(out + "/current")
                let contents = originals(i)
                receipts.append(plan[i] + context + [UUID().uuidString, String(1001 + i), out, home, "0", "0", "0",
                                                      (i / 2) % 4 == 3 ? "0" : "1"] + contents.map(digest))
                for (j, data) in contents.enumerated() { try write(data, path(i, j)) }
            }
            baseline = receipts
            try save()
        }

        func saveContext() throws { try write(Data((context.joined(separator: "\t") + "\n").utf8), root + "/context.tsv") }

        func save(excluding: Set<Int> = [], extras: [[String]] = []) throws {
            let rows = receipts.enumerated().filter { !excluding.contains($0.offset) }.map(\.element) + extras
            try write(Data(rows.map { $0.joined(separator: "\t") + "\n" }.joined().utf8), root + "/receipts.tsv")
        }

        func path(_ i: Int, _ artifact: Int) -> String {
            let name = artifact == 2 ? "current/\(plan[i][2]).png" : artifacts[artifact]
            return receipts[i][12] + "/" + name
        }

        func result(_ i: Int, percentage: String? = nil) -> Data {
            let state = plan[i][2]
            let verdicts = ["same", "CHANGED", "SIZE-CHANGED", "NO-REF"]
            let percentages = ["0.0000", "1.2500", "100.0000", "-"]
            let kind = (i / 2) % 4
            let row = "\(state)\tn/a\t0\t-\t-\t\(percentage ?? percentages[kind])\t0 px\t\(verdicts[kind])\t-\n"
            return Data((resultHeader + row + "# only: \(state)\n# complete 1 states (filtered)\n").utf8)
        }

        func originals(_ i: Int) -> [Data] {
            let state = plan[i][2]
            return [successLog(state), Data("\(state)\tok\n# only: \(state)\n# complete 1 states (filtered)\n".utf8),
                    png(UInt8(i / 2)), result(i), Data("render_seconds: 0.4\n".utf8)]
        }

        func rewrite(_ i: Int, _ artifact: Int, _ bytes: Data?, bind: Bool = true) throws {
            let path = path(i, artifact)
            if let bytes { try write(bytes, path) }
            else if FileManager.default.fileExists(atPath: path) { try FileManager.default.removeItem(atPath: path) }
            if bind { receipts[i][18 + artifact] = bytes.map(digest) ?? "-" }
        }

        func replace(_ i: Int, _ artifact: Int, _ old: String, _ new: String) throws {
            let value = try String(decoding: fileBytes(path(i, artifact)), as: UTF8.self)
            try check(value.contains(old), "fixture mutation target \(old)")
            try rewrite(i, artifact, Data(value.replacingOccurrences(of: old, with: new).utf8))
        }

        func stop(_ i: Int, diagnosticState: String? = nil) throws {
            for artifact in 1..<5 { try rewrite(i, artifact, nil) }
            try FileManager.default.removeItem(atPath: receipts[i][12] + "/current")
            try rewrite(i, 0, stoppedLog(diagnosticState ?? plan[i][2]))
            receipts[i][15] = "1"
            receipts[i][16] = "-"
        }

        func withoutChild(_ i: Int, guardStatus: String, childStatus: String) throws {
            for artifact in 0..<5 { try rewrite(i, artifact, nil) }
            try FileManager.default.removeItem(atPath: receipts[i][12] + "/current")
            receipts[i][11] = "-"
            receipts[i][14] = guardStatus
            receipts[i][15] = childStatus
            receipts[i][16] = "-"
        }

        func reset(_ slots: [Int]) throws {
            context = baseContext
            try saveContext()
            try write(baseEnvironment, root + "/environment.tsv")
            receipts = baseline
            for i in slots {
                let out = receipts[i][12]
                let home = receipts[i][13]
                for path in [out, home] {
                    try FileManager.default.removeItem(atPath: path)
                    try dir(path)
                }
                try dir(out + "/current")
                for (j, data) in originals(i).enumerated() { try write(data, path(i, j)) }
            }
            try save()
        }

        func observations() throws -> [Observation] { try receipts.map { try observe($0.joined(separator: "\t")) } }
    }

    struct Run {
        let status: Int32
        let bytes: Data
        let diagnostics: String

        func report() throws -> Object {
            try get(JSONSerialization.jsonObject(with: bytes), "report")
        }

        func pair(_ i: Int) throws -> Object {
            let states: [Object] = try get(report()["states"], "states")
            try check(states.count == 66, "66 planned state records")
            return states[i / 2]
        }

        func side(_ i: Int) throws -> Object {
            let slots: [Object] = try get(pair(i)["slots"], "slots")
            try check(slots.count == 2 && slots[i % 2]["ordinal"] as? Int == i + 1
                      && slots[i % 2]["side"] as? String == (i % 2 == 0 ? "A" : "B"), "planned side and ordinal \(i + 1)")
            return slots[i % 2]
        }

        func expect(_ code: Int32, _ outcome: String, _ i: Int, cause: String? = nil) throws {
            let pair = try pair(i)
            let side = try side(i)
            let inputs: [Object] = try get(report()["inputErrors"], "inputErrors")
            try check(status == code && pair["outcome"] as? String == outcome,
                      "exit \(status), expected \(code) and \(outcome) for ordinal \(i + 1); "
                      + "\(side["firstError"] ?? ""), \(side["additionalIssues"] ?? ""), index errors \(inputs)")
            if let cause {
                let first: Object = try get(side["firstError"], "firstError")
                let extras: [Object] = try get(side["additionalIssues"], "additionalIssues")
                try check(([first] + extras).contains { ($0["cause"] as? String)?.contains(cause) == true
                          && ($0["location"] as? String)?.isEmpty == false },
                          "missing evidence and cause \(cause) for ordinal \(i + 1); \([first] + extras)")
            }
        }
    }

    final class Harness {
        let workspace: String
        let output: FileHandle
        let commands: FileHandle
        let errors: FileHandle
        let outputPath: String
        let errorPath: String
        var cases = 0

        init(_ workspace: String, output: FileHandle) throws {
            self.workspace = workspace
            self.output = output
            outputPath = workspace + "/command-output"
            errorPath = workspace + "/command-errors"
            try write(Data(), outputPath)
            try write(Data(), errorPath)
            commands = try FileHandle(forWritingTo: URL(fileURLWithPath: outputPath))
            errors = try FileHandle(forWritingTo: URL(fileURLWithPath: errorPath))
        }

        deinit {
            try? commands.close()
            try? errors.close()
        }

        func command(_ args: [String], target: FileHandle? = nil, env: [String: String] = [:]) throws -> Run {
            for file in [commands, errors] {
                try file.truncate(atOffset: 0)
                try file.seek(toOffset: 0)
            }
            let status = SnapshotEngineFresh.run(args, environment: env, output: target ?? commands, diagnostics: errors)
            return Run(status: status, bytes: try fileBytes(outputPath),
                       diagnostics: try String(decoding: fileBytes(errorPath), as: UTF8.self))
        }

        func replay(_ cohort: Cohort, _ args: [String] = []) throws -> Run {
            try command(["--verify", cohort.root] + args)
        }

        func test(_ name: String, _ test: () throws -> Void) throws {
            do {
                try test()
                cases += 1
                try stdout("FV1 \(name) PASS", output)
            } catch {
                throw FreshError("FV1 \(name): \(error)")
            }
        }
    }

    static func run(_ path: String, output: FileHandle) throws {
        let workspace = path + "/synthetic-" + UUID().uuidString
        try dir(workspace)
        defer { try? FileManager.default.removeItem(atPath: workspace) }
        let harness = try Harness(workspace, output: output)
        let plan = try harness.command(["--plan"])
        try check(plan.status == 0 && plan.bytes == (try? fileBytes(path + "/plan.tsv")), "emitted and saved plan agree")
        let cohort = try Cohort(workspace, plan: plan.bytes)
        let a = 0, b = 1
        let changedA = 2, changedB = 3
        let another = 4
        let metadata = chunk("tEXt", Array("Note\0synthetic".utf8))
        let original = try Witness(root: cohort.root, occurrences: cohort.observations())

        func failing(_ name: String, _ i: Int = 0, touched: [Int] = [], _ cause: String,
                     _ edit: () throws -> Void) throws {
            try harness.test(name) {
                try edit()
                try harness.replay(cohort).expect(2, "invalid", i, cause: cause)
                try cohort.reset(touched)
            }
        }

        try harness.test("132 distinct reservations and 66 equal pairs, second read identical (exit 0 twice)") {
            let first = try harness.replay(cohort)
            let second = try harness.replay(cohort)
            try first.expect(0, "equal", a)
            try check(second.status == 0 && first.bytes == second.bytes, "repeat read byte equality")
            let differences = try original.discrepancies(root: cohort.root)
            try check(differences.isEmpty, "read-only inputs, identities and closed digest")
            let report = try first.report()
            let states: [Object] = try get(report["states"], "states")
            var verdicts = Set<String>()
            var launches = Set<String>()
            var pids = Set<Int>()
            var outputs = Set<String>()
            var homes = Set<String>()
            var pngDigests = Set<String>()
            for (i, pair) in states.enumerated() {
                try check(pair["state"] as? String == cohort.plan[2 * i][2] && pair["fileEqual"] as? Bool == true
                          && pair["rowEqual"] as? Bool == true && pair["outcome"] as? String == "equal",
                          "exact state position and both comparisons")
                let slots: [Object] = try get(pair["slots"], "slots")
                for side in slots {
                    verdicts.insert(try get(side["referenceVerdict"], "referenceVerdict"))
                    launches.insert(try get(side["launch"], "launch"))
                    pids.insert(try get(side["pid"], "pid"))
                    outputs.insert(try get(side["out"], "out"))
                    homes.insert(try get(side["home"], "home"))
                    try check(side["sampleCount"] as? Int == 2, "validated readiness sample count")
                }
                let artifacts: Object = try get(slots[0]["artifacts"], "artifacts")
                let image: Object = try get(artifacts["png"], "PNG")
                pngDigests.insert(try get(image["sha256"], "PNG digest"))
            }
            try check(launches.count == 132 && pids.count == 132 && outputs.count == 132 && homes.count == 132
                      && pngDigests.count == 66 && verdicts == ["same", "CHANGED", "SIZE-CHANGED", "NO-REF"],
                      "all original reservations and reference verdicts, distinct state images")
            try counts(try get(report["overall"], "overall"), pairs: 66)
            let families: [String: Object] = try get(report["families"], "families")
            for (family, total) in cohort.familySizes { try counts(try get(families[family], family), pairs: total) }
        }

        try failing("missing A (exit 2)", a, "missing receipt") { try cohort.save(excluding: [a]) }
        try failing("missing B (exit 2)", b, "missing receipt") { try cohort.save(excluding: [b]) }
        try failing("third slot (exit 2)", a, "duplicate or third") {
            var row = cohort.receipts[a]
            row[3] = "C"
            try cohort.save(extras: [row])
        }
        try failing("duplicate receipt (exit 2)", a, "duplicate") { try cohort.save(extras: [cohort.receipts[a]]) }
        try harness.test("duplicate or malformed planned receipt cannot supply a sibling reservation (exit 2 each)") {
            var duplicate = cohort.receipts[a]
            duplicate[12] = cohort.receipts[b][12]
            try cohort.save(extras: [duplicate])
            let repeated = try harness.replay(cohort)
            try repeated.expect(2, "invalid", a, cause: "duplicate")
            try repeated.expect(2, "invalid", b, cause: "overlapping reserved path")
            let pair = try repeated.pair(a)
            try check(pair["fileEqual"] is NSNull && pair["rowEqual"] is NSNull, "ambiguous siblings are never compared")
            cohort.receipts[a][10] = cohort.receipts[b][10]
            cohort.receipts[a][17] = ""
            try cohort.save()
            let malformed = try harness.replay(cohort)
            try malformed.expect(2, "invalid", a, cause: "malformed receipt")
            try malformed.expect(2, "invalid", b, cause: "repeated launch")
            try cohort.reset([])
        }
        try harness.test("extra receipt and truncated index retain earlier slots (exit 2)") {
            var row = cohort.receipts[a]
            row[0] = "133"
            try cohort.save(extras: [row])
            let extra = try harness.replay(cohort)
            try extra.expect(2, "equal", a)
            let errors: [Object] = try get(extra.report()["inputErrors"], "inputErrors")
            try check(errors.contains { ($0["cause"] as? String)?.contains("extra") == true }, "extra row error")
            try cohort.save()
            let receipts = try fileBytes(cohort.root + "/receipts.tsv")
            try write(Data(receipts.dropLast(4)), cohort.root + "/receipts.tsv")
            let truncated = try harness.replay(cohort)
            try truncated.expect(2, "equal", a)
            try truncated.expect(2, "invalid", 131, cause: "missing receipt")
            try cohort.reset([])
        }
        try harness.test("wrong fixed plan and empty receipts (exit 2)") {
            try write(Data(plan.bytes.dropLast()), cohort.root + "/plan.tsv")
            try harness.replay(cohort).expect(2, "equal", a)
            try write(plan.bytes, cohort.root + "/plan.tsv")
            try write(Data(), cohort.root + "/receipts.tsv")
            let empty = try harness.replay(cohort)
            try empty.expect(2, "invalid", a, cause: "missing receipt")
            let overall: Object = try get(empty.report()["overall"], "overall")
            let slots: [String: Int] = try get(overall["slots"], "slots")
            try check(slots["planned"] == 132 && slots["invalid"] == 132, "all 132 gaps")
            try cohort.reset([])
        }
        try failing("wrong state in receipt (exit 2)", a, "wrong family, state") {
            cohort.receipts[a][2] = cohort.plan[another][2]
            try cohort.save()
        }
        try failing("wrong state in trial (exit 2)", a, touched: [a], "wrong readiness trial") {
            try cohort.replace(a, 0, trial(cohort.plan[a][2]), trial(cohort.plan[another][2]))
            try cohort.save()
        }
        for (column, label, cause) in [(10, "launch", "repeated launch"), (11, "PID", "repeated helper PID"),
                                       (12, "output path", "overlapping reserved path"), (13, "home path", "overlapping reserved path")] {
            try failing("repeated \(label) (exit 2)", b, cause) {
                cohort.receipts[b][column] = cohort.receipts[a][column]
                try cohort.save()
            }
        }
        try failing("traversal outside approved paths (exit 2)", b, "noncanonical path") {
            cohort.receipts[b][12] = cohort.root + "/../out"
            try cohort.save()
        }
        try harness.test("in-place reuse needs explicit original directory enrollment (exits 2 and 0)") {
            let originalRoot = workspace + "/original"
            try dir(originalRoot)
            let out = originalRoot + "/out"
            let home = originalRoot + "/home"
            try dir(out)
            try dir(home)
            try dir(out + "/current")
            cohort.receipts[b][10] = UUID().uuidString
            cohort.receipts[b][11] = "7001"
            cohort.receipts[b][12] = out
            cohort.receipts[b][13] = home
            for (j, data) in cohort.originals(b).enumerated() { try write(data, cohort.path(b, j)) }
            try cohort.save()
            let original = try observe(cohort.receipts[b].joined(separator: "\t"))
            try harness.replay(cohort).expect(2, "invalid", b, cause: "outside approved roots")
            try harness.replay(cohort, ["--enroll", originalRoot]).expect(0, "equal", b)
            let reread = try observe(cohort.receipts[b].joined(separator: "\t"))
            try check(original == reread, "same in-place identities and bytes after enrollment")
            try cohort.reset([])
        }
        try failing("symlinked output (exit 2)", b, "symlink or unsafe component") {
            let alias = cohort.root + "/alias"
            try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: cohort.receipts[b][12])
            cohort.receipts[b][12] = alias
            try cohort.save()
        }
        try failing("symlinked artifact (exit 2)", b, touched: [b], "ordinary single-link file") {
            let path = cohort.path(b, 2)
            try FileManager.default.removeItem(atPath: path)
            try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: cohort.path(a, 2))
        }
        try failing("hard-linked artifact (exit 2)", b, touched: [b], "ordinary single-link file") {
            try FileManager.default.removeItem(atPath: cohort.path(b, 2))
            try check(link(cohort.path(a, 2), cohort.path(b, 2)) == 0, "create synthetic hard link")
        }
        try failing("changed artifact after receipt (exit 2)", b, touched: [b], "digest absent or changed") {
            try cohort.rewrite(b, 2, png(0, extra: metadata), bind: false)
        }
        try failing("mixed receipt context (exit 2)", b, "receipt context is stale") {
            cohort.receipts[b][5] = digest(Data("other source".utf8))
            try cohort.save()
        }
        try failing("changed pinned argument inventory (exit 2)", a, "receipt context is stale") {
            let text = String(decoding: cohort.baseEnvironment, as: UTF8.self).replacingOccurrences(of: "pins\t", with: "pins\t00,")
            let data = Data(text.utf8)
            try write(data, cohort.root + "/environment.tsv")
            cohort.context[5] = digest(data)
            try cohort.saveContext()
            for i in cohort.receipts.indices { cohort.receipts[i][9] = cohort.context[5] }
            try cohort.save()
        }
        try harness.test("effective pin drift with equal files and rows (exit 2)") {
            try cohort.replace(b, 0, "time=3:00 AM", "time=3:01 AM")
            try cohort.save()
            let replay = try harness.replay(cohort)
            try replay.expect(2, "invalid", b, cause: "effective pins")
            let pair = try replay.pair(b)
            try check(pair["fileEqual"] as? Bool == true && pair["rowEqual"] as? Bool == true, "independent equality retained")
            try cohort.reset([b])
        }
        try failing("skip listed guard (exit 2)", b, touched: [b], "Swift Testing event") {
            try cohort.replace(b, 0, "✔ Test scrollerStyleIsOverlay() passed after 0.001 seconds.",
                               "✘ Test scrollerStyleIsOverlay() skipped.")
            try cohort.save()
        }
        try failing("failed status-0 run (exit 2)", b, touched: [b], "terminal successful") {
            try cohort.replace(b, 0, "✔ Test run with 8 tests in 4 suites passed", "✘ Test run with 8 tests in 4 suites failed")
            try cohort.save()
        }
        try failing("truncated success log (exit 2)", b, touched: [b], "final LF") {
            try cohort.rewrite(b, 0, Data(successLog(cohort.plan[b][2]).dropLast()))
            try cohort.save()
        }
        try failing("repeated test replaces an expected guard at total eight (exit 2)", b, touched: [b], "duplicate") {
            try cohort.replace(b, 0, "scrollerStyleIsOverlay()", "flatImageCountsAsBlank()")
            try cohort.save()
        }
        try failing("trial outside run (exit 2)", b, touched: [b], "start or terminal line") {
            let trial = trial(cohort.plan[b][2])
            try cohort.rewrite(b, 0, Data(trial.utf8) + successLog(cohort.plan[b][2]))
            try cohort.save()
        }
        try failing("trial outside contentStates (exit 2)", b, touched: [b], "outside contentStates") {
            let trial = trial(cohort.plan[b][2])
            try cohort.replace(b, 0, trial, "")
            try cohort.replace(b, 0, "◇ Test contentStates() started.\n", trial + "◇ Test contentStates() started.\n")
            try cohort.save()
        }
        try failing("wrong readiness sample count (exit 2)", b, touched: [b], "sample count") {
            try cohort.replace(b, 0, "\t2\t209217250", "\t1\t209217250")
            try cohort.save()
        }
        try failing("missing render timing (exit 2)", b, touched: [b], "missing artifact") {
            try cohort.rewrite(b, 4, nil)
            try cohort.save()
        }
        for (name, old, new, expected) in [
            ("header", resultHeader, "wrong\n", "bad results.tsv header"),
            ("filter", "# only: \(cohort.plan[b][2])", "# only: wrong", "filter or trailer"),
            ("trailer", "# complete 1 states (filtered)", "# complete 2 states (filtered)", "filter or trailer"),
            ("reference membership", "0.0000\t0 px\tsame", "-\t0 px\tNO-REF", "reference membership")
        ] {
            try failing("bad results \(name) (exit 2)", b, touched: [b], expected) {
                try cohort.replace(b, 3, old, new)
                try cohort.save()
            }
        }
        try failing("receipt claims absent reference (exit 2)", b, "wrong reference membership") {
            cohort.receipts[b][17] = "0"
            try cohort.save()
        }
        try failing("extra PNG (exit 2)", b, touched: [b], "current PNG membership") {
            try write(png(0), cohort.receipts[b][12] + "/current/extra.png")
        }
        try harness.test("live canary without opt-in and failed stdout (exit 2 each)") {
            let live = try harness.command(["--liveCanary", cohort.root])
            try check(live.status == 2 && live.bytes.isEmpty && live.diagnostics.contains("MACDASH_LIVE=1"), "live opt-in")
            let pipe = Pipe()
            try pipe.fileHandleForReading.close()
            defer { try? pipe.fileHandleForWriting.close() }
            let failed = try harness.command(["--verify", cohort.root], target: pipe.fileHandleForWriting)
            try check(failed.status == 2 && failed.bytes.isEmpty && failed.diagnostics.hasPrefix("fresh: "),
                      "failed JSON stdout write produces exit 2")
        }
        try differences(cohort, harness, changedA: changedA, changedB: changedB, metadata: metadata)
        try stops(cohort, harness)
        try witnessCases(cohort, harness)
        try stdout("FV1 PASS \(harness.cases) named cases, 132 planned slots, 66 planned pairs", output)
    }

    static func counts(_ totals: Object, pairs: Int) throws {
        let slotCounts: [String: Int] = try get(totals["slots"], "slots")
        let pairCounts: [String: Int] = try get(totals["pairs"], "pairs")
        try check(slotCounts == ["planned": pairs * 2, "observed": pairs * 2, "spawned": pairs * 2,
                                 "valid": pairs * 2, "childFailed": 0, "invalid": 0], "exact successful slot counts")
        try check(pairCounts == ["planned": pairs, "valid": pairs, "fileEqual": pairs, "rowEqual": pairs,
                                 "equal": pairs, "different": 0, "childFailed": 0, "invalid": 0],
                  "exact successful pair counts")
    }

    static func differences(_ cohort: Cohort, _ harness: Harness, changedA: Int, changedB: Int, metadata: [UInt8]) throws {
        try harness.test("percentage drift alone (exit 1)") {
            try cohort.rewrite(changedB, 3, cohort.result(changedB, percentage: "2.5000"))
            try cohort.save()
            let replay = try harness.replay(cohort)
            try replay.expect(1, "different", changedB)
            let pair = try replay.pair(changedA)
            let rows: [String] = try get(pair["rawRows"], "raw rows")
            try check(pair["fileEqual"] as? Bool == true && pair["rowEqual"] as? Bool == false
                      && pair["differentColumns"] as? [String] == ["diff_pct"] && rows.count == 2
                      && rows[0].contains("\t1.2500\t") && rows[1].contains("\t2.5000\t") && rows.allSatisfy { $0.hasSuffix("\n") },
                      "complete unnormalized rows and percentage column")
            try cohort.reset([changedB])
        }
        try harness.test("file drift, equal decoded pixels, same raw row (exit 1)") {
            try cohort.rewrite(1, 2, png(0, extra: metadata))
            try cohort.save()
            let replay = try harness.replay(cohort)
            try replay.expect(1, "different", 1)
            let pair = try replay.pair(1)
            let diff: Object = try get(pair["pngDifference"], "PNG difference")
            try check(pair["fileEqual"] as? Bool == false && pair["rowEqual"] as? Bool == true
                      && diff["kind"] as? String == "equal-decoded-pixels" && diff["differentPixels"] as? Int == 0
                      && diff["bounds"] is NSNull && diff["profileEqual"] as? Bool == true, "file-only discrepancy")
            try cohort.reset([1])
        }
        try harness.test("combined drift, one pixel at top-left-origin (2,1) (exit 1)") {
            try cohort.rewrite(changedB, 2, png(1, changePixel: true))
            try cohort.rewrite(changedB, 3, cohort.result(changedB, percentage: "2.5000"))
            try cohort.save()
            let replay = try harness.replay(cohort)
            try replay.expect(1, "different", changedB)
            let pair = try replay.pair(changedB)
            let diff: Object = try get(pair["pngDifference"], "PNG difference")
            let bounds: [String: Int] = try get(diff["bounds"], "PNG bounding box")
            try check(pair["fileEqual"] as? Bool == false && pair["rowEqual"] as? Bool == false
                      && diff["kind"] as? String == "pixel-mismatch" && diff["differentPixels"] as? Int == 1
                      && bounds == ["minX": 2, "minY": 1, "maxX": 2, "maxY": 1], "exact top-left-origin pixel diagnostics")
            try cohort.reset([changedB])
        }
        try harness.test("size mismatch before pixel loop (exit 1)") {
            try cohort.rewrite(1, 2, png(0, width: 5))
            try cohort.save()
            let replay = try harness.replay(cohort)
            try replay.expect(1, "different", 1)
            let a = try replay.side(0)
            let b = try replay.side(1)
            let diff: Object = try get(replay.pair(1)["pngDifference"], "PNG difference")
            try check(diff["kind"] as? String == "size-mismatch" && diff["differentPixels"] is NSNull
                      && a["width"] as? Int == 4 && b["width"] as? Int == 5, "actual side dimensions and no pixel comparison")
            try cohort.reset([1])
        }
        try harness.test("declared and embedded color differ from absent profile (exit 1 each)") {
            let space = CGColorSpace(name: CGColorSpace.sRGB)
            guard let icc = space?.copyICCData() as Data? else { throw FreshError("cannot create synthetic sRGB profile") }
            let samples = [("declared", chunk("sRGB", [0])),
                           ("embedded", chunk("iCCP", Array("synthetic\0".utf8) + [0] + zlib(Array(icc))))]
            for (kind, extra) in samples {
                try cohort.rewrite(1, 2, png(0, extra: extra))
                try cohort.save()
                let replay = try harness.replay(cohort)
                try replay.expect(1, "different", 1)
                let diff: Object = try get(replay.pair(1)["pngDifference"], "PNG difference")
                let profiles: [Object] = try get(diff["profiles"], "PNG profiles")
                try check(profiles.map { $0["kind"] as? String } == ["absent", kind]
                          && diff["profileEqual"] as? Bool == false, "independent \(kind) color information: \(profiles)")
            }
            try cohort.reset([1])
        }
        try harness.test("one-byte PNG decode failure keeps raw inequality and row equality (exit 2)") {
            var corrupted = png(0)
            corrupted[0] ^= 1
            try cohort.rewrite(1, 2, corrupted)
            try cohort.save()
            let replay = try harness.replay(cohort)
            try replay.expect(2, "invalid", 1, cause: "undecodable PNG")
            let pair = try replay.pair(1)
            let diff: Object = try get(pair["pngDifference"], "PNG difference")
            try check(pair["fileEqual"] as? Bool == false && pair["rowEqual"] as? Bool == true
                      && diff["kind"] as? String == "invalid-side" && diff["differentPixels"] is NSNull,
                      "invalid-side diagnostics and independent comparisons")
            try cohort.reset([1])
        }
    }

    static func stops(_ cohort: Cohort, _ harness: Harness) throws {
        try harness.test("guard refusal, spawn failure and signal retain explicit phase and status (exit 2 each)") {
            for (guardStatus, childStatus, pid, cause) in [
                ("95", "-", "-", "guard refusal/status 95"),
                ("0", "spawn-error", "-", "child status spawn-error"),
                ("0", "signal:9", "1001", "child status signal:9")
            ] {
                try cohort.withoutChild(0, guardStatus: guardStatus, childStatus: childStatus)
                cohort.receipts[0][11] = pid
                if guardStatus == "95" {
                    cohort.receipts[0][12] = cohort.root + "/missing-reserved-output"
                }
                try cohort.save()
                let replay = try harness.replay(cohort)
                try replay.expect(2, "invalid", 0, cause: cause)
                let side = try replay.side(0)
                let first: Object = try get(side["firstError"], "firstError")
                try check((first["cause"] as? String)?.contains(cause) == true
                          && side["guardStatus"] as? String == guardStatus && side["childStatus"] as? String == childStatus
                          && side["comparatorStatus"] as? String == "-" && (side["pid"] as? Int) == Int(pid),
                          "explicit phase/status preserved before other issues")
                try cohort.reset([0])
            }
        }
        try harness.test("unrelated failed test after publication (exit 2)") {
            try cohort.replace(0, 0, "✔ Test formattingLocaleIsEnUS() passed after 0.001 seconds.",
                               "✘ Test formattingLocaleIsEnUS() recorded an issue: unrelated failing guard")
            try cohort.replace(0, 0, "✔ Test run with 8 tests in 4 suites passed after 0.788 seconds.",
                               "✘ Test run with 8 tests in 4 suites failed after 0.788 seconds with 1 issue.")
            cohort.receipts[0][15] = "1"
            cohort.receipts[0][16] = "-"
            try cohort.save()
            let replay = try harness.replay(cohort)
            try replay.expect(2, "invalid", 0, cause: "unrelated failing guard")
            let side = try replay.side(0)
            let available: Object = try get(side["artifacts"], "available artifacts")
            try check(available["png"] != nil && side["childStatus"] as? String == "1", "published PNG and child exit retained")
            try cohort.reset([0])
        }
        try harness.test("wrong-state readiness stop retains primary emitter text (exit 2)") {
            try cohort.stop(0, diagnosticState: cohort.plan[2][2])
            try cohort.save()
            let replay = try harness.replay(cohort)
            try replay.expect(2, "invalid", 0, cause: "wrong state")
            let side = try replay.side(0)
            try check((side["readinessDiagnostic"] as? String)?.contains(cohort.plan[2][2] + ": snapshot failed") == true,
                      "retained wrong state primary")
            try cohort.reset([0])
        }
        try harness.test("contradictory failed-run totals retain the readiness diagnostic (exit 2)") {
            try cohort.stop(0)
            try cohort.replace(0, 0, "Test run with 8 tests in 4 suites", "Test run with 9 tests in 4 suites")
            try cohort.save()
            let replay = try harness.replay(cohort)
            try replay.expect(2, "invalid", 0, cause: "terminal failed run totals")
            let side = try replay.side(0)
            try check((side["readinessDiagnostic"] as? String)?.contains(stopReason) == true, "retained initial readiness failure")
            try cohort.reset([0])
        }
        try harness.test("raw comparator exit 3 and independently validated child (exit 2)") {
            cohort.receipts[0][16] = "3"
            try cohort.save()
            let replay = try harness.replay(cohort)
            try replay.expect(2, "invalid", 0, cause: "comparator status 3")
            let side = try replay.side(0)
            try check(side["comparatorStatus"] as? String == "3" && side["sampleCount"] as? Int == 2,
                      "untouched comparator status and separate child verdict")
            try cohort.reset([])
        }
        try harness.test("one and two witnessed readiness stops with no publications (exit 1 each)") {
            try cohort.stop(0)
            try cohort.save()
            let one = try harness.replay(cohort)
            try one.expect(1, "child-failed", 0, cause: "captures differ")
            let b = try one.side(1)
            let onePair = try one.pair(0)
            try check(b["outcome"] as? String == "valid" && onePair["fileEqual"] is NSNull && onePair["rowEqual"] is NSNull,
                      "valid B and two unavailable comparisons")
            try cohort.stop(1)
            let reason = "snapshot readiness after sample two at 183 ns: geometry unstable after sample two (last difference: layout or display invalidated)"
            try cohort.replace(1, 0, stopReason, reason)
            try cohort.save()
            let both = try harness.replay(cohort)
            try both.expect(1, "child-failed", 0, cause: "captures differ")
            try both.expect(1, "child-failed", 1, cause: "geometry unstable after sample two")
            let bothPair = try both.pair(0)
            try check(bothPair["fileEqual"] is NSNull && bothPair["rowEqual"] is NSNull, "unavailable comparisons when both stopped")
            try cohort.reset([0, 1])
            try cohort.stop(0)
            try cohort.save()
        }
        try harness.test("partial cohort preserves earlier stop and exact partition (exit 2)") {
            try cohort.save(excluding: [2, 3])
            let replay = try harness.replay(cohort)
            try replay.expect(2, "child-failed", 0, cause: "captures differ")
            try replay.expect(2, "invalid", 2, cause: "missing receipt")
            try replay.expect(2, "invalid", 3, cause: "missing receipt")
            let totals: Object = try get(replay.report()["overall"], "overall")
            let slots: [String: Int] = try get(totals["slots"], "slots")
            let pairs: [String: Int] = try get(totals["pairs"], "pairs")
            try check(slots == ["planned": 132, "observed": 130, "spawned": 130, "valid": 129, "childFailed": 1, "invalid": 2],
                      "partial slot counts: \(slots)")
            try check(pairs == ["planned": 66, "valid": 64, "fileEqual": 64, "rowEqual": 64,
                                "equal": 64, "different": 0, "childFailed": 1, "invalid": 1], "partial pair counts: \(pairs)")
            try cohort.replace(5, 0, "SNAPSHOT-ENV: process=", "SNAPSHOT-ENV: wrong process=")
            try cohort.save(excluding: [2, 3])
            let multiple = try harness.replay(cohort)
            try multiple.expect(2, "child-failed", 0, cause: "captures differ")
            try multiple.expect(2, "invalid", 2, cause: "missing receipt")
            try multiple.expect(2, "invalid", 5, cause: "effective pins")
            try cohort.reset([0, 5])
        }
    }

    static func witnessCases(_ cohort: Cohort, _ harness: Harness) throws {
        try harness.test("independent witness rejects jointly rewritten images and receipts (replay exit 0)") {
            let witness = try Witness(root: cohort.root, occurrences: cohort.observations())
            let modified = png(0, extra: chunk("tEXt", Array("Note\0rewritten".utf8)))
            for i in 0...1 { try cohort.rewrite(i, 2, modified) }
            try cohort.save()
            try harness.replay(cohort).expect(0, "equal", 0)
            let reasons = try witness.discrepancies(root: cohort.root)
            try check(reasons == ["index-digests", "closed-digest", "artifact-observation"],
                      "original witness and digest independently reject the joint rewrite: \(reasons)")
            try cohort.reset([0, 1])
        }
        try harness.test("independent witness rejects migration to a different context (replay exit 0)") {
            let witness = try Witness(root: cohort.root, occurrences: cohort.observations())
            let data = Data(String(decoding: cohort.baseEnvironment, as: UTF8.self)
                .replacingOccurrences(of: "synthetic-host", with: "other-synthetic-host").utf8)
            try write(data, cohort.root + "/environment.tsv")
            cohort.context[0] = UUID().uuidString
            cohort.context[5] = digest(data)
            for i in cohort.receipts.indices { cohort.receipts[i].replaceSubrange(4..<10, with: cohort.context) }
            try cohort.saveContext()
            try cohort.save()
            try harness.replay(cohort).expect(0, "equal", 0)
            let reasons = try witness.discrepancies(root: cohort.root)
            try check(reasons == ["index-digests", "closed-digest", "context"], "independent context rejection: \(reasons)")
            try cohort.reset([])
        }
        try harness.test("independent witness rejects replacing first failed reservation with later success (replay exits 1 and 0)") {
            try cohort.stop(0)
            try cohort.save()
            let failed = cohort.receipts[0]
            let occurrences = try cohort.observations()
            let lateOut = cohort.root + "/later-out"
            let lateHome = cohort.root + "/later-home"
            try dir(lateOut)
            try dir(lateHome)
            try dir(lateOut + "/current")
            cohort.receipts[0] = cohort.baseline[0]
            cohort.receipts[0].replaceSubrange(10...13, with: [UUID().uuidString, "7002", lateOut, lateHome])
            for (j, data) in cohort.originals(0).enumerated() { try write(data, cohort.path(0, j)) }
            let late = cohort.receipts[0]
            let laterObservation = try observe(late.joined(separator: "\t"))
            cohort.receipts[0] = failed
            let witness = try Witness(root: cohort.root, occurrences: occurrences + [laterObservation])
            try harness.replay(cohort).expect(1, "child-failed", 0, cause: "captures differ")
            let before = try witness.discrepancies(root: cohort.root)
            try check(before.isEmpty, "first failed compatible occurrence reconciles before substitution")
            cohort.receipts[0] = late
            try cohort.save()
            try harness.replay(cohort).expect(0, "equal", 0)
            let reasons = try witness.discrepancies(root: cohort.root)
            try check(reasons == ["index-digests", "closed-digest", "reservation", "execution", "artifact-observation"],
                      "earliest occurrence and original digests independently reject later success: \(reasons)")
            try cohort.reset([0])
        }
    }
}
