import Foundation
import IOKit

/// Synchronous IOService-plane access. Each matching service or parent returned is owned by the caller.
protocol StorageConnectionRegistry {
    associatedtype Entry
    func matchingMedia(named name: String) -> Entry?
    func matchingPort(id: UInt64) -> Entry?
    func parent(of entry: Entry) -> Entry?
    func release(_ entry: Entry)
    func registryID(of entry: Entry) -> UInt64?
    func className(of entry: Entry) -> String?
    func property(_ name: String, of entry: Entry) -> Any?
}

enum StorageConnectionReader {
    enum Bus: String, Sendable {
        case appleFabric = "Apple Fabric"
        case pciExpress = "PCI-Express"
        case usb = "USB"
        case unknown
    }

    struct Identity {
        let name: String
        let location: StorageConnectionInfo.Location
        let bus: Bus
    }

    struct MediaIdentity: Equatable {
        fileprivate let name: String
        fileprivate let registryID: UInt64
    }

    struct Link: Equatable, Sendable {
        let speed: UInt64?
        let width: UInt64?
        let bandwidth: UInt64?
    }

    struct Route: Equatable, Sendable {
        let deviceDepth: UInt64
        let hostDepth: UInt64
        let deviceLink: Link
        let hostLink: Link

        var negotiatedBitsPerSecond: UInt64? {
            let observed = Link(speed: 4, width: 2, bandwidth: 400)
            return deviceLink == observed && hostLink == observed ? 40_000_000_000 : nil
        }
    }

    // D8: tIOUSBHostConnectionSpeed in IOUSBHostFamilyDefinitions.h.
    enum USBSpeed: UInt64, CaseIterable, Sendable {
        case full = 1
        case low = 2
        case high = 3
        case superSpeed = 4
        case superPlus = 5
        case superPlusBy2 = 6

        var bitsPerSecond: UInt64 {
            switch self {
            case .full: 12_000_000
            case .low: 1_500_000
            case .high: 480_000_000
            case .superSpeed: 5_000_000_000
            case .superPlus: 10_000_000_000
            case .superPlusBy2: 20_000_000_000
            }
        }

        init?(bitsPerSecond: UInt64) {
            guard let speed = Self.allCases.first(where: { $0.bitsPerSecond == bitsPerSecond }) else { return nil }
            self = speed
        }
    }

    struct USBLink: Equatable, Sendable {
        let interfaceClass: UInt64?
        let interfaceProtocol: UInt64?
        let interfaceSpeed: UInt64?
        let deviceSpeed: UInt64?
        let linkSpeed: UInt64?

        var negotiatedBitsPerSecond: UInt64? {
            guard interfaceClass == 8, interfaceProtocol == 80 || interfaceProtocol == 98,
                  let interface = interfaceSpeed.flatMap(USBSpeed.init(rawValue:)),
                  let device = deviceSpeed.flatMap(USBSpeed.init(rawValue:)), interface == device,
                  linkSpeed == interface.bitsPerSecond else { return nil }
            return interface.bitsPerSecond
        }
    }

    /// Nonidentifying inputs and result from this collection, for the opt-in live canary.
    struct Reading: Sendable {
        let bus: Bus
        let route: Route?
        let usbLink: USBLink?
        let connection: StorageConnectionInfo
    }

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
    private static let usbBOTSuffix = [
        "IOSCSILogicalUnitNub", "IOUSBMassStorageDriver", "IOUSBMassStorageDriverNub",
        "IOUSBMassStorageInterfaceNub", "IOUSBHostInterface", "IOUSBHostDevice",
    ]
    private static let usbUASSuffix = [
        "IOSCSIHierarchicalLogicalUnit", "IOSCSITargetDevice", "IOUSBMassStorageUASDriver",
        "IOUSBMassStorageDriverNub", "com_apple_driver_AppleUSBMassStorageInterfaceNub",
        "IOUSBHostInterface", "IOUSBHostDevice",
    ]

    static func decodeIdentity(plist: Data, device: String, location: StorageConnectionInfo.Location) -> Identity? {
        let name: String
        switch location {
        case .internal:
            guard device == "disk0" else { return nil }
            name = device
        case .external:
            guard let bare = externalName(device) else { return nil }
            name = bare
        }
        guard let fields = (try? PropertyListSerialization.propertyList(from: plist, format: nil)) as? [String: Any],
              fields["DeviceIdentifier"] as? String == name,
              fields["ParentWholeDisk"] as? String == name,
              boolean(fields["WholeDisk"]) == true,
              boolean(fields["Internal"]) == (location == .internal) else { return nil }
        let bus = (fields["BusProtocol"] as? String).flatMap(Bus.init(rawValue:)) ?? .unknown
        let physical = fields["VirtualOrPhysical"] as? String
        guard physical == "Physical" || (location == .internal && bus == .appleFabric && physical == "Unknown")
        else { return nil }
        return Identity(name: name, location: location, bus: bus)
    }

    static func initialExternalMedia(device: String) -> MediaIdentity? {
        initialExternalMedia(device: device, registry: LiveRegistry())
    }

    static func initialExternalMedia<R: StorageConnectionRegistry>(device: String, registry: R) -> MediaIdentity? {
        guard let name = externalName(device), !Task.isCancelled,
              let media = registry.matchingMedia(named: name) else { return nil }
        defer { registry.release(media) }
        return mediaIdentity(media, name: name, registry: registry)
    }

    static func internalReading(identity: Identity, health: SmartHealth?) -> Reading {
        reading(identity: identity, route: nil, health: health)
    }

    static func externalReading(identity: Identity, initial: MediaIdentity?, health: SmartHealth?) -> Reading? {
        externalReading(identity: identity, initial: initial, health: health, registry: LiveRegistry())
    }

    static func externalReading<R: StorageConnectionRegistry>(identity: Identity, initial: MediaIdentity?,
                                                               health: SmartHealth?, registry: R) -> Reading? {
        guard identity.location == .external, let initial, initial.name == identity.name, !Task.isCancelled,
              let media = registry.matchingMedia(named: identity.name) else { return nil }
        defer { registry.release(media) }
        guard mediaIdentity(media, name: identity.name, registry: registry) == initial else { return nil }
        let route = identity.bus == .pciExpress ? resolveDirectRoute(media: media, registry: registry) : nil
        let usbLink = identity.bus == .usb ? resolveUSBLink(media: media, registry: registry) : nil
        guard !Task.isCancelled else { return nil }
        return reading(identity: identity, route: route, usbLink: usbLink, health: health)
    }

    private static func reading(identity: Identity, route: Route?, usbLink: USBLink? = nil, health: SmartHealth?) -> Reading {
        let transport: StorageConnectionInfo.Transport?
        if identity.location == .internal && identity.bus == .appleFabric { transport = .appleFabric }
        else if route != nil { transport = .usb4 }
        else if identity.location == .external && identity.bus == .usb { transport = .usb }
        else { transport = nil }
        let connection = StorageConnectionInfo(location: identity.location, transport: transport,
                                               negotiatedBitsPerSecond: route?.negotiatedBitsPerSecond ?? usbLink?.negotiatedBitsPerSecond,
                                               storageProtocol: health.map { _ in .nvme })
        return Reading(bus: identity.bus, route: route, usbLink: usbLink, connection: connection)
    }

    private static func externalName(_ device: String) -> String? {
        guard device.hasPrefix("/dev/disk") else { return nil }
        let digits = device.utf8.dropFirst("/dev/disk".utf8.count)
        guard !digits.isEmpty, digits.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return String(device.dropFirst("/dev/".count))
    }

    private static func mediaIdentity<R: StorageConnectionRegistry>(_ media: R.Entry, name: String,
                                                                     registry: R) -> MediaIdentity? {
        guard !Task.isCancelled, registry.className(of: media) == "IOMedia",
              registry.property("BSD Name", of: media) as? String == name,
              boolean(registry.property("Whole", of: media)) == true,
              let id = registry.registryID(of: media), id > 0 else { return nil }
        return MediaIdentity(name: name, registryID: id)
    }

    static func resolveDirectRoute<R: StorageConnectionRegistry>(media: R.Entry, registry: R) -> Route? {
        var entryID: UInt64?
        guard walk(from: media, path: mediaPath, registry: registry, visit: { index, entry in
            let observedID = registry.property("Thunderbolt Entry ID", of: entry)
            if index == mediaPath.count - 1 {
                entryID = unsignedInteger(observedID)
                return entryID.map { $0 > 0 } == true
            }
            guard observedID == nil else { return false }
            if index == 4 || index == 6 { return boolean(registry.property("IOPCITunnelled", of: entry)) == true }
            return true
        }), let entryID, !Task.isCancelled, let port = registry.matchingPort(id: entryID) else { return nil }
        defer { registry.release(port) }

        var deviceDepth: UInt64?, hostDepth: UInt64?
        var deviceLink: Link?, hostLink: Link?
        guard walk(from: port, path: portPath, registry: registry, visit: { index, entry in
            switch index {
            case 1:
                deviceDepth = unsignedInteger(registry.property("Depth", of: entry))
                return deviceDepth == 1
            case 2: deviceLink = currentLink(entry, registry: registry)
            case 3: hostLink = currentLink(entry, registry: registry)
            case 4:
                hostDepth = unsignedInteger(registry.property("Depth", of: entry))
                return hostDepth == 0
            default: break
            }
            return true
        }), let deviceDepth, let hostDepth, let deviceLink, let hostLink else { return nil }
        return Route(deviceDepth: deviceDepth, hostDepth: hostDepth, deviceLink: deviceLink, hostLink: hostLink)
    }

    private static func resolveUSBLink<R: StorageConnectionRegistry>(media: R.Entry, registry: R) -> USBLink? {
        var path: (suffix: [String], hostProtocol: UInt64)?
        var interfaceClass: UInt64?, interfaceProtocol: UInt64?, interfaceSpeed: UInt64?
        var deviceSpeed: UInt64?, linkSpeed: UInt64?
        guard walk(from: media, count: usbPath.count + usbUASSuffix.count, registry: registry, visit: { index, entry in
            let className = registry.className(of: entry)
            if index < usbPath.count {
                return className == usbPath[index] ? .advance : .reject
            }
            let suffixIndex = index - usbPath.count
            if suffixIndex == 0 {
                if className == usbBOTSuffix[0] { path = (usbBOTSuffix, 80) }
                else if className == usbUASSuffix[0] { path = (usbUASSuffix, 98) }
            }
            guard let path, className == path.suffix[suffixIndex] else { return .reject }
            switch className {
            case "IOUSBHostInterface":
                interfaceClass = unsignedInteger(registry.property("bInterfaceClass", of: entry))
                interfaceProtocol = unsignedInteger(registry.property("bInterfaceProtocol", of: entry))
                interfaceSpeed = unsignedInteger(registry.property("USBSpeed", of: entry))
            case "IOUSBHostDevice":
                deviceSpeed = unsignedInteger(registry.property("USBSpeed", of: entry))
                linkSpeed = unsignedInteger(registry.property("UsbLinkSpeed", of: entry))
                return .finish
            default: break
            }
            return .advance
        }), let path, interfaceProtocol == path.hostProtocol else { return nil }
        return USBLink(interfaceClass: interfaceClass, interfaceProtocol: interfaceProtocol, interfaceSpeed: interfaceSpeed,
                       deviceSpeed: deviceSpeed, linkSpeed: linkSpeed)
    }

    private static func walk<R: StorageConnectionRegistry>(from root: R.Entry, path: [String], registry: R,
                                                            visit: (Int, R.Entry) -> Bool) -> Bool {
        walk(from: root, count: path.count, registry: registry) { index, entry in
            guard registry.className(of: entry) == path[index], visit(index, entry) else { return .reject }
            return index == path.count - 1 ? .finish : .advance
        }
    }

    private enum WalkDecision { case advance, finish, reject }

    /// The caller owns the root. Only ask for a parent after the current entry has matched.
    private static func walk<R: StorageConnectionRegistry>(from root: R.Entry, count: Int, registry: R,
                                                            visit: (Int, R.Entry) -> WalkDecision) -> Bool {
        var parent: R.Entry?
        defer { if let parent { registry.release(parent) } }
        for index in 0..<count {
            let entry = parent ?? root
            guard !Task.isCancelled else { return false }
            switch visit(index, entry) {
            case .finish: return true
            case .reject: return false
            case .advance:
                guard index + 1 < count, !Task.isCancelled, let next = registry.parent(of: entry) else { return false }
                if let parent { registry.release(parent) }
                parent = next
            }
        }
        return true
    }

    private static func currentLink<R: StorageConnectionRegistry>(_ entry: R.Entry, registry: R) -> Link {
        Link(speed: unsignedInteger(registry.property("Current Link Speed", of: entry)),
             width: unsignedInteger(registry.property("Current Link Width", of: entry)),
             bandwidth: unsignedInteger(registry.property("Link Bandwidth", of: entry)))
    }

    private static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func unsignedInteger(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID(),
              !CFNumberIsFloatType(number as CFNumber) else { return nil }
        return UInt64(number.stringValue)
    }

    private struct LiveRegistry: StorageConnectionRegistry {
        func matchingMedia(named name: String) -> io_registry_entry_t? {
            let media = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, name))
            return media == 0 ? nil : media
        }

        func matchingPort(id: UInt64) -> io_registry_entry_t? {
            let port = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(id))
            return port == 0 ? nil : port
        }

        func parent(of entry: io_registry_entry_t) -> io_registry_entry_t? {
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
            return parent
        }

        func release(_ entry: io_registry_entry_t) { IOObjectRelease(entry) }

        func registryID(of entry: io_registry_entry_t) -> UInt64? {
            var id: UInt64 = 0
            return IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS ? id : nil
        }

        func className(of entry: io_registry_entry_t) -> String? {
            IOObjectCopyClass(entry)?.takeRetainedValue() as String?
        }

        func property(_ name: String, of entry: io_registry_entry_t) -> Any? {
            IORegistryEntryCreateCFProperty(entry, name as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
    }
}
