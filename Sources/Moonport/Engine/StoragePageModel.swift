// Engine/StoragePageModel.swift
// REDESIGN-STORAGE: pure state, texts, tones and thresholds of the Storage page (handoff 05-storage).
import Foundation
import CoreGraphics
import Observation

enum SpaceLevel: Equatable, Sendable { case ok, low, critical }

/// The ONLY low-space rule (Assess, Home through Assess, Storage page). Source (user 2026-10-19): hot 10 % ≈ the
/// 25–35 GB free a macOS update needs on a 256 GB disk (third-party estimates; Apple publishes none); amber
/// 20 % default = SSD free-space headroom (vendor over-provisioning guidance). TRIAGE-THRESHOLDS-REVIEW D1 added the
/// absolute caps.
enum StorageSpace {
    static let criticalPercent = 10
    /// TRIAGE-THRESHOLDS-REVIEW (D1): a level fires only when free space is under BOTH its share of capacity
    /// AND its cap, so a large disk is not flagged while hundreds of GB are free. Decimal bytes, the unit fmtCapacity
    /// shows. 20 GB ≈ room for one macOS update, 40 GB the comfortable end (assumption, see the block spec T1).
    static let criticalCapBytes: Int64 = 20_000_000_000
    static let lowCapBytes: Int64 = 40_000_000_000
    /// Critical first. Strict less-than on both conditions. `Double` avoids `Int64` overflow at `avail * 100`;
    /// the comparison is exact for byte counts below 2^53.
    static func level(avail: Int64, size: Int64, lowPercent: Int) -> SpaceLevel? {
        guard size > 0 else { return nil }
        let a = Double(avail) * 100, s = Double(size)
        if a < s * Double(criticalPercent) && avail < criticalCapBytes { return .critical }
        if a < s * Double(lowPercent) && avail < lowCapBytes { return .low }
        return .ok
    }
    /// D8: Downloads / Caches suggestions and the snapshots chip only while space is short.
    static func suggestsFreeing(_ level: SpaceLevel?) -> Bool { level == .low || level == .critical }
}

/// smartmontools install failure, typed so the page model words it in the current language.
enum SmartInstallFailure: Equatable, Sendable { case exitCode(Int32), timedOut, noBrew }

/// The app a Full-Disk-Access-protected home location belongs to; the name is a string-table key (`storageProtectedAppName`).
enum ProtectedApp: Equatable, Sendable, CaseIterable { case mail, messages, safari, contacts, calendar, notes, home }

struct ProtectedLocation: Equatable, Sendable {
    let relativePath: String
    let app: ProtectedApp
}

/// MOONPORT-RENAME W3: what the Welcome panel knows about Full Disk Access. `unknown` = no probe row exists.
enum FullDiskAccessState: Equatable, Sendable { case granted, notGranted, unknown }

/// Home-relative locations macOS protects behind Full Disk Access, with the app each belongs to.
enum ProtectedLocations {
    static let table: [ProtectedLocation] = [
        ProtectedLocation(relativePath: "Library/Mail", app: .mail),
        ProtectedLocation(relativePath: "Library/Messages", app: .messages),
        ProtectedLocation(relativePath: "Library/Safari", app: .safari),
        ProtectedLocation(relativePath: "Library/Application Support/AddressBook", app: .contacts),
        ProtectedLocation(relativePath: "Library/Calendars", app: .calendar),
        ProtectedLocation(relativePath: "Library/Group Containers/group.com.apple.notes", app: .notes),
        ProtectedLocation(relativePath: "Library/HomeKit", app: .home),
    ]

    /// The two rows that sit behind Full Disk Access alone. The others (AddressBook, Calendars, Notes, HomeKit) may have
    /// their own TCC services, so they are not used to decide "Full Disk Access is granted".
    static let fdaOnlyRows = ["Library/Safari", "Library/Mail"]

    /// W3/D-W3: any `.denied` → `.notGranted`, else any `.readable` → `.granted`, else `.unknown`. `opendir` never
    /// prompts (Full Disk Access has no consent prompt); `access()` and `isReadableFile` are not probes.
    static func fullDiskAccess(home: String, probe: (String) -> DirAccess) -> FullDiskAccessState {
        let results = fdaOnlyRows.map { probe(home + "/" + $0) }
        if results.contains(.denied) { return .notGranted }
        return results.contains(.readable) ? .granted : .unknown
    }

    /// Table order; only `.denied` entries (missing and readable ones are dropped). `probe` gets the absolute path.
    static func denied(home: String, probe: (String) -> DirAccess) -> [ProtectedLocation] {
        table.filter { probe(home + "/" + $0.relativePath) == .denied }
    }
}

enum StorageTagKind: Equatable { case driveFailing, almostFull, driveWorn, lowSpace, ok, loading }

struct FreeableItem: Equatable {
    enum Kind: Equatable { case downloads, caches, trash }
    var kind: Kind
    var bytes: Int64
}

enum FolderRowAction: Equatable { case show(path: String), emptyTrash }

struct FolderRow: Equatable {
    var id: String
    var label: String
    var value: String
    var fraction: Double
    var action: FolderRowAction?
}

enum FoldersPhase: Equatable { case wait, list, failedEmpty(BlockFailure), failedWithList(BlockFailure) }

enum DriveState: Equatable { case ok, worn(Int), failing, noData, unavailable }

enum KVTone: Equatable { case plain, good, amber, hot, muted }

struct KVTile: Equatable {
    var label: String
    var value: String
    var tone: KVTone
}

/// TRIAGE-THRESHOLDS-REVIEW T15: the ONE "drive failing" rule (Assessment, ReportCollector, Storage page).
/// NVMe SMART/Health log byte 0: bit 0 spare below threshold, 1 temperature outside its thresholds, 2 reliability
/// degraded, 3 read-only, 4 volatile memory backup failed, 5 persistent memory region unreliable. Bit 1 is a current
/// temperature condition, not a failure. Bits 6-7 are reserved.
enum SmartRules {
    static let failingWarningMask: UInt64 = 0x3D
    static let temperatureWarningBit: UInt64 = 0x02
    /// "0x04" → 4; nil → nil; any other non-nil string → failingWarningMask (fail-visible, as before).
    static func warningBits(attr: String?) -> UInt64? {
        guard let attr else { return nil }
        let t = attr.trimmingCharacters(in: .whitespaces).lowercased()
        let hex = t.hasPrefix("0x") ? String(t.dropFirst(2)) : t
        return UInt64(hex, radix: 16) ?? failingWarningMask
    }
    static func isFailing(warningBits: UInt64?, mediaErrors: UInt64?) -> Bool {
        ((warningBits ?? 0) & failingWarningMask) != 0 || (mediaErrors ?? 0) > 0
    }
    static func isTemperatureOnly(_ warningBits: UInt64?) -> Bool {
        guard let b = warningBits else { return false }
        return (b & failingWarningMask) == 0 && (b & temperatureWarningBit) != 0
    }
}


/// Only a validated sample can supply occupancy, categories, inspection or a navigation target.
struct StorageDisk: Equatable {
    enum Field: Hashable { case available, data, system, other }
    struct Zone: Equatable {
        let level: SpaceLevel
        let start, end: Double
    }
    struct Scale: Equatable {
        let zones: [Zone]
        let marker: Double
    }

    let waiting: Bool
    private(set) var total, available, used, purgeable, data, system, other: Int64?
    private(set) var fraction: Double?
    private(set) var level: SpaceLevel?
    private(set) var zones: [Zone] = []
    private(set) var note: String?

    @MainActor init(_ disk: DiskInfo?, lowPercent: Int, items: [FreeableItem] = []) {
        waiting = disk == nil
        guard let disk, disk.size > 0 else { return }
        total = disk.size
        func valid(_ value: Int64?, upTo limit: Int64) -> Int64? {
            value.flatMap { (0...limit).contains($0) ? $0 : nil }
        }
        guard disk.hasImportantAvailability, (0...disk.size).contains(disk.avail) else {
            data = valid(disk.dataUsed, upTo: disk.size)
            system = valid(disk.sysUsed, upTo: disk.size)
            return
        }
        available = disk.avail
        purgeable = valid(disk.purgeable, upTo: disk.avail)
        let occupied = disk.size - disk.avail
        used = occupied
        let size = Double(disk.size)
        fraction = Double(occupied) / size
        level = StorageSpace.level(avail: disk.avail, size: disk.size, lowPercent: lowPercent)
        if let level, StorageSpace.suggestsFreeing(level) {
            note = StoragePageModel.diskNote(level: level, lowPercent: lowPercent, items: items)
        }
        let low = min(size * Double(lowPercent) / 100, Double(StorageSpace.lowCapBytes))
        let critical = min(size * Double(StorageSpace.criticalPercent) / 100, Double(StorageSpace.criticalCapBytes))
        let criticalStart = 1 - critical / size
        let lowStart = 1 - low / size
        zones = [Zone(level: .ok, start: 0, end: lowStart)]
        if low > critical { zones.append(Zone(level: .low, start: lowStart, end: criticalStart)) }
        zones.append(Zone(level: .critical, start: criticalStart, end: 1))

        data = valid(disk.dataUsed, upTo: occupied)
        system = valid(disk.sysUsed, upTo: occupied)
        guard let data, let system else { return }
        let (sum, overflow) = data.addingReportingOverflow(system)
        if !overflow && sum <= occupied { other = occupied - sum }
    }

    /// Fractional zones and the marker use the same pixel coordinates, including the gaps.
    func scale(width: Double) -> Scale? {
        guard let fraction, let index = zones.firstIndex(where: { $0.level == level }) else { return nil }
        let usable = width - 2 * Double(zones.count - 1)
        guard usable > 0 else { return nil }
        let spans = zones.enumerated().map { i, zone in
            Zone(level: zone.level, start: zone.start * usable + 2 * Double(i), end: zone.end * usable + 2 * Double(i))
        }
        let active = spans[index]
        let marker = min(active.end, max(active.start, fraction * usable + 2 * Double(index)))
        return Scale(zones: spans, marker: marker)
    }

    func bytes(_ field: Field) -> Int64? {
        switch field {
        case .available: available
        case .data: data
        case .system: system
        case .other: other
        }
    }

    func share(_ field: Field) -> Double? {
        guard let total, available != nil, field == .available || other != nil, let value = bytes(field) else { return nil }
        return Double(value) / Double(total)
    }

    func validPin(_ field: Field?) -> Field? {
        guard available != nil, let field, bytes(field) != nil else { return nil }
        return field
    }

    @MainActor var availableText: String { available.map { fmtCapacity($0).replacingOccurrences(of: " ", with: "\u{a0}") } ?? "—" }
    @MainActor var usedPercent: String? { fraction.map { StoragePageModel.percent(fmtNum($0 * 100)) } }
    @MainActor var occupancyHelp: String? {
        guard let total, let usedPercent else { return nil }
        return L.storageHeroNote(fmtCapacity(total), usedPercent)
    }
    @MainActor var accessibilityValue: String {
        guard let occupancyHelp, let level else { return "—" }
        let tag = StoragePageModel.tag(space: level, smartFailing: false, smartWorn: false)
        return [availableText, occupancyHelp, StoragePageModel.tagText(tag)].joined(separator: ", ")
    }
}

struct StorageMetrics: Equatable {
    let health: SmartHealth

    init(_ health: SmartHealth?) { self.health = health ?? SmartHealth() }

    func showsPanels(toolsNote: Bool) -> Bool {
        !toolsNote || health != SmartHealth()
    }

    var temperatureTone: KVTone {
        guard let value = health.temperatureC else { return .muted }
        return value >= StoragePageModel.temperatureHighC ? .amber : .good
    }
    var enduranceTone: KVTone {
        guard let value = health.percentageUsed else { return .muted }
        return value >= 100 ? .hot : (value >= 80 ? .amber : .good)
    }
    var spareTone: KVTone {
        guard let value = health.availableSpare else { return .muted }
        guard let threshold = health.spareThreshold else { return .plain }
        return value < threshold ? .hot : .good
    }
    var mediaTone: KVTone { health.mediaErrors.map { $0 == 0 ? .good : .hot } ?? .muted }
    var logTone: KVTone { health.errorLogEntries.map { $0 == 0 ? .good : .plain } ?? .muted }
    var warningTone: KVTone {
        guard let bits = health.criticalWarning else { return .muted }
        if bits == 0 { return .good }
        if SmartRules.isFailing(warningBits: bits, mediaErrors: nil) { return .hot }
        return SmartRules.isTemperatureOnly(bits) ? .amber : .plain
    }

    static func rail(_ value: Int?) -> Double? {
        value.map { Double(min(100, max(0, $0))) / 100 }
    }
    var spareMarker: Double? { Self.rail(health.spareThreshold) }

    struct Shares: Equatable { let read, written: Double }
    var shares: Shares? {
        guard let read = health.dataUnitsRead, let written = health.dataUnitsWritten else { return nil }
        let sum = Double(read) + Double(written)
        guard sum > 0 else { return nil }
        return Shares(read: Double(read) / sum, written: Double(written) / sum)
    }

    @MainActor var hoursText: String { health.powerOnHours.map { fmtGrouped($0) } ?? "—" }
    @MainActor var cyclesText: String { health.powerCycles.map { fmtGrouped($0) } ?? "—" }
    @MainActor var unsafeText: String { health.unsafeShutdowns.map { fmtGrouped($0) } ?? "—" }
    @MainActor var mediaText: String { health.mediaErrors.map { fmtGrouped($0) } ?? "—" }
    @MainActor var logText: String { health.errorLogEntries.map { fmtGrouped($0) } ?? "—" }
    @MainActor var warningText: String {
        health.criticalWarning.map { ($0 == 0 ? L.storageNo : L.storageYes).capitalized } ?? "—"
    }
    @MainActor var readText: String { health.dataUnitsRead.map { fmtTB(dataUnits: $0).replacingOccurrences(of: " ", with: "\u{a0}") } ?? "—" }
    @MainActor var writtenText: String { health.dataUnitsWritten.map { fmtTB(dataUnits: $0).replacingOccurrences(of: " ", with: "\u{a0}") } ?? "—" }
}

struct StorageDrive: Identifiable, Equatable {
    enum State: Equatable { case failing, worn, temperature, ok, verified, partial, unavailable, noData }
    let id: String
    let title: String?
    let state: State
    let isInternalNVMe: Bool
    let connection: StorageConnectionInfo?
    let metrics: StorageMetrics

    init(_ disk: SmartDisk, smartctlPresent: Bool) {
        id = disk.id
        title = disk.title
        // The collector attaches the typed NVMe log to the exact device it read.
        isInternalNVMe = disk.device == "internal" && disk.health != nil
        connection = disk.connection
        metrics = StorageMetrics(disk.health)
        let h = metrics.health
        let incomplete = h.criticalWarning == nil || h.mediaErrors == nil
        if SmartRules.isFailing(warningBits: h.criticalWarning, mediaErrors: h.mediaErrors)
            || (incomplete && disk.status == .mediaErrors) {
            state = .failing
        } else if h.percentageUsed.map({ $0 >= 80 }) ?? (disk.status == .wearHigh) {
            state = .worn
        } else if SmartRules.isTemperatureOnly(h.criticalWarning) {
            state = .temperature
        } else if disk.status == .verified {
            state = .verified
        } else if (h.criticalWarning ?? 0) != 0 {
            state = .partial
        } else if disk.status == .ok {
            state = .ok
        } else if h != SmartHealth() {
            state = .partial
        } else {
            switch disk.status {
            case .noAccessNoTools: state = .noData
            case .noAccess, .notSupported: state = .unavailable
            default: state = smartctlPresent ? .unavailable : .noData
            }
        }
    }

    @MainActor var note: String? {
        switch state {
        case .failing: return L.storageStatusFailing
        case .worn:
            guard let value = metrics.health.percentageUsed else { return L.storageWearUnknown }
            return L.storageWearNote(StoragePageModel.percent(String(value)))
        case .unavailable: return L.reportCollectorSmartUnavailable
        default: return nil
        }
    }
}

struct StorageInventory: Equatable {
    let waiting: Bool
    let drives: [StorageDrive]
    var failing: Int { drives.count { $0.state == .failing } }
    var worn: Int { drives.count { $0.state == .worn } }
    var noData: Int { drives.count { $0.state == .unavailable || $0.state == .noData } }

    init(_ disks: [SmartDisk]?, smartctlPresent: Bool) {
        waiting = disks == nil
        var seen = Set<String>()
        drives = (disks ?? []).compactMap {
            seen.insert($0.id).inserted ? StorageDrive($0, smartctlPresent: smartctlPresent) : nil
        }
    }

    func selection(_ current: String?) -> String? {
        if let current, drives.contains(where: { $0.id == current }) { return current }
        if let failed = drives.first(where: { $0.state == .failing }) { return failed.id }
        if let absent = drives.first(where: { $0.id != "internal" && $0.state == .unavailable }) { return absent.id }
        return drives.first(where: { $0.id == "internal" })?.id ?? drives.first?.id
    }

    struct Selection: Equatable {
        var id: String?
        var pickerOpen = false
        var focusID: String?

        mutating func reconcile(_ inventory: StorageInventory) {
            let next = inventory.selection(id)
            if id != next || inventory.drives.count < 5 || (focusID != nil && !inventory.drives.contains { $0.id == focusID }) {
                pickerOpen = false
                focusID = nil
            }
            id = next
        }
    }
}

@MainActor
protocol StorageTopologyRecipient: AnyObject {
    var storageSelectionID: String? { get }
    func storageTopologyChanged(_ inventory: StorageInventory)
    func storageTopologyResumed(selectionID: String?)
}

// Observation fires before the write. Read the preceding commit synchronously
// to catch a removal followed by a same-path replacement. The visible page also
// reads the last commit after the main actor yields. A suspended page only keeps
// its selection current. Keep one registration armed for the weak recipient.
@MainActor
final class StorageTopologyMonitor {
    private enum Delivery {
        case active
        case suspended(selectionID: String?)
    }

    private weak var recipient: (any StorageTopologyRecipient)?
    private var delivery = Delivery.active
    private var armed = false
    private var reconciliationQueued = false
    private var needsReconciliation = false
    private var ids: [String]?

    func start(_ model: AppModel, recipient: any StorageTopologyRecipient) {
        needsReconciliation = false
        arm(model)
        let report = model.homeReport
        if self.recipient === recipient, case .suspended(let selectionID) = delivery {
            let resolved = resolveSuspendedSelection(selectionID, in: report)
            delivery = .active
            ids = report.smart?.map(\.id) ?? []
            recipient.storageTopologyResumed(selectionID: resolved)
        } else {
            self.recipient = recipient
            delivery = .active
            ids = nil
            reconcile(report, recipient: recipient)
        }
    }

    func suspend(_ model: AppModel, recipient: any StorageTopologyRecipient) {
        guard self.recipient === recipient, case .active = delivery else { return }
        // A removal may already have committed before its queued delivery.
        let resolved = resolveSuspendedSelection(recipient.storageSelectionID, in: model.homeReport)
        delivery = .suspended(selectionID: resolved)
        ids = nil
        needsReconciliation = false
    }

    func stop(_ recipient: any StorageTopologyRecipient) {
        guard self.recipient === recipient else { return }
        self.recipient = nil
        delivery = .active
        ids = nil
        needsReconciliation = false
    }

    private func arm(_ model: AppModel) {
        guard !armed else { return }
        armed = true
        withObservationTracking {
            // Keep the dependency across the switch from the frozen report at pass end.
            _ = model.report
            _ = model.homeReport
        } onChange: { [weak self, weak model] in
            MainActor.assumeIsolated {
                guard let self, let model else { return }
                self.armed = false
                guard let recipient = self.recipient else { return }
                self.arm(model)
                let report = model.homeReport
                switch self.delivery {
                case .active:
                    self.queueReconciliation(model)
                    self.reconcile(report, recipient: recipient)
                case .suspended(let selectionID):
                    self.delivery = .suspended(selectionID: self.resolveSuspendedSelection(selectionID, in: report))
                }
            }
        }
    }

    private func queueReconciliation(_ model: AppModel) {
        needsReconciliation = true
        guard !reconciliationQueued else { return }
        reconciliationQueued = true
        Task { @MainActor [weak self, weak model] in
            guard let self, let model else { return }
            self.reconciliationQueued = false
            // A start reads its own inventory. Only a write observed since then
            // can request delivery to the active recipient.
            guard self.needsReconciliation, let recipient = self.recipient else { return }
            self.needsReconciliation = false
            self.reconcile(model.homeReport, recipient: recipient)
        }
    }

    private func reconcile(_ report: FullReport, recipient: any StorageTopologyRecipient) {
        let current = report.smart?.map(\.id) ?? []
        guard ids != current else { return }
        ids = current
        recipient.storageTopologyChanged(StorageInventory(report.smart, smartctlPresent: report.smartctlPresent))
    }

    private func resolveSuspendedSelection(_ selectionID: String?, in report: FullReport) -> String? {
        guard let disks = report.smart, !disks.isEmpty else { return nil }
        if let selectionID, disks.contains(where: { $0.id == selectionID }) { return selectionID }
        return StorageInventory(disks, smartctlPresent: report.smartctlPresent).selection(nil)
    }
}

struct StorageStatus: Equatable {
    enum Diagnostic: Hashable { case failure, wear }
    enum Target: Hashable {
        case drive(String, Diagnostic), diskNote, occupancy, diskTop

        var card: CardID {
            if case .drive = self { return .smart }
            return .disk
        }
    }
    let kind: StorageTagKind
    let tone: KVTone
    let text: String
    let target: Target?
    var navigationTarget: Target? { kind == .ok ? .diskTop : target }

    @MainActor init(disk: StorageDisk, inventory: StorageInventory, selected: String?) {
        kind = StoragePageModel.tag(space: disk.level, smartFailing: inventory.failing > 0, smartWorn: inventory.worn > 0)
        text = kind == .loading && !disk.waiting ? L.storageUnavailable : StoragePageModel.tagText(kind)
        switch kind {
        case .driveFailing, .driveWorn:
            let failure = kind == .driveFailing
            let state: StorageDrive.State = failure ? .failing : .worn
            let winner = inventory.drives.first { $0.id == selected && $0.state == state }
                ?? inventory.drives.first { $0.state == state }
            target = winner.map { .drive($0.id, failure ? .failure : .wear) }
            tone = failure ? .hot : .amber
        case .almostFull, .lowSpace:
            target = disk.note == nil ? .occupancy : .diskNote
            tone = kind == .almostFull ? .hot : .amber
        case .ok:
            target = .occupancy
            tone = .good
        case .loading:
            target = nil
            tone = .muted
        }
    }
}

enum StoragePageModel {
    @MainActor static func percent(_ value: String) -> String {
        L.homePercent(value).replacingOccurrences(of: " ", with: "\u{a0}")
    }

    // MARK: Page bar


    /// Priority: SMART failing, critical space, SMART worn, low space, OK.
    static func tag(space: SpaceLevel?, smartFailing: Bool, smartWorn: Bool) -> StorageTagKind {
        if smartFailing { return .driveFailing }
        if space == .critical { return .almostFull }
        if smartWorn { return .driveWorn }
        switch space {
        case .low: return .lowSpace
        case .ok: return .ok
        default: return .loading
        }
    }

    @MainActor static func tagText(_ k: StorageTagKind) -> String {
        switch k {
        case .driveFailing: return L.storageTagDriveFailing
        case .almostFull: return L.storageTagAlmostFull
        case .driveWorn: return L.storageTagDriveWorn
        case .lowSpace: return L.storageTagLowSpace
        case .ok: return L.storageTagOK
        case .loading: return L.commonCollectingData
        }
    }

    @MainActor static func sub(internalName: String?, size: Int64?) -> String {
        let name = internalName ?? L.reportCollectorInternalDiskFallbackTitle
        guard let size else { return name }
        return "\(name) · \(fmtCapacity(size))"
    }

    // MARK: Disk card

    @MainActor static func heroNote(size: Int64, usedFraction: Double) -> String {
        L.storageHeroNote(fmtCapacity(size), L.homePercent("\(Int((usedFraction * 100).rounded()))"))
    }


    static let freeableMinBytes: Int64 = 100_000_000

    static func freeable(homeDirs: [DirSize]?, homeCaches: DirSize?, home: String,
                         trash: StorageTrashMeasurement, includeTrash: Bool = true) -> [FreeableItem] {
        var items: [FreeableItem] = []
        if let d = homeDirs?.first(where: { $0.path == home + "/Downloads" }) { items.append(FreeableItem(kind: .downloads, bytes: d.bytes)) }
        if let c = homeCaches { items.append(FreeableItem(kind: .caches, bytes: c.bytes)) }
        if includeTrash, let bytes = trash.allocatedBytes, bytes > 0 {
            items.append(FreeableItem(kind: .trash, bytes: bytes))
        }
        return items.filter { $0.bytes >= freeableMinBytes }
    }

    @MainActor static func itemName(_ k: FreeableItem.Kind) -> String {
        switch k {
        case .downloads: return L.storageDownloads
        case .caches: return L.storageCaches
        case .trash: return L.storageTrashLabel
        }
    }

    @MainActor static func diskNote(level: SpaceLevel, lowPercent: Int, items: [FreeableItem]) -> String? {
        let list = items.map { L.storageFreeItem(itemName($0.kind), fmtCapacity($0.bytes)) }.joined(separator: ", ")
        let pctText = L.homePercent("\(lowPercent)")
        let critText = L.homePercent("\(StorageSpace.criticalPercent)")
        switch level {
        case .ok: return nil
        case .low: return items.isEmpty ? L.storageNoteLow(pctText) : L.storageNoteLowItems(pctText, list)
        case .critical: return items.isEmpty ? L.storageNoteCritical(critText) : L.storageNoteCriticalItems(critText, list)
        }
    }

    // MARK: Folders card



    static let homeTopCount = 8
    static let systemPaths = ["/Applications", "/Library", "/private/var", "/usr/local", "/opt/homebrew", "/Users/Shared"]

    /// Stable descending sort by bytes (ties keep input order).
    private static func sortedDesc<T>(_ xs: [T], bytes: (T) -> Int64) -> [T] {
        xs.enumerated().sorted { a, b in
            let x = bytes(a.element), y = bytes(b.element)
            return x != y ? x > y : a.offset < b.offset
        }.map(\.element)
    }

    @MainActor private static func finish(_ raw: [(id: String, label: String, bytes: Int64, action: FolderRowAction?)]) -> [FolderRow] {
        let top = raw.map(\.bytes).max() ?? 0
        return raw.map { FolderRow(id: $0.id, label: $0.label, value: fmtCapacity($0.bytes),
                                   fraction: top > 0 ? Double($0.bytes) / Double(top) : 0, action: $0.action) }
    }

    @MainActor static func homeRows(homeDirs: [DirSize], homeCaches: DirSize?, home: String,
                                    trash: StorageTrashMeasurement) -> [FolderRow] {
        typealias Raw = (id: String, label: String, bytes: Int64, action: FolderRowAction?)
        let trashPath = home + "/.Trash"
        let top = sortedDesc(homeDirs.filter { $0.path != home && $0.path != trashPath && $0.bytes > 0 }, bytes: \.bytes)
            .prefix(homeTopCount)
        var raw: [Raw] = top.map { d in
            if d.path == home + "/Downloads" { return (d.path, L.storageDownloads, d.bytes, .show(path: d.path)) }
            return (d.path, "~/" + (d.path as NSString).lastPathComponent, d.bytes, nil)
        }
        if let c = homeCaches, c.bytes > 0 { raw.append((c.path, "~/Library/Caches", c.bytes, .show(path: c.path))) }
        if let bytes = trash.allocatedBytes, bytes > 0 {
            raw.append((trashPath, L.storageTrashLabel, bytes, .emptyTrash))
        }
        return finish(sortedDesc(raw, bytes: { $0.bytes }))
    }

    @MainActor static func systemRows(_ dirs: [DirSize]) -> [FolderRow] {
        finish(sortedDesc(dirs.filter { $0.bytes > 0 }, bytes: \.bytes).map { ($0.path, $0.path, $0.bytes, nil) })
    }


    /// A timed-out background recount over a visible list is ignored (D5); an empty result is not.
    static func foldersPhase(block: BlockPhase, hasCount: Bool) -> FoldersPhase {
        if hasCount {
            if case .failed(let f, _) = block, f == .noReading { return .failedWithList(.noReading) }
            return .list
        }
        switch block {
        case .loading: return .wait
        case .failed(let f, _): return .failedEmpty(f)
        case .ok: return .list
        }
    }

    @MainActor static func foldersCaption(phase: FoldersPhase, counting: Bool, countedAt: Date?, now: Date, trashFreed: Int64?, someHidden: Bool) -> String {
        switch phase {
        case .wait: return L.storageCaptionCounting
        case .failedEmpty, .failedWithList: return L.storageCaptionCountFailed
        case .list: break
        }
        if counting { return L.storageCaptionCounting }
        if let freed = trashFreed { return L.storageCaptionTrashEmptied(fmtCapacity(freed)) }
        if someHidden { return L.storageCaptionSomeHidden }
        if let at = countedAt {
            let minutes = max(0, Int(now.timeIntervalSince(at) / 60))
            return L.storageCaptionCounted(minutes == 0 ? L.storageJustNow : L.storageAgo(minutes))
        }
        return L.storageCaptionTop
    }

    @MainActor static func failureNote(_ f: BlockFailure) -> String {
        switch f {
        case .timedOut: return L.storageCountTimedOut
        case .noReading: return L.storageCountNoResult
        }
    }

    // MARK: Full Disk Access

    /// App names first (table order), then `~/<name>` of each unreadable home folder; duplicates removed.
    static func hiddenNames(denied: [ProtectedLocation], unreadableHome: [String], language: AppLanguage) -> [String] {
        let S = language.strings
        var out: [String] = []
        for n in denied.map({ S.storageProtectedAppName($0.app) }) + unreadableHome.map({ "~/" + ($0 as NSString).lastPathComponent }) where !out.contains(n) {
            out.append(n)
        }
        return out
    }

    static func homeHiddenNames(sizes: FolderSizes?, home: String, denied: [ProtectedLocation],
                                language: AppLanguage) -> [String] {
        let trashPath = home + "/.Trash"
        let unreadable = sizes?.homeDirsUnreadable ?? []
        // A newly probed outcome supersedes the older shared walk result for Trash only.
        var paths = sizes?.homeTrash == nil ? unreadable : unreadable.filter { $0 != trashPath }
        if sizes?.storageTrashMeasurement(at: trashPath) == .denied { paths.append(trashPath) }
        return hiddenNames(denied: denied, unreadableHome: paths, language: language)
    }

    @MainActor static func fdaNote(_ names: [String]) -> String? {
        guard !names.isEmpty else { return nil }
        let first = names.prefix(3).joined(separator: ", ")
        return names.count > 3 ? L.storageFDANoteMore(first, names.count - 3) : L.storageFDANote(first)
    }

    // MARK: SMART


    static func driveState(_ d: SmartDisk, smartctlPresent: Bool) -> DriveState {
        guard let h = d.health else { return smartctlPresent ? .unavailable : .noData }
        if SmartRules.isFailing(warningBits: h.criticalWarning, mediaErrors: h.mediaErrors) { return .failing }
        if let pu = h.percentageUsed, pu >= 80 { return .worn(pu) }
        return .ok
    }

    @MainActor static func driveSub(_ s: DriveState, isInternal: Bool) -> String {
        switch s {
        case .ok: return isInternal ? L.storageSubInternalOK : L.storageSubExternalOK
        case .noData, .unavailable: return isInternal ? L.storageSubInternalNoData : L.storageSubExternalNoData
        case .failing: return isInternal ? L.storageSubInternalFailing : L.storageSubExternalFailing
        case .worn(let p):
            let t = L.homePercent("\(p)")
            return isInternal ? L.storageSubInternalWorn(t) : L.storageSubExternalWorn(t)
        }
    }

    static func defaultSelection(_ disks: [SmartDisk], smartctlPresent: Bool) -> String? {
        let states = disks.map { ($0, driveState($0, smartctlPresent: smartctlPresent)) }
        if let f = states.first(where: { $0.1 == .failing }) { return f.0.device }
        if let u = states.first(where: { $0.0.device != "internal" && $0.1 == .unavailable }) { return u.0.device }
        if disks.contains(where: { $0.device == "internal" }) { return "internal" }
        return disks.first?.device
    }



    static let temperatureHighC = 70

    @MainActor static func kvTiles(_ h: SmartHealth?) -> [KVTile] {
        func tile<T>(_ label: String, _ v: T?, _ fmt: (T) -> String, _ tone: (T) -> KVTone = { _ in .plain }) -> KVTile {
            guard let v else { return KVTile(label: label, value: "—", tone: .muted) }
            return KVTile(label: label, value: fmt(v), tone: tone(v))
        }
        let pct: (Int) -> String = { L.homePercent("\($0)") }
        let spareHot = h.flatMap { h in h.availableSpare.flatMap { s in h.spareThreshold.map { s < $0 } } } ?? false
        return [
            tile(L.storageKVTemp, h?.temperatureC, { L.storageCelsius($0) }, { $0 >= temperatureHighC ? .amber : .plain }),
            tile(L.storageKVUsed, h?.percentageUsed, pct, { $0 >= 100 ? .hot : ($0 >= 80 ? .amber : .plain) }),
            tile(L.storageKVSpare, h?.availableSpare, pct, { _ in spareHot ? .hot : .plain }),
            tile(L.storageKVSpareThreshold, h?.spareThreshold, pct),
            tile(L.storageKVHours, h?.powerOnHours, { fmtGrouped($0) }),
            tile(L.storageKVCycles, h?.powerCycles, { fmtGrouped($0) }),
            tile(L.storageKVUnsafe, h?.unsafeShutdowns, { fmtGrouped($0) }),
            tile(L.storageKVRead, h?.dataUnitsRead, { fmtTB(dataUnits: $0) }),
            tile(L.storageKVWritten, h?.dataUnitsWritten, { fmtTB(dataUnits: $0) }),
            tile(L.storageKVMediaErrors, h?.mediaErrors, { fmtGrouped($0) }, { $0 == 0 ? .good : .hot }),
            tile(L.storageKVErrorLog, h?.errorLogEntries, { fmtGrouped($0) }, { $0 == 0 ? .good : .plain }),
            tile(L.storageKVCritical, h?.criticalWarning, { $0 == 0 ? L.storageNo : L.storageYes }, { $0 == 0 ? .good : (SmartRules.isTemperatureOnly($0) ? .amber : .hot) }),
        ]
    }

    @MainActor static func statusLine(_ s: DriveState) -> (text: String, hot: Bool)? {
        switch s {
        case .failing: return (L.storageStatusFailing, true)
        case .unavailable: return (L.storageStatusUnavailable, false)
        default: return nil
        }
    }

    @MainActor static func wearNote(_ s: DriveState) -> String? {
        if case .worn(let p) = s { return L.storageWearNote(L.homePercent("\(p)")) }
        return nil
    }

    // MARK: Layout breakpoints (window width, never a measured child size)

    static let wideBreakpoint: CGFloat = 1150
    static func splitLeftWidth(wide: Bool) -> CGFloat { wide ? 240 : 200 }
    static func kvColumns(wide: Bool) -> Int { wide ? 3 : 2 }

    // MARK: smartmontools

    @MainActor static func installFailureText(_ f: SmartInstallFailure) -> String {
        switch f {
        case .exitCode(let c): return L.storageInstallFailedCode(c)
        case .timedOut: return L.storageInstallTimedOut
        case .noBrew: return L.storageInstallNoBrew
        }
    }
}

struct StorageJump: Equatable {
    let id = UUID()
    let route: Int
    let target: StorageStatus.Target
    let kind: StorageTagKind

    func matches(_ status: StorageStatus, route: Int, active: Bool) -> Bool {
        active && self.route == route && target == status.navigationTarget && kind == status.kind
    }
}

struct StorageScrollExtent: Equatable {
    let offset: CGFloat
    let minimum: CGFloat
    let maximum: CGFloat
}

struct StorageJumpLanding: Equatable {
    let focusFrame: CGRect
    let anchorTop: CGFloat
    let viewport: CGRect
    let stickyBottom: CGFloat
    let clearance: CGFloat
    let scroll: StorageScrollExtent

    var isReady: Bool {
        !focusFrame.isEmpty && !viewport.isEmpty && stickyBottom > 0
    }

    private var distance: CGFloat { anchorTop - stickyBottom - clearance }

    // ScrollPosition takes a point measured from the start of the content.
    // It clamps to the current scroll range when the content is placed.
    var scrollY: CGFloat { scroll.offset - scroll.minimum + distance }

    var hasLanded: Bool {
        guard isReady, StorageVisibility.readable(focusFrame, viewport: viewport, stickyBottom: stickyBottom) else {
            return false
        }
        let tolerance: CGFloat = 1
        return abs(distance) <= tolerance ||
            (distance < 0 && scroll.offset <= scroll.minimum + tolerance) ||
            (distance > 0 && scroll.offset >= scroll.maximum - tolerance)
    }
}

enum StorageVisibility {
    static func overlapsRail(_ rail: CGRect, viewport: CGRect, stickyBottom: CGFloat) -> Bool {
        min(rail.maxX, viewport.maxX) > max(rail.minX, viewport.minX)
            && min(rail.maxY, viewport.maxY) > max(rail.minY, viewport.minY, stickyBottom)
    }

    static func readable(_ source: CGRect, viewport: CGRect, stickyBottom: CGFloat) -> Bool {
        guard source.height > 0, source.width > 0, viewport.height > 0, viewport.width > 0 else { return false }
        let visible = max(0, min(source.maxY, viewport.maxY) - max(source.minY, viewport.minY, stickyBottom))
        return visible >= source.height / 2
    }

    static func compact(_ target: StorageStatus.Target?, visible: Set<StorageStatus.Target>,
                        focused: Bool = false, hovering: Bool = false, increased: Bool = false) -> Bool {
        guard let target, !focused, !hovering, !increased else { return false }
        return visible.contains(target)
    }
}

/// Initial presentation for a newly mounted page. Live mounts use the defaults.
struct StoragePresentation {
    enum Panel { case question(Int?), failed(StorageTrashOutcome) }
    var selected: String?
    var picker = false
    var pin: StorageDisk.Field?
    var preview: StorageDisk.Field?
    var visible: StorageStatus.Target?
    var focusTag = false
    var segment: FoldersSegment = .home
    var panel: Panel?
    var lowPercent: Int?
    var unknownSize = false
}

@MainActor @Observable
final class StorageTrashPanel {
    struct Context: Equatable {
        let route: Int
        let segment: FoldersSegment
        let row: String
    }

    enum Focus: Equatable { case cancel, row, heading }
    private(set) var count: Int?
    private(set) var open = false
    private(set) var error: StorageTrashOutcome?
    private(set) var focus: Focus?
    private var request: UUID?
    private var origin: Context?
    private var submitted = false

    init(initial: StoragePresentation.Panel? = nil) {
        switch initial {
        case .question(let n): open = true; count = n
        case .failed(let outcome): open = true; error = outcome
        case nil: break
        }
    }

    func invalidate() {
        request = nil
        origin = nil
        submitted = false
        open = false
        count = nil
        error = nil
        focus = nil
    }

    func reconcileRow(in sizes: FolderSizes?) {
        guard let path = origin?.row else { return }
        if let bytes = sizes?.storageTrashMeasurement(at: path).allocatedBytes, bytes > 0 { return }
        let restore = open
        invalidate()
        if restore { focus = .heading }
    }

    func cancel() {
        invalidate()
        focus = .row
    }

    func takeFocus(active: Bool, rowExists: Bool) -> Focus? {
        guard active else { return nil }
        defer { focus = nil }
        return focus == .row && !rowExists ? .heading : focus
    }

    func begin(controller: StorageController, actions: StorageTrashActions,
               context: @escaping @MainActor () -> Context?) {
        guard controller.trashPhase == .idle, !open, !submitted, let current = context(),
              current.segment == .home else { return }
        invalidate()
        let id = UUID()
        request = id
        origin = current
        controller.trashPanel = self
        controller.countTrash(using: actions) { [weak self] n in
            guard let self, self.request == id else { return }
            guard context() == current, n != 0 else { self.invalidate(); return }
            self.count = n
            self.open = true
            self.focus = .cancel
        }
    }

    func submit(controller: StorageController, actions: StorageTrashActions,
                context: @escaping @MainActor () -> Context?, release: () -> Void,
                requestDiskRead: @escaping @MainActor () -> Void) {
        guard open, !submitted, controller.trashPhase == .idle, let current = context(),
              current.segment == .home, origin == nil || current == origin else { return }
        let id = UUID()
        request = id
        origin = current
        controller.trashPanel = self
        open = false
        submitted = true
        focus = nil
        error = nil
        release()
        controller.submitTrash(using: actions, requestDiskRead: requestDiskRead) { [weak self] outcome in
            guard let self, self.request == id else { return }
            guard context() == current else { self.invalidate(); return }
            self.submitted = false
            switch outcome {
            case .emptied, .cancelled:
                self.cancel()
            case .failed, .notPermitted:
                self.error = outcome
                self.open = true
                self.focus = .cancel
            }
        }
    }
}
