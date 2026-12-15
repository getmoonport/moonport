// Engine/SocPageModel.swift
// SOC-DETAILS 1.6: pure view models for what the SoC redesign added to the page: the page-bar readout chip, the
// user/system/idle split, the load average, the CPU cores card, the top-GPU list and the 2-minute chart series.
// Foundation only; the views render what these return. `CPUPageModel.make` keeps the CPU/GPU heroes, the tag,
// the sub line and the failure note.
import Foundation
import CoreGraphics

// MARK: - Page-bar readout chip (design 7.3, 7.12)

struct SocReadout: Equatable {
    struct Temperature: Equatable {
        let value: String          // "58 °C"
        let zone: Int              // 0 normal, 1 warm, 2 hot (hot = thermal state fair or above, see CPULoad.socLevel)
        let markerX: Double        // 0...1 on the gauge track
        let word: String?          // "warm" / "hot", nil in the normal zone
    }
    struct Thermal: Equatable {
        let word: String           // "normal"
        let full: String           // "thermal: normal"
        let text: String           // what the segment shows: the word below 1000 pt, else the full text
        let step: Int              // 0...3 on the four-step rail
        let tone: CPUNoteTone
        let help: String           // the app's existing long thermal text
    }
    struct Power: Equatable {
        let prefix: String?        // "Mac"; dropped when the bar is narrow and the state tag is visible
        let value: String          // "6.8 W" or "—"
        let help: String
        let available: Bool
    }

    let temperature: Temperature?
    let thermal: Thermal?
    let power: Power

    /// The gauge scale, the ONE copy (CHIP-TEMP-THRESHOLDS): 30 to 110 °C, so the measured peak of 109.8 °C fits.
    /// `SocTemperatureGauge` takes its zone boundary from `warmMarkerX` and its marker from `markerX`.
    static let gaugeLowC = 30
    static let gaugeHighC = 110
    /// Position of a reading on the scale: x = clamp((t − 30) / 80, 0, 1).
    static func markerX(celsius: Int) -> Double {
        min(1, max(0, Double(celsius - gaugeLowC) / Double(gaugeHighC - gaugeLowC)))
    }
    /// The normal / warm boundary (`CPULoad.socWarmC`) on the scale: 0.875.
    static var warmMarkerX: Double { markerX(celsius: CPULoad.socWarmC) }

    /// Shortening order (owner decision 2026-11-05): below 1000 pt the thermal segment shows the word only; below
    /// 1000 pt with the state tag visible the power segment also loses its "Mac" prefix (the sub line then drops
    /// "updates every N s" through `CPUPageModel`). The power segment is never dropped.
    @MainActor static func make(socTempC: Int?, thermal: ThermalLevel?, powerW: Double?, narrow: Bool, tagVisible: Bool) -> SocReadout {
        var temperature: Temperature? = nil
        if let t = socTempC {
            let level = CPULoad.socLevel(t, thermal: thermal)
            let zone = level == .hot ? 2 : (level == .warm ? 1 : 0)
            temperature = Temperature(value: "\(t) °C", zone: zone, markerX: markerX(celsius: t),
                                      word: zone == 2 ? L.cpuSocHot : (zone == 1 ? L.cpuSocWarm : nil))
        }
        var thermalSegment: Thermal? = nil
        if let th = thermal {
            let word: String, full: String, help: String, step: Int, tone: CPUNoteTone
            switch th {
            case .nominal:  word = L.cpuThermalWordNominal;  full = L.cpuThermalNominal;  help = L.cpuThermalHelpNominal;  step = 0; tone = .green
            case .fair:     word = L.cpuThermalWordFair;     full = L.cpuThermalFair;     help = L.cpuThermalHelpFair;     step = 1; tone = .neutral
            case .serious:  word = L.cpuThermalWordSerious;  full = L.cpuThermalSerious;  help = L.cpuThermalHelpSerious;  step = 2; tone = .amber
            case .critical: word = L.cpuThermalWordCritical; full = L.cpuThermalCritical; help = L.cpuThermalHelpCritical; step = 3; tone = .hot
            }
            thermalSegment = Thermal(word: word, full: full, text: narrow ? word : full, step: step, tone: tone, help: help)
        }
        let power: Power
        if let w = powerW {
            power = Power(prefix: (narrow && tagVisible) ? nil : L.socPowerPrefix,
                          value: L.socWatts(fmtFixed(w, decimals: SocDisplay.powerDecimals)), help: L.socPowerLabel, available: true)
        } else {
            power = Power(prefix: (narrow && tagVisible) ? nil : L.socPowerPrefix,
                          value: "—", help: L.socPowerUnavailable, available: false)
        }
        return SocReadout(temperature: temperature, thermal: thermalSegment, power: power)
    }
}

// MARK: - User / system / idle (3.3)

struct SocSplit: Equatable {
    let user: String
    let system: String
    let idle: String
    /// 0...1 shares for the stacked bar; 0 when there is no reading.
    let userFraction: Double
    let systemFraction: Double
    let idleFraction: Double

    /// 1 decimal each, "—" when the CPU reading is missing. The sum is not forced to 100.
    @MainActor static func make(cpu: CPUUsage?) -> SocSplit {
        guard let cpu else { return SocSplit(user: "—", system: "—", idle: "—", userFraction: 0, systemFraction: 0, idleFraction: 0) }
        func text(_ v: Double) -> String { L.homePercent(fmtFixed(v, decimals: SocDisplay.splitDecimals)) }
        // The bar follows the shown value, so `SocSplit ==` changes exactly when a text changes (Stage 5a, D39).
        func fraction(_ v: Double) -> Double { min(1, max(0, SocDisplay.rounded(v, decimals: SocDisplay.splitDecimals) / 100)) }
        return SocSplit(user: text(cpu.user), system: text(cpu.sys), idle: text(cpu.idle),
                        userFraction: fraction(cpu.user), systemFraction: fraction(cpu.sys), idleFraction: fraction(cpu.idle))
    }
}

// MARK: - Load average (3.2)

struct SocLoadAverage: Equatable {
    let one: String
    let five: String
    let fifteen: String
    let available: Bool

    /// 2 decimals each, "—" for all three when the reading is missing.
    @MainActor static func make(load: [Double]?) -> SocLoadAverage {
        guard let l = load, l.count == 3 else { return SocLoadAverage(one: "—", five: "—", fifteen: "—", available: false) }
        let labels = l.map { SocUsageScale.validTaskAverage($0) ? fmtFixed($0, decimals: 2) : "—" }
        return SocLoadAverage(one: labels[0], five: labels[1], fifteen: labels[2],
                              available: l.contains(where: SocUsageScale.validTaskAverage))
    }
}

enum SocUsageScale {
    static func validTaskAverage(_ value: Double) -> Bool { value.isFinite && value >= 0 }

    static func tasks(values: [Double], cores: Int) -> Int? {
        guard let highest = values.filter(validTaskAverage).max(),
              let ceiling = Int(exactly: highest.rounded(.up)) else { return nil }
        let extent = max(cores, ceiling)
        return extent > 0 ? extent : nil
    }

    static func validClientShare(_ value: Double) -> Bool { value.isFinite && (0...101).contains(value) }

    static func clients(shares: [Double?]) -> Double? {
        guard let highest = shares.compactMap({ $0 }).filter(validClientShare).max() else { return nil }
        return [1, 10, 100, 101].first { $0 >= highest }
    }

    static func clientMarker(share: Double?, scale: Double?) -> Double? {
        guard let share, validClientShare(share), (share * 10).rounded() > 0,
              let scale, scale.isFinite, scale >= share else { return nil }
        return share / scale
    }
}

enum SocGroupSummary {
    static func mean(_ loads: [Double?]) -> Double? {
        guard !loads.isEmpty else { return nil }
        var total = 0.0
        for load in loads {
            guard let load, load.isFinite, (0...100).contains(load) else { return nil }
            total += load
        }
        return total / Double(loads.count)
    }

    static func wholePercent(_ mean: Double) -> Int {
        Int(mean.rounded(.toNearestOrAwayFromZero))
    }
}

// MARK: - CPU cores card (design 7.5)

struct SocCoresCardModel: Equatable {
    struct Cell: Equatable, Identifiable {
        let id: String             // "P1"; "1" in a group of unknown type
        let valueText: String      // "63 %", "—" (a core with no elapsed ticks), "" (not yet, or the call failed)
        let fraction: Double       // 0...1, 0 without a value
    }

    // Pure pieces used by the per-cell views (each view computes only its own text).

    @MainActor static func caption(loadFailed: Bool) -> String { loadFailed ? L.gpuNotAvailable : L.socLoadPerCore }

    /// "P1" for the first core of the Performance group; "1" in a group of unknown type. `index` is zero-based.
    static func cellID(groupName: String?, index n: Int) -> String {
        let letter = groupName?.first.map { String($0).uppercased() }
        return (letter ?? "") + String(n + 1)
    }

    @MainActor static func cell(id: String, load: Int?, loadFailed: Bool, hasReading: Bool) -> Cell {
        if let load {
            return Cell(id: id, valueText: L.homePercent("\(load)"), fraction: min(1, max(0, Double(load) / 100)))
        }
        return Cell(id: id, valueText: (loadFailed || !hasReading) ? "" : "—", fraction: 0)
    }

    /// "Performance · 4".
    @MainActor static func heading(_ group: CoreGroup) -> String { typeName(group.name) + " · \(group.count)" }

    @MainActor static func frequency(_ f: FrequencyState) -> (text: String, isValue: Bool, help: String?) {
        switch f {
        case .notYet: return ("—", false, nil)
        case .unavailable: return ("—", false, L.gpuNotAvailable)
        case .idle: return (L.socFrequencyIdle, false, L.socFrequencyHelp)
        case .mhz(let mhz):
            return (L.socGHz(fmtFixed(mhz / 1000, decimals: SocDisplay.ghzDecimals)), true, L.socFrequencyHelp)
        }
    }

    /// Hue by the system's name, not by position: Performance 0, Efficiency 1, any other name 2, unknown type 0.
    static func hue(forName name: String?) -> Int {
        switch name {
        case nil: return 0
        case "Performance": return 0
        case "Efficiency": return 1
        default: return 2
        }
    }

    /// The two names the system gives every Apple silicon chip are translated (design 9: "Performance ·
    /// 4"); any other name is shown as the system gives it (3.1), nil is a group of unknown type.
    @MainActor static func typeName(_ name: String?) -> String {
        guard let name else { return L.socCoresUnknown }
        switch name {
        case "Performance": return L.socCoreTypePerformance
        case "Efficiency": return L.socCoreTypeEfficiency
        default: return name
        }
    }

    /// Design 7.5: with `fit = max(1, floor((A + 12) / 108))`, `n ≤ fit` → one row of `n`; otherwise balanced rows of
    /// `ceil(n / ceil(n / fit))` columns. `A` is the cells area width in points. No upper limit on `n`.
    static func columns(count n: Int, cellsArea A: CGFloat) -> Int {
        guard n > 0 else { return 1 }
        let fit = max(1, Int(((A + 12) / 108).rounded(.down)))
        if n <= fit { return n }
        let rows = Int((Double(n) / Double(fit)).rounded(.up))
        return Int((Double(n) / Double(rows)).rounded(.up))
    }
}

// MARK: - Top GPU processes (design 7.4)

struct SocGPUListModel: Equatable {
    struct Row: Equatable, Identifiable {
        let id: Int32              // pid
        let name: String
        let valueText: String      // "0.2 %", "0.0 %", "—"
        let muted: Bool            // "0.0 %" and "—"
        let fraction: Double       // share / 100, 0 for "—"
    }

    /// "8 GPU cores · top by GPU", or "top by GPU" when the core count is unknown.
    @MainActor static func caption(coreCount: Int?) -> String {
        coreCount.flatMap { $0 > 0 ? "\(L.socGPUCores($0)) · \(L.socTopByGPU)" : nil } ?? L.socTopByGPU
    }

    @MainActor static func row(_ r: GPUProcessRow) -> Row {
        guard let share = r.sharePct, SocUsageScale.validClientShare(share) else {
            return Row(id: r.id, name: r.name, valueText: "—", muted: true, fraction: 0)
        }
        let text = fmtFixed(share, decimals: SocDisplay.shareDecimals)
        let zero = fmtFixed(0, decimals: SocDisplay.shareDecimals)
        return Row(id: r.id, name: r.name, valueText: L.homePercent(text), muted: text == zero,
                   fraction: min(1, max(0, share / 100)))
    }
}

// MARK: - 2-minute chart series (3.7, D5-D8)

struct SocChartPoint: Equatable {
    let t: Date
    let v: Double
}

/// One unbroken run of samples of one series. A run of one sample is drawn as a dot.
struct SocChartSegment: Equatable, Identifiable {
    let id: String                 // "cpu-0", "gpu-2": unique per run so Charts never joins across a gap
    let points: [SocChartPoint]
    var isDot: Bool { points.count == 1 }
}

enum SocChartState: Equatable { case collecting, partial, full, gpuMissing, unavailable }

struct SocChartSeries: Equatable {
    let windowStart: Date
    let windowEnd: Date
    let cpu: [SocChartSegment]
    let gpu: [SocChartSegment]
    let state: SocChartState
    /// −2 min, −1 min, now.
    let xLabels: [String]
    var timeline: [SocHistoryTimeline.Point] = []
}

enum SocHistoryTimeline {
    struct Point: Equatable {
        let sample: SocChartSample
        let breakCPU: Bool
        let breakGPU: Bool
    }

    static func points(cpu: [(Date, Double)], gpu: [(Date, Int?)], now: Date, interval: Int) -> [Point] {
        let start = now.addingTimeInterval(-SocChartModel.windowSeconds)
        func retained<Value>(_ input: [(Date, Value)]) -> [Date: Value] {
            var indexed: [Date: Value] = [:]
            for (date, value) in input where (start...now).contains(date) {
                indexed.updateValue(value, forKey: date)
            }
            let dates = indexed.keys.sorted().suffix(AppModel.historyLimit)
            return Dictionary(uniqueKeysWithValues: dates.map { ($0, indexed[$0]!) })
        }
        let cpuAt = retained(cpu), gpuAt = retained(gpu)
        let gap = SocChartModel.gapIntervals * Double(max(1, interval))
        var previous: SocChartSample?
        return Set(cpuAt.keys).union(gpuAt.keys).sorted().map { date in
            let sample = SocChartSample(t: date, cpu: cpuAt[date], gpu: (gpuAt[date] ?? nil).map(Double.init))
            let longGap = previous.map { date.timeIntervalSince($0.t) > gap } ?? true
            let point = Point(sample: sample,
                              breakCPU: longGap || previous?.cpu == nil || sample.cpu == nil,
                              breakGPU: longGap || previous?.gpu == nil || sample.gpu == nil)
            previous = sample
            return point
        }
    }

    static func nearest(to time: Date, in points: [SocChartSample]) -> SocChartSample? {
        points.min {
            let a = abs($0.t.timeIntervalSince(time)), b = abs($1.t.timeIntervalSince(time))
            return a == b ? $0.t < $1.t : a < b
        }
    }

    /// A replaced sample at the same timestamp invalidates the pin too.
    static func retainedPin(_ pin: SocChartSample?, in points: [SocChartSample]) -> SocChartSample? {
        pin.flatMap { points.contains($0) ? $0 : nil }
    }

    enum PinMove { case previous, next, first, last }

    static func movePin(_ pin: SocChartSample?, _ move: PinMove, in points: [SocChartSample]) -> SocChartSample? {
        guard let last = points.indices.last else { return nil }
        let index = pin.flatMap { points.firstIndex(of: $0) } ?? last
        switch move {
        case .previous: return points[max(0, index - 1)]
        case .next: return points[min(last, index + 1)]
        case .first: return points[0]
        case .last: return points[last]
        }
    }

    enum Side: Equatable { case left, right }
    struct Placement: Equatable { let side: Side; let originX: Double; let width: Double }

    static func placement(at x: Double, plot: ClosedRange<Double>, boxWidth: Double, previous: Side?) -> Placement {
        let position = min(plot.upperBound, max(plot.lowerBound, x))
        let left = position - plot.lowerBound, right = plot.upperBound - position
        let width = min(plot.upperBound - plot.lowerBound, max(0, boxWidth))
        let preferred = previous ?? (right >= left ? .right : .left)
        let available = preferred == .left ? left : right
        let opposite = preferred == .left ? right : left
        let side: Side = available < width + 12 && opposite > available
            ? (preferred == .left ? .right : .left) : preferred
        let proposed = side == .left ? position - width - 12 : position + 12
        return Placement(side: side, originX: min(plot.upperBound - width, max(plot.lowerBound, proposed)), width: width)
    }
}

enum SocChartModel {
    static let windowSeconds: TimeInterval = 120
    /// D7: a sample later than this many intervals after the previous one starts a new segment.
    static let gapIntervals = 2.5

    /// - Window: `now − 120 s ... now`, both ends inclusive; samples outside it are dropped (D5). Samples sit at their
    ///   real timestamps, whatever the interval was when they were taken.
    /// - A segment breaks when the gap to the previous sample exceeds `2.5 × interval`, or at a nil value (D7); a nil
    ///   breaks only its own series.
    /// - State: fewer than 2 sample instants → `.collecting`; no CPU and no GPU value → `.unavailable`; no GPU value →
    ///   `.gpuMissing`; the oldest sample more than one interval after the window start → `.partial`; else `.full`.
    @MainActor static func series(cpu: [(Date, Double)], gpu: [(Date, Int?)], now: Date, interval: Int) -> SocChartSeries {
        let start = now.addingTimeInterval(-windowSeconds)
        let maxGap = gapIntervals * Double(max(1, interval))
        let timeline = SocHistoryTimeline.points(cpu: cpu, gpu: gpu, now: now, interval: interval)
        let samples = timeline.map(\.sample)
        let cpuSamples = samples.map { (t: $0.t, v: $0.cpu) }
        let gpuSamples = samples.map { (t: $0.t, v: $0.gpu) }

        let hasCPU = samples.contains { $0.cpu != nil }
        let hasGPU = samples.contains { $0.gpu != nil }
        let state: SocChartState
        if samples.count < 2 { state = .collecting }
        else if !hasCPU && !hasGPU { state = .unavailable }
        else if !hasGPU { state = .gpuMissing }
        else if let oldest = samples.first?.t, oldest > start.addingTimeInterval(Double(max(1, interval))) { state = .partial }
        else { state = .full }

        return SocChartSeries(windowStart: start, windowEnd: now,
                              cpu: segments(cpuSamples, maxGap: maxGap, prefix: "cpu"),
                              gpu: segments(gpuSamples, maxGap: maxGap, prefix: "gpu"),
                              state: state,
                              xLabels: [L.socChartMinus2, L.socChartMinus1, L.socChartNow],
                              timeline: timeline)
    }

    /// Pure. `samples` sorted by time.
    static func segments(_ samples: [(t: Date, v: Double?)], maxGap: TimeInterval, prefix: String) -> [SocChartSegment] {
        var out: [SocChartSegment] = []
        var run: [SocChartPoint] = []
        var lastT: Date? = nil
        func close() {
            if !run.isEmpty { out.append(SocChartSegment(id: "\(prefix)-\(out.count)", points: run)) }
            run = []
        }
        for s in samples {
            if let last = lastT, s.t.timeIntervalSince(last) > maxGap { close() }
            lastT = s.t
            guard let v = s.v else { close(); continue }
            run.append(SocChartPoint(t: s.t, v: v))
        }
        close()
        return out
    }
}

// MARK: - Chart hover samples (3.7, D9)

/// One instant of the hover: the sample the pointer snaps to. A series without a value at that instant is nil.
struct SocChartSample: Equatable {
    let t: Date
    let cpu: Double?
    let gpu: Double?
}

/// The three tooltip lines of one sample (D9): time `HH:mm:ss`, then CPU and GPU, "—" for an absent value.
struct SocChartTooltipText: Equatable {
    let time: String
    let cpu: String
    let gpu: String
    let cpuAbsent: Bool
    let gpuAbsent: Bool
}

extension SocChartSeries {
    /// One entry per instant that has a CPU or a GPU value, time ascending (the x positions the hover snaps to). Empty
    /// while the chart shows no marks (`.collecting`, `.unavailable`).
    var hoverSamples: [SocChartSample] {
        guard state != .collecting, state != .unavailable else { return [] }
        if !timeline.isEmpty { return timeline.map(\.sample) }
        var cpuAt: [Date: Double] = [:], gpuAt: [Date: Double] = [:]
        for s in cpu { for p in s.points { cpuAt[p.t] = p.v } }
        for s in gpu { for p in s.points { gpuAt[p.t] = p.v } }
        let instants = Set(cpuAt.keys).union(gpuAt.keys).sorted()
        return instants.map { SocChartSample(t: $0, cpu: cpuAt[$0], gpu: gpuAt[$0]) }
    }
}

extension SocChartModel {
    /// CPU with one decimal ("14.2 %"), GPU as a whole number ("23 %"), through the app's percent format.
    @MainActor static func tooltipText(_ s: SocChartSample) -> SocChartTooltipText {
        let dash = "—"
        return SocChartTooltipText(
            time: CPUPageModel.hhmmss(s.t),
            cpu: s.cpu.map { L.homePercent(fmtFixed($0, decimals: 1)) } ?? dash,
            gpu: s.gpu.map { L.homePercent(String(Int($0.rounded()))) } ?? dash,
            cpuAbsent: s.cpu == nil, gpuAbsent: s.gpu == nil)
    }

    /// Index of the sample with the highest CPU value (first one on a tie); nil without a CPU value. The fixture pins
    /// the "near the top" hover on it.
    static func topCPUIndex(_ samples: [SocChartSample]) -> Int? {
        var best: Int?
        for (i, s) in samples.enumerated() {
            guard let v = s.cpu else { continue }
            if best == nil || v > (samples[best!].cpu ?? -1) { best = i }
        }
        return best
    }
}

/// The upper Usage region reads readiness while visible and retains the resulting layout.
struct SocChartReadiness {
    let collecting: Bool
    let hasGPU: Bool

    init(cpu: [(Date, Double)], gpu: [(Date, Int?)], now: Date) {
        let window = now.addingTimeInterval(-SocChartModel.windowSeconds)...now
        var first: Date?
        var hasSecond = false
        func record(_ date: Date) {
            if let first { hasSecond = hasSecond || date != first }
            else { first = date }
        }
        for (date, _) in cpu where window.contains(date) { record(date) }
        var seenGPU = Set<Date>()
        var validGPU = false
        for (date, value) in gpu.reversed() where window.contains(date) && seenGPU.insert(date).inserted {
            record(date)
            if value != nil { validGPU = true }
        }
        collecting = !hasSecond
        hasGPU = validGPU
    }
}

/// Reuse the prepared series across width, motion and view updates for the same inputs.
@MainActor
final class SocChartCache {
    private var cpu: [(Date, Double)] = []
    private var gpu: [(Date, Int?)] = []
    private var interval: Int?
    private(set) var series: SocChartSeries?

    func resolve(cpu: [(Date, Double)], gpu: [(Date, Int?)], now: Date, interval: Int) -> SocChartSeries {
        let labels = [L.socChartMinus2, L.socChartMinus1, L.socChartNow]
        if let series, series.windowEnd == now, series.xLabels == labels, self.interval == interval,
           self.cpu.elementsEqual(cpu, by: ==), self.gpu.elementsEqual(gpu, by: ==) {
            return series
        }
        let prepared = SocChartModel.series(cpu: cpu, gpu: gpu, now: now, interval: interval)
        self.cpu = cpu
        self.gpu = gpu
        self.interval = interval
        series = prepared
        return prepared
    }
}

extension AppModel {
    private var socChartTime: Date { now(or: gpuHistory.last?.0 ?? lastSampleAt) }

    var socChartReadiness: SocChartReadiness {
        SocChartReadiness(cpu: cpuHistory, gpu: gpuHistory, now: socChartTime)
    }

    /// Read by the mounted plot only.
    var socChartSeries: SocChartSeries {
        let sp = PerfSignposts.begin(PerfSignposts.cpuChartSeries)
        defer { sp.end() }
        return socChartCache.resolve(cpu: cpuHistory, gpu: gpuHistory, now: socChartTime,
                                     interval: settings.fastIntervalSeconds)
    }
}
