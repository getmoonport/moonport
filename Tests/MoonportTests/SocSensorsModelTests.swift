// Tests/MoonportTests/SocSensorsModelTests.swift
// SENSORS-CARD-DESIGN Stage 1: the Sensors card's display model (cells, rows, fraction, hues) and its strings.
// Serial: it switches the UI language.
import Foundation
import Testing
@testable import Moonport

private let allReadings = [SensorReading(kind: .eCores, celsius: 47), SensorReading(kind: .pCores, celsius: 58),
                           SensorReading(kind: .gpu, celsius: 46), SensorReading(kind: .battery, celsius: 31),
                           SensorReading(kind: .wireless, celsius: 39), SensorReading(kind: .ssd, celsius: 37),
                           SensorReading(kind: .charger, celsius: 39)]

extension SerialTests {
    @MainActor
    struct SocSensorsModelTests {
        init() { L10nStore.shared.language = .en }

        @Test func chipRowIsPerformanceEfficiencyGPU() {
            let rows = SocSensorsModel.cardRows(allReadings)
            #expect(rows.chip.map(\.name) == ["Performance cores", "Efficiency cores", "GPU"])
            #expect(rows.chip.map(\.figure) == ["58", "47", "46"])
            #expect(rows.chip.allSatisfy { $0.hasValue })
            #expect(rows.other.map(\.name) == ["Battery", "Wi-Fi and Bluetooth", "SSD", "Charger"])
            #expect(rows.other.map(\.figure) == ["31", "39", "37", "39"])
            #expect(rows.chipColumns == 3)
            #expect(SocSensorsModel.otherColumns == 4)
        }

        @Test func orderDoesNotDependOnInputOrder() {
            #expect(SocSensorsModel.cardRows(allReadings.reversed()) == SocSensorsModel.cardRows(allReadings))
        }

        @Test func primaryGPUUsesTheSoCNameInBothLanguages() {
            let previous = L10nStore.shared.language
            defer { L10nStore.shared.language = previous }
            for language in AppLanguage.allCases {
                L10nStore.shared.language = language
                #expect(SocSensorsModel.presentationName(.gpu) == "GPU")
                #expect(SocSensorsModel.name(.gpu) == (language == .en ? "GPU" : "Графика"))
                #expect(SocSensorsModel.presentationName(.cpu) == language.strings.socSensorCombined)
            }
        }

        @Test func presentationRequiresVerifiedCPUMappingAndSeparateIdleEvidence() {
            let ambiguous = SocSensorsModel.presentationRows(allReadings, verifiedGroupNames: [nil])
            #expect(ambiguous.chip.map(\.id) == [.cpu, .gpu])
            #expect(ambiguous.chip.map(\.celsius) == [58, 46])
            let typed = SocSensorsModel.presentationRows(allReadings, verifiedGroupNames: ["Super", "Performance", "Efficiency"])
            #expect(typed.chip.map(\.id) == [.performance, .efficiency, .gpu])
            #expect(typed.other.map(\.id) == [.battery, .wireless, .ssd, .charger])
            let invalid = [SensorReading(kind: .pCores, celsius: nil), SensorReading(kind: .gpu, celsius: nil)]
            let missing = SocSensorsModel.presentationRows(invalid, verifiedGroupNames: [])
            #expect(missing.chip.map(\.id) == [.cpu, .gpu])
            #expect(missing.chip.map(\.celsius) == [nil, nil])
            #expect(missing.chip.map(\.isIdle) == [false, false])
            let explicit = SocSensorsModel.presentationRows(invalid, verifiedGroupNames: [], gpuIsIdle: true)
            #expect(explicit.chip.map(\.isIdle) == [false, true])
            let absent = SocSensorsModel.presentationRows([], verifiedGroupNames: [], gpuIsIdle: true)
            #expect(absent.chip.isEmpty && absent.other.isEmpty)
        }

        @Test func presentationUsesRetainedSensorWithoutInferringIdle() {
            let initial = Date(timeIntervalSince1970: 0)
            let last: [SensorKind: (celsius: Int, at: Date)] = [.gpu: (46, initial)]
            let gap = [SensorReading(kind: .gpu, celsius: nil)]
            for (seconds, expected) in [(30.0, 46), (30.01, nil)] {
                let held = TemperatureSensors.holding(gap, last: last, now: initial.addingTimeInterval(seconds))
                let row = SocSensorsModel.presentationRows(held.readings, verifiedGroupNames: []).chip.first
                #expect(row?.celsius == expected && row?.isIdle == false)
            }
        }

        @Test func missingSensorsLeaveColumnsUnchanged() {
            let noBatteryCharger = SocSensorsModel.cardRows(allReadings.filter { $0.kind != .battery && $0.kind != .charger })
            #expect(noBatteryCharger.other.map(\.name) == ["Wi-Fi and Bluetooth", "SSD"])
            let noGPU = SocSensorsModel.cardRows(allReadings.filter { $0.kind != .gpu })
            #expect(noGPU.chip.count == 2)
            #expect(noGPU.chipColumns == 3)
        }

        @Test func oneRowStates() {
            let chipOnly = SocSensorsModel.cardRows(allReadings.filter { SocSensorsModel.chipKinds.contains($0.kind) })
            #expect(chipOnly.other.isEmpty)
            #expect(chipOnly.chip.count == 3)
            let otherOnly = SocSensorsModel.cardRows(allReadings.filter { !SocSensorsModel.chipKinds.contains($0.kind) })
            #expect(otherOnly.chip.isEmpty)
            #expect(otherOnly.other.count == 4)
            let none = SocSensorsModel.cardRows([])
            #expect(none.chip.isEmpty)
            #expect(none.other.isEmpty)
        }

        @Test func noValueCells() {
            let readings = allReadings.map { $0.kind == .gpu || $0.kind == .battery ? SensorReading(kind: $0.kind, celsius: nil) : $0 }
            let rows = SocSensorsModel.cardRows(readings)
            let gpu = rows.chip[2]
            #expect(gpu.figure == "Idle")
            #expect(gpu.noValueHelp == L.socSensorIdleHelp)
            #expect(!gpu.hasValue)
            #expect(gpu.accessibilityText == "GPU, Idle")
            let battery = rows.other[0]
            #expect(battery.figure == "—")
            #expect(battery.noValueHelp == L.socSensorNoReading)
            #expect(battery.accessibilityText == "Battery, —")
            #expect(rows.chip[0].noValueHelp == nil)
            #expect(rows.chip[0].accessibilityText == "Performance cores, 58 °C")
            L10nStore.shared.language = .ru
            defer { L10nStore.shared.language = .en }
            #expect(SocSensorsModel.cell(SensorReading(kind: .gpu, celsius: nil)).figure == "В покое")
        }

        @Test func fractionOnTheSharedAxis() {
            #expect(SocSensorsModel.fraction(47, scaleMax: 100) == 0.47)
            #expect(SocSensorsModel.fraction(104, scaleMax: 100) == 1)
            #expect(SocSensorsModel.fraction(5, scaleMax: 100) == 0.05)
            #expect(SocSensorsModel.fraction(-5, scaleMax: 100) == 0)
            #expect(SocSensorsModel.fraction(nil, scaleMax: 100) == nil)
        }

        @Test func coreHuesFollowTheCoresCard() {
            #expect(SocSensorsModel.coreHueIndex(.pCores) == SocCoresCardModel.hue(forName: "Performance"))
            #expect(SocSensorsModel.coreHueIndex(.pCores) == 0)
            #expect(SocSensorsModel.coreHueIndex(.eCores) == 1)
            #expect(SocSensorsModel.coreHueIndex(.gpu) == nil)
            #expect(SocSensorsModel.coreHueIndex(.battery) == nil)
        }

        @Test func bodyHeightFollowsTheSensorSet() {
            let chipOnly = allReadings.filter { SocSensorsModel.chipKinds.contains($0.kind) }
            let otherOnly = allReadings.filter { !SocSensorsModel.chipKinds.contains($0.kind) }
            #expect(SocSensorsCard.bodyHeight(for: .notYet) == 151)
            #expect(SocSensorsCard.bodyHeight(for: .unavailable) == 151)
            #expect(SocSensorsCard.bodyHeight(for: .rows(allReadings)) == 151)
            #expect(SocSensorsCard.bodyHeight(for: .rows(chipOnly)) == 59)
            #expect(SocSensorsCard.bodyHeight(for: .rows(otherOnly)) == 59)
            #expect(SocSensorsCard.twoRowBodyHeight == 151)
            #expect(SocSensorsCard.cellHeight == 59)
        }

        @Test func heightCommitsOncePerVisit() {
            let chipOnly = allReadings.filter { SocSensorsModel.chipKinds.contains($0.kind) }
            // Seeded at the full height while collecting; the first rows (one row) commit once and latch.
            var step = SocSensorsCard.nextHeight(latched: false, isRows: true, target: SocSensorsCard.bodyHeight(for: .rows(chipOnly)), committed: 151)
            #expect(step.height == 59 && step.latched)
            // A later pass with the same one row changes nothing.
            step = SocSensorsCard.nextHeight(latched: step.latched, isRows: true, target: 59, committed: step.height)
            #expect(step.height == 59 && step.latched)
            // notYet -> unavailable: no commit, no latch.
            let u = SocSensorsCard.nextHeight(latched: false, isRows: false, target: 151, committed: 151)
            #expect(u.height == 151 && !u.latched)
            // (a) First reading two-row: latches at 151; a one-row reading later stays 151.
            var a = SocSensorsCard.nextHeight(latched: false, isRows: true, target: 151, committed: 151)
            #expect(a.height == 151 && a.latched)
            a = SocSensorsCard.nextHeight(latched: a.latched, isRows: true, target: 59, committed: a.height)
            #expect(a.height == 151 && a.latched)
            // (b) One row (59), then two rows grow to 151, then one row stays 151.
            var b = SocSensorsCard.nextHeight(latched: false, isRows: true, target: 59, committed: 151)
            #expect(b.height == 59 && b.latched)
            b = SocSensorsCard.nextHeight(latched: b.latched, isRows: true, target: 151, committed: b.height)
            #expect(b.height == 151 && b.latched)
            b = SocSensorsCard.nextHeight(latched: b.latched, isRows: true, target: 59, committed: b.height)
            #expect(b.height == 151 && b.latched)
            // (c) Latched at one row, then unavailable (full height, not rows): grows to 151.
            var c = SocSensorsCard.nextHeight(latched: false, isRows: true, target: 59, committed: 151)
            c = SocSensorsCard.nextHeight(latched: c.latched, isRows: false, target: 151, committed: c.height)
            #expect(c.height == 151 && c.latched)
        }

        @Test func scaleMaxIsTheAxisEnd() {
            #expect(SocSensorsCard.scaleMaxCelsius == 100)
        }

        @Test func stringsExistInBothLanguagesWithoutSemicolons() {
            defer { L10nStore.shared.language = .en }
            for lang in [AppLanguage.en, .ru] {
                L10nStore.shared.language = lang
                let strings = [L.socSensorsTitle, L.socSensorsCaption, L.socSensorsUnavailable, L.socSensorECores,
                               L.socSensorPCores, L.socSensorWireless, L.socSensorSSD, L.socSensorCharger,
                               L.socSensorIdle, L.socSensorIdleHelp, L.socSensorNoReading]
                for s in strings {
                    #expect(!s.isEmpty)
                    #expect(!s.contains(";"))
                }
            }
        }
    }
}
