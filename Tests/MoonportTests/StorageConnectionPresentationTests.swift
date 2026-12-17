import Testing
@testable import Moonport

extension SerialTests {
    @MainActor struct StorageConnectionPresentationTests {
        private typealias Connection = StorageConnectionInfo

        private func external(_ transport: Connection.Transport?, _ rate: UInt64? = nil,
                              protocol storageProtocol: Connection.StorageProtocol? = .nvme) -> Connection {
            Connection(location: .external, transport: transport, negotiatedBitsPerSecond: rate, storageProtocol: storageProtocol)
        }

        private func internalLink(_ transport: Connection.Transport? = .appleFabric,
                                  protocol storageProtocol: Connection.StorageProtocol? = .nvme,
                                  rate: UInt64? = nil) -> Connection {
            Connection(location: .internal, transport: transport, negotiatedBitsPerSecond: rate, storageProtocol: storageProtocol)
        }

        @Test func subtitlesFollowTheCurrentLanguageAndValidatedTransport() {
            let saved = L10nStore.shared.language
            defer { L10nStore.shared.language = saved }

            func drive(_ connection: Connection?, isInternal: Bool = false, hasHealth: Bool = true) -> StorageDrive {
                let disk = SmartDisk(device: isInternal ? "internal" : "/dev/disk4", title: nil,
                                     status: hasHealth ? .ok : .noAccess, health: hasHealth ? SmartHealth() : nil,
                                     connection: connection)
                return StorageDrive(disk, smartctlPresent: true)
            }

            var cases: [(StorageDrive, String, String)] = [
                (drive(internalLink(rate: 40_000_000_000), isInternal: true),
                 "Internal · NVMe · Apple Fabric · Link —", "Внутренний · NVMe · Apple Fabric · Соединение —"),
                (drive(internalLink(nil), isInternal: true),
                 "Internal · NVMe · Link —", "Внутренний · NVMe · Соединение —"),
                (drive(internalLink(protocol: nil), isInternal: true, hasHealth: false),
                 "Internal · Apple Fabric · Link —", "Внутренний · Apple Fabric · Соединение —"),
                (drive(internalLink(nil, protocol: nil), isInternal: true),
                 "Internal · — · Link —", "Внутренний · — · Соединение —"),
                (drive(internalLink(.usb4, protocol: nil, rate: 40_000_000_000), isInternal: true),
                 "Internal · — · Link —", "Внутренний · — · Соединение —"),
                (drive(internalLink(.usb, rate: 480_000_000), isInternal: true),
                 "Internal · NVMe · Link —", "Внутренний · NVMe · Соединение —"),
                (drive(external(.usb, 5_000_000_000), isInternal: true),
                 "Internal · NVMe · Link —", "Внутренний · NVMe · Соединение —"),
                (drive(internalLink()), "External · — · Link —", "Внешний · — · Соединение —"),
                (drive(nil), "External · — · Link —", "Внешний · — · Соединение —"),
                (drive(external(nil, 40_000_000_000)), "External · — · Link —", "Внешний · — · Соединение —"),
                (drive(external(.appleFabric, 480_000_000)), "External · — · Link —", "Внешний · — · Соединение —"),
                (drive(external(.usb4, 40_000_000_000)),
                 "External · USB4 · Link 40 Gbit/s", "Внешний · USB4 · Соединение 40 Гбит/с"),
                (drive(external(.usb4, 40_000_000_000, protocol: nil), hasHealth: false),
                 "External · USB4 · Link 40 Gbit/s", "Внешний · USB4 · Соединение 40 Гбит/с"),
                (drive(external(.usb, 5_000_000_000, protocol: nil), hasHealth: false),
                 "External · USB · Link 5 Gbit/s", "Внешний · USB · Соединение 5 Гбит/с"),
                (drive(external(.usb, 480_000_000, protocol: nil), hasHealth: false),
                 "External · USB · Link 480 Mbit/s", "Внешний · USB · Соединение 480 Мбит/с"),
            ]
            let unknownUSB4Rates: [UInt64?] = [nil, 0, 39_999_999_999, 5_000_000_000, 480_000_000]
            for rate in unknownUSB4Rates {
                cases.append((drive(external(.usb4, rate)), "External · USB4 · Link —", "Внешний · USB4 · Соединение —"))
            }
            let unknownUSBRates: [UInt64?] = [nil, 0, 40_000_000_000, 9_999_999_999, 479_999_999]
            for rate in unknownUSBRates {
                cases.append((drive(external(.usb, rate, protocol: nil), hasHealth: false),
                              "External · USB · Link —", "Внешний · USB · Соединение —"))
            }
            for language in [AppLanguage.en, .ru] {
                L10nStore.shared.language = language
                for (drive, english, russian) in cases {
                    #expect(drive.subtitle == (language == .en ? english : russian))
                }
            }
        }

        @Test func connectionChangesUpdateTheSameSelectedDrive() throws {
            let saved = L10nStore.shared.language
            defer { L10nStore.shared.language = saved }
            let disks = try #require(VisualFixture.storageDrives("smart-many-open"))
            try #require(disks.count == 8)
            let full = try #require(disks[1].connection)
            let steps: [(Connection?, String, String)] = [
                (full, "External · USB4 · Link 40 Gbit/s", "Внешний · USB4 · Соединение 40 Гбит/с"),
                (external(.usb4), "External · USB4 · Link —", "Внешний · USB4 · Соединение —"),
                (nil, "External · — · Link —", "Внешний · — · Соединение —"),
                (full, "External · USB4 · Link 40 Gbit/s", "Внешний · USB4 · Соединение 40 Гбит/с"),
                (external(.usb, 480_000_000), "External · USB · Link 480 Mbit/s", "Внешний · USB · Соединение 480 Мбит/с"),
                (external(.usb, 5_000_000_000), "External · USB · Link 5 Gbit/s", "Внешний · USB · Соединение 5 Гбит/с"),
            ]
            let inventories = steps.map { step in
                var updated = disks
                updated[1].connection = step.0
                return StorageInventory(updated, smartctlPresent: true)
            }
            let original = inventories[0]
            #expect(original.drives[1].state == .failing)
            let choice = StorageInventory.Selection(id: original.drives[1].id, pickerOpen: true, focusID: original.drives[2].id)
            var selection = choice
            for (index, inventory) in inventories.enumerated() {
                #expect(inventory.drives.map(\.id) == original.drives.map(\.id))
                #expect(inventory.drives[2] == original.drives[2])
                #expect(inventory.drives[1].state == original.drives[1].state)
                #expect(inventory.drives[1].metrics == original.drives[1].metrics)
                if index > 0 { #expect(inventory.drives[1] != inventories[index - 1].drives[1]) }
                selection.reconcile(inventory)
                #expect(selection == choice)
            }
            for language in [AppLanguage.en, .ru] {
                L10nStore.shared.language = language
                for (inventory, step) in zip(inventories, steps) {
                    #expect(inventory.drives[1].subtitle == (language == .en ? step.1 : step.2))
                }
            }
        }

        @Test func onlySpecifiedFixtureDisksCarryConnectionEvidence() throws {
            let saved = L10nStore.shared.language
            defer { L10nStore.shared.language = saved }
            let fabric = internalLink()
            let usb4 = external(.usb4, 40_000_000_000)
            let usb4Unknown = external(.usb4)
            let usb5 = external(.usb, 5_000_000_000)
            let cases: [(String, [Connection?])] = [
                ("smart-one", [fabric]),
                ("smart-wear", [fabric, usb4]),
                ("smart-four", [fabric, usb4, usb4Unknown, usb5]),
                ("smart-many-open", [fabric, usb4, usb4Unknown, external(.usb, 480_000_000, protocol: nil),
                                     usb5, external(.usb), nil, nil]),
                ("smart-unavailable", [nil, nil]),
            ]
            for (state, expected) in cases {
                let disks = try #require(VisualFixture.storageDrives(state))
                #expect(disks.map(\.connection) == expected)
            }
            let disks = try #require(VisualFixture.storageDrives("smart-unavailable"))
            let fallback = StorageInventory(disks, smartctlPresent: true).drives
            L10nStore.shared.language = .en
            #expect(fallback.map(\.subtitle) == ["Internal · NVMe · Link —", "External · — · Link —"])
            L10nStore.shared.language = .ru
            #expect(fallback.map(\.subtitle) == ["Внутренний · NVMe · Соединение —", "Внешний · — · Соединение —"])
        }
    }
}
