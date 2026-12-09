// Tests/MoonportTests/BatteryPageModelTests.swift
// REDESIGN-BATTERY / BATTERY-PAGE-DESIGN: health classification, Condition localization, and the Battery page model:
// status capsule, Now readouts, adapter, capacity scale, monthly history, technical details, failure states.
import Foundation
import Testing
@testable import Moonport

private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

private func batDetail(_ tweak: (inout BatteryDetail) -> Void = { _ in }) -> BatteryDetail {
    var d = VisualFixture.batteryDetail
    d.cycleCount = 412
    tweak(&d)
    return d
}

private func batInput(detail: BatteryDetail? = batDetail(), condition: String? = "Normal",
                      block: BlockPhase = .ok(at: t0), history: [MacHistoryEntry] = [],
                      capacity: Int? = nil, raw: Bool = false) -> BatteryPageModel.Input {
    BatteryPageModel.Input(detail: detail, condition: condition, block: block, history: history,
                           capacityPercent: capacity, prefersRaw: raw)
}

@MainActor private func withLanguage(_ lang: AppLanguage, _ body: @MainActor () -> Void) {
    let saved = L10nStore.shared.language
    defer { L10nStore.shared.language = saved }
    L10nStore.shared.language = lang
    body()
}

extension SerialTests {
    @MainActor struct BatteryPageModelTests {
        @Test func classify() {
            #expect(BatteryHealth.classify(healthPercent: nil, condition: nil) == .unknown)
            #expect(BatteryHealth.classify(healthPercent: 88, condition: "Normal") == .normal)
            #expect(BatteryHealth.classify(healthPercent: 80, condition: "Normal") == .normal)
            #expect(BatteryHealth.classify(healthPercent: 79, condition: "Normal") == .worn)
            #expect(BatteryHealth.classify(healthPercent: 88, condition: "Service Recommended") == .service)
            #expect(BatteryHealth.classify(healthPercent: nil, condition: "Service Recommended") == .service)
            #expect(BatteryHealth.classify(healthPercent: 95, condition: "") == .normal)
            #expect(BatteryHealth.classify(healthPercent: 95, condition: " Normal ") == .normal)
        }

        @Test func conditionText() {
            let known = ["Normal", "Service Recommended", "Replace Soon", "Replace Now", "Check Battery"]
            withLanguage(.en) {
                #expect(known.map { BatteryPageModel.conditionText($0) } == known)
                #expect(BatteryPageModel.conditionText("Weird") == "Weird")
                #expect(BatteryPageModel.conditionText("") == nil)
                #expect(BatteryPageModel.conditionText(nil) == nil)
            }
            withLanguage(.ru) {
                #expect(known.map { BatteryPageModel.conditionText($0) } ==
                        ["В норме", "Рекомендуется сервис", "Скоро заменить", "Заменить", "Проверить батарею"])
                #expect(BatteryPageModel.conditionText("Weird") == "Weird")
                #expect(BatteryPageModel.conditionText(nil) == nil)
            }
        }

        @Test func symbol() {
            #expect(BatteryPageModel.symbol(percent: nil, charging: false) == "battery.75percent")
            #expect(BatteryPageModel.symbol(percent: 5, charging: false) == "battery.0percent")
            #expect(BatteryPageModel.symbol(percent: 13, charging: false) == "battery.25percent")
            #expect(BatteryPageModel.symbol(percent: 50, charging: false) == "battery.50percent")
            #expect(BatteryPageModel.symbol(percent: 70, charging: false) == "battery.75percent")
            #expect(BatteryPageModel.symbol(percent: 90, charging: false) == "battery.100percent")
            #expect(BatteryPageModel.symbol(percent: 10, charging: true) == "battery.100percent.bolt")
        }

        @Test func strings() {
            withLanguage(.en) {
                #expect(L.batSub(1) == "internal · 1 cycle")
                #expect(L.batSub(1012) == "internal · 1,012 cycles")
                #expect(L.batHistoryDelta("−1.2%", months: 1) == "−1.2% over 1 month")
            }
            withLanguage(.ru) {
                #expect(L.batSub(1) == "встроенная · 1 цикл")
                #expect(L.batSub(1012) == "встроенная · 1\u{2009}012 циклов")
                #expect(L.batHistoryDelta("−1,2 %", months: 2) == "−1,2 % за 2 месяца")
                #expect(L.batHistoryDelta("−1,2 %", months: 5) == "−1,2 % за 5 месяцев")
            }
        }

        // MARK: Charge bands (R3)

        @Test func chargeBands() {
            let tones = [21, 20, 11, 10, 1, 0].map { BatteryPageModel.chargeTone($0) }
            #expect(tones == [.green, .amber, .amber, .hot, .hot, .hot])
            #expect(BatteryPageModel.chargeTone(nil) == .neutral)
            withLanguage(.en) {
                let m = BatteryPageModel.make(batInput(detail: batDetail { $0.percent = 20 }))
                #expect(m.live?.charge.value == "20%")
                #expect(m.live?.charge.tone == .amber)
                let n = BatteryPageModel.make(batInput(detail: batDetail { $0.percent = nil }))
                #expect(n.live?.charge.value == "—")
                #expect(n.live?.charge.missing == true)
                #expect(n.live?.charge.tone == .neutral)
            }
        }

        // MARK: Health (R4)

        @Test func controllerRatioFallbackNamesTheController() {
            withLanguage(.en) {
                // No macOS Maximum Capacity: the page falls back to the controller ratio, whose source is the controller.
                let m = BatteryPageModel.make(batInput(detail: batDetail { $0.healthPercent = 88 }, capacity: nil))
                #expect(m.capacity?.health == "88%")
                #expect(m.capacity?.source == "Battery controller")
            }
        }

        @Test func healthTone() {
            withLanguage(.en) {
                var m = BatteryPageModel.make(batInput(detail: batDetail { $0.healthPercent = 88 }, capacity: 88))
                #expect(m.capacity?.health == "88%")
                #expect(m.capacity?.healthTone == .green)
                #expect(m.capacity?.source == "From macOS")
                #expect(m.capacity?.wearLabel == nil)
                #expect(m.capacity?.showsSettings == false)

                m = BatteryPageModel.make(batInput(detail: batDetail { $0.maxCapacityMAh = 4061 }, capacity: 82, raw: true))
                #expect(m.capacity?.health == "79.6%")
                #expect(m.capacity?.healthTone == .amber)
                #expect(m.capacity?.source == "Battery controller")
                #expect(m.capacity?.wearLabel == "Reduced capacity")
                #expect(m.capacity?.showsSettings == true)

                m = BatteryPageModel.make(batInput(detail: batDetail { $0.healthPercent = 88 }, condition: "Service Recommended", capacity: 88))
                #expect(m.capacity?.healthTone == .hot)
                #expect(m.capacity?.conditionTone == .hot)
                #expect(m.capacity?.showsSettings == true)

                m = BatteryPageModel.make(batInput(detail: batDetail { $0.healthPercent = nil; $0.maxCapacityMAh = nil }, capacity: nil))
                #expect(m.capacity?.healthTone == .neutral)
                #expect(m.capacity?.healthMissing == true)
                #expect(m.capacity?.health == "—")
                #expect(m.capacity?.source == nil)
            }
        }

        @Test func statusMatchesAssessment() {
            for cap in [nil, 0, 69, 70, 79, 80, 81, 100] as [Int?] {
                for cond in [nil, "", "Normal", "Service Recommended", "Replace Now"] as [String?] {
                    var r = FullReport()
                    r.battery = BatteryInfo(source: nil, charge: nil, state: nil, cycles: nil, condition: cond, maxCapacity: cap)
                    let a = Assess.assess(report: r, live: LiveSnapshot(), language: .en)
                    let tone = BatteryPageModel.make(batInput(detail: batDetail { $0.healthPercent = cap }, condition: cond, capacity: cap))
                        .capacity?.healthTone
                    let msg = "cap \(String(describing: cap)) cond \(String(describing: cond))"
                    #expect((tone == .hot) == a.items.contains { $0.kind == .batteryCondition }, "\(msg)")
                    #expect((tone == .amber) == a.items.contains { $0.kind == .batteryCapacity }, "\(msg)")
                }
            }
        }

        // MARK: Power and current (R5)

        @Test func powerAndCurrentSigns() {
            withLanguage(.en) {
                let into = BatteryPageModel.make(batInput())
                #expect(into.live?.power.value == "+28.4 W")
                #expect(into.live?.power.tone == .green)
                #expect(into.live?.powerContext == "Into the battery")
                #expect(into.live?.pack.map(\.value) == ["+2,140 mA", "13.27 V", "31.2 °C"])
                #expect(into.live?.pack.first?.tone == .green)

                let out = BatteryPageModel.make(batInput(detail: batDetail {
                    $0.externalConnected = false; $0.isCharging = false; $0.amperageMA = -604; $0.powerW = -7.9; $0.timeToEmptyMin = 38
                }))
                #expect(out.live?.power.value == "\u{2212}7.9 W")
                #expect(out.live?.power.tone == .hot)
                #expect(out.live?.powerContext == "From the battery")
                #expect(out.live?.pack.first?.value == "\u{2212}604 mA")
                #expect(out.live?.pack.first?.tone == .hot)

                let idle = BatteryPageModel.make(batInput(detail: batDetail { $0.powerW = 0; $0.amperageMA = 0 }))
                #expect(idle.live?.power.value == "0.0 W")
                #expect(idle.live?.power.tone == nil)
                #expect(idle.live?.powerContext == "No transfer")
                #expect(idle.live?.pack.first?.value == "0 mA")
                #expect(idle.live?.pack.first?.tone == nil)

                let none = BatteryPageModel.make(batInput(detail: batDetail { $0.powerW = nil; $0.amperageMA = nil }))
                #expect(none.live?.power.value == "—")
                #expect(none.live?.power.missing == true)
                #expect(none.live?.powerContext == "Unavailable")
                #expect(none.live?.pack.first?.missing == true)
            }
            withLanguage(.ru) {
                let m = BatteryPageModel.make(batInput())
                #expect(m.live?.power.value == "+28,4 Вт")
                #expect(m.live?.pack.first?.value == "+2\u{2009}140 мА")
            }
        }

        // MARK: Time estimate

        @Test func etaRules() {
            withLanguage(.en) {
                var m = BatteryPageModel.make(batInput(detail: batDetail { $0.timeToFullMin = 70 }))
                #expect(m.live?.eta.label == "Until full")
                #expect(m.live?.eta.value == "≈ 1 h 10 min")
                m = BatteryPageModel.make(batInput(detail: batDetail { $0.timeToFullMin = 60 }))
                #expect(m.live?.eta.value == "≈ 1 h 0 min")
                m = BatteryPageModel.make(batInput(detail: batDetail {
                    $0.externalConnected = false; $0.isCharging = false; $0.timeToEmptyMin = 38
                }))
                #expect(m.live?.eta.label == "Remaining time")
                #expect(m.live?.eta.value == "≈ 38 min")
                m = BatteryPageModel.make(batInput(detail: batDetail { $0.isCharging = false; $0.timeToFullMin = nil }))
                #expect(m.live?.eta.label == "Time estimate")
                #expect(m.live?.eta.value == "—")
                #expect(m.live?.eta.missing == true)
                m = BatteryPageModel.make(batInput(detail: batDetail { $0.timeToFullMin = nil }))
                #expect(m.live?.eta.label == "Time estimate")
                #expect(m.live?.eta.value == "Unavailable")
            }
            withLanguage(.ru) {
                let m = BatteryPageModel.make(batInput(detail: batDetail { $0.timeToFullMin = 70 }))
                #expect(m.live?.eta.value == "≈ 1 ч 10 мин")
                #expect(m.live?.eta.label == "До полного заряда")
            }
        }

        // MARK: Adapter and signals (R6)

        @Test func adapterOnlyWhenLiveConnectedWithDetail() {
            withLanguage(.en) {
                let m = BatteryPageModel.make(batInput())
                let a = m.live?.adapter
                #expect(a?.name == "Apple 35W Dual USB-C")
                #expect(a?.rating == "35 W")
                #expect(a?.profiles.map(\.voltage) == ["5 V", "9 V", "15 V", "20 V"])
                #expect(a?.profiles.map(\.current) == ["3 A", "3 A", "2.33 A", "1.75 A"])
                #expect(a?.profiles.map(\.selected) == [false, false, false, true])
                #expect(m.live?.signals.map(\.state) == ["Connected", "Active"])
                #expect(m.live?.signals.map(\.lit) == [true, true])

                let unknown = BatteryPageModel.make(batInput(detail: batDetail { $0.adapter = nil }))
                #expect(unknown.live?.adapter == nil)
                #expect(unknown.live?.signals.first?.lit == true)
                #expect(unknown.live?.signals.first?.state == "Connected")

                let battery = BatteryPageModel.make(batInput(detail: batDetail { $0.externalConnected = false; $0.isCharging = false }))
                #expect(battery.live?.adapter == nil)
                #expect(battery.live?.signals.map(\.state) == ["Disconnected", "Inactive"])

                let full = BatteryPageModel.make(batInput(detail: batDetail { $0.isCharging = false; $0.fullyCharged = true }))
                #expect(full.live?.signals.last?.state == "Complete")
                #expect(full.live?.signals.last?.lit == false)

                let notCharging = BatteryPageModel.make(batInput(detail: batDetail { $0.isCharging = false }))
                #expect(notCharging.live?.signals.last?.state == "Inactive")
            }
        }

        @Test func fiveProfilesKeepIndexOrder() {
            withLanguage(.en) {
                let d = batDetail {
                    $0.adapter?.name = "High-Power USB-C Multiport Power Adapter"
                    $0.adapter?.watts = 140
                    $0.adapter?.pdProfiles = [PDProfile(index: 4, maxVoltageMV: 28000, maxCurrentMA: 5000),
                                              PDProfile(index: 0, maxVoltageMV: 5000, maxCurrentMA: 3000),
                                              PDProfile(index: 1, maxVoltageMV: 9000, maxCurrentMA: 3000),
                                              PDProfile(index: 2, maxVoltageMV: 15000, maxCurrentMA: 3000),
                                              PDProfile(index: 3, maxVoltageMV: 20000, maxCurrentMA: 5000)]
                    $0.adapter?.selectedProfileIndex = 4
                }
                let a = BatteryPageModel.make(batInput(detail: d)).live?.adapter
                #expect(a?.profiles.map(\.voltage) == ["5 V", "9 V", "15 V", "20 V", "28 V"])
                #expect(a?.profiles.map(\.selected) == [false, false, false, false, true])
                #expect(a?.rating == "140 W")
            }
        }

        // MARK: Cells and Low Power Mode (R8)

        @Test func cellsAndLowPowerMode() {
            withLanguage(.en) {
                var m = BatteryPageModel.make(batInput(detail: batDetail { $0.lowPowerMode = true }))
                #expect(m.live?.cells.map(\.label) == ["Cell 1", "Cell 2", "Cell 3"])
                #expect(m.live?.cells.map(\.value) == ["4.421 V", "4.425 V", "4.423 V"])
                #expect(m.live?.lowPowerMode == true)
                #expect(m.live?.showsNoCells == false)
                m = BatteryPageModel.make(batInput(detail: batDetail { $0.lowPowerMode = false; $0.cellVoltagesMV = [] }))
                #expect(m.live?.lowPowerMode == false)
                #expect(m.live?.showsNoCells == true)
                m = BatteryPageModel.make(batInput(detail: batDetail { $0.lowPowerMode = nil }))
                #expect(m.live?.lowPowerMode == nil)
            }
        }

        // MARK: Capacity scale (R7)

        @Test func scaleWorn() {
            let s = BatteryPageModel.make(batInput()).capacity?.scale
            #expect(s?.tone == .amber)
            #expect(abs((s?.fillEnd ?? 0) - 3874.0 / 5103) < 1e-9)
            #expect(abs((s?.fillEnd ?? 0) - 0.759) < 0.001)
            #expect(s?.design == 1)
            #expect(abs((s?.charge ?? 0) - 3177.0 / 5103) < 1e-9)
            #expect(abs((s?.charge ?? 0) - 0.6226) < 0.0001)
            #expect(s?.extensionEnd == nil)
        }

        @Test func scaleAboveDesign() {
            let m = BatteryPageModel.make(batInput(detail: batDetail {
                $0.maxCapacityMAh = 5300; $0.currentCapacityMAh = 4346; $0.healthPercent = 100
            }, capacity: 100))
            let s = m.capacity?.scale
            #expect(abs((s?.fillEnd ?? 0) - 5103.0 / 5300) < 1e-9)
            #expect(abs((s?.fillEnd ?? 0) - 0.9628) < 0.0001)
            #expect(s?.extensionEnd == 1)
            #expect(abs((s?.design ?? 0) - 5103.0 / 5300) < 1e-9)
            #expect(abs((s?.charge ?? 0) - 4346.0 / 5300) < 1e-9)
            #expect(s?.tone == .green)
        }

        @Test func scaleChargeAboveMaximumExtendsDomain() {
            let m = BatteryPageModel.make(batInput(detail: batDetail {
                $0.maxCapacityMAh = 3874; $0.designCapacityMAh = 5103; $0.currentCapacityMAh = 6000
            }))
            let s = m.capacity?.scale
            #expect(s?.charge == 1)
            #expect(abs((s?.design ?? 0) - 5103.0 / 6000) < 1e-9)
            #expect(abs((s?.fillEnd ?? 0) - 3874.0 / 6000) < 1e-9)
        }

        @Test func scaleMissingKeepsCaptions() {
            withLanguage(.en) {
                let m = BatteryPageModel.make(batInput(detail: batDetail { $0.maxCapacityMAh = nil }))
                #expect(m.capacity?.scale == nil)
                #expect(m.capacity?.maximum == nil)
                #expect(m.capacity?.designCaption == BatteryCaption(label: "Design", value: "5,103 mAh"))
                #expect(m.capacity?.chargeCaption == BatteryCaption(label: "Charge now", value: "3,177 mAh"))
                let ok = BatteryPageModel.make(batInput())
                #expect(ok.capacity?.maximum == "3,874")
                #expect(ok.capacity?.cycles == "412")
                #expect(ok.capacity?.cycleLimit == "of 1,000")
                #expect(ok.capacity?.condition == "Normal")
                #expect(ok.capacity?.conditionLive == true)
                #expect(ok.capacity?.conditionTone == .green)
            }
        }

        // MARK: Monthly history (R9)

        private func monthly(_ month: String, _ values: [Int]) -> [MacHistoryEntry] {
            values.enumerated().map { MacHistoryEntry(date: String(format: "%@-%02d", month, $0.offset + 1), battery_pct: $0.element) }
        }

        @Test func historyFourMonths() {
            let hist = monthly("2025-10", [90, 90, 90, 90, 91]) + monthly("2025-11", [89, 90]) + monthly("2025-12", [89, 88, 88, 88, 89, 89, 88, 89, 88, 89])
                + monthly("2026-01", [88])
            withLanguage(.en) {
                let h = BatteryPageModel.make(batInput(history: hist)).history
                #expect(h?.points.count == 4)
                #expect(h?.points.map(\.month) == ["2025-10", "2025-11", "2025-12", "2026-01"])
                let xs = h?.points.map(\.x) ?? []
                guard xs.count >= 3 else { Issue.record("fewer than three points: \(xs.count)"); return }
                #expect(xs.first == 0 && xs.last == 1)
                #expect(abs(xs[1] - 31.0 / 92) < 1e-9 && abs(xs[2] - 61.0 / 92) < 1e-9)
                #expect(h?.ticks.map(\.text) == ["91%", "90%", "89%", "88%", "87%"])
                #expect(h?.delta == "\u{2212}2.2")
                #expect(h?.period == "over 3 mo.")
                #expect(h?.notEnough == nil)
                #expect(h?.runs == [[0, 1, 2, 3]])
                #expect(h?.points.map(\.single) == [false, false, false, false])
                #expect(h?.points.first?.fullMonth == "October 2025")
                #expect(h?.points.first?.shortMonth == "Oct")
                #expect(h?.points.first?.valueText == "90.2%")
                // y: 0 is the top (91), 1 the bottom (87)
                #expect(abs((h?.points[0].y ?? 0) - (91 - 90.2) / 4) < 1e-9)
            }
            withLanguage(.ru) {
                let h = BatteryPageModel.make(batInput(history: hist)).history
                #expect(h?.period == "за 3 мес.")
                // CLDR separates the year and the Russian year word with a (narrow) no-break space, which differs between OS versions.
                let full = h?.points.first?.fullMonth ?? ""
                #expect(full.hasPrefix("октябрь 2025") && full.hasSuffix("г."))
                #expect(h?.points.first?.shortMonth == "окт.")
                #expect(h?.delta == "\u{2212}2,2")
                #expect(h?.points.first?.valueText == "90,2 %")
            }
        }

        @Test func historyKeepsTheNewestFourMonths() {
            let hist = monthly("2025-09", [95]) + monthly("2025-10", [90]) + monthly("2025-11", [89]) + monthly("2025-12", [88]) + monthly("2026-01", [87])
            let h = BatteryPageModel.make(batInput(history: hist)).history
            #expect(h?.points.map(\.month) == ["2025-10", "2025-11", "2025-12", "2026-01"])
        }

        @Test func historyDropsOutOfRangeReadingsAndBadMonthKeys() {
            // Stored values are outside input: huge, negative or over-100 percentages never reach a mean or the axis.
            let bad = [MacHistoryEntry(date: "2026-01-01", battery_pct: Int.max), MacHistoryEntry(date: "2026-01-02", battery_pct: Int.min),
                       MacHistoryEntry(date: "2026-01-03", battery_pct: 101), MacHistoryEntry(date: "2026-01-04", battery_pct: -1)]
            #expect(BatteryPageModel.make(batInput(history: bad)).history == nil)
            let mixed = bad + [MacHistoryEntry(date: "2026-01-05", battery_pct: 90), MacHistoryEntry(date: "2026-02-01", battery_pct: 88)]
            let h = BatteryPageModel.make(batInput(history: mixed)).history
            #expect(h?.points.map(\.valueText) == ["90%", "88%"])
            #expect((h?.ticks.count ?? 0) > 0 && (h?.ticks.count ?? 999) <= 101)
            // Month keys must be "YYYY-MM" before the newest four are taken.
            let keys = [MacHistoryEntry(date: "9999-1x-01", battery_pct: 50), MacHistoryEntry(date: "zzzz-zz-01", battery_pct: 50),
                        MacHistoryEntry(date: "2026-1", battery_pct: 50), MacHistoryEntry(date: "", battery_pct: 50)]
                + monthly("2025-12", [88]) + monthly("2026-01", [87])
            #expect(BatteryPageModel.make(batInput(history: keys)).history?.points.map(\.month) == ["2025-12", "2026-01"])
            // A constant 100 % series still gives a bounded tick list.
            let flat = BatteryPageModel.make(batInput(history: monthly("2026-01", [100, 100]))).history
            #expect((flat?.ticks.count ?? 0) > 0 && (flat?.ticks.count ?? 999) <= 101)
        }

        @Test func historyCacheFollowsTheInput() {
            let a = monthly("2026-01", [90]), b = monthly("2026-01", [80])
            withLanguage(.en) {
                #expect(BatteryPageModel.make(batInput(history: a)).history?.points.first?.valueText == "90%")
                #expect(BatteryPageModel.make(batInput(history: a)).history?.points.first?.valueText == "90%")
                #expect(BatteryPageModel.make(batInput(history: b)).history?.points.first?.valueText == "80%")
            }
        }

        @Test func historyFingerprintTracksCountNewestEntryAndLanguage() {
            let base = monthly("2026-01", [90, 89])
            let f = BatteryPageModel.HistoryFingerprint(base, locale: "en")
            #expect(f == BatteryPageModel.HistoryFingerprint(base, locale: "en"))
            #expect(f != BatteryPageModel.HistoryFingerprint(base, locale: "ru"))
            #expect(f != BatteryPageModel.HistoryFingerprint(base + monthly("2026-02", [88]), locale: "en"))
            #expect(f != BatteryPageModel.HistoryFingerprint(monthly("2026-01", [90, 85]), locale: "en"))
            #expect(f != BatteryPageModel.HistoryFingerprint(Array(base.dropLast()), locale: "en"))
            #expect(BatteryPageModel.HistoryFingerprint([], locale: "en") == BatteryPageModel.HistoryFingerprint([], locale: "en"))
        }

        @Test func historyMeanSkipsMissingDailyReadings() {
            let hist = [MacHistoryEntry(date: "2026-01-01", battery_pct: 90), MacHistoryEntry(date: "2026-01-02", battery_pct: nil),
                        MacHistoryEntry(date: "2026-01-03", battery_pct: 88)]
            withLanguage(.en) {
                let h = BatteryPageModel.make(batInput(history: hist)).history
                #expect(h?.points.first?.valueText == "89%")
            }
        }

        @Test func historyGapSplitsRuns() {
            let hist = monthly("2025-10", [90]) + monthly("2025-11", [89]) + monthly("2026-01", [88])
            let h = BatteryPageModel.make(batInput(history: hist)).history
            #expect(h?.runs == [[0, 1], [2]])
            #expect(h?.points.map(\.single) == [false, false, true])
            #expect(h?.delta == "\u{2212}2")
            #expect(h?.period != nil)
        }

        @Test func historyOneMonthAndNone() {
            withLanguage(.en) {
                let one = BatteryPageModel.make(batInput(history: monthly("2026-01", [88, 88]))).history
                #expect(one?.points.count == 1)
                #expect(one?.points.first?.x == 0.5)
                #expect(one?.points.first?.single == true)
                #expect(one?.delta == nil && one?.period == nil)
                #expect(one?.notEnough == "not enough data for a trend yet")
                #expect(BatteryPageModel.make(batInput(history: [])).history == nil)
            }
        }

        // MARK: Technical details (R11)

        @Test func detailsContents() {
            withLanguage(.en) {
                let d = BatteryPageModel.make(batInput()).details
                #expect(d?.chargerCurrent == "2,140 mA")
                #expect(d?.lifetime?.tempMin == "12 °C" && d?.lifetime?.tempAvg == "29 °C" && d?.lifetime?.tempMax == "47 °C")
                #expect(abs((d?.lifetime?.avgFraction ?? 0) - 17.0 / 35) < 1e-9)
                #expect(d?.lifetime?.tempsText == nil)
                #expect(d?.lifetime?.peakCharge == "3,960 mA" && d?.lifetime?.peakDischarge == "5,210 mA")
                #expect(d?.lifetime?.voltageRange == "10.2–13.1 V")
                #expect(d?.lifetime?.hours == "≈ 6,480 h")
                #expect(d?.passport?.manufacturer == "Samsung SDI")
                #expect(d?.passport?.date == "Mar 2024")
                #expect(d?.passport?.code == "code 2410")
                #expect(d?.passport?.serialMasked == "•••• XLKA")
                #expect(d?.passport?.serialFull == "F8Y4213A7Q1MXLKA")
            }
        }

        @Test func chargerRowOnlyWhileChargingWithCurrent() {
            #expect(BatteryPageModel.make(batInput(detail: batDetail { $0.isCharging = false })).details?.chargerCurrent == nil)
            #expect(BatteryPageModel.make(batInput(detail: batDetail { $0.externalConnected = false; $0.isCharging = false })).details?.chargerCurrent == nil)
            #expect(BatteryPageModel.make(batInput(detail: batDetail { $0.charger?.chargingCurrentMA = 0 })).details?.chargerCurrent == nil)
            #expect(BatteryPageModel.make(batInput(detail: batDetail { $0.charger = nil })).details?.chargerCurrent == nil)
            // B13: connected without adapter detail: the charger row still shows while charging.
            #expect(BatteryPageModel.make(batInput(detail: batDetail { $0.adapter = nil })).details?.chargerCurrent == "2,140 mA")
        }

        @Test func passportKeepsTheRawCodeWhenTheDateDoesNotDecode() {
            let p = BatteryPageModel.make(batInput(detail: batDetail { $0.mfgYear = nil; $0.mfgWeek = nil; $0.mfgCode = "4321" })).details?.passport
            #expect(p?.date == "4321" && p?.code == nil)
        }

        @Test func lifetimeAndPassportAbsence() {
            let noLife = BatteryPageModel.make(batInput(detail: batDetail { $0.lifetime = nil })).details
            #expect(noLife?.lifetime == nil)
            #expect(noLife?.passport != nil)
            let noSerial = BatteryPageModel.make(batInput(detail: batDetail { $0.serial = nil })).details?.passport
            #expect(noSerial?.serialMasked == nil && noSerial?.manufacturer != nil)
            let bare = batDetail {
                $0.isCharging = false; $0.lifetime = nil; $0.serial = nil; $0.manufacturerCode = nil
                $0.mfgYear = nil; $0.mfgWeek = nil; $0.mfgCode = nil
            }
            #expect(BatteryPageModel.make(batInput(detail: bare)).details == nil)
        }

        @Test func lifetimeAverageOutsideRange() {
            withLanguage(.en) {
                let m = BatteryPageModel.make(batInput(detail: batDetail { $0.lifetime?.avgTemperatureC = 60 }))
                #expect(m.details?.lifetime?.avgFraction == nil)
                #expect(m.details?.lifetime?.tempsText == "12 / 60 / 47 °C")
                let flat = BatteryPageModel.make(batInput(detail: batDetail {
                    $0.lifetime?.minTemperatureC = 30; $0.lifetime?.maxTemperatureC = 30; $0.lifetime?.avgTemperatureC = 30
                }))
                #expect(flat.details?.lifetime?.avgFraction == nil)
                #expect(flat.details?.lifetime?.tempsText == "30 / 30 / 30 °C")
                let missing = BatteryPageModel.make(batInput(detail: batDetail { $0.lifetime?.minTemperatureC = nil }))
                #expect(missing.details?.lifetime?.tempMin == nil && missing.details?.lifetime?.tempsText == nil)
            }
        }

        // MARK: Status capsule (R12)

        @Test func statusCapsule() {
            withLanguage(.en) {
                var m = BatteryPageModel.make(batInput(detail: nil, block: .loading(since: t0)))
                #expect(m.status == BatteryStatusModel(tone: .neutral, text: "Collecting data…", a11yLabel: "Collecting data…", navigates: false))
                m = BatteryPageModel.make(batInput(block: .failed(.timedOut, lastGoodAt: t0)))
                #expect(m.status == BatteryStatusModel(tone: .hot, text: "Read failed", a11yLabel: "Read failed", navigates: false))
                m = BatteryPageModel.make(batInput())
                #expect(m.status == BatteryStatusModel(tone: .green, text: "Normal", a11yLabel: "Normal · Go to Capacity and health", navigates: true))
                m = BatteryPageModel.make(batInput(condition: "Service Recommended"))
                #expect(m.status.tone == .hot && m.status.text == "Service Recommended" && m.status.navigates)
                m = BatteryPageModel.make(batInput(condition: nil))
                #expect(m.status == BatteryStatusModel(tone: .neutral, text: "health unknown", a11yLabel: "health unknown", navigates: false))
                #expect(m.capacity?.condition == "unknown")
                #expect(m.capacity?.conditionLive == false)
            }
            withLanguage(.ru) {
                let m = BatteryPageModel.make(batInput())
                #expect(m.status.text == "В норме")
                #expect(m.status.a11yLabel == "В норме · К разделу «Емкость и здоровье»")
            }
        }

        // MARK: Header and caption

        @Test func headerAndCaption() {
            withLanguage(.en) {
                let m = BatteryPageModel.make(batInput())
                #expect(m.sub == "internal")
                #expect(m.symbol == "battery.100percent.bolt")
                #expect(m.nowCaption == "updated \(CPUPageModel.hhmmss(t0)) · every 3 s")
                #expect(m.phase == .live)
                #expect(m.failure == nil && m.snapshot.isEmpty)
            }
        }

        // MARK: Failure states (R13)

        @Test func failedWithSavedDetail() {
            withLanguage(.en) {
                let m = BatteryPageModel.make(batInput(block: .failed(.timedOut, lastGoodAt: t0)))
                let hh = CPUPageModel.hhmmss(t0)
                #expect(m.nowCaption == "Last reading — \(hh)")
                #expect(m.failure == BatteryFailureModel(title: "Could not refresh battery data", detail: "Retrying automatically.", hasSaved: true))
                #expect(m.snapshot.map(\.label) == ["Charge", "Power", "Current", "Voltage", "Temperature"])
                #expect(m.snapshot.map(\.value) == ["82%", "+28.4 W", "+2,140 mA", "13.27 V", "31.2 °C"])
                #expect(m.snapshot.allSatisfy { $0.tone == nil && !$0.missing })
                #expect(m.live == nil)
                #expect(m.capacity?.chargeCaption == BatteryCaption(label: "Charge at \(hh)", value: "3,177 mAh"))
                #expect(m.capacity?.conditionLive == false)
                #expect(m.capacity?.conditionTone == .neutral)
                #expect(m.details?.chargerCurrent == nil, "no live charger row in a saved state")
                #expect(m.status.text == "Read failed")
            }
        }

        @Test func failedSnapshotDropsMissingValues() {
            let m = BatteryPageModel.make(batInput(detail: batDetail { $0.powerW = nil; $0.temperatureC = nil },
                                                   block: .failed(.timedOut, lastGoodAt: t0)))
            #expect(m.snapshot.map(\.id) == ["charge", "current", "voltage"])
        }

        @Test func failedWithoutDetail() {
            withLanguage(.en) {
                let m = BatteryPageModel.make(batInput(detail: nil, block: .failed(.noReading, lastGoodAt: nil)))
                #expect(m.failure == BatteryFailureModel(title: "Could not read battery data",
                                                         detail: "No successful reading yet. Retrying automatically.", hasSaved: false))
                #expect(m.capacity == nil && m.history == nil && m.details == nil && m.live == nil)
                #expect(m.snapshot.isEmpty)
                #expect(m.nowCaption == nil)
            }
        }

        @Test func readingHasNoCards() {
            let m = BatteryPageModel.make(batInput(detail: nil, block: .loading(since: t0)))
            #expect(m.phase == .reading)
            #expect(m.live == nil && m.capacity == nil && m.history == nil && m.details == nil && m.failure == nil)
        }
    }
}

@Suite("Battery Use card latch")
struct BatteryUseCardLatchTests {
    @Test func latchSetsWhileOpenWithValueAndSurvivesItsLoss() {
        #expect(BatteryUseCard.latchDecision(open: true, latched: false, chargerPresent: true))
        #expect(BatteryUseCard.latchDecision(open: true, latched: true, chargerPresent: false))
        #expect(!BatteryUseCard.latchDecision(open: true, latched: false, chargerPresent: false))
    }

    @Test func closingClearsTheLatch() {
        #expect(!BatteryUseCard.latchDecision(open: false, latched: true, chargerPresent: true))
        #expect(!BatteryUseCard.latchDecision(open: false, latched: true, chargerPresent: false))
    }
}
