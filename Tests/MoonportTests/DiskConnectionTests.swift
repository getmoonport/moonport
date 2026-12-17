import Foundation
import Testing
@testable import Moonport

struct DiskConnectionTests {
    private typealias Reader = StorageConnectionReader
    private typealias Location = StorageConnectionInfo.Location

    private func plist(_ fields: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
    }

    private func identityFields(_ location: Location) -> [String: Any] {
        let internalDisk = location == .internal
        let name = internalDisk ? "disk0" : "disk4"
        return ["DeviceIdentifier": name, "ParentWholeDisk": name, "WholeDisk": true, "Internal": internalDisk,
                "BusProtocol": internalDisk ? "Apple Fabric" : "PCI-Express",
                "VirtualOrPhysical": internalDisk ? "Unknown" : "Physical"]
    }

    private func externalIdentity(bus: String? = "PCI-Express") throws -> Reader.Identity {
        var fields = identityFields(.external)
        fields["BusProtocol"] = bus
        return try #require(Reader.decodeIdentity(plist: plist(fields), device: "/dev/disk4", location: .external))
    }

    @Test func internalAppleFabricHasNoRateAndUsesOnlyItsOwnTypedHealth() throws {
        let fields = identityFields(.internal)
        let identity = try #require(Reader.decodeIdentity(plist: plist(fields), device: "disk0", location: .internal))
        let health = try #require(Parsers.smartctlHealth(json: Data(#"{"nvme_smart_health_information_log":{"temperature":35}}"#.utf8)))
        let connected = Reader.internalReading(identity: identity, health: health).connection
        #expect(connected == StorageConnectionInfo(location: .internal, transport: .appleFabric,
                                                   negotiatedBitsPerSecond: nil, storageProtocol: .nvme))
        #expect(Reader.internalReading(identity: identity, health: nil).connection.storageProtocol == nil)
        #expect(Reader.decodeIdentity(plist: try plist(fields), device: "disk1", location: .internal) == nil)
    }

    @Test func rejectsInvalidDiskIdentities() throws {
        let fields = identityFields(.external)
        let data = try plist(fields)
        for device in ["disk4", "/dev//dev/disk4", "/dev/disk", "/dev/disk٤", "/dev/disk4s1", "/dev/disk+4", "/dev/disk5"] {
            #expect(Reader.decodeIdentity(plist: data, device: device, location: .external) == nil)
        }
        let invalidFields: [(String, Any)] = [
            ("DeviceIdentifier", "/dev/disk4"), ("ParentWholeDisk", "disk3"), ("WholeDisk", false),
            ("WholeDisk", 1), ("Internal", true), ("Internal", 0), ("Internal", "false"),
            ("VirtualOrPhysical", "Virtual"), ("VirtualOrPhysical", "Unknown"),
        ]
        for (key, invalid) in invalidFields {
            var damaged = fields
            damaged[key] = invalid
            #expect(Reader.decodeIdentity(plist: try plist(damaged), device: "/dev/disk4", location: .external) == nil,
                    "Malformed \(key)")
        }
        for key in ["DeviceIdentifier", "ParentWholeDisk", "WholeDisk", "Internal", "VirtualOrPhysical"] {
            var missing = fields
            missing[key] = nil
            #expect(Reader.decodeIdentity(plist: try plist(missing), device: "/dev/disk4", location: .external) == nil,
                    "Missing \(key)")
        }
        #expect(Reader.decodeIdentity(plist: Data("bad plist".utf8), device: "/dev/disk4", location: .external) == nil)
    }

    /// Ordered direct paths with synthetic handles. An extra tail on each path detects attempts to climb past it.
    private final class Registry: StorageConnectionRegistry {
        var mediaClasses = ["IOMedia", "IOBlockStorageDriver", "IONVMeBlockStorageDevice", "IONVMeController",
                            "IOPCIDevice", "IOPCI2PCIBridge", "IOPCIDevice", "IOPCI2PCIBridge", "IOPCIDevice", "IOPCIDevice"]
        var portClasses = ["IOThunderboltPort", "IOThunderboltSwitchUSB4", "IOThunderboltPort", "IOThunderboltPort",
                           "IOThunderboltSwitchType5", "IOThunderboltPort"]
        var mediaID: UInt64? = 17
        var portAvailable = true
        var properties: [Int: [String: Any]] = [
            0: ["BSD Name": "disk4", "Whole": true], 4: ["IOPCITunnelled": true], 6: ["IOPCITunnelled": true],
            8: ["Thunderbolt Entry ID": 71], 9: ["Thunderbolt Entry ID": 72], 21: ["Depth": 1], 24: ["Depth": 0],
            22: ["Current Link Speed": 4, "Current Link Width": 2, "Link Bandwidth": 400],
            23: ["Current Link Speed": 4, "Current Link Width": 2, "Link Bandwidth": 400],
        ]
        var parentCalls: [Int] = []
        var portLookups = 0
        var acquired: [Int] = []
        var released: [Int] = []

        func matchingMedia(named name: String) -> Int? {
            guard name == "disk4" else { return nil }
            acquired.append(0)
            return 0
        }

        func matchingPort(id: UInt64) -> Int? {
            portLookups += 1
            guard portAvailable, id == 71 else { return nil }
            acquired.append(20)
            return 20
        }

        func parent(of entry: Int) -> Int? {
            parentCalls.append(entry)
            let parent = entry + 1
            guard className(of: parent) != nil else { return nil }
            acquired.append(parent)
            return parent
        }

        func release(_ entry: Int) { released.append(entry) }
        func registryID(of entry: Int) -> UInt64? { entry == 0 ? mediaID : nil }
        func className(of entry: Int) -> String? {
            let classes = entry < 20 ? mediaClasses : portClasses
            let index = entry < 20 ? entry : entry - 20
            return classes.indices.contains(index) ? classes[index] : nil
        }
        func property(_ name: String, of entry: Int) -> Any? { properties[entry]?[name] }
    }

    private func read(_ registry: Registry, bus: String? = "PCI-Express", health: SmartHealth? = nil) throws -> Reader.Reading? {
        let identity = try externalIdentity(bus: bus)
        let initial = Reader.initialExternalMedia(device: "/dev/disk4", registry: registry)
        let reading = Reader.externalReading(identity: identity, initial: initial, health: health, registry: registry)
        #expect(registry.acquired.sorted() == registry.released.sorted())
        return reading
    }

    @Test func directUSB4RequiresExactlyTheBoundedRouteAndBothCurrentEndpoints() throws {
        let registry = Registry()
        let reading = try #require(try read(registry))
        let link = Reader.Link(speed: 4, width: 2, bandwidth: 400)
        #expect(reading.route == Reader.Route(deviceDepth: 1, hostDepth: 0, deviceLink: link, hostLink: link))
        #expect(reading.connection == StorageConnectionInfo(location: .external, transport: .usb4,
                                                            negotiatedBitsPerSecond: 40_000_000_000, storageProtocol: nil))
        #expect(registry.parentCalls == Array(0..<8) + Array(20..<24))
        #expect(registry.portLookups == 1)

        let health = try #require(Parsers.smartctlHealth(json: Data(#"{"nvme_smart_health_information_log":{}}"#.utf8)))
        let withHealth = try #require(try read(Registry(), health: health))
        #expect(withHealth.connection.storageProtocol == .nvme)
        #expect(withHealth.route == reading.route)
    }

    @Test func unsupportedBusesKeepIndependentLocationAndNeverLookForAPort() throws {
        for bus in ["USB-C", "Thunderbolt", "Apple Fabric", nil] {
            let registry = Registry()
            let reading = try #require(try read(registry, bus: bus))
            #expect(reading.connection == StorageConnectionInfo(location: .external, transport: nil,
                                                                negotiatedBitsPerSecond: nil, storageProtocol: nil))
            #expect(registry.parentCalls.isEmpty && registry.portLookups == 0)
        }
    }

    @Test func changedOrUnmatchedMediaDoesNotSupplyEvenLocation() throws {
        let changes: [(String, Any, UInt64?)] = [
            ("disk5", true, 17), ("disk4", false, 17), ("disk4", 1, 17), ("disk4", true, 18), ("disk4", true, nil),
        ]
        for (name, whole, id) in changes {
            let registry = Registry()
            let initial = try #require(Reader.initialExternalMedia(device: "/dev/disk4", registry: registry))
            registry.properties[0] = ["BSD Name": name, "Whole": whole]
            registry.mediaID = id
            let identity = try externalIdentity()
            #expect(Reader.externalReading(identity: identity, initial: initial, health: nil, registry: registry) == nil)
            #expect(registry.parentCalls.isEmpty && registry.portLookups == 0)
            #expect(registry.acquired == registry.released)
        }
        let registry = Registry()
        registry.mediaID = nil
        #expect(try read(registry) == nil)
    }

    @Test func conflictingPathsKeepOnlyLocationAndNeverFallBackToAHigherID() throws {
        let cases: [(Registry) -> Void] = [
            { $0.mediaClasses.insert("IOPCI2PCIBridge", at: 4) },
            { $0.properties[4]?["IOPCITunnelled"] = false },
            { $0.properties[6]?["IOPCITunnelled"] = 1 },
            { $0.properties[6]?["Thunderbolt Entry ID"] = 72 },
            { $0.properties[8] = nil },
            { $0.properties[8]?["Thunderbolt Entry ID"] = "71" },
            { $0.properties[8]?["Thunderbolt Entry ID"] = 0 },
            { $0.portAvailable = false },
            { $0.portClasses[1] = "IOThunderboltSwitchType5" },
            { $0.portClasses[4] = "IOThunderboltSwitchUSB4" },
            { $0.properties[21]?["Depth"] = 0 },
            { $0.properties[24]?["Depth"] = 1 },
            { $0.properties[24]?["Depth"] = false },
            { $0.portClasses.removeLast(2) },
        ]
        for configure in cases {
            let registry = Registry()
            configure(registry)
            let reading = try #require(try read(registry))
            #expect(reading.connection == StorageConnectionInfo(location: .external, transport: nil,
                                                                negotiatedBitsPerSecond: nil, storageProtocol: nil))
            #expect(!registry.parentCalls.contains(8) && !registry.parentCalls.contains(24))
            #expect(registry.portLookups <= 1)
        }
    }

    @Test func incompleteOrInvalidCurrentEndpointsKeepUSB4WithoutARate() throws {
        let cases: [(Registry) -> Void] = [
            { $0.properties[22] = nil },
            { $0.properties[23] = nil },
            { $0.properties[23]?["Current Link Speed"] = 3 },
            { $0.properties[22]?["Current Link Width"] = 400; $0.properties[22]?["Link Bandwidth"] = 2 },
            { $0.properties[23] = ["Target Link Speed": 4, "Supported Link Speed": 4, "Target Link Width": 2,
                                   "Supported Link Width": 2, "Link Bandwidth": 400] },
            { $0.properties[20] = $0.properties.removeValue(forKey: 22) },
        ]
        for configure in cases {
            let registry = Registry()
            configure(registry)
            let reading = try #require(try read(registry))
            #expect(reading.connection.transport == .usb4 && reading.connection.negotiatedBitsPerSecond == nil)
        }
        let invalidNumbers: [Any] = [true, 4.5, NSNumber(value: 4.0), -4, NSDecimalNumber(string: "18446744073709551616"), "4"]
        for invalid in invalidNumbers {
            let registry = Registry()
            registry.properties[22]?["Current Link Speed"] = invalid
            let reading = try #require(try read(registry))
            #expect(reading.route?.deviceLink.speed == nil)
            #expect(reading.connection.transport == .usb4 && reading.connection.negotiatedBitsPerSecond == nil)
        }
    }

    @Test func connectionParticipatesInEqualityWithoutChangingLegacySmartFields() throws {
        let json = Data(#"{"nvme_smart_health_information_log":{"temperature":35,"percentage_used":82}}"#.utf8)
        let original = SmartDisk(device: "/dev/disk4", title: "Test disk", status: .wearHigh,
                                 attrs: Parsers.smartctlAttrs(json: json), severity: .warn, health: Parsers.smartctlHealth(json: json))
        #expect(original.connection == nil)
        let reading = try #require(try read(Registry(), health: original.health))
        var enriched = original
        enriched.connection = reading.connection
        #expect(original != enriched && original.id == enriched.id)
        for changed in [
            StorageConnectionInfo(location: .internal, transport: .usb4, negotiatedBitsPerSecond: 40_000_000_000, storageProtocol: .nvme),
            StorageConnectionInfo(location: .external, transport: nil, negotiatedBitsPerSecond: 40_000_000_000, storageProtocol: .nvme),
            StorageConnectionInfo(location: .external, transport: .usb4, negotiatedBitsPerSecond: nil, storageProtocol: .nvme),
            StorageConnectionInfo(location: .external, transport: .usb4, negotiatedBitsPerSecond: 40_000_000_000, storageProtocol: nil),
        ] {
            var different = enriched
            different.connection = changed
            #expect(enriched != different)
        }
        enriched.connection = nil
        #expect(enriched == original)
    }
}
