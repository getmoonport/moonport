// Tests/MoonportTests/ReportIdentityLiveCanaryTests.swift
// SHAREABLE-REPORT opt-in canary: MACDASH_LIVE=1 swift test --filter liveCanaryReportIdentity
// Compares ReportIdentityReader.current() with the matching command-line tools and checks that no value survives
// anonymization. Read-only. Prints character counts and match results, never the values (they are the personal data
// this block protects).
import Foundation
import Testing
@testable import Moonport

extension SerialTests {
    struct ReportIdentityLiveCanaryTests {
        private func tool(_ path: String, _ args: [String]) async -> String? {
            let r = await CommandRunner.run(path, args, timeout: 10)
            guard r.termination == .exited(0) else { return nil }
            let s = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : s
        }

        @Test(.enabled(if: ProcessInfo.processInfo.environment["MACDASH_LIVE"] == "1"))
        func liveCanaryReportIdentity() async {
            let id = ReportIdentityReader.current()
            let short = await tool("/usr/bin/id", ["-un"])
            let full = await tool("/usr/bin/id", ["-F"])
            let computer = await tool("/usr/sbin/scutil", ["--get", "ComputerName"])
            let localHost = await tool("/usr/sbin/scutil", ["--get", "LocalHostName"])
            let host = await tool("/bin/hostname", [])
            let home = await tool("/usr/bin/dscl", [".", "-read", "/Users/\(short ?? id.shortUserName)", "NFSHomeDirectory"])
                .map { String($0.drop(while: { $0 != ":" }).dropFirst()).trimmingCharacters(in: .whitespaces) }
            let serial = await tool("/usr/sbin/ioreg", ["-rd1", "-c", "IOPlatformExpertDevice"]).flatMap { out -> String? in
                guard let line = out.components(separatedBy: "\n").first(where: { $0.contains("\"IOPlatformSerialNumber\"") }) else { return nil }
                let parts = line.components(separatedBy: "\"")
                return parts.count >= 2 ? parts[parts.count - 2] : nil
            }
            func check(_ field: String, _ got: String?, _ want: String?) {
                let equal = got == want
                print("liveCanary \(field) chars=\(got?.count ?? 0) tool chars=\(want?.count ?? 0) equal=\(equal)")
                #expect(equal, "\(field) agrees with the command-line tool")
            }
            check("shortUserName", id.shortUserName, short)
            check("fullUserName", id.fullUserName, full)
            check("computerName", id.computerName, computer)
            check("localHostName", id.localHostName, localHost)
            check("hostName", id.hostName, host)
            check("homePath", id.homePath, home)
            check("macSerial", id.macSerial, serial)
            #expect(id.homePath.hasPrefix("/"), "home path is absolute")
            #expect(!id.shortUserName.isEmpty, "short user name is not empty")

            var lines = ["home \(id.homePath)/Documents", "user \(id.shortUserName)", "name \(id.fullUserName)"]
            if let v = id.computerName { lines.append("computer \(v)") }
            if let v = id.localHostName { lines.append("host \(v).local") }
            if let v = id.hostName { lines.append("hostname \(v)") }
            if let v = id.macSerial { lines.append("serial \(v)") }
            let out = ReportAnonymizer.anonymize(lines.joined(separator: "\n"), identity: id)
            let secrets = [id.homePath, id.shortUserName, id.fullUserName, id.computerName, id.localHostName, id.hostName, id.macSerial]
                .compactMap { $0 }.filter { $0.count >= 3 }
            let leaked = secrets.filter { out.range(of: $0, options: .caseInsensitive) != nil }.count
            print("liveCanary probe lines=\(lines.count) leaked=\(leaked)")
            #expect(leaked == 0, "no identity value survives anonymization")
            #expect(out.contains("home ~/Documents"), "home path became ~")
        }
    }
}
