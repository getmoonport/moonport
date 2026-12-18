import Darwin
import Foundation

@MainActor
enum HardwareDumpTests {
    struct Failure: Error {}
    static let identity = ReportIdentity(homePath: "/Users/fixture&Owner", shortUserName: "fixture&Owner",
                                         fullUserName: "Synthetic Person", computerName: "Normal",
                                         localHostName: "SyntheticHost", hostName: "SyntheticHost.local",
                                         macSerial: "CONCEALED9001")
    static let projection = CommandProjection(redaction: Redaction(identity: identity))
    static let table = Data([0, 10, 0, 0, 22, 0, 0, 0, 0, 20, 0, 0, 33, 0, 0, 0])

    static func check(_ condition: @autoclosure () -> Bool, _ name: String, line: UInt = #line) throws {
        guard condition() else {
            print("\(name) failed at check \(line)")
            throw Failure()
        }
    }

    static func outcome(_ text: String = "", exit: Int32 = 0,
                        _ termination: CommandOutcome.Termination? = nil, truncated: Bool = false,
                        stderr: String = "") -> CommandOutcome {
        CommandOutcome(termination: termination ?? .exited(exit), stdout: text,
                       stdoutTruncated: truncated, stderrHead: stderr)
    }

    static func encoded(_ value: Any, _ format: Encoding) throws -> String {
        String(decoding: try format.encode(value), as: UTF8.self)
    }

    static func session(registry: RegistryReading = RegistrySpy(), redaction: Redaction = projection.redaction,
                        run: @escaping CommandInvocation.Run = { _ in outcome() },
                        report: @escaping (ReportScope) async -> CommandOutcome = { _ in outcome() },
                        sysctl: @escaping (String, Int?) -> SysctlReply = { _, _ in .init(data: Data(), size: 0, error: ENOENT) },
                        smc: SMCTransport = SMCSpy(),
                        tool: @escaping () -> SmartTool = { .missing }) -> Session {
        Session(redaction: redaction, osVersion: .init(majorVersion: 27, minorVersion: 2, patchVersion: 1),
                logicalCount: 4, activeCount: 4, registry: registry, sysctl: sysctl, smc: smc, run: run,
                report: report, smartTool: tool)
    }

    static func offline() async throws {
        try await v1()
        print("V1 passed")
        try await v2()
        print("V2 passed")
        try await v3()
        print("V3 passed")
        try await v4()
        print("V4 passed")
        try await v5()
        print("V5 passed")
    }

    static func diskInfo(_ disk: String, bus: String = "USB") throws -> String {
        try encoded(["DeviceIdentifier": disk, "ParentWholeDisk": disk, "Internal": disk == "disk0", "WholeDisk": true,
                     "BusProtocol": bus, "VirtualOrPhysical": "Physical", "MediaName": "private volume"] as Object, .plist)
    }

    static func v1() async throws {
        let list = try encoded(["WholeDisks": ["disk2", "bad", "disk2s1", "disk0", "disk2", "/dev/disk6"]], .plist)
        let boot = try diskInfo("disk0", bus: "Apple Fabric")
        let external = try diskInfo("disk2")
        var calls: [CommandInvocation] = []
        let registry = RegistrySpy()
        let test = session(registry: registry, run: { invocation in
            calls.append(invocation)
            switch invocation.id {
            case .diskList: return outcome(list)
            case .diskInfo: return outcome(invocation.args.last == "disk0" ? boot : external)
            default: return outcome()
            }
        }, tool: { .unsafe })
        let sources = try await test.collect()
        let expected: [(SourceID, String, [String], TimeInterval)] = [
            (.battery, "/usr/sbin/ioreg", ["-r", "-c", "AppleSmartBattery", "-a", "-l"], 5),
            (.hardware, "/usr/sbin/system_profiler", ["-json", "SPHardwareDataType"], 25),
            (.power, "/usr/sbin/system_profiler", ["SPPowerDataType"], 25),
            (.batt, "/usr/bin/pmset", ["-g", "batt"], 10),
            (.custom, "/usr/bin/pmset", ["-g", "custom"], 10),
            (.general, "/usr/bin/pmset", ["-g"], 10),
            (.diskList, "/usr/sbin/diskutil", ["list", "-plist", "external", "physical"], 15),
            (.diskInfo, "/usr/sbin/diskutil", ["info", "-plist", "disk0"], 15),
            (.diskInfo, "/usr/sbin/diskutil", ["info", "-plist", "/dev/disk2"], 15),
        ]
        try check(calls == expected.map { CommandInvocation(id: $0.0, path: $0.1, args: $0.2, seconds: $0.3) }, "V1")
        try check(sources.filter { $0.id == .smartctl }.map { $0.issue?.reason } == ["unsafe-tool", "unsafe-tool"], "V1")
        let approved = "/opt/homebrew/sbin/smartctl"
        calls = []
        let smart = session(registry: registry, run: { invocation in
            calls.append(invocation)
            switch invocation.id {
            case .diskList: return outcome(list)
            case .diskInfo: return outcome(invocation.args.last == "disk0" ? boot : external)
            case .smartctl: return outcome(#"{"nvme_smart_health_information_log":{"power_cycles":5}}"#)
            default: return outcome()
            }
        }, tool: { .found(approved) })
        let smartSources = try await smart.collect()
        let perDisk = calls.filter { $0.id == .diskInfo || $0.id == .smartctl }
        try check(perDisk == [
            CommandInvocation(id: .diskInfo, path: "/usr/sbin/diskutil", args: ["info", "-plist", "disk0"], seconds: 15),
            CommandInvocation(id: .smartctl, path: approved, args: ["-A", "-j", "disk0"], seconds: 15),
            CommandInvocation(id: .diskInfo, path: "/usr/sbin/diskutil", args: ["info", "-plist", "/dev/disk2"], seconds: 15),
            CommandInvocation(id: .smartctl, path: approved, args: ["-A", "-j", "/dev/disk2"], seconds: 15),
        ], "V1")
        try check(smartSources.filter { $0.id == .smartctl && $0.payload != nil }.count == 2, "V1")
        try check(HardwareDump.mode(["capture", "/tmp"], uid: 501, live: false, child: false) == nil, "V1")
        try check(HardwareDump.mode(["capture"], uid: 0, live: true, child: false) == nil, "V1")
        try check(HardwareDump.mode(["liveCanary"], uid: 501, live: false, child: false) == nil, "V1")
        try check(HardwareDump.mode(["_report-all"], uid: 501, live: false, child: false) == nil, "V1")
        var executable = stat()
        executable.st_uid = 501
        executable.st_mode = mode_t(S_IFREG | 0o755)
        try check(SmartTool.trusted(executable, uid: 501) && !SmartTool.trusted(executable, uid: 502), "V1")
        executable.st_mode = mode_t(S_IFREG | 0o4755)
        try check(!SmartTool.trusted(executable, uid: 501), "V1")
        executable.st_mode = mode_t(S_IFREG | 0o775)
        try check(!SmartTool.trusted(executable, uid: 501), "V1")
        let a = try test.publish(sources)
        defer { remove(a.directory) }
        let b = try test.publish(sources)
        defer { remove(b.directory) }
        try check(a.directory != b.directory && a.status == 2 && b.status == 2, "V1")
        for path in [a.directory, b.directory] {
            try check(mode(path) == 0o700 && mode(path + "/commands") == 0o700 && mode(path + "/manifest.json") == 0o600, "V1")
        }
        let folder = try PrivateFolder()
        defer { folder.closeHandles(); remove(folder.path) }
        let file = Artifact(path: "cpu.json", bytes: Data("sentinel".utf8))
        try folder.write(file)
        try mustFail("V1") { try folder.write(Artifact(path: file.path, bytes: Data("overwritten".utf8))) }
        let target = folder.path + "/cpu.json"
        let symlinkPath = folder.path + "/gpu.json"
        try check(symlink(target, symlinkPath) == 0, "V1")
        try mustFail("V1") { try folder.write(Artifact(path: "gpu.json", bytes: Data("overwritten".utf8))) }
        let sentinel = try Data(contentsOf: URL(fileURLWithPath: target))
        try check(sentinel == file.bytes, "V1")
        for error in [DumpError.publication, DumpError.interrupted] {
            var path: String?
            defer { if let path { remove(path) } }
            try mustFail("V1") {
                _ = try test.publish(sources, beforeWrite: { folder, name in
                    path = folder.path
                    if name == "manifest.json" { throw error }
                })
            }
            try check(path.map { !FileManager.default.fileExists(atPath: $0 + "/manifest.json") } == true, "V1")
        }

        let started = AsyncStream<Void>.makeStream()
        let hold = AsyncStream<Void>.makeStream()
        var interruptedCommands: [SourceID] = []
        let interrupted = session(run: { invocation in
            interruptedCommands.append(invocation.id)
            started.continuation.yield(())
            var waiting = hold.stream.makeAsyncIterator()
            _ = await waiting.next()
            return outcome("", .cancelled)
        })
        let collector = Task { _ = try await interrupted.collect() }
        var start = started.stream.makeAsyncIterator()
        _ = await start.next()
        collector.cancel()
        do {
            try await collector.value
            try check(false, "V1")
        } catch is CancellationError {
            try check(interruptedCommands == [.battery], "V1")
        }
        started.continuation.finish()
        hold.continuation.finish()
        var canceledFolder: String?
        defer { if let canceledFolder { remove(canceledFolder) } }
        let publisher = Task {
            _ = try test.publish(sources, beforeWrite: { folder, name in
                if name == "manifest.json" {
                    canceledFolder = folder.path
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            })
        }
        do {
            try await publisher.value
            try check(false, "V1")
        } catch DumpError.interrupted {
            try check(canceledFolder.map { !FileManager.default.fileExists(atPath: $0 + "/manifest.json") } == true, "V1")
        }
    }

    static func v2() async throws {
        let battery: [Object] = [
            ["Voltage": 12000, "Amperage": -1500, "IsCharging": true, "CycleCount": 1,
             "BatteryData": ["CellVoltage": [4100, 0, 4080], "LifetimeData": ["MinimumTemperature": -1]],
             "ChargerData": ["ChargingCurrent": 0]],
            ["IORegistryEntryChildren": [
                ["IOObjectClass": "AppleSmartBatteryPack", "BatteryData": ["Temperature": -12, "AppleRawMaxCapacity": 5000],
                 "IORegistryEntryChildren": [
                    ["IOObjectClass": "AppleSmartBatteryBank", "BatteryData": ["CellVoltage": 112]],
                    ["IOObjectClass": "AppleSmartBatteryBank"],
                    ["IOObjectClass": "AppleSmartBatteryBank", "BatteryData": ["CellVoltage": -1]],
                 ] as [Object]],
                ["IOObjectClass": "AppleChargerData", "ChargerData": ["ChargerPower": 65000]],
            ] as [Object]],
        ]
        let projected = projection.project(.battery, text: try encoded(battery, .plist))
        let artifact = try projected.prepared().1
        let decoded = try Encoding.plist.decode(artifact?.bytes ?? Data()) as? [Object]
        try check(integer(decoded?[0]["CycleCount"])?.intValue == 1 && boolean(decoded?[0]["IsCharging"]) == true, "V2")
        try check(integer(decoded?[0]["IsCharging"]) == nil && boolean(decoded?[0]["CycleCount"]) == nil, "V2")
        let children = decoded?[1]["IORegistryEntryChildren"] as? [Object]
        let banks = children?[0]["IORegistryEntryChildren"] as? [Object]
        try check((children?[0]["BatteryData"] as? Object)?["AppleRawMaxCapacity"] as? Int == 5000, "V2")
        try check(banks?.count == 3 && banks?[1]["BatteryData"] == nil && projected.subreads.count == 1, "V2")
        let healthy = Data([0, 138, 88, 44, 22, 3, 0, 0, 0, 166, 193, 241, 121, 4, 0, 0])
        let first = Data(healthy.prefix(8))
        let last = Data(healthy.suffix(8))
        let gate = projection.redaction
        var badTables: [Data] = []
        badTables.append(Data())
        badTables.append(table)
        badTables.append(last + first)
        badTables.append(first + first)
        badTables.append(first + Data(repeating: 0, count: 8))
        badTables.append(first + Data([0, 166, 193, 241, 0, 0, 0, 0]))
        badTables.append(first + Data([0, 166, 193, 241, 21, 3, 0, 0]))
        badTables.append(first + Data([0, 166, 193, 241, 255, 255, 255, 255]))
        badTables.append(Data([1, 138, 88, 44, 22, 3, 0, 0]))
        for bad in badTables {
            try check(gate.pmgr(bad, property: CPUEntry.tableNames[0]) == nil, "V2")
        }
        try check(gate.pmgr(healthy, property: "unknown") == nil, "V2")
        let plateau = first + Data([0, 166, 193, 241, 22, 3, 0, 0])
        try check(gate.pmgr(plateau, property: CPUEntry.tableNames[1])?["hex"] as? String == "008a582c1603000000a6c1f116030000", "V2")
        let cpu = CPUEntry.project([.init(index: 0, cluster: Data([69])), .init(index: 3, cluster: nil),
                                    .init(index: 3, cluster: Data([80]))],
                                   tables: [CPUEntry.tableNames[0]: healthy, CPUEntry.tableNames[1]: healthy + Data([1])],
                                   activeCount: 4, redaction: projection.redaction)
        let cpuBody = cpu.payload as? Object
        let cores = cpuBody?["cores"] as? [Object]
        let tables = cpuBody?["tables"] as? [String: Object]
        try check(cores?.compactMap { $0["index"] as? Int } == [0, 3, 3], "V2")
        let kept = tables?[CPUEntry.tableNames[0]]
        try check((kept?["hex"] as? String).flatMap(Redaction.bytes) == healthy &&
                  kept?["byteLength"] as? Int == healthy.count && tables?[CPUEntry.tableNames[1]] == nil, "V2")
        try check(cpu.subreads.contains { $0.reason == "length" }, "V2")
        let gpus = GPUEntry.project([.init(statistics: ["Device Utilization %": 110], cores: 20),
                                     .init(statistics: ["Device Utilization %": -2], cores: 8)])
        let gpuRows = (gpus.payload as? Object)?["accelerators"] as? [Object]
        try check(gpuRows?.compactMap { $0["Device Utilization %"] as? Int } == [110, -2], "V2")
        let hardware = #"{"SPHardwareDataType":[{"cpu_type":"Intel Core i7","number_processors":8},{"chip_type":"Apple M4 Pro","number_processors":"proc 13:0:8:4"}]}"#
        let hw = projection.project(.hardware, text: hardware)
        let hwRows = (hw.payload as? Object)?["SPHardwareDataType"] as? [Object]
        try check(integer(hwRows?[0]["number_processors"])?.intValue == 8 &&
                  hwRows?[1]["number_processors"] as? String == "proc 13:0:8:4", "V2")
        let smart = projection.project(.smartctl,
            text: #"{"nvme_smart_health_information_log":{"power_cycles":18446744073709551615,"temperature":-6}}"#, disk: "disk0")
        let smartData = try smart.prepared().1?.bytes
        try check(smartData.map { String(decoding: $0, as: UTF8.self).contains("18446744073709551615") } == true, "V2")
        let batt = "Now drawing from 'AC Power'\n\t-InternalBattery-0 (id=999) 90%; AC attached; not charging; 0:00 remaining present: true\n"
        let power = projection.project(.batt, text: batt)
        try check(power.payload as? String == batt.replacingOccurrences(of: " (id=999)", with: ""), "V2")
        try check(projection.project(.power, text: "  Zustand: Normal\n").issue?.status == .unsupported, "V2")
        let registry = RegistrySpy(route: .usb)
        var storage = StorageCapture(registry: registry)
        let route = storage.route("disk2", mediaID: 55, bus: "USB")
        let usb = route?.0["usbPath"] as? [Object]
        try check(usb?.count == 10 && usb?.first?["registryID"] as? Int == route?.0["registryID"] as? Int &&
                  usb?.last?["UsbLinkSpeed"] as? Int == 5_000_000_000, "V2")
        for (path, expected, count) in [(RegistrySpy.Route.usb, 80, 10), (.uas, 98, 11)] {
            for observed in [80, 98] {
                var reader = StorageCapture(registry: RegistrySpy(route: path, usbProtocol: observed))
                let captured = reader.route("disk2", mediaID: 55, bus: "USB")
                let rows = captured?.0["usbPath"] as? [Object]
                try check(rows?.count == (observed == expected ? count : count - 1), "V2")
                try check(captured?.1.contains { $0.reason == "route-mismatch" } == (observed != expected), "V2")
                let interface = rows?.first { $0["class"] as? String == "IOUSBHostInterface" }
                try check(integer(interface?["bInterfaceProtocol"])?.intValue == observed, "V2")
            }
        }
        let tb = RegistrySpy(route: .thunderbolt)
        var thunderbolt = StorageCapture(registry: tb)
        let tbRoute = thunderbolt.route("disk2", mediaID: 55, bus: "PCI-Express")
        let media = tbRoute?.0["mediaPath"] as? [Object]
        let port = tbRoute?.0["portPath"] as? [Object]
        try check(media?.last?["Thunderbolt Entry ID"] as? Int == port?.first?["registryID"] as? Int && port?.count == 5, "V2")
        let list = try encoded(["WholeDisks": ["disk2"]], .plist)
        let disk = try diskInfo("disk2")
        let changed = RegistrySpy()
        let test = session(registry: changed, run: { command in
            if command.id == .diskList { return outcome(list) }
            if command.id == .diskInfo && command.args.last == "/dev/disk2" { changed.mediaID = 66; return outcome(disk) }
            return outcome()
        })
        let changedSources = try await test.collect()
        let replaced = changedSources.filter { $0.disk == "disk2" }
        try check(replaced.count == 2 && replaced.allSatisfy { $0.payload == nil && $0.issue?.reason == "changed-media" }, "V2")
    }

    static func v3() async throws {
        try await d6Channels()
        let duplicate: [(String?, String?, String?)?] = [(nil, nil, "ECPU"), (nil, nil, "ECPU"), (nil, nil, nil), nil]
        let body = try encoded(IOReportInventory.project(duplicate, scope: .cpu, redaction: projection.redaction), .json)
        var scopes: [ReportScope] = []
        let inventory = await IOReportInventory.capture(query: { scope in
            scopes.append(scope)
            return scope == .all ? outcome("", .signaled(11)) : outcome(body)
        }, redaction: projection.redaction)
        let rows = (inventory.payload as? Object)?["rows"] as? [Object]
        try check(scopes == [.all, .cpu] && rows?.count == 4 && rows?.compactMap { $0["channel"] as? String } == ["ECPU", "ECPU"], "V3")
        try check(inventory.subreads.contains { $0.signal == 11 } &&
                  (inventory.payload as? Object)?["PCPU"] as? Bool == false, "V3")
        let missing = IOReportInventory.checked(outcome(#"{"failure":"group-symbol"}"#), scope: .all, redaction: projection.redaction)
        try check(missing.1?.status == .unsupported && missing.1?.reason == "group-symbol", "V3")
        let allQueries: [(String?, String?, String?)?] = [
            ("CPU Stats", "CPU Complex Performance States", "ECPU"),
            ("Other Person", nil, nil),
            ("Other Person", nil, "Other Person"),
        ]
        for rows in [allQueries, Array(allQueries.prefix(1))] {
            let bytes = try encoded(IOReportInventory.project(rows, scope: .all, redaction: projection.redaction), .json)
            let source = await IOReportInventory.capture(query: { _ in outcome(bytes) }, redaction: projection.redaction)
            let body = source.payload as? Object
            let output = body?["rows"] as? [Object]
            try check(body?["scope"] as? String == "all" && output?.count == rows.count, "V3")
            try check(body?["broadProven"] as? Bool == (rows.count > 1), "V3")
            if rows.count > 1 {
                try check(output?.compactMap { $0["groupOrdinal"] as? Int } == [0, 1, 1], "V3")
                try check(output?[1]["group"] == nil && output?[2]["channel"] == nil, "V3")
            } else {
                try check(source.subreads.contains { $0.reason == "broad-scope" }, "V3")
            }
        }
        func bytes<T>(_ value: T) -> Data { withUnsafeBytes(of: value) { Data($0) } }
        for declared in [true, false] {
            var ctlNames: [String] = []
            let sys = SysctlCapture.capture(read: { name, _ in
                ctlNames.append(name)
                switch name {
                case "hw.nperflevels" where declared: return .init(data: bytes(Int32(3)), size: 4)
                case "hw.perflevel0.physicalcpu", "hw.perflevel2.physicalcpu": return .init(data: bytes(Int32(2)), size: 4)
                case "hw.memsize": return .init(data: bytes(UInt32(2)), size: 4)
                default: return .init(data: Data(), size: 0, error: ENOENT)
                }
            }, logicalCount: 4, redaction: projection.redaction)
            try check(ctlNames.contains("hw.perflevel2.physicalcpu") == declared, "V3")
            try check(sys.subreads.contains { $0.reason == "size" && $0.operation == "hw.memsize" }, "V3")
            try check(sys.subreads.contains { $0.errnoCode == ENOENT }, "V3")
        }
        for (raw, accepted) in [(UInt32(0), false), (1, true), (20_000, true), (20_001, false)] {
            try check((SMCWire.count(bytes(raw.bigEndian)) != nil) == accepted, "V3")
        }
        let smc = SMCSpy(keys: ["Te00", "TG00", "Te00", "Tg00", "Tp00", "TH0x", "TCHP", "TW0P", "TB0T", nil])
        let capture = SMCCapture.capture(smc, redaction: projection.redaction)
        let payload = capture.payload as? Object
        let fixed = payload?["fixed"] as? [Object]
        let indices = payload?["indices"] as? [Object]
        try check(indices?.compactMap { $0["key"] as? String } == ["Te00", "Te00", "Tg00", "Tp00", "TH0x", "TCHP", "TW0P", "TB0T"], "V3")
        try check(fixed?.first?["type"] as? String == "flt " && smc.opened == 2 && smc.closed == 2, "V3")
        try check(smc.valid && !smc.keyReads.contains("TG00") && smc.keyReads.filter { $0 == "Te00" }.count == 2, "V3")
        let sensors = payload?["sensors"] as? [Object]
        try check(sensors?.contains { $0["decoder"] as? String == "unsupported" && $0["size"] as? UInt32 == 32 } == true, "V3")
        try check(capture.subreads.contains { $0.reason == "key-size" } &&
                  capture.subreads.contains { $0.reason == "reply-size" } &&
                  capture.subreads.contains { $0.reason == "smc-result" && $0.operation == "index" }, "V3")
        try check(smc.keyReads == ["TCMz", "TCMz", "TCMb", "PSTR", "PSTR", "#KEY", "#KEY", "Te00", "Te00",
                                    "Tg00", "Tg00", "Tp00", "TH0x", "TCHP", "TCHP", "TW0P", "TB0T", "TB0T"], "V3")
        for (key, size) in [("Te00", UInt32(1)), ("Tg00", UInt32(32))] {
            let row = sensors?.first { $0["key"] as? String == key }
            try check(row?["size"] as? UInt32 == size && row?["decoder"] as? String == "unsupported" &&
                      row?["issue"] != nil && row?["bytes"] == nil && row?["type"] == nil, "V3")
            try check(capture.subreads.contains { $0.key == key && $0.reason == "decoder" }, "V3")
        }
        let warm = Data([0, 0, 40, 66])
        for key in ["TCMz", "PSTR", "#KEY", "TCHP", "TB0T"] {
            let row = (key == "TCHP" || key == "TB0T" ? sensors : fixed)?.first { $0["key"] as? String == key }
            let expected = key == "#KEY" ? Data([0, 0, 0, 10]) : warm
            let binary = row?["bytes"] as? Object
            let decoded = (binary?["hex"] as? String).flatMap { Redaction.bytes($0) }
            try check(decoded == expected && binary?["byteLength"] as? Int == expected.count &&
                      row?["type"] as? String == (key == "#KEY" ? "ui32" : "flt ") &&
                      row?["decoder"] as? String == "supported", "V3")
        }
        let gate = projection.redaction
        let ioft = Data([0, 128, 42, 0, 0, 0, 0, 0])
        try check(gate.smc(ioft, key: "TCMb", type: "ioft", size: 8)?["hex"] as? String == "00802a0000000000", "V3")
        let rejectedValues: [(String, String, Data, UInt32)] = [
            ("TCMz", "flt ", Data([1, 0, 0, 0]), UInt32(4)), ("PSTR", "ioft", ioft, 8),
            ("TCMz", "flt ", warm, 8), ("TCMz", "flt ", ioft, 8), ("TCMz", "unkn", warm, 4),
            ("TG00", "flt ", warm, 4), ("PSTR", "flt ", bytes(Float.infinity), 4),
            ("PSTR", "flt ", bytes(Float(1001)), 4), ("PSTR", "flt ", bytes(Float(0)), 4),
            ("TCMz", "flt ", bytes(Float.nan), 4), ("TCMz", "flt ", bytes(Float(10)), 4),
            ("TCMz", "flt ", bytes(Float(151)), 4), ("TCMz", "ioft", Data(repeating: 255, count: 8), 8),
            ("#KEY", "flt ", Data([0, 0, 0, 1]), 4), ("#KEY", "ui32", Data([0, 0, 0, 0]), 4),
            ("#KEY", "ui32", Data([0, 0, 78, 33]), 4)
        ]
        for (key, type, raw, size) in rejectedValues {
            try check(gate.smc(raw, key: key, type: type, size: size) == nil, "V3")
        }
        let empty = SMCSpy(keys: [])
        let invalid = SMCCapture.capture(empty, redaction: gate)
        let invalidBody = invalid.payload as? Object
        let rejected = (invalidBody?["fixed"] as? [Object])?.first { $0["key"] as? String == "#KEY" }
        try check(rejected?["issue"] != nil && rejected?["bytes"] == nil && empty.nextIndex == 0 &&
                  invalid.subreads.contains { $0.reason == "count" } &&
                  (invalidBody?["enumeration"] as? Object)?["status"] as? String == "skipped", "V3")
        let failed = SMCSpy(keys: ["TCHP", "TB0T"], failRead: "TCHP")
        let stopped = SMCCapture.capture(failed, redaction: projection.redaction)
        let stoppedBody = stopped.payload as? Object
        let scan = stoppedBody?["enumeration"] as? Object
        try check(failed.valid && failed.opened == 2 && failed.closed == 2 && !failed.keyReads.contains("TB0T"), "V3")
        try check(scan?["status"] as? String == "partial" &&
                  stopped.subreads.contains { $0.reason == "smc-result" && $0.operation == "read" }, "V3")
    }

    static func v4() async throws {
        let secrets = [identity.homePath, identity.shortUserName, identity.fullUserName, "prefixfixture&Owner.txt",
                       "SyntheticHost", "SyntheticHost.local", "CONCEALED9001", "diskSECRET123", "batterySECRET456",
                       "phoneSECRET789", "PNPERSON101", "A897EF8A-1BE8-4DB5-99DA-1E2C3B4D5F60",
                       "1234567890abcdef1234567890abcdef12345678", "12345678-1234567890abcdef",
                       "00EC1DCAFE", "123456789012345", "PrivateWifi", "192.168.5.7", "2001:db8::f00d",
                       "00:11:22:33:44:55", "private@example.org", "PersonalDevice", "My Volume", "<&>"]
        let roots: [Object] = [["Voltage": 12345, "CycleCount": 2, "IsCharging": true, "Serial": secrets[8],
                                "ManufacturerData": Data(secrets.joined().utf8),
                                "Nested": [secrets[1]: secrets],
                                "AdapterDetails": ["Watts": 18, "Name": secrets[22]]]]
        let rawBytes = try PropertyListSerialization.data(fromPropertyList: roots, format: .xml, options: 0)
        let raw = String(decoding: rawBytes, as: UTF8.self)
        let decoded = try Encoding.plist.decode(rawBytes) as? [Object]
        let planted = (decoded?.first?["Nested"] as? [String: [String]])?[secrets[1]]
        try check(planted == secrets, "V4")
        let hardware = try encoded(["SPHardwareDataType": [
            ["machine_name": "prefixfixture&Owner.txt", "machine_model": "Mac16,1", "chip_type": "Apple M4",
             "serial_number": secrets[6], "unknown": secrets] as Object
        ]], .json)
        let line = "    Condition: Normal"
        try check(projection.redaction.anonymized(line) == "    Condition: <computer>", "V4")
        try check(projection.redaction.serial("ABC123") == "••••", "V4")
        try check(projection.redaction.serial("ABCDEFGHIJKL") == "•••• IJKL", "V4")
        try check(projection.redaction.imei("123456789012345") == "12345678 •••••••", "V4")
        try check(projection.redaction.imei("123-456") == "••••", "V4")
        let short = Redaction(identity: .init(homePath: "", shortUserName: "16", fullUserName: ""))
        try check(short.variable("Mac16,1", grammar: HardwareGrammar.model) == nil, "V4")
        let gate = projection.redaction
        try check(gate.pmgr(Data(secrets[0].utf8), property: CPUEntry.tableNames[0]) == nil, "V4")
        for path in ["/tmp/medical-notes", "/Users/Élodie", "/tmp/[medical-notes]", "/Private Files/ Résumé (draft).txt",
                     "/[project notes]/[résumé]", "~/medical-notes"] {
            let planted = Data([0, 1, 0] + Array(path.utf8) + [0, 2, 0])
            try check(planted.range(of: Data(path.utf8)) != nil, "V4")
            let padded = planted + Data(count: (8 - planted.count % 8) % 8)
            for candidate in [planted, padded] {
                try check(gate.pmgr(candidate, property: CPUEntry.tableNames[0]) == nil, "V4")
                let cpu = CPUEntry.project([], tables: [CPUEntry.tableNames[0]: candidate], activeCount: 1, redaction: gate)
                let tables = (cpu.payload as? Object)?["tables"] as? [String: Object]
                try check(tables?.isEmpty == true && cpu.subreads.contains {
                    $0.operation == CPUEntry.tableNames[0] && $0.reason == (candidate.count % 8 == 0 ? "withheld" : "length")
                }, "V4")
                if candidate.count <= 32 {
                    for type in ["unkn", "ioft", "flt "] {
                        try check(gate.smc(candidate, key: "Te00", type: type, size: UInt32(candidate.count)) == nil, "V4")
                    }
                }
            }
        }
        let numeric = Data([0x2f, 0x5b, 0, 0x2f, 0x92, 0, 0x2f, 0x20])
        try check(Redaction.bytes("2f5b002f92002f20") == numeric &&
                  gate.pmgr(numeric, property: CPUEntry.tableNames[1]) == nil &&
                  gate.smc(numeric, key: "TB0T", type: "ioft", size: 8) == nil, "V4")
        let clean = Data([0x2f, 0x5b, 0, 0x42])
        let encodedNumeric = gate.smc(clean, key: "TB0T", type: "flt ", size: 4)
        try check((encodedNumeric?["hex"] as? String).flatMap { Redaction.bytes($0) } == clean &&
                  encodedNumeric?["byteLength"] as? Int == clean.count, "V4")
        let keyIdentity = Redaction(identity: .init(homePath: "", shortUserName: "", fullUserName: "", computerName: "Cycle Count"))
        let plain = CommandProjection(redaction: keyIdentity).project(.power, text: "   Cycle Count: 22\n   Maximum Capacity: 97%\n")
        try check(keyIdentity.anonymized("   Cycle Count: 22") == "   <computer>: 22", "V4")
        try check(plain.payload as? String == "   Maximum Capacity: 97%\n" && plain.subreads.first?.reason == "withheld", "V4")
        let diskIdentity = Redaction(identity: .init(homePath: "", shortUserName: "42", fullUserName: ""))
        let diskList = try encoded(["WholeDisks": ["disk42"]], .plist)
        let bootInfo = try diskInfo("disk0", bus: "Apple Fabric")
        var diskCommands: [CommandInvocation] = []
        let diskTest = session(redaction: diskIdentity, run: { command in
            diskCommands.append(command)
            if command.id == .diskList { return outcome(diskList) }
            if command.id == .diskInfo { return outcome(bootInfo) }
            return outcome()
        })
        let diskSources = try await diskTest.collect()
        let diskCapture = try diskTest.publish(diskSources)
        defer { remove(diskCapture.directory) }
        try check(diskCommands.allSatisfy { !$0.args.contains("/dev/disk42") }, "V4")
        try check(diskSources.first { $0.id == .diskList }?.subreads.first?.reason == "withheld", "V4")
        let diskPaths = try FileManager.default.subpathsOfDirectory(atPath: diskCapture.directory)
        for path in diskPaths where path != "commands" {
            let contents = try Data(contentsOf: URL(fileURLWithPath: diskCapture.directory + "/" + path))
            try check(!path.contains("disk42") && contents.range(of: Data("disk42".utf8)) == nil, "V4")
        }
        let collisions = try encoded(["WholeDisks": ["disk01"]], .plist)
        for username in ["disk0", "0"] {
            let bootCollision = Redaction(identity: .init(homePath: "", shortUserName: username, fullUserName: ""))
            var calls: [CommandInvocation] = []
            let boot = session(redaction: bootCollision, run: { command in
                calls.append(command)
                switch command.id {
                case .diskList: return outcome(collisions)
                case .diskInfo: return outcome(bootInfo)
                case .smartctl: return outcome(#"{"nvme_smart_health_information_log":{"power_cycles":42}}"#)
                default: return outcome()
                }
            }, tool: { .found("/opt/homebrew/sbin/smartctl") })
            let captured = try await boot.collect()
            let deviceCalls = calls.filter { $0.id == .diskInfo || $0.id == .smartctl }
            let bootRows = captured.filter { $0.id == .diskInfo || $0.id == .smartctl }
            try check(deviceCalls.map(\.id) == [.diskInfo, .smartctl] &&
                      deviceCalls.allSatisfy { $0.args.last == "disk0" }, "V4")
            try check(bootRows.count == 2 && bootRows.allSatisfy { $0.disk == "disk0" && $0.payload != nil }, "V4")
            let list = captured.first { $0.id == .diskList }
            try check((list?.payload as? Object)?["WholeDisks"] as? [String] == [] &&
                      list?.subreads.first?.reason == "withheld", "V4")
        }
        let test = session(run: { command in
            switch command.id {
            case .battery: return outcome(raw, stderr: secrets.joined())
            case .hardware: return outcome(hardware, stderr: secrets.joined())
            case .power: return outcome(line + "\n   Cycle Count: 22\n", stderr: secrets.joined())
            default: return outcome(secrets.joined(), .timedOut, stderr: secrets.joined())
            }
        })
        let sources = try await test.collect()
        let result = try test.publish(sources)
        defer { remove(result.directory) }
        let paths = try FileManager.default.subpathsOfDirectory(atPath: result.directory)
        for path in paths where path != "commands" {
            let data = try Data(contentsOf: URL(fileURLWithPath: result.directory + "/" + path))
            let content = String(decoding: data, as: UTF8.self)
            try check(!secrets.contains { content.contains($0) || path.contains($0) || result.summary.contains($0) }, "V4")
        }
        let power = sources.first { $0.id == .power }
        try check(power?.payload as? String == "   Cycle Count: 22\n" && power?.subreads.first?.reason == "withheld", "V4")
        let safe = sources.first { $0.id == .hardware }?.payload as? Object
        try check((safe?["SPHardwareDataType"] as? [Object])?.first?["chip_type"] as? String == "Apple M4", "V4")
    }

    static func v5() async throws {
        try await d6Outcomes()
        let list = try encoded(["WholeDisks": [] as [String]], .plist)
        let boot = try diskInfo("disk0", bus: "Apple Fabric")
        let test = session(run: { invocation in
            switch invocation.id {
            case .battery: return outcome("not persisted", .timedOut)
            case .hardware: return outcome("not persisted", .signaled(9))
            case .power: return outcome("Cycle Count: 2", truncated: true)
            case .batt: return outcome("", .launchFailed(EACCES))
            case .custom: return outcome("malformed nonempty")
            case .diskList: return outcome(list, exit: 4)
            case .diskInfo: return outcome(boot)
            default: return outcome()
            }
        })
        let sources = try await test.collect()
        try check(sources.first { $0.id == .battery }?.issue?.reason == "timeout", "V5")
        try check(sources.first { $0.id == .hardware }?.issue?.signal == 9, "V5")
        try check(sources.first { $0.id == .power }?.issue?.reason == "truncated", "V5")
        try check(sources.first { $0.id == .batt }?.issue?.status == .denied, "V5")
        try check(!sources.contains { $0.id == .general }, "V5")
        try check(sources.first { $0.id == .smartctl }?.issue?.reason == "tool", "V5")
        let result = try test.publish(sources)
        defer { remove(result.directory) }
        let manifest = try read(result.directory, "manifest.json", .json) as? Object
        let records = manifest?["sources"] as? [Object] ?? []
        try check(result.status == 2 && manifest?["schemaVersion"] as? Int == 1 && manifest?["result"] as? String == "partial", "V5")
        try check(records.contains { $0["id"] as? String == "diskutil-list" && $0["exit"] as? Int == 4 &&
            $0["path"] as? String == "commands/diskutil-list.txt" }, "V5")
        for row in records {
            if let path = row["path"] as? String, let raw = row["format"] as? String, let format = Encoding(rawValue: raw) {
                _ = try read(result.directory, path, format)
            }
        }
        try mustFail("V5") { _ = try test.publish([Source(id: .gpu, issue: .init(status: .denied, reason: "test"))]) }
        try check(CommandInvocation.checkedText(outcome("\u{fffd}"), operation: "test").2?.reason == "lossy", "V5")
    }

    static func live(_ session: Session) async throws {
        let capture = try session.publish(try await session.collect())
        defer { remove(capture.directory) }
        let manifest = try read(capture.directory, "manifest.json", .json) as? Object
        let inventory = manifest?["sources"] as? [Object] ?? []
        let required: Set<SourceID> = [.cpu, .gpu, .storage, .sysctl, .ioreport, .smc, .battery, .hardware,
                                       .power, .batt, .custom, .diskList, .diskInfo, .smartctl]
        let ids = Set(inventory.compactMap { ($0["id"] as? String).flatMap(SourceID.init(rawValue:)) })
        try check(manifest?["schemaVersion"] as? Int == 1 && required.isSubset(of: ids), "V6")
        try check(manifest?["result"] as? String == (capture.complete ? "complete" : "partial"), "V6")
        let commandIDs: Set<SourceID> = [.battery, .hardware, .power, .batt, .custom, .general, .diskList, .diskInfo, .smartctl]
        let projection = CommandProjection(redaction: session.redaction)
        var outputs: [String: Any] = [:]
        for row in inventory {
            guard let id = row["id"] as? String, let source = SourceID(rawValue: id),
                  let status = row["status"] as? String else { throw Failure() }
            let disk = row["disk"] as? String
            if let path = row["path"] as? String {
                try check(path == source.path(disk: disk) && outputs[path] == nil, "V6")
                guard let raw = row["format"] as? String, let format = Encoding(rawValue: raw) else { throw Failure() }
                let bytes = try Data(contentsOf: URL(fileURLWithPath: capture.directory + "/" + path))
                outputs[path] = try format.decode(bytes)
                if commandIDs.contains(source) {
                    guard let text = String(data: bytes, encoding: .utf8),
                          let replay = try projection.project(source, text: text, disk: disk).prepared().1 else { throw Failure() }
                    try check(replay.bytes == bytes, "V6")
                }
            } else {
                try check(status != "ok" && row["reason"] is String, "V6")
            }
            if status != "ok" {
                let reasons = Set((row["issues"] as? [Object] ?? []).compactMap { $0["reason"] as? String }
                                  + [row["reason"] as? String ?? "subread"])
                print("\(id) \(status) \(reasons.sorted().joined(separator: ","))")
                if source == .ioreport {
                    try check(reasons.isDisjoint(with: ["timeout", "signal", "reply", "reply-row", "array-type", "child-exit"]), "V6")
                }
                if source == .smc { try check(!reasons.contains("reply-size"), "V6") }
                if source == .diskList {
                    try check(row["path"] != nil && !reasons.contains("disk-name"), "V6")
                }
                if source == .smartctl, row["path"] == nil {
                    let reason = row["reason"] as? String
                    let legitimate = (status == "missing" && ["tool", "nvme-log", "nvme-attributes"].contains(reason))
                        || (status == "unsupported" && reason == "ata")
                        || (status == "denied" && ["unsafe-tool", "device-permission"].contains(reason))
                        || (status == "skipped" && ["unverified-media", "withheld"].contains(reason))
                        || (status == "invalid" && reason == "changed-media")
                    try check(legitimate, "V6")
                }
            }
        }
        try d6Live(inventory, outputs)
        let sysctls = (outputs["sysctl.json"] as? Object)?["records"] as? [Object] ?? []
        func value(_ name: String) -> Any? { sysctls.first { $0["name"] as? String == name }?["value"] }
        func count(_ raw: Any?) -> UInt64? { ((raw as? Object)?["value"] as? String).flatMap(UInt64.init) }
        let reference = await CommandRunner.run("/usr/sbin/sysctl", ["-n", "hw.memsize"], timeout: 5)
        guard case .exited(0) = reference.termination, !reference.stdoutTruncated,
              let expected = UInt64(reference.stdout.trimmingCharacters(in: .whitespacesAndNewlines)),
              let memory = count(value("hw.memsize")), memory > 0, memory == expected else { throw Failure() }
        let cpu = outputs["cpu.json"] as? Object
        guard let active = cpu?["activeProcessorCount"] as? Int, active > 0 else { throw Failure() }
        print("memory=\(memory) reference=\(expected) active=\(active)")
        for row in sysctls {
            if let name = row["name"] as? String, name.hasSuffix(".physicalcpu"), let n = row["value"] as? Int {
                try check(n > 0, "V6")
                print("\(name)=\(n)")
            }
        }
        if let swap = value("vm.swapusage") as? Object, let total = count(swap["total"]),
           let free = count(swap["free"]), let used = count(swap["used"]) {
            try check(free <= total && used <= total, "V6")
            print("swap total=\(total) used=\(used) free=\(free)")
        }
        if let pressure = value("kern.memorystatus_vm_pressure_level") as? Int {
            try check([1, 2, 4].contains(pressure), "V6")
            print("pressure=\(pressure)")
        }
        let hw = (outputs["commands/sp-hardware.txt"] as? Object)?["SPHardwareDataType"] as? [Object]
        guard let item = hw?.first, let model = item["machine_model"] as? String ?? item["chip_type"] as? String,
              let version = manifest?["macOS"] as? [String: Int] else { throw Failure() }
        print("model=\(model) chip=\(item["chip_type"] as? String ?? "absent") macOS=\(version["major"] ?? 0).\(version["minor"] ?? 0).\(version["patch"] ?? 0)")
        let cores = cpu?["cores"] as? [Object] ?? []
        let clusters = Dictionary(grouping: cores.compactMap { $0["clusterType"] as? Int }, by: { $0 })
        print("cpu indices=\(cores.count) clusters=\(clusters.keys.sorted().map { clusters[$0]!.count })")
        #if arch(arm64)
        let indices = Set(cores.compactMap { $0["index"] as? Int })
        try check(Set(0..<active).isSubset(of: indices), "V6")
        #endif
        let tables = cpu?["tables"] as? [String: Object] ?? [:]
        for key in CPUEntry.tableNames {
            guard let table = tables[key] else { continue }
            guard let hex = table["hex"] as? String, let bytes = Redaction.bytes(hex),
                  !bytes.isEmpty, bytes.count % 8 == 0, bytes.count == table["byteLength"] as? Int else { throw Failure() }
            var lastHz: UInt32 = 0
            var lastVoltage: UInt32 = 0
            for offset in stride(from: 0, to: bytes.count, by: 8) {
                let hz = UInt32(littleEndian: SMCWire.uint(bytes, at: offset))
                let voltage = UInt32(littleEndian: SMCWire.uint(bytes, at: offset + 4))
                try check(hz > lastHz && hz % 1_000_000 == 0 && (250...2000).contains(voltage) && voltage >= lastVoltage, "V6")
                lastHz = hz
                lastVoltage = voltage
            }
            print("\(key) bytes=\(bytes.count) firstHz=\(UInt32(littleEndian: SMCWire.uint(bytes, at: 0)))")
            print("\(key) pairs=\(bytes.count / 8) lastHz=\(lastHz) firstVoltage=\(UInt32(littleEndian: SMCWire.uint(bytes, at: 4))) lastVoltage=\(lastVoltage)")
        }
        let gpus = (outputs["gpu.json"] as? Object)?["accelerators"] as? [Object] ?? []
        print("gpu count=\(gpus.count)")
        for row in gpus {
            if let utilization = number(row["Device Utilization %"])?.doubleValue {
                try check((0...100).contains(utilization), "V6")
                print("gpu utilization=\(utilization)")
            }
            if let cores = number(row["gpu-core-count"])?.intValue {
                try check(cores > 0, "V6")
                print("gpu cores=\(cores)")
            }
        }
        let (target, targetIssue) = IOReportInventory.checked(await ReportScope.live(.cpu), scope: .cpu, redaction: session.redaction)
        if let targetIssue {
            print("ioreport target \(targetIssue.reason)")
            try check([.unsupported, .missing, .denied].contains(targetIssue.status), "V6")
        }
        if let report = outputs["ioreport.json"] as? Object, let rows = report["rows"] as? [Object] {
            let all = report["scope"] as? String == ReportScope.all.rawValue
            let proof = IOReportInventory.demonstratesBroadScope(rows)
            try check(all ? proof && report["broadProven"] as? Bool == true : report["broadProven"] as? Bool == false, "V6")
            let cpuRows = rows.filter { $0["group"] as? String == IOReportInventory.group &&
                $0["subgroup"] as? String == IOReportInventory.subgroup }
            if let targeted = target?["rows"] as? [Object], report["scope"] as? String == "all" {
                let a = cpuRows.compactMap { $0["channel"] as? String }.sorted()
                let b = targeted.compactMap { $0["channel"] as? String }.sorted()
                try check(!b.isEmpty && a == b, "V6")
            }
            let groups = Set(rows.compactMap { $0["groupOrdinal"] as? Int })
            print("ioreport scope=\(report["scope"] as? String ?? "absent") rows=\(rows.count) groups=\(groups.count) cpu=\(cpuRows.count) E=\(report["ECPU"] as? Bool ?? false) P=\(report["PCPU"] as? Bool ?? false)")
        } else {
            let issue = inventory.first { $0["id"] as? String == "ioreport" }
            try check(["unsupported", "denied", "missing"].contains(issue?["status"] as? String ?? ""), "V6")
        }
        if let smc = outputs["smc.json"] as? Object {
            let sensors = smc["sensors"] as? [Object] ?? []
            let indices = smc["indices"] as? [Object] ?? []
            let count = (smc["enumeration"] as? Object)?["count"] as? Int
            if let count { try check((1...20_000).contains(count), "V6") }
            let accepted = indices.filter { $0["key"] != nil }.count
            let reads = sensors.filter { $0["bytes"] != nil }.count
            try check(reads <= sensors.count && sensors.count <= accepted, "V6")
            print("smc count=\(count.map(String.init) ?? "absent") accepted=\(accepted) reads=\(reads)")
            var printed = false
            for row in sensors + (smc["fixed"] as? [Object] ?? []) {
                let key = row["key"] as? String ?? ""
                try check(SMCWire.sensor(key) || ["TCMz", "TCMb", "PSTR", "#KEY"].contains(key), "V6")
                guard let payload = row["bytes"] as? Object else {
                    try check(row["issue"] != nil && row["decoder"] as? String != "supported", "V6")
                    continue
                }
                guard let hex = payload["hex"] as? String, let bytes = Redaction.bytes(hex), let size = row["size"] as? Int,
                      let type = row["type"] as? String, bytes.count == size, (1...32).contains(size) else { throw Failure() }
                try check(payload["byteLength"] as? Int == size && row["decoder"] as? String == "supported" && row["issue"] == nil, "V6")
                if key == "#KEY" {
                    guard type == "ui32", size == 4, let count else { throw Failure() }
                    try check(Int(UInt32(bigEndian: SMCWire.uint(bytes, at: 0))) == count, "V6")
                } else {
                    let value: Double
                    if type == "flt " && size == 4 {
                        value = Double(Float(bitPattern: UInt32(littleEndian: SMCWire.uint(bytes, at: 0))))
                    } else if type == "ioft" && size == 8 && key != "PSTR" {
                        value = Double(bytes.reversed().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }) / 65536
                    } else { throw Failure() }
                    try check(value.isFinite && (key == "PSTR" ? value > 0 && value <= 1000 : value > 10 && value <= 150), "V6")
                    if ["PSTR", "TCMz", "TCMb"].contains(key) { print("smc \(key) type=\(type) size=\(size) value=\(value)") }
                }
                if !printed, type == "flt ", size == 4 {
                    let value = Float(bitPattern: UInt32(littleEndian: SMCWire.uint(bytes, at: 0)))
                    if value.isFinite { print("smc type=\(type) size=\(size) value=\(value)"); printed = true }
                }
            }
        } else {
            let issue = inventory.first { $0["id"] as? String == "smc" }
            try check(["unsupported", "denied", "missing"].contains(issue?["status"] as? String ?? ""), "V6")
        }
        if let battery = (outputs["battery.plist"] as? [Object])?.first {
            if let voltage = battery["Voltage"] as? Int { try check(voltage > 0, "V6"); print("battery voltage=\(voltage)") }
            if let cycles = battery["CycleCount"] as? Int { try check(cycles >= 0, "V6"); print("battery cycles=\(cycles)") }
            let pack = (battery["IORegistryEntryChildren"] as? [Object])?.first { $0["IOObjectClass"] as? String == "AppleSmartBatteryPack" }
            let banks = (pack?["IORegistryEntryChildren"] as? [Object])?.count ??
                ((battery["BatteryData"] as? Object)?["CellVoltage"] as? [Any])?.count ?? 0
            print("battery banks=\(banks)")
        } else {
            let issue = inventory.first { $0["id"] as? String == "battery" }
            try check(["unsupported", "denied", "missing"].contains(issue?["status"] as? String ?? ""), "V6")
        }
        guard let list = (outputs["commands/diskutil-list.txt"] as? Object)?["WholeDisks"] as? [String],
              list.allSatisfy(diskName) else { throw Failure() }
        let storage = outputs["storage.json"] as? [String: Object] ?? [:]
        var attrs = 0
        var routes = 0
        for (disk, record) in storage {
            try check(disk == "disk0" || list.contains(disk), "V6")
            if let info = outputs["commands/diskutil-info-\(disk).txt"] as? Object {
                try check(info["DeviceIdentifier"] as? String == disk && info["ParentWholeDisk"] as? String == disk
                          && boolean(info["WholeDisk"]) == true && boolean(info["Internal"]) == (disk == "disk0"), "V6")
            }
            if record["status"] as? String == "ok" {
                if let usb = record["usbPath"] as? [Object] {
                    let classes = usb.compactMap { $0["class"] as? String }
                    let bot = classes.contains("IOUSBMassStorageDriver")
                    let uas = classes.contains("IOUSBMassStorageUASDriver")
                    let interface = usb.first { $0["class"] as? String == "IOUSBHostInterface" }
                    try check(bot != uas && classes.last == "IOUSBHostDevice" &&
                              integer(interface?["bInterfaceProtocol"])?.intValue == (bot ? 80 : 98), "V6")
                    routes += 1
                } else if record["portPath"] != nil { routes += 1 }
            }
            let smart = outputs["commands/smartctl-\(disk).txt"] as? Object
            let smartAttrs = smart?["nvme_smart_health_information_log"] as? Object ?? [:]
            try check(smartAttrs.values.allSatisfy { integer($0) != nil }, "V6")
            attrs += smartAttrs.count
        }
        let commands = inventory.filter { row in
            guard let id = row["id"] as? String, let source = SourceID(rawValue: id) else { return false }
            return commandIDs.contains(source)
        }.count
        let failures = inventory.filter { row in
            guard let id = row["id"] as? String, let source = SourceID(rawValue: id) else { return false }
            return commandIDs.contains(source) && row["status"] as? String != "ok"
        }.count
        print("whole disks=\(list.count) verified routes=\(routes) smart attributes=\(attrs) command successes=\(commands - failures) command failures=\(failures)")
        print("V6 passed")
    }

    private static func read(_ directory: String, _ path: String, _ format: Encoding) throws -> Any {
        try format.decode(Data(contentsOf: URL(fileURLWithPath: directory + "/" + path)))
    }

    private static func mode(_ path: String) -> Int {
        var info = stat()
        return stat(path, &info) == 0 ? Int(info.st_mode & 0o777) : -1
    }

    private static func mustFail(_ label: String, _ body: () throws -> Void) throws {
        do { try body() } catch { return }
        try check(false, label)
    }

    private static func remove(_ path: String) {
        try? FileManager.default.removeItem(atPath: path)
    }
}

private final class RegistrySpy: RegistryReading {
    enum Route { case usb, uas, thunderbolt }
    let route: Route?
    let usbProtocol: Int
    var mediaID: UInt64 = 55

    init(route: Route? = nil, usbProtocol: Int = 80) {
        self.route = route
        self.usbProtocol = usbProtocol
    }
    func cpu(activeCount: Int, redaction: Redaction) -> Source {
        Source(id: .cpu, issue: .init(status: .missing, reason: "node"))
    }
    func gpu() -> Source { Source(id: .gpu, issue: .init(status: .missing, reason: "service")) }
    func matchingMedia(_ disk: String) -> UInt32? { disk == "disk2" ? 1 : nil }
    func matchingPort(_ id: UInt64) -> UInt32? { id == 500 ? 21 : nil }
    func parent(_ entry: UInt32) -> UInt32? { entry + 1 }
    func className(_ entry: UInt32) -> String? {
        let classes: [String]
        switch route {
        case .usb:
            classes = ["IOMedia", "IOBlockStorageDriver", "IOBlockStorageServices", "IOSCSIPeripheralDeviceType00",
                       "IOSCSILogicalUnitNub", "IOUSBMassStorageDriver", "IOUSBMassStorageDriverNub", "IOUSBMassStorageInterfaceNub",
                       "IOUSBHostInterface", "IOUSBHostDevice"]
        case .uas:
            classes = ["IOMedia", "IOBlockStorageDriver", "IOBlockStorageServices", "IOSCSIPeripheralDeviceType00",
                       "IOSCSIHierarchicalLogicalUnit", "IOSCSITargetDevice", "IOUSBMassStorageUASDriver",
                       "IOUSBMassStorageDriverNub", "com_apple_driver_AppleUSBMassStorageInterfaceNub",
                       "IOUSBHostInterface", "IOUSBHostDevice"]
        case .thunderbolt:
            if entry >= 21 && entry <= 25 {
                return ["IOThunderboltPort", "IOThunderboltSwitchUSB4", "IOThunderboltPort", "IOThunderboltPort",
                        "IOThunderboltSwitchType5"][Int(entry - 21)]
            }
            classes = ["IOMedia", "IOBlockStorageDriver", "IONVMeBlockStorageDevice", "IONVMeController", "IOPCIDevice",
                       "IOPCI2PCIBridge", "IOPCIDevice", "IOPCI2PCIBridge", "IOPCIDevice"]
        case nil: classes = ["IOMedia"]
        }
        return entry > 0 && entry <= classes.count ? classes[Int(entry - 1)] : nil
    }
    func id(_ entry: UInt32) -> UInt64? { entry == 1 ? mediaID : entry == 21 ? 500 : 1000 + UInt64(entry) }
    func property(_ key: String, _ entry: UInt32) -> Any? {
        switch (key, entry) {
        case ("BSD Name", 1): return "disk2"
        case ("Whole", 1): return true
        case ("UsbLinkSpeed", 10), ("UsbLinkSpeed", 11): return UInt64(5_000_000_000)
        case ("USBSpeed", 9), ("USBSpeed", 10), ("USBSpeed", 11): return 3
        case ("bInterfaceProtocol", 9), ("bInterfaceProtocol", 10): return usbProtocol
        case ("bInterfaceClass", 9), ("bInterfaceClass", 10): return 8
        case ("Depth", 22): return 1
        case ("Depth", 25): return 0
        case ("IOPCITunnelled", 5), ("IOPCITunnelled", 7): return true
        case ("Thunderbolt Entry ID", 9): return 500
        default: return nil
        }
    }
    func release(_ entry: UInt32) {}
}

private final class SMCSpy: SMCTransport {
    let keys: [String?]?
    let failRead: String?
    var valid = true
    var opened = 0
    var closed = 0
    var connected = false
    var keyReads: [String] = []
    var nextIndex = 0

    init(keys: [String?]? = nil, failRead: String? = nil) {
        self.keys = keys
        self.failRead = failRead
    }
    func open() -> Issue? {
        guard keys != nil else { return Issue(status: .denied, reason: "kernel") }
        valid = valid && !connected
        connected = true
        opened += 1
        return nil
    }
    func close() {
        valid = valid && connected
        closed += 1
        connected = false
    }
    func call(selector: UInt32, input: Data) -> SMCReply {
        valid = valid && connected && selector == 2 && input.count == 80
        guard input.count == 80 else { return SMCReply(bytes: Data(), size: 0) }
        var reply = [UInt8](repeating: 0, count: 80)
        var expected = [UInt8](repeating: 0, count: 80)
        let command = input[42]
        expected[42] = command
        if command == 8, let keys, nextIndex < keys.count {
            expected.replaceSubrange(44..<48, with: littleEndianBytes(UInt32(nextIndex)))
            valid = valid && Array(input) == expected
            if let key = keys[nextIndex] { reply.replaceSubrange(0..<4, with: key.utf8.reversed()) }
            else { reply[40] = 1 }
            nextIndex += 1
            return SMCReply(bytes: Data(reply), size: 80)
        }
        let key = String(bytes: input.prefix(4).reversed(), encoding: .ascii) ?? ""
        keyReads.append(key)
        let allowed = ["TCMz", "TCMb", "PSTR", "#KEY", "Te00", "Tg00", "Tp00", "TH0x", "TCHP", "TW0P", "TB0T"]
        valid = valid && [5, 9].contains(command) && allowed.contains(key)
        if key.utf8.count == 4 { expected.replaceSubrange(0..<4, with: key.utf8.reversed()) }
        let size: UInt32
        switch key {
        case "Te00": size = 1
        case "Tg00": size = 32
        case "Tp00": size = 33
        case "TW0P": size = 0
        default: size = 4
        }
        if command == 5 { expected.replaceSubrange(28..<32, with: littleEndianBytes(size)) }
        valid = valid && Array(input) == expected
        if key == "TCMb" { return SMCReply(bytes: Data(count: 79), size: 79) }
        if command == 9 {
            if key == "TH0x" { reply[40] = 1 }
            reply.replaceSubrange(28..<32, with: littleEndianBytes(size))
            let type = key == "#KEY" ? "ui32" : (size == 32 || size == 1 ? "unkn" : "flt ")
            reply.replaceSubrange(32..<36, with: type.utf8.reversed())
        } else if key == "#KEY" {
            reply.replaceSubrange(48..<52, with: littleEndianBytes(UInt32(keys?.count ?? 0)).reversed())
        } else if key == failRead {
            reply[40] = 1
        } else if size == 32 {
            reply.replaceSubrange(48..<80, with: (1...32).map(UInt8.init))
        } else if size == 4 {
            reply.replaceSubrange(48..<52, with: [0, 0, 40, 66])
        } else {
            reply[48] = 1
        }
        return SMCReply(bytes: Data(reply), size: 80)
    }

    private func littleEndianBytes(_ value: UInt32) -> [UInt8] {
        [0, 8, 16, 24].map { UInt8(truncatingIfNeeded: value >> $0) }
    }
}
