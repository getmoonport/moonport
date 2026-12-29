import Darwin
import Foundation

enum SnapshotBatteryWorkerCheckRegression {
    private static let identityStem = "MoonportTests.SerialTests/liveCanaryIsolatedWorker()/SnapshotBatteryWorker.swift:"
    static let syntheticID = identityStem + "100:5"
    static let syntheticBundleSHA = String(repeating: "2", count: 64)

    private static func exactSelector(_ identity: String) -> String {
        "^" + NSRegularExpression.escapedPattern(for: identity) + "$"
    }

    static func fixtureSelector(_ short: String, fault: String, plan: Bool) -> String {
        switch fault {
        case "both-coordinates": return exactSelector(identityStem + "101:6")
        case "both-line": return exactSelector(identityStem + "101:5")
        case "both-column": return exactSelector(identityStem + "100:6")
        case "plan-line" where plan: return exactSelector(identityStem + "101:5")
        case "argv-column" where !plan: return exactSelector(identityStem + "100:6")
        case "short-selector": return short
        case "missing-anchor" where plan: return String(exactSelector(syntheticID).dropLast())
        case "unescaped-literal" where !plan: return "^" + syntheticID + "$"
        case "wildcard" where plan: return "^.*$"
        default: return exactSelector(syntheticID)
        }
    }

    private struct Example {
        let root: String
        let plan: WorkerObject
        let stages: [WorkerObject]
        let controls: [WorkerObject]
        let launch: String

        init(_ root: String) throws {
            let plan = try BatteryWorkerJSON.object(Data(contentsOf: URL(fileURLWithPath: root + "/plan.json")))
            guard let stages = plan["items"] as? [WorkerObject], stages.count == 3,
                  let controls = plan["controls"] as? [WorkerObject], controls.count == 4,
                  let launch = plan["launch"] as? String else { throw FreshError("missing regression fixture plan") }
            self.root = root
            self.plan = plan
            self.stages = stages
            self.controls = controls
            self.launch = launch
        }

        var ids: [String] { stages.map { $0["occurrence"] as! String } }
        var attempt: String { "worker/\(plan["run"] as! String)/\(plan["generation"] as! String)/1" }
        var comparators: [String] {
            controls.map { String(($0["out"] as! String).dropFirst(root.count + 1)) + "/compare.log" }
            + ids.map { attempt + "/" + $0 + "/compare.log" }
        }

        func url(_ path: String) -> URL { URL(fileURLWithPath: root + "/" + path) }
        func bytes(_ path: String) throws -> Data { try Data(contentsOf: url(path)) }

        func rows(_ path: String) throws -> [WorkerObject] {
            try freshLines(bytes(path)).map { try BatteryWorkerJSON.object(Data(($0 + "\n").utf8)) }
        }

        func write(_ rows: [WorkerObject], to path: String) throws {
            try rows.reduce(into: Data()) { $0.append(try BatteryWorkerJSON.frame($1)) }.write(to: url(path))
        }

        func changeWitness(_ edit: (inout [WorkerObject]) throws -> Void) throws {
            var witness = try rows("witness.jsonl")
            try edit(&witness)
            try write(witness, to: "witness.jsonl")
        }

        func renewSequence(_ witness: inout [WorkerObject]) {
            for index in witness.indices { witness[index]["seq"] = index + 1 }
        }

        func facts(_ path: String, role: String) throws -> WorkerObject {
            let data = try bytes(path)
            var info = stat()
            try freshRequire(lstat(url(path).path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
                             && info.st_nlink == 1 && info.st_size == data.count, "unproved regression file " + path)
            return ["role": role, "path": path, "device": Int(info.st_dev), "inode": info.st_ino,
                    "length": data.count, "sha256": freshSHA(data)]
        }

        func assertBindings(_ path: String, role: String, facts: WorkerObject) throws {
            let witness = try rows("witness.jsonl")
            let published = witness.filter { $0["kind"] as? String == "artifact" }
                .compactMap { $0["data"] as? WorkerObject }.filter { $0["path"] as? String == path }
            let closed = witness.filter { $0["kind"] as? String == "close" }
                .compactMap { ($0["data"] as? WorkerObject)?["artifacts"] as? [WorkerObject] }
                .flatMap { $0 }.filter { $0["path"] as? String == path }
            try freshRequire(published.count == 1 && closed.count == 1
                             && (published + closed).allSatisfy { ($0 as NSDictionary).isEqual(to: facts) }
                             && facts["role"] as? String == role, "publication or closure differs from actual file " + path)
        }

        func replaceBytes(_ path: String, role: String, with data: Data) throws {
            try data.write(to: url(path), options: .atomic)
            let actual = try facts(path, role: role)
            try changeWitness { witness in
                var updates = 0
                for index in witness.indices {
                    var contents = witness[index]["data"] as! WorkerObject
                    switch witness[index]["kind"] as? String {
                    case "artifact" where contents["path"] as? String == path:
                        witness[index]["data"] = actual
                        updates += 1
                    case "close":
                        var bindings = contents["artifacts"] as! [WorkerObject]
                        if let binding = bindings.firstIndex(where: { $0["path"] as? String == path }) {
                            bindings[binding] = actual
                            contents["artifacts"] = bindings
                            witness[index]["data"] = contents
                            updates += 1
                        }
                    default: break
                    }
                }
                try freshRequire(updates == 2, "missing derivative bindings " + path)
            }
            try assertBindings(path, role: role, facts: actual)
        }

        func changeWorkerLog(_ edit: (inout [String]) throws -> Void) throws {
            var lines = try freshLines(bytes("swift-test.log"))
            let original = lines
            try edit(&lines)
            try freshRequire(lines != original, "regression did not change the worker log")
            try freshRequire(lines.last?.isEmpty == false, "missing final worker log record or terminal empty record")
            let data = Data((lines.joined(separator: "\n") + "\n").utf8)
            try replaceBytes("swift-test.log", role: "swift-test.log", with: data)
            let reread = try bytes("swift-test.log")
            let records = try freshLines(reread)
            try freshRequire(reread == data && records == lines, "replacement worker log differs from the edited records")
        }

        func frames() throws -> [WorkerChannelFrame] {
            try rows("channel.jsonl").map { try WorkerChannelFrame($0) }
        }

        func replaceFrame(_ object: WorkerObject, index: Int) throws {
            let bytes = try BatteryWorkerJSON.frame(object)
            var trace = try rows("channel.jsonl")
            trace[index]["bytes"] = bytes.base64EncodedString()
            try write(trace, to: "channel.jsonl")
            try changeWitness { witness in
                guard let bound = witness.firstIndex(where: { row in
                    row["kind"] as? String == "channel" && (row["data"] as? WorkerObject)?["record"] as? Int == index + 1
                }) else { throw FreshError("missing derivative channel witness") }
                var contents = witness[bound]["data"] as! WorkerObject
                contents["sha256"] = freshSHA(bytes)
                witness[bound]["data"] = contents
            }
        }

        func cut(_ count: Int, tail: Data = Data()) throws {
            var data = try rows("channel.jsonl").prefix(count).reduce(into: Data()) { $0.append(try BatteryWorkerJSON.frame($1)) }
            data.append(tail)
            try data.write(to: url("channel.jsonl"))
        }

        func changeWaitStatus(_ status: String) throws {
            try changeWitness { witness in
                let index = witness.firstIndex { $0["launch"] as? String == launch && $0["kind"] as? String == "exit" }!
                var data = witness[index]["data"] as! WorkerObject
                data["status"] = status
                witness[index]["data"] = data
            }
        }

        func position(_ key: String, _ value: String, occurrence: String?) throws -> Int {
            let frames = try frames()
            guard let index = frames.firstIndex(where: { frame in
                let object = frame.object
                let id = object["occurrence"] as? String ?? (object["item"] as? WorkerObject)?["occurrence"] as? String
                return object[key] as? String == value && id == occurrence
            }) else { throw FreshError("missing regression frame " + value) }
            return index
        }

        func throwBeforeSetup() throws {
            let first = ["phase": "setup", "reason": "could not open current directory"]
            let frames = try frames()
            let terminal = try position("event", "terminal", occurrence: nil)
            let begin = try position("reply", "begin", occurrence: ids[0])
            var end = frames[terminal].object
            end["seq"] = (frames[begin].object["seq"] as! Int) + 1
            end["data"] = ["result": "stopped", "first": first, "secondary": []] as WorkerObject
            try replaceFrame(end, index: terminal)
            let trace = try rows("channel.jsonl")
            try write(Array(trace.prefix(begin + 1)) + [trace[terminal]], to: "channel.jsonl")
            try changeWitness { witness in
                witness.removeAll { row in
                    guard row["kind"] as? String == "channel",
                          let number = (row["data"] as? WorkerObject)?["record"] as? Int else { return false }
                    return number > begin + 1 && number < terminal + 1
                }
                for index in witness.indices where witness[index]["kind"] as? String == "channel" {
                    var record = witness[index]["data"] as! WorkerObject
                    if record["record"] as? Int == terminal + 1 {
                        record["record"] = begin + 2
                        witness[index]["data"] = record
                    }
                }
                renewSequence(&witness)
            }
            try FileManager.default.removeItem(at: url("worker/" + (plan["run"] as! String)))
            try changeWorkerLog { lines in
                lines = Array(lines.prefix(5)) + [
                    "✘ Test liveCanaryIsolatedWorker() recorded an issue at SnapshotBatteryWorker.swift:621:98: Caught error: setup: could not open current directory",
                    "✘ Test liveCanaryIsolatedWorker() failed after 1 seconds with 1 issue.",
                    "✘ Suite SerialTests failed after 1 seconds with 1 issue.",
                    "↳ /// Root of every ported check.",
                    "✘ Test run with 1 test in 1 suite failed after 1 seconds with 1 issue."
                ]
            }
        }

        private func phase(_ hook: String, occurrence: String, in frames: [WorkerChannelFrame]) throws -> Int {
            guard let index = frames.firstIndex(where: {
                ($0.object["item"] as? WorkerObject)?["occurrence"] as? String == occurrence
                    && ($0.object["data"] as? WorkerObject)?["hook"] as? String == hook
            }) else { throw FreshError("missing regression phase " + hook) }
            return index
        }

        func pointLaunchArtifactsAtSecondStage(closureOnly: Bool) throws {
            let path = attempt + "/" + ids[1] + "/current/" + BatteryWorkerPlan.normal + ".png"
            try freshRequire(!FileManager.default.fileExists(atPath: url(attempt + "/" + ids[1]).path),
                             "unopened B already has a stage")
            let normal = String((controls[0]["out"] as! String).dropFirst(root.count + 1))
            var claim = try facts(normal + "/current/" + BatteryWorkerPlan.normal + ".png", role: "png")
            claim["path"] = path
            try changeWitness { witness in
                guard let close = witness.indices.last, witness[close]["launch"] as? String == launch,
                      witness[close]["kind"] as? String == "close", witness[close]["occurrence"] is NSNull,
                      var bindings = (witness[close]["data"] as? WorkerObject)?["artifacts"] as? [WorkerObject] else {
                    throw FreshError("missing launch closure in stop derivative")
                }
                if closureOnly {
                    guard let slot = bindings.firstIndex(where: { $0["role"] as? String == "swift-test.log" }) else {
                        throw FreshError("missing worker-log closure binding")
                    }
                    bindings[slot]["path"] = path
                    witness[close]["data"] = ["artifacts": bindings]
                } else {
                    bindings.append(claim)
                    witness[close]["data"] = ["artifacts": bindings]
                    witness.insert(["kind": "artifact", "launch": launch, "occurrence": NSNull(), "data": claim], at: close)
                    renewSequence(&witness)
                }
            }
        }

        func stopThirdDuringRawPreparation(reusing reuse: String?) throws {
            let frames = try frames()
            let terminal = try position("event", "terminal", occurrence: nil)
            let cut = try phase("willSeed", occurrence: ids[2], in: frames)
            func owner(_ id: String) throws -> WorkerObject {
                let index = try phase("didPrepare", occurrence: id, in: frames)
                guard let observations = (frames[index].object["data"] as? WorkerObject)?["observations"] as? WorkerObject,
                      let raw = observations["raw"] as? WorkerObject else { throw FreshError("missing regression Raw owner") }
                return raw
            }
            let previous = try owner(ids[0])
            let fresh = try owner(ids[2])
            let first = ["phase": "willSeed", "reason": "could not seed Raw model"]
            var end = frames[terminal].object
            end["seq"] = (frames[cut].object["seq"] as! Int) + 1
            end["data"] = ["result": "stopped", "first": first, "secondary": []] as WorkerObject
            try replaceFrame(end, index: terminal)
            let trace = try rows("channel.jsonl")
            try write(Array(trace.prefix(cut + 1)) + [trace[terminal]], to: "channel.jsonl")
            let renderRoles = ["png", "rendered.tsv", "timing.txt"]
            try changeWitness { witness in
                witness.removeAll { row in
                    guard row["launch"] as? String == launch else { return false }
                    let kind = row["kind"] as! String
                    let data = row["data"] as! WorkerObject
                    if kind == "channel" {
                        let number = data["record"] as! Int
                        return number > cut + 1 && number < terminal + 1
                    }
                    guard let occurrence = row["occurrence"] as? String else { return false }
                    return occurrence == ids[2] || ["spawn", "exit", "compare"].contains(kind)
                        || (kind == "artifact" && !renderRoles.contains(data["role"] as! String))
                }
                for index in witness.indices where witness[index]["launch"] as? String == launch {
                    var data = witness[index]["data"] as! WorkerObject
                    switch witness[index]["kind"] as? String {
                    case "channel" where data["record"] as? Int == terminal + 1:
                        data["record"] = cut + 2
                    case "close" where witness[index]["occurrence"] is String:
                        let bindings = data["artifacts"] as! [WorkerObject]
                        data["artifacts"] = bindings.filter { renderRoles.contains($0["role"] as! String) }
                    default: continue
                    }
                    witness[index]["data"] = data
                }
                renewSequence(&witness)
            }
            try changeWaitStatus("1")
            try FileManager.default.removeItem(at: url(attempt + "/" + ids[2]))
            for occurrence in ids.prefix(2) {
                for name in ["compare.log", "results.tsv", "diff"] {
                    try FileManager.default.removeItem(at: url(attempt + "/" + occurrence + "/" + name))
                }
            }
            try changeWorkerLog { lines in
                guard let bFootprint = lines.firstIndex(where: {
                    $0.hasPrefix("BATTERY-WORKER-FOOTPRINT ") && $0.contains(" ordinal=2 ")
                }) else { throw FreshError("missing completed B log") }
                let active = lines.dropFirst(bFootprint + 1)
                let evidence = active.filter {
                    $0.hasPrefix("SNAPSHOT-ENV") || $0.hasPrefix("BATTERY-SHARED-RAW") || $0.hasPrefix("BATTERY-RAW-")
                }
                try freshRequire(evidence.count == 9, "missing active Raw setup or unwind log")
                let previousSuite = previous["suite"] as! String
                let previousDirectory = previous["directory"] as! String
                let freshSuite = fresh["suite"] as! String
                let freshDirectory = fresh["directory"] as! String
                let freshIdentity = "device=\(fresh["device"]!) inode=\(fresh["inode"]!)"
                let previousIdentity = "device=\(previous["device"]!) inode=\(previous["inode"]!)"
                lines = Array(lines.prefix(bFootprint + 1)) + evidence.map { line in
                    switch reuse {
                    case "suite":
                        return line.replacingOccurrences(of: freshDirectory, with: previousDirectory.replacingOccurrences(of: "/worker-tmp/", with: "/worker-tmp/fresh/"))
                            .replacingOccurrences(of: freshSuite, with: previousSuite)
                    case "directory": return line.replacingOccurrences(of: freshDirectory, with: previousDirectory)
                    case "identity": return line.replacingOccurrences(of: freshIdentity, with: previousIdentity)
                    default: return line
                    }
                } + [
                    "✘ Test liveCanaryIsolatedWorker() recorded an issue at SnapshotBatteryWorker.swift:401:21: Caught error: willSeed: could not seed Raw model",
                    "✘ Test liveCanaryIsolatedWorker() failed after 1 seconds with 1 issue.",
                    "✘ Suite SerialTests failed after 1 seconds with 1 issue.",
                    "✘ Test run with 1 test in 1 suite failed after 1 seconds with 1 issue."
                ]
            }
        }

        func assertThirdPreparationStop(_ report: WorkerObject) throws {
            let prefix = Array(ids.prefix(2))
            let reported = report["stages"] as! [WorkerObject]
            let phases = reported[2]["phases"] as! [String: WorkerObject]
            let terminal = report["terminal"] as? WorkerObject
            let cause = terminal?["first"] as? [String: String]
            let statuses = report["statuses"] as! [WorkerObject]
            let exit = statuses.last { $0["kind"] as? String == "exit" }
            try freshRequire(report["prefix"] as? [String] == prefix && reported[2]["ready"] is NSNull
                             && phases["willPrepare"] != nil && phases["willSeed"] != nil && phases["didPrepare"] == nil
                             && terminal?["result"] as? String == "stopped" && cause == ["phase": "willSeed", "reason": "could not seed Raw model"]
                             && (terminal?["secondary"] as? [WorkerObject])?.isEmpty == true
                             && (exit?["data"] as? WorkerObject)?["status"] as? String == "1",
                             "lost stopped A2 boundary, exit, cause or validated prefix")
            let trace = try frames()
            let witness = try rows("witness.jsonl")
            for (index, id) in prefix.enumerated() {
                let ready = try position("event", "ready", occurrence: id)
                let receipt = try position("reply", "observed", occurrence: id)
                let observed = witness.first {
                    $0["kind"] as? String == "channel" && ($0["data"] as? WorkerObject)?["record"] as? Int == receipt + 1
                }
                let proof = trace[ready].object["data"] as! WorkerObject
                try freshRequire((reported[index]["ready"] as? NSDictionary)?.isEqual(to: proof) == true
                                 && trace[receipt].object["seq"] as? Int == trace[ready].object["seq"] as? Int
                                 && (observed?["data"] as? WorkerObject)?["sha256"] as? String == freshSHA(trace[receipt].bytes),
                                 "lost or modified prefix ready receipt")
            }
        }
    }

    static func run(scratch: String, make: (String, String) throws -> Void) throws -> Int {
        var count = 0
        func check(_ name: String, base: String = "", status: Int32 = 2, error: String? = nil,
                   logReason: String? = nil,
                   edit: (Example) throws -> Void = { _ in },
                   inspect: (Example, WorkerObject) throws -> Void = { _, _ in }) throws {
            let root = scratch + "/iw-" + name
            try make(root, base)
            let example = try Example(root)
            try edit(example)
            let (report, actual) = try WorkerVerifier(root: root, live: false, testID: syntheticID,
                                                      bundleSHA: syntheticBundleSHA).verify()
            let errors = report["errors"] as? [WorkerObject] ?? []
            try freshRequire(actual == status && report["committed"] as? Int == 0,
                             "\(name): expected \(status), got \(actual), errors=\(errors)")
            if let error {
                try freshRequire(errors.contains { row in
                    (row["at"] as? String == error || (row["reason"] as? String)?.contains(error) == true)
                }, "\(name): missing \(error), errors=\(errors)")
            }
            let reason = try logReason.map { try requireWorkerLogReason($0, in: report, name: name) }
            try inspect(example, report)
            let detail = reason.map { " reason=\($0)" } ?? ""
            print("IW regression \(name) status=\(actual) stages=\(dispositions(report).joined(separator: ","))\(detail)")
            count += 1
        }

        try check("silent-comparators", status: 0, inspect: { example, report in
            var identities = Set<String>()
            let compared = (report["controls"] as! [WorkerObject]) + (report["stages"] as! [WorkerObject])
            for (path, row) in zip(example.comparators, compared) {
                let facts = try example.facts(path, role: "compare.log")
                let seen = (row["artifacts"] as? WorkerObject)?["compare.log"] as? WorkerObject
                let identity = seen?["identity"] as? WorkerObject
                try freshRequire(facts["length"] as? Int == 0 && facts["sha256"] as? String == freshSHA(Data())
                                 && seen?["path"] as? String == example.url(path).path
                                 && seen?["filesystemBytes"] as? Int == 0 && seen?["dataBytes"] as? Int == 0
                                 && identity?["device"] as? Int == facts["device"] as? Int
                                 && identity?["inode"] as? UInt64 == facts["inode"] as? UInt64
                                 && seen?["sha256"] as? String == facts["sha256"] as? String,
                                 "silent comparator log facts differ")
                try example.assertBindings(path, role: "compare.log", facts: facts)
                identities.insert("\(facts["device"]!):\(facts["inode"]!)")
            }
            try freshRequire(identities.count == 7, "comparators must have seven separate silent files")
            try verifyParity(report)
        })
        try check("nonempty-comparator", status: 0, edit: { example in
            try example.replaceBytes(example.comparators[0], role: "compare.log", with: Data("comparator output\n".utf8))
        }, inspect: { _, report in try verifyParity(report) })
        for (name, index) in [("missing-control-log", 0), ("missing-stage-log", 4)] {
            try check(name, error: "missing ", edit: { example in
                try FileManager.default.removeItem(at: example.url(example.comparators[index]))
            }, inspect: { example, report in
                let reasons = (report["errors"] as! [WorkerObject]).compactMap { $0["reason"] as? String }
                try freshRequire(reasons.contains("missing " + example.comparators[index]), "missing wrong comparator path")
                try verifyParity(report)
            })
        }
        try check("replaced-silent-inode", error: "artifact replacement or changed proof", edit: { example in
            let path = example.comparators[4]
            try FileManager.default.moveItem(at: example.url(path), to: example.url("old-comparator"))
            try Data().write(to: example.url(path), options: .withoutOverwriting)
            let prior = try example.facts("old-comparator", role: "compare.log")
            let current = try example.facts(path, role: "compare.log")
            try freshRequire(prior["inode"] as? UInt64 != current["inode"] as? UInt64, "empty inode was not replaced")
        })
        for (name, key, value) in [("silent-wrong-digest", "sha256", String(repeating: "1", count: 64) as Any),
                                   ("silent-wrong-length", "length", 1 as Any)] {
            try check(name, error: "artifact replacement or changed proof", edit: { example in
                try example.changeWitness { witness in
                    let index = witness.firstIndex { ($0["data"] as? WorkerObject)?["path"] as? String == example.comparators[4] }!
                    var binding = witness[index]["data"] as! WorkerObject
                    binding[key] = value
                    witness[index]["data"] = binding
                }
            })
        }
        try check("silent-missing-publication", error: "missing artifact publication or closure", edit: { example in
            try example.changeWitness { witness in
                witness.removeAll { ($0["data"] as? WorkerObject)?["path"] as? String == example.comparators[0] }
                example.renewSequence(&witness)
            }
        })
        try check("silent-missing-closure-binding", error: "unexpected or reordered closed artifact set", edit: { example in
            try example.changeWitness { witness in
                for index in witness.indices where witness[index]["kind"] as? String == "close" {
                    let bindings = (witness[index]["data"] as! WorkerObject)["artifacts"] as! [WorkerObject]
                    witness[index]["data"] = ["artifacts": bindings.filter { $0["path"] as? String != example.comparators[4] }]
                }
            }
        })
        for (path, role) in [("swift-test.log", "swift-test.log"), ("control-1/results.tsv", "results.tsv")] {
            try check("empty-" + role, error: "empty " + path, edit: { example in
                try example.replaceBytes(path, role: role, with: Data())
            })
        }
        for fault in ["comparator-exit", "missing-comparator"] {
            try check("silent-" + fault, base: fault, error: fault == "comparator-exit" ? "invalid or failed pinned comparator" : "occurrence comparator sequence")
        }

        let early: [(String, String, (Example) throws -> Void)] = [
            ("lost-channel", "missing channel.jsonl", { try FileManager.default.removeItem(at: $0.url("channel.jsonl")) }),
            ("lost-witness", "missing witness.jsonl", { try FileManager.default.removeItem(at: $0.url("witness.jsonl")) }),
            ("before-first-start", "truncated or empty record stream", { try $0.cut(3, tail: Data("{".utf8)) }),
            ("malformed-first-start", "channel transcript", { example in
                var lines = try freshLines(example.bytes("channel.jsonl"))
                let start = try example.position("event", "start", occurrence: example.ids[0])
                lines[start] = "{"
                try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: example.url("channel.jsonl"))
            })
        ]
        for (name, error, edit) in early {
            try check(name, error: error, edit: edit, inspect: { _, report in
                try freshRequire(dispositions(report) == Array(repeating: "unresolved", count: 3)
                                 && (report["prefix"] as? [String]) == [], "unauthenticated start or prefix")
                try freshRequire((report["events"] as? [WorkerObject])?.allSatisfy { $0["event"] as? String == "body" } == true,
                                 "unvalidated start appeared in the events")
            })
        }
        for name in ["bad-b-start", "bad-b-begin", "b-witness-sequence", "b-witness-digest", "lost-b-permission"] {
            var aReady: WorkerObject?
            try check(name, error: "channel", edit: { example in
                let b = example.ids[1]
                let start = try example.position("event", "start", occurrence: b)
                let begin = try example.position("reply", "begin", occurrence: b)
                let frames = try example.frames()
                let a = try example.position("event", "ready", occurrence: example.ids[0])
                aReady = frames[a].object["data"] as? WorkerObject
                switch name {
                case "bad-b-start":
                    var frame = frames[start].object
                    var item = frame["item"] as! WorkerObject
                    item["prefix"] = [String]()
                    frame["item"] = item
                    try example.replaceFrame(frame, index: start)
                case "bad-b-begin":
                    var frame = frames[begin].object
                    frame["pid"] = 1
                    try example.replaceFrame(frame, index: begin)
                case "b-witness-sequence", "b-witness-digest":
                    try example.changeWitness { rows in
                        let index = rows.firstIndex { $0["kind"] as? String == "channel"
                            && ($0["data"] as? WorkerObject)?["record"] as? Int == start + 1 }!
                        if name == "b-witness-sequence" {
                            rows[index]["seq"] = 1
                        } else {
                            var witness = rows[index]["data"] as! WorkerObject
                            witness["sha256"] = String(repeating: "0", count: 64)
                            rows[index]["data"] = witness
                        }
                    }
                default:
                    try example.cut(begin)
                }
            }, inspect: { example, report in
                let ready = (report["stages"] as? [WorkerObject])?.first?["ready"] as? NSDictionary
                let events = report["events"] as? [WorkerObject] ?? []
                let bStarts = events.filter { (($0["item"] as? WorkerObject)?["occurrence"] as? String) == example.ids[1] }
                try freshRequire(dispositions(report) == ["provisional", "unresolved", "unresolved"]
                                 && report["prefix"] as? [String] == [example.ids[0]]
                                 && aReady != nil && ready?.isEqual(to: aReady!) == true
                                 && bStarts.count == (["bad-b-begin", "lost-b-permission"].contains(name) ? 1 : 0),
                                 "lost A1 or accepted invalid B evidence")
                let aComparisons = (report["comparisons"] as? [WorkerObject])?.filter { $0["ordinal"] as? Int == 1 }
                try freshRequire(aComparisons?.count == 2 && aComparisons?.allSatisfy {
                    $0["fileEqual"] as? Bool == true && $0["rowEqual"] as? Bool == true
                } == true, "A1 file or row comparison was lost")
            })
        }
        try check("contrary-suffix-stage", base: "witnessed-stop", error: "extra, unpermitted or missing stage", edit: { example in
            try FileManager.default.createDirectory(at: example.url(example.attempt + "/" + example.ids[1]), withIntermediateDirectories: false)
        }, inspect: { _, report in try verifyStop(report, dispositions: ["stopped", "unresolved", "unstarted"]) })
        try check("partial-outbound", base: "witnessed-stop", error: "incomplete dispatch permission history", edit: { example in
            try example.changeWaitStatus("signal:15")
            try example.cut(example.frames().count, tail: Data(#"{"direction":"to-worker""#.utf8))
        }, inspect: { _, report in try verifyStop(report, dispositions: ["stopped", "unresolved", "unresolved"], exit: "signal:15") })

        try check("snap-and-caught-stop", base: "witnessed-stop", status: 1, inspect: { _, report in try verifyStop(report) })
        try check("throw-only-stop", base: "witnessed-stop", status: 1, edit: { try $0.throwBeforeSetup() }, inspect: { example, report in
            let terminal = report["terminal"] as? WorkerObject
            let first = terminal?["first"] as? WorkerObject
            try freshRequire(dispositions(report) == ["stopped", "unstarted", "unstarted"]
                             && first?["phase"] as? String == "setup" && first?["reason"] as? String == "could not open current directory"
                             && (terminal?["secondary"] as? [WorkerObject])?.isEmpty == true
                             && (report["events"] as? [WorkerObject])?.compactMap { $0["event"] as? String } == ["body", "start", "terminal"]
                             && FileManager.default.fileExists(atPath: example.url(example.attempt).path) == false,
                             "throw-only stop gained setup or omitted its cause")
        })
        let grammarFaults = [
            (["aggregate-only", "duplicate-completion", "mixed-pass", "mixed-skip"],
             "wrong number of worker stop issue or completion events"),
            (["cause-in-other-test", "cause-after-body", "missing-caught", "mismatched-primary", "missing-test-failure",
              "missing-suite-failure", "truncated-trailer", "changed-secondary"],
             "caught worker issue disagrees with witnessed causes"),
            (["detached-diagnostic", "wrong-snap-state"], "detached or mismatched worker snap issue"),
            (["swapped-completion", "wrong-issue-count", "extra-trailer"],
             "wrong worker failure completion order, issue count or trailer"),
            (["late-occurrence-evidence", "extra-success-group"], "extra or unordered evidence for the failed worker occurrence")
        ]
        for (faults, reason) in grammarFaults {
            for fault in faults {
                try check(fault, base: "witnessed-stop", logReason: reason, edit: { example in
                    try example.changeWorkerLog { try damageLog(fault, lines: &$0) }
                }, inspect: { _, report in try verifyStop(report) })
            }
        }
        for (name, exit) in [("stop-exit-zero", "0"), ("stop-exit-signal", "signal:15")] {
            try check(name, base: "witnessed-stop", error: "terminal disagrees with raw process exit", edit: { example in
                try example.changeWaitStatus(exit)
            }, inspect: { _, report in try verifyStop(report, exit: exit) })
        }
        for (name, closureOnly) in [("launch-scoped-b-publication", false), ("mismatched-b-closure-path", true)] {
            let error = closureOnly ? "mismatched artifact closure path" : "artifact role or path outside reservation"
            try check(name, base: "witnessed-stop", error: error,
                      edit: { try $0.pointLaunchArtifactsAtSecondStage(closureOnly: closureOnly) },
                      inspect: { example, report in
                try verifyStop(report, dispositions: ["stopped", "unresolved", "unstarted"])
                try freshRequire(report["prefix"] as? [String] == [] && (report["stages"] as? [WorkerObject])?.allSatisfy {
                    $0["ready"] is NSNull
                } == true && !FileManager.default.fileExists(atPath: example.url(example.attempt + "/" + example.ids[1]).path),
                                 "cross-scoped witness changed the stopped prefix or created a B stage")
            })
        }
        for reuse in ["fresh", "suite", "directory", "identity"] {
            let fresh = reuse == "fresh"
            try check("stopped-a2-raw-" + reuse, status: fresh ? 1 : 2, error: fresh ? nil : "reused failed Raw " + reuse,
                      edit: { try $0.stopThirdDuringRawPreparation(reusing: fresh ? nil : reuse) },
                      inspect: { example, report in
                try freshRequire(dispositions(report) == ["provisional", "provisional", "stopped"],
                                 "lost completed stages or witnessed A2 stop")
                try example.assertThirdPreparationStop(report)
            })
        }
        try runSelectors(scratch: scratch, make: make)
        try runSkipEvents(scratch: scratch, make: make)
        return count
    }

    private static func requireWorkerLogReason(_ expected: String, in report: WorkerObject, name: String) throws -> String {
        let errors = report["errors"] as? [WorkerObject] ?? []
        guard let reason = errors.first(where: {
            $0["at"] as? String == "worker log" && $0["reason"] as? String == expected
        })?["reason"] as? String else {
            throw FreshError("\(name): missing \(expected) at worker log, errors=\(errors)")
        }
        return reason
    }

    private static func runSkipEvents(scratch: String, make: (String, String) throws -> Void) throws {
        var count = 0
        let provisional = ["provisional", "provisional", "provisional"]
        for stopped in [false, true] {
            for (marker, codePoint) in [("➜", "279C"), ("↷", "21B7")] {
                let name = (stopped ? "stopped" : "complete") + "-" + codePoint
                let root = scratch + "/wskip-" + name
                try make(root, stopped ? "witnessed-stop" : "")
                let example = try Example(root)
                let (base, baseStatus) = try WorkerVerifier(root: root, live: false, testID: syntheticID,
                                                           bundleSHA: syntheticBundleSHA).verify()
                let expectedStatus: Int32 = stopped ? 1 : 0
                try freshRequire(baseStatus == expectedStatus && base["committed"] as? Int == 0,
                                 "\(name) base: expected \(expectedStatus), got \(baseStatus), errors=\(String(describing: base["errors"]))")
                if stopped {
                    try verifyStop(base)
                } else {
                    try freshRequire(dispositions(base) == provisional && base["prefix"] as? [String] == example.ids,
                                     "\(name) base: missing provisional stages")
                    try verifyParity(base)
                }
                let terminal = base["terminal"] as? WorkerObject
                let first = terminal?["first"] as? WorkerObject
                let secondary = terminal?["secondary"] as? [WorkerObject]
                let causes = ([first].compactMap { $0 } + (secondary ?? [])).compactMap { $0["reason"] as? String }
                let baseReason = causes.isEmpty ? "none" : causes.joined(separator: ", ")
                print("WSKIP regression \(name) base status=\(baseStatus) stages=\(dispositions(base).joined(separator: ",")) reason=\(baseReason)")

                let original = try freshLines(example.bytes("swift-test.log"))
                let completion = (stopped ? "✘ Test liveCanaryIsolatedWorker() failed" : "✔ Test liveCanaryIsolatedWorker() passed")
                guard let index = original.firstIndex(where: { $0.hasPrefix(completion + " after ") }) else {
                    throw FreshError("\(name): missing worker test completion")
                }
                let skip = "\(marker) Test liveCanaryIsolatedWorker() skipped."
                try example.changeWorkerLog { $0.insert(skip, at: index) }
                var derivative = try freshLines(example.bytes("swift-test.log"))
                let inserted = derivative.remove(at: index)
                try freshRequire(inserted == skip && derivative == original, "\(name): wrong one-line skip delta")

                let (report, status) = try WorkerVerifier(root: root, live: false, testID: syntheticID,
                                                          bundleSHA: syntheticBundleSHA).verify()
                try freshRequire(status == 2 && report["committed"] as? Int == 0,
                                 "\(name) derivative: expected 2, got \(status), errors=\(String(describing: report["errors"]))")
                let expectedReason = stopped ? "wrong number of worker stop issue or completion events"
                    : "extra, skipped, failed or incomplete worker run"
                let reason = try requireWorkerLogReason(expectedReason, in: report, name: name)
                if stopped {
                    try verifyStop(report)
                } else {
                    try freshRequire(dispositions(report) == provisional && report["prefix"] as? [String] == example.ids,
                                     "\(name) derivative: lost provisional stages")
                }
                print("WSKIP regression \(name) derivative status=\(status) stages=\(dispositions(report).joined(separator: ",")) reason=\(reason)")
                count += 1
            }
        }
        print("WSKIP \(count) regression cases passed")
    }

    private static func runSelectors(scratch: String, make: (String, String) throws -> Void) throws {
        let planReason = "worker plan selector differs from frozen worker identity"
        let argvReason = "unexpected helper argv"
        let arityReason = "expected --verify ROOT FULL_ID BUNDLE_SHA or --liveCanary ROOT FULL_ID BUNDLE_SHA"
        let identityReason = "invalid source-qualified worker identity"
        var count = 0

        func fixture(_ name: String, fault: String = "") throws -> Example {
            let root = scratch + "/wsel-" + name
            try make(root, fault)
            return try Example(root)
        }

        func expect(_ name: String, _ result: (WorkerObject, Int32), status: Int32,
                    at: String? = nil, reason: String? = nil) throws {
            let (report, actual) = result
            let errors = report["errors"] as? [WorkerObject] ?? []
            try freshRequire(actual == status && BatteryWorkerJSON.integer(report["status"]) == Int(status)
                             && report["committed"] as? Int == 0,
                             "\(name): expected \(status), got \(actual), errors=\(errors)")
            if let at, let reason {
                try freshRequire(errors.contains { $0["at"] as? String == at && $0["reason"] as? String == reason },
                                 "\(name): missing \(reason) at \(at), errors=\(errors)")
            }
            if status == 0 { try verifyParity(report) }
            print("WSEL regression \(name) status=\(actual)")
            count += 1
        }

        func verify(_ example: Example, id: String = syntheticID,
                    digest: String = syntheticBundleSHA) throws -> (WorkerObject, Int32) {
            try WorkerVerifier(root: example.root, live: false, testID: id, bundleSHA: digest).verify()
        }

        func rejectCLI(_ name: String, _ arguments: [String], reason: String) throws {
            let capture = Pipe()
            let status = SnapshotBatteryWorkerCheck.run(arguments, environment: [:], output: capture.fileHandleForWriting)
            try capture.fileHandleForWriting.close()
            let data = try capture.fileHandleForReading.readToEnd() ?? Data()
            let report = try BatteryWorkerJSON.object(data)
            try expect(name, (report, status), status: 2, at: "input", reason: reason)
        }

        let original = try fixture("qualified")
        try expect("qualified", verify(original), status: 0)
        for (name, alternateID) in [("both-coordinates", identityStem + "101:6"),
                                    ("both-line", identityStem + "101:5"),
                                    ("both-column", identityStem + "100:6")] {
            let alternate = try fixture(name, fault: name)
            try expect(name + "-matched", verify(alternate, id: alternateID), status: 0)
            try rejectCLI(name + "-original-pin", ["--verify", alternate.root, syntheticID, syntheticBundleSHA],
                          reason: planReason)
        }
        for name in ["plan-line", "short-selector", "missing-anchor", "wildcard"] {
            let example = try fixture(name, fault: name)
            try rejectCLI(name, ["--verify", example.root, syntheticID, syntheticBundleSHA], reason: planReason)
        }
        for name in ["argv-column", "unescaped-literal"] {
            let example = try fixture(name, fault: name)
            try expect(name, verify(example), status: 2, at: "worker launch", reason: argvReason)
        }

        let duplicate = try fixture("extra-filter")
        try duplicate.changeWitness { witness in
            guard let worker = witness.firstIndex(where: {
                $0["launch"] as? String == duplicate.launch && $0["kind"] as? String == "spawn"
                    && ($0["data"] as? WorkerObject)?["role"] as? String == "helper"
            }), var data = witness[worker]["data"] as? WorkerObject,
                var argv = data["argv"] as? [String], argv.count > 5, argv[5] == exactSelector(syntheticID) else {
                throw FreshError("missing qualified worker spawn")
            }
            argv.insert(contentsOf: ["--filter", argv[5]], at: 6)
            data["argv"] = argv
            witness[worker]["data"] = data
        }
        try expect("extra-filter", verify(duplicate), status: 2, at: "worker launch", reason: argvReason)

        let missingPair = try fixture("missing-pair")
        try rejectCLI("missing-pair", ["--verify", missingPair.root], reason: arityReason)
        let missingDigest = try fixture("missing-digest")
        try rejectCLI("missing-digest", ["--verify", missingDigest.root, syntheticID], reason: arityReason)
        let extraArgument = try fixture("extra-argument")
        try rejectCLI("extra-argument", ["--verify", extraArgument.root, syntheticID, syntheticBundleSHA, "extra"],
                      reason: arityReason)
        let missingLiveDigest = try fixture("missing-live-digest")
        try rejectCLI("missing-live-digest", ["--liveCanary", missingLiveDigest.root, syntheticID], reason: arityReason)
        let disabledLive = try fixture("disabled-live")
        try rejectCLI("disabled-live", ["--liveCanary", disabledLive.root, syntheticID, syntheticBundleSHA],
                      reason: "live replay requires explicit opt-in")
        try rejectCLI("self-test-missing-scratch", ["--self-test"], reason: "expected --self-test SCRATCH")
        let extraSelfTestArgument = try fixture("self-test-extra-argument")
        try rejectCLI("self-test-extra-argument", ["--self-test", extraSelfTestArgument.root, "extra"],
                      reason: "expected --self-test SCRATCH")

        let invalidIDs = [
            ("empty-id", ""),
            ("short-id", "MoonportTests.SerialTests/liveCanaryIsolatedWorker()"),
            ("foreign-target", syntheticID.replacingOccurrences(of: "liveCanaryIsolatedWorker()", with: "anotherTest()")),
            ("foreign-filename", syntheticID.replacingOccurrences(of: "SnapshotBatteryWorker.swift", with: "Other.swift")),
            ("missing-coordinate", identityStem + "100"),
            ("zero-coordinate", identityStem + "0:5"),
            ("negative-coordinate", identityStem + "100:-5"),
            ("padded-coordinate", identityStem + "100:05"),
            ("overflow-coordinate", identityStem + String(Int.max) + "0:5"),
            ("nondecimal-coordinate", identityStem + "100:５"),
            ("trailing-text", syntheticID + " suffix")
        ]
        for (name, id) in invalidIDs {
            let example = try fixture(name)
            try rejectCLI(name, ["--verify", example.root, id, syntheticBundleSHA], reason: identityReason)
        }
        for (name, digest) in [("short-digest", String(syntheticBundleSHA.dropLast())),
                               ("uppercase-digest", String(repeating: "A", count: 64)),
                               ("nonhex-digest", String(repeating: "g", count: 64))] {
            let example = try fixture(name)
            try rejectCLI(name, ["--verify", example.root, syntheticID, digest], reason: "invalid frozen bundle SHA-256")
        }
        let staleBundle = try fixture("stale-bundle")
        try expect("stale-bundle", verify(staleBundle, digest: String(repeating: "a", count: 64)),
                   status: 2, at: "context bundle pin", reason: "worker context bundle differs from frozen bundle SHA-256")
        print("WSEL \(count) regression cases passed")
    }

    private static func dispositions(_ report: WorkerObject) -> [String] {
        (report["stages"] as? [WorkerObject] ?? []).compactMap { $0["disposition"] as? String }
    }

    private static func verifyParity(_ report: WorkerObject) throws {
        let pairs = report["controlComparisons"] as? [WorkerObject] ?? []
        let stages = report["comparisons"] as? [WorkerObject] ?? []
        try freshRequire(pairs.count == 2 && stages.count == 6 && (pairs + stages).allSatisfy {
            $0["fileEqual"] as? Bool == true && $0["rowEqual"] as? Bool == true
        }, "expected two equal controls and six exact file and row matches")
    }

    private static func verifyStop(_ report: WorkerObject,
                                   dispositions expected: [String] = ["stopped", "unstarted", "unstarted"],
                                   exit: String = "1") throws {
        let terminal = report["terminal"] as? WorkerObject
        let first = terminal?["first"] as? WorkerObject
        let secondary = terminal?["secondary"] as? [WorkerObject]
        let statuses = report["statuses"] as? [WorkerObject] ?? []
        let rawExit = statuses.last(where: { $0["kind"] as? String == "exit"
            && ($0["data"] as? WorkerObject)?["role"] as? String == "helper" })
        try freshRequire(dispositions(report) == expected && first?["phase"] as? String == "detached"
                         && (first?["reason"] as? String)?.contains("captures differ") == true
                         && secondary?.count == 1 && secondary?.first?["phase"] as? String == "detached"
                         && secondary?.first?["reason"] as? String == "Raw directory removal failed"
                         && (rawExit?["data"] as? WorkerObject)?["status"] as? String == exit, "lost stopped evidence or witnessed exit")
    }

    private static func damageLog(_ fault: String, lines: inout [String]) throws {
        let caught = lines.firstIndex(where: { $0.contains(": Caught error: ") })!
        let snap = lines.firstIndex(where: { $0.hasSuffix(": Issue recorded") })!
        let test = lines.firstIndex(where: { $0.hasPrefix("✘ Test liveCanaryIsolatedWorker() failed") })!
        let suite = lines.firstIndex(where: { $0.hasPrefix("✘ Suite SerialTests failed") })!
        let run = lines.firstIndex(where: { $0.hasPrefix("✘ Test run with") })!
        switch fault {
        case "aggregate-only":
            lines = Array(lines.prefix(5)) + ["incidental diagnostic: " + lines[caught].components(separatedBy: "Caught error: ")[1],
                                             lines[run]]
        case "cause-in-other-test":
            lines[caught] = lines[caught].replacingOccurrences(of: "liveCanaryIsolatedWorker()", with: "anotherTest()")
        case "cause-after-body":
            lines.swapAt(caught, test)
        case "missing-caught":
            lines.remove(at: caught)
        case "mismatched-primary":
            lines[caught] = lines[caught].replacingOccurrences(of: "captures differ", with: "different cause")
        case "detached-diagnostic":
            lines.insert("unrelated runtime output", at: snap + 1)
        case "wrong-snap-state":
            lines[snap + 1] = lines[snap + 1].replacingOccurrences(of: BatteryWorkerPlan.raw, with: BatteryWorkerPlan.normal)
        case "missing-test-failure":
            lines.remove(at: test)
        case "missing-suite-failure":
            lines.remove(at: suite)
        case "duplicate-completion":
            lines.insert(lines[test], at: test)
        case "swapped-completion":
            lines.swapAt(test, suite)
        case "mixed-pass":
            lines.insert("✔ Test liveCanaryIsolatedWorker() passed after 0.1 seconds.", at: test)
        case "mixed-skip":
            lines.insert("↷ Test liveCanaryIsolatedWorker() skipped.", at: test)
        case "wrong-issue-count":
            lines[suite] = lines[suite].replacingOccurrences(of: "2 issues", with: "1 issue")
        case "truncated-trailer":
            lines.removeLast()
        case "extra-trailer":
            lines.append("extra trailer")
        case "changed-secondary":
            lines[caught] = lines[caught].replacingOccurrences(of: "Raw directory removal failed", with: "different secondary")
        case "late-occurrence-evidence":
            lines.insert("SNAPSHOT-READINESS\t\(BatteryWorkerPlan.normal)\tcandidate\t12\t2\t1\t1", at: caught)
        case "extra-success-group":
            lines.insert(FreshFormat.processLine, at: caught)
        default:
            throw FreshError("unknown worker regression " + fault)
        }
    }
}
