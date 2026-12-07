// Tests/MoonportTests/ReportAnonymizerTests.swift
// SHAREABLE-REPORT: the anonymizer rules (Engine/ReportAnonymizer.swift) on single lines. Pure, no I/O.
// All values are synthetic (public repo).
import Foundation
import Testing
@testable import Moonport

@Suite struct ReportAnonymizerTests {
    private let id = ReportIdentity(homePath: "/Users/fixture", shortUserName: "fixture", fullUserName: "Avery Quill",
                                    computerName: "Avery’s MacBook Air", localHostName: "Averys-MacBook-Air",
                                    hostName: "Averys-MacBook-Air.local", macSerial: "SYNFIXSER0042")

    private func anon(_ s: String, keep: Set<String> = []) -> String {
        ReportAnonymizer.anonymize(s, identity: id, keepIPv4Shaped: keep)
    }

    /// input → expected pairs; one `#expect` per pair.
    private static let cases: [(String, String)] = [
        ("/Users/fixture/Documents", "~/Documents"),
        ("/Users/fixture", "~"),
        ("/Users/user/x", "/Users/<user>/x"),
        ("/Users/test/Library", "/Users/<user>/Library"),
        ("/Users/Shared/x", "/Users/Shared/x"),
        ("Mount Point   : /Volumes/Quill Backup", "Mount Point   : /Volumes/<volume>"),
        ("/System/Volumes/Data", "/System/Volumes/Data"),
        ("mail avery.quill@example.com", "mail <email>"),
        ("openssl@3", "openssl@3"),
        ("python@3.12", "python@3.12"),
        ("      Serial Number (system): SYNSER00001234", "      Serial Number (system): •••• 1234"),
        ("  \"serial_number\": \"SYNDISK0001\",", "  \"serial_number\": \"•••• 0001\","),
        ("Serial Number: <masked>", "Serial Number: <masked>"),
        ("IMEI: 350000000000003", "IMEI: 35000000 •••••••"),
        ("UniqueDeviceID: 00008120-0000000000000001", "UniqueDeviceID: <udid>"),
        ("SSID: QuillNet-5G", "SSID: <wifi>"),
        ("DeviceName = Quill Phone", "DeviceName = <device>"),
        ("<key>MediaName</key><string>Samsung PSSD T7 Media</string>", "<key>MediaName</key><string>Samsung PSSD T7 Media</string>"),
        ("iphone.lockdown          failed: lockdown key UniqueDeviceID: none found",
         "iphone.lockdown          failed: lockdown key UniqueDeviceID: none found"),
        ("ether 02:00:00:00:00:01", "ether <mac>"),
        ("fe80::1%en0", "<ip>"),
        ("2001:db8::25", "<ip>"),
        ("ssh 192.0.2.10", "ssh <ip>"),
        ("10:30:15", "10:30:15"),
        ("Mac15,12", "Mac15,12"),
        ("Apple M3", "Apple M3"),
        ("25B78", "25B78"),
        ("0x00", "0x00"),
        ("PSTR 6.42 W", "PSTR 6.42 W"),
        ("macOS Tahoe 26.0.1", "macOS Tahoe 26.0.1"),
        ("Homebrew 4.6.0", "Homebrew 4.6.0"),
        ("com.apple.TimeMachine.2026-07-03-183000.local", "com.apple.TimeMachine.2026-07-03-183000.local"),
        ("v1.2.3.4", "v1.2.3.4"),
        ("node (1.2.3.4 < 1.2.3.5)", "node (<ip> < <ip>)"),
        ("hw SYNFIXSER0042 ok", "hw •••• 0042 ok"),
        ("0F0E0D0C-0000-4000-8000-000000000001", "<uuid>"),
        (String(repeating: "a1", count: 20), "<udid>"),
        ("Computer Name: Avery’s MacBook Air", "Computer Name: <computer>"),
        ("on Averys-MacBook-Air.local", "on <computer>"),
        ("Avery Quill Notes", "<user> Notes"),
        ("com.fixture.sync.plist", "com.<user>.sync.plist"),
        ("AVERY", "<user>"),
        ("<user>", "<user>"),
        ("MacBook Air", "MacBook Air"),
    ]

    @Test func lineCases() {
        for (input, expected) in Self.cases {
            #expect(anon(input) == expected, "anonymize(\(input.debugDescription))")
        }
    }

    @Test func keepSetKeepsVersions() {
        #expect(anon("node (1.2.3.4 < 1.2.3.5)", keep: ["1.2.3.4", "1.2.3.5"]) == "node (1.2.3.4 < 1.2.3.5)", "kept versions")
    }

    @Test func plistNameOnNextLine() {
        #expect(anon("  <key>Name</key>\n  <string>Quill Backup</string>") == "  <key>Name</key>\n  <string><volume></string>",
                "plist Name: value line masked")
    }

    @Test func shortUserName() {
        let short = ReportIdentity(homePath: "/Users/u", shortUserName: "u", fullUserName: "")
        #expect(ReportAnonymizer.anonymize("/Users/u/x", identity: short) == "~/x", "short home path still masked")
        #expect(ReportAnonymizer.anonymize("u total", identity: short) == "u total", "short bare token stays")
    }

    @Test func helpers() {
        #expect(ReportAnonymizer.homeRelative("/Users/fixture/a", home: "/Users/fixture") == "~/a", "under home")
        #expect(ReportAnonymizer.homeRelative("/Users/fixture", home: "/Users/fixture") == "~", "home itself")
        #expect(ReportAnonymizer.homeRelative("/Users/fixtures/a", home: "/Users/fixture") == "/Users/fixtures/a", "sibling")
        #expect(ReportAnonymizer.homeRelative("/a", home: "/") == "/a", "home / skipped")
        #expect(ReportAnonymizer.homeRelative("/a", home: "") == "/a", "empty home skipped")
        #expect(ReportAnonymizer.maskedMountPoint("/") == "/", "root")
        #expect(ReportAnonymizer.maskedMountPoint("/System/Volumes/Data") == "/System/Volumes/Data", "system volume")
        #expect(ReportAnonymizer.maskedMountPoint("/Volumes/Quill Backup") == "/Volumes/<volume>", "external volume")
        #expect(ReportAnonymizer.maskedMountPoint("smb://nas.example/share") == "<volume>", "network mount")
        #expect(ReportAnonymizer.ipv4Shaped(in: "a 1.2.3.4 b v1.2.3.4 c 5.6.7.8") == ["1.2.3.4", "5.6.7.8"], "ipv4Shaped")
    }

    @Test func idempotentAndLinePreserving() {
        let text = Self.cases.map(\.0).joined(separator: "\n") + "\n  <key>Name</key>\n  <string>Quill Backup</string>\n"
        let once = anon(text)
        #expect(anon(once) == once, "anonymize is idempotent")
        #expect(once.components(separatedBy: "\n").count == text.components(separatedBy: "\n").count, "line count preserved")
    }
}
