// Engine/ReportAnonymizer.swift
// SHAREABLE-REPORT: best-effort masking of personal data in the report text (rules D3-D7 of the block's spec): the
// user's and the computer's names, home and volume paths, serials and other device identifiers, Wi-Fi names, e-mail,
// IP and MAC addresses. Line-preserving and idempotent. Program names stay.
// Pure; covered by Tests/MoonportTests/ReportAnonymizerTests.swift and ReportAnonymizedRenderTests.swift.

import Foundation
import Darwin

/// Values that name this user or this computer, read by ReportIdentityReader at save time (memory only).
struct ReportIdentity: Equatable, Sendable {
    var homePath: String
    var shortUserName: String
    var fullUserName: String
    var computerName: String? = nil
    var localHostName: String? = nil   // without ".local"
    var hostName: String? = nil        // gethostname(3)
    var macSerial: String? = nil
}

enum ReportAnonymizer {
    static let userToken = "<user>", computerToken = "<computer>", volumeToken = "<volume>",
               emailToken = "<email>", ipToken = "<ip>", macToken = "<mac>", wifiToken = "<wifi>",
               deviceToken = "<device>", udidToken = "<udid>", uuidToken = "<uuid>", maskedToken = "<masked>"

    // MARK: - Public API

    /// The whole report text with personal data replaced. Line count is preserved. Idempotent.
    static func anonymize(_ text: String, identity: ReportIdentity, keepIPv4Shaped keep: Set<String> = []) -> String {
        var s = text
        let home = identity.homePath
        if home != "" && home != "/" {     // S1
            let re = regex(NSRegularExpression.escapedPattern(for: home) + "(?=/|$|[^\\p{L}\\p{N}._-])",
                           options: [.anchorsMatchLines])
            s = replace(re, in: s) { _, _ in "~" }
        }
        s = replace(otherHomes, in: s) { _, _ in "/Users/" + userToken }                    // S2
        s = replace(volumes, in: s) { ns, m in                                              // S3
            let group = ns.substring(with: m.range(at: 1))
            let trailing = String(group.reversed().prefix { $0.isWhitespace }.reversed())
            return "/Volumes/" + volumeToken + trailing
        }
        s = replace(email, in: s) { _, _ in emailToken }                                    // S4
        s = maskKeyed(s)                                                                    // S5
        s = replace(uuid, in: s) { _, _ in uuidToken }                                      // S6
        for re in udids { s = replace(re, in: s) { _, _ in udidToken } }                    // S7
        s = replace(mac, in: s) { _, _ in macToken }                                        // S8
        s = replace(ipv6, in: s) { ns, m in                                                 // S9a
            let token = ns.substring(with: m.range)
            let part = String(token.prefix { $0 != "%" })
            guard part.contains(where: { $0.isHexDigit }) else { return nil }
            var addr = in6_addr()
            return inet_pton(AF_INET6, part, &addr) == 1 ? ipToken : nil
        }
        s = replace(ipv4, in: s) { ns, m in keep.contains(ns.substring(with: m.range)) ? nil : ipToken }   // S9b
        if let serial = identity.macSerial?.trimmingCharacters(in: .whitespacesAndNewlines),
           serial.count >= IdentifierMask.serialMinLength {                                 // S10
            let re = regex("(?<![A-Za-z0-9])" + NSRegularExpression.escapedPattern(for: serial) + "(?![A-Za-z0-9])")
            let masked = IdentifierMask.serial(serial)
            s = replace(re, in: s) { _, _ in masked }
        }
        for (literal, token) in identityLiterals(identity) {                                // S11
            let re = regex("(?<![\\p{L}\\p{N}<])" + NSRegularExpression.escapedPattern(for: literal) + "(?![\\p{L}\\p{N}>])",
                           options: [.caseInsensitive])
            s = replace(re, in: s) { _, _ in token }
        }
        return s
    }

    /// "~" for `home`, "~/rest" under it, otherwise `path` unchanged. Skipped (returns path) when home is "" or "/".
    static func homeRelative(_ path: String, home: String) -> String {
        guard home != "", home != "/" else { return path }
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    /// "/" and "/System/…" unchanged; "/Volumes/<x>…" → "/Volumes/<volume>"; anything else (network URL) → "<volume>".
    static func maskedMountPoint(_ mount: String) -> String {
        if mount == "/" || mount == "/System" || mount.hasPrefix("/System/") { return mount }
        if mount.hasPrefix("/Volumes/") { return "/Volumes/" + volumeToken }
        return volumeToken
    }

    /// Every IPv4-shaped token (the S9 pattern, without the keep check) in `s`.
    static func ipv4Shaped(in s: String) -> [String] {
        let ns = s as NSString
        return ipv4.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    // MARK: - Patterns

    private static func regex(_ pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    private static let otherHomes = regex(
        "(?<![\\p{L}\\p{N}._-])/Users/(?!Shared(?![^/\\s,;:\"'()<>]))[^/\\s,;:\"'()<>]+")
    private static let volumes = regex("(?<![\\p{L}\\p{N}._-])/Volumes/([^/\\n,\"'()<>]+)")
    private static let email = regex(
        "(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\\.[A-Za-z0-9-]+)*\\.[A-Za-z]{2,}(?![A-Za-z0-9-])")
    private static let uuid = regex(
        "(?<![0-9A-Fa-f-])[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}(?![0-9A-Fa-f-])")
    private static let udids = [
        regex("(?<![0-9A-Fa-f-])[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}(?![0-9A-Fa-f-])"),
        regex("(?<![0-9A-Fa-f])[0-9A-Fa-f]{40}(?![0-9A-Fa-f])"),
    ]
    private static let mac = regex(
        "(?<![\\p{L}\\p{N}:-])[0-9A-Fa-f]{2}([:-])[0-9A-Fa-f]{2}(?:\\1[0-9A-Fa-f]{2}){4}(?![\\p{L}\\p{N}:-])")
    private static let ipv6 = regex(
        "(?<![\\p{L}\\p{N}:.])[0-9A-Fa-f]{0,4}(?::[0-9A-Fa-f]{0,4}){2,7}(?:%[A-Za-z0-9]+)?(?![\\p{L}\\p{N}:.])")
    private static let ipv4 = regex(
        "(?<![\\p{L}\\p{N}._@-])(?:(?:25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\\.){3}"
        + "(?:25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])(?![\\p{L}\\p{N}_-]|\\.[0-9])")

    // MARK: - Replacement helper

    /// Replaces every match for which `transform` returns a string; nil keeps the match. Works from the last match
    /// to the first so the ranges stay valid.
    private static func replace(_ re: NSRegularExpression, in s: String,
                                _ transform: (NSString, NSTextCheckingResult) -> String?) -> String {
        let ns = s as NSString
        let matches = re.matches(in: s, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty { return s }
        let out = NSMutableString(string: s)
        for m in matches.reversed() {
            if let r = transform(ns, m) { out.replaceCharacters(in: m.range, with: r) }
        }
        return out as String
    }

    // MARK: - S11 literals

    /// (literal, replacement token): the computer sources first, then the user sources; deduplicated
    /// case-insensitively, then stable-sorted longest first.
    private static func identityLiterals(_ id: ReportIdentity) -> [(String, String)] {
        var raw: [(String?, String)] = [
            (id.computerName, computerToken),
            (id.localHostName, computerToken),
            (id.localHostName.map { $0 + ".local" }, computerToken),
            (id.hostName, computerToken),
            (id.hostName.map { String($0.prefix { $0 != "." }) }, computerToken),
            (id.fullUserName, userToken),
        ]
        for part in id.fullUserName.split(whereSeparator: { $0.isWhitespace }) {
            raw.append((String(part).trimmingCharacters(in: CharacterSet(charactersIn: ".,")), userToken))
        }
        raw.append((id.shortUserName, userToken))
        var seen = Set<String>()
        var list: [(String, String)] = []
        for (value, token) in raw {
            guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), v.count >= 3,
                  v.lowercased() != "localhost", !v.allSatisfy({ $0.isASCII && $0.isNumber }) else { continue }
            if seen.insert(v.lowercased()).inserted { list.append((v, token)) }
        }
        return list.enumerated().sorted { a, b in
            a.element.0.count != b.element.0.count ? a.element.0.count > b.element.0.count : a.offset < b.offset
        }.map { $0.element }
    }

    // MARK: - S5 keyed values

    private enum Mask { case serial, imei, fixed(String), mount }
    private struct KeyGroup {
        let key: String
        let mask: Mask
        let plistName: Bool          // K2 also takes the exact key `Name`
        let line: NSRegularExpression
        let plist: NSRegularExpression
        init(_ key: String, _ mask: Mask, plistName: Bool = false) {
            self.key = key; self.mask = mask; self.plistName = plistName
            line = ReportAnonymizer.regex("^([\\s\"|+*{,-]*)\"?(?:" + key + ")\"?(?:\\s*\\([^)\\n]*\\))?\\s*[:=]\\s*(.*?)\\s*$",
                                          options: [.caseInsensitive])
            plist = ReportAnonymizer.regex("<key>\\s*(?:" + key + (plistName ? "|Name" : "") + ")\\s*</key>",
                                           options: [.caseInsensitive])
        }
    }
    private static let keyGroups: [KeyGroup] = [
        KeyGroup("IOPlatformSerialNumber|serial(?:[ _-]?(?:number|no\\.?))?", .serial),
        KeyGroup("InternationalMobileEquipmentIdentity2?|imei[ _-]?2?", .imei),
        KeyGroup("UniqueDeviceID|(?:provisioning[ _-]?)?udid", .fixed(udidToken)),
        KeyGroup("UniqueChipID|ecid|MobileEquipmentIdentifier|meid|IntegratedCircuitCardIdentity|iccid|phone[ _-]?number",
                 .fixed(maskedToken)),
        KeyGroup("SSID_STR|SSID|wi-?fi[ _-]?network(?:[ _-]?name)?|network[ _-]?name", .fixed(wifiToken)),
        KeyGroup("computer[ _-]?name|local[ _-]?host[ _-]?name|host[ _-]?name", .fixed(computerToken)),
        KeyGroup("UserAssignedDeviceName|device[ _-]?name", .fixed(deviceToken)),
        KeyGroup("volume[ _-]?name", .fixed(volumeToken), plistName: true),
        KeyGroup("mount[ _-]?point", .mount),
        KeyGroup("apple[ _-]?id", .fixed(emailToken)),
    ]
    private static let plistValue = regex("<(string|integer|data)>(.*?)</\\1>")
    private static let plistValueLine = regex("^(\\s*<(string|integer|data)>)(.*?)(</\\2>\\s*)$")
    private static let placeholder = regex("^<[a-z-]+>$")

    private static func masked(_ value: String, _ mask: Mask) -> String? {
        if value.isEmpty || value.contains("•") { return nil }
        let ns = value as NSString
        if placeholder.firstMatch(in: value, range: NSRange(location: 0, length: ns.length)) != nil { return nil }
        switch mask {
        case .serial: return IdentifierMask.serial(value)
        case .imei: return IdentifierMask.imei(value)
        case .fixed(let token): return token
        case .mount: return maskedMountPoint(value)
        }
    }

    private static func maskKeyed(_ text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        for i in lines.indices {
            for g in keyGroups {
                // K2: plist <key> line, value on the same line or on the next one.
                let line = lines[i]
                let ln = line as NSString
                if let k = g.plist.firstMatch(in: line, range: NSRange(location: 0, length: ln.length)) {
                    let restStart = k.range.location + k.range.length
                    let rest = NSRange(location: restStart, length: ln.length - restStart)
                    if let v = plistValue.firstMatch(in: line, range: rest) {
                        let inner = v.range(at: 2)
                        if let r = masked(ln.substring(with: inner), g.mask) {
                            lines[i] = ln.replacingCharacters(in: inner, with: r)
                        }
                    } else if i + 1 < lines.count {
                        let next = lines[i + 1]
                        let nn = next as NSString
                        if let v = plistValueLine.firstMatch(in: next, range: NSRange(location: 0, length: nn.length)) {
                            let inner = v.range(at: 3)
                            if let r = masked(nn.substring(with: inner), g.mask) {
                                lines[i + 1] = nn.replacingCharacters(in: inner, with: r)
                            }
                        }
                    }
                }
                // K1: "key: value" / "key = value".
                let cur = lines[i]
                let cn = cur as NSString
                guard let m = g.line.firstMatch(in: cur, range: NSRange(location: 0, length: cn.length)) else { continue }
                var range = m.range(at: 2)
                var value = cn.substring(with: range)
                if value.hasPrefix("\""), let close = value.dropFirst().firstIndex(of: "\"") {
                    let inner = value[value.index(after: value.startIndex)..<close]
                    range = NSRange(location: range.location + 1, length: inner.utf16.count)
                    value = String(inner)
                }
                if let r = masked(value, g.mask) { lines[i] = cn.replacingCharacters(in: range, with: r) }
                break
            }
        }
        return lines.joined(separator: "\n")
    }
}
