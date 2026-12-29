import Darwin
import Foundation
@testable import FreshChecks

@main
enum SnapshotEngineFreshLogTests {
    typealias Fixture = SnapshotEngineFreshSelfTest

    static func main() {
        do {
            let args = CommandLine.arguments
            try Fixture.check(args.count == 4 && args[1].hasPrefix("/"), "expected absolute scratch directory and two retained logs")
            try run(args[1], logs: try args[2...3].map(Fixture.fileBytes))
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(1)
        }
    }

    static func run(_ scratch: String, logs: [Data]) throws {
        let workspace = scratch + "/log-regression-" + UUID().uuidString
        try Fixture.dir(workspace)
        defer { try? FileManager.default.removeItem(atPath: workspace) }
        let harness = try Fixture.Harness(workspace, output: .standardOutput)
        let plan = try harness.command(["--plan"])
        try Fixture.check(plan.status == 0, "log regression plan exit")
        let cohort = try Fixture.Cohort(workspace, plan: plan.bytes)
        let state = "content-soc-bars-dark"
        let sides = cohort.plan.indices.filter { cohort.plan[$0][2] == state }
        try Fixture.check(sides.count == 2, "both planned slots for the retained stop state")
        let diagnoses = [175429292, 177203541].map {
            "\(state): snapshot failed, run stopped: snapshot readiness comparing samples at \($0) ns: captures differ (last difference: guarded PNG bytes differ)"
        }
        var failures: [String] = []

        func replay(_ name: String, _ replacements: [Int: Data], invalid: (index: Int, cause: String)? = nil) throws {
            do {
                try harness.test(name) {
                    for index in replacements.keys.sorted() {
                        try cohort.stop(sides[index])
                        try cohort.rewrite(sides[index], 0, replacements[index]!)
                    }
                    try cohort.save()
                    let result = try harness.replay(cohort)
                    for index in replacements.keys.sorted() {
                        let slot = sides[index]
                        let rejected = invalid?.index == index
                        try result.expect(invalid == nil ? 1 : 2, invalid == nil ? "child-failed" : "invalid", slot,
                                          cause: rejected ? invalid?.cause : diagnoses[index])
                        let side = try result.side(slot)
                        let artifacts: Fixture.Object = try Fixture.get(side["artifacts"], "artifacts")
                        try Fixture.check(side["readinessDiagnostic"] as? String == diagnoses[index]
                                          && side["childStatus"] as? String == "1" && artifacts.keys.sorted() == ["swift-test.log"],
                                          "original diagnosis, exit status and log only for ordinal \(slot + 1)")
                        try Fixture.check(side["outcome"] as? String == (rejected ? "invalid" : "child-failed"),
                                          "correct stop outcome for ordinal \(slot + 1)")
                    }
                    try expectComparisons(result, cohort: cohort, stoppedPair: sides[0] / 2,
                                          stoppedSlots: replacements.count, invalid: invalid != nil)
                }
            } catch {
                failures.append(String(describing: error))
            }
            try cohort.reset(sides)
        }

        try replay("retained A stop (exit 1)", [0: logs[0]])
        try replay("retained B stop (exit 1)", [1: logs[1]])
        try replay("both retained stops (exit 1)", [0: logs[0], 1: logs[1]])

        let retained = String(decoding: logs[0], as: UTF8.self)
        let lines = retained.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let documentation = lines.firstIndex(where: { $0.hasPrefix("↳ /// ") }),
              let passedSuite = lines.firstIndex(where: { $0.hasPrefix("✔ Suite ") }),
              let terminal = lines.lastIndex(where: { $0.hasPrefix("✘ Test run with ") }) else {
            throw FreshError("expected documentation, passing suite and terminal line in retained A log")
        }

        func reject(_ name: String, _ lines: [String], cause: String) throws {
            try replay(name + " (exit 2)", [0: Data(lines.joined(separator: "\n").utf8), 1: logs[1]],
                       invalid: (0, cause))
        }

        var changed = lines
        changed.insert(changed.remove(at: documentation), at: passedSuite + 1)
        try reject("documentation after a passed suite", changed, cause: "unexpected Swift Testing event: ↳ ///")
        changed = lines
        changed.insert("", at: documentation + 1)
        try reject("noncontiguous suite documentation", changed, cause: "unexpected Swift Testing event: ↳ ///")
        changed = lines
        changed.insert("✘ Test flatImageCountsAsBlank() recorded an issue: Issue recorded", at: documentation)
        try reject("unrelated issue after a failed suite", changed, cause: "unexpected Swift Testing event: ✘ Test flatImageCountsAsBlank()")
        changed = lines
        changed[documentation] = "↳ // unexpected diagnostic"
        try reject("unexpected arrow after a failed suite", changed, cause: "unexpected Swift Testing event: ↳ // unexpected diagnostic")
        changed = lines.map {
            $0.replacingOccurrences(of: "Caught error: snapshot run stopped at \(state)", with: "Caught error: snapshot run stopped at wrong-state")
        }
        try Fixture.check(changed != lines, "caught stop mutation applied")
        try reject("caught stop mismatches the primary state", changed, cause: "caught stop disagrees with the primary state or reason")
        try reject("truncated failed run", Array(lines[..<terminal]) + [""], cause: "missing terminal failed Swift Testing run")

        try Fixture.check(failures.isEmpty, failures.joined(separator: "\n"))
        print("F2 log regression PASS \(harness.cases) cases")
    }

    static func expectComparisons(_ run: Fixture.Run, cohort: Fixture.Cohort, stoppedPair: Int,
                                  stoppedSlots: Int, invalid: Bool) throws {
        let report = try run.report()
        let states: [Fixture.Object] = try Fixture.get(report["states"], "states")
        let inputErrors: [Fixture.Object] = try Fixture.get(report["inputErrors"], "inputErrors")
        try Fixture.check(states.count == 66 && inputErrors.isEmpty, "all pairs with a clean index")
        for (index, pair) in states.enumerated() {
            if index == stoppedPair {
                try Fixture.check(pair["fileEqual"] is NSNull && pair["rowEqual"] is NSNull, "stopped pair comparisons unavailable")
            } else {
                try Fixture.check(pair["outcome"] as? String == "equal" && pair["fileEqual"] as? Bool == true
                                  && pair["rowEqual"] as? Bool == true, "unaffected pair \(index + 1) retains both matches")
            }
        }
        let families: [String: Fixture.Object] = try Fixture.get(report["families"], "families")
        let totals: Fixture.Object = try Fixture.get(report["overall"], "overall")
        let family: Fixture.Object = try Fixture.get(families[cohort.plan[stoppedPair * 2][1]], "affected family")
        for (counts, planned) in [(totals, 66), (family, 19)] {
            let slots: [String: Int] = try Fixture.get(counts["slots"], "slots")
            let pairs: [String: Int] = try Fixture.get(counts["pairs"], "pairs")
            let invalidCount = invalid ? 1 : 0
            try Fixture.check(slots == ["planned": planned * 2, "observed": planned * 2, "spawned": planned * 2,
                                        "valid": planned * 2 - stoppedSlots, "childFailed": stoppedSlots - invalidCount,
                                        "invalid": invalidCount], "exact slot counts: \(slots)")
            try Fixture.check(pairs == ["planned": planned, "valid": planned - 1, "fileEqual": planned - 1,
                                        "rowEqual": planned - 1, "equal": planned - 1, "different": 0,
                                        "childFailed": 1 - invalidCount, "invalid": invalidCount], "exact pair counts: \(pairs)")
        }
    }
}
