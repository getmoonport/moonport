// Tests/MoonportTests/BatteryPageLiveCanaryTests.swift
// BATTERY-PAGE-DESIGN R20 opt-in canary: MACDASH_LIVE=1 swift test --filter liveCanaryBatteryPage
// Reads this Mac's battery (BatteryInspector.read), builds the Battery page model and prints every value the page shows,
// next to `pmset` read independently, then asserts them against `pmset` and stated relations. Read-only; the serial
// number and the adapter's serial are never printed.
import Foundation
import Testing
@testable import Moonport

extension SerialTests {
    @MainActor struct BatteryPageLiveCanaryTests {
        @Test(.enabled(if: ProcessInfo.processInfo.environment["MACDASH_LIVE"] == "1"))
        func liveCanaryBatteryPage() async {
            let (read, readStatus) = await BatteryInspector.readWithStatus()
            guard case .detail(let d) = read else {
                // Only a Mac without an AppleSmartBattery service skips; a timeout or a failed read is a failure.
                if case .notApplicable = readStatus.status { print("liveCanary no battery on this Mac"); return }
                Issue.record("ioreg did not give a battery reading (\(read), \(readStatus.status)): the canary checked nothing")
                return
            }
            let pmBatt = await CommandRunner.run("/usr/bin/pmset", ["-g", "batt"], timeout: 10).stdout
            let pmAll = await CommandRunner.run("/usr/bin/pmset", ["-g"], timeout: 10).stdout
            print("liveCanary pmset -g batt:\n" + pmBatt.split(separator: "\n").map { "  " + $0 }.joined(separator: "\n"))
            print("liveCanary pmset -g:\n" + pmAll.split(separator: "\n").map { "  " + $0 }.joined(separator: "\n"))
            let lpmLine = pmAll.split(separator: "\n").first { $0.contains("lowpowermode") }.map(String.init) ?? "(no lowpowermode line)"
            print("liveCanary pmset -g lowpowermode line: \(lpmLine.trimmingCharacters(in: .whitespaces))")

            // The page's own inputs: Apple's Maximum Capacity and Condition from system_profiler (the report side of
            // `BatteryInfo.merged`), as `batteryPageInput` passes them, so health, source and the status capsule match.
            let sp = await CommandRunner.run("/usr/sbin/system_profiler", ["SPPowerDataType"], timeout: 30)
            let profile = Parsers.batteryPowerProfile(sp.stdout)
            print("liveCanary system_profiler Maximum Capacity = \(String(describing: profile.maxCapacity)), Condition = \(String(describing: profile.condition))")
            let m = BatteryPageModel.make(.init(detail: d, condition: profile.condition, block: .ok(at: Date()), history: [],
                                                capacityPercent: profile.maxCapacity))
            print("liveCanary page: status = \(m.status.text) (\(m.status.tone)), condition = \(m.capacity?.condition ?? "-"), health source = \(m.capacity?.source ?? "-")")
            if let p = m.details?.passport {
                print("liveCanary page: passport manufacturer = \(p.manufacturer ?? "-"), date = \(p.date ?? "-"), code = \(p.code ?? "-"), serial \(p.serialMasked == nil ? "absent" : "present (not printed)")")
            }
            let scale = m.capacity?.scale
            print("liveCanary percent = \(String(describing: d.percent)), currentCapacityMAh = \(String(describing: d.currentCapacityMAh)), maxCapacityMAh = \(String(describing: d.maxCapacityMAh)), designCapacityMAh = \(String(describing: d.designCapacityMAh))")
            print("liveCanary scale fractions: fillEnd = \(String(describing: scale?.fillEnd)), extensionEnd = \(String(describing: scale?.extensionEnd)), design = \(String(describing: scale?.design)), charge = \(String(describing: scale?.charge))")
            print("liveCanary cellVoltagesMV = \(d.cellVoltagesMV), amperageMA = \(String(describing: d.amperageMA)), voltageMV = \(String(describing: d.voltageMV)), powerW = \(String(describing: d.powerW)), temperatureC = \(String(describing: d.temperatureC))")
            print("liveCanary externalConnected = \(d.externalConnected), isCharging = \(d.isCharging), fullyCharged = \(d.fullyCharged), timeToFullMin = \(String(describing: d.timeToFullMin)), timeToEmptyMin = \(String(describing: d.timeToEmptyMin)), lowPowerMode = \(String(describing: d.lowPowerMode))")
            if let a = d.adapter {
                print("liveCanary adapter name = \(String(describing: a.name)), watts = \(String(describing: a.watts)), profiles = \(a.pdProfiles.map { "\($0.index):\($0.maxVoltageMV)mV/\($0.maxCurrentMA)mA" }), selectedProfileIndex = \(String(describing: a.selectedProfileIndex))")
            } else {
                print("liveCanary adapter = nil")
            }
            print("liveCanary charger chargingCurrentMA = \(String(describing: d.charger?.chargingCurrentMA))")
            if let l = d.lifetime {
                print("liveCanary lifetime temperature min/avg/max = \(String(describing: l.minTemperatureC)) / \(String(describing: l.avgTemperatureC)) / \(String(describing: l.maxTemperatureC)) °C, peak charge/discharge = \(String(describing: l.maxChargeCurrentMA)) / \(String(describing: l.maxDischargeCurrentMA)) mA, pack voltage min/max = \(String(describing: l.minPackVoltageMV)) / \(String(describing: l.maxPackVoltageMV)) mV, operating hours = \(String(describing: l.totalOperatingTimeH))")
            } else {
                print("liveCanary lifetime = nil")
            }
            if let live = m.live {
                print("liveCanary page: charge = \(live.charge.value) (\(String(describing: live.charge.tone))), eta = \(live.eta.label) \(live.eta.value), power = \(live.power.value) (\(String(describing: live.power.tone))), context = \(live.powerContext), current = \(live.pack.first?.value ?? "-"), voltage = \(live.pack.dropFirst().first?.value ?? "-"), temperature = \(live.pack.last?.value ?? "-")")
                print("liveCanary page: signals = \(live.signals.map { "\($0.label) \($0.state)" }), cells = \(live.cells.map(\.value)), adapter block = \(live.adapter.map { "\($0.name) \($0.rating ?? "-") \($0.profiles.map { "\($0.voltage)/\($0.current)\($0.selected ? "*" : "")" })" } ?? "none")")
            }
            if let c = m.capacity {
                print("liveCanary page: health = \(c.health), maximum = \(c.maximum ?? "-"), cycles = \(c.cycles) \(c.cycleLimit ?? ""), design caption = \(c.designCaption?.value ?? "-"), charge caption = \(c.chargeCaption?.value ?? "-")")
            }
            if let t = m.details?.lifetime {
                print("liveCanary page: lifetime = \(t.tempMin ?? "-") / \(t.tempAvg ?? "-") / \(t.tempMax ?? "-"), avgFraction = \(String(describing: t.avgFraction)), peaks = \(t.peakCharge ?? "-") / \(t.peakDischarge ?? "-"), voltage = \(t.voltageRange ?? "-"), hours = \(t.hours ?? "-")")
            }

            // 1. percent against pmset
            let pct = pmBatt.range(of: #"(\d+)%"#, options: .regularExpression).flatMap { Int(pmBatt[$0].dropLast()) }
            if let pct, let p = d.percent { #expect(abs(pct - p) <= 1, "pmset \(pct) % vs page \(p) %") } else { Issue.record("no percent from pmset or the reader") }
            // 2. AC power
            #expect(pmBatt.contains("AC Power") == d.externalConnected, "pmset AC Power matches externalConnected")
            // 3. Low Power Mode source
            let pmLPM = pmAll.split(separator: "\n").first { $0.contains("lowpowermode") }
                .flatMap { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).last }.flatMap { Int($0) }
            print("liveCanary lowPowerMode: reader \(String(describing: d.lowPowerMode)), pmset \(String(describing: pmLPM))")
            if let pmLPM, pmLPM == 0 || pmLPM == 1 {
                #expect(d.lowPowerMode == (pmLPM == 1), "Low Power Mode: pmset \(pmLPM) vs reader \(String(describing: d.lowPowerMode))")
            } else {
                Issue.record("pmset -g gave no lowpowermode line with a value of 0 or 1: \(String(describing: pmLPM))")
            }
            // 4. charge range
            // A Mac with a battery that lacks a value a relation needs is a failure, not a silent skip.
            if let c = d.currentCapacityMAh {
                let top = Double(max(d.maxCapacityMAh ?? 0, d.designCapacityMAh ?? 0)) * 1.05
                #expect(c >= 0 && Double(c) <= top, "charge \(c) mAh within 0...\(top)")
            } else {
                Issue.record("no charge (currentCapacityMAh) from the reader: the charge bounds were not checked")
            }
            // 5. cells
            if !d.cellVoltagesMV.isEmpty {
                #expect(d.cellVoltagesMV.allSatisfy { (2500...4600).contains($0) }, "each cell 2500...4600 mV")
                if let v = d.voltageMV {
                    #expect(abs(Double(d.cellVoltagesMV.reduce(0, +) - v)) <= 0.03 * Double(v), "sum of cells matches pack voltage within 3 %")
                } else {
                    Issue.record("cells are reported but the pack voltage is missing: the cell sum was not checked")
                }
            }
            // 6. current direction
            if let a = d.amperageMA {
                if d.isCharging { #expect(a > 0, "charging implies positive current") }
                if a < 0 { #expect(!d.isCharging, "negative current implies not charging") }
            } else {
                Issue.record("no pack current (amperageMA) from the reader: the current direction was not checked")
            }
            // 7. lifetime temperature units (D22)
            if let l = d.lifetime, let mn = l.minTemperatureC, let av = l.avgTemperatureC, let mx = l.maxTemperatureC {
                #expect(Double(mn) <= av && av <= Double(mx), "lifetime temperature min \(mn) <= avg \(av) <= max \(mx)")
            }
            // 8. selected profile exists
            if let a = d.adapter, let sel = a.selectedProfileIndex {
                #expect(a.pdProfiles.contains { $0.index == sel }, "selected profile \(sel) exists in the advertised list")
            }
        }
    }
}
