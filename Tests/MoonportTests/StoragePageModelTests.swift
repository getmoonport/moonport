// Tests/MoonportTests/StoragePageModelTests.swift
// REDESIGN-STORAGE stage 1: the low-space rule, tag priority, notes, rows, phases, FDA table, SMART state and tiles.
import Foundation
import SwiftUI
import Testing
@testable import Moonport

private let home = "/Users/x"
private let GB: Int64 = 1_000_000_000

@MainActor private func withLang(_ lang: AppLanguage, _ body: @MainActor () -> Void) {
    let saved = L10nStore.shared.language
    defer { L10nStore.shared.language = saved }
    L10nStore.shared.language = lang
    body()
}

private func health(_ field: WritableKeyPath<SmartHealth, Int?>? = nil, _ v: Int? = nil,
                    _ field64: WritableKeyPath<SmartHealth, UInt64?>? = nil, _ v64: UInt64? = nil) -> SmartHealth {
    var h = SmartHealth(temperatureC: 39, percentageUsed: 4, availableSpare: 100, spareThreshold: 10, powerOnHours: 1234,
                        powerCycles: 120, unsafeShutdowns: 3, dataUnitsRead: 74_609_375, dataUnitsWritten: 1000,
                        mediaErrors: 0, errorLogEntries: 0, criticalWarning: 0)
    if let field { h[keyPath: field] = v }
    if let field64 { h[keyPath: field64] = v64 }
    return h
}

private func disk(_ device: String, _ h: SmartHealth?) -> SmartDisk {
    SmartDisk(device: device, title: device, status: .ok, health: h)
}

extension SerialTests {
    @MainActor struct StoragePageModelTests {

        @Test func inactivePresentationDoesNotReadBackgroundSamples() {
            let cache = StoragePresentationCache<Int>()
            var sample = 4
            var reads = 0
            func read(_ live: Bool) -> Int? {
                cache.read(live: live) { reads += 1; return sample }
            }
            #expect(read(false) == nil)
            #expect(read(true) == 4)
            for value in [5, 6, 7] {
                sample = value
                #expect(read(false) == 4)
            }
            #expect(reads == 1)
            #expect(read(true) == 7 && reads == 2)
            #expect(StoragePageActivity.resolve(routed: true, onScreen: true, paused: false) == .live)
            #expect(StoragePageActivity.resolve(routed: true, onScreen: true, paused: true) == .inactive)
            #expect(StoragePageActivity.resolve(routed: true, onScreen: false, paused: true) == .hidden)
            #expect(StoragePageActivity.resolve(routed: false, onScreen: true, paused: false) == .hidden)
        }

        @Test func smartLowerPanelColumnsKeepTheirRatioAtTheBreakpoint() {
            #expect(!StorageHealthPairLayout.isSideBySide(width: 700))
            #expect(StorageHealthPairLayout.isSideBySide(width: 700.5))
            let widths = StorageHealthPairLayout.widths(for: 700.5)
            #expect(abs(widths.reliability + widths.lifetime + 12 - 700.5) < 0.01)
            #expect(abs(widths.lifetime / widths.reliability - 1.6) < 0.01)
        }

        @Test func directionalAcquisitionAndVelocity() {
            var vertical = StorageLensDrag(time: 0)
            vertical.update(dx: 4, dy: 4, time: 0.01)
            #expect(vertical.axis == .pending)
            vertical.update(dx: 4, dy: -5, time: 0.02)
            vertical.update(dx: 100, dy: 0, time: 0.03)
            #expect(vertical.axis == .vertical && vertical.release(at: 0.03) == 0)
            var horizontal = StorageLensDrag(time: 0)
            horizontal.update(dx: -5, dy: 4, time: 0.01)
            #expect(horizontal.axis == .horizontal)
            #expect(horizontal.release(at: 0.01) == -250)
            horizontal.update(dx: -15, dy: 50, time: 0.02)
            #expect(horizontal.release(at: 0.03) == -625)
            #expect(horizontal.release(at: 0.121) == 0)
            let centres: [CGFloat] = [30, 130]
            #expect(StorageLensDrag.target(centre: 80, velocity: 0, centres: centres) == 1)
            #expect(StorageLensDrag.target(centre: 79.99, velocity: 0, centres: centres) == 0)
            #expect(StorageLensDrag.target(centre: 30, velocity: 625, centres: centres) == 1)
            #expect(StorageLensDrag.target(centre: 30, velocity: 10000, centres: [30, 200]) == 0)
        }

        @Test func rapidRetargetAndDragInterruption() {
            let widths: [CGFloat] = [70, 100]
            let now = Date(timeIntervalSince1970: 1_000)
            let reversal = now.addingTimeInterval(0.15)
            var lens = KineticLensState()
            let first = lens.clickTravel(index: 1, selected: 0, at: now, widths: widths, gap: 2, height: 28, animates: true)
            #expect(first == 1)
            let mid = lens.box(at: reversal, selected: 0, widths: widths, gap: 2, height: 28)
            let second = lens.clickTravel(index: 0, selected: 0, at: reversal, widths: widths, gap: 2, height: 28, animates: true)
            #expect(second == 0 && lens.from == mid && lens.generation == 2)
            let end = lens.box(at: reversal.addingTimeInterval(0.63), selected: 1, widths: widths, gap: 2, height: 28)
            #expect(end == CGRect(x: 0, y: 0, width: 70, height: 28))
            lens.dragging = true
            lens.committedAtDragStart = 0
            lens.dragFraction = 0.5
            let drag = lens.box(at: now, selected: 0, widths: widths, gap: 2, height: 28)
            #expect(drag.width == 85 && drag.midX == 78.5)
            let cancelled = lens.cancelDrag(selected: 0, optionCount: 2, gestureActive: true)
            #expect(cancelled.target == 0 && !cancelled.restore && lens.rejected && !lens.dragging)
        }

        @Test func disclosureReversalKeepsOnlyTheLatestResult() {
            var buffer = StorageDisclosure<Int>()
            let open = buffer.begin()
            buffer.buffer(1)
            let close = buffer.begin()
            buffer.buffer(2)
            let stale = buffer.settle(open)
            #expect(stale == nil && buffer.revision == close)
            let accepted = buffer.settle(close)
            let duplicate = buffer.settle(close)
            #expect(accepted == 2 && duplicate == nil)
            let route = buffer.begin()
            buffer.buffer(3)
            buffer.cancel()
            let discarded = buffer.settle(route)
            #expect(discarded == nil)
        }

        @Test func railVisibilityIncludesAnyPositiveOverlapAtEitherEdge() {
            let viewport = CGRect(x: 0, y: 12, width: 400, height: 100)
            func visible(y: CGFloat, x: CGFloat = 20, height: CGFloat = 8, sticky: CGFloat = 32) -> Bool {
                StorageVisibility.overlapsRail(CGRect(x: x, y: y, width: 100, height: height),
                                               viewport: viewport, stickyBottom: sticky)
            }
            #expect(visible(y: 24.01) && !visible(y: 24))
            #expect(visible(y: 111.99) && !visible(y: 112))
            #expect(visible(y: 40, x: -99.99) && !visible(y: 40, x: -100))
            #expect(!visible(y: 40, height: 0))
            #expect(!visible(y: 100, height: 20, sticky: 112))
            #expect(!StorageVisibility.overlapsRail(CGRect(x: 0, y: 0, width: 20, height: 8),
                                                     viewport: .zero, stickyBottom: 0))
        }

        @Test func storageBarCancellationAndResize() throws {
            let bar = BarFillLayerView(frame: CGRect(x: 0, y: 0, width: 100, height: 8))
            bar.storageStyle = true
            func set(_ share: CGFloat, _ color: Color, animated: Bool = true) {
                bar.apply(spans: [BarSpan(key: "read", fraction: share, color: color)],
                          layout: .single(minWidth: 0, cornerRadius: nil), animated: animated)
            }
            set(0.3, .blue)
            let span = try #require(bar.layer?.sublayers?.first)
            #expect(span.animationKeys()?.isEmpty ?? true)
            set(0.7, .red)
            #expect(span.animation(forKey: "bounds")?.duration == 0.45)
            #expect(span.animation(forKey: "backgroundColor")?.duration == 0.12)
            set(0.4, .red)
            #expect(span.bounds.width == 40)
            set(0.4, .red, animated: false)
            #expect(span.animationKeys()?.isEmpty ?? true)
            set(0.401, .red)
            #expect(span.animation(forKey: "bounds") == nil)
            set(0.5, .red)
            bar.setFrameSize(CGSize(width: 200, height: 8))
            bar.needsLayout = true
            bar.layoutSubtreeIfNeeded()
            #expect(span.bounds.width == 100)
            #expect(span.animationKeys()?.isEmpty ?? true)
        }

        private func sample(_ important: Int64?, plain: Int64? = nil) -> DiskInfo {
            LiveCollector.diskInfo(total: 256 * GB, importantAvailable: important, available: plain, usage: (80 * GB, 20 * GB))
        }

        private func status(_ disk: StorageDisk, _ drives: [SmartDisk] = [], selected: String? = nil) -> StorageStatus {
            StorageStatus(disk: disk, inventory: StorageInventory(drives, smartctlPresent: true), selected: selected)
        }

        @Test func missingImportantKey() {
            for plain: Int64? in [nil, 10 * GB] {
                let raw = sample(nil, plain: plain)
                #expect(!raw.hasImportantAvailability && raw.avail == 0 && raw.purgeable == nil)
                let d = StorageDisk(raw, lowPercent: 20, items: [.init(kind: .trash, bytes: GB)])
                #expect(d.total == 256 * GB && d.data == 80 * GB && d.system == 20 * GB)
                #expect(d.availableText == "—" && d.accessibilityValue == "—")
                #expect(d.used == nil && d.fraction == nil && d.usedPercent == nil && d.other == nil)
                #expect(d.level == nil && d.note == nil && d.occupancyHelp == nil && d.scale(width: 104) == nil)
                #expect(d.validPin(.data) == nil && d.share(.data) == nil && d.share(.available) == nil)
                #expect(status(d).text == L.storageUnavailable && status(d).target == nil && status(d).tone == .muted)
                #expect(status(d, [disk("internal", health(\.percentageUsed, 80))]).target == .drive("internal", .wear))
                #expect(status(d, [disk("internal", health(nil, nil, \.mediaErrors, 1))]).target == .drive("internal", .failure))
            }
        }

        @Test func zeroImportantKey() {
            let raw = sample(0)
            #expect(raw.hasImportantAvailability && raw.avail == 0 && raw.purgeable == nil)
            let d = StorageDisk(raw, lowPercent: 20)
            #expect(d.used == raw.size && d.fraction == 1 && d.usedPercent == StoragePageModel.percent("100"))
            #expect(d.level == .critical && d.note != nil && d.scale(width: 104)?.marker == 104)
            #expect(d.accessibilityValue.contains(L.storageTagAlmostFull) && d.accessibilityValue.contains("100"))
            #expect(status(d).target == .diskNote && status(d).tone == .hot)
        }

        @Test func positiveImportantKey() {
            let values: [(Int64, Double, SpaceLevel)] = [(76_800_000_000, 0.7, .ok), (38_400_000_000, 0.85, .low),
                                                           (17_920_000_000, 0.93, .critical)]
            for (avail, fraction, level) in values {
                let raw = sample(avail)
                #expect(raw.hasImportantAvailability && raw.avail == avail)
                let d = StorageDisk(raw, lowPercent: 20)
                #expect(d.used == raw.size - avail && d.fraction == fraction && d.level == level)
                #expect(d.validPin(.available) == .available && d.occupancyHelp != nil)
                #expect(status(d).target == (level == .ok ? .occupancy : .diskNote))
                #expect(d.accessibilityValue.contains(status(d).text))
            }
        }

        @Test func availabilityTransitions() {
            let missing = sample(nil), zero = sample(0), positive = sample(80 * GB)
            #expect(missing != zero && missing == sample(nil) && zero == sample(0))
            #expect(missing.usedTotal == zero.usedTotal && missing.pct == zero.pct)
            #expect(zero == DiskInfo(size: 256 * GB, avail: 0, dataUsed: 80 * GB, sysUsed: 20 * GB))
            let collector = LiveCollector()
            var d = StorageDisk(nil, lowPercent: 20)
            #expect(d.waiting && status(d).text == L.commonCollectingData)
            var pin: StorageDisk.Field?
            for raw in [missing, zero, positive, zero, missing, positive, missing] {
                let read = collector.diskSample(readsDisk: true) { raw }
                #expect(collector.diskSample(readsDisk: false) { Issue.record("Unexpected read"); return nil } == raw)
                d = StorageDisk(read, lowPercent: 20)
                pin = d.validPin(pin ?? .available)
                let known = raw.hasImportantAvailability
                #expect(!d.waiting && (pin != nil) == known && (status(d).target != nil) == known)
                #expect((d.occupancyHelp != nil) == known && (d.accessibilityValue != "—") == known)
                #expect((d.note != nil) == (raw == zero))
            }
            #expect(collector.diskSample(readsDisk: true) { nil } == nil)
            #expect(collector.diskSample(readsDisk: false) { positive } == nil)
        }

        @Test func spaceValidation() {
            for size: Int64 in [0, -1] {
                let d = StorageDisk(DiskInfo(size: size, avail: 0), lowPercent: 20)
                #expect(!d.waiting && d.total == nil && d.level == nil && d.used == nil)
            }
            for avail: Int64 in [.min, -1, 101] {
                let d = StorageDisk(DiskInfo(size: 100, avail: avail, dataUsed: -1, sysUsed: 101, purgeable: 1), lowPercent: 20)
                #expect(d.total == 100 && d.data == nil && d.system == nil && d.purgeable == nil && d.fraction == nil)
            }
            for value: Int64? in [nil, -1, 0, 10, 11] {
                let d = StorageDisk(DiskInfo(size: 100, avail: 10, purgeable: value), lowPercent: 20)
                #expect(d.purgeable == (value == 0 || value == 10 ? value : nil))
            }
            for (data, system) in [(nil, 1), (1, nil), (-1, 1), (1, 901), (800, 101)] as [(Int64?, Int64?)] {
                let d = StorageDisk(DiskInfo(size: 1000, avail: 100, dataUsed: data, sysUsed: system), lowPercent: 20)
                #expect(d.data == (data == -1 ? nil : data) && d.system == (system == 901 ? nil : system))
                #expect(d.other == nil && d.share(.data) == nil && d.share(.system) == nil && d.share(.other) == nil)
            }
            let large = StorageDisk(DiskInfo(size: .max, avail: 0, dataUsed: .max, sysUsed: 1), lowPercent: 20)
            #expect(large.other == nil && large.data == .max && large.share(.data) == nil)
            let d = StorageDisk(DiskInfo(size: 1000, avail: 100, dataUsed: 899, sysUsed: 1), lowPercent: 20)
            #expect(d.share(.data) == 0.899 && d.share(.system) == 0.001 && d.other == 0 && d.share(.other) == 0)
        }

        @Test func scaleGeometry() throws {
            for percent in AppSettings.allowedLowSpacePercents {
                for size: Int64 in [100 * GB, 1000 * GB] {
                    let low = min(size * Int64(percent) / 100, StorageSpace.lowCapBytes)
                    let critical = min(size / 10, StorageSpace.criticalCapBytes)
                    let collapsed = low == critical
                    let width = collapsed ? 102.0 : 104.0
                    let cases: [(Int64, SpaceLevel)] = [(size, .ok), (low, .ok), (low - 1, collapsed ? .critical : .low),
                                                       (critical, collapsed ? .ok : .low), (critical - 1, .critical), (0, .critical)]
                    for (avail, level) in cases {
                        let d = StorageDisk(DiskInfo(size: size, avail: avail), lowPercent: percent)
                        let scale = try #require(d.scale(width: width))
                        #expect(d.level == level && scale.zones.count == (collapsed ? 2 : 3))
                        let i = try #require(scale.zones.firstIndex { $0.level == level })
                        #expect(abs(scale.marker - (Double(size - avail) / Double(size) * 100 + Double(i * 2))) < 1e-10)
                        #expect(scale.marker >= scale.zones[i].start && scale.marker <= scale.zones[i].end)
                        for index in 1..<scale.zones.count {
                            #expect(abs(scale.zones[index].start - scale.zones[index - 1].end - 2) < 1e-10)
                        }
                    }
                }
            }
        }

        @Test func storageLoadingFixturesAreIndependent() {
            #expect(VisualFixture.storageDrives("loading") == VisualFixture.storageDrives("ok"))
            #expect(VisualFixture.storageDrives("smart-loading") == nil)
            #expect(VisualFixture.storageDrives("status-loading") == nil)
        }

        @Test func driveCounts() {
            withLang(.en) {
                #expect(L.storageFailureCount(1) == "1 failing")
                #expect(L.storageWornCount(2) == "2 worn")
                #expect(L.storageNoDataCount(3) == "3 no data")
            }
            withLang(.ru) {
                #expect(L.storageFailureCount(1) == "1 сбой")
                #expect(L.storageFailureCount(2) == "2 сбоя")
                #expect(L.storageFailureCount(11) == "11 сбоев")
                #expect(L.storageWornCount(21) == "21 износ")
                #expect(L.storageWornCount(3) == "3 износа")
                #expect(L.storageWornCount(5) == "5 износов")
                #expect(L.storageNoDataCount(1) == "1 нет данных")
            }
        }

        @Test func toolsNotePreservesMeasuredAttributes() {
            #expect(!StorageMetrics(nil).showsPanels(toolsNote: true))
            #expect(!StorageMetrics(SmartHealth()).showsPanels(toolsNote: true))
            #expect(StorageMetrics(nil).showsPanels(toolsNote: false))
            #expect(StorageMetrics(SmartHealth(temperatureC: -2)).showsPanels(toolsNote: true))
            #expect(StorageMetrics(SmartHealth(powerCycles: 0)).showsPanels(toolsNote: true))
            #expect(StorageMetrics(SmartHealth(dataUnitsWritten: 0)).showsPanels(toolsNote: true))
        }

        @Test func typedVerdicts() {
            let cases: [(SmartStatus, SmartHealth?, StorageDrive.State)] = [
                (.mediaErrors, nil, .failing), (.mediaErrors, SmartHealth(mediaErrors: 0), .failing),
                (.mediaErrors, SmartHealth(criticalWarning: 0), .failing), (.mediaErrors, health(), .partial),
                (.mediaErrors, health(\.percentageUsed, 80), .worn), (.wearHigh, nil, .worn),
                (.wearHigh, health(\.percentageUsed, 79), .partial), (.verified, nil, .verified),
                (.ok, health(), .ok), (.statusUnavailable, SmartHealth(powerCycles: 0), .partial),
                (.noAccess, nil, .unavailable), (.noAccessNoTools, nil, .noData),
                (.diskutil("Failing"), nil, .unavailable), (.notSupported, nil, .unavailable),
                (.ok, SmartHealth(criticalWarning: 0x40), .partial), (.ok, SmartHealth(criticalWarning: 2), .temperature),
                (.ok, SmartHealth(availableSpare: 1, spareThreshold: 10), .ok),
                (.verified, SmartHealth(mediaErrors: 1), .failing), (.wearHigh, SmartHealth(criticalWarning: 3), .failing)
            ]
            for (word, h, state) in cases {
                let raw = SmartDisk(device: "internal", title: nil, status: word, attrs: [("Media Errors", "999")], severity: .crit, health: h)
                let drive = StorageDrive(raw, smartctlPresent: true)
                #expect(drive.state == state, "\(word) \(String(describing: h))")
                if state == .worn { #expect(drive.note != nil && drive.note?.contains("%") == (h?.percentageUsed != nil)) }
            }
            let unavailable = SmartDisk(device: "internal", title: nil, status: .statusUnavailable)
            #expect(StorageDrive(unavailable, smartctlPresent: false).state == .noData)
            #expect(StorageDrive(unavailable, smartctlPresent: true).state == .unavailable)
        }

        @Test func inventoryAndPriority() {
            let good = disk("internal", health()), failed = disk("/dev/disk2", SmartHealth(mediaErrors: 1))
            let second = disk("/dev/disk3", SmartHealth(criticalWarning: 1)), worn = disk("/dev/disk4", SmartHealth(percentageUsed: 85))
            let absent = SmartDisk(device: "/dev/disk5", title: nil, status: .noAccess)
            let drives = [good, failed, second, worn, absent]
            let all = StorageInventory(drives + [failed], smartctlPresent: true)
            #expect(all.drives.map(\.id) == drives.map(\.id))
            #expect(all.failing == 2 && all.worn == 1 && all.noData == 1)
            let critical = StorageDisk(sample(0), lowPercent: 20), low = StorageDisk(sample(30 * GB), lowPercent: 20)
            #expect(status(critical, drives, selected: second.id).target == .drive(second.id, .failure))
            #expect(status(critical, drives, selected: worn.id).target == .drive(failed.id, .failure))
            #expect(status(critical, [worn]).kind == .almostFull && status(low, [worn]).kind == .driveWorn)
            #expect(status(low, [good]).kind == .lowSpace && status(low, [good]).tone == .amber)
            #expect(all.selection(nil) == failed.id && all.selection("missing") == failed.id)
            var selection = StorageInventory.Selection(id: second.id, pickerOpen: true, focusID: second.id)
            selection.reconcile(StorageInventory(drives.reversed(), smartctlPresent: true))
            #expect(selection.id == second.id)
            selection.reconcile(StorageInventory([good, failed, disk(second.id, health())], smartctlPresent: true))
            #expect(selection.id == second.id)
            selection.reconcile(all)
            selection.pickerOpen = true
            selection.focusID = second.id
            selection.reconcile(StorageInventory([good, absent, worn], smartctlPresent: true))
            #expect(selection.id == absent.id && !selection.pickerOpen && selection.focusID == nil)
            selection.reconcile(all)
            #expect(selection.id == absent.id)
            selection.reconcile(StorageInventory([worn, good], smartctlPresent: true))
            #expect(selection.id == good.id)
            selection.reconcile(StorageInventory([worn], smartctlPresent: true))
            #expect(selection.id == worn.id)
            selection.reconcile(StorageInventory([], smartctlPresent: true))
            #expect(selection.id == nil && StorageInventory(nil, smartctlPresent: false).waiting)
        }

        @Test func typedMetrics() {
            for (value, tone) in [(-3, KVTone.good), (69, .good), (70, .amber)] {
                let m = StorageMetrics(SmartHealth(temperatureC: value))
                #expect(m.temperatureTone == tone && m.health.temperatureC == value)
            }
            for (value, tone) in [(79, KVTone.good), (80, .amber), (99, .amber), (100, .hot), (105, .hot)] {
                let m = StorageMetrics(SmartHealth(percentageUsed: value))
                #expect(m.enduranceTone == tone && m.health.percentageUsed == value)
            }
            #expect(StorageMetrics.rail(-3) == 0 && StorageMetrics.rail(105) == 1 && StorageMetrics.rail(nil) == nil)
            for (value, tone) in [(9, KVTone.hot), (10, .good), (11, .good)] {
                let m = StorageMetrics(SmartHealth(availableSpare: value, spareThreshold: 10))
                #expect(m.spareTone == tone && m.spareMarker == 0.1)
            }
            let missing = StorageMetrics(SmartHealth(availableSpare: 5))
            #expect(missing.spareTone == .plain && missing.spareMarker == nil)
            #expect(StorageMetrics(SmartHealth(spareThreshold: 20)).spareMarker == 0.2)
            let bits: [(UInt64, KVTone)] = [(0, .good), (2, .amber), (0x3D, .hot), (0x40, .plain), (0x42, .amber), (0x83, .hot)]
            for (value, tone) in bits { #expect(StorageMetrics(SmartHealth(criticalWarning: value)).warningTone == tone) }
            for count: UInt64 in [0, .max] {
                let m = StorageMetrics(SmartHealth(powerOnHours: count, powerCycles: count, unsafeShutdowns: count,
                                                  dataUnitsRead: count, dataUnitsWritten: count, mediaErrors: count, errorLogEntries: count))
                #expect(m.mediaTone == (count == 0 ? .good : .hot) && m.logTone == (count == 0 ? .good : .plain))
                #expect([m.hoursText, m.cyclesText, m.unsafeText, m.mediaText, m.logText].allSatisfy { $0 == fmtGrouped(count) })
                #expect(m.readText == m.writtenText && m.readText == fmtTB(dataUnits: count).replacingOccurrences(of: " ", with: "\u{a0}"))
                #expect(m.shares == (count == 0 ? nil : .init(read: 0.5, written: 0.5)))
            }
            let one = StorageMetrics(SmartHealth(dataUnitsRead: 0, dataUnitsWritten: 1, mediaErrors: 0, errorLogEntries: 1))
            #expect(one.shares == .init(read: 0, written: 1) && one.mediaTone == .good && one.logTone == .plain)
            for (r, w) in [(nil, 0), (1, nil), (nil, nil)] as [(UInt64?, UInt64?)] {
                let m = StorageMetrics(SmartHealth(dataUnitsRead: r, dataUnitsWritten: w))
                #expect(m.shares == nil && (m.readText == "—") == (r == nil) && (m.writtenText == "—") == (w == nil))
            }
        }

        @Test func spaceLevelCaps() {
            typealias C = (size: Int64, avail: Int64, pct: Int, want: SpaceLevel)
            let cases: [C] = [
                (1_000_000_000_000, 40_000_000_000, 20, .ok), (1_000_000_000_000, 39_999_999_999, 20, .low),
                (1_000_000_000_000, 20_000_000_000, 20, .low), (1_000_000_000_000, 19_999_999_999, 20, .critical),
                (1_000_000_000_000, 30_000_000_000, 10, .low), (2_000_000_000_000, 300_000_000_000, 20, .ok),
                (256_000_000_000, 64_000_000_000, 20, .ok), (256_000_000_000, 39_999_999_999, 20, .low),
                (256_000_000_000, 20_480_000_000, 20, .low), (256_000_000_000, 19_999_999_999, 20, .critical),
                (100_000_000_000, 20_000_000_000, 20, .ok), (100_000_000_000, 19_999_999_999, 20, .low),
                (100_000_000_000, 10_000_000_000, 20, .low), (100_000_000_000, 9_999_999_999, 20, .critical),
            ]
            for c in cases {
                #expect(StorageSpace.level(avail: c.avail, size: c.size, lowPercent: c.pct) == c.want, "size \(c.size) avail \(c.avail) pct \(c.pct)")
            }
            #expect(StorageSpace.suggestsFreeing(.low) && StorageSpace.suggestsFreeing(.critical))
            #expect(!StorageSpace.suggestsFreeing(.ok) && !StorageSpace.suggestsFreeing(nil))
        }

        @Test func smartRules() {
            #expect(SmartRules.warningBits(attr: nil) == nil)
            #expect(SmartRules.warningBits(attr: "0x00") == 0)
            #expect(SmartRules.warningBits(attr: "0x02") == 2)
            #expect(SmartRules.warningBits(attr: "0x04") == 4)
            #expect(SmartRules.warningBits(attr: "garbage") == 0x3D)
            #expect(!SmartRules.isFailing(warningBits: 0x02, mediaErrors: 0))
            for b: UInt64 in [0x01, 0x04, 0x08, 0x10, 0x20, 0x03] { #expect(SmartRules.isFailing(warningBits: b, mediaErrors: 0), "\(b)") }
            #expect(!SmartRules.isFailing(warningBits: 0x40, mediaErrors: 0), "bit 6 is reserved")
            #expect(!SmartRules.isFailing(warningBits: nil, mediaErrors: nil))
            #expect(SmartRules.isFailing(warningBits: 0, mediaErrors: 1))
            #expect(SmartRules.isTemperatureOnly(0x02))
            #expect(!SmartRules.isTemperatureOnly(0x03) && !SmartRules.isTemperatureOnly(0) && !SmartRules.isTemperatureOnly(nil))
        }

        @Test func spaceLevel() {
            let size: Int64 = 1000
            #expect(StorageSpace.level(avail: 250, size: size, lowPercent: 20) == .ok)
            #expect(StorageSpace.level(avail: 200, size: size, lowPercent: 20) == .ok, "exactly 20 % is OK")
            #expect(StorageSpace.level(avail: 199, size: size, lowPercent: 20) == .low)
            #expect(StorageSpace.level(avail: 100, size: size, lowPercent: 20) == .low, "exactly 10 % is low")
            #expect(StorageSpace.level(avail: 99, size: size, lowPercent: 20) == .critical)
            #expect(StorageSpace.level(avail: 120, size: size, lowPercent: 10) == .ok)
            #expect(StorageSpace.level(avail: 100, size: size, lowPercent: 10) == .ok, "setting 10: no amber band")
            #expect(StorageSpace.level(avail: 99, size: size, lowPercent: 10) == .critical)
            #expect(StorageSpace.level(avail: 140, size: size, lowPercent: 15) == .low)
            #expect(StorageSpace.level(avail: 5, size: 0, lowPercent: 20) == nil)
        }

        @Test func tagPriority() {
            #expect(StoragePageModel.tag(space: .critical, smartFailing: true, smartWorn: false) == .driveFailing)
            #expect(StoragePageModel.tag(space: .critical, smartFailing: false, smartWorn: true) == .almostFull)
            #expect(StoragePageModel.tag(space: .low, smartFailing: false, smartWorn: true) == .driveWorn)
            #expect(StoragePageModel.tag(space: .low, smartFailing: false, smartWorn: false) == .lowSpace)
            #expect(StoragePageModel.tag(space: .ok, smartFailing: false, smartWorn: false) == .ok)
            #expect(StoragePageModel.tag(space: nil, smartFailing: false, smartWorn: false) == .loading)
            #expect(StoragePageModel.tag(space: nil, smartFailing: false, smartWorn: true) == .driveWorn)
        }

        @Test func subAndHero() {
            withLang(.en) {
                #expect(StoragePageModel.sub(internalName: "Macintosh HD", size: 500 * GB) == "Macintosh HD · 500 GB")
                #expect(StoragePageModel.sub(internalName: nil, size: nil) == "Internal drive")
                #expect(StoragePageModel.heroNote(size: 500 * GB, usedFraction: 0.874) == "of 500 GB · 87% used")
            }
        }

        @Test func freeableAndDiskNote() {
            let dirs = [DirSize(path: home + "/Downloads", bytes: 11 * GB), DirSize(path: home + "/.Trash", bytes: 2 * GB),
                        DirSize(path: home + "/Movies", bytes: 90 * GB)]
            let caches = DirSize(path: home + "/Library/Caches", bytes: 4 * GB)
            let items = StoragePageModel.freeable(homeDirs: dirs, homeCaches: caches, home: home, trash: .measured(2 * GB))
            #expect(items.map(\.kind) == [.downloads, .caches, .trash])
            let small = StoragePageModel.freeable(homeDirs: [DirSize(path: home + "/Downloads", bytes: 99_999_999),
                                                             DirSize(path: home + "/.Trash", bytes: 100_000_000)],
                                                  homeCaches: nil, home: home, trash: .measured(100_000_000))
            #expect(small.map(\.kind) == [.trash], "threshold is 100 MB")
            withLang(.en) {
                #expect(StoragePageModel.diskNote(level: .ok, lowPercent: 20, items: items) == nil)
                #expect(StoragePageModel.diskNote(level: .low, lowPercent: 20, items: items)
                        == "Less than 20% free. What you can free up: Downloads 11 GB, Caches 4 GB, Trash 2 GB.")
                #expect(StoragePageModel.diskNote(level: .low, lowPercent: 15, items: [])
                        == "Less than 15% free.")
                #expect(StoragePageModel.diskNote(level: .critical, lowPercent: 15, items: Array(items.prefix(1)))
                        == "Less than 10% free. macOS may stop saving files and growing swap. Free up space: Downloads 11 GB.")
                #expect(StoragePageModel.diskNote(level: .critical, lowPercent: 20, items: [])
                        == "Less than 10% free. macOS may stop saving files and growing swap.")
            }
            withLang(.ru) {
                #expect(StoragePageModel.diskNote(level: .low, lowPercent: 15, items: [])
                        == "Свободно меньше 15 %.")
            }
        }

        @Test func rows() {
            withLang(.en) {
                var dirs = (1...10).map { DirSize(path: home + "/d\($0)", bytes: Int64($0) * GB) }
                dirs.append(DirSize(path: home, bytes: 500 * GB))
                dirs.append(DirSize(path: home + "/Downloads", bytes: 20 * GB))
                dirs.append(DirSize(path: home + "/Empty", bytes: 0))
                dirs.append(DirSize(path: home + "/.Trash", bytes: 3 * GB))
                let caches = DirSize(path: home + "/Library/Caches", bytes: 5 * GB)
                let rows = StoragePageModel.homeRows(homeDirs: dirs, homeCaches: caches, home: home, trash: .measured(3 * GB))
                #expect(rows.count == 8 + 2, "top 8 + caches + trash")
                #expect(rows.map(\.fraction) == rows.map(\.fraction).sorted(by: >), "sorted desc")
                #expect(rows.first?.label == "Downloads" && rows.first?.action == .show(path: home + "/Downloads"))
                #expect(rows.first?.fraction == 1.0)
                #expect(rows.first { $0.label == "~/Library/Caches" }?.action == .show(path: home + "/Library/Caches"))
                #expect(rows.first { $0.label == "Trash" }?.action == .emptyTrash)
                #expect(rows.contains { $0.label == "~/d10" } && !rows.contains { $0.label == "~/d1" })
                #expect(!rows.contains { $0.label == "~/Empty" } && !rows.contains { $0.id == home })
                let hidden = StoragePageModel.homeRows(homeDirs: dirs, homeCaches: caches, home: home, trash: .unknown)
                #expect(!hidden.contains { $0.action == .emptyTrash })
                let sys = StoragePageModel.systemRows([DirSize(path: "/Applications", bytes: 40 * GB), DirSize(path: "/opt/homebrew", bytes: 0),
                                                       DirSize(path: "/Library", bytes: 10 * GB)])
                #expect(sys.map(\.label) == ["/Applications", "/Library"] && sys[0].fraction == 1.0 && sys[1].fraction == 0.25)
            }
        }

        @Test func phaseAndCaption() {
            let t = Date(timeIntervalSince1970: 1000)
            #expect(StoragePageModel.foldersPhase(block: .loading(since: t), hasCount: false) == .wait)
            #expect(StoragePageModel.foldersPhase(block: .failed(.timedOut, lastGoodAt: nil), hasCount: false) == .failedEmpty(.timedOut))
            #expect(StoragePageModel.foldersPhase(block: .ok(at: t), hasCount: false) == .list)
            #expect(StoragePageModel.foldersPhase(block: .loading(since: t), hasCount: true) == .list)
            #expect(StoragePageModel.foldersPhase(block: .failed(.timedOut, lastGoodAt: t), hasCount: true) == .list)
            #expect(StoragePageModel.foldersPhase(block: .failed(.noReading, lastGoodAt: t), hasCount: true) == .failedWithList(.noReading))
            withLang(.en) {
                let now = t.addingTimeInterval(7 * 60)
                @MainActor func cap(_ p: FoldersPhase, counting: Bool = false, at: Date? = t, freed: Int64? = nil, hidden: Bool = false) -> String {
                    StoragePageModel.foldersCaption(phase: p, counting: counting, countedAt: at, now: now, trashFreed: freed, someHidden: hidden)
                }
                #expect(cap(.wait) == "counting folder sizes…")
                #expect(cap(.failedEmpty(.timedOut), counting: true) == "counting didn’t finish")
                #expect(cap(.list, counting: true, freed: GB, hidden: true) == "counting folder sizes…")
                #expect(cap(.list, freed: 2 * GB, hidden: true) == "top by size · Trash emptied, 2 GB freed")
                #expect(cap(.list, hidden: true) == "top by size · some folders hidden")
                #expect(cap(.list) == "top by size · counted 7 min ago")
                #expect(StoragePageModel.foldersCaption(phase: .list, counting: false, countedAt: t, now: t, trashFreed: nil, someHidden: false)
                        == "top by size · counted just now")
                #expect(cap(.list, at: nil) == "top by size")
                #expect(StoragePageModel.failureNote(.noReading) == "Couldn’t count folder sizes: du returned no result.")
                #expect(StoragePageModel.failureNote(.timedOut).hasSuffix("within 10 s."))
            }
        }

        @Test func authoritativeTrashProjectsOnlyPositiveRowsAndConfirmedDenial() {
            let path = home + "/.Trash"
            let old = DirSize(path: path, bytes: 6 * GB)
            var sizes = FolderSizes(homeDirs: [old], homeDirsUnreadable: [path], serviceDirs: nil,
                                    serviceDirsUnreadable: [], countedAt: .now, durationSeconds: 1)
            let states: [(StorageTrashMeasurement, Int64?, Bool)] = [
                (.denied, nil, true), (.empty, 0, false), (.unknown, nil, false), (.measured(2 * GB), 2 * GB, false)
            ]
            for (measurement, bytes, showDenial) in states {
                sizes.homeTrash = measurement
                let actual = sizes.storageTrashMeasurement(at: path)
                #expect(actual.allocatedBytes == bytes)
                let rows = StoragePageModel.homeRows(homeDirs: sizes.homeDirs, homeCaches: nil, home: home, trash: actual)
                let freeable = StoragePageModel.freeable(homeDirs: sizes.homeDirs, homeCaches: nil, home: home, trash: actual)
                #expect(rows.first?.action == (measurement == .measured(2 * GB) ? .emptyTrash : nil))
                #expect(freeable.first?.bytes == (measurement == .measured(2 * GB) ? 2 * GB : nil))
                let names = StoragePageModel.homeHiddenNames(sizes: sizes, home: home, denied: [], language: .en)
                #expect(names == (showDenial ? ["~/.Trash"] : []))
            }
            let waiting = StoragePageModel.foldersPhase(block: .loading(since: .now), hasCount: false)
            let mail = ProtectedLocation(relativePath: "Library/Mail", app: .mail)
            #expect(waiting == .wait)
            withLang(.en) {
                let denied = StoragePageModel.homeHiddenNames(sizes: nil, home: home, denied: [mail], language: .en)
                #expect(StoragePageModel.fdaNote(denied) == "Not shown here: Mail — Moonport couldn’t access these folders.")
            }
        }

        @Test func fullDiskAccess() {
            let denied = ProtectedLocations.denied(home: home) { path in
                switch path {
                case home + "/Library/Mail", home + "/Library/Safari": return .denied
                case home + "/Library/Messages": return .missing
                default: return .readable
                }
            }
            #expect(denied.map(\.app) == [.mail, .safari])
            #expect(StoragePageModel.hiddenNames(denied: denied, unreadableHome: [home + "/Documents", home + "/Documents"], language: .en)
                    == ["Mail", "Safari", "~/Documents"])
            #expect(StoragePageModel.hiddenNames(denied: denied, unreadableHome: [], language: .ru) == ["Почта", "Safari"])
            #expect(StoragePageModel.fdaNote([]) == nil)
            withLang(.en) {
                #expect(StoragePageModel.fdaNote(["Mail", "Messages", "Safari"])
                        == "Not shown here: Mail, Messages, Safari — Moonport couldn’t access these folders.")
                #expect(StoragePageModel.fdaNote(["Mail", "Messages", "Safari", "Contacts", "Notes"])
                        == "Not shown here: Mail, Messages, Safari and 2 more — Moonport couldn’t access these folders.")
            }
            withLang(.ru) {
                #expect(StoragePageModel.fdaNote(["Почта", "Сообщения", "Safari", "Контакты", "Заметки"])?.contains("Safari и ещё 2 —") == true)
            }
        }

        @Test func nvmeLabelUsesTheInternalDevicesOwnTypedLog() {
            let zero = Parsers.smartctlHealth(json: Data(#"{"nvme_smart_health_information_log":{"media_errors":0}}"#.utf8))
            let missing = Parsers.smartctlHealth(json: Data(#"{"nvme_smart_health_information_log":{}}"#.utf8))
            let ata = Parsers.smartctlHealth(json: Data(#"{"ata_smart_attributes":{"table":[]}}"#.utf8))
            #expect(zero?.mediaErrors == 0)
            #expect(missing == SmartHealth())
            #expect(ata == nil)
            withLang(.en) {
                for log in [zero, missing, ata] {
                    let verified = SmartDisk(device: "internal", title: "APPLE SSD", status: .verified, health: log)
                    let drive = StorageDrive(verified, smartctlPresent: true)
                    #expect(drive.state == .verified)
                    #expect(drive.isInternalNVMe == (log != nil))
                    #expect(drive.subtitle == (log == nil ? "Internal · — · Link —" : "Internal · NVMe · Link —"))
                    let external = StorageDrive(disk("/dev/disk7", log), smartctlPresent: true)
                    #expect(!external.isInternalNVMe && external.subtitle == "External · — · Link —")
                }
            }
            withLang(.ru) {
                let internalDrive = StorageDrive(disk("internal", zero), smartctlPresent: true)
                #expect(internalDrive.subtitle == "Внутренний · NVMe · Соединение —")
            }
        }

        @Test func driveStates() {
            #expect(StoragePageModel.driveState(disk("internal", health(nil, nil, \.criticalWarning, 4)), smartctlPresent: true) == .failing)
            #expect(StoragePageModel.driveState(disk("internal", health(nil, nil, \.criticalWarning, 2)), smartctlPresent: true) == .ok)
            #expect(StoragePageModel.driveState(disk("internal", health(nil, nil, \.mediaErrors, 1)), smartctlPresent: true) == .failing)
            #expect(StoragePageModel.driveState(disk("internal", health(\.percentageUsed, 80)), smartctlPresent: true) == .worn(80))
            #expect(StoragePageModel.driveState(disk("internal", health(\.percentageUsed, 79)), smartctlPresent: true) == .ok)
            #expect(StoragePageModel.driveState(disk("internal", nil), smartctlPresent: true) == .unavailable)
            #expect(StoragePageModel.driveState(disk("internal", nil), smartctlPresent: false) == .noData)
            withLang(.en) {
                #expect(StoragePageModel.driveSub(.worn(82), isInternal: true) == "INTERNAL · worn 82%")
                #expect(StoragePageModel.driveSub(.unavailable, isInternal: false) == "EXTERNAL · no data")
                #expect(StoragePageModel.driveSub(.ok, isInternal: true) == "INTERNAL · OK")
                #expect(StoragePageModel.statusLine(.failing)?.hot == true)
                #expect(StoragePageModel.statusLine(.unavailable)?.hot == false)
                #expect(StoragePageModel.statusLine(.ok) == nil)
                #expect(StoragePageModel.wearNote(.worn(85))?.contains("85%") == true)
                #expect(StoragePageModel.wearNote(.ok) == nil)
            }
            let ok = health(), bad = health(nil, nil, \.mediaErrors, 3)
            #expect(StoragePageModel.defaultSelection([disk("internal", ok), disk("/dev/disk4", bad), disk("/dev/disk5", bad)], smartctlPresent: true) == "/dev/disk4")
            #expect(StoragePageModel.defaultSelection([disk("internal", ok), disk("/dev/disk4", nil)], smartctlPresent: true) == "/dev/disk4")
            #expect(StoragePageModel.defaultSelection([disk("/dev/disk4", ok), disk("internal", ok)], smartctlPresent: true) == "internal")
            #expect(StoragePageModel.defaultSelection([disk("/dev/disk4", ok)], smartctlPresent: true) == "/dev/disk4")
            #expect(StoragePageModel.defaultSelection([], smartctlPresent: true) == nil)
        }

        @Test func kvTones() {
            withLang(.en) {
                @MainActor func tones(_ h: SmartHealth) -> [KVTone] { StoragePageModel.kvTiles(h).map(\.tone) }
                #expect(StoragePageModel.kvTiles(health()).count == 12)
                #expect(tones(health(\.temperatureC, 69))[0] == .plain && tones(health(\.temperatureC, 70))[0] == .amber)
                #expect(tones(health(\.percentageUsed, 79))[1] == .plain && tones(health(\.percentageUsed, 80))[1] == .amber)
                #expect(tones(health(\.percentageUsed, 100))[1] == .hot && tones(health(\.percentageUsed, 104))[1] == .hot)
                #expect(tones(health(\.availableSpare, 4))[2] == .hot && tones(health(\.availableSpare, 10))[2] == .plain)
                #expect(tones(health(nil, nil, \.mediaErrors, 0))[9] == .good && tones(health(nil, nil, \.mediaErrors, 27))[9] == .hot)
                #expect(tones(health(nil, nil, \.errorLogEntries, 0))[10] == .good && tones(health(nil, nil, \.errorLogEntries, 112))[10] == .plain)
                let c0 = StoragePageModel.kvTiles(health()), c1 = StoragePageModel.kvTiles(health(nil, nil, \.criticalWarning, 1))
                #expect(c0[11].value == "no" && c0[11].tone == .good && c1[11].value == "yes" && c1[11].tone == .hot)
                let c2 = StoragePageModel.kvTiles(health(nil, nil, \.criticalWarning, 2))
                #expect(c2[11].tone == .amber)
                #expect(c0[0].value == "39 °C" && c0[4].value == "1,234" && c0[7].value == "38.2 TB")
                let none = StoragePageModel.kvTiles(nil)
                #expect(none.count == 12 && none.allSatisfy { $0.value == "—" && $0.tone == .muted })
                let partial = StoragePageModel.kvTiles(health(nil, nil, \.dataUnitsRead, nil))
                #expect(partial[7].value == "—" && partial[7].tone == .muted)
            }
        }

        @Test func installAndLayout() {
            withLang(.en) {
                #expect(StoragePageModel.installFailureText(.exitCode(1)) == "Couldn’t install smartmontools: brew exited with code 1.")
                #expect(StoragePageModel.installFailureText(.timedOut).contains("5 min"))
                #expect(StoragePageModel.installFailureText(.noBrew).contains("Homebrew"))
            }
            #expect(StoragePageModel.splitLeftWidth(wide: true) == 240 && StoragePageModel.splitLeftWidth(wide: false) == 200)
            #expect(StoragePageModel.kvColumns(wide: true) == 3 && StoragePageModel.kvColumns(wide: false) == 2)
        }
    }
}
