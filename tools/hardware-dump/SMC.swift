import Darwin
import Foundation
import IOKit

protocol SMCTransport: AnyObject {
    func open() -> Issue?
    func call(selector: UInt32, input: Data) -> SMCReply
    func close()
}

struct SMCReply {
    let bytes: Data
    let size: Int
    var kernel: Int32 = KERN_SUCCESS
}

final class LiveSMC: SMCTransport {
    private var connection: io_connect_t = 0

    func open() -> Issue? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return Issue(status: .missing, reason: "service", operation: "open") }
        defer { IOObjectRelease(service) }
        let result = IOServiceOpen(service, mach_task_self_, 0, &connection)
        guard result == KERN_SUCCESS, connection != 0 else {
            close()
            let denied = result == kIOReturnNotPrivileged || result == kIOReturnNotPermitted
            return Issue(status: denied ? .denied : .failed, reason: "kernel", operation: "open", kernel: result)
        }
        return nil
    }

    func call(selector: UInt32, input: Data) -> SMCReply {
        guard selector == 2, input.count == SMCWire.size, [5, 8, 9].contains(input[42]), connection != 0 else {
            return SMCReply(bytes: Data(), size: 0, kernel: kIOReturnBadArgument)
        }
        var output = Data(count: SMCWire.size)
        var size = output.count
        let result = output.withUnsafeMutableBytes { response in
            input.withUnsafeBytes { request in
                IOConnectCallStructMethod(connection, selector, request.baseAddress, request.count,
                                          response.baseAddress, &size)
            }
        }
        return SMCReply(bytes: Data(output.prefix(size)), size: size, kernel: result)
    }

    func close() {
        if connection != 0 {
            IOServiceClose(connection)
            connection = 0
        }
    }

    deinit { close() }
}

enum SMCWire {
    static let size = 80

    enum Layout {
        case count, watts, temperatureFloat, temperatureFixed

        var width: UInt32 { self == .temperatureFixed ? 8 : 4 }
    }

    static func request(_ code: UInt8, key: UInt32 = 0, length: UInt32 = 0, index: UInt32 = 0) -> Data {
        var bytes = Data(count: size)
        bytes[42] = code
        put(key, into: &bytes, at: 0)
        put(length, into: &bytes, at: 28)
        put(index, into: &bytes, at: 44)
        return bytes
    }

    static func put(_ value: UInt32, into bytes: inout Data, at offset: Int) {
        withUnsafeBytes(of: value) { bytes.replaceSubrange(offset..<(offset + 4), with: $0) }
    }

    static func uint(_ data: Data, at offset: Int) -> UInt32 {
        data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
    }

    static func code(_ text: String) -> UInt32 { text.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

    static func text(_ code: UInt32) -> String? {
        withUnsafeBytes(of: code.bigEndian) { String(bytes: $0, encoding: .ascii) }
    }

    static func sensor(_ key: String) -> Bool {
        ["TB0T", "TW0P", "TH0x", "TCHP"].contains(key)
            || matches(key, "(?:Te|Tp|Tg)[ -~]{2}")
    }

    static func layout(key: String, type: String) -> Layout? {
        switch key {
        case "#KEY": return type == "ui32" ? .count : nil
        case "PSTR": return type == "flt " ? .watts : nil
        default:
            guard key == "TCMz" || key == "TCMb" || sensor(key) else { return nil }
            switch type {
            case "flt ": return .temperatureFloat
            case "ioft": return .temperatureFixed
            default: return nil
            }
        }
    }

    static func count(_ data: Data) -> UInt32? {
        guard data.count == 4 else { return nil }
        let count = uint(data, at: 0).bigEndian
        return (1...20_000).contains(count) ? count : nil
    }
}

struct SMCCapture {
    let transport: SMCTransport
    let redaction: Redaction
    private var connected = false
    private var issues: [Issue] = []
    private var cache: [String: Object] = [:]
    private var reads = 0

    static func capture(_ transport: SMCTransport, redaction: Redaction) -> Source {
        var capture = SMCCapture(transport: transport, redaction: redaction)
        return capture.capture()
    }

    private mutating func disconnect() {
        if connected { transport.close() }
        connected = false
    }

    private mutating func failure(_ issue: Issue, row: inout Object, index: Int? = nil) {
        var issue = issue
        issue.index = index
        issue.key = row["key"] as? String
        issues.append(issue)
        row["issue"] = issue.object
    }

    private mutating func call(_ request: Data, operation: String, row: inout Object, index: Int?) -> Data? {
        let reply = transport.call(selector: 2, input: request)
        if reply.kernel != KERN_SUCCESS {
            let denied = reply.kernel == kIOReturnNotPrivileged || reply.kernel == kIOReturnNotPermitted
            failure(Issue(status: denied ? .denied : .failed, reason: "kernel", operation: operation,
                          kernel: reply.kernel), row: &row, index: index)
        } else if reply.size != SMCWire.size || reply.bytes.count != SMCWire.size {
            failure(Issue(status: .invalid, reason: "reply-size", operation: operation), row: &row, index: index)
        } else { return reply.bytes }
        disconnect()
        return nil
    }

    private mutating func value(_ key: String, index: Int? = nil) -> (Object, Data?) {
        var row: Object = ["key": key]
        let code = SMCWire.code(key)
        if !connected {
            if let problem = transport.open() {
                failure(problem, row: &row, index: index)
                return (row, nil)
            }
            connected = true
        }
        guard let info = call(SMCWire.request(9, key: code), operation: "key-info", row: &row, index: index) else {
            return (row, nil)
        }
        guard info[40] == 0 else {
            failure(Issue(status: .missing, reason: "key", operation: "key-info", smc: info[40]), row: &row, index: index)
            return (row, nil)
        }
        let size = SMCWire.uint(info, at: 28)
        row["size"] = size
        guard (1...32).contains(size) else {
            failure(Issue(status: .invalid, reason: "key-size", operation: "key-info"), row: &row, index: index)
            return (row, nil)
        }
        guard let type = SMCWire.text(SMCWire.uint(info, at: 32)),
              redaction.variable(type, grammar: "[A-Za-z0-9 _+-]{4}") != nil,
              !type.lowercased().hasPrefix("ch") else {
            failure(Issue(status: .unsupported, reason: "type", operation: "key-info"), row: &row, index: index)
            return (row, nil)
        }
        guard let reply = call(SMCWire.request(5, key: code, length: size), operation: "read", row: &row, index: index) else {
            return (row, nil)
        }
        guard reply[40] == 0 else {
            failure(Issue(status: .failed, reason: "smc-result", operation: "read", smc: reply[40]), row: &row, index: index)
            disconnect()
            return (row, nil)
        }
        guard let layout = SMCWire.layout(key: key, type: type) else {
            row["decoder"] = "unsupported"
            failure(Issue(status: .unsupported, reason: "decoder", operation: "read"), row: &row, index: index)
            return (row, nil)
        }
        guard size == layout.width else {
            failure(Issue(status: .invalid, reason: "length", operation: "read"), row: &row, index: index)
            return (row, nil)
        }
        let bytes = Data(reply[48..<(48 + Int(size))])
        guard let binary = redaction.smc(bytes, key: key, type: type, size: size) else {
            if layout == .count && SMCWire.count(bytes) == nil {
                failure(Issue(status: .invalid, reason: "count", operation: "enumerate"), row: &row, index: index)
            } else {
                failure(Issue(status: .invalid, reason: "withheld", operation: "read"), row: &row, index: index)
            }
            return (row, nil)
        }
        row["type"] = type
        row["bytes"] = binary
        row["decoder"] = "supported"
        reads += 1
        return (row, bytes)
    }

    private mutating func capture() -> Source {
        defer { disconnect() }
        var fixed: [Object] = []
        var count: UInt32?
        for key in ["TCMz", "TCMb", "PSTR", "#KEY"] where !Task.isCancelled {
            let (row, bytes) = value(key)
            if key == "#KEY", let bytes {
                count = SMCWire.count(bytes)
            }
            fixed.append(row)
        }
        var enumeration: Object = ["status": "skipped"]
        var indices: [Object] = []
        var sensors: [Object] = []
        if let count {
            enumeration["count"] = count
            let start = issues.count
            var scanned = 0
            for index in 0..<Int(count) {
                guard connected, !Task.isCancelled else { break }
                var row: Object = ["index": index]
                guard let reply = call(SMCWire.request(8, index: UInt32(index)), operation: "index", row: &row, index: index) else {
                    indices.append(row)
                    break
                }
                scanned += 1
                if reply[40] != 0 {
                    failure(Issue(status: .failed, reason: "smc-result", operation: "index", smc: reply[40]), row: &row, index: index)
                    indices.append(row)
                    continue
                }
                guard let key = SMCWire.text(SMCWire.uint(reply, at: 0)), matches(key, "[ -~]{4}") else {
                    failure(Issue(status: .invalid, reason: "key-name", operation: "index"), row: &row, index: index)
                    indices.append(row)
                    continue
                }
                guard SMCWire.sensor(key) else { continue }
                guard redaction.variable(key, grammar: "[ -~]{4}") != nil else {
                    failure(Issue(status: .invalid, reason: "withheld", operation: "index"), row: &row, index: index)
                    indices.append(row)
                    continue
                }
                row["key"] = key
                if cache[key] == nil {
                    let (sensor, _) = value(key, index: index)
                    cache[key] = sensor
                    sensors.append(sensor)
                }
                indices.append(row)
            }
            if sensors.contains(where: { $0["bytes"] != nil }) {
                for index in start..<issues.count where issues[index].withheldSensorRead {
                    issues[index].note = .sensorsOmitted
                }
            }
            let clean = issues[start...].allSatisfy { $0.note == .sensorsOmitted }
            enumeration["status"] = clean && scanned == Int(count) && connected && !Task.isCancelled ? "ok" : "partial"
        }
        let payload: Object = ["fixed": fixed, "enumeration": enumeration, "indices": indices, "sensors": sensors]
        return Source(id: .smc, issue: reads > 0 ? nil : issues.first ?? .init(status: .missing, reason: "no-values"),
                      subreads: issues, payload: reads > 0 ? payload : nil)
    }
}
