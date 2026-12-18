import Darwin
import Foundation

enum HardwareGrammar {
    static let processor = #"Apple (?:M[0-9]{1,2}|A[0-9]{1,2})(?: (?:Pro|Max|Ultra|Fusion))?|(?:[0-9]+(?:\.[0-9]+)? GHz )?(?:[1-9][0-9]*-Core )?Intel(?:\(R\))? (?:Core(?:\(TM\))? i[3579](?:-[0-9]{3,5}[A-Z]{0,3})?|Xeon(?:\(R\))?(?: (?:W|E[357])(?:-[0-9]{3,5}[A-Z]{0,3})?)?|Core(?:\(TM\))? (?:2 Duo|2 Quad|M(?:-[0-9][A-Z0-9]+)?))(?: CPU)?(?: +@ [0-9]+(?:\.[0-9]+)?GHz)?"#
    static let model = #"Mac[0-9]{1,3},[0-9]{1,3}|(?:MacBook(?:Air|Pro)?|Macmini|MacPro|iMac(?:Pro)?|Xserve)[0-9]{1,3},[0-9]{1,3}"#
    static let family = #"Mac(?:Book(?: Air| Pro)?| mini| Studio| Pro)?|iMac(?: Pro)?|Xserve"#
    static let tiers = #"proc [0-9]+(?::[0-9]+)*"#
}

struct CommandInvocation: Equatable {
    typealias Run = @MainActor (CommandInvocation) async -> CommandOutcome
    let id: SourceID
    let path: String
    let args: [String]
    let seconds: TimeInterval

    static func live(_ command: CommandInvocation) async -> CommandOutcome {
        await CommandRunner.run(command.path, command.args, timeout: command.seconds)
    }

    static let catalog = [
        Self(id: .battery, path: "/usr/sbin/ioreg", args: ["-r", "-c", "AppleSmartBattery", "-a", "-l"], seconds: 5),
        Self(id: .hardware, path: "/usr/sbin/system_profiler", args: ["-json", "SPHardwareDataType"], seconds: 25),
        Self(id: .power, path: "/usr/sbin/system_profiler", args: ["SPPowerDataType"], seconds: 25),
        Self(id: .batt, path: "/usr/bin/pmset", args: ["-g", "batt"], seconds: 10),
        Self(id: .custom, path: "/usr/bin/pmset", args: ["-g", "custom"], seconds: 10),
        Self(id: .general, path: "/usr/bin/pmset", args: ["-g"], seconds: 10),
        Self(id: .diskList, path: "/usr/sbin/diskutil", args: ["list", "-plist", "external", "physical"], seconds: 15),
    ]

    static func diskInfo(_ disk: String) -> Self {
        precondition(diskName(disk))
        return Self(id: .diskInfo, path: "/usr/sbin/diskutil", args: ["info", "-plist", device(disk)], seconds: 15)
    }

    static func smartctl(_ path: String, _ disk: String) -> Self {
        precondition(diskName(disk))
        return Self(id: .smartctl, path: path, args: ["-A", "-j", device(disk)], seconds: 15)
    }

    private static func device(_ disk: String) -> String { disk == "disk0" ? disk : "/dev/" + disk }

    static func checkedText(_ result: CommandOutcome, operation: String) -> (String?, Int32?, Issue?) {
        switch result.termination {
        case .timedOut: return (nil, nil, Issue(status: .failed, reason: "timeout", operation: operation))
        case .cancelled: return (nil, nil, Issue(status: .failed, reason: "cancelled", operation: operation))
        case .launchFailed(let code): return (nil, nil, .posix(code, operation: operation))
        case .signaled(let code): return (nil, nil, Issue(status: .failed, reason: "signal", operation: operation, signal: code))
        case .exited(let code):
            if result.stdoutTruncated {
                return (nil, code, Issue(status: .invalid, reason: "truncated", operation: operation, exit: code))
            }
            if result.stdout.contains("\u{fffd}") {
                return (nil, code, Issue(status: .invalid, reason: "lossy", operation: operation, exit: code))
            }
            if result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return (nil, code, Issue(status: .missing, reason: "empty", operation: operation, exit: code))
            }
            return (result.stdout, code, nil)
        }
    }
}

enum SmartTool {
    case found(String), missing, unsafe

    static let candidates = ["/opt/homebrew/sbin/smartctl", "/opt/homebrew/bin/smartctl",
                             "/usr/local/sbin/smartctl", "/usr/local/bin/smartctl"]

    static func trusted(_ stat: stat, uid: uid_t) -> Bool {
        (stat.st_mode & S_IFMT) == S_IFREG && (stat.st_uid == 0 || stat.st_uid == uid)
            && (stat.st_mode & 0o6022) == 0 && (stat.st_mode & 0o111) != 0
    }

    static func live() -> SmartTool {
        var unsafe = false
        for candidate in candidates {
            var link = stat()
            if lstat(candidate, &link) != 0 {
                if errno != ENOENT && errno != ENOTDIR { unsafe = true }
                continue
            }
            guard let pointer = realpath(candidate, nil) else { unsafe = true; continue }
            defer { free(pointer) }
            let path = String(cString: pointer)
            var info = stat()
            guard stat(path, &info) == 0, trusted(info, uid: getuid()), access(path, X_OK) == 0 else {
                unsafe = true
                continue
            }
            return .found(path)
        }
        return unsafe ? .unsafe : .missing
    }
}

@MainActor
struct Commands {
    let redaction: Redaction
    let run: CommandInvocation.Run
    let registry: RegistryReading
    let smartTool: () -> SmartTool

    func capture() async throws -> [Source] {
        var sources: [Source] = []
        var fallback = false
        var listed = false
        var disks = ["disk0"]
        var seen = Set(disks)
        for command in CommandInvocation.catalog {
            try Task.checkCancellation()
            if command.id == .general && !fallback { continue }
            let (source, hadText) = await execute(command)
            if command.id == .custom { fallback = !hadText }
            if command.id == .diskList, let payload = source.payload as? Object, let list = payload["WholeDisks"] as? [String] {
                listed = true
                disks += list.filter { seen.insert($0).inserted }
            }
            sources.append(source)
        }
        let tool = smartTool()
        var storage = StorageCapture(registry: registry)
        var records: [String: Object] = [:]
        var storageIssues: [Issue] = []
        for (index, disk) in disks.enumerated() {
            try Task.checkCancellation()
            let internalDisk = disk == "disk0"
            let original = internalDisk ? nil : storage.identity(disk)
            let skip = Issue(status: .skipped, reason: "unverified-media", operation: "identity", index: index)
            if !internalDisk && original == nil {
                sources += [Source(id: .diskInfo, disk: disk, issue: skip), Source(id: .smartctl, disk: disk, issue: skip)]
                records[disk] = ["status": "skipped", "issue": skip.object]
                storageIssues.append(skip)
                continue
            }
            var (info, _) = await execute(.diskInfo(disk), disk: disk)
            try Task.checkCancellation()
            var smart = Source(id: .smartctl, disk: disk, issue: skip)
            let fields = info.payload as? Object
            let changedDuringInfo = original != nil && storage.identity(disk) != original
            if fields != nil && !changedDuringInfo {
                switch tool {
                case .found(let path): (smart, _) = await execute(.smartctl(path, disk), disk: disk)
                case .missing: smart.issue = .init(status: .missing, reason: "tool", note: .smartctlAbsent)
                case .unsafe: smart.issue = .init(status: .denied, reason: "unsafe-tool")
                }
            }
            try Task.checkCancellation()
            var route: (Object, [Issue])?
            var tentative = storage
            if let original, fields != nil, !changedDuringInfo {
                route = tentative.route(disk, mediaID: original, bus: fields?["BusProtocol"] as? String)
            }
            if changedDuringInfo || (original != nil && storage.identity(disk) != original) ||
                (original != nil && fields != nil && route == nil) {
                let issue = Issue(status: .invalid, reason: "changed-media", operation: "identity", index: index)
                info.issue = issue
                info.payload = nil
                smart.issue = issue
                smart.payload = nil
                records[disk] = ["status": "invalid", "issue": issue.object]
                storageIssues.append(issue)
            } else if let fields {
                storage = tentative
                var record = route?.0 ?? [:]
                let issues = route?.1 ?? []
                record["identity"] = fields
                record["status"] = issues.isEmpty ? "ok" : "partial"
                if !issues.isEmpty { record["issues"] = issues.map(\.object) }
                records[disk] = record
                storageIssues += issues
            } else {
                let issue = info.issue ?? skip
                records[disk] = ["status": issue.status.rawValue, "issue": issue.object]
                storageIssues.append(issue)
            }
            sources += [info, smart]
        }
        if !listed { storageIssues.append(Issue(status: .partial, reason: "disk-list-unavailable")) }
        let hasIdentity = records.values.contains { $0["identity"] != nil }
        sources.append(Source(id: .storage,
                              issue: hasIdentity ? nil : .init(status: .failed, reason: "no-media"),
                              subreads: storageIssues, payload: hasIdentity ? records : nil))
        return sources
    }

    private func execute(_ command: CommandInvocation, disk: String? = nil) async -> (Source, Bool) {
        let outcome = await run(command)
        let (text, exit, problem) = CommandInvocation.checkedText(outcome, operation: "command")
        if let problem {
            return (Source(id: command.id, disk: disk, issue: problem), false)
        }
        guard let text else {
            return (Source(id: command.id, disk: disk, issue: .init(status: .missing, reason: "empty")), false)
        }
        var source = CommandProjection(redaction: redaction).project(command.id, text: text, disk: disk)
        if let exit, exit != 0 {
            if source.issue == nil { source.issue = .init(status: .partial, reason: "nonzero-exit", operation: "command") }
            source.issue?.exit = exit
        }
        return (source, true)
    }
}

struct CommandProjection {
    let redaction: Redaction

    func project(_ id: SourceID, text: String, disk: String? = nil) -> Source {
        var source = Source(id: id, disk: disk)
        // The boot label is fixed by the catalog. Discovered names still need privacy validation.
        if let disk, disk != "disk0", !diskName(disk) || redaction.variable(disk, grammar: "disk[0-9]+") == nil {
            return Source(id: id, issue: .init(status: .invalid, reason: "withheld", operation: "identity"))
        }
        let data = Data(text.utf8)
        switch id {
        case .power, .batt, .custom, .general:
            source.format = .text
            let (payload, withheld) = plain(id, text)
            source.payload = payload
            if withheld > 0 {
                source.subreads = (0..<withheld).map {
                    Issue(status: .invalid, reason: "withheld", operation: "line", index: $0,
                          note: payload != nil ? .linesHidden : nil)
                }
            }
            if source.payload == nil {
                source.issue = .init(status: withheld > 0 ? .invalid : .unsupported,
                                     reason: withheld > 0 ? "withheld" : "no-recognized-lines")
            }
        case .battery, .diskList, .diskInfo:
            source.format = .plist
            let propertyList = try? Encoding.plist.decode(data)
            switch id {
            case .battery:
                if let roots = propertyList as? [Any] {
                    if roots.isEmpty { source.issue = .init(status: .missing, reason: "battery-absent") }
                    else {
                        let sanitized = roots.enumerated().compactMap { index, root -> Object? in
                            guard let root = root as? Object else {
                                source.subreads.append(fieldIssue(root, "battery", index: index))
                                return nil
                            }
                            return battery(root, index: index, issues: &source.subreads)
                        }
                        if sanitized.contains(where: { !$0.isEmpty }) { source.payload = sanitized }
                    }
                }
            case .diskList:
                if let fields = propertyList as? Object, let list = fields["WholeDisks"] as? [Any] {
                    source.payload = ["WholeDisks": list.enumerated().compactMap { index, raw -> String? in
                        guard let disk = raw as? String, diskName(disk) else {
                            source.subreads.append(Issue(status: .invalid, reason: "disk-name", index: index))
                            return nil
                        }
                        guard redaction.variable(disk, grammar: "disk[0-9]+") != nil else {
                            source.subreads.append(Issue(status: .invalid, reason: "withheld", operation: "identity", index: index))
                            return nil
                        }
                        return disk
                    }]
                }
            case .diskInfo:
                if let fields = propertyList as? Object, let disk {
                    if let identity = info(fields, disk: disk, issues: &source.subreads) {
                        source.payload = identity
                    } else { source.issue = .init(status: .invalid, reason: "disk-identity") }
                }
            default: break
            }
        case .hardware, .smartctl:
            if let fields = (try? Encoding.json.decode(data)) as? Object {
                if id == .hardware {
                    source.payload = hardware(fields, issues: &source.subreads)
                } else {
                    source.payload = smart(fields, source: &source)
                }
            }
        default: break
        }
        if source.payload == nil && source.issue == nil {
            source.issue = .init(status: .invalid, reason: "malformed")
        }
        return source
    }

    private func hardware(_ value: Object, issues: inout [Issue]) -> Object? {
        guard let array = value["SPHardwareDataType"] as? [Any], !array.isEmpty else { return nil }
        let fields = [
            ("machine_name", HardwareGrammar.family), ("machine_model", HardwareGrammar.model),
            ("chip_type", HardwareGrammar.processor), ("cpu_type", HardwareGrammar.processor),
            ("physical_memory", #"[0-9]+(?:\.[0-9]+)? (?:KB|MB|GB|TB)"#),
        ]
        var usable = false
        let sanitized = array.enumerated().map { index, item -> Object in
            guard let item = item as? Object else {
                issues.append(fieldIssue(item, "SPHardwareDataType", index: index))
                return [:]
            }
            var row: Object = [:]
            for (key, grammar) in fields {
                guard let raw = item[key] else { continue }
                if let text = raw as? String, let safe = redaction.variable(text, grammar: grammar) { row[key] = safe }
                else { issues.append(.init(status: .invalid, reason: "withheld", operation: key, index: index)) }
            }
            if let raw = item["number_processors"] {
                if let value = integer(raw) { row["number_processors"] = value }
                else if let text = raw as? String, let safe = redaction.variable(text, grammar: HardwareGrammar.tiers) {
                    row["number_processors"] = safe
                } else { issues.append(fieldIssue(raw, "number_processors", index: index)) }
            }
            usable = usable || !row.isEmpty
            return row
        }
        return usable ? ["SPHardwareDataType": sanitized] : nil
    }

    private func info(_ value: Object, disk: String, issues: inout [Issue]) -> Object? {
        let internalDisk = disk == "disk0"
        let bus = value["BusProtocol"] as? String
        let physical = value["VirtualOrPhysical"] as? String
        guard value["DeviceIdentifier"] as? String == disk, value["ParentWholeDisk"] as? String == disk,
              boolean(value["WholeDisk"]) == true, boolean(value["Internal"]) == internalDisk,
              physical == "Physical" || (internalDisk && bus == "Apple Fabric" && physical == "Unknown") else {
            return nil
        }
        var row: Object = ["DeviceIdentifier": disk, "ParentWholeDisk": disk, "WholeDisk": true,
                           "Internal": internalDisk, "VirtualOrPhysical": physical!]
        if let bus {
            if ["Apple Fabric", "PCI-Express", "USB", "SATA", "ATA", "FireWire", "Thunderbolt", "NVMe",
                "SCSI", "SAS", "SD", "Secure Digital", "Unknown", "Virtual Interface", "Disk Image"].contains(bus) {
                row["BusProtocol"] = bus
            } else { issues.append(.init(status: .invalid, reason: "withheld", operation: "BusProtocol")) }
        } else if value["BusProtocol"] != nil { issues.append(fieldIssue(value["BusProtocol"], "BusProtocol")) }
        if let raw = value["SMARTStatus"] {
            if let status = raw as? String,
               ["Verified", "Failing", "Failed", "Not Supported", "Unknown", "Unsupported"].contains(status) {
                row["SMARTStatus"] = status
            } else { issues.append(.init(status: .invalid, reason: "withheld", operation: "SMARTStatus")) }
        }
        if value["MediaName"] is String { row["MediaName"] = "Synthetic Disk" }
        else if value["MediaName"] != nil { issues.append(fieldIssue(value["MediaName"], "MediaName")) }
        return row
    }

    private func smart(_ value: Object, source: inout Source) -> Object? {
        let root = "nvme_smart_health_information_log"
        guard let fields = value[root] as? Object else {
            if value[root] != nil { source.issue = fieldIssue(value[root], root) }
            else if value.keys.contains("ata_smart_attributes") {
                source.issue = .init(status: .unsupported, reason: "ata")
            } else if let metadata = value["smartctl"] as? Object, let messages = metadata["messages"] as? [Object],
                      messages.contains(where: { item in
                          guard item["severity"] as? String == "error", let message = item["string"] as? String else { return false }
                          return matches(message, #"Smartctl open device: /dev/disk[0-9]+ failed: (?:Permission denied|Operation not permitted)"#)
                      }) { source.issue = .init(status: .denied, reason: "device-permission") }
            else if (value["smartctl"] as? Object)?["messages"] != nil {
                source.issue = .init(status: .failed, reason: "tool-error")
            } else { source.issue = .init(status: .missing, reason: "nvme-log") }
            return nil
        }
        var projected: Object = [:]
        for key in ["critical_warning", "temperature", "available_spare", "percentage_used", "power_cycles",
                    "power_on_hours", "unsafe_shutdowns", "media_errors", "num_err_log_entries"] {
            guard let field = fields[key] else { continue }
            if let n = integer(field), key == "temperature" ? Int64(n.stringValue) != nil : UInt64(n.stringValue) != nil {
                projected[key] = n
            } else { source.subreads.append(fieldIssue(field, key)) }
        }
        if projected.isEmpty { source.issue = .init(status: .missing, reason: "nvme-attributes"); return nil }
        return [root: projected]
    }

    private func plain(_ id: SourceID, _ text: String) -> (String?, Int) {
        let condition = "(?:Normal|Service Recommended|Replace Soon|Replace Now|Service Battery)"
        let charge = "(?:charging|discharging|charged|finishing charge|AC attached;[ \\t]*not charging)"
        let state = #"(?:[0-9]+:[0-9]{2} remaining|\(no estimate\)|no estimate|0:00)"#
        let battery = #"[ \t]*-?InternalBattery-[0-9]+[ \t]+[0-9]+%;[ \t]*"# + charge
            + #"(?:;[ \t]*"# + state + #")?(?:[ \t]+present: (?:true|false))?[ \t]*"#
        let settings = "sleep|displaysleep|disksleep|lowpowermode|powermode|powernap|standby|hibernatemode|tcpkeepalive|womp|autorestart|ttyskeepawake|proximitywake|Sleep On Power Button"
        let setting = "[ \\t]+(?:" + settings + ")[ \\t]+-?[0-9]+[ \\t]*"
        let header = #"[ \t]*(?:Battery Power|AC Power):[ \t]*"#
        let grammar: String
        switch id {
        case .power: grammar = #"[ \t]*(?:Cycle Count:[ \t]*[0-9]+|Maximum Capacity:[ \t]*[0-9]+%?|Condition:[ \t]*"# + condition + ")[ \\t]*"
        case .batt: grammar = #"[ \t]*Now drawing from '(?:AC|Battery) Power'[ \t]*|"# + battery
        default: grammar = header + "|" + setting
        }
        var lines: [String] = []
        var withheld = 0
        let split = text.components(separatedBy: "\n")
        for (index, original) in split.enumerated() {
            var line = original
            let ending = index < split.count - 1 ? (line.hasSuffix("\r") ? "\r\n" : "\n") : ""
            if ending == "\r\n" { line.removeLast() }
            if id == .batt {
                line = line.replacingOccurrences(of: #"(?<=InternalBattery-[0-9]{1,10}) \(id=[0-9]+\)"#,
                                                 with: "", options: .regularExpression)
            }
            if id == .general || id == .custom {
                if let open = line.range(of: " (sleep prevented by "), line.hasSuffix(")") {
                    let prefix = String(line[..<open.lowerBound])
                    if matches(prefix, setting) { line = prefix }
                }
            }
            guard matches(line, grammar) else { continue }
            let masked = redaction.anonymized(line)
            guard matches(masked, grammar) else { withheld += 1; continue }
            // Measured digits are independent of identity. The variable condition text is not.
            if id == .power, let marker = masked.range(of: "Condition:"),
               redaction.containsIdentity(String(masked[marker.upperBound...])) {
                withheld += 1
                continue
            }
            lines.append(masked + ending)
        }
        return (lines.isEmpty ? nil : lines.joined(), withheld)
    }

    private func battery(_ root: Object, index: Int, issues: inout [Issue]) -> Object {
        let capacities = ["FullChargeCapacity", "DesignCapacity", "NominalChargeCapacity"]
        let lifetimeKeys = ["MaximumTemperature", "MinimumTemperature", "AverageTemperature", "MaximumChargeCurrent",
                            "MaximumDischargeCurrent", "MaximumPackVoltage", "MinimumPackVoltage", "TotalOperatingTime"]
        let chargerKeys = ["ChargingVoltage", "ChargingCurrent", "NotChargingReason", "SlowChargingReason",
                           "TimeChargingThermallyLimited", "ChargerPower", "ChargerEfficiency"]

        func integers(_ root: Object, _ keys: [String], _ fields: inout [Issue]) -> Object {
            var result: Object = [:]
            for key in keys {
                if let value = root[key] {
                    if let n = integer(value) { result[key] = n }
                    else { fields.append(fieldIssue(value, key, index: index)) }
                }
            }
            return result
        }
        func object(_ root: Object, _ key: String, _ fields: inout [Issue],
                    project: (Object, inout [Issue]) -> Object) -> Object? {
            guard let raw = root[key] else { return nil }
            guard let object = raw as? Object else { fields.append(fieldIssue(raw, key, index: index)); return nil }
            return project(object, &fields)
        }
        func children(_ root: Object, _ fields: inout [Issue],
                      project: (Object, inout [Issue]) -> Object?) -> [Object]? {
            let key = "IORegistryEntryChildren"
            guard let raw = root[key] else { return nil }
            guard let list = raw as? [Any] else { fields.append(fieldIssue(raw, key, index: index)); return nil }
            return list.compactMap { node in
                guard let object = node as? Object else { fields.append(fieldIssue(node, key, index: index)); return nil }
                return project(object, &fields)
            }
        }
        func flags(_ root: Object, _ keys: [String], _ row: inout Object, _ fields: inout [Issue]) {
            for key in keys {
                if let raw = root[key] {
                    if let value = boolean(raw) { row[key] = value }
                    else { fields.append(fieldIssue(raw, key, index: index)) }
                }
            }
        }
        func batteryData(_ data: Object, _ fields: inout [Issue], pack: Bool) -> Object {
            let keys = pack ? ["AppleRawMaxCapacity", "AppleRawCurrentCapacity", "DesignCapacity", "Temperature"] : capacities
            var result = integers(data, keys, &fields)
            result["LifetimeData"] = object(data, "LifetimeData", &fields) { integers($0, lifetimeKeys, &$1) }
            if !pack, let raw = data["CellVoltage"] {
                if let list = raw as? [Any], list.allSatisfy({ integer($0) != nil }) {
                    result["CellVoltage"] = list.compactMap(integer)
                } else { fields.append(fieldIssue(raw, "CellVoltage", index: index)) }
            }
            return result
        }
        var row = integers(root, ["Voltage", "Amperage", "Temperature", "CurrentCapacity", "AvgTimeToEmpty", "AvgTimeToFull",
                                  "AppleRawCurrentCapacity", "AppleRawMaxCapacity", "DesignCapacity", "CycleCount", "DesignCycleCount9C"],
                           &issues)
        flags(root, ["ExternalConnected", "IsCharging", "FullyCharged"], &row, &issues)
        row["BatteryData"] = object(root, "BatteryData", &issues) { batteryData($0, &$1, pack: false) }
        row["ChargerData"] = object(root, "ChargerData", &issues) { integers($0, chargerKeys, &$1) }
        let disconnected = boolean(root["ExternalConnected"]) == false
        var missingWatts = fieldIssue(nil, "Watts", index: index)
        if disconnected { missingWatts.note = .onBattery }
        if root["AdapterDetails"] == nil && disconnected { issues.append(missingWatts) }
        row["AdapterDetails"] = object(root, "AdapterDetails", &issues) { adapter, fields in
            var entry = integers(adapter, ["Watts", "AdapterVoltage", "Current", "UsbHvcHvcIndex"], &fields)
            if adapter["Watts"] == nil { fields.append(missingWatts) }
            flags(adapter, ["IsWireless"], &entry, &fields)
            if let raw = adapter["UsbHvcMenu"] {
                if let list = raw as? [Any] {
                    entry["UsbHvcMenu"] = list.map { item -> Object in
                        if let item = item as? Object { return integers(item, ["Index", "MaxVoltage", "MaxCurrent"], &fields) }
                        fields.append(fieldIssue(item, "UsbHvcMenu", index: index))
                        return [:]
                    }
                } else { fields.append(fieldIssue(raw, "UsbHvcMenu", index: index)) }
            }
            return entry
        }
        row["IORegistryEntryChildren"] = children(root, &issues) { child, fields in
            switch child["IOObjectClass"] as? String {
            case "AppleChargerData":
                var result: Object = ["IOObjectClass": "AppleChargerData"]
                result["ChargerData"] = object(child, "ChargerData", &fields) { integers($0, chargerKeys, &$1) }
                return result
            case "AppleSmartBatteryPack":
                var result: Object = ["IOObjectClass": "AppleSmartBatteryPack"]
                result["BatteryData"] = object(child, "BatteryData", &fields) { batteryData($0, &$1, pack: true) }
                result["IORegistryEntryChildren"] = children(child, &fields) { bank, bankFields in
                    guard bank["IOObjectClass"] as? String == "AppleSmartBatteryBank" else { return nil }
                    var projected: Object = ["IOObjectClass": "AppleSmartBatteryBank"]
                    projected["BatteryData"] = object(bank, "BatteryData", &bankFields) { data, fieldIssues in
                        if data["CellVoltage"] == nil { fieldIssues.append(fieldIssue(nil, "CellVoltage", index: index)) }
                        return integers(data, ["CellVoltage"], &fieldIssues)
                    }
                    if bank["BatteryData"] == nil { bankFields.append(fieldIssue(nil, "CellVoltage", index: index)) }
                    return projected
                }
                return result
            default: return nil
            }
        }
        return row
    }
}
