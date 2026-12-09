// Engine/BatteryPageModel.swift
// REDESIGN-BATTERY / BATTERY-PAGE-DESIGN: pure state, texts, tones, thresholds, scale fractions and the monthly
// capacity history of the Battery page (three cards: Now, Capacity and health, Battery in use). Views only place it.
import Foundation

enum BatteryPagePhase: Equatable { case reading, live, failed(BlockFailure, lastGoodAt: Date?) }
/// Tones the view maps to the page palette (green / amber / hot; neutral = muted; accent = blue).
enum BatteryTone: Equatable { case green, amber, hot, neutral, accent }

/// One labelled reading. `tone` nil → ink; `missing` → muted dash.
struct BatteryReadout: Equatable { var id: String; var label: String; var value: String; var tone: BatteryTone?; var missing: Bool }
struct BatteryStatusModel: Equatable { var tone: BatteryTone; var text: String; var a11yLabel: String; var navigates: Bool }
struct BatterySignal: Equatable { var id: String /* "adapter" | "charge" */; var label: String; var lit: Bool; var state: String }
struct BatteryPDMark: Equatable { var voltage: String; var current: String; var selected: Bool }
struct BatteryAdapterModel: Equatable { var name: String; var rating: String?; var profiles: [BatteryPDMark] }
struct BatteryLiveModel: Equatable {
    var charge: BatteryReadout; var eta: BatteryReadout; var power: BatteryReadout; var powerContext: String
    var adapter: BatteryAdapterModel?; var signals: [BatterySignal]; var cells: [BatteryReadout]; var pack: [BatteryReadout]
    var lowPowerMode: Bool?; var showsNoCells: Bool
}
struct BatteryFailureModel: Equatable { var title: String; var detail: String; var hasSaved: Bool }
/// Fractions of one mAh domain `end = max(maximum, design, charge)`.
struct BatteryScaleModel: Equatable { var tone: BatteryTone; var fillEnd: Double; var extensionEnd: Double?; var design: Double; var charge: Double? }
struct BatteryCaption: Equatable { var label: String; var value: String }
struct BatteryCapacityModel: Equatable {
    var health: String; var healthTone: BatteryTone; var healthMissing: Bool; var wearLabel: String?
    var source: String?; var cycles: String; var cycleLimit: String?; var maximum: String?; var condition: String
    var conditionTone: BatteryTone; var conditionLive: Bool; var showsSettings: Bool; var scale: BatteryScaleModel?
    var designCaption: BatteryCaption?; var chargeCaption: BatteryCaption?
}
struct BatteryTick: Equatable { var text: String; var y: Double }
struct BatteryHistoryPoint: Equatable {
    var month: String; var x: Double; var y: Double; var valueText: String; var fullMonth: String; var shortMonth: String; var single: Bool
}
struct BatteryHistoryModel: Equatable {
    var points: [BatteryHistoryPoint]; var runs: [[Int]]; var ticks: [BatteryTick]
    var delta: String?; var period: String?; var notEnough: String?
}
struct BatteryLifetimeModel: Equatable {
    var tempMin: String?; var tempAvg: String?; var tempMax: String?; var avgFraction: Double?
    var tempsText: String?; var peakCharge: String?; var peakDischarge: String?; var voltageRange: String?; var hours: String?
}
struct BatteryPassportModel: Equatable {
    var manufacturer: String?; var date: String?; var code: String?; var serialMasked: String?; var serialFull: String?
}
struct BatteryDetailsModel: Equatable { var chargerCurrent: String?; var lifetime: BatteryLifetimeModel?; var passport: BatteryPassportModel? }

struct BatteryPageModel: Equatable {
    struct Input {
        var detail: BatteryDetail?        // model.batteryDetail — the last good read, kept through failures (D5)
        var condition: String?            // model.report.battery?.condition ?? model.battery?.condition
        var block: BlockPhase             // model.batteryBlock.phase
        var history: [MacHistoryEntry]    // model.history.state.mac_history (chronological, as stored)
        var capacityPercent: Int? = nil   // Apple's «Maximum Capacity» — BatteryInfo.merged(live:report: homeReport)?.maxCapacity
        var prefersRaw: Bool = false      // Settings › Monitoring raw switch (AppSettings.batteryShowsRawMac)
    }
    static let refreshSeconds = 3

    var symbol: String
    var sub: String
    var status: BatteryStatusModel
    var phase: BatteryPagePhase
    var nowCaption: String?
    var live: BatteryLiveModel?
    var snapshot: [BatteryReadout]
    var failure: BatteryFailureModel?
    var capacity: BatteryCapacityModel?
    var history: BatteryHistoryModel?
    var details: BatteryDetailsModel?

    static let dash = "—"

    /// R3: charge ≤ 10 → hot, ≤ 20 → amber, otherwise green; nil → neutral.
    static func chargeTone(_ percent: Int?) -> BatteryTone {
        guard let p = percent else { return .neutral }
        return p <= 10 ? .hot : (p <= 20 ? .amber : .green)
    }

    /// R5: positive → green, negative → hot, zero → nil (ink).
    private static func directionTone(_ v: Double) -> BatteryTone? { v > 0 ? .green : (v < 0 ? .hot : nil) }


    @MainActor static func make(_ i: Input) -> BatteryPageModel {
        let sp = PerfSignposts.begin(PerfSignposts.batteryMake)
        defer { sp.end() }
        let d = i.detail
        // BATTERY-HEALTH-UNIFY (D2): show and judge the number Home shows — Apple's «Maximum Capacity», or the ioreg
        // ratio with the raw switch on. Page-only fallback: the ioreg ratio when system_profiler has none. No read
        // yet → nil, so the reading/failed states stay as before.
        let shown = d == nil ? nil : BatteryHealth.macShownPercent(apple: i.capacityPercent, raw: d?.rawHealthOneDecimal, prefersRaw: i.prefersRaw)
        // The fallback figure is the controller ratio at whole precision: its source is the controller, never macOS.
        let hp: MacShownHealth? = d == nil ? nil
            : (shown ?? d?.healthPercent.map { MacShownHealth(percent: Double($0), isRaw: false) })
        let controllerSource = hp != nil && (shown?.isRaw ?? true)
        let health = BatteryHealth.classify(precisePercent: hp?.percent, condition: i.condition)
        let hpText = hp?.digits(language: L10nStore.shared.language)

        let phase: BatteryPagePhase
        var okAt: Date?
        switch i.block {
        case .failed(let f, let g): phase = .failed(f, lastGoodAt: g)
        case .loading: phase = .reading
        case .ok(let at):
            if d != nil { phase = .live; okAt = at } else { phase = .reading }
        }
        var lastGood: Date?
        var isFailed = false
        if case .failed(_, let g) = phase { isFailed = true; lastGood = g }
        let isLive = phase == .live
        // The saved-detail states (live, or failed with a kept read) show the capacity, history and details cards.
        let hasDetail = isLive || (isFailed && d != nil)

        let condText = conditionText(i.condition)
        let condTrim = i.condition?.trimmingCharacters(in: .whitespacesAndNewlines)
        let condTone: BatteryTone = condText == nil ? .neutral
            : (condTrim == "Normal" ? .green : (BatteryHealth.isServiceCondition(i.condition) ? .hot : .neutral))

        // Header: status capsule
        let status: BatteryStatusModel
        switch phase {
        case .reading:
            status = BatteryStatusModel(tone: .neutral, text: L.commonCollectingData, a11yLabel: L.commonCollectingData, navigates: false)
        case .failed:
            status = BatteryStatusModel(tone: .hot, text: L.batTagReadFailed, a11yLabel: L.batTagReadFailed, navigates: false)
        case .live:
            if let t = condText {
                status = BatteryStatusModel(tone: condTone, text: t, a11yLabel: t + " · " + L.batGoToCapacity, navigates: true)
            } else {
                status = BatteryStatusModel(tone: .neutral, text: L.batHealthUnknown, a11yLabel: L.batHealthUnknown, navigates: false)
            }
        }

        var nowCaption: String?
        if let at = okAt { nowCaption = L.batNowCaption(CPUPageModel.hhmmss(at)) }
        else if isFailed, d != nil, let g = lastGood { nowCaption = L.batLastReading(CPUPageModel.hhmmss(g)) }

        var live: BatteryLiveModel?
        if isLive, let d { live = liveModel(d) }

        var snapshot: [BatteryReadout] = []
        if isFailed, let d {
            func snap(_ id: String, _ label: String, _ v: String?) -> BatteryReadout? {
                v.map { BatteryReadout(id: id, label: label, value: $0, tone: nil, missing: false) }
            }
            snapshot = [snap("charge", L.batChargeLevel, chargeText(d)), snap("power", L.batteryLabelPower, powerText(d)),
                        snap("current", L.batteryLabelCurrent, currentText(d)), snap("voltage", L.batteryLabelVoltage, voltageText(d)),
                        snap("temperature", L.batteryLabelTemperature, temperatureText(d))].compactMap { $0 }
        }

        var failure: BatteryFailureModel?
        if isFailed {
            failure = d != nil
                ? BatteryFailureModel(title: L.batRefreshFailed, detail: L.batRetrying, hasSaved: true)
                : BatteryFailureModel(title: L.batReadFailed, detail: L.batNoReadingYet, hasSaved: false)
        }

        var capacity: BatteryCapacityModel?
        var history: BatteryHistoryModel?
        var details: BatteryDetailsModel?
        if hasDetail, let d {
            let healthTone: BatteryTone
            switch health {
            case .normal: healthTone = .green
            case .worn: healthTone = .amber
            case .service: healthTone = .hot
            case .unknown: healthTone = .neutral
            }
            capacity = capacityModel(d, hp: hp, controllerSource: controllerSource, hpText: hpText, healthTone: healthTone, condText: condText, condTone: condTone,
                                     isLive: isLive, lastGood: lastGood)
            history = historyModel(i.history)
            details = detailsModel(d, isLive: isLive)
        }

        return BatteryPageModel(
            symbol: symbol(percent: d?.percent, charging: d?.isCharging ?? false), sub: L.batInternal, status: status, phase: phase,
            nowCaption: nowCaption, live: live, snapshot: snapshot, failure: failure, capacity: capacity, history: history,
            details: details)
    }

    // MARK: Now

    private static func isWhole(_ v: Double) -> Bool { v == v.rounded() }

    @MainActor private static func chargeText(_ d: BatteryDetail) -> String? { d.percent.map { L.homePercent("\($0)") } }

    /// One decimal always ("0.0 W", "28.4 W"): a live figure that dropped its trailing zero would change the digits' width.
    @MainActor private static func powerText(_ d: BatteryDetail) -> String? {
        d.powerW.map { L.batteryWatts(signed(fmtFixed(abs($0), decimals: 1), $0)) }
    }

    @MainActor private static func currentText(_ d: BatteryDetail) -> String? {
        d.amperageMA.map { L.batMA(signed(fmtGrouped(abs($0)), Double($0))) }
    }

    @MainActor private static func voltageText(_ d: BatteryDetail) -> String? {
        d.voltageMV.map { L.batteryVolts(fmtNum(Double($0) / 1000, decimals: 2)) }
    }

    @MainActor private static func temperatureText(_ d: BatteryDetail) -> String? {
        d.temperatureC.map { L.batteryCelsius(fmtNum($0, decimals: 1)) }
    }

    @MainActor private static func liveModel(_ d: BatteryDetail) -> BatteryLiveModel {
        func readout(_ id: String, _ label: String, _ v: String?, tone: BatteryTone? = nil) -> BatteryReadout {
            BatteryReadout(id: id, label: label, value: v ?? dash, tone: v == nil ? nil : tone, missing: v == nil)
        }
        let charge = BatteryReadout(id: "charge", label: L.batChargeLevel, value: chargeText(d) ?? dash,
                                    tone: chargeTone(d.percent), missing: d.percent == nil)

        let eta: BatteryReadout
        if d.externalConnected && !d.isCharging {
            eta = BatteryReadout(id: "eta", label: L.batTimeEstimate, value: dash, tone: nil, missing: true)
        } else if let m = d.isCharging ? d.timeToFullMin : d.timeToEmptyMin {
            eta = BatteryReadout(id: "eta", label: d.isCharging ? L.batUntilFull : L.batRemainingTime,
                                 value: "≈ " + fmtMinutes(m), tone: nil, missing: false)
        } else {
            eta = BatteryReadout(id: "eta", label: L.batTimeEstimate, value: L.batUnavailableEstimate, tone: nil, missing: true)
        }

        let power = readout("power", L.batBatteryPower, powerText(d), tone: d.powerW.flatMap(directionTone))
        let context: String
        switch d.powerW {
        case nil: context = L.batPowerUnknown
        case let w? where w > 0: context = L.batPowerInto
        case let w? where w < 0: context = L.batPowerOut
        default: context = L.batPowerIdle
        }

        var adapter: BatteryAdapterModel?
        if d.externalConnected, let a = d.adapter {
            let profiles = a.pdProfiles.sorted { $0.index < $1.index }.map { p -> BatteryPDMark in
                let v = Double(p.maxVoltageMV) / 1000
                let amps = Double(p.maxCurrentMA) / 1000
                return BatteryPDMark(
                    voltage: L.batteryVolts(fmtNum(v, decimals: p.maxVoltageMV % 1000 == 0 ? 0 : 1)),
                    current: L.batAmps(fmtNum(amps, decimals: p.maxCurrentMA % 1000 == 0 ? 0 : 2)),
                    selected: p.index == a.selectedProfileIndex)
            }
            adapter = BatteryAdapterModel(
                name: a.name ?? a.adapterDescription ?? L.batteryAdapterUsbC(a.watts ?? 0),
                rating: a.watts.map { L.batteryWatts(fmtGrouped($0)) }, profiles: profiles)
        }

        let signals = [
            BatterySignal(id: "adapter", label: L.batAdapterLamp, lit: d.externalConnected,
                          state: d.externalConnected ? L.batAdapterOn : L.batAdapterOff),
            BatterySignal(id: "charge", label: L.batChargeLamp, lit: d.isCharging,
                          state: d.isCharging ? L.batPackActive
                              : (d.externalConnected && d.fullyCharged ? L.batPackComplete : L.batPackInactive)),
        ]
        let cells = d.cellVoltagesMV.enumerated().map { n, mV in
            BatteryReadout(id: "cell\(n + 1)", label: L.batCell(n + 1),
                           value: L.batteryVolts(fmtNum(Double(mV) / 1000, decimals: 3)), tone: nil, missing: false)
        }
        let pack = [
            readout("current", L.batteryLabelCurrent, currentText(d), tone: d.amperageMA.flatMap { directionTone(Double($0)) }),
            readout("voltage", L.batteryLabelVoltage, voltageText(d)),
            readout("temperature", L.batteryLabelTemperature, temperatureText(d)),
        ]
        return BatteryLiveModel(charge: charge, eta: eta, power: power, powerContext: context, adapter: adapter,
                                signals: signals, cells: cells, pack: pack, lowPowerMode: d.lowPowerMode,
                                showsNoCells: d.cellVoltagesMV.isEmpty)
    }

    // MARK: Capacity and health

    @MainActor private static func capacityModel(
        _ d: BatteryDetail, hp: MacShownHealth?, controllerSource: Bool, hpText: String?, healthTone: BatteryTone, condText: String?,
        condTone: BatteryTone, isLive: Bool, lastGood: Date?
    ) -> BatteryCapacityModel {
        let maxMAh = d.maxCapacityMAh ?? 0
        let designMAh = d.designCapacityMAh ?? 0
        let charge = (d.currentCapacityMAh ?? -1) >= 0 ? d.currentCapacityMAh : nil

        var scale: BatteryScaleModel?
        if maxMAh > 0 && designMAh > 0 {
            let end = Double(max(maxMAh, designMAh, charge ?? 0))
            scale = BatteryScaleModel(
                tone: healthTone, fillEnd: Double(min(maxMAh, designMAh)) / end,
                extensionEnd: maxMAh > designMAh ? Double(maxMAh) / end : nil,
                design: Double(designMAh) / end, charge: charge.map { Double($0) / end })
        }
        var chargeCaption: BatteryCaption?
        if let c = charge {
            let label = isLive ? L.batChargeNow : (lastGood.map { L.batChargeAt(CPUPageModel.hhmmss($0)) } ?? L.batChargeSaved)
            chargeCaption = BatteryCaption(label: label, value: L.batMAh(fmtGrouped(c)))
        }
        var cycleLimit: String?
        if d.cycleCount != nil, let limit = d.designCycleCount, limit > 0 { cycleLimit = L.batCyclesOf(fmtGrouped(limit)) }

        return BatteryCapacityModel(
            health: hpText.map { L.homePercent($0) } ?? dash, healthTone: healthTone, healthMissing: hp == nil,
            wearLabel: healthTone == .amber ? L.batReducedCapacity : nil,
            source: hp == nil ? nil : (controllerSource ? L.batSourceController : L.batSourceMacOS),
            cycles: d.cycleCount.map { fmtGrouped($0) } ?? dash, cycleLimit: cycleLimit,
            maximum: maxMAh > 0 ? fmtGrouped(maxMAh) : nil, condition: condText ?? L.batConditionUnknown,
            conditionTone: isLive ? condTone : .neutral, conditionLive: isLive && condText != nil,
            showsSettings: healthTone == .amber || healthTone == .hot, scale: scale,
            designCaption: designMAh > 0 ? BatteryCaption(label: L.batScaleDesign, value: L.batMAh(fmtGrouped(designMAh))) : nil,
            chargeCaption: chargeCaption)
    }

    // MARK: Battery in use: monthly history

    private static let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    /// Month-name formatters, built once per language (a formatter is costly to create and the page refreshes every 3 s).
    @MainActor private static var monthFormatters: (locale: String, full: DateFormatter, short: DateFormatter)?

    @MainActor private static func monthFormatters(_ locale: String) -> (full: DateFormatter, short: DateFormatter) {
        if let c = monthFormatters, c.locale == locale { return (c.full, c.short) }
        func make(_ template: String) -> DateFormatter {
            let df = DateFormatter()
            df.locale = Locale(identifier: locale)
            df.timeZone = TimeZone(identifier: "UTC")
            df.setLocalizedDateFormatFromTemplate(template)
            return df
        }
        let f = (full: make("yLLLL"), short: make("LLL"))
        monthFormatters = (locale, f.full, f.short)
        return f
    }

    /// Cheap identity of a daily history: the count and the newest entry (the store appends, and updates today's entry).
    /// The cache keeps this and the derived model only, never the entries (`historyCache` once retained the whole array).
    struct HistoryFingerprint: Equatable {
        var count: Int, lastDate: String?, lastPct: Int?, lastCycles: Int?, locale: String

        init(_ entries: [MacHistoryEntry], locale: String) {
            count = entries.count
            lastDate = entries.last?.date
            lastPct = entries.last?.battery_pct
            lastCycles = entries.last?.cycles
            self.locale = locale
        }
    }

    /// The last history model with the fingerprint of its input: unchanged history and language → no rescan.
    @MainActor private static var historyCache: (key: HistoryFingerprint, model: BatteryHistoryModel?)?

    @MainActor static func historyModel(_ entries: [MacHistoryEntry]) -> BatteryHistoryModel? {
        let locale = L10nStore.shared.language.localeIdentifier
        let key = HistoryFingerprint(entries, locale: locale)
        if let c = historyCache, c.key == key { return c.model }
        let model = buildHistoryModel(entries, locale: locale)
        historyCache = (key, model)
        return model
    }

    /// Monthly means of the stored daily health (newest four months), as the mockup's trend: x by real month-start
    /// dates, y on a 1/2/5/10 stepped axis, runs split where a calendar month is missing.
    @MainActor private static func buildHistoryModel(_ entries: [MacHistoryEntry], locale: String) -> BatteryHistoryModel? {
        let monthly = monthlyCapacity(entries).reversed().compactMap { m -> (month: String, mean: Double, index: Int, date: Date)? in
            guard let ym = yearMonth(m.month),
                  let date = utc.date(from: DateComponents(year: ym.y, month: ym.m, day: 1)) else { return nil }
            return (m.month, m.mean, ym.y * 12 + ym.m, date)
        }
        guard let first = monthly.first, let last = monthly.last else { return nil }
        let span = last.index - first.index
        let total = last.date.timeIntervalSince(first.date)

        let values = monthly.map(\.mean)
        let lo = values.min()!, hi = values.max()!
        var pad = (hi - lo) * 0.1
        if pad == 0 { pad = 1 }
        let rawStep = (hi - lo + 2 * pad) / 4
        let power = pow(10, floor(log10(rawStep)))
        let step = max(1, [1.0, 2, 5, 10].map { $0 * power }.first { $0 >= rawStep } ?? 10 * power)
        let low = floor((lo - pad) / step) * step
        let high = ceil((hi + pad) / step) * step
        func y(_ v: Double) -> Double { (high - v) / (high - low) }

        // An integer count bounds the loop whatever the values are (at most 0...100 after validation: ≤ 101 ticks).
        var ticks: [BatteryTick] = []
        let tickCount = max(1, min(Int(((high - low) / step).rounded()) + 1, 101))
        for n in 0..<tickCount {
            let v = high - Double(n) * step
            ticks.append(BatteryTick(text: L.homePercent(fmtNum(v, decimals: 0)), y: y(v)))
        }

        var runs: [[Int]] = []
        for (n, m) in monthly.enumerated() {
            if n > 0, m.index - monthly[n - 1].index <= 1 { runs[runs.count - 1].append(n) } else { runs.append([n]) }
        }
        let (full, short) = monthFormatters(locale)
        var points: [BatteryHistoryPoint] = []
        for (n, m) in monthly.enumerated() {
            let single = runs.first { $0.contains(n) }?.count == 1
            points.append(BatteryHistoryPoint(
                month: m.month, x: span == 0 ? 0.5 : m.date.timeIntervalSince(first.date) / total, y: y(m.mean),
                valueText: L.homePercent(fmtNum(m.mean, decimals: isWhole(m.mean) ? 0 : 1)),
                fullMonth: full.string(from: m.date), shortMonth: short.string(from: m.date), single: single))
        }

        var delta: String?, period: String?, notEnough: String?
        if monthly.count >= 2 {
            let dlt = ((last.mean - first.mean) * 10).rounded() / 10
            let sign = dlt < 0 ? "\u{2212}" : (dlt > 0 ? "+" : "")
            delta = sign + fmtNum(abs(dlt), decimals: isWhole(dlt) ? 0 : 1)
            period = L.batOverMonths(span)
        } else {
            notEnough = L.batHistoryNotEnough
        }
        return BatteryHistoryModel(points: points, runs: runs, ticks: ticks, delta: delta, period: period, notEnough: notEnough)
    }

    // MARK: Technical details

    @MainActor private static func detailsModel(_ d: BatteryDetail, isLive: Bool) -> BatteryDetailsModel? {
        var charger: String?
        if isLive, d.externalConnected, d.isCharging, let mA = d.charger?.chargingCurrentMA, mA > 0 {
            charger = L.batMA(fmtGrouped(mA))
        }

        var lifetime: BatteryLifetimeModel?
        if let l = d.lifetime {
            var m = BatteryLifetimeModel()
            if let mn = l.minTemperatureC, let av = l.avgTemperatureC, let mx = l.maxTemperatureC {
                m.tempMin = L.batteryCelsius(fmtNum(Double(mn), decimals: 0))
                m.tempAvg = L.batteryCelsius(fmtNum(av, decimals: 0))
                m.tempMax = L.batteryCelsius(fmtNum(Double(mx), decimals: 0))
                // D22: the proportional track needs min <= avg <= max and max > min; otherwise the three values as text.
                if Double(mn) <= av && av <= Double(mx) && mx > mn {
                    m.avgFraction = (av - Double(mn)) / Double(mx - mn)
                } else {
                    m.tempsText = L.batteryLifetimeTempValue(mn, fmtNum(av, decimals: 0), mx)
                }
            }
            m.peakCharge = l.maxChargeCurrentMA.map { L.batMA(fmtGrouped($0)) }
            m.peakDischarge = l.maxDischargeCurrentMA.map { L.batMA(fmtGrouped($0)) }
            if let mn = l.minPackVoltageMV, let mx = l.maxPackVoltageMV {
                m.voltageRange = L.batteryLifetimeVoltageRange(fmtNum(Double(mn) / 1000, decimals: 1), fmtNum(Double(mx) / 1000, decimals: 1))
            }
            m.hours = l.totalOperatingTimeH.map { "≈ " + L.batHours(fmtGrouped($0)) }
            lifetime = m
        }

        let passport = passportModel(d)

        if charger == nil && lifetime == nil && passport == nil { return nil }
        return BatteryDetailsModel(chargerCurrent: charger, lifetime: lifetime, passport: passport)
    }

    /// What the passport is made from: the cached model is reused while these (and the language) stay equal.
    struct PassportKey: Equatable {
        var manufacturerCode: String?
        var mfgCode: String?
        var mfgYear: Int?
        var mfgWeek: Int?
        var serial: String?
        var locale: String
    }
    @MainActor private static var passportCache: (key: PassportKey, model: BatteryPassportModel?)?

    /// The passport is formatted only when its input changes (the page refreshes every 3 s; the manufacture date needs a
    /// `DateFormatter`).
    @MainActor private static func passportModel(_ d: BatteryDetail) -> BatteryPassportModel? {
        let key = PassportKey(manufacturerCode: d.manufacturerCode, mfgCode: d.mfgCode, mfgYear: d.mfgYear, mfgWeek: d.mfgWeek,
                              serial: d.serial, locale: L10nStore.shared.language.localeIdentifier)
        if let c = passportCache, c.key == key { return c.model }
        let model = buildPassport(d)
        passportCache = (key, model)
        return model
    }

    @MainActor private static func buildPassport(_ d: BatteryDetail) -> BatteryPassportModel? {
        var passport = BatteryPassportModel()
        passport.manufacturer = d.manufacturerCode.map { manufacturerNames[$0] ?? $0 }
        if let code = d.mfgCode {
            if let y = d.mfgYear, let w = d.mfgWeek, let month = mfgMonth(year: y, week: w) {
                passport.date = month
                passport.code = L.batCode(code)
            } else {
                passport.date = code
            }
        }
        if let s = d.serial {
            let masked = IdentifierMask.serial(s)
            if !masked.isEmpty {
                passport.serialMasked = masked
                passport.serialFull = s.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let hasPassport = passport.manufacturer != nil || passport.date != nil || passport.serialMasked != nil
        return hasPassport ? passport : nil
    }

    // MARK: Helpers

    /// Explicit sign: "+" for positive, U+2212 for negative, none for zero.
    static func signed(_ s: String, _ v: Double) -> String {
        v > 0 ? "+" + s : (v < 0 ? "\u{2212}" + s : s)
    }

    static let manufacturerNames: [String: String] = [
        "ATL": "Amperex (ATL)", "SMP": "Simplo (SMP)", "LGC": "LG Chem (LGC)", "SDI": "Samsung SDI",
    ]

    /// ISO-8601 week → Monday → "Mar 2024" (or the Russian equivalent); `fullMonth` gives "March 2024" (the Russian equivalent, standalone month name). nil when the date cannot be built.
    @MainActor static func mfgMonth(year: Int, week: Int, fullMonth: Bool = false) -> String? {
        var comps = DateComponents()
        comps.weekOfYear = week
        comps.yearForWeekOfYear = year
        comps.weekday = 2 // Monday
        let cal = Calendar(identifier: .iso8601)
        guard let date = cal.date(from: comps) else { return nil }
        let df = DateFormatter()
        df.locale = Locale(identifier: L10nStore.shared.language.localeIdentifier)
        df.dateFormat = fullMonth ? "LLLL yyyy" : "LLL yyyy"
        return df.string(from: date)
    }

    // MARK: Helpers (kept)

    @MainActor static func fmtMinutes(_ m: Int) -> String {
        m < 60 ? L.batteryMinutes(m % 60) : L.batteryHoursMinutes(m / 60, m % 60)
    }

    /// `system_profiler` Condition in the app's language; unknown non-empty strings are shown as macOS reports them.
    @MainActor static func conditionText(_ raw: String?) -> String? {
        guard let c = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty else { return nil }
        switch c {
        case "Normal": return L.batConditionNormal
        case "Service Recommended": return L.batConditionService
        case "Replace Soon": return L.batConditionReplaceSoon
        case "Replace Now": return L.batConditionReplaceNow
        case "Check Battery": return L.batConditionCheck
        default: return c
        }
    }

    static func symbol(percent: Int?, charging: Bool) -> String {
        if charging { return "battery.100percent.bolt" }
        guard let p = percent else { return "battery.75percent" }
        if p >= 88 { return "battery.100percent" }
        if p >= 63 { return "battery.75percent" }
        if p >= 38 { return "battery.50percent" }
        if p >= 13 { return "battery.25percent" }
        return "battery.0percent"
    }

    // MARK: Capacity history

    static func monthlyCapacity(_ entries: [MacHistoryEntry]) -> [(month: String, mean: Double)] {
        // The stored file is outside input: a percentage outside 0...100 is dropped before it reaches a mean (and the
        // axis); a month key that is not "YYYY-MM" is dropped before the newest four are taken.
        var sums: [String: (sum: Int, n: Int)] = [:]
        for e in entries {
            guard let pct = e.battery_pct, (0...100).contains(pct) else { continue }
            let m = String(e.date.prefix(7))
            guard yearMonth(m) != nil else { continue }
            let cur = sums[m] ?? (0, 0)
            sums[m] = (cur.sum + pct, cur.n + 1)
        }
        return sums.map { (month: $0.key, mean: Double($0.value.sum) / Double($0.value.n)) }
            .sorted { $0.month > $1.month }
            .prefix(4).map { $0 }
    }

    private static func yearMonth(_ s: String) -> (y: Int, m: Int)? {
        let parts = s.split(separator: "-")
        func digits(_ p: Substring, _ n: Int) -> Bool { p.count == n && p.allSatisfy { $0 >= "0" && $0 <= "9" } }
        guard parts.count == 2, digits(parts[0], 4), digits(parts[1], 2),
              let y = Int(parts[0]), let m = Int(parts[1]), (1...12).contains(m) else { return nil }
        return (y, m)
    }
}
