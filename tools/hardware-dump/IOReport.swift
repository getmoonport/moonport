import CoreFoundation
import Darwin
import Foundation

enum ReportScope: String {
    case all, cpu

    static func live(_ scope: ReportScope) async -> CommandOutcome {
        var environment = CommandRunner.defaultEnvironment
        environment["MOONPORT_HARDWARE_REPORT_CHILD"] = "1"
        return await CommandRunner.run(CommandLine.arguments[0], [scope == .all ? "_report-all" : "_report-cpu"],
                                       timeout: 15, environment: environment)
    }
}

enum IOReportInventory {
    static let group = "CPU Stats"
    static let subgroup = "CPU Complex Performance States"
    private static let library = "/usr/lib/libIOReport.dylib"
    private typealias CopyAll = @convention(c) (UInt64, UInt64) -> Unmanaged<CFDictionary>?
    private typealias CopyGroup = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFDictionary>?
    private typealias GetLabel = @convention(c) (CFDictionary) -> Unmanaged<CFString>?

    private static let words: Set<String> = Set("""
        cpu ecpu pcpu gpu igpu agx ane npu neural amcc dcs soc die dies core cores stats statistics complex complexes
        performance efficiency state states pstates pstate power energy model thermal temperature temp sensor sensors
        frequency frequencies freq clock clocks clk residency residencies idle active sleep awake wake domain domains
        execution busy cycles cycle instructions retired stall stalls request requests read reads write writes rx tx
        receive transmit count counts total summary sum max min avg average limit limits time events event utilization
        voltage current dram sram ram memory cache l1 l2 l3 system controller controllers link links lane lanes fabric
        bandwidth bw bytes byte latency speed packets packet error errors traffic io input output pci pcie usb nvme
        nand storage disk thunderbolt display dcp media codec encoder decoder encode decode video graphics hardware
        audio also cluster clusters die die0 die1 rail rails supply efficiency per channel channels ddr spp pmgr pmu
        watchdog off on entry exit transition transitions user kernel level levels battery charge chargeback ac
        engine engines group groups port ports down up slots slot feature features scaler bus buses dramc sramc
        accelerator accelerators source sources counter counters powerstate powerstates in out all e p es ps data
        port0 port1 port2 port3 mtu dispatch interrupt interrupts anp nclk gclk iclk mclk hclk eclk pclk sys
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    private static let interruptGroup = "Interrupt Statistics (by index)"
    private static let endpoint = "AOP endpoint [0-9]{2}"
    private static let interruptChannels = [
        "Second Level Interrupt Handler System Time (MATUs)",
        "   Second Level Interrupt Handler CPU Time (MATUs)",
        "        First Level Interrupt Handler Time (MATUs)",
        "              Second Level Interrupt Handler Count",
        "               First Level Interrupt Handler Count",
    ]

    private enum Context: Hashable { case absent, withheld, visible(String) }
    private enum Role: Hashable {
        case group, subgroup(Context), channel(Context, Context)

        func admits(_ text: String) -> Bool {
            switch self {
            case .group:
                return [interruptGroup, "SoC Stats", IOReportInventory.group, "GPU Stats", "Energy Model",
                        "AOP", "PMP", "AMC Stats", "DCP"].contains(text) || matches(text, endpoint)
            case .subgroup(let parent):
                switch parent {
                case .visible(interruptGroup): return matches(text, "(?:aes|aop|bluetooth|pmgr|dart-apcie[0-9]) [0-9]")
                case .visible("SoC Stats"): return text == "PMGR Counters"
                case .visible(IOReportInventory.group):
                    return text == IOReportInventory.subgroup || text == "CPU Complex Voltage State Time"
                case .visible("GPU Stats"): return text == "Temperature"
                case .visible(let name): return matches(name, endpoint) && text == "wake reasons"
                case .absent, .withheld: return false
                }
            case .channel(.visible(interruptGroup), _):
                return interruptChannels.contains(text)
            case .channel(.visible("SoC Stats"), .visible("PMGR Counters")):
                return matches(text, "(?:PWR|CLK|EVT)[0-9]{3}")
            case .channel(.visible(IOReportInventory.group), .visible("CPU Complex Voltage State Time")):
                return matches(text, "(?:ECPM|PCPM) v[0-9]{1,2}(?: idle)?")
            case .channel(.visible(IOReportInventory.group), .visible(IOReportInventory.subgroup)):
                return matches(text, "(?:ECPM|PCPM)")
            case .channel(.visible("GPU Stats"), .visible("Temperature")):
                return matches(text, "Tg[0-9]{1,2}a (?:Latest|Max|Min|Sum|Sum Count)")
            case .channel(.visible("Energy Model"), .absent):
                return matches(text, "(?:AVE|ISP|MSR|VDEC)")
            default: return false
            }
        }
    }

    private static func label(_ text: String, role: Role, redaction: Redaction) -> String? {
        guard text.utf8.count <= 255 else { return nil }
        if role.admits(text) { return redaction.variable(text, grammar: "[ -~]+") }
        guard matches(text, "[A-Za-z0-9][A-Za-z0-9 _.:()+%,-]*") else { return nil }
        let parts = text.lowercased().split { !$0.isASCII || !($0.isLetter || $0.isNumber) }
        guard !parts.isEmpty, parts.allSatisfy({ part in
            words.contains(String(part)) ||
                matches(String(part), "(?:cpu|ecpu|pcpu|gpu|ane|p|e|die|core|cluster|rail|l|soc|pll|port|dram|ch|pmgr)[0-9]{1,3}|[0-9]{1,6}(?:mhz|ghz|khz|hz|mw|mv|ms|us|ns)?")
        }) else { return nil }
        return redaction.variable(text, grammar: "[A-Za-z0-9][A-Za-z0-9 _.:()+%,-]*")
    }

    private struct Labels {
        let redaction: Redaction
        private struct Key: Hashable {
            let bytes: Data
            let role: Role
        }
        private var results: [Key: String?] = [:]

        init(redaction: Redaction) { self.redaction = redaction }

        mutating func validated(_ text: String, as role: Role) -> String? {
            let key = Key(bytes: Data(text.utf8), role: role)
            if let cached = results[key] { return cached }
            let result = IOReportInventory.label(text, role: role, redaction: redaction)
            results[key] = .some(result)
            return result
        }
    }

    static func project(_ channels: [(String?, String?, String?)?], scope: ReportScope,
                        redaction: Redaction) -> Object {
        var groups: [Data: Int] = [:]
        var subgroups: [Data: Int] = [:]
        var names: [Data: Int] = [:]
        func id(_ name: String, in ids: inout [Data: Int]) -> Int {
            let key = Data(name.utf8)
            if let existing = ids[key] { return existing }
            let id = ids.count
            ids[key] = id
            return id
        }
        var labels = Labels(redaction: redaction)
        let rows = channels.enumerated().map { ordinal, channel -> Object in
            var row: Object = ["ordinal": ordinal]
            guard let (rawGroup, sub, name) = channel else {
                row["issues"] = ["entry-type"]
                return row
            }
            var issues: [String] = []
            var groupContext = Context.absent
            var subgroupContext = Context.absent
            if scope == .cpu {
                row["groupOrdinal"] = 0
                row["group"] = group
                row["subgroup"] = subgroup
                groupContext = .visible(group)
                subgroupContext = .visible(subgroup)
            } else {
                if let rawGroup, !rawGroup.isEmpty {
                    row["groupOrdinal"] = id(rawGroup, in: &groups)
                    if let accepted = labels.validated(rawGroup, as: .group) {
                        row["group"] = accepted
                        groupContext = .visible(accepted)
                    } else {
                        groupContext = .withheld
                        issues.append("group-withheld")
                    }
                } else { issues.append("group-missing") }
                if let sub, !sub.isEmpty {
                    if let accepted = labels.validated(sub, as: .subgroup(groupContext)) {
                        row["subgroup"] = accepted
                        subgroupContext = .visible(accepted)
                    } else {
                        subgroupContext = .withheld
                        issues.append("subgroup-withheld")
                        row["subgroupOrdinal"] = id(sub, in: &subgroups)
                    }
                }
            }
            if let name, !name.isEmpty {
                row["channel"] = labels.validated(name, as: .channel(groupContext, subgroupContext))
                if row["channel"] == nil {
                    issues.append("channel-withheld")
                    row["channelOrdinal"] = id(name, in: &names)
                }
            } else { issues.append("channel-missing") }
            if !issues.isEmpty { row["issues"] = issues }
            return row
        }
        return ["scope": scope.rawValue, "rows": rows]
    }

    private static func query(_ scope: ReportScope, redaction: Redaction) -> Object {
        func failure(_ reason: String) -> Object { ["failure": reason] }
        guard let handle = dlopen(library, RTLD_NOW | RTLD_LOCAL) else { return failure("library") }
        defer { dlclose(handle) }
        guard let channelSymbol = dlsym(handle, "IOReportChannelGetChannelName") else { return failure("channel-symbol") }
        let channelName = unsafeBitCast(channelSymbol, to: GetLabel.self)
        let dictionary: CFDictionary?
        var groupName: GetLabel?
        var subgroupName: GetLabel?
        switch scope {
        case .all:
            guard let copy = dlsym(handle, "IOReportCopyAllChannels") else { return failure("enumeration-symbol") }
            guard let getGroup = dlsym(handle, "IOReportChannelGetGroup") else { return failure("group-symbol") }
            guard let getSubgroup = dlsym(handle, "IOReportChannelGetSubGroup") else { return failure("subgroup-symbol") }
            groupName = unsafeBitCast(getGroup, to: GetLabel.self)
            subgroupName = unsafeBitCast(getSubgroup, to: GetLabel.self)
            dictionary = unsafeBitCast(copy, to: CopyAll.self)(0, 0)?.takeRetainedValue()
        case .cpu:
            guard let copy = dlsym(handle, "IOReportCopyChannelsInGroup") else { return failure("target-symbol") }
            dictionary = unsafeBitCast(copy, to: CopyGroup.self)(group as CFString, subgroup as CFString, 0, 0, 0)?
                .takeRetainedValue()
        }
        guard let dictionary else { return failure("no-dictionary") }
        guard CFGetTypeID(dictionary) == CFDictionaryGetTypeID(),
              let channels = (dictionary as NSDictionary)["IOReportChannels"] as? NSArray else {
            return failure("array-type")
        }
        // Getters hold borrowed references whose lifetime is bounded by the channel dictionary.
        let values: [(String?, String?, String?)?] = channels.map { entry in
            guard let entry = entry as? NSDictionary else { return nil }
            let cf = entry as CFDictionary
            return (groupName?(cf)?.takeUnretainedValue() as String?,
                    subgroupName?(cf)?.takeUnretainedValue() as String?,
                    channelName(cf)?.takeUnretainedValue() as String?)
        }
        return project(values, scope: scope, redaction: redaction)
    }

    static func child(_ scope: ReportScope) -> Int32 {
        let redaction = Redaction(identity: ReportIdentityReader.current())
        guard let data = try? Encoding.json.encode(query(scope, redaction: redaction)),
              data.count <= CommandRunner.outputCap else { return 1 }
        do {
            try FileHandle.standardOutput.write(contentsOf: data)
            return 0
        } catch { return 1 }
    }

    static func checked(_ reply: CommandOutcome, scope: ReportScope, redaction: Redaction) -> (Object?, Issue?) {
        let operation = scope.rawValue
        let (text, exit, problem) = CommandInvocation.checkedText(reply, operation: operation)
        if let problem { return (nil, problem) }
        if let exit, exit != 0 {
            return (nil, Issue(status: .failed, reason: "child-exit", operation: operation, exit: exit))
        }
        guard let text, let value = (try? Encoding.json.decode(Data(text.utf8))) as? Object else {
            return (nil, Issue(status: .invalid, reason: "reply", operation: operation))
        }
        if value.count == 1, let reason = value["failure"] as? String {
            let symbols = ["library", "channel-symbol", "enumeration-symbol", "group-symbol", "subgroup-symbol", "target-symbol"]
            if symbols.contains(reason) { return (nil, Issue(status: .unsupported, reason: reason, operation: operation)) }
            if reason == "no-dictionary" || reason == "array-type" {
                return (nil, Issue(status: reason == "array-type" ? .invalid : .missing, reason: reason, operation: operation))
            }
        }
        guard value.count == 2, value["scope"] as? String == scope.rawValue,
              let rows = value["rows"] as? [Object] else {
            return (nil, Issue(status: .invalid, reason: "reply", operation: operation))
        }
        var validator = Rows(scope: scope, labels: Labels(redaction: redaction))
        for (ordinal, row) in rows.enumerated() {
            guard validator.accepts(row, at: ordinal) else {
                return (nil, Issue(status: .invalid, reason: "reply-row", operation: operation, index: ordinal))
            }
        }
        guard !rows.isEmpty else { return (nil, Issue(status: .missing, reason: "empty", operation: operation)) }
        return (value, nil)
    }

    private struct Rows {
        private static let keys: Set<String> = [
            "ordinal", "groupOrdinal", "group", "subgroupOrdinal", "subgroup", "channelOrdinal", "channel", "issues",
        ]
        let scope: ReportScope
        var labels: Labels
        private var groups: [Context] = []
        private var groupIDs: [String: Int] = [:]
        private var subgroups = 0
        private var channels = 0

        init(scope: ReportScope, labels: Labels) {
            self.scope = scope
            self.labels = labels
        }

        private static func ordinal(_ raw: Any?, at index: Int) -> Int? {
            guard let value = integer(raw), let id = Int(value.stringValue), (0...index).contains(id) else { return nil }
            return id
        }

        private static func acceptsHidden(_ raw: Any?, required: Bool, at index: Int, count: inout Int) -> Bool {
            guard required else { return raw == nil }
            guard let id = ordinal(raw, at: index), id <= count else { return false }
            if id == count { count += 1 }
            return true
        }

        mutating func accepts(_ row: Object, at index: Int) -> Bool {
            guard Set(row.keys).isSubset(of: Self.keys), Self.ordinal(row["ordinal"], at: index) == index,
                  row["issues"] == nil || row["issues"] is [String] else { return false }
            let issues = row["issues"] as? [String] ?? []
            if issues == ["entry-type"] { return row.count == 2 }
            let groupName = row["group"] as? String
            let sub = row["subgroup"] as? String
            let name = row["channel"] as? String
            guard (row["group"] == nil || groupName != nil), (row["subgroup"] == nil || sub != nil),
                  (row["channel"] == nil || name != nil) else { return false }
            var remaining = Set(issues)
            guard remaining.count == issues.count else { return false }
            let groupContext: Context
            if scope == .cpu {
                guard groupName == group, sub == subgroup,
                      Self.ordinal(row["groupOrdinal"], at: index) == 0 else { return false }
                groupContext = .visible(group)
            } else if let id = Self.ordinal(row["groupOrdinal"], at: index) {
                if let groupName {
                    guard labels.validated(groupName, as: .group) != nil,
                          groupIDs[groupName].map({ $0 == id }) ?? true else { return false }
                    groupIDs[groupName] = id
                    groupContext = .visible(groupName)
                } else {
                    guard remaining.remove("group-withheld") != nil else { return false }
                    groupContext = .withheld
                }
                guard id <= groups.count else { return false }
                if id == groups.count { groups.append(groupContext) }
                else if groups[id] != groupContext { return false }
            } else {
                guard row["groupOrdinal"] == nil, groupName == nil,
                      remaining.remove("group-missing") != nil else { return false }
                groupContext = .absent
            }
            let context: Context
            let hiddenSubgroup = sub == nil && remaining.remove("subgroup-withheld") != nil
            if let sub {
                guard scope == .cpu || labels.validated(sub, as: .subgroup(groupContext)) != nil else { return false }
                context = .visible(sub)
            } else { context = hiddenSubgroup ? .withheld : .absent }
            guard Self.acceptsHidden(row["subgroupOrdinal"], required: hiddenSubgroup, at: index, count: &subgroups) else {
                return false
            }
            let hiddenChannel: Bool
            if let name {
                guard labels.validated(name, as: .channel(groupContext, context)) != nil else { return false }
                hiddenChannel = false
            } else {
                hiddenChannel = remaining.remove("channel-withheld") != nil
                if !hiddenChannel && remaining.remove("channel-missing") == nil { return false }
            }
            return remaining.isEmpty &&
                Self.acceptsHidden(row["channelOrdinal"], required: hiddenChannel, at: index, count: &channels)
        }
    }

    @MainActor
    static func capture(query: (ReportScope) async -> CommandOutcome, redaction: Redaction) async -> Source {
        var (value, problem) = checked(await query(.all), scope: .all, redaction: redaction)
        var issues = problem.map { [$0] } ?? []
        if value == nil && !Task.isCancelled {
            (value, problem) = checked(await query(.cpu), scope: .cpu, redaction: redaction)
            if let problem { issues.append(problem) }
        }
        guard var value, let rows = value["rows"] as? [Object] else {
            return Source(id: .ioreport, issue: problem ?? .init(status: .failed, reason: "cancelled"), subreads: issues)
        }
        let all = value["scope"] as? String == ReportScope.all.rawValue
        let broadProven = all && demonstratesBroadScope(rows)
        value["broadProven"] = broadProven
        if all && !broadProven { issues.append(.init(status: .partial, reason: "broad-scope", operation: "all")) }
        let usable = rows.contains { $0["channel"] != nil }
        var hidden = 0
        for (index, row) in rows.enumerated() {
            for code in (row["issues"] as? [String] ?? []) {
                let withheld = ["group-withheld", "subgroup-withheld", "channel-withheld"].contains(code)
                issues.append(.init(status: .partial, reason: code, operation: "channel", index: index,
                                    note: withheld && usable ? .labelsHidden : nil))
                if withheld { hidden += 1 }
            }
        }
        let cpu = rows.filter { $0["group"] as? String == group && $0["subgroup"] as? String == subgroup }
        for name in ["ECPU", "PCPU"] {
            let present = cpu.contains { $0["channel"] as? String == name }
            value[name] = present
            if !present { issues.append(.init(status: .missing, reason: "channel", operation: name)) }
        }
        value["withheldLabels"] = hidden
        return Source(id: .ioreport, subreads: issues, payload: value)
    }

    static func demonstratesBroadScope(_ rows: [Object]) -> Bool {
        if rows.contains(where: { ($0["group"] as? String).map { $0 != group } == true }) { return true }
        let ids = Set(rows.compactMap { integer($0["groupOrdinal"])?.intValue })
        let cpu = Set(rows.compactMap { row -> Int? in
            guard row["group"] as? String == group else { return nil }
            return integer(row["groupOrdinal"])?.intValue
        })
        return !cpu.isEmpty && !ids.subtracting(cpu).isEmpty
    }
}
