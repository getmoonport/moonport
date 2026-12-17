// Engine/CPUPageModel.swift
// REDESIGN-CPU: pure state, texts, tones and thresholds of the CPU page (handoff 03-cpu) and of the
// restyled Processes card. Foundation only; the views render what `CPUPageModel.make` returns.
import Foundation
import CoreGraphics

/// Which ProcEntry field ranks a process list — `.cpu` reads CPU%, `.mem` reads memory bytes (the
/// other field becomes the row's dimmer secondary annotation). `Hashable` so `DSSlidingSegmented<T>`
/// (Views/DesignSystem.swift) can track the current selection. Moved from Views/ProcessCards.swift.
enum Metric: Hashable, Sendable { case cpu, mem }

/// Mac SoC temperature level (HOME-LEFTOVERS): the one classification every SoC temperature display uses.
enum SocTempLevel: Equatable, Sendable { case normal, warm, hot }

/// THERMAL-STATE: macOS's own thermal state (ProcessInfo.thermalState), shown beside the SoC temperature.
/// Never converted into a throttling percentage.
enum ThermalLevel: Equatable, Sendable {
    case nominal, fair, serious, critical
    /// nil for a case added after this code was written (@unknown default).
    init?(_ s: ProcessInfo.ThermalState) {
        switch s {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: return nil
        }
    }
}

enum CPUNoteTone: Equatable { case green, neutral, amber, hot }

/// REDESIGN-CPU thresholds (03-cpu:20) and the high-load run tracker. High = ≥ 85 % for at least 60 s
/// (TRIAGE-THRESHOLDS-REVIEW D4).
enum CPULoad {
    static let highUsagePct: Double = 85
    /// SoC temperature rule, user decision 2026-12-06 (CHIP-TEMP-THRESHOLDS, replaces HOME-LEFTOVERS' 85 / 95 °C):
    /// warm from 100 °C. Hot is not a temperature: it is macOS's own thermal state at fair or above (on the measured
    /// M3 Air macOS went nominal -> fair at 102.7 °C and the chip peaked at 109.8 °C, so a temperature limit flagged
    /// ordinary heavy work). A temperature alone never gives hot, and a missing thermal state never gives hot. The ONLY
    /// SoC temperature rule in the app — the SoC page chip, the Home CPU chip and the Home SoC row all call `socLevel`.
    static let socWarmC = 100
    static func socLevel(_ celsius: Int, thermal: ThermalLevel?) -> SocTempLevel {
        switch thermal {
        case .fair?, .serious?, .critical?: return .hot
        case .nominal?, nil: return celsius >= socWarmC ? .warm : .normal
        }
    }
    /// A gap between two successful CPU samples longer than this restarts a high-load run (pause, sleep).
    static let maxSampleGap: TimeInterval = 30

    static func usage(_ c: CPUUsage) -> Double { c.user + c.sys }

    /// usage < highUsagePct → nil. Otherwise `previous` when it is non-nil AND previousSampleAt is non-nil
    /// AND now − previousSampleAt <= maxSampleGap; else `now`.
    static func nextHighSince(previous: Date?, previousSampleAt: Date?, usage: Double, at now: Date) -> Date? {
        guard usage >= highUsagePct else { return nil }
        if let previous, let previousSampleAt, now.timeIntervalSince(previousSampleAt) <= maxSampleGap {
            return previous
        }
        return now
    }

    /// High load as the CPU page and Home decide it: usage at or above the threshold and the run lasted a minute.
    static func isHigh(_ c: CPUUsage, since: Date?, now: Date) -> Bool {
        usage(c) >= highUsagePct && highMinutes(since: since, now: now) != nil
    }

    /// nil when since is nil or now − since < 60 s; else Int((now − since) / 60) (floor).
    static func highMinutes(since: Date?, now: Date) -> Int? {
        guard let since else { return nil }
        let elapsed = now.timeIntervalSince(since)
        guard elapsed >= 60 else { return nil }
        return Int(elapsed / 60)
    }
}

enum CPUPagePhase: Equatable { case loading, live, high, failed(BlockFailure, lastGoodAt: Date?) }
enum CPUTagKind: Equatable { case ok, high, loading, failed }

enum SocWarning {
    static func resolve(phase: BlockPhase, cpu: CPUUsage?, since: Date?, sampleAt: Date?) -> Int? {
        guard case .ok = phase, let cpu, let sampleAt, CPULoad.usage(cpu) >= CPULoad.highUsagePct else { return nil }
        return CPULoad.highMinutes(since: since, now: sampleAt)
    }
}

enum SocProcessMetrics {
    struct MemoryParts: Equatable {
        enum Unit { case megabytes, gigabytes }
        let value: Double
        let decimals: Int
        let unit: Unit
    }

    static func memoryParts(_ bytes: Int64?) -> MemoryParts? {
        guard let bytes, bytes >= 0 else { return nil }
        let mb = Double(bytes) / 1_048_576
        if mb >= 1024 { return MemoryParts(value: mb / 1024, decimals: 1, unit: .gigabytes) }
        return MemoryParts(value: mb, decimals: mb == mb.rounded() ? 0 : 1, unit: .megabytes)
    }

    static func value(_ row: ProcEntry, metric: Metric) -> Double? {
        let raw = metric == .cpu ? row.cpu : row.memBytes.map(Double.init)
        return raw.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }

    static func scale(_ rows: [ProcEntry], metric: Metric) -> Double? {
        rows.compactMap { value($0, metric: metric) }.max()
    }

    static func fraction(_ row: ProcEntry, metric: Metric, scale: Double?) -> Double? {
        guard let raw = value(row, metric: metric), raw > 0, let scale, scale >= raw else { return nil }
        return raw / scale
    }
}

struct SocProcessCover {
    let rank: SocRankState
    let detail: ProcDetail?
    let canQuit: Bool
    let canForce: Bool
    let quitting: Bool
    let loading: Bool
    let sampled: Bool
    let panel: SocRankPanel
    let outcome: (name: String, value: SocActionOutcome)?
    let showingSeedResult: Bool

    init(rank: SocRankState, sampled: Bool, panel: SocRankPanel, outcome: (name: String, value: SocActionOutcome)?,
         showingSeedResult: Bool, loading: Bool) {
        self.rank = rank.coverRank
        if let inspection = rank.inspection, rank.inspectedID == .verified(inspection.id) {
            detail = inspection.detail
            canQuit = inspection.canQuit
            canForce = inspection.canForce
        } else {
            detail = nil
            canQuit = false
            canForce = false
        }
        quitting = rank.request != nil
        self.loading = loading
        self.sampled = sampled
        self.panel = panel
        self.outcome = outcome
        self.showingSeedResult = showingSeedResult
    }
}

enum SocRankPanel: Equatable {
    case regular, compact, short, stacked, narrow, micro

    init(width: CGFloat) {
        self = width < 380 ? .micro : width < 460 ? .narrow : width < 590 ? .stacked
            : width < 610 ? .short : width < 755 ? .compact : .regular
    }

    var usesStack: Bool { self == .stacked || self == .narrow || self == .micro }
    var detailSidePadding: CGFloat { self == .regular ? 12 : self == .narrow || self == .micro ? 9 : 10 }

    var detailIndent: CGFloat {
        switch self {
        case .regular, .compact: return 42
        case .short: return 39
        case .stacked: return 15
        case .narrow, .micro: return 0
        }
    }
}

/// Page-owned process state. Async effects carry both a row identity and request generation.
/// A dispatched request retains completion ownership across ranking updates.
struct SocRankState: Equatable {
    enum RowID: Hashable, Sendable {
        case verified(SocProcessID)
        case sample(UInt64, slot: Int)
    }

    struct Row: Equatable, Identifiable {
        let id: RowID
        let entry: ProcEntry
    }

    enum Focus: Equatable { case row(RowID), action(SocAction), cancel, more, sort(Metric) }

    struct Request: Equatable, Sendable {
        let generation: UInt64
        let row: RowID
        let action: SocAction
        let dispatch = SocActionDispatch()

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.generation == rhs.generation && lhs.row == rhs.row && lhs.action == rhs.action
        }
    }

    enum Event {
        case update(cpu: [ProcEntry], memory: [ProcEntry], sampledCount: Int)
        case open(RowID), close, sort(Metric), more
        case restore(SocProcessID, held: [SocProcessID])
        case inspected(RowID, UInt64, SocProcessInspection?)
        case action(SocAction), confirm, cancel, escape, blur, inputLost
        case completion(Request, SocActionOutcome)
        case hidden, retirement(RowID)
    }

    enum Effect: Equatable {
        case inspect(RowID, SocProcessID, UInt64)
        case request(Request, SocProcessInspection, confirmed: Bool)
        case cancelWork
        case retire(RowID)
        case focus(Focus)
    }

    private(set) var metric: Metric = .cpu
    private(set) var showsAll = false
    private(set) var frozenIdentities: [RowID] = []
    private(set) var inspectedID: RowID?
    private(set) var focusIntent: Focus?
    private(set) var requestGeneration: UInt64 = 0
    private(set) var inspection: SocProcessInspection?
    private(set) var confirmsForce = false
    private(set) var request: Request?
    private(set) var result: SocActionOutcome?
    private(set) var processCount: Int?
    private var cpu: [Row] = []
    private var memory: [Row] = []
    private var sample: UInt64 = 0

    var coverRank: SocRankState {
        var copy = self
        copy.inspection = nil
        copy.request = nil
        copy.focusIntent = nil
        copy.result = nil
        copy.confirmsForce = false
        copy.requestGeneration = 0
        return copy
    }

    var rows: [Row] {
        let ranked = metric == .cpu ? cpu : memory
        guard !frozenIdentities.isEmpty else { return ranked }
        let frozen = Set(frozenIdentities)
        return frozenIdentities.compactMap { id in ranked.first { $0.id == id } }
            + ranked.filter { !frozen.contains($0.id) }
    }

    var visibleRows: [Row] { showsAll ? rows : Array(rows.prefix(4)) }
    var hasMore: Bool { rows.count > 4 }
    var scale: Double? { SocProcessMetrics.scale(rows.map(\.entry), metric: metric) }

    static func retainedCount(_ previous: Int?, sampled: Int) -> Int? { sampled > 0 ? sampled : previous }

    mutating func reduce(_ event: Event) -> [Effect] {
        focusIntent = nil
        switch event {
        case let .update(cpu, memory, count):
            sample &+= 1
            self.cpu = Self.makeRows(cpu, sample: sample)
            self.memory = Self.makeRows(memory, sample: sample)
            processCount = Self.retainedCount(processCount, sampled: count)
            if let id = inspectedID {
                guard visibleRows.contains(where: { $0.id == id }) else {
                    return dismissInspection(rankingChanged: true) + [.retire(id)] + focus(fallbackFocus)
                }
                frozenIdentities = rows.map(\.id)
            }
            return []
        case .open(let id):
            guard visibleRows.contains(where: { $0.id == id }) else { return [] }
            if inspectedID == id { return reduce(.close) }
            let held = rows.map(\.id)
            let effects = dismissInspection()
            frozenIdentities = held
            inspectedID = id
            if case .verified(let instance) = id {
                return effects + [.inspect(id, instance, requestGeneration)]
            }
            return effects
        case let .restore(instance, held):
            frozenIdentities = held.map(RowID.verified)
            let id = RowID.verified(instance)
            guard visibleRows.contains(where: { $0.id == id }) else {
                frozenIdentities = []
                return []
            }
            return reduce(.open(id))
        case .close:
            guard let id = inspectedID else { return request == nil ? [] : dismissInspection() }
            let effects = dismissInspection()
            return effects + focus(visibleRows.contains { $0.id == id } ? .row(id) : fallbackFocus)
        case .sort(let next):
            guard next != metric else { return [] }
            let effects = dismissInspection()
            metric = next
            return effects + focus(.sort(next))
        case .more:
            guard hasMore else { return [] }
            showsAll.toggle()
            if let id = inspectedID, !visibleRows.contains(where: { $0.id == id }) {
                return dismissInspection() + focus(.more)
            }
            return focus(.more)
        case let .inspected(id, generation, info):
            guard inspectedID == id, generation == requestGeneration,
                  let info, id == .verified(info.id) else { return [] }
            inspection = info
            return []
        case .action(let action):
            guard request == nil, !confirmsForce, let inspection, inspection.capabilities.allows(action) else { return [] }
            result = nil
            if action == .force {
                confirmsForce = true
                return focus(.cancel)
            }
            return beginRequest(action, confirmed: false)
        case .confirm:
            guard confirmsForce else { return [] }
            confirmsForce = false
            return beginRequest(.force, confirmed: true)
        case .cancel, .blur:
            guard confirmsForce else { return [] }
            confirmsForce = false
            return focus(.action(.force))
        case .inputLost:
            confirmsForce = false
            guard let request, request.dispatch.cancel() else { return [] }
            self.request = nil
            return [.cancelWork]
        case .escape:
            if confirmsForce { return reduce(.cancel) }
            if inspectedID != nil { return reduce(.close) }
            return showsAll && hasMore ? reduce(.more) : []
        case let .completion(token, outcome):
            guard request == token else { return [] }
            if inspectedID == token.row || token.dispatch.wasSent { result = outcome }
            request = nil
            return []
        case .hidden:
            return dismissInspection()
        case .retirement(let id):
            return inspectedID == id ? dismissInspection() + focus(fallbackFocus) : []
        }
    }

    private var fallbackFocus: Focus { hasMore ? .more : .sort(metric) }

    func focusAfterUpdate(for row: RowID) -> Focus {
        visibleRows.contains { $0.id == row } ? .row(row) : fallbackFocus
    }

    private mutating func focus(_ target: Focus) -> [Effect] {
        focusIntent = target
        return [.focus(target)]
    }

    private mutating func dismissInspection(rankingChanged: Bool = false) -> [Effect] {
        let hadWork = inspectedID != nil || request != nil
        let cancelledBeforeSend = request?.dispatch.cancel() ?? true
        let retainRequest = rankingChanged && !cancelledBeforeSend
        requestGeneration &+= 1
        frozenIdentities = []
        inspectedID = nil
        inspection = nil
        confirmsForce = false
        if !retainRequest { request = nil }
        result = nil
        return hadWork && !retainRequest ? [.cancelWork] : []
    }

    private mutating func beginRequest(_ action: SocAction, confirmed: Bool) -> [Effect] {
        guard let row = inspectedID, let inspection, inspection.capabilities.allows(action), request == nil else { return [] }
        requestGeneration &+= 1
        let token = Request(generation: requestGeneration, row: row, action: action)
        request = token
        return [.request(token, inspection, confirmed: confirmed)]
    }

    private static func makeRows(_ entries: [ProcEntry], sample: UInt64) -> [Row] {
        let counts = Dictionary(grouping: entries.compactMap(\.instance), by: { $0 }).mapValues(\.count)
        return entries.enumerated().map { slot, entry in
            let id = entry.instance.flatMap { counts[$0] == 1 && $0.pid == entry.pid ? RowID.verified($0) : nil }
            return Row(id: id ?? .sample(sample, slot: slot), entry: entry)
        }
    }
}

struct CPUHeroModel: Equatable { var value: String; var fraction: Double; var note: String; var high: Bool; var dimmed: Bool }

struct CPUPageModel: Equatable {
    struct Input {
        var cpu: CPUUsage?; var ncpu: Int; var chip: String?
        var block: BlockPhase; var highSince: Date?; var now: Date; var intervalSeconds: Int
        var gpuUtil: Int? = nil
        /// SOC-DETAILS §7.3: below 1000 pt with the state tag visible the sub line drops "updates every N s".
        var compactSub: Bool = false
    }

    var tag: CPUTagKind
    var tagText: String
    var sub: String
    var subIsFailure: Bool      // true only in .failed
    var caption: String         // CPU card caption
    var failureNote: String?    // non-nil only in .failed
    var hero: CPUHeroModel
    var split: SocSplit         // User / System / Idle (logic 3.3); "—" without a reading
    var gpu: CPUHeroModel       // GPU card hero

    @MainActor static func make(_ i: Input) -> CPUPageModel {
        let sp = PerfSignposts.begin(PerfSignposts.cpuMake)
        defer { sp.end() }
        let highMinutes = SocWarning.resolve(phase: i.block, cpu: i.cpu, since: i.highSince, sampleAt: i.now)
        let phase: CPUPagePhase
        switch i.block {
        case .failed(let f, let g): phase = .failed(f, lastGoodAt: g)
        case .loading: phase = .loading
        case .ok:
            if i.cpu != nil {
                phase = highMinutes != nil ? .high : .live
            } else {
                phase = .loading
            }
        }
        let trimmedChip = i.chip?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let chipPrefix = trimmedChip.isEmpty ? "" : "\(trimmedChip) · "

        let tag: CPUTagKind
        let tagText: String
        var sub: String
        var caption = L.cpuLiveSnapshot
        var failureNote: String? = nil
        switch phase {
        case .live:
            tag = .ok; tagText = L.commonOK
            sub = chipPrefix + (i.compactSub ? L.homeCoresOnly(i.ncpu) : L.cpuSubLive(i.ncpu, i.intervalSeconds))
        case .high:
            tag = .high; tagText = L.cpuTagHigh
            sub = chipPrefix + (i.compactSub ? L.homeCoresOnly(i.ncpu) : L.cpuSubLive(i.ncpu, i.intervalSeconds))
        case .loading:
            tag = .loading; tagText = L.commonCollectingData
            sub = chipPrefix + L.cpuSubCollecting
        case .failed(let f, let g):
            tag = .failed; tagText = L.cpuTagReadError
            if let g {
                sub = chipPrefix + L.commonLastData(hhmmss(g))
                caption = L.commonLastData(hhmmss(g))
            } else {
                sub = chipPrefix + L.homeCoresOnly(i.ncpu)
            }
            let reason = f == .timedOut ? L.cpuFailTimedOut : L.cpuFailNoReading
            failureNote = reason + " " + L.readRetriesAutomatically
        }

        let gpu: CPUHeroModel
        if let g = i.gpuUtil {
            gpu = CPUHeroModel(value: L.homePercent("\(g)"), fraction: Double(g) / 100, note: L.gpuWholeMac, high: false, dimmed: false)
        } else {
            gpu = CPUHeroModel(value: "—", fraction: 0, note: L.gpuNotAvailable, high: false, dimmed: true)
        }

        let hero: CPUHeroModel
        let split: SocSplit
        let showsReading = phase == .live || phase == .high
        if showsReading, let cpu = i.cpu {
            let usage = CPULoad.usage(cpu)
            let high = phase == .high
            // D18: the load average has its own tile; the note is the core count, or the high-load text.
            let note: String
            if let m = highMinutes {
                note = L.cpuHighLoadFor(m)
            } else {
                note = L.homeCoresOnly(i.ncpu)
            }
            hero = CPUHeroModel(value: L.homePercent(fmtFixed(usage, decimals: 1)),
                                fraction: min(max(usage / 100, 0), 1),
                                note: note, high: high, dimmed: false)
            split = SocSplit.make(cpu: cpu)
        } else {
            // D17: the not-yet state is part of the hero ("—" + "collecting data…"), not a replacement of the card.
            let note: String
            if case .failed = phase { note = L.cpuNoReading } else { note = L.cpuSubCollecting }
            hero = CPUHeroModel(value: "—", fraction: 0, note: note, high: false, dimmed: true)
            split = SocSplit.make(cpu: nil)
        }

        var isFailed = false
        if case .failed = phase { isFailed = true }
        return CPUPageModel(tag: tag, tagText: tagText, sub: sub, subIsFailure: isFailed,
                            caption: caption, failureNote: failureNote, hero: hero, split: split, gpu: gpu)
    }

    /// "HH:mm:ss" in the current zone, POSIX digits (pattern of HomeModel.hhmm).
    static func hhmmss(_ d: Date) -> String { hhmmssFormatter.string(from: d) }

    /// One formatter for every call (building one per hover snap is costly).
    private static let hhmmssFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = .current
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    // MARK: Processes card

    @MainActor static func procsCaption(metric: Metric, processCount: Int?) -> String {
        (metric == .cpu ? L.procsTopByCPU : L.procsTopByMemory)
            + (processCount.map { " · " + L.procsCount($0) } ?? "")
    }

    @MainActor static func procTexts(_ row: ProcEntry, metric: Metric) -> (value: String, secondary: String) {
        let cpuText = row.cpu.map { L.homePercent(fmtFixed($0, decimals: 1)) } ?? "—"
        switch metric {
        case .cpu: return (cpuText, fmtBytes(row.memBytes))
        case .mem: return (fmtBytes(row.memBytes), cpuText)
        }
    }

    enum ProcBar: Equatable { case green, accent, series }

    static func procBar(_ row: ProcEntry, metric: Metric) -> ProcBar {
        guard metric == .cpu else { return .series }
        let cpu = row.cpu ?? 0
        if cpu > 8 { return .green }
        return .accent
    }

    static func procBarOpacity(_ metric: Metric) -> Double { metric == .cpu ? 0.20 : 0.18 }

    /// Quit / Force quit are offered only for real processes: pid 0 is kernel_task, pid 1 is launchd.
    static func showsActions(pid: Int32?) -> Bool { pid.map { $0 > 1 } ?? false }

    /// Hero / tiles split (D21), used by HeroSplitLayout on Memory / Battery / Storage (no longer by the SoC page): hero = max(200, (W − 8) × 0.8 / 2.8), at most W − 8.
    static func heroWidths(total: CGFloat) -> (hero: CGFloat, tiles: CGFloat) {
        guard total >= 8 else { return (0, 0) }
        let avail = total - 8
        let hero = min(max(200, avail * 0.8 / 2.8), avail)
        return (hero, avail - hero)
    }
}

extension CPUPageModel {
    /// Note text, tone and tooltip for one state (THERMAL-STATE §4), in `language`.
    static func thermalNote(_ l: ThermalLevel, language: AppLanguage) -> (text: String, tone: CPUNoteTone, help: String) {
        let S = language.strings
        switch l {
        case .nominal: return (S.cpuThermalNominal, .green, S.cpuThermalHelpNominal)
        case .fair: return (S.cpuThermalFair, .neutral, S.cpuThermalHelpFair)
        case .serious: return (S.cpuThermalSerious, .amber, S.cpuThermalHelpSerious)
        case .critical: return (S.cpuThermalCritical, .hot, S.cpuThermalHelpCritical)
        }
    }
}
