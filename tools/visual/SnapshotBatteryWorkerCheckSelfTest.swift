import Darwin
import Foundation

enum SnapshotBatteryWorkerCheckSelfTest {
    private struct Fixture {
        let root: String
        let fault: String
        let pid: Int
        let run = uuid()
        let generation = uuid()
        let launch = uuid()
        let ids = [uuid(), uuid(), uuid()]
        let controlIDs = [uuid(), uuid(), uuid(), uuid()]
        let cwd = "/private/tmp/synthetic-rig"
        let helper = "/private/tmp/synthetic-toolchain/swiftpm-testing-helper"
        let bundle = "/private/tmp/synthetic-rig/MoonportTests"
        let comparator = "/private/tmp/synthetic-rig/vbtool"
        let selector = "^" + NSRegularExpression.escapedPattern(for: "MoonportTests.SerialTests/liveCanaryIsolatedWorker()") + "$"
        let helperSHA = String(repeating: "1", count: 64)
        let bundleSHA = String(repeating: "2", count: 64)
        let compareSHA = String(repeating: "3", count: 64)
        let locale = "SNAPSHOT-ENV: current=en_US autoupdating=en_US languages=[\"en-US\"] time=3:00 AM date=01.01.1970 firstWeekday=1 decimal=. grouping=,"
        var witness: [WorkerObject] = []
        var channel: [WorkerObject] = []
        var sequence = 0
        var planSHA = ""
        var context = ""
        var home: String { root + "/worker-home" }
        var out: String { root + "/worker" }
        var frameworks: String { cwd + "/Library/Frameworks:" + cwd + "/Library/PrivateFrameworks" }
        var libraries: String { cwd + "/usr/lib" }

        mutating func write() throws -> Data {
            try mkdir(root)
            try mkdir(out)
            try mkdir(root + "/guards")
            let source = tsv(["Package.swift", "Sources/Moonport/App.swift", "Tests/MoonportTests/SnapshotBatteryWorker.swift",
                              "Tests/MoonportTests/SnapshotBatteryWorkerOfflineTests.swift", "Tests/MoonportTests/SnapshotBatteryWorkerStage.swift",
                              "Tests/MoonportTests/SnapshotBatteryWorkerBoundary.swift", "Tests/MoonportTests/SnapshotBatteryWorkerBoundaryTests.swift",
                              "Tests/MoonportTests/SnapshotSupport.swift", "tools/visual/vbtool.swift"].sorted().map {
                [freshSHA(Data(($0 == "Package.swift" && fault == "sealed-rewrite" ? "rewritten package" : $0).utf8)), $0]
            })
            let references = tsv([BatteryWorkerPlan.raw + ".png", BatteryWorkerPlan.normal + ".png", "manifest.txt"].sorted().map {
                [freshSHA(Data($0.utf8)), "Tests/Snapshots/" + $0]
            })
            let values = ["host", "account", "macOS", "xcode", "swift", helper, helperSHA, "swiftpm-testing-helper", "2x",
                          "0", "0", "-", "-", "en_US", "-", frameworks, libraries, FreshFormat.pins, "candidate", "0",
                          "channel_tolerance=24 max_changed_pixels=0", FreshFormat.processLine, locale, FreshFormat.pinLine, FreshFormat.restoreLine]
            let env = tsv(zip(FreshFormat.environmentKeys, values).map { [$0.0, $0.1] })
            let row = tsv([[run, freshSHA(source), bundleSHA, compareSHA, freshSHA(references), freshSHA(env)]])
            context = freshSHA(row)
            try file("source.tsv", source)
            try file("references.tsv", references)
            try file("context.tsv", row)
            try file("environment.tsv", env)
            let items: [WorkerObject] = BatteryWorkerPlan.order.enumerated().map { index, state in
                ["ordinal": index + 1, "occurrence": ids[index], "state": state]
            }
            let controls: [WorkerObject] = BatteryWorkerPlan.controls.enumerated().map { index, control in
                ["launch": controlIDs[index], "home": root + "/control-home-\(index + 1)", "out": root + "/control-\(index + 1)",
                 "state": control.0, "side": control.1]
            }
            var planControls = controls
            if fault == "path-collision" { planControls[1]["out"] = planControls[0]["out"] }
            if fault == "path-escape" { planControls[1]["out"] = "/private/tmp/other-run" }
            let plan = try BatteryWorkerJSON.frame(["version": 1, "run": run, "context": context, "request": "draw-v1",
                                                    "selector": SnapshotBatteryWorkerCheckRegression.fixtureSelector(selector, fault: fault, plan: true), "launch": launch, "slot": 1, "generation": generation,
                                                    "attempt": 1, "theme": "dark", "batch": 1, "home": home, "out": out,
                                                    "items": items, "controls": planControls])
            planSHA = freshSHA(plan)
            try file("plan.json", plan)
            for control in controls {
                var reservation = control
                let key = reservation.removeValue(forKey: "launch") as! String
                reservation["planSHA"] = planSHA
                record("reserve", key, nil, reservation)
            }
            record("reserve", launch, nil, ["home": home, "out": out, "state": NSNull(), "side": NSNull(), "planSHA": planSHA])
            for (index, control) in controls.enumerated() {
                let key = controlIDs[index]
                let state = control["state"] as! String
                let home = control["home"] as! String
                let output = control["out"] as! String
                try mkdir(home)
                try mkdir(output)
                let temporary = root + "/control-tmp-\(index + 1)"
                try mkdir(temporary)
                let guardProof = try guardRecord(key)
                spawnHelper(key, pid: 10001 + index, home: home, output: output, temporary: temporary, state: state)
                record("exit", key, nil, ["role": "helper", "pid": 10001 + index, "status": "0"])
                let log = controlLog(state)
                let rewritten = fault == "sealed-rewrite" ? log.replacingOccurrences(of: "◇ Test contentStates() started.\n",
                    with: "◇ Test contentStates() started.\nrewritten ambient diagnostic\n") : log
                try file(rel(output) + "/swift-test.log", Data(rewritten.utf8))
                let childProof = try publish("swift-test.log", rel(output) + "/swift-test.log", key, nil)
                var artifacts = try renderFiles(output: output, state: state, ordinal: nil, key: key, id: nil).1
                artifacts += try comparison(output: output, state: state, ordinal: nil, key: key, id: nil)
                record("close", key, nil, ["artifacts": [guardProof, childProof] + artifacts])
            }
            try mkdir(home)
            try mkdir(root + "/worker-tmp")
            let guardProof = try guardRecord(launch)
            spawnHelper(launch, pid: pid, home: home, output: out, temporary: root + "/worker-tmp", state: nil)
            try inject(plan, direction: "to-worker", id: nil)
            try inject(BatteryWorkerJSON.frame(["planSHA": planSHA]), direction: "to-worker", id: nil)
            if fault != "missing-body" { try event("body", item: nil, data: [:]) }
            var stages: [(String, String, String, [WorkerObject])] = []
            var log = logHeader(worker: true)
            let cut = Int(fault.replacingOccurrences(of: "cut-", with: ""))
            let stop = ["witnessed-stop", "stop-and-invalid"].contains(fault)
            let limit = cut == 0 ? 0 : cut == nil && !stop ? 3 : 1
            for index in 0..<limit {
                let ordinal = index + 1
                if fault == "missing-final" && ordinal == 3 { break }
                let itemID = ids[index]
                let state = BatteryWorkerPlan.order[index]
                var item = items[index]
                item["theme"] = "dark"
                item["prefix"] = Array(ids.prefix(index))
                if fault == "prefix" && ordinal == 2 { item["prefix"] = [ids[2]] }
                if fault != "missing-start" || ordinal != 2 { try event("start", item: item, data: [:]) }
                if fault == "duplicate-start" && ordinal == 2 { try event("start", item: item, data: [:]) }
                if fault != "missing-permission" || ordinal != 2 { try reply("begin", id: itemID) }
                let path = out + "/\(run)/\(generation)/1/\(itemID)"
                if stop {
                    try mkdir(path + "/current", parents: true)
                    for hook in WorkerReplay.hookOrder(state).prefix(while: { $0 != "willWrite" }) {
                        let observations = try observed(hook: hook, output: path, index: index, state: state)
                        try event("phase", item: item, data: ["hook": hook, "observations": observations])
                    }
                    let prefix = workerLog(state, index: index, path: path).components(separatedBy: trial(state))
                    log += prefix[0] + prefix[1].components(separatedBy: "BATTERY-RAW-REMOVE")[0]
                    try FileManager.default.removeItem(atPath: path + "/current")
                    try FileManager.default.removeItem(atPath: path)
                    break
                }
                try mkdir(path + "/current", parents: true)
                if cut == 1 {
                    let observed = try observed(hook: "setup", output: path, index: index, state: state)
                    try event("phase", item: item, data: ["hook": "setup", "observations": observed])
                    break
                }
                let (proofs, publications) = try renderFiles(output: path, state: state, ordinal: ordinal, key: launch, id: itemID)
                for hook in WorkerReplay.hookOrder(state) {
                    let observations = try observed(hook: hook, output: path, index: index, state: state)
                    try event("phase", item: item, data: ["hook": hook, "observations": observations])
                }
                if cut == 2 { break }
                let sample: WorkerObject = ["source": "proc_pid_rusage/RUSAGE_INFO_V0/ri_phys_footprint", "pid": pid,
                                             "ordinal": ordinal, "status": 0, "bytes": 1234, "errno": NSNull()]
                let counts = ["attach": 1, "admit": 1, "bodies": 3, "retiredBodies": 0, "callbackCalls": 1, "survivors": 0,
                              "poolDrains": 2, "fixtureCleanups": 1, "leaves": 1]
                var currentProof = proofs
                if fault == "proof" && ordinal == 2 { currentProof[0]["length"] = 1 }
                if fault == "old-first-a" && ordinal == 3 {
                    currentProof[0]["inode"] = try identity(stages[0].0 + "/current/" + state + ".png").1
                }
                let data: WorkerObject = ["hooks": WorkerReplay.hookOrder(state), "files": currentProof,
                                          "sample": sample, "counts": counts, "retire": ordinal == 3,
                                          "retirementTurns": ordinal == 3 ? 3 : 0]
                try event("ready", item: item, data: data)
                if fault == "duplicate-ready" && ordinal == 2 { try event("ready", item: item, data: data) }
                for publication in publications { record("artifact", launch, itemID, publication) }
                if fault != "late-receipt" || ordinal != 2 { try reply("observed", id: itemID) }
                stages.append((path, state, itemID, publications))
                log += workerLog(state, index: index, path: path)
            }
            if stop {
                let primary = "snapshot readiness comparing samples at 3 ns: captures differ (last difference: guarded PNG bytes differ)"
                let secondary = "Raw directory removal failed"
                try event("terminal", item: nil, data: ["result": "stopped", "first": ["phase": "detached", "reason": primary],
                                                        "secondary": [["phase": "detached", "reason": secondary]]])
                log += "✘ Test liveCanaryIsolatedWorker() recorded an issue at SnapshotSupport.swift:316:17: Issue recorded\n"
                    + "↳ \(BatteryWorkerPlan.raw): snapshot failed, run stopped: \(primary)\n"
                    + "BATTERY-CLEANUP \(BatteryWorkerPlan.raw) secondary: \(secondary)\n"
                    + FreshFormat.restoreLine + "\n"
                    + "✘ Test liveCanaryIsolatedWorker() recorded an issue at SnapshotBatteryWorker.swift:380:10: Caught error: detached: \(primary); detached: \(secondary)\n"
                    + "✘ Test liveCanaryIsolatedWorker() failed after 0.1 seconds with 2 issues.\n"
                    + "✘ Suite SerialTests failed after 0.1 seconds with 2 issues.\n"
                    + "✘ Test run with 1 test in 1 suite failed after 0.1 seconds with 2 issues.\n"
                if fault == "stop-and-invalid" { log = "wrong log\n" }
            } else if cut == nil {
                try event("terminal", item: nil, data: ["result": "complete", "first": NSNull(), "secondary": []] as WorkerObject)
                log += "✔ Test liveCanaryIsolatedWorker() passed after 0.1 seconds.\n"
                    + "✔ Suite SerialTests passed after 0.1 seconds.\n✔ Test run with 1 test in 1 suite passed after 0.1 seconds.\n"
                if fault == "malformed-log" { log.removeLast() }
                if fault == "unrelated-case" { log = log.replacingOccurrences(of: "liveCanaryIsolatedWorker", with: "anotherTest") }
                if fault == "skipped-case" { log = log.replacingOccurrences(of: "started.\nSNAPSHOT-ENV", with: "skipped.\nSNAPSHOT-ENV") }
            }
            record("exit", launch, nil, ["role": "helper", "pid": pid, "status": stop ? "1" : cut == nil ? "0" : "signal:15"])
            try file("swift-test.log", Data(log.utf8))
            let workerLog = try publish("swift-test.log", "swift-test.log", launch, nil)
            for (index, stage) in stages.enumerated() {
                var artifacts = stage.3
                if cut == nil {
                    artifacts += try comparison(output: stage.0, state: stage.1, ordinal: index + 1, key: launch, id: stage.2)
                }
                record("close", launch, stage.2, ["artifacts": artifacts])
            }
            record("close", launch, nil, ["artifacts": [guardProof, workerLog]])
            try file("witness.jsonl", jsonl(witness))
            let transcript = try jsonl(channel)
            if cut == nil { try file("channel.jsonl", transcript) }
            try substitute(stages)
            return transcript
        }

        private func mkdir(_ path: String, parents: Bool = false) throws {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: parents)
        }

        private func rel(_ path: String) -> String { String(path.dropFirst(root.count + 1)) }

        private func file(_ path: String, _ data: Data) throws {
            try data.write(to: URL(fileURLWithPath: root + "/" + path), options: .withoutOverwriting)
        }

        private func tsv(_ rows: [[String]]) -> Data {
            Data(rows.map { $0.joined(separator: "\t") + "\n" }.joined().utf8)
        }

        private func jsonl(_ rows: [WorkerObject]) throws -> Data {
            try rows.reduce(into: Data()) { $0.append(try BatteryWorkerJSON.frame($1)) }
        }

        private mutating func record(_ kind: String, _ launch: String, _ id: String?, _ data: WorkerObject) {
            witness.append(["seq": witness.count + 1, "kind": kind, "launch": launch,
                            "occurrence": id.map { $0 as Any } ?? NSNull(), "data": data])
        }

        private mutating func guardRecord(_ key: String) throws -> WorkerObject {
            record("guard", key, nil, ["status": "0", "phase": "preflight", "reason": "approved synthetic preflight"])
            let path = "guards/" + key + ".log"
            try file(path, Data("synthetic guard passed\n".utf8))
            return try publish("guard.log", path, key, nil)
        }

        private mutating func spawnHelper(_ key: String, pid: Int, home: String, output: String, temporary: String, state: String?) {
            var env = ["CFFIXED_USER_HOME": home, "TMPDIR": temporary, "DYLD_FRAMEWORK_PATH": frameworks,
                       "DYLD_LIBRARY_PATH": libraries, "MACDASH_LIVE": state == nil ? "1" : "0",
                       "MACDASH_SNAPSHOT_READINESS": "candidate"]
            if let state {
                env["MACDASH_SNAPSHOTS"] = output
                env["MACDASH_SNAPSHOTS_ONLY"] = state
            } else {
                env["MACDASH_BATTERY_WORKER"] = "draw-v1"
                env["MACDASH_WORKER_FD"] = "7"
            }
            let args = ["swiftpm-testing-helper", "--test-bundle-path", bundle, "--skip-build", "--filter", state == nil ? SnapshotBatteryWorkerCheckRegression.fixtureSelector(selector, fault: fault, plan: false) : "SnapshotTests"]
                + (state == nil ? ["--no-parallel"] : []) + [bundle, "--testing-library", "swift-testing"] + FreshFormat.pinTokens
            record("spawn", key, nil, ["role": "helper", "pid": pid, "cwd": cwd, "argv": args, "environment": env,
                                       "executable": helper, "executableSHA": helperSHA, "bundleSHA": bundleSHA])
        }

        private mutating func inject(_ bytes: Data, direction: String, id: String?) throws {
            channel.append(["direction": direction, "bytes": bytes.base64EncodedString()])
            record("channel", launch, id, ["record": channel.count, "direction": direction, "sha256": freshSHA(bytes)])
        }

        private mutating func event(_ name: String, item: WorkerObject?, data: WorkerObject) throws {
            sequence += 1
            let changed = item?["ordinal"] as? Int == 2 && name == "start"
            let frame: WorkerObject = ["event": name, "seq": sequence, "request": "draw-v1", "planSHA": planSHA,
                                       "pid": changed && fault == "pid" ? pid + 1 : pid, "run": run, "launch": launch,
                                       "slot": 1, "generation": changed && fault == "generation" ? uuid() : generation,
                                       "attempt": 1, "batch": 1, "context": changed && fault == "context" ? helperSHA : context,
                                       "item": item.map { $0 as Any } ?? NSNull(), "data": data]
            try inject(BatteryWorkerJSON.frame(frame), direction: "from-worker", id: item?["occurrence"] as? String)
        }

        private mutating func reply(_ type: String, id: String) throws {
            try inject(BatteryWorkerJSON.frame(["reply": type, "seq": sequence, "planSHA": planSHA, "pid": pid,
                                               "generation": generation, "occurrence": id]), direction: "to-worker", id: id)
        }

        private func identity(_ path: String) throws -> (Int, UInt64, Int64) {
            var info = stat()
            try freshRequire(lstat(path, &info) == 0, "cannot read synthetic identity " + path)
            return (Int(info.st_dev), info.st_ino, info.st_size)
        }

        private func proof(_ path: String, role: String) throws -> WorkerObject {
            let full = root + "/" + path
            let (device, inode, size) = try identity(full)
            let sha = try freshSHA(Data(contentsOf: URL(fileURLWithPath: full)))
            return ["role": role, "path": path, "device": device, "inode": inode, "length": size, "sha256": sha]
        }

        private mutating func publish(_ role: String, _ path: String, _ key: String, _ id: String?) throws -> WorkerObject {
            let binding = try proof(path, role: role)
            record("artifact", key, id, binding)
            return binding
        }

        private mutating func renderFiles(output: String, state: String, ordinal: Int?, key: String,
                                          id: String?) throws -> ([WorkerObject], [WorkerObject]) {
            let base = rel(output)
            if ordinal == nil { try mkdir(output + "/current") }
            let name = "current/" + state + ".png"
            let extra = (fault == "file-only" && ordinal == 2) || fault == "sealed-rewrite"
                || (fault == "control-drift" && output == root + "/control-2")
                ? chunk("tEXt", Array("note\0other".utf8)) : []
            let bytes = fault == "invalid-identical" ? Data([1, 2, 3]) : png(state == BatteryWorkerPlan.raw ? 40 : 20, extra: extra)
            try file(base + "/" + name, bytes)
            if fault == "extra-png" && ordinal == 2 { try file(base + "/current/extra.png", bytes) }
            try file(base + "/rendered.tsv", Data((state + "\tok\n" + FreshFormat.footer(state)).utf8))
            try file(base + "/timing.txt", Data("render_seconds: 0.0\n".utf8))
            var ready: [WorkerObject] = []
            var published: [WorkerObject] = []
            for (role, path) in [("png", name), ("rendered.tsv", "rendered.tsv"), ("timing.txt", "timing.txt")] {
                let proof = if ordinal == nil {
                    try publish(role, base + "/" + path, key, id)
                } else {
                    try self.proof(base + "/" + path, role: role)
                }
                published.append(proof)
                var worker = proof
                worker.removeValue(forKey: "role")
                worker["path"] = path
                ready.append(worker)
            }
            return (ready, published)
        }

        private mutating func comparison(output: String, state: String, ordinal: Int?, key: String, id: String?) throws -> [WorkerObject] {
            let child = (ordinal.map { 12000 + $0 } ?? 11000 + controlIDs.firstIndex(of: key)!)
            let base = rel(output)
            let hasComparator = fault != "missing-comparator" || ordinal != 2
            if hasComparator {
                record("spawn", key, id, ["role": "comparator", "pid": child, "cwd": cwd,
                                         "argv": [comparator, "snap-compare", "--out", output, "--ref", cwd + "/Tests/Snapshots"],
                                         "environment": [String: String](), "executable": comparator,
                                         "executableSHA": compareSHA, "bundleSHA": NSNull()])
                let status = fault == "comparator-exit" && ordinal == 2 ? "3" : "0"
                record("exit", key, id, ["role": "comparator", "pid": child, "status": status])
                record("compare", key, id, ["pid": child, "status": status])
            }
            try mkdir(output + "/diff")
            let changed = fault == "row-only" && ordinal == 2
            let columns = [state, "n/a", "0", "-", "-", changed ? "2.0000" : "0.0000", "0 px", changed ? "CHANGED" : "same", "-"]
            let body = (fault == "columns" && ordinal == 2 ? Array(columns.dropLast()) : columns).joined(separator: "\t")
            let results = FreshFormat.columns.joined(separator: "\t") + "\n" + body + "\n" + FreshFormat.footer(state)
            let final = fault == "missing-lf" && ordinal == 2 ? String(results.dropLast()) : results
            try file(base + "/results.tsv", Data(final.utf8))
            try file(base + "/compare.log", Data())
            var artifacts = [try publish("results.tsv", base + "/results.tsv", key, id),
                             try publish("compare.log", base + "/compare.log", key, id)]
            if changed {
                let mask = base + "/diff/" + state + ".png"
                try file(mask, png(80))
                artifacts.append(try publish("mask", mask, key, id))
            }
            return artifacts
        }

        private func raw(_ index: Int) -> (String, String) {
            let suffix = "\(pid).\(ids[index])"
            return ("MoonportTests.settings." + suffix, root + "/worker-tmp/md-snap-batraw-" + suffix)
        }

        private func observed(hook: String, output: String, index: Int, state: String) throws -> WorkerObject {
            let isRaw = state == BatteryWorkerPlan.raw
            switch hook {
            case "setup":
                let attempt = URL(fileURLWithPath: output).deletingLastPathComponent().path
                let chain = [out, out + "/" + run, out + "/" + run + "/" + generation, attempt, output, output + "/current"]
                let directories: [WorkerObject] = try chain.map { path in
                    let (device, inode, _) = try identity(path)
                    return ["path": path, "device": device, "inode": inode]
                }
                return ["overlay": true, "localePinned": true, "homeVerified": true, "directories": directories]
            case "didEnter": return ["state": state, "seed": "en", "forced": true]
            case "willPrepare": return ["state": state, "sharedEffective": false, "sharedStored": "nil"]
            case "didBuild": return ["state": state]
            case "willSeed": return ["role": isRaw ? "raw" : "normal", "language": "en"]
            case "didSeed": return ["directory": output + "/content-" + uuid() + "/" + uuid(), "sharedSettings": true]
            case "didPrepare":
                let owner: WorkerObject = ["suite": raw(index).0, "directory": raw(index).1, "device": 1, "inode": 80000 + index,
                                           "stored": true, "privateSettings": true]
                return ["state": state, "models": 1, "display": "en", "raw": isRaw ? owner as Any : NSNull()]
            case "didPlace": return ["state": state, "appearance": "dark", "scale": 2, "attached": true, "visible": false,
                                     "trial": "candidate", "sentinelLive": true]
            case "detached": return ["bodies": 3, "hostRemoved": true, "windowClosed": true]
            case "willWrite": return ["trialRestored": true]
            case "fixtureCleanup": return ["rawRemoved": isRaw, "suiteCleared": isRaw]
            case "willRestore": return ["poolDrained": true, "sentinelLive": true, "appearance": "dark", "survivors": 0]
            case "didLeave": return ["state": state, "poolDrained": true, "appearanceRestored": true, "rawRestored": true,
                                     "effectiveRestored": true, "callbackCalls": 1]
            case "dispatch": return ["familyDisposal": true]
            case "cleanup": return ["scrollerRestored": true, "survivors": 0, "callbackCalls": 1, "bodies": 3, "retiredBodies": 0]
            default: return [:]
            }
        }

        private func logHeader(worker: Bool) -> String {
            "◇ Test run started.\n↳ Testing Library Version: 2403\n↳ Target Platform: arm64e-apple-macos14.0\n"
                + (worker ? "◇ Suite SerialTests started.\n◇ Test liveCanaryIsolatedWorker() started.\n" : "")
        }

        private func trial(_ state: String) -> String {
            "SNAPSHOT-READINESS\t" + state + "\tcandidate\t12\t2\t1\t1\n"
        }

        private func controlLog(_ state: String) -> String {
            var log = logHeader(worker: false)
            for suite in FreshLog.suites { log += "◇ Suite \(suite) started.\n" }
            log += "◇ Test contentStates() started.\n"
            log += [FreshFormat.processLine, locale, FreshFormat.pinLine].joined(separator: "\n") + "\n"
            log += trial(state) + FreshFormat.restoreLine + "\n✔ Test contentStates() passed after 0.1 seconds.\n"
            for name in FreshLog.owners.keys.sorted() where name != "contentStates()" {
                log += "◇ Test \(name) started.\n✔ Test \(name) passed after 0.1 seconds.\n"
            }
            for suite in FreshLog.suites.reversed() { log += "✔ Suite \(suite) passed after 0.1 seconds.\n" }
            return log + "✔ Test run with 8 tests in 4 suites passed after 0.1 seconds.\n"
        }

        private func workerLog(_ state: String, index: Int, path: String) -> String {
            let raw = state == BatteryWorkerPlan.raw
            let owner = self.raw(index)
            var log = [FreshFormat.processLine, locale, FreshFormat.pinLine].joined(separator: "\n") + "\n"
            log += "BATTERY-SHARED-RAW prepare \(state) effective=false stored=nil\n"
            if raw {
                log += "BATTERY-RAW-SETTINGS suite=\(owner.0) effective=true\n"
                log += "BATTERY-RAW-ACQUIRE suite=\(owner.0) directory=\(owner.1) type=16384 device=1 inode=\(80000 + index) stored=Optional(1)\n"
            }
            log += trial(state)
            if raw {
                log += "BATTERY-RAW-BEFORE-REMOVE suite=\(owner.0) directory=\(owner.1) type=16384 device=1 inode=\(80000 + index) stored=Optional(1)\n"
                log += "BATTERY-RAW-REMOVE suite=\(owner.0) directory=\(owner.1) stored=nil\n"
            }
            return log + FreshFormat.restoreLine + "\n"
                + "BATTERY-WORKER-FOOTPRINT source=proc_pid_rusage/RUSAGE_INFO_V0/ri_phys_footprint pid=\(pid) ordinal=\(index + 1) status=0 bytes=1234 errno=-\n"
        }

        private func substitute(_ stages: [(String, String, String, [WorkerObject])]) throws {
            let fm = FileManager.default
            guard stages.count == 3 else { return }
            let stage = stages[1]
            let png = stage.0 + "/current/" + stage.1 + ".png"
            if fault == "symlink" || fault == "hard-link" || fault == "entry-replaced" {
                try fm.moveItem(atPath: png, toPath: root + "/old-entry")
                if fault == "symlink" {
                    try fm.createSymbolicLink(atPath: png, withDestinationPath: root + "/old-entry")
                } else if fault == "hard-link" {
                    try fm.linkItem(atPath: root + "/old-entry", toPath: png)
                } else {
                    try fm.copyItem(atPath: root + "/old-entry", toPath: png)
                }
            }
            if fault == "parent-replaced" {
                try fm.moveItem(atPath: stage.0, toPath: root + "/old-stage")
                try mkdir(stage.0)
                for file in try fm.contentsOfDirectory(atPath: root + "/old-stage") {
                    try fm.moveItem(atPath: root + "/old-stage/" + file, toPath: stage.0 + "/" + file)
                }
            }
            if fault == "extra-stage" { try mkdir(URL(fileURLWithPath: stage.0).deletingLastPathComponent().path + "/" + uuid()) }
        }
    }

    private static func uuid() -> String { UUID().uuidString.lowercased() }

    static func run(_ scratch: String, output: FileHandle) throws -> Int32 {
        _ = try FreshDirectory(path: scratch)
        let example = scratch + "/wire-example"
        var fixture = Fixture(root: example, fault: "", pid: 16661)
        _ = try fixture.write()
        let (report, status) = try WorkerVerifier(root: example, live: false, testID: SnapshotBatteryWorkerCheckRegression.syntheticID, bundleSHA: SnapshotBatteryWorkerCheckRegression.syntheticBundleSHA).verify()
        try freshRequire(status == 0, "complete synthetic witness failed: \(String(describing: report["errors"]))")
        let comparisons = report["comparisons"] as? [WorkerObject] ?? []
        try freshRequire(comparisons.count == 6 && comparisons.allSatisfy { $0["fileEqual"] as? Bool == true
                         && $0["rowEqual"] as? Bool == true } && report["committed"] as? Int == 0, "parity totals")
        let proofRows = (report["controls"] as? [WorkerObject] ?? []) + (report["stages"] as? [WorkerObject] ?? [])
        try freshRequire(proofRows.count == 7 && proofRows.allSatisfy { $0["readinessSamples"] as? Int == 2 },
                         "wrong observed readiness sample counts")
        let bad = ["malformed-log", "unrelated-case", "skipped-case", "missing-body", "missing-start", "duplicate-start",
                   "missing-permission", "pid", "generation", "context", "prefix", "late-receipt", "duplicate-ready",
                   "missing-final", "extra-stage", "old-first-a", "symlink", "hard-link", "entry-replaced", "parent-replaced",
                   "proof", "extra-png", "invalid-identical", "missing-lf", "columns", "comparator-exit", "missing-comparator",
                   "path-collision", "path-escape", "control-drift"]
        for fault in bad + ["file-only", "row-only"] {
            var mutated = Fixture(root: scratch + "/" + fault, fault: fault, pid: 16662)
            _ = try mutated.write()
            let (report, status): (WorkerObject, Int32)
            if ["path-collision", "path-escape"].contains(fault) {
                let capture = Pipe()
                let result = SnapshotBatteryWorkerCheck.run(["--verify", mutated.root, SnapshotBatteryWorkerCheckRegression.syntheticID, SnapshotBatteryWorkerCheckRegression.syntheticBundleSHA], environment: [:], output: capture.fileHandleForWriting)
                try capture.fileHandleForWriting.close()
                let reportData = try capture.fileHandleForReading.readToEnd() ?? Data()
                (report, status) = (try BatteryWorkerJSON.object(reportData), result)
            } else {
                (report, status) = try WorkerVerifier(root: mutated.root, live: false, testID: SnapshotBatteryWorkerCheckRegression.syntheticID, bundleSHA: SnapshotBatteryWorkerCheckRegression.syntheticBundleSHA).verify()
            }
            let expected: Int32 = ["file-only", "row-only"].contains(fault) ? 1 : 2
            try freshRequire(status == expected, "\(fault): expected \(expected), got \(status): \(String(describing: report["errors"]))")
            if expected == 1 {
                let differences = (report["comparisons"] as? [WorkerObject] ?? []).filter {
                    $0["fileEqual"] as? Bool == false || $0["rowEqual"] as? Bool == false
                }
                try freshRequire(differences.count == 2, "both control comparisons must report \(fault)")
                for difference in differences {
                    try freshRequire(difference["fileEqual"] as? Bool == (fault == "row-only")
                                     && difference["rowEqual"] as? Bool == (fault == "file-only"), "comparison channels conflated")
                    if fault == "file-only" {
                        try freshRequire((difference["pngDifference"] as? WorkerObject)?["kind"] as? String == "equal-decoded-pixels",
                                         "encoding-only file difference not preserved")
                    } else {
                        try freshRequire(difference["differingColumns"] as? [String] == ["diff_pct", "verdict"], "wrong row difference columns")
                    }
                }
            }
        }
        for cut in 0...3 { try interrupted(scratch: scratch, cut: cut) }
        for name in ["witnessed-stop", "stop-and-invalid"] {
            var stopped = Fixture(root: scratch + "/" + name, fault: name, pid: 16663)
            _ = try stopped.write()
            let (report, status) = try WorkerVerifier(root: stopped.root, live: false, testID: SnapshotBatteryWorkerCheckRegression.syntheticID, bundleSHA: SnapshotBatteryWorkerCheckRegression.syntheticBundleSHA).verify()
            let terminal = report["terminal"] as? WorkerObject
            let first = terminal?["first"] as? WorkerObject
            let secondary = terminal?["secondary"] as? [WorkerObject]
            let dispositions = (report["stages"] as? [WorkerObject])?.compactMap { $0["disposition"] as? String }
            try freshRequire(status == (name == "witnessed-stop" ? 1 : 2)
                             && (first?["reason"] as? String)?.contains("captures differ") == true
                             && secondary?.first?["reason"] as? String == "Raw directory removal failed"
                             && dispositions == ["stopped", "unstarted", "unstarted"],
                             "first or secondary cause lost on \(name)")
        }
        let regressionCount = try SnapshotBatteryWorkerCheckRegression.run(scratch: scratch) { root, fault in
            var source = Fixture(root: root, fault: fault, pid: 16665)
            _ = try source.write()
        }
        try output.write(contentsOf: Data("IW1/IW3/IW4 \(regressionCount) regression cases passed\n".utf8))
        let seal = try independentSeal(example)
        try seal.write(to: URL(fileURLWithPath: scratch + "/wire-example.seal.json"), options: .withoutOverwriting)
        let rereadSeal = try independentSeal(example)
        try freshRequire(seal == rereadSeal, "replaying changed the frozen evidence")
        var rewritten = Fixture(root: scratch + "/sealed-rewrite", fault: "sealed-rewrite", pid: 16664)
        _ = try rewritten.write()
        let (_, rewrittenStatus) = try WorkerVerifier(root: rewritten.root, live: false, testID: SnapshotBatteryWorkerCheckRegression.syntheticID, bundleSHA: SnapshotBatteryWorkerCheckRegression.syntheticBundleSHA).verify()
        let originalDigests = try BatteryWorkerJSON.object(seal)
        let derivative = try BatteryWorkerJSON.object(independentSeal(rewritten.root))
        let normal = BatteryWorkerPlan.normal
        for path in ["source.tsv", "context.tsv", "control-1/swift-test.log", "control-1/current/" + normal + ".png", "witness.jsonl"] {
            let original = originalDigests[path] as? WorkerObject
            let substituted = derivative[path] as? WorkerObject
            try freshRequire(original?["sha256"] as? String != substituted?["sha256"] as? String,
                             "independent frozen digest accepted jointly rewritten \(path)")
        }
        try freshRequire(rewrittenStatus == 0, "rewritten derivative should be internally consistent before independent reconciliation")
        let sink = try FileHandle(forReadingFrom: URL(fileURLWithPath: example + "/plan.json"))
        defer { try? sink.close() }
        try freshRequire(SnapshotBatteryWorkerCheck.run(["--verify", example, SnapshotBatteryWorkerCheckRegression.syntheticID, SnapshotBatteryWorkerCheckRegression.syntheticBundleSHA], environment: [:], output: sink) == 2,
                         "stdout failure did not override successful replay")
        let reject = Pipe()
        try freshRequire(SnapshotBatteryWorkerCheck.run(["--liveCanary", example, SnapshotBatteryWorkerCheckRegression.syntheticID, SnapshotBatteryWorkerCheckRegression.syntheticBundleSHA], environment: [:], output: reject.fileHandleForWriting) == 2,
                         "live replay was enabled without opt-in")
        try reject.fileHandleForWriting.close()
        let live = try reject.fileHandleForReading.readToEnd() ?? Data()
        try freshRequire((try BatteryWorkerJSON.object(live))["status"] as? Int == 2, "missing disabled live report")
        try output.write(contentsOf: Data(("BATTERY-WORKER-SELF-TEST 1 complete, \(bad.count) invalid, 2 unequal, "
                                          + "4 interrupted, 2 stopped, 2 command controls, 1 independent seal; six file and six row matches, zero commits\n"
                                          + "wire-example=\(example)\n").utf8))
        return 0
    }

    private static func independentSeal(_ root: String) throws -> Data {
        let prefix = URL(fileURLWithPath: root)
        let witness = try Data(contentsOf: prefix.appendingPathComponent("witness.jsonl"))
        var names = Set(["plan.json", "context.tsv", "source.tsv", "references.tsv", "environment.tsv", "channel.jsonl", "witness.jsonl"])
        for line in witness.split(separator: 10) {
            guard let record = try JSONSerialization.jsonObject(with: Data(line)) as? WorkerObject,
                  record["kind"] as? String == "artifact", let data = record["data"] as? WorkerObject,
                  let path = data["path"] as? String else { continue }
            names.insert(path)
        }
        var manifest: WorkerObject = [:]
        for name in names.sorted() {
            let path = prefix.appendingPathComponent(name)
            let bytes = try Data(contentsOf: path)
            var info = stat()
            try freshRequire(lstat(path.path, &info) == 0 && info.st_size == bytes.count, "unproved independent file size")
            manifest[name] = ["device": info.st_dev, "inode": info.st_ino, "length": bytes.count, "sha256": freshSHA(bytes)]
        }
        return try BatteryWorkerJSON.frame(manifest)
    }

    private static func interrupted(scratch: String, cut: Int) throws {
        let input = Pipe()
        let output = Pipe()
        let peer = Process()
        peer.executableURL = URL(fileURLWithPath: "/bin/cat")
        peer.standardInput = input
        peer.standardOutput = output
        try peer.run()
        var reaped = false
        defer {
            if !reaped { peer.terminate(); peer.waitUntilExit() }
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
        }
        var fixture = Fixture(root: scratch + "/cut-\(cut)", fault: "cut-\(cut)", pid: Int(peer.processIdentifier))
        var sent = try fixture.write()
        sent.append(contentsOf: "{\"direction\":\"from-worker\"".utf8)
        var received = Data()
        // Alternate writes and reads so a full pipe cannot deadlock the synthetic exchange.
        for offset in stride(from: 0, to: sent.count, by: 1024) {
            let length = min(sent.count - offset, 1024)
            try input.fileHandleForWriting.write(contentsOf: sent[offset..<(offset + length)])
            while received.count < offset + length {
                let size = offset + length - received.count
                guard let bytes = try output.fileHandleForReading.read(upToCount: size), !bytes.isEmpty else {
                    throw FreshError("lost synthetic peer before cut")
                }
                received.append(bytes)
            }
        }
        peer.terminate()
        peer.waitUntilExit()
        reaped = true
        try freshRequire(peer.terminationReason == .uncaughtSignal && peer.terminationStatus == SIGTERM && received == sent,
                         "synthetic cut did not retain real partial bytes and exit")
        try received.write(to: URL(fileURLWithPath: fixture.root + "/channel.jsonl"), options: .withoutOverwriting)
        let (report, status) = try WorkerVerifier(root: fixture.root, live: false, testID: SnapshotBatteryWorkerCheckRegression.syntheticID, bundleSHA: SnapshotBatteryWorkerCheckRegression.syntheticBundleSHA).verify()
        let stages = report["stages"] as? [WorkerObject] ?? []
        let first = cut == 0 ? "unstarted" : cut == 3 ? "provisional" : "unresolved"
        try freshRequire(status == 2 && stages.compactMap { $0["disposition"] as? String } == [first, "unstarted", "unstarted"],
                         "lost provisional or unresolved classification for cut \(cut)")
    }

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
}
