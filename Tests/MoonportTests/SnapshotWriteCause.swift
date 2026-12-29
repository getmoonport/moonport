import Foundation
import Testing

enum SnapshotWriteCause {
    private static let cocoaPrefix = "Error Domain=NSCocoaErrorDomain Code=512 "
    private static let envelope = " UserInfo={"
    private static let pathKey = "NSFilePath="
    private static let underlyingKey = "NSUnderlyingError="
    private static let posixPrefix = "{Error Domain=NSPOSIXErrorDomain Code=21 "

    nonisolated static func matches(_ diagnostic: String, finalPath: String) -> Bool {
        guard diagnostic.utf8.starts(with: cocoaPrefix.utf8), finalPath.hasPrefix("/"),
              let opening = diagnostic.range(of: envelope, options: .literal) else { return false }
        var fields = diagnostic[opening.upperBound...].utf8
        let path = pathKey + finalPath
        if consume(path, from: &fields) {
            guard consume(", ", from: &fields), consumeUnderlyingError(from: &fields) else { return false }
        } else {
            guard consumeUnderlyingError(from: &fields), consume(", ", from: &fields),
                  consume(path, from: &fields) else { return false }
        }
        return consume("}", from: &fields) && fields.isEmpty
    }

    private nonisolated static func consume(_ text: String, from fields: inout Substring.UTF8View) -> Bool {
        guard fields.starts(with: text.utf8) else { return false }
        fields = fields.dropFirst(text.utf8.count)
        return true
    }

    private nonisolated static func consumeUnderlyingError(from fields: inout Substring.UTF8View) -> Bool {
        guard consume(underlyingKey, from: &fields) else { return false }
        if consume("0x", from: &fields) {
            let digits = fields.prefix { byte in
                (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                    || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
                    || (UInt8(ascii: "A")...UInt8(ascii: "F")).contains(byte)
            }
            guard !digits.isEmpty else { return false }
            fields = fields.dropFirst(digits.count)
            guard consume(" ", from: &fields) else { return false }
        }
        guard consume(posixPrefix, from: &fields) else { return false }

        var depth = 1
        var quoted = false
        var escaped = false
        for index in fields.indices {
            switch fields[index] {
            case _ where escaped: escaped = false
            case UInt8(ascii: "\\") where quoted: escaped = true
            case UInt8(ascii: "\""): quoted.toggle()
            case UInt8(ascii: "{") where !quoted: depth += 1
            case UInt8(ascii: "}") where !quoted:
                depth -= 1
                if depth == 0 {
                    fields = fields[fields.index(after: index)...]
                    return true
                }
            default: break
            }
        }
        return false
    }

    static func checkControls(_ diagnostic: String, finalPath: String) throws {
        let opening = try #require(diagnostic.range(of: envelope, options: .literal))
        let header = String(diagnostic[..<opening.upperBound])
        try #require(diagnostic.hasSuffix("}"))
        let fields = String(diagnostic[opening.upperBound...].dropLast())
        let path = pathKey + finalPath
        let pathFirst = fields.utf8.starts(with: (path + ", ").utf8)
        let underlying: String
        if pathFirst {
            underlying = String(fields.dropFirst(path.count + 2))
        } else {
            try #require(fields.utf8.reversed().starts(with: (", " + path).utf8.reversed()))
            underlying = String(fields.dropLast(path.count + 2))
        }
        try #require(underlying.hasPrefix(underlyingKey) && underlying.hasSuffix("}"))
        let exchanged = pathFirst ? header + underlying + ", " + path + "}" : header + path + ", " + underlying + "}"
        #expect(!exchanged.utf8.elementsEqual(diagnostic.utf8))
        #expect(matches(diagnostic, finalPath: finalPath))
        #expect(matches(exchanged, finalPath: finalPath))

        let staging = (finalPath as NSString).deletingLastPathComponent + "/staged-snapshot"
        for (original, putPathFirst) in [(diagnostic, pathFirst), (exchanged, !pathFirst)] {
            func makeDiagnostic(path: String, underlying: String) -> String {
                header + (putPathFirst ? path + ", " + underlying : underlying + ", " + path) + "}"
            }

            let body = String(original.dropFirst(header.count))
            let wrongOuterDomain = header.replacingOccurrences(of: "NSCocoaErrorDomain", with: "OtherErrorDomain")
            let wrongOuterCode = header.replacingOccurrences(of: "Code=512 ", with: "Code=5120 ")
            let wrongNestedDomain = underlying.replacingOccurrences(of: "NSPOSIXErrorDomain", with: "OtherErrorDomain")
            let wrongNestedCode = underlying.replacingOccurrences(of: "Code=21 ", with: "Code=210 ")
            let stagingPath = pathKey + staging
            let withPathInUnderlying = String(underlying.dropLast()) + ", " + path + "}"
            let mutations = [
                ("missing path", header + underlying + "}"),
                ("duplicate path", makeDiagnostic(path: path + ", " + path, underlying: underlying)),
                ("correct and wrong paths", makeDiagnostic(path: path + ", " + stagingPath, underlying: underlying)),
                ("prefixed path key", makeDiagnostic(path: "Other" + path, underlying: underlying)),
                ("wrong path key", makeDiagnostic(path: "Path=" + finalPath, underlying: underlying)),
                ("shorter path", makeDiagnostic(path: String(path.dropLast()), underlying: underlying)),
                ("path suffix", makeDiagnostic(path: path + ".part", underlying: underlying)),
                ("staging sibling", makeDiagnostic(path: stagingPath, underlying: underlying)),
                ("path embedded in another value", header + withPathInUnderlying + "}"),
                ("wrong outer domain", wrongOuterDomain + body),
                ("wrong outer code", wrongOuterCode + body),
                ("wrong nested domain", makeDiagnostic(path: path, underlying: wrongNestedDomain)),
                ("wrong nested code", makeDiagnostic(path: path, underlying: wrongNestedCode)),
                ("missing underlying error", header + path + "}"),
                ("duplicate underlying error", makeDiagnostic(path: path, underlying: underlying + ", " + underlying)),
                ("wrong underlying key", makeDiagnostic(path: path, underlying: "OtherError=" + underlying.dropFirst(underlyingKey.count))),
                ("missing nested closing brace", makeDiagnostic(path: path, underlying: String(underlying.dropLast()))),
                ("missing outer closing brace", String(original.dropLast())),
                ("trailing text", original + " trailing text")
            ]
            for (label, changed) in mutations {
                #expect(!changed.utf8.elementsEqual(original.utf8), "\(label)")
                #expect(!matches(changed, finalPath: finalPath), "\(label)")
            }
            #expect(staging != finalPath)
            #expect(!matches(original, finalPath: staging))
        }
    }
}
