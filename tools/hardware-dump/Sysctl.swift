import Darwin
import Foundation

struct SysctlReply {
    let data: Data
    let size: Int
    var error: Int32? = nil

    static func live(_ name: String, _ expectedSize: Int?) -> SysctlReply {
        var size = expectedSize ?? 0
        if expectedSize == nil, sysctlbyname(name, nil, &size, nil, 0) != 0 {
            return SysctlReply(data: Data(), size: size, error: errno)
        }
        guard size > 0, size <= 255 || name == "vm.swapusage" else {
            return SysctlReply(data: Data(), size: size)
        }
        var data = Data(count: size)
        let result = data.withUnsafeMutableBytes { sysctlbyname(name, $0.baseAddress, &size, nil, 0) }
        guard result == 0 else { return SysctlReply(data: Data(), size: size, error: errno) }
        return SysctlReply(data: Data(data.prefix(size)), size: size)
    }
}

enum SysctlCapture {
    static func capture(read: (String, Int?) -> SysctlReply, logicalCount: Int, redaction: Redaction) -> Source {
        var rows: [Object] = []
        var issues: [Issue] = []
        var successes = 0
        @discardableResult
        func capture(_ name: String, type: String, size: Int?, decode: (Data) -> Any?) -> Any? {
            guard !Task.isCancelled else { return nil }
            let reply = read(name, size)
            var row: Object = ["name": name, "type": type, "size": reply.size]
            let issue: Issue?
            var value: Any?
            if let error = reply.error {
                issue = .posix(error, operation: name)
            } else if reply.size != reply.data.count || (size != nil && reply.size != size) {
                issue = Issue(status: .invalid, reason: "size", operation: name)
            } else if let decoded = decode(reply.data) {
                value = decoded
                row["value"] = decoded
                successes += 1
                if name == "kern.memorystatus_vm_pressure_level", let level = decoded as? Int32,
                   ![1, 2, 4].contains(level) {
                    issue = Issue(status: .invalid, reason: "range", operation: name)
                } else { issue = nil }
            } else {
                issue = Issue(status: .invalid, reason: "value", operation: name)
            }
            if let issue {
                row["issue"] = issue.object
                issues.append(issue)
            }
            rows.append(row)
            return value
        }
        func string(_ name: String, _ grammar: String) {
            capture(name, type: "string", size: nil) { data in
                guard data.last == 0, !data.dropLast().contains(0),
                      let value = String(data: data.dropLast(), encoding: .utf8) else { return nil }
                return redaction.variable(value, grammar: grammar)
            }
        }
        func scalar(_ name: String) -> Int32? {
            capture(name, type: "int32", size: MemoryLayout<Int32>.size) {
                $0.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
            } as? Int32
        }
        string("machdep.cpu.brand_string", HardwareGrammar.processor)
        let count = scalar("hw.nperflevels")
        if let count, count < 0 || count > logicalCount {
            issues.append(Issue(status: .invalid, reason: "range", operation: "hw.nperflevels"))
        }
        for index in 0..<max(0, min(logicalCount, count.map(Int.init) ?? logicalCount)) {
            let prefix = "hw.perflevel\(index)"
            let physical = scalar(prefix + ".physicalcpu")
            string(prefix + ".name", "(?:Performance|Efficiency)(?:[ -]?[0-9]+)?")
            if count == nil && physical == nil { break }
        }
        capture("hw.memsize", type: "uint64", size: MemoryLayout<UInt64>.size) {
            wide($0.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) })
        }
        capture("vm.swapusage", type: "xsw_usage", size: MemoryLayout<xsw_usage>.stride) {
            let swap = $0.withUnsafeBytes { $0.loadUnaligned(as: xsw_usage.self) }
            return ["total": wide(swap.xsu_total), "used": wide(swap.xsu_used), "free": wide(swap.xsu_avail)]
        }
        _ = scalar("kern.memorystatus_vm_pressure_level")
        return Source(id: .sysctl, issue: successes == 0 ? .init(status: .failed, reason: "no-values") : nil,
                      subreads: issues, payload: successes > 0 ? ["records": rows] : nil)
    }
}
