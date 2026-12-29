import Darwin
import Foundation
@testable import FreshChecks

@main
enum SnapshotEngineFreshReceiptTests {
    typealias Fixture = SnapshotEngineFreshSelfTest

    static func main() {
        do {
            try Fixture.check(CommandLine.arguments.count == 2, "expected the scratch directory")
            try run(CommandLine.arguments[1])
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(1)
        }
    }

    static func run(_ scratch: String) throws {
        let workspace = scratch + "/receipt-regression-" + UUID().uuidString
        try Fixture.dir(workspace)
        defer { try? FileManager.default.removeItem(atPath: workspace) }
        let harness = try Fixture.Harness(workspace, output: .standardOutput)
        let plan = try harness.command(["--plan"])
        try Fixture.check(plan.status == 0, "receipt regression plan exit")
        let cohort = try Fixture.Cohort(workspace, plan: plan.bytes)
        let first = 0, other = 40, last = cohort.baseline.count - 1
        var failures: [String] = []

        func replay(_ name: String, _ rows: [[String]], terminated: Bool = true,
                    affected: [Int: String]) {
            do {
                try harness.test(name) {
                    let contents = rows.map { $0.joined(separator: "\t") }.joined(separator: "\n")
                    try Fixture.write(Data((contents + (terminated ? "\n" : "")).utf8),
                                      cohort.root + "/receipts.tsv")
                    let result = try harness.replay(cohort)
                    try expect(result, cohort: cohort, affected: affected)
                }
            } catch {
                failures.append(String(describing: error))
            }
        }

        replay("unterminated duplicate ordinal", cohort.baseline + [[cohort.baseline[first][0]]],
               terminated: false, affected: [first: "duplicate or third receipt"])

        let claims = [(10, "launch UUID", "repeated launch UUID"),
                      (11, "PID", "repeated helper PID"),
                      (12, "output path", "overlapping reserved path"),
                      (13, "home path", "overlapping reserved path")]
        for (column, label, cause) in claims {
            var rows = cohort.baseline
            rows[last][column] = rows[first][column]
            rows[last].removeLast()
            replay("unterminated receipt missing last hash with a conflicting \(label)", rows,
                   terminated: false, affected: [last: "missing receipt", first: cause])

            rows = cohort.baseline
            rows[first][column] = rows[other][column]
            rows[first] = Array(rows[first].prefix(column + 1))
            replay("short receipt ending with a conflicting \(label)", rows,
                   affected: [first: "malformed receipt fields", other: cause])

            rows = cohort.baseline
            rows[first][column] = rows[other][column]
            rows[first].append("unexpected")
            replay("wide receipt with a conflicting \(label)", rows,
                   affected: [first: "malformed receipt fields", other: cause])
        }

        var rows = cohort.baseline
        rows[first] = [rows[first][0]]
        replay("ordinal-only receipt", rows, affected: [first: "malformed receipt fields"])
        rows = cohort.baseline
        rows[last] = [rows[last][0]]
        replay("sole unterminated ordinal-only receipt", rows, terminated: false,
               affected: [last: "missing receipt"])

        try Fixture.check(failures.isEmpty, failures.joined(separator: "\n"))
        print("F1 receipt regression PASS \(harness.cases) cases")
    }

    static func expect(_ run: Fixture.Run, cohort: Fixture.Cohort, affected: [Int: String]) throws {
        let report = try run.report()
        let states: [Fixture.Object] = try Fixture.get(report["states"], "states")
        try Fixture.check(run.status == 2 && states.count == 66, "exit 2 and all planned pairs")
        for index in affected.keys.sorted() {
            try run.expect(2, "invalid", index, cause: affected[index])
            let side = try run.side(index)
            try Fixture.check(side["observed"] as? Bool == false && side["spawned"] as? Bool == false
                              && side["outcome"] as? String == "invalid", "ambiguous side \(index + 1) counts")
            if let cause = affected[index], cause == "missing receipt" || cause == "malformed receipt fields"
                || cause == "duplicate or third receipt" {
                let artifacts: Fixture.Object = try Fixture.get(side["artifacts"], "artifacts")
                try Fixture.check(artifacts.isEmpty, "fragment must not supply artifact access")
            }
        }
        let affectedPairs = Set(affected.keys.map { $0 / 2 })
        for (index, pair) in states.enumerated() {
            if affectedPairs.contains(index) {
                try Fixture.check(pair["outcome"] as? String == "invalid" && pair["fileEqual"] is NSNull
                                  && pair["rowEqual"] is NSNull, "ambiguous pair \(index + 1) must not be compared")
            } else {
                try Fixture.check(pair["outcome"] as? String == "equal" && pair["fileEqual"] as? Bool == true
                                  && pair["rowEqual"] as? Bool == true, "unaffected pair \(index + 1) retains both matches")
            }
        }
        try counts(try Fixture.get(report["overall"], "overall"), planned: 66,
                   invalidSlots: affected.count, invalidPairs: affectedPairs.count)
        let families: [String: Fixture.Object] = try Fixture.get(report["families"], "families")
        for (family, planned) in cohort.familySizes.sorted(by: { $0.key < $1.key }) {
            try counts(try Fixture.get(families[family], family), planned: planned,
                       invalidSlots: affected.keys.filter { cohort.plan[$0][1] == family }.count,
                       invalidPairs: affectedPairs.filter { cohort.plan[$0 * 2][1] == family }.count)
        }
    }

    static func counts(_ totals: Fixture.Object, planned: Int, invalidSlots: Int, invalidPairs: Int) throws {
        let slots: [String: Int] = try Fixture.get(totals["slots"], "slots")
        let pairs: [String: Int] = try Fixture.get(totals["pairs"], "pairs")
        let validSlots = planned * 2 - invalidSlots, validPairs = planned - invalidPairs
        try Fixture.check(slots == ["planned": planned * 2, "observed": validSlots, "spawned": validSlots,
                                    "valid": validSlots, "childFailed": 0, "invalid": invalidSlots],
                          "exact slot counts: \(slots)")
        try Fixture.check(pairs == ["planned": planned, "valid": validPairs, "fileEqual": validPairs,
                                    "rowEqual": validPairs, "equal": validPairs, "different": 0,
                                    "childFailed": 0, "invalid": invalidPairs], "exact pair counts: \(pairs)")
    }
}
