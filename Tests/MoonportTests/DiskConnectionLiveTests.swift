import Foundation
import Synchronization
import Testing
@testable import Moonport

extension SerialTests {
    struct DiskConnectionLiveTests {
        private struct Sample: Sendable {
            let reading: StorageConnectionReader.Reading
            let microseconds: UInt64
        }

        private final class Samples: Sendable {
            let values = Mutex<[Sample]>([])
        }

        private func format(_ link: StorageConnectionReader.Link?) -> String {
            guard let link else { return "nil" }
            return "\(link.speed.map(String.init) ?? "nil")/\(link.width.map(String.init) ?? "nil")/\(link.bandwidth.map(String.init) ?? "nil")"
        }

        // MACDASH_LIVE_DIRECT_USB4=1 requires the reference direct device for V2.
        @Test(.enabled(if: ProcessInfo.processInfo.environment["MACDASH_LIVE"] == "1"))
        func liveCanaryDiskConnection() async {
            let samples = Samples()
            let disks = await ReportCollector().collectSmartDisks { reading, microseconds in
                samples.values.withLock { $0.append(Sample(reading: reading, microseconds: microseconds)) }
            }
            let evidence = samples.values.withLock { $0 }
            let connections = disks.compactMap(\.connection)
            #expect(connections == evidence.map(\.reading.connection))
            for sample in evidence {
                let (reading, elapsed) = (sample.reading, sample.microseconds)
                let connection = reading.connection
                let transport = connection.transport.map { String(describing: $0) } ?? "unknown"
                let storageProtocol = connection.storageProtocol.map { String(describing: $0) } ?? "unknown"
                let rate = connection.negotiatedBitsPerSecond.map(String.init) ?? "nil"
                let deviceDepth = (reading.route?.deviceDepth).map(String.init) ?? "nil"
                let hostDepth = (reading.route?.hostDepth).map(String.init) ?? "nil"
                print("liveCanary disk location=\(connection.location) bus=\(reading.bus.rawValue) transport=\(transport) protocol=\(storageProtocol) depths=\(deviceDepth)/\(hostDepth) deviceLink=\(format(reading.route?.deviceLink)) hostLink=\(format(reading.route?.hostLink)) bitsPerSecond=\(rate) registryMicros=\(elapsed)")
            }

            guard ProcessInfo.processInfo.environment["MACDASH_LIVE_DIRECT_USB4"] == "1" else { return }
            let internalFabric = evidence.contains { sample in
                sample.reading.bus == .appleFabric && sample.reading.connection.location == .internal &&
                sample.reading.connection.transport == .appleFabric && sample.reading.connection.negotiatedBitsPerSecond == nil
            }
            #expect(internalFabric, "Expected a verified internal Apple Fabric connection without a negotiated rate")
            let link = StorageConnectionReader.Link(speed: 4, width: 2, bandwidth: 400)
            let directUSB4 = evidence.contains { sample in
                sample.reading.bus == .pciExpress && sample.reading.connection.location == .external &&
                sample.reading.connection.transport == .usb4 && sample.reading.connection.negotiatedBitsPerSecond == 40_000_000_000 &&
                sample.reading.route == StorageConnectionReader.Route(deviceDepth: 1, hostDepth: 0, deviceLink: link, hostLink: link)
            }
            #expect(directUSB4, "Expected the direct USB4 device and both current 4/2/400 endpoint readings")
        }
    }
}
