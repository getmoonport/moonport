import AppKit
import CoreGraphics
import Testing

extension SerialTests {
    @Suite
    struct SnapshotD2Tests {
        private static let occurrence = "11111111-1111-4111-8111-111111111111"
        private static let name = "Moonport-D2-\(occurrence)"
        private static let pid = 100

        @Test @MainActor
        func typedProcessInputs() throws {
            let model = NSObject()
            for mode in ["light", "dark"] {
                for card in SnapshotProcessCards.Card.allCases {
                    let item = SnapshotFamilyPlan.Item(ordinal: 1, occurrence: Self.occurrence,
                                                       theme: mode, state: card.name(in: mode))
                    let input = SnapshotD2.Input(item: item)
                    try input.prepared(card: card, mode: mode, model: model)
                    input.building(card: card, mode: mode, model: model)
                    let validated = try input.fact()
                    let fact = try #require(validated)
                    #expect(fact["card"] as? String == (card == .cpu ? "cpu" : "memory"))
                    #expect(fact["mode"] as? String == mode)
                    #expect(fact["builds"] as? Int == 1)
                    #expect(fact["sameModel"] as? Bool == true)
                }
            }
        }

        @Test @MainActor
        func wrongCardAndPreparedModelFail() throws {
            let item = SnapshotFamilyPlan.Item(ordinal: 1, occurrence: Self.occurrence,
                                               theme: "light", state: "content-processes-cpu-light")
            let model = NSObject()
            let input = SnapshotD2.Input(item: item)
            #expect(throws: BatteryWorkerError.self) {
                try input.prepared(card: .memory, mode: "light", model: model)
            }
            try input.prepared(card: .cpu, mode: "light", model: model)
            input.building(card: .cpu, mode: "light", model: NSObject())
            #expect(throws: BatteryWorkerError.self) { try input.fact() }
        }

        private func window(_ name: String, _ id: Int) -> SnapshotD2.Object {
            [kCGWindowName as String: name, kCGWindowNumber as String: id, kCGWindowOwnerPID as String: Self.pid,
             kCGWindowBounds as String: ["Width": 589, "Height": 419]]
        }

        @Test
        func verifiedPairUsesDistinctRequests() throws {
            let records = [window(Self.name, 42), window("sibling", 43)]
            let target = try SnapshotD2.target(in: records, name: Self.name, pid: Self.pid, selectedID: 42)
            let bytes = Data([1, 2])
            var pair = SnapshotD2.Pair()
            for index in 1...2 {
                let request = try pair.begin(before: target, path: "/sample-\(index)")
                #expect(request.index == index)
                try pair.end(request, after: target, bytes: bytes)
            }
            let reads = try pair.finish()
            #expect(reads.compactMap { $0["path"] as? String } == ["/sample-1", "/sample-2"])
            #expect(reads.compactMap { $0["selectedID"] as? Int } == [42, 42])
            #expect(reads.compactMap { $0["sha256"] as? String } == [batteryWorkerSHA(bytes), batteryWorkerSHA(bytes)])
        }

        @Test
        func missingTargetAndSiblingFailOnTheSecondRead() throws {
            let records = [window(Self.name, 42), window("sibling", 43)]
            let target = try SnapshotD2.target(in: records, name: Self.name, pid: Self.pid, selectedID: 42)
            let bytes = Data([1, 2])
            var pair = SnapshotD2.Pair()
            let first = try pair.begin(before: target, path: "/sample-1")
            try pair.end(first, after: target, bytes: bytes)
            #expect(throws: BatteryWorkerError.self) {
                try SnapshotD2.target(in: [records[1]], name: Self.name, pid: Self.pid, selectedID: 42)
            }
            #expect(throws: BatteryWorkerError.self) {
                try SnapshotD2.target(in: records, name: Self.name, pid: Self.pid, selectedID: 43)
            }
            let second = try pair.begin(before: target, path: "/sample-2")
            let sibling = SnapshotD2.Window(name: "sibling", pid: Self.pid, windowID: 43)
            #expect(throws: BatteryWorkerError.self) { try pair.end(second, after: sibling, bytes: bytes) }
            #expect(throws: BatteryWorkerError.self) { try pair.finish() }
        }
    }
}
