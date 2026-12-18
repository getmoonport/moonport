import Darwin
import Foundation
import IOKit

protocol RegistryReading {
    func cpu(activeCount: Int, redaction: Redaction) -> Source
    func gpu() -> Source
    func matchingMedia(_ disk: String) -> UInt32?
    func matchingPort(_ id: UInt64) -> UInt32?
    func parent(_ entry: UInt32) -> UInt32?
    func className(_ entry: UInt32) -> String?
    func id(_ entry: UInt32) -> UInt64?
    func property(_ key: String, _ entry: UInt32) -> Any?
    func release(_ entry: UInt32)
}

struct LiveRegistry: RegistryReading {
    func path(_ value: String) -> UInt32? {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, value)
        return entry == 0 ? nil : entry
    }

    func matchingMedia(_ disk: String) -> UInt32? {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, disk))
        return entry == 0 ? nil : entry
    }

    func matchingPort(_ id: UInt64) -> UInt32? {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(id))
        return entry == 0 ? nil : entry
    }

    func parent(_ entry: UInt32) -> UInt32? {
        var parent: UInt32 = 0
        guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS, parent != 0 else { return nil }
        return parent
    }

    func className(_ entry: UInt32) -> String? {
        IOObjectCopyClass(entry)?.takeRetainedValue() as String?
    }

    func id(_ entry: UInt32) -> UInt64? {
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS ? id : nil
    }

    func property(_ key: String, _ entry: UInt32) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    func release(_ entry: UInt32) { IOObjectRelease(entry) }

    func cpu(activeCount: Int, redaction: Redaction) -> Source {
        var cpus: [CPUEntry] = []
        var issues: [Issue] = []
        if let root = path("IODeviceTree:/cpus") {
            defer { release(root) }
            var iterator: io_iterator_t = 0
            let result = IORegistryEntryGetChildIterator(root, kIODeviceTreePlane, &iterator)
            if result == KERN_SUCCESS && iterator != 0 {
                defer { release(iterator) }
                while !Task.isCancelled {
                    let child = IOIteratorNext(iterator)
                    guard child != 0 else { break }
                    defer { release(child) }
                    var name = [CChar](repeating: 0, count: 128)
                    guard IORegistryEntryGetName(child, &name) == KERN_SUCCESS else {
                        issues.append(.init(status: .failed, reason: "entry-name", operation: "cpus"))
                        continue
                    }
                    let label = String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    guard matches(label, "cpu[0-9]+"), let index = Int(label.dropFirst(3)) else { continue }
                    cpus.append(CPUEntry(index: index, cluster: property("cluster-type", child)))
                }
            } else {
                issues.append(.init(status: .failed, reason: "iterator", operation: "cpus", kernel: result))
            }
        } else {
            issues.append(.init(status: .missing, reason: "node", operation: "cpus"))
        }
        var tables: Object = [:]
        if let root = path("IODeviceTree:/arm-io/pmgr") {
            defer { release(root) }
            for key in CPUEntry.tableNames { tables[key] = property(key, root) }
        } else {
            issues.append(.init(status: .missing, reason: "node", operation: "pmgr"))
        }
        return CPUEntry.project(cpus, tables: tables, activeCount: activeCount, issues: issues, redaction: redaction)
    }

    func gpu() -> Source {
        var iterator: io_iterator_t = 0
        let result = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator)
        guard result == KERN_SUCCESS, iterator != 0 else {
            return Source(id: .gpu, issue: Issue(status: .failed, reason: "iterator", kernel: result))
        }
        defer { release(iterator) }
        var entries: [GPUEntry] = []
        while !Task.isCancelled {
            let entry = IOIteratorNext(iterator)
            guard entry != 0 else { break }
            defer { release(entry) }
            entries.append(GPUEntry(statistics: property("PerformanceStatistics", entry),
                                    cores: property("gpu-core-count", entry)))
        }
        return GPUEntry.project(entries)
    }
}

struct CPUEntry {
    let index: Int
    let cluster: Any?
    static let tableNames = ["voltage-states1-sram", "voltage-states5-sram"]

    static func project(_ entries: [CPUEntry], tables: Object, activeCount: Int, issues initial: [Issue] = [],
                        redaction: Redaction) -> Source {
        var issues = initial
        let records = entries.enumerated().map { ordinal, entry -> Object in
            var row: Object = ["index": entry.index]
            if let type = (entry.cluster as? Data)?.first { row["clusterType"] = type }
            else {
                let problem = fieldIssue(entry.cluster, "cluster-type", index: ordinal)
                issues.append(problem)
                row["issue"] = problem.object
            }
            return row
        }
        if entries.isEmpty { issues.append(.init(status: .missing, reason: "entries", operation: "cpus")) }
        var projectedTables: Object = [:]
        for key in tableNames {
            guard let data = tables[key] as? Data, !data.isEmpty else {
                issues.append(fieldIssue(tables[key], key))
                continue
            }
            guard let bytes = redaction.pmgr(data, property: key) else {
                let reason = data.count.isMultiple(of: 8) ? "withheld" : "length"
                issues.append(Issue(status: .invalid, reason: reason, operation: key))
                continue
            }
            projectedTables[key] = bytes
        }
        return Source(id: .cpu, subreads: issues,
                      payload: ["activeProcessorCount": activeCount, "cores": records, "tables": projectedTables])
    }
}

func fieldIssue(_ value: Any?, _ field: String, index: Int? = nil) -> Issue {
    if value == nil { return Issue(status: .missing, reason: "field", operation: field, index: index) }
    let empty = (value as? Data)?.isEmpty == true || (value as? String)?.isEmpty == true
    return Issue(status: .invalid, reason: empty ? "empty" : "type", operation: field, index: index)
}

struct GPUEntry {
    let statistics: Any?
    let cores: Any?

    static func project(_ entries: [GPUEntry]) -> Source {
        guard !entries.isEmpty else { return Source(id: .gpu, issue: .init(status: .missing, reason: "service")) }
        var issues: [Issue] = []
        let rows = entries.enumerated().map { index, entry -> Object in
            var row: Object = ["index": index]
            var local: [Issue] = []
            let key = "Device Utilization %"
            if let stats = entry.statistics as? Object {
                if let value = number(stats[key]) { row[key] = nativeNumber(value) }
                else { local.append(fieldIssue(stats[key], key, index: index)) }
            } else {
                local.append(fieldIssue(entry.statistics, "PerformanceStatistics", index: index))
            }
            if let value = number(entry.cores) { row["gpu-core-count"] = nativeNumber(value) }
            else { local.append(fieldIssue(entry.cores, "gpu-core-count", index: index)) }
            if !local.isEmpty { row["issues"] = local.map(\.object) }
            issues += local
            return row
        }
        return Source(id: .gpu, subreads: issues, payload: ["accelerators": rows])
    }
}

struct StorageCapture {
    private static let mediaPath = [
        "IOMedia", "IOBlockStorageDriver", "IONVMeBlockStorageDevice", "IONVMeController",
        "IOPCIDevice", "IOPCI2PCIBridge", "IOPCIDevice", "IOPCI2PCIBridge", "IOPCIDevice",
    ]
    private static let portPath = [
        "IOThunderboltPort", "IOThunderboltSwitchUSB4", "IOThunderboltPort", "IOThunderboltPort",
        "IOThunderboltSwitchType5",
    ]
    private static let usbPath = [
        "IOMedia", "IOBlockStorageDriver", "IOBlockStorageServices", "IOSCSIPeripheralDeviceType00",
    ]
    private static let bot = [
        "IOSCSILogicalUnitNub", "IOUSBMassStorageDriver", "IOUSBMassStorageDriverNub",
        "IOUSBMassStorageInterfaceNub", "IOUSBHostInterface", "IOUSBHostDevice",
    ]
    private static let uas = [
        "IOSCSIHierarchicalLogicalUnit", "IOSCSITargetDevice", "IOUSBMassStorageUASDriver",
        "IOUSBMassStorageDriverNub", "com_apple_driver_AppleUSBMassStorageInterfaceNub",
        "IOUSBHostInterface", "IOUSBHostDevice",
    ]

    let registry: RegistryReading
    private var ordinals: [UInt64: Int] = [:]

    init(registry: RegistryReading) { self.registry = registry }

    private mutating func ordinal(_ id: UInt64?) -> Int? {
        guard let id else { return nil }
        guard id > 0 else { return 0 }
        if let seen = ordinals[id] { return seen }
        let next = ordinals.count + 1
        ordinals[id] = next
        return next
    }

    func identity(_ disk: String) -> UInt64? {
        guard let entry = registry.matchingMedia(disk) else { return nil }
        defer { registry.release(entry) }
        return identity(disk, entry: entry)
    }

    private func identity(_ disk: String, entry: UInt32) -> UInt64? {
        guard registry.className(entry) == "IOMedia", registry.property("BSD Name", entry) as? String == disk,
              boolean(registry.property("Whole", entry)) == true, let id = registry.id(entry), id > 0 else { return nil }
        return id
    }

    mutating func route(_ disk: String, mediaID: UInt64, bus: String?) -> (Object, [Issue])? {
        guard let media = registry.matchingMedia(disk) else { return nil }
        defer { registry.release(media) }
        guard identity(disk, entry: media) == mediaID else { return nil }
        var record: Object = ["BSD Name": disk, "Whole": true, "class": "IOMedia", "registryID": ordinal(mediaID)!]
        var issues: [Issue] = []
        if bus == "PCI-Express" {
            var portID: UInt64?
            record["mediaPath"] = walk(media, name: "mediaPath", path: Self.mediaPath, issues: &issues) { index, _, entry, row, owner in
                let value = owner.registry.property("Thunderbolt Entry ID", entry)
                let id = integer(value).flatMap { UInt64($0.stringValue) }
                row["Thunderbolt Entry ID"] = owner.ordinal(id)
                var fields: [Issue] = []
                if value != nil && id == nil { fields.append(fieldIssue(value, "Thunderbolt Entry ID", index: index)) }
                if index == Self.mediaPath.count - 1 {
                    portID = id
                    if value == nil { fields.append(fieldIssue(nil, "Thunderbolt Entry ID", index: index)) }
                    if !fields.isEmpty { row["issues"] = fields.map(\.object) }
                    return id.map { $0 > 0 } == true
                }
                if index == 4 || index == 6 {
                    let raw = owner.registry.property("IOPCITunnelled", entry)
                    let tunnel = boolean(raw)
                    row["IOPCITunnelled"] = tunnel
                    if tunnel == nil { fields.append(fieldIssue(raw, "IOPCITunnelled", index: index)) }
                    if !fields.isEmpty { row["issues"] = fields.map(\.object) }
                    return tunnel == true && value == nil
                }
                if !fields.isEmpty { row["issues"] = fields.map(\.object) }
                return value == nil
            }
            if let portID, portID > 0, let port = registry.matchingPort(portID) {
                defer { registry.release(port) }
                record["portPath"] = walk(port, name: "portPath", path: Self.portPath, issues: &issues) { index, _, entry, row, owner in
                    if index == 1 || index == 4 {
                        let depth = owner.registry.property("Depth", entry)
                        row["Depth"] = integer(depth).map(nativeNumber)
                        if row["Depth"] == nil { row["issues"] = [fieldIssue(depth, "Depth", index: index).object] }
                        return integer(depth)?.intValue == (index == 1 ? 1 : 0)
                    }
                    if index == 2 || index == 3 {
                        owner.linkFields(["Current Link Speed", "Current Link Width", "Link Bandwidth"], entry, index, &row)
                    }
                    return true
                }
            } else if portID != nil {
                issues.append(.init(status: .missing, reason: "port", operation: "portPath"))
            }
        }
        if bus == "USB" {
            var protocolNumber: Int?
            record["usbPath"] = walk(media, name: "usbPath", path: Self.usbPath, issues: &issues) { index, cls, entry, row, owner in
                let keys: [String]
                switch cls {
                case Self.bot[0]: protocolNumber = 80; keys = []
                case Self.uas[0]: protocolNumber = 98; keys = []
                case "IOUSBHostInterface": keys = ["bInterfaceClass", "bInterfaceProtocol", "USBSpeed"]
                case "IOUSBHostDevice": keys = ["USBSpeed", "UsbLinkSpeed"]
                default: keys = []
                }
                owner.linkFields(keys, entry, index, &row)
                if cls == "IOUSBHostInterface" {
                    guard let protocolNumber else { return false }
                    return integer(row["bInterfaceProtocol"]).flatMap { UInt64($0.stringValue) } == UInt64(protocolNumber)
                }
                return true
            }
        }
        guard identity(disk) == mediaID else { return nil }
        return (record, issues)
    }

    private func linkFields(_ keys: [String], _ entry: UInt32, _ index: Int, _ row: inout Object) {
        var fields: [Issue] = []
        for key in keys {
            let raw = registry.property(key, entry)
            if let value = integer(raw) { row[key] = nativeNumber(value) }
            else { fields.append(fieldIssue(raw, key, index: index)) }
        }
        if !fields.isEmpty { row["issues"] = fields.map(\.object) }
    }

    private mutating func walk(_ root: UInt32, name: String, path: [String], issues: inout [Issue],
                               visit: (Int, String, UInt32, inout Object, inout StorageCapture) -> Bool) -> [Object] {
        var path = path
        var child: UInt32?
        defer { if let child { registry.release(child) } }
        var rows: [Object] = []
        var index = 0
        while index < path.count && !Task.isCancelled {
            let entry = child ?? root
            let expected = path[index]
            guard registry.className(entry) == expected else {
                issues.append(.init(status: .invalid, reason: "class-mismatch", operation: name, index: index))
                break
            }
            var row: Object = ["ordinal": index, "class": expected]
            row["registryID"] = ordinal(registry.id(entry))
            let accepted = visit(index, expected, entry, &row, &self)
            rows.append(row)
            if row["issues"] != nil {
                issues.append(.init(status: .partial, reason: "route-fields", operation: name, index: index))
            }
            guard accepted else {
                issues.append(.init(status: .invalid, reason: "route-mismatch", operation: name, index: index))
                break
            }
            let branch = name == "usbPath" && index == Self.usbPath.count - 1
            index += 1
            if index == path.count && !branch { break }
            guard let next = registry.parent(entry) else {
                issues.append(.init(status: .missing, reason: "parent", operation: name, index: index))
                break
            }
            if let child { registry.release(child) }
            child = next
            if branch {
                switch registry.className(next) {
                case Self.bot[0]: path += Self.bot
                case Self.uas[0]: path += Self.uas
                default:
                    issues.append(.init(status: .invalid, reason: "class-mismatch", operation: name, index: index))
                }
            }
        }
        return rows
    }
}
