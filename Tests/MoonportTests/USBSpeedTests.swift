import Testing
@testable import Moonport

extension SerialTests {
    @MainActor struct USBSpeedTests {
        private typealias USBLink = StorageConnectionReader.USBLink

        private struct Speed {
            let code: UInt64
            let rate: UInt64
            let english: String
            let russian: String
        }

        private struct SubtitleCase {
            let drive: StorageDrive
            let english: String
            let russian: String
            let context: String
        }

        // Independent oracle for the six SDK codes and the two localized labels.
        private let speeds = [
            Speed(code: 1, rate: 12_000_000, english: "Link 12 Mbit/s", russian: "Соединение 12 Мбит/с"),
            Speed(code: 2, rate: 1_500_000, english: "Link 1.5 Mbit/s", russian: "Соединение 1,5 Мбит/с"),
            Speed(code: 3, rate: 480_000_000, english: "Link 480 Mbit/s", russian: "Соединение 480 Мбит/с"),
            Speed(code: 4, rate: 5_000_000_000, english: "Link 5 Gbit/s", russian: "Соединение 5 Гбит/с"),
            Speed(code: 5, rate: 10_000_000_000, english: "Link 10 Gbit/s", russian: "Соединение 10 Гбит/с"),
            Speed(code: 6, rate: 20_000_000_000, english: "Link 20 Gbit/s", russian: "Соединение 20 Гбит/с"),
        ]
        private let protocols: [UInt64] = [80, 98]

        private var rawRates: [UInt64?] {
            let rates = speeds.map(\.rate)
            let neighboringRates = rates.flatMap { [$0 - 1, $0 + 1] }
            return [nil, 0] + (rates + neighboringRates).map { Optional($0) } + [40_000_000_000, UInt64.max]
        }

        private func drive(transport: StorageConnectionInfo.Transport, rate: UInt64?) -> StorageDrive {
            let connection = StorageConnectionInfo(location: .external, transport: transport,
                                                   negotiatedBitsPerSecond: rate, storageProtocol: nil)
            let disk = SmartDisk(device: "/dev/disk4", title: nil, status: .noAccess, health: nil, connection: connection)
            return StorageDrive(disk, smartctlPresent: true)
        }

        private func usbSubtitle(rate: UInt64?, expected: Speed?, context: String) -> SubtitleCase {
            SubtitleCase(drive: drive(transport: .usb, rate: rate),
                         english: "External · USB · \(expected?.english ?? "Link —")",
                         russian: "Внешний · USB · \(expected?.russian ?? "Соединение —")",
                         context: context)
        }

        private func expectSubtitles(_ cases: [SubtitleCase]) {
            let saved = L10nStore.shared.language
            defer { L10nStore.shared.language = saved }
            for language in [AppLanguage.en, .ru] {
                L10nStore.shared.language = language
                for test in cases {
                    #expect(test.drive.subtitle == (language == .en ? test.english : test.russian),
                            "\(language) \(test.context)")
                }
            }
        }

        @Test func speedTriplesAgreeForEachMassStorageProtocol() {
            let codes: [UInt64?] = [nil] + (0...8).map { UInt64($0) } + [UInt64.max]
            let rates = rawRates
            var subtitles: [SubtitleCase] = []
            for hostProtocol in protocols {
                var positives = 0
                var count = 0
                for interface in codes {
                    for device in codes {
                        for rate in rates {
                            let expected = speeds.first { $0.code == interface && $0.code == device && $0.rate == rate }
                            let actual = USBLink(interfaceClass: 8, interfaceProtocol: hostProtocol, interfaceSpeed: interface,
                                                 deviceSpeed: device, linkSpeed: rate).negotiatedBitsPerSecond
                            let context = "protocol=\(hostProtocol) interface=\(String(describing: interface)) "
                                + "device=\(String(describing: device)) rate=\(String(describing: rate))"
                            #expect(actual == expected?.rate, "\(context)")
                            if actual != nil { positives += 1 }
                            count += 1
                            subtitles.append(usbSubtitle(rate: actual, expected: expected, context: context))
                        }
                    }
                }
                #expect(count == 2_662, "protocol=\(hostProtocol)")
                #expect(positives == 6, "protocol=\(hostProtocol)")
            }
            expectSubtitles(subtitles)
        }

        @Test func presentationRequiresAnExactRateForItsOwnTransport() {
            var subtitles: [SubtitleCase] = []
            for rate in rawRates {
                let context = "injected rate=\(String(describing: rate))"
                subtitles.append(usbSubtitle(rate: rate, expected: speeds.first { $0.rate == rate }, context: "USB \(context)"))
                let isUSB4Rate = rate == 40_000_000_000
                subtitles.append(SubtitleCase(drive: drive(transport: .usb4, rate: rate),
                                              english: isUSB4Rate ? "External · USB4 · Link 40 Gbit/s" : "External · USB4 · Link —",
                                              russian: isUSB4Rate ? "Внешний · USB4 · Соединение 40 Гбит/с" : "Внешний · USB4 · Соединение —",
                                              context: "USB4 \(context)"))
            }
            expectSubtitles(subtitles)
        }

        @Test func speedEvidenceAlsoRequiresMassStorageClassAndProtocol() {
            let invalidClasses: [UInt64?] = [nil, 3]
            let invalidProtocols: [UInt64?] = [nil, 81]
            for speed in speeds {
                for hostProtocol in protocols {
                    for interfaceClass in invalidClasses {
                        let link = USBLink(interfaceClass: interfaceClass, interfaceProtocol: hostProtocol,
                                           interfaceSpeed: speed.code, deviceSpeed: speed.code, linkSpeed: speed.rate)
                        #expect(link.negotiatedBitsPerSecond == nil, "\(link)")
                    }
                }
                for hostProtocol in invalidProtocols {
                    let link = USBLink(interfaceClass: 8, interfaceProtocol: hostProtocol,
                                       interfaceSpeed: speed.code, deviceSpeed: speed.code, linkSpeed: speed.rate)
                    #expect(link.negotiatedBitsPerSecond == nil, "\(link)")
                }
            }
        }
    }
}
