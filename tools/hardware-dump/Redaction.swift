import CoreFoundation
import Foundation

typealias Object = [String: Any]

func matches(_ value: String, _ pattern: String) -> Bool {
    value.range(of: "\\A(?:" + pattern + ")\\z", options: .regularExpression) != nil
}

func number(_ value: Any?) -> NSNumber? {
    guard let value = value as? NSNumber, CFGetTypeID(value) == CFNumberGetTypeID(),
          value.doubleValue.isFinite else { return nil }
    return value
}

func integer(_ value: Any?) -> NSNumber? {
    guard let value = number(value), !CFNumberIsFloatType(value as CFNumber) else { return nil }
    return value
}

func boolean(_ value: Any?) -> Bool? {
    guard let value = value as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
    return value.boolValue
}

func wide(_ value: UInt64) -> Object { ["type": "uint64", "value": String(value)] }

func nativeNumber(_ value: NSNumber) -> Any {
    if let i = Int64(value.stringValue), i < -9_007_199_254_740_991 {
        return ["type": "int64", "value": value.stringValue]
    }
    if let i = UInt64(value.stringValue), i > 9_007_199_254_740_991 { return wide(i) }
    return value
}

struct Redaction {
    let identity: ReportIdentity

    private var personal: [String] {
        [identity.homePath, identity.shortUserName, identity.fullUserName, identity.computerName,
         identity.localHostName, identity.hostName, identity.macSerial]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != "/" }
    }

    func anonymized(_ value: String) -> String {
        ReportAnonymizer.anonymize(value, identity: identity)
    }

    func variable(_ value: String, grammar: String) -> String? {
        let masked = anonymized(value)
        guard masked == value, matches(masked, grammar), !containsIdentity(masked) else { return nil }
        return masked
    }

    func containsIdentity(_ text: String) -> Bool {
        personal.contains { text.localizedCaseInsensitiveContains($0) }
    }

    func serial(_ value: String) -> String { IdentifierMask.serial(value) }
    func imei(_ value: String) -> String { IdentifierMask.imei(value) }

    func pmgr(_ data: Data, property: String) -> Object? {
        guard CPUEntry.tableNames.contains(property), !data.isEmpty, data.count.isMultiple(of: 8) else { return nil }
        var previousHz: UInt32 = 0
        var previousVoltage: UInt32 = 0
        for offset in stride(from: 0, to: data.count, by: 8) {
            let hz = UInt32(littleEndian: SMCWire.uint(data, at: offset))
            let voltage = UInt32(littleEndian: SMCWire.uint(data, at: offset + 4))
            guard hz > previousHz, hz.isMultiple(of: 1_000_000),
                  (250...2_000).contains(voltage), voltage >= previousVoltage else { return nil }
            previousHz = hz
            previousVoltage = voltage
        }
        return encodeValidatedBytes(data)
    }

    func smc(_ data: Data, key: String, type: String, size: UInt32) -> Object? {
        guard let layout = SMCWire.layout(key: key, type: type),
              size == layout.width, data.count == Int(size) else { return nil }
        switch layout {
        case .count:
            guard SMCWire.count(data) != nil else { return nil }
        case .watts, .temperatureFloat:
            let value = Float(bitPattern: UInt32(littleEndian: SMCWire.uint(data, at: 0)))
            let minimum: Float = layout == .watts ? 0 : 10
            let maximum: Float = layout == .watts ? 1_000 : 150
            guard value.isFinite, value > minimum, value <= maximum else { return nil }
        case .temperatureFixed:
            let raw = data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
            let value = Double(UInt64(littleEndian: raw)) / 65_536
            guard value.isFinite, value > 10, value <= 150 else { return nil }
        }
        return encodeValidatedBytes(data)
    }

    private func encodeValidatedBytes(_ data: Data) -> Object? {
        // Numeric blobs can contain text between NULs or invalid UTF-8.
        let decoded = String(decoding: data, as: UTF8.self)
        let runs = decoded.unicodeScalars.split {
            CharacterSet.controlCharacters.contains($0) || $0 == "\u{fffd}"
        }
        for run in runs where run.count >= 2 {
            let text = String(run)
            // Runs already exclude control bytes. Path components can contain any of the
            // remaining characters, including spaces and punctuation.
            if text.range(of: #"/[^/]+/[^/]+"#, options: .regularExpression) != nil
                || anonymized(text) != text || containsIdentity(text) { return nil }
        }
        if let text = String(data: data, encoding: .utf8),
           text.count >= 4, text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
            return nil
        }
        let hex = data.map { String(format: "%02x", $0) }.joined()
        guard Self.bytes(hex) == data else { return nil }
        return ["hex": hex, "byteLength": data.count]
    }

    static func bytes(_ hex: String) -> Data? {
        let bytes = Array(hex.utf8)
        guard bytes.count % 2 == 0 else { return nil }
        func digit(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 97...102: return c - 87
            default: return nil
            }
        }
        var result = Data()
        for i in stride(from: 0, to: bytes.count, by: 2) {
            guard let high = digit(bytes[i]), let low = digit(bytes[i + 1]) else { return nil }
            result.append(high << 4 | low)
        }
        return result
    }
}

enum Encoding: String {
    case json, plist, text

    func decode(_ data: Data) throws -> Any {
        switch self {
        case .json: return try JSONSerialization.jsonObject(with: data)
        case .plist: return try PropertyListSerialization.propertyList(from: data, format: nil)
        case .text:
            guard let text = String(data: data, encoding: .utf8), !text.contains("\u{fffd}") else {
                throw DumpError.validation
            }
            return text
        }
    }

    func encode(_ value: Any) throws -> Data {
        let data: Data
        switch self {
        case .json: data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .prettyPrinted])
        case .plist: data = try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
        case .text:
            guard let text = value as? String else { throw DumpError.validation }
            data = Data(text.utf8)
        }
        guard Self.same(value, try decode(data)) else { throw DumpError.validation }
        return data
    }

    private static func same(_ a: Any, _ b: Any) -> Bool {
        if let a = a as? Object, let b = b as? Object {
            return a.keys == b.keys && a.allSatisfy { key, value in same(value, b[key]!) }
        }
        if let a = a as? [Any], let b = b as? [Any] {
            return a.count == b.count && zip(a, b).allSatisfy { same($0, $1) }
        }
        if let a = a as? String, let b = b as? String { return a.utf8.elementsEqual(b.utf8) }
        if let a = boolean(a), let b = boolean(b) { return a == b }
        if let a = integer(a), let b = integer(b) { return a.stringValue == b.stringValue }
        if let a = number(a), let b = number(b) { return a == b }
        return false
    }
}
