import Foundation
import Testing
@testable import Moonport

struct USBUASConnectionTests {
    private typealias Reader = StorageConnectionReader
    private static let device = "/dev/disk4"
    private static let identityReads = ["0:BSD Name", "0:Whole", "0:BSD Name", "0:Whole"]

    private final class Registry: StorageConnectionRegistry {
        var classes: [String]
        var properties: [Int: [String: Any]]
        var mediaID: UInt64 = 17
        var hasMedia = true
        var mediaLookups = 0
        var parentCalls: [Int] = []
        var portLookups = 0
        var acquired: [Int] = []
        var released: [Int] = []
        var propertyReads: [String] = []

        init(bot: Bool = false, speed: UInt64 = 5, rate: UInt64 = 10_000_000_000) {
            classes = ["IOMedia", "IOBlockStorageDriver", "IOBlockStorageServices", "IOSCSIPeripheralDeviceType00"]
            if bot {
                classes += ["IOSCSILogicalUnitNub", "IOUSBMassStorageDriver", "IOUSBMassStorageDriverNub",
                            "IOUSBMassStorageInterfaceNub"]
            } else {
                classes += ["IOSCSIHierarchicalLogicalUnit", "IOSCSITargetDevice", "IOUSBMassStorageUASDriver",
                            "IOUSBMassStorageDriverNub", "com_apple_driver_AppleUSBMassStorageInterfaceNub"]
            }
            let host = classes.count
            classes += ["IOUSBHostInterface", "IOUSBHostDevice", "AppleUSB30XHCIARMPort", "AppleT8122USBXHCI"]
            properties = [
                0: ["BSD Name": "disk4", "Whole": true],
                host - 1: ["bInterfaceProtocol": 80],
                host: ["bInterfaceClass": 8, "bInterfaceSubClass": 6, "bInterfaceProtocol": bot ? 80 : 98, "USBSpeed": speed],
                host + 1: ["USBSpeed": speed, "UsbLinkSpeed": rate, "Device Speed": 4, "bcdUSB": 800],
                host + 2: ["USBSpeed": speed, "UsbLinkSpeed": rate],
            ]
        }

        func matchingMedia(named name: String) -> Int? {
            mediaLookups += 1
            guard hasMedia, name == "disk4" else { return nil }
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

    private func identity() throws -> Reader.Identity {
        let fields: [String: Any] = [
            "DeviceIdentifier": "disk4", "ParentWholeDisk": "disk4", "WholeDisk": true, "Internal": false,
            "VirtualOrPhysical": "Physical", "BusProtocol": "USB", "SMARTStatus": "Not Supported",
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
        return try #require(Reader.decodeIdentity(plist: plist, device: Self.device, location: .external))
    }

    private func read(_ registry: Registry, changeMedia: Bool = false) throws -> Reader.Reading? {
        let identity = try identity()
        let initial = try #require(Reader.initialExternalMedia(device: Self.device, registry: registry))
        if changeMedia { registry.mediaID += 1 }
        return Reader.externalReading(identity: identity, initial: initial, health: nil, registry: registry)
    }

    private func expectTrace(_ registry: Registry, through lastEntry: Int, parentCount: Int? = nil, reads: [String]) {
        #expect(registry.mediaLookups == 2)
        #expect(registry.parentCalls == Array(0..<(parentCount ?? lastEntry)))
        #expect(registry.portLookups == 0)
        #expect(registry.propertyReads == Self.identityReads + reads)
        #expect(registry.acquired == [0] + Array(0...lastEntry))
        #expect(registry.released.sorted() == registry.acquired.sorted())
    }

    private func hostReads(_ host: Int) -> [String] {
        ["\(host):bInterfaceClass", "\(host):bInterfaceProtocol", "\(host):USBSpeed"]
    }

    private func directReads(host: Int) -> [String] {
        hostReads(host) + ["\(host + 1):USBSpeed", "\(host + 1):UsbLinkSpeed"]
    }

    private func expectUSB(_ reading: Reader.Reading, rate: UInt64? = nil) {
        #expect(reading.bus == .usb && reading.route == nil)
        #expect(reading.connection == StorageConnectionInfo(location: .external, transport: .usb,
                                                            negotiatedBitsPerSecond: rate, storageProtocol: nil))
    }

    @Test func exactPathsReadOnlyTheDirectEvidenceRegardlessOfSpeed() throws {
        let samples: [(bot: Bool, host: Int, hostProtocol: UInt64, speed: UInt64, rate: UInt64)] = [
            (false, 9, 98, 5, 10_000_000_000), (false, 9, 98, 6, 20_000_000_000), (true, 8, 80, 5, 10_000_000_000),
        ]
        for sample in samples {
            let registry = Registry(bot: sample.bot, speed: sample.speed, rate: sample.rate)
            let reading = try #require(try read(registry))
            expectUSB(reading, rate: sample.rate)
            #expect(reading.usbLink == Reader.USBLink(interfaceClass: 8, interfaceProtocol: sample.hostProtocol,
                                                     interfaceSpeed: sample.speed, deviceSpeed: sample.speed, linkSpeed: sample.rate))
            expectTrace(registry, through: sample.host + 1, reads: directReads(host: sample.host))
        }
    }

    @Test func hostProtocolMustMatchTheCommittedPath() throws {
        let cases: [(bot: Bool, host: Int, hostProtocol: UInt64?)] = [(false, 9, 80), (true, 8, 98), (false, 9, nil)]
        for sample in cases {
            let registry = Registry(bot: sample.bot)
            registry.properties[sample.host]?["bInterfaceProtocol"] = sample.hostProtocol
            let reading = try #require(try read(registry))
            expectUSB(reading)
            #expect(reading.usbLink == nil)
            expectTrace(registry, through: sample.host + 1, reads: directReads(host: sample.host))
        }
    }

    @Test func hybridAndIncompletePathsStopAtTheFirstMismatch() throws {
        let hybridUAS = Registry()
        hybridUAS.classes[8] = "IOUSBMassStorageInterfaceNub"
        let hybridBOT = Registry(bot: true)
        hybridBOT.classes[5] = "IOSCSITargetDevice"
        let skippedTarget = Registry()
        skippedTarget.classes.remove(at: 5)
        let missingDevice = Registry()
        missingDevice.classes.removeSubrange(10...)
        let hub = Registry()
        hub.classes[10] = "IOUSBHostHubDevice"

        let cases: [(Registry, Int, Int, [String])] = [
            (hybridUAS, 8, 8, []), (hybridBOT, 5, 5, []), (skippedTarget, 5, 5, []),
            (missingDevice, 9, 10, hostReads(9)), (hub, 10, 10, hostReads(9)),
        ]
        for (registry, lastEntry, parentCount, reads) in cases {
            let reading = try #require(try read(registry))
            expectUSB(reading)
            #expect(reading.usbLink == nil)
            expectTrace(registry, through: lastEntry, parentCount: parentCount, reads: reads)
        }
    }

    @Test func deviceMustCorroborateHostSpeedWithoutUpstreamEvidence() throws {
        let wrongCode = Registry()
        wrongCode.properties[10]?["USBSpeed"] = 4
        let wrongRate = Registry()
        wrongRate.properties[10]?["UsbLinkSpeed"] = 9_999_999_999 as UInt64
        let upstreamOnly = Registry()
        upstreamOnly.properties[10] = ["Device Speed": 4, "bcdUSB": 800]
        for registry in [wrongCode, wrongRate, upstreamOnly] {
            let reading = try #require(try read(registry))
            expectUSB(reading)
            expectTrace(registry, through: 10, reads: directReads(host: 9))
        }
    }

    @Test func aReusedBSDNameWithChangedMediaIdentityProducesNoReading() throws {
        let registry = Registry()
        #expect(try read(registry, changeMedia: true) == nil)
        expectTrace(registry, through: 0, reads: [])
    }

    @Test func emptyEnclosureWithoutWholeMediaProducesNoReading() throws {
        let registry = Registry()
        registry.hasMedia = false
        let identity = try identity()
        let initial = Reader.initialExternalMedia(device: Self.device, registry: registry)
        #expect(initial == nil)
        #expect(Reader.externalReading(identity: identity, initial: initial, health: nil, registry: registry) == nil)
        #expect(registry.mediaLookups == 1)
        #expect(registry.parentCalls.isEmpty)
        #expect(registry.portLookups == 0)
        #expect(registry.propertyReads.isEmpty)
        #expect(registry.acquired.isEmpty)
        #expect(registry.released.isEmpty)
    }
}
