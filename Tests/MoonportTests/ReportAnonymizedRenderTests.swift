// Tests/MoonportTests/ReportAnonymizedRenderTests.swift
// SHAREABLE-REPORT: the anonymized render of a report with planted personal values (EN and RU), the unchanged full
// render, export and default file names. Writes only to fresh temp directories; never touches
// ~/Library/Application Support/Moonport. All values are synthetic (public repo).
import Foundation
import Testing
@testable import Moonport

private func arMode(_ path: String) -> UInt16? {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
          let mode = attrs[.posixPermissions] as? NSNumber else { return nil }
    return mode.uint16Value & 0o777
}

private let arIdentity = ReportIdentity(homePath: "/Users/fixture", shortUserName: "fixture", fullUserName: "Avery Quill",
                                        computerName: "Avery’s MacBook Air", localHostName: "Averys-MacBook-Air",
                                        hostName: "Averys-MacBook-Air.local", macSerial: "SYNFIXSER0042")

private let arSecrets = ["fixture", "Avery", "Quill", "192.0.2.10", "fe80::1", "2001:db8", "02:00:00:00:00:01", "example.com",
                         "350000000000003", "00008120-0000000000000001", "0000000000000000000000000000000000000001",
                         "SYNFIXSER0042", "SYNDISK0001", "/Users/x", "/Users/test", "0F0E0D0C-0000-4000-8000-000000000001"]

private func arContainsSecret(_ s: String) -> Bool { arSecrets.contains { s.range(of: $0, options: .caseInsensitive) != nil } }

private func plantedInput() -> ReportSummaryInput {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = .current
    let at = cal.date(from: DateComponents(year: 2026, month: 7, day: 3, hour: 18, minute: 37, second: 3))!
    var r = FullReport()
    var live = LiveSnapshot()
    r.createdAt = at
    r.homeDirs = [DirSize(path: "/Users/fixture/Avery Quill Photos", bytes: 4096), DirSize(path: "/Users/fixture/Library", bytes: 2048)]
    r.homeDirsUnreadable = ["/Users/fixture/Library/Mail"]
    r.homeDirsNotMeasured = ["/Users/fixture/Library/Containers"]
    r.serviceDirs = [DirSize(path: "/Library", bytes: 1 << 20), DirSize(path: "/Users/Shared", bytes: 1 << 19),
                     DirSize(path: "/Users/test/Library", bytes: 1 << 18)]
    r.folderSizesCountedAt = at
    r.autostart = AutostartInfo(
        loginItems: ["Avery Quill Notes", "Rectangle"],
        userAgents: [LaunchdPlistInfo(path: "/Users/fixture/Library/LaunchAgents/com.fixture.sync.plist", isOrphan: false)],
        background: [(pid: "123", label: "com.vendor.helper.0F0E0D0C-0000-4000-8000-000000000001"), (pid: "-", label: "com.y.agent")])
    r.tmDest = TMDestination(name: "Quill Backup", kind: "Local", mountPoint: "/Volumes/Quill Backup", quotaBytes: nil,
                             lastBackup: "2026-07-03-120000")
    r.crashes = [CrashGroup(process: "fixture-tool", count: 2, directory: "/x"), CrashGroup(process: "Finder", count: 1, directory: "/x")]
    r.brewStatus = .installed(version: "Homebrew 4.6.0")
    r.brewOutdated = ["node (1.2.3.4 < 1.2.3.5)", "git"]
    r.updates = [SoftwareUpdate(label: "s", title: "Safari 18.1.2.4", version: nil, sizeBytes: nil, restartRequired: false)]
    r.smart = [SmartDisk(device: "/dev/disk4", title: "Samsung PSSD T7", status: .ok,
                         attrs: [("Serial Number", "SYNDISK0001"), ("Temperature", "35 C")], severity: .good)]
    r.readerStatus = [
        ReaderStatusLine(reader: ReaderID("smc.power"),
                         status: .failed(.libraryNotLoaded(path: "/Users/fixture/lib/x.dylib", dlerror: "image not found (Avery’s MacBook Air)"))),
        ReaderStatusLine(reader: ReaderID("smc.temp"), status: .ok, reading: "PSTR 6.42 W"),
        ReaderStatusLine(reader: .iphoneLockdown, status: .failed(.empty(what: "lockdown key UniqueDeviceID"))),
    ]
    func pf(_ c: ParsedCommand, device: String = "disk0", _ lines: [String]) -> ParseFailure {
        ParseFailure(c, device: device, stdout: lines.joined(separator: "\n"))!
    }
    live.parseFailures = [
        pf(.ps, ["ssh 192.0.2.10 fe80::1%en0 2001:db8::25", "ether 02:00:00:00:00:01 inet6 2001:db8:0:0:0:0:0:7",
                 "mail avery.quill@example.com on Averys-MacBook-Air.local", "SSID: QuillNet-5G", "IMEI: 350000000000003",
                 "UniqueDeviceID: 00008120-0000000000000001",
                 "cd /Users/fixture/Projects && ls /Users/x/Documents",
                 "hw SYNFIXSER0042 ok 0000000000000000000000000000000000000001"]),
        pf(.top, ["Computer Name: Avery’s MacBook Air", "host Averys-MacBook-Air uptime 10:30:15 build 25B78",
                  "DeviceName = Quill Phone", "fixture 1234 0.0 /bin/zsh"]),
        pf(.tmutilDestinationInfo, ["<key>Name</key>", "<string>Quill Backup</string>", "<key>MountPoint</key>",
                                    "<string>/Volumes/Quill Backup</string>"]),
        pf(.diskutilInfo, device: "disk4", ["<key>VolumeName</key>", "<string>Avery Photos</string>", "<key>MediaName</key>",
                                           "<string>Samsung PSSD T7 Media</string>"]),
    ]
    var i = ReportSummaryInput(
        generatedAt: at,
        system: SystemInfo(osName: "macOS", osVersion: "26.1", osBuild: "25B78", modelName: "MacBook Air", modelId: "Mac15,12",
                           chip: "Apple M3", cores: nil, memBytes: nil, uptimeSeconds: 3600),
        status: .good, tasks: [], cpu: nil, load: nil, ncpu: 8, socTempC: nil, mem: nil, memPressure: nil, swap: nil, disk: nil,
        hasBattery: false, battery: nil, security: nil, claudeBackup: nil, snapshotCount: nil, now: at,
        parseFailures: r.parseFailures + live.parseFailures)
    r.system = i.system
    i.details = ReportDetails(report: r, live: live)
    return i
}

extension SerialTests {
    @MainActor struct ReportAnonymizedRenderTests {
        private func forEachLanguage(_ body: (AppLanguage) -> Void) {
            let original = L10nStore.shared.language
            defer { L10nStore.shared.language = original }
            for l in [AppLanguage.en, .ru] {
                L10nStore.shared.language = l
                body(l)
            }
        }

        @Test func plantedValuesArePlanted() {
            forEachLanguage { l in
                let full = ReportWriter.render(plantedInput(), language: l)
                for s in arSecrets {
                    #expect(full.range(of: s, options: .caseInsensitive) != nil, "full render (\(l)) contains planted value #\(arSecrets.firstIndex(of: s)!)")
                }
            }
        }

        @Test func noPlantedValueSurvives() {
            forEachLanguage { l in
                let anon = ReportWriter.render(plantedInput(), language: l, anonymizeFor: arIdentity)
                for (n, s) in arSecrets.enumerated() {
                    #expect(anon.range(of: s, options: .caseInsensitive) == nil, "anonymized render (\(l)) lost planted value #\(n)")
                }
            }
        }

        @Test func cleanLinesAreByteIdentical() {
            forEachLanguage { l in
                let full = ReportWriter.render(plantedInput(), language: l).components(separatedBy: "\n")
                let anon = ReportWriter.render(plantedInput(), language: l, anonymizeFor: arIdentity).components(separatedBy: "\n")
                #expect(full.count == anon.count, "same line count (\(l))")
                guard full.count == anon.count else { return }
                for (n, f) in full.enumerated() {
                    if arContainsSecret(f) {
                        #expect(anon[n] != f, "line \(n) with a planted value differs (\(l))")
                    } else {
                        #expect(anon[n] == f, "clean line \(n) is identical (\(l)): \(f)")
                    }
                }
            }
        }

        @Test func expectedPlaceholders() {
            let expected = ["~/<user> Photos", "~/Library/Mail", "/Users/<user>/Library", "/Users/Shared",
                            "Name          : <volume>", "Mount Point   : /Volumes/<volume>", "com.<user>.sync.plist",
                            "<user> Notes", "<user>-tool", "•••• 0001", "•••• 0042", "35000000 •••••••", "<udid>", "<uuid>", "<ip>",
                            "<mac>", "<email>", "<wifi>", "<device>", "<computer>", "dlopen ~/lib/x.dylib failed",
                            "lockdown key UniqueDeviceID: none found", "node (1.2.3.4 < 1.2.3.5)", "Safari 18.1.2.4",
                            "<string><volume></string>", "<string>Samsung PSSD T7 Media</string>", "Samsung PSSD T7",
                            "Mac15,12", "Apple M3", "25B78", "10:30:15"]
            forEachLanguage { l in
                let anon = ReportWriter.render(plantedInput(), language: l, anonymizeFor: arIdentity)
                for e in expected { #expect(anon.contains(e), "anonymized render (\(l)) contains \(e)") }
            }
        }

        @Test func fullRenderUnchanged() {
            forEachLanguage { l in
                #expect(ReportWriter.render(plantedInput(), language: l) == ReportWriter.render(plantedInput(), language: l, anonymizeFor: nil),
                        "planted: nil identity = full (\(l))")
                #expect(ReportWriter.render(fullInput(), language: l) == ReportWriter.render(fullInput(), language: l, anonymizeFor: nil),
                        "full fixture: nil identity = full (\(l))")
            }
        }

        @Test func exportWritesExactTextOwnerOnly() throws {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("moonport-export-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent("r.txt")
            let text = "line one\nline two ✓\n"
            try ReportWriter.export(text: text, to: url)
            #expect(try String(contentsOf: url, encoding: .utf8) == text, "file content equals the text")
            #expect(arMode(url.path) == 0o600, "file mode 0600")
            #expect(arMode(dir.path) == 0o755, "folder mode unchanged")
        }

        @Test func defaultFileNames() {
            #expect(ReportSaveVariant.full.defaultFileName == "Moonport-report.txt", "full name")
            #expect(ReportSaveVariant.anonymized.defaultFileName == "Moonport-report-anonymized.txt", "anonymized name")
        }
    }
}
