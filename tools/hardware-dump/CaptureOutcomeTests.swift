import Foundation

private final class OutcomeSMC: SMCTransport {
    var keys: [String?] = ["Te01", "Te02", "Te02"]
    var rejected: Set<String> = ["Te02"]
    private(set) var calls: [String] = []
    private(set) var scannedIndices: [Int] = []
    private(set) var closed = false

    func open() -> Issue? { nil }
    func close() { closed = true }

    func call(selector: UInt32, input: Data) -> SMCReply {
        var reply = Data(count: SMCWire.size)
        let code = SMCWire.uint(input, at: 0)
        switch input[42] {
        case 8:
            let index = Int(SMCWire.uint(input, at: 44))
            scannedIndices.append(index)
            if let key = keys[index] { SMCWire.put(SMCWire.code(key), into: &reply, at: 0) }
            else { reply[40] = 1 }
        case 9:
            SMCWire.put(4, into: &reply, at: 28)
            SMCWire.put(SMCWire.code(code == SMCWire.code("#KEY") ? "ui32" : "flt "), into: &reply, at: 32)
        case 5:
            let key = SMCWire.text(code) ?? ""
            calls.append(key)
            let bits = key == "#KEY" ? UInt32(keys.count).bigEndian : Float(rejected.contains(key) ? 200 : 42).bitPattern
            SMCWire.put(bits, into: &reply, at: 48)
        default: reply[40] = 1
        }
        return SMCReply(bytes: reply, size: reply.count)
    }
}

extension HardwareDumpTests {
    private typealias Channel = (String?, String?, String?)

    private static let irq = "Interrupt Statistics (by index)"
    private static let irqNames = [
        "Second Level Interrupt Handler System Time (MATUs)",
        "   Second Level Interrupt Handler CPU Time (MATUs)",
        "        First Level Interrupt Handler Time (MATUs)",
        "              Second Level Interrupt Handler Count",
        "               First Level Interrupt Handler Count",
    ]
    private static let cpuGroup = "CPU Stats"
    private static let cpuPerformance = "CPU Complex Performance States"
    private static let cpuVoltage = "CPU Complex Voltage State Time"
    private static let temperatureSuffixes = ["Latest", "Max", "Min", "Sum", "Sum Count"]
    private static let energyNames = ["AVE", "ISP", "MSR", "VDEC"]

    private static func makeReport(_ rows: [Channel?], scope: ReportScope = .all) throws -> CommandOutcome {
        outcome(try encoded(IOReportInventory.project(rows, scope: scope, redaction: projection.redaction), .json))
    }

    private static func channelSource(_ rows: [Channel?]) async throws -> Source {
        let reply = try makeReport(rows)
        return await IOReportInventory.capture(query: { _ in reply }, redaction: projection.redaction)
    }

    static func d6Channels() async throws {
        let hidden = "/Users/fixture&Owner/private-channel"
        let irqSubgroups = ["aes 0", "aop 9", "bluetooth 2", "pmgr 4", "dart-apcie0 0", "dart-apcie9 9"]
        var accepted: [Channel] = irqNames.map { (irq, nil, $0) }
        accepted += irqSubgroups.map { (irq, $0, irqNames[0]) }
        accepted += ["PWR000", "CLK999", "EVT017"].map { ("SoC Stats", "PMGR Counters", $0) }
        accepted += ["ECPM v0", "PCPM v99", "ECPM v12 idle", "PCPM v9 idle"].map { (cpuGroup, cpuVoltage, $0) }
        accepted += ["ECPU", "PCPU", "ECPM", "PCPM"].map { (cpuGroup, cpuPerformance, $0) }
        accepted += temperatureSuffixes.enumerated().map { ("GPU Stats", "Temperature", "Tg\($0.offset == 0 ? "0" : "99")a \($0.element)") }
        accepted += energyNames.map { ("Energy Model", nil, $0) }
        accepted += ["AOP", "PMP", "AMC Stats", "DCP"].map { ($0, nil, "Count") }
        accepted += [("AOP endpoint 00", "wake reasons", nil), ("AOP endpoint 99", "wake reasons", nil)]
        let maxLength = String(repeating: "Count ", count: 42) + "CPU"
        accepted.append(("SoC Stats", nil, maxLength))
        let hiddenRows: [Channel?] = [(irq, hidden, irqNames[0]), (hidden, hidden, hidden),
                                       (hidden, hidden, hidden), (hidden, hidden + "-2", hidden + "-2"),
                                       (nil, nil, nil), nil, ("AOP endpoint 07", "wake reasons", hidden)]
        let input: [Channel?] = accepted.map(Optional.some) + [accepted[0]] + hiddenRows
        let reply = try makeReport(input)
        let source = await IOReportInventory.capture(query: { _ in reply }, redaction: projection.redaction)
        guard let payload = source.payload as? Object, let rows = payload["rows"] as? [Object] else { throw Failure() }
        try check(rows.count == input.count && !reply.stdout.contains("private-channel"), "V3 D6 projection")
        for (index, tuple) in (accepted + [accepted[0]]).enumerated() {
            let row = rows[index]
            try check(row["ordinal"] as? Int == index && row["group"] as? String == tuple.0 &&
                      row["subgroup"] as? String == tuple.1 && row["channel"] as? String == tuple.2, "V3 D6 spelling")
        }
        let tail = Array(rows.suffix(hiddenRows.count))
        try check(tail.compactMap { $0["subgroupOrdinal"] as? Int } == [0, 0, 0, 1] &&
                  tail.compactMap { $0["channelOrdinal"] as? Int } == [0, 0, 1, 0] &&
                  tail[1]["groupOrdinal"] as? Int == tail[3]["groupOrdinal"] as? Int &&
                  tail[0]["channel"] as? String == irqNames[0] && tail[5]["issues"] as? [String] == ["entry-type"] &&
                  tail[4]["issues"] as? [String] == ["group-missing", "channel-missing"] &&
                  payload["withheldLabels"] as? Int == 11, "V3 D6 withheld relationships")
        let fresh = IOReportInventory.project([hiddenRows[3], hiddenRows[1]], scope: .all, redaction: projection.redaction)
        try check((fresh["rows"] as? [Object])?.compactMap { $0["channelOrdinal"] as? Int } == [0, 1],
                  "V3 D6 fresh numbering")
        let artifact = try source.prepared().1
        try check(artifact.map { !String(decoding: $0.bytes, as: UTF8.self).contains("private-channel") } == true,
                  "V3 D6 publication bytes")

        let wrong: [Channel] = [
            ("GPU Stats", "PMGR Counters", "PWR000"), ("SoC Stats", "Temperature", "PWR000"),
            ("SoC Stats", "PMGR Counters", "pwr000"), ("SoC Stats", "PMGR Counters", "PWR00"),
            ("SoC Stats", "PMGR Counters", "PWR0000"), ("SoC Stats", "PMGR Counters", "PWR０００"),
            ("SoC Stats", "PMGR Counters", "PWR000\n"), (cpuGroup, cpuVoltage, "ECPM v"),
            (cpuGroup, cpuVoltage, "ECPM v100"), (cpuGroup, cpuPerformance, "PCPM v9 idle"),
            ("GPU Stats", "Temperature", "Tga Latest"), ("GPU Stats", "Temperature", "Tg100a Sum"),
            ("Energy Model", hidden, "AVE"), ("Energy Model", "Count", "AVE"), (hidden, nil, "AVE"),
            (irq, nil, " " + irqNames[0]), (irq, nil, String(irqNames[4].dropFirst())),
            ("interrupt Statistics (by index)", nil, irqNames[0]), ("AOP endpoint 0", "wake reasons", "AVE"),
            ("AOP endpoint 000", "wake reasons", hidden), ("AOP endpoint 00", "wake reasons", "Alarm"),
            ("Count", nil, maxLength + " "),
        ]
        for deniedFirst in [true, false] {
            let pair = deniedFirst ? wrong + accepted : accepted + wrong
            let denied = deniedFirst ? 0..<wrong.count : accepted.count..<pair.count
            let allowed = deniedFirst ? wrong.count..<pair.count : 0..<accepted.count
            let reply = try makeReport(pair.map(Optional.some))
            let checked = IOReportInventory.checked(reply, scope: .all, redaction: projection.redaction)
            guard let output = checked.0?["rows"] as? [Object], output.count == pair.count else { throw Failure() }
            let invalid = output[denied]
            try check(invalid.allSatisfy { $0["channel"] == nil && $0["channelOrdinal"] != nil }, "V3 D6 context")
            for (row, tuple) in zip(output[allowed], accepted) {
                try check(row["group"] as? String == tuple.0 && row["subgroup"] as? String == tuple.1 &&
                          row["channel"] as? String == tuple.2, "V3 D6 valid context")
            }
        }
        let targeted = try makeReport([("Ignored", "Ignored", "ECPM"), (nil, nil, "PCPM"), (nil, nil, "ECPU"),
                                       (nil, nil, "PCPU"), (nil, nil, "ECPM v12 idle")], scope: .cpu)
        let cpu = IOReportInventory.checked(targeted, scope: .cpu, redaction: projection.redaction).0
        try check((cpu?["rows"] as? [Object])?.compactMap { $0["channel"] as? String } == ["ECPM", "PCPM", "ECPU", "PCPU"],
                  "V3 D6 fixed CPU context")

        let colliding = Redaction(identity: .init(homePath: "", shortUserName: "", fullUserName: "", computerName: "PMGR Counters"))
        let child = try makeReport([("SoC Stats", "PMGR Counters", "PWR000")])
        try check(IOReportInventory.checked(child, scope: .all, redaction: colliding).1?.reason == "reply-row",
                  "V3 D6 independent privacy")
        let vetoed = IOReportInventory.project([("SoC Stats", "PMGR Counters", "PWR000")], scope: .all, redaction: colliding)
        let vetoedRows = vetoed["rows"] as? [Object]
        try check(vetoedRows?.first?["issues"] as? [String] == ["subgroup-withheld", "channel-withheld"], "V3 D6 contextual veto")
        let channelIdentity = Redaction(identity: .init(homePath: "", shortUserName: "", fullUserName: "", macSerial: "PWR000"))
        let channelVeto = IOReportInventory.project([("SoC Stats", "PMGR Counters", "PWR000")], scope: .all, redaction: channelIdentity)
        try check((channelVeto["rows"] as? [Object])?.first?["issues"] as? [String] == ["channel-withheld"] &&
                  IOReportInventory.checked(child, scope: .all, redaction: channelIdentity).1?.reason == "reply-row",
                  "V3 D6 literal identity veto")
        let nonASCII = IOReportInventory.project(
            [(irq, "aes 10", "a\u{0301}"), (irq, "aes 1", "\u{00e1}"), (irq, "aes 1", "a\u{0301}")],
            scope: .all, redaction: projection.redaction
        )["rows"] as? [Object]
        try check(nonASCII?.compactMap { $0["channelOrdinal"] as? Int } == [0, 1, 0] &&
                  nonASCII?.first?["subgroupOrdinal"] as? Int == 0, "V3 D6 raw byte identity")

        let first: Object = ["ordinal": 0, "group": "SoC Stats", "groupOrdinal": 0, "subgroup": "PMGR Counters", "channel": "PWR000"]
        let second: Object = ["ordinal": 1, "group": "SoC Stats", "groupOrdinal": 0, "subgroupOrdinal": 0, "channelOrdinal": 0,
                              "issues": ["subgroup-withheld", "channel-withheld"]]
        let mutations: [Object] = [
            ["ordinal": true], ["ordinal": 1.5], ["group": "GPU Stats"], ["groupOrdinal": 1],
            ["channel": "PWR000"], ["subgroupOrdinal": 1], ["channelOrdinal": 1], ["channelOrdinal": -1],
            ["channelOrdinal": true], ["channelOrdinal": UInt64.max], ["private": hidden],
            ["issues": ["subgroup-withheld", "subgroup-withheld", "channel-withheld"]],
            ["issues": ["entry-type"]], ["issues": ["subgroup-withheld", "channel-missing"]],
            ["issues": ["group-withheld", "subgroup-withheld", "channel-withheld"]],
        ]
        for mutation in mutations {
            let forged = second.merging(mutation) { _, replacement in replacement }
            let reply = outcome(try encoded(["scope": "all", "rows": [first, forged]], .json))
            try check(IOReportInventory.checked(reply, scope: .all, redaction: projection.redaction).1?.reason == "reply-row",
                      "V3 D6 parent row validation")
        }
        let forgedContext: Object = ["ordinal": 0, "group": "GPU Stats", "groupOrdinal": 0, "subgroup": "Temperature", "channel": "PWR000"]
        let forgedReply = outcome(try encoded(["scope": "all", "rows": [forgedContext]], .json))
        try check(IOReportInventory.checked(forgedReply, scope: .all, redaction: projection.redaction).1?.reason == "reply-row",
                  "V3 D6 parent context validation")
        let decimal = outcome(#"{"scope":"all","rows":[{"ordinal":0,"groupOrdinal":0.0,"group":"SoC Stats","channel":"Count"}]}"#)
        try check(IOReportInventory.checked(decimal, scope: .all, redaction: projection.redaction).1?.reason == "reply-row",
                  "V3 D6 integer ordinal")
    }

    static func d6Outcomes() async throws {
        let healthy = Source(id: .gpu, payload: ["gpu": 1])
        let cpu: [Channel?] = [(cpuGroup, cpuPerformance, "ECPU"), (cpuGroup, cpuPerformance, "PCPU")]
        let channels = try await channelSource(cpu + [("SoC Stats", "/private/withheld-label", "Count")])
        let noBroad = try await channelSource(cpu + [(cpuGroup, nil, "/private/withheld-label")])
        let goodPower = "Cycle Count: 3\n"
        let lines = projection.project(.power, text: goodPower + "Condition: Normal\n")
        let noLines = projection.project(.power, text: "Condition: Normal\n")
        let smc = OutcomeSMC()
        let sensors = SMCCapture.capture(smc, redaction: projection.redaction)
        let noSensors = OutcomeSMC()
        noSensors.rejected.insert("Te01")
        let failedSensors = SMCCapture.capture(noSensors, redaction: projection.redaction)
        let invalidIndex = OutcomeSMC()
        invalidIndex.keys.append(nil)
        let mixedSensors = SMCCapture.capture(invalidIndex, redaction: projection.redaction)
        let invalidFixed = OutcomeSMC()
        invalidFixed.rejected.insert("TCMb")
        let fixedFailure = SMCCapture.capture(invalidFixed, redaction: projection.redaction)

        func battery(_ roots: [Object]) throws -> Source { projection.project(.battery, text: try encoded(roots, .plist)) }
        let off: Object = ["ExternalConnected": false, "AdapterDetails": Object()]
        let on: Object = ["ExternalConnected": true, "AdapterDetails": ["Watts": 67]]
        let power = try battery([off, on, ["ExternalConnected": false]])
        let malformed: [Object] = [
            ["ExternalConnected": true, "AdapterDetails": Object()], ["AdapterDetails": Object()],
            ["ExternalConnected": 0, "AdapterDetails": Object()],
            ["ExternalConnected": false, "AdapterDetails": ["Watts": "invalid"]],
            ["ExternalConnected": false, "AdapterDetails": false],
            ["ExternalConnected": false, "BatteryData": false],
        ]
        let boot = try encoded(["DeviceIdentifier": "disk0", "ParentWholeDisk": "disk0", "Internal": true,
                                "WholeDisk": true, "BusProtocol": "Apple Fabric", "VirtualOrPhysical": "Unknown"] as Object, .plist)
        var invokedSmart = false
        func commandSources(_ tool: SmartTool, exit: Int32 = 0) async throws -> [Source] {
            let test = session(run: { invocation in
                if invocation.id == .diskInfo { return outcome(boot) }
                if invocation.id == .power { return outcome(goodPower + "Condition: Normal\n", exit: exit) }
                if invocation.id == .smartctl { invokedSmart = true }
                return outcome()
            }, tool: { tool })
            return try await test.collect()
        }
        guard let absent = try await commandSources(.missing).first(where: { $0.id == .smartctl }),
              let unsafe = try await commandSources(.unsafe).first(where: { $0.id == .smartctl }),
              let nonzero = try await commandSources(.missing, exit: 4).first(where: { $0.id == .power })
        else { throw Failure() }
        try check(!invokedSmart && absent.disk == "disk0" && absent.issue?.reason == "tool" &&
                  unsafe.issue?.reason == "unsafe-tool", "V5 D6 tool outcome")

        func published(_ sources: [Source], status: Int32, flags: [(SourceID, String, String?)]) throws -> [String: Any] {
            let capture = try session().publish(sources)
            defer { try? FileManager.default.removeItem(atPath: capture.directory) }
            func read(_ path: String, _ format: Encoding) throws -> Any {
                try format.decode(Data(contentsOf: URL(fileURLWithPath: capture.directory + "/" + path)))
            }
            guard let manifest = try read("manifest.json", .json) as? Object, let rows = manifest["sources"] as? [Object]
            else { throw Failure() }
            let result = status == 0 ? "complete" : "partial"
            try check(capture.status == status && manifest["result"] as? String == result &&
                      manifest["schemaVersion"] as? Int == 1 && rows.count == sources.count &&
                      capture.summary == "\(capture.directory)\n\(result) sources=\(rows.count) payloads=\(rows.filter { $0["path"] != nil }.count)" &&
                      !capture.summary.contains("withheld-label"), "V5 D6 summary")
            var payloads: Object = [:]
            for (position, row) in rows.enumerated() {
                let source = sources[position]
                let expectedIssues = try encoded(source.subreads.map(\.object), .json)
                let reopenedIssues = try encoded(row["issues"] as? [Object] ?? [], .json)
                try check(reopenedIssues == expectedIssues, "V5 D6 evidence retained")
                if let path = row["path"] as? String, let name = row["format"] as? String, let format = Encoding(rawValue: name) {
                    payloads[path] = try read(path, format)
                }
                if row["status"] as? String == "ok" { try check(row["path"] != nil, "V5 D6 ok payload") }
            }
            for (id, state, note) in flags {
                let row = rows.first { $0["id"] as? String == id.rawValue }
                try check(row?["status"] as? String == state && row?["notes"] as? [String] == note.map { [$0] },
                          "V5 D6 status and notes")
                if let exit = sources.first(where: { $0.id == id })?.issue?.exit {
                    try check(row?["exit"] as? Int32 == exit, "V5 D6 exit retained")
                }
            }
            return payloads
        }

        let expected: [(Source, String, String)] = [
            (channels, "ok", "labels-hidden"), (lines, "ok", "lines-hidden"), (sensors, "ok", "sensors-omitted"),
            (power, "ok", "on-battery"), (absent, "missing", "smartctl-absent"),
        ]
        for (source, state, note) in expected {
            _ = try published([healthy, source], status: 0, flags: [(source.id, state, note)])
        }
        let output = try published(expected.map { $0.0 }, status: 0, flags: expected.map { ($0.0.id, $0.1, $0.2) })
        let smcOutput = output["smc.json"] as? Object
        let sensorRows = smcOutput?["sensors"] as? [Object] ?? []
        try check(smc.calls.filter { $0 == "Te02" }.count == 1 && smc.closed && sensorRows.count == 2 &&
                  sensorRows[0]["bytes"] != nil && sensorRows[1]["bytes"] == nil && sensorRows[1]["issue"] != nil &&
                  (smcOutput?["enumeration"] as? Object)?["status"] as? String == "ok", "V5 D6 sensor coverage")
        let batteryRows = output["battery.plist"] as? [Object] ?? []
        try check(batteryRows.compactMap { ($0["AdapterDetails"] as? Object)?["Watts"] as? Int } == [67] &&
                  power.subreads.map(\.index) == [0, 2] && power.subreads.allSatisfy { $0.operation == "Watts" },
                  "V5 D6 typed roots")
        try check(output["commands/sp-power.txt"] as? String == goodPower, "V5 D6 retained line")
        let failures: [(Source, String, String?)] = [
            (noBroad, "partial", "labels-hidden"), (noLines, "invalid", nil), (nonzero, "partial", "lines-hidden"),
            (fixedFailure, "partial", "sensors-omitted"), (unsafe, "denied", nil),
            (Source(id: .cpu, payload: Date(), format: .text), "invalid", nil), (Source(id: .cpu), "invalid", nil),
        ]
        for (source, state, note) in failures {
            let rest = expected.map { $0.0 }.filter { $0.id != source.id }
            _ = try published(rest + [source], status: 2, flags: [(source.id, state, note)])
        }
        let sensorFailures: [(Source, OutcomeSMC, String?)] = [
            (failedSensors, noSensors, nil), (mixedSensors, invalidIndex, "sensors-omitted"),
        ]
        for (source, transport, note) in sensorFailures {
            let rest = expected.map { $0.0 }.filter { $0.id != .smc }
            let reopened = try published(rest + [source], status: 2, flags: [(.smc, "partial", note)])
            let enumeration = (reopened["smc.json"] as? Object)?["enumeration"] as? Object
            try check(transport.scannedIndices == Array(transport.keys.indices) && transport.closed &&
                      enumeration?["status"] as? String == "partial" && enumeration?["count"] as? Int == transport.keys.count,
                      "V5 D6 completed scan with failures")
        }
        for root in malformed {
            let mixed = try battery([off, root])
            _ = try published([mixed], status: 2, flags: [(.battery, "partial", "on-battery")])
        }
        let bad = try battery([["ExternalConnected": false, "AdapterDetails": ["Watts": false]]])
        _ = try published([bad], status: 2, flags: [(.battery, "partial", nil)])
        var invalidEncoding = channels
        invalidEncoding.format = .text
        _ = try published([healthy, invalidEncoding], status: 2, flags: [(.ioreport, "invalid", nil)])
        var openedFolder = false
        do {
            _ = try session().publish([absent], folder: { openedFolder = true; throw Failure() })
            try check(false, "V5 D6 fatal")
        } catch DumpError.validation {
            try check(!openedFolder, "V5 D6 no artifacts")
        }
    }

    static func d6Live(_ inventory: [Object], _ outputs: [String: Any]) throws {
        guard let report = outputs["ioreport.json"] as? Object, let rows = report["rows"] as? [Object] else { throw Failure() }
        let rowIssues = rows.map { $0["issues"] as? [String] ?? [] }
        let visible = rows.filter { $0["channel"] != nil }.count
        func count(_ issue: String) -> Int { rowIssues.filter { $0.contains(issue) }.count }
        let withheld = count("channel-withheld")
        let missing = count("channel-missing")
        let invalid = count("entry-type")
        let groupVetoes = count("group-withheld")
        let subgroupVetoes = count("subgroup-withheld")
        try check(visible + withheld + missing + invalid == rows.count &&
                  report["withheldLabels"] as? Int == groupVetoes + subgroupVetoes + withheld, "V6 D6 label counts")
        for (key, issue) in [("subgroupOrdinal", "subgroup-withheld"), ("channelOrdinal", "channel-withheld")] {
            var ids = Set<Int>()
            for (row, issues) in zip(rows, rowIssues) {
                let id = integer(row[key])?.intValue
                try check((id != nil) == issues.contains(issue), "V6 D6 ordinal presence")
                if let id, ids.insert(id).inserted { try check(id == ids.count - 1, "V6 D6 dense ordinals") }
            }
        }
        var families = [Int](repeating: 0, count: 8)
        for row in rows {
            let group = row["group"] as? String
            let subgroup = row["subgroup"] as? String
            let channel = row["channel"] as? String ?? ""
            switch group {
            case irq:
                if irqNames.contains(channel) { families[0] += 1 }
                if let subgroup, matches(subgroup, "(?:aes|aop|bluetooth|pmgr|dart-apcie[0-9]) [0-9]") { families[7] += 1 }
            case "SoC Stats" where subgroup == "PMGR Counters" && matches(channel, "(?:PWR|CLK|EVT)[0-9]{3}"): families[1] += 1
            case cpuGroup where subgroup == cpuVoltage && matches(channel, "(?:ECPM|PCPM) v[0-9]{1,2}(?: idle)?"): families[2] += 1
            case cpuGroup where subgroup == cpuPerformance && ["ECPM", "PCPM"].contains(channel): families[3] += 1
            case "GPU Stats" where subgroup == "Temperature" && matches(channel, "Tg[0-9]{1,2}a (?:Latest|Max|Min|Sum|Sum Count)"):
                families[4] += 1
            case "Energy Model" where subgroup == nil && row["subgroupOrdinal"] == nil && energyNames.contains(channel): families[5] += 1
            case let endpoint? where subgroup == "wake reasons" && matches(endpoint, "AOP endpoint [0-9]{2}"): families[6] += 1
            default: break
            }
        }
        print("D6 rows=\(rows.count) visible=\(visible) withheld=\(withheld) missing=\(missing) invalid=\(invalid) groupVetoes=\(groupVetoes) subgroupVetoes=\(subgroupVetoes)")
        print("D6 IRQ=\(families[0]) PMGR=\(families[1]) voltage=\(families[2]) performance=\(families[3]) GPU=\(families[4]) energy=\(families[5]) wakeSubgroups=\(families[6]) interruptSubgroups=\(families[7])")

        let smc = outputs["smc.json"] as? Object
        let selected = Set((smc?["indices"] as? [Object] ?? []).compactMap { $0["key"] as? String })
        let sensors = smc?["sensors"] as? [Object] ?? []
        let accepted = Set(sensors.filter { $0["bytes"] != nil }.compactMap { $0["key"] as? String })
        let omitted = sensors.filter { $0["bytes"] == nil }
        let rejected = Set(omitted.compactMap { $0["key"] as? String })
        try check(omitted.allSatisfy { $0["issue"] is Object } && accepted.isDisjoint(with: rejected) &&
                  accepted.union(rejected) == selected && accepted.count + rejected.count == sensors.count, "V6 D6 sensors")
        print("D6 sensors selected=\(selected.count) accepted=\(accepted.count) omitted=\(rejected.count)")
        let battery = inventory.first { $0["id"] as? String == "battery" }
        let batteryRows = outputs["battery.plist"] as? [Object] ?? []
        let batteryIssues = battery?["issues"] as? [Object] ?? []
        let badRoots = Set(batteryIssues.filter { $0["operation"] as? String == "battery" }.compactMap { $0["index"] as? Int })
        let rootIndices = (0..<(batteryRows.count + badRoots.count)).filter { !badRoots.contains($0) }
        var disconnectedRoots = Set<Int>()
        for (index, root) in zip(rootIndices, batteryRows) {
            let connection = boolean(root["ExternalConnected"])
            let watts = (root["AdapterDetails"] as? Object)?["Watts"]
            let malformedAdapter = batteryIssues.contains {
                $0["index"] as? Int == index && $0["status"] as? String == "invalid" &&
                    ["AdapterDetails", "Watts"].contains($0["operation"] as? String ?? "")
            }
            if connection == false && watts == nil && !malformedAdapter {
                disconnectedRoots.insert(index)
                try check(batteryIssues.contains {
                    $0["index"] as? Int == index && $0["operation"] as? String == "Watts" && $0["status"] as? String == "missing"
                },
                          "V6 D6 battery note")
            }
            print("D6 ExternalConnected=\(connection.map(String.init) ?? "absent") Watts=\(watts == nil ? "absent" : "present")")
        }
        func expectedNote(_ issue: Object, for id: SourceID) -> String? {
            guard let index = integer(issue["index"])?.intValue, index >= 0 else { return nil }
            let operation = issue["operation"] as? String
            let reason = issue["reason"] as? String
            let status = issue["status"] as? String
            switch id {
            case .ioreport:
                if visible > 0 && operation == "channel" && status == "partial" &&
                    ["group-withheld", "subgroup-withheld", "channel-withheld"].contains(reason ?? "") { return "labels-hidden" }
            case .power, .batt, .custom, .general:
                if operation == "line" && status == "invalid" && reason == "withheld" { return "lines-hidden" }
            case .smc:
                if !accepted.isEmpty && operation == "read" && status == "invalid" && reason == "withheld" &&
                    rejected.contains(issue["key"] as? String ?? "") { return "sensors-omitted" }
            case .battery:
                if operation == "Watts" && status == "missing" && reason == "field" &&
                    disconnectedRoots.contains(index) { return "on-battery" }
            default: break
            }
            return nil
        }
        let states: Set<String> = ["ok", "partial", "missing", "denied", "unsupported", "invalid", "failed", "skipped"]
        for id in SourceID.allCases {
            let outcomes = inventory.filter { $0["id"] as? String == id.rawValue }
            let statuses = outcomes.compactMap { $0["status"] as? String }
            try check(statuses.count == outcomes.count && statuses.allSatisfy(states.contains), "V6 D6 source status")
            for row in outcomes {
                let actual = row["notes"] as? [String] ?? []
                if row["path"] != nil {
                    let issues = row["issues"] as? [Object] ?? []
                    let expected = issues.compactMap { expectedNote($0, for: id) }
                    try check(Set(actual) == Set(expected) && Set(actual).count == actual.count, "V6 D6 published notes")
                    if row["reason"] == nil {
                        try check(row["status"] as? String == (issues.count == expected.count ? "ok" : "partial"),
                                  "V6 D6 consequential reads")
                    }
                } else if id == .smartctl && row["status"] as? String == "missing" && row["reason"] as? String == "tool" {
                    try check(actual == ["smartctl-absent"] && row["disk"] is String && row["issues"] == nil && row["exit"] == nil,
                              "V6 D6 absent smartctl")
                } else {
                    try check(actual.isEmpty && row["status"] as? String != "ok", "V6 D6 unavailable source")
                }
            }
            if !outcomes.isEmpty { print("D6 \(id.rawValue) outcomes=\(statuses.joined(separator: ","))") }
            if id == .smartctl {
                print("D6 smartctl absent=\(outcomes.filter { $0["notes"] as? [String] == ["smartctl-absent"] }.count)")
            }
        }
    }
}
