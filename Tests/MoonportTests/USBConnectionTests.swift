import Foundation
import Synchronization
import Testing
@testable import Moonport

struct USBConnectionTests {
    private typealias Reader = StorageConnectionReader
    private static let device = "/dev/disk4"

    private final class Registry: StorageConnectionRegistry {
        var classes: [String]
        var mediaID: UInt64
        var properties: [Int: [String: Any]]
        var mediaLookups = 0
        var parentCalls: [Int] = []
        var portLookups = 0
        var acquired: [Int] = []
        var released: [Int] = []
        var propertyReads: [String] = []

        init(speed: UInt64 = 4, linkSpeed: UInt64 = 5_000_000_000, mediaID: UInt64 = 17,
             upstreamPort: String = "AppleUSB30XHCIARMPort") {
            self.mediaID = mediaID
            classes = [
                "IOMedia", "IOBlockStorageDriver", "IOBlockStorageServices", "IOSCSIPeripheralDeviceType00",
                "IOSCSILogicalUnitNub", "IOUSBMassStorageDriver", "IOUSBMassStorageDriverNub",
                "IOUSBMassStorageInterfaceNub", "IOUSBHostInterface", "IOUSBHostDevice",
                upstreamPort, "AppleT8122USBXHCI",
            ]
            properties = [
                0: ["BSD Name": "disk4", "Whole": true],
                5: ["bInterfaceProtocol": 80],
                6: ["bInterfaceClass": 8, "bInterfaceProtocol": 80],
                7: ["bInterfaceClass": 8, "bInterfaceProtocol": 80],
                8: ["bInterfaceClass": 8, "bInterfaceProtocol": 80, "USBSpeed": speed],
                9: ["USBSpeed": speed, "UsbLinkSpeed": linkSpeed],
            ]
        }

        func matchingMedia(named name: String) -> Int? {
            mediaLookups += 1
            guard name == "disk4" else { return nil }
            acquired.append(0)
            return 0
        }

        func matchingPort(id: UInt64) -> Int? {
            portLookups += 1
            return nil
        }

        func parent(of entry: Int) -> Int? {
            parentCalls.append(entry)
            let parent = entry + 1
            guard classes.indices.contains(parent) else { return nil }
            acquired.append(parent)
            return parent
        }

        func release(_ entry: Int) { released.append(entry) }
        func registryID(of entry: Int) -> UInt64? { entry == 0 ? mediaID : nil }
        func className(of entry: Int) -> String? { classes.indices.contains(entry) ? classes[entry] : nil }
        func property(_ name: String, of entry: Int) -> Any? {
            propertyReads.append("\(entry):\(name)")
            return properties[entry]?[name]
        }
    }

    private static let identityReads = ["0:BSD Name", "0:Whole", "0:BSD Name", "0:Whole"]
    private static let usbReads = ["8:bInterfaceClass", "8:bInterfaceProtocol", "8:USBSpeed", "9:USBSpeed", "9:UsbLinkSpeed"]

    private func identity() throws -> Reader.Identity {
        let fields: [String: Any] = [
            "DeviceIdentifier": "disk4", "ParentWholeDisk": "disk4", "WholeDisk": true, "Internal": false,
            "VirtualOrPhysical": "Physical", "BusProtocol": "USB", "SMARTStatus": "Not Supported",
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
        return try #require(Reader.decodeIdentity(plist: plist, device: Self.device, location: .external))
    }

    private func read(_ registry: Registry, highestEntry: Int = 9, changeMedia: Bool = false) throws -> Reader.Reading? {
        let identity = try identity()
        let initial = try #require(Reader.initialExternalMedia(device: Self.device, registry: registry))
        if changeMedia { registry.mediaID += 1 }
        let reading = Reader.externalReading(identity: identity, initial: initial, health: nil, registry: registry)
        #expect(registry.mediaLookups == 2)
        #expect(registry.portLookups == 0)
        #expect(registry.acquired == [0] + Array(0...highestEntry))
        #expect(registry.released.sorted() == registry.acquired.sorted())
        return reading
    }

    private func expectUnknownRate(_ reading: Reader.Reading) {
        #expect(reading.bus == .usb && reading.route == nil)
        #expect(reading.connection == StorageConnectionInfo(location: .external, transport: .usb,
                                                            negotiatedBitsPerSecond: nil, storageProtocol: nil))
    }

    @Test func bothCapturedSpeedsUseTheExactInterfaceAndImmediateDevice() throws {
        let captures: [(speed: UInt64, rate: UInt64, id: UInt64, port: String)] = [
            (4, 5_000_000_000, 17, "AppleUSB30XHCIARMPort"), (3, 480_000_000, 23, "AppleUSB20XHCIARMPort"),
        ]
        for capture in captures {
            let registry = Registry(speed: capture.speed, linkSpeed: capture.rate, mediaID: capture.id, upstreamPort: capture.port)
            registry.properties[9]?["Device Speed"] = capture.speed - 1
            registry.properties[9]?["bcdUSB"] = capture.speed == 4 ? 768 : 512
            let reading = try #require(try read(registry))
            #expect(reading.bus == .usb && reading.route == nil)
            #expect(reading.usbLink == Reader.USBLink(interfaceClass: 8, interfaceProtocol: 80, interfaceSpeed: capture.speed,
                                                     deviceSpeed: capture.speed, linkSpeed: capture.rate))
            #expect(reading.connection == StorageConnectionInfo(location: .external, transport: .usb,
                                                                negotiatedBitsPerSecond: capture.rate, storageProtocol: nil))
            #expect(registry.parentCalls == Array(0..<9))
            #expect(registry.propertyReads == Self.identityReads + Self.usbReads)
        }
    }

    @Test func mismatchedPathsKeepUSBWithoutLookingUpAnotherRoute() throws {
        let pcie = Registry()
        pcie.classes = ["IOMedia", "IOBlockStorageDriver", "IONVMeBlockStorageDevice", "IONVMeController",
                        "IOPCIDevice", "IOPCI2PCIBridge", "IOPCIDevice", "IOPCI2PCIBridge", "IOPCIDevice"]
        pcie.properties[4] = ["IOPCITunnelled": true]
        pcie.properties[6] = ["IOPCITunnelled": true]
        pcie.properties[8] = ["Thunderbolt Entry ID": 71]
        let brokenParent = Registry()
        brokenParent.classes.removeLast(3)
        let wrongClass = Registry()
        wrongClass.classes[8] = "IOUSBHostDevice"
        let hub = Registry()
        hub.classes[9] = "IOUSBHostHubDevice"
        hub.properties[10] = hub.properties[9]

        let cases: [(Registry, Int, [Int], [String])] = [
            (pcie, 2, Array(0..<2), []),
            (brokenParent, 8, Array(0..<9), Array(Self.usbReads.prefix(3))),
            (wrongClass, 8, Array(0..<8), []),
            (hub, 9, Array(0..<9), Array(Self.usbReads.prefix(3))),
        ]
        for (registry, highestEntry, parentCalls, reads) in cases {
            let reading = try #require(try read(registry, highestEntry: highestEntry))
            expectUnknownRate(reading)
            #expect(reading.usbLink == nil)
            #expect(registry.parentCalls == parentCalls)
            #expect(registry.propertyReads == Self.identityReads + reads)
        }
    }

    @Test func speedRequiresAllFiveDirectIntegerProperties() throws {
        let fields: [(Int, String, UInt64)] = [
            (8, "bInterfaceClass", 3), (8, "bInterfaceProtocol", 81), (8, "USBSpeed", 3),
            (9, "USBSpeed", 3), (9, "UsbLinkSpeed", 480_000_000),
        ]
        for (entry, key, conflicting) in fields {
            let invalid: [Any?] = [nil, conflicting, true, "4", 4.5, -4]
            for value in invalid {
                let registry = Registry()
                registry.properties[entry]?[key] = value
                expectUnknownRate(try #require(try read(registry)))
                #expect(registry.parentCalls == Array(0..<9))
                #expect(registry.propertyReads == Self.identityReads + Self.usbReads)
            }
        }
        let unverifiedPairs: [(UInt64, UInt64)] = [(3, 5_000_000_000), (4, 480_000_000), (4, 10_000_000_000)]
        for (speed, rate) in unverifiedPairs {
            expectUnknownRate(try #require(try read(Registry(speed: speed, linkSpeed: rate))))
        }

        let descriptors = Registry()
        descriptors.properties[8]?["USBSpeed"] = nil
        descriptors.properties[9] = ["Device Speed": 3, "bcdUSB": 768]
        let upstream = Registry()
        upstream.properties[10] = upstream.properties[9]
        upstream.properties[9] = nil
        for registry in [descriptors, upstream] {
            expectUnknownRate(try #require(try read(registry)))
            #expect(registry.parentCalls == Array(0..<9))
            #expect(registry.propertyReads == Self.identityReads + Self.usbReads)
        }
    }

    @Test func aReusedBSDNameWithChangedMediaIdentityProducesNoReading() throws {
        let registry = Registry()
        #expect(try read(registry, highestEntry: 0, changeMedia: true) == nil)
        #expect(registry.parentCalls.isEmpty)
        #expect(registry.propertyReads == Self.identityReads)
    }
}

extension SerialTests {
    private struct USBConnectionSample: Sendable {
        let reading: StorageConnectionReader.Reading
        let microseconds: UInt64
    }

    private final class USBConnectionSamples: Sendable {
        let values = Mutex<[USBConnectionSample]>([])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACDASH_LIVE"] == "1" &&
                   ProcessInfo.processInfo.environment["MACDASH_LIVE_USB"] == "1"))
    func liveCanaryUSBConnection() async throws {
        let configuredRate = ProcessInfo.processInfo.environment["MACDASH_LIVE_USB_EXPECTED_BPS"] ?? "480000000"
        let validRate = configuredRate == "480000000" || configuredRate == "5000000000"
        try #require(validRate, "Expected MACDASH_LIVE_USB_EXPECTED_BPS to select 480000000 or 5000000000")
        let speed: UInt64 = configuredRate == "480000000" ? 3 : 4
        let expectedRate: UInt64 = speed == 3 ? 480_000_000 : 5_000_000_000

        let samples = USBConnectionSamples()
        let disks = await ReportCollector().collectSmartDisks { reading, microseconds in
            samples.values.withLock { $0.append(USBConnectionSample(reading: reading, microseconds: microseconds)) }
        }.filter { $0.connection != nil }
        let evidence = samples.values.withLock { $0 }
        let orderedConnectionsMatch = disks.compactMap(\.connection) == evidence.map(\.reading.connection)
        #expect(orderedConnectionsMatch, "Callback and returned disk connections must agree in order")

        func shown(_ value: UInt64?) -> String { value.map(String.init) ?? "nil" }

        let expected = StorageConnectionReader.USBLink(interfaceClass: 8, interfaceProtocol: 80, interfaceSpeed: speed,
                                                       deviceSpeed: speed, linkSpeed: expectedRate)
        var found = false
        for (index, sample) in evidence.enumerated() where sample.reading.bus == .usb {
            let reading = sample.reading
            let link = reading.usbLink
            let connection = reading.connection
            let disk = orderedConnectionsMatch ? disks[index] : nil
            let health = disk.map { $0.health == nil ? "absent" : "present" } ?? "unknown"
            let transport = connection.transport == .usb ? reading.bus.rawValue : "unknown"
            print("liveCanary location=\(connection.location) bus=\(reading.bus.rawValue) transport=\(transport) interfaceClassProtocolSpeed=\(shown(link?.interfaceClass))/\(shown(link?.interfaceProtocol))/\(shown(link?.interfaceSpeed)) deviceSpeed=\(shown(link?.deviceSpeed)) rawLinkSpeed=\(shown(link?.linkSpeed)) bitsPerSecond=\(shown(connection.negotiatedBitsPerSecond)) health=\(health) registryMicros=\(sample.microseconds)")
            if let disk, disk.health == nil, disk.connection == connection, reading.route == nil,
               connection.location == .external, connection.transport == .usb, connection.storageProtocol == nil,
               link == expected, link?.negotiatedBitsPerSecond == expectedRate,
               connection.negotiatedBitsPerSecond == expectedRate {
                found = true
            }
        }
        #expect(found, "Expected the selected USB rate with matching interface and device evidence and absent SMART health")
    }
}
