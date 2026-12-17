// Engine/Navigation.swift
// REDESIGN-FOUNDATION: the main window's navigation state (handoff 00 §5): pages, the cards a
// deep link can focus, the page state a link hands over, and Back. Pure; covered by tests.
import Foundation
import Observation

/// Content mode of the main window (header «This Mac | iPhone»).
enum AppMode: Hashable, Sendable {
    case mac, iphone
}

/// This Mac pages. Settings is its own window, never a page.
enum Page: String, CaseIterable, Hashable, Sendable {
    case home, cpu, memory, storage, battery, security, backups, system, history

    /// Cards a deep link can focus on this page, in on-page order (handoff swiftui/03–10).
    var cards: [CardID] {
        switch self {
        case .home: return []
        case .cpu: return [.cpu, .procs]
        case .memory: return [.usage, .comp, .procs]
        case .storage: return [.disk, .folders, .smart]
        case .battery: return [.batnow, .bathero, .bathist]
        case .security: return [.protect, .updates, .crashes]
        case .backups: return [.tm, .claude]
        case .system: return [.sleep, .auto, .brew, .energy]
        case .history: return [.hist]
        }
    }
}

/// Handoff `focus` card ids. `procs` is on both the CPU and the Memory page.
enum CardID: String, CaseIterable, Hashable, Sendable {
    case cpu, procs, usage, comp, disk, folders, smart, protect, updates, crashes, tm, claude
    case sleep, auto, brew, energy, batnow, bathero, bathist, hist
}

/// Storage › Folders segmented control (05-storage «Home | System»).
enum FoldersSegment: String, CaseIterable, Hashable, Sendable {
    case home, system
}

// History chart metric (10-history «Disk | Battery | Cycles | Swap»): `HistoryMetric` in Engine/HistorySeries.swift.

/// Where a navigation goes. A focus card or page state that does not belong to `page` is dropped.
struct Destination: Equatable, Sendable {
    let page: Page
    let focus: CardID?
    let foldersSegment: FoldersSegment?
    let historyMetric: HistoryMetric?

    init(_ page: Page, focus: CardID? = nil,
         foldersSegment: FoldersSegment? = nil, historyMetric: HistoryMetric? = nil) {
        self.page = page
        self.focus = focus.flatMap { page.cards.contains($0) ? $0 : nil }
        self.foldersSegment = page == .storage ? foldersSegment : nil
        self.historyMetric = page == .history ? historyMetric : nil
    }

    static let home = Destination(.home)
}

struct SocHomeReturn: Equatable, Sendable {
    enum Origin: Hashable, Sendable { case now, sections }
    let origin: Origin
    let scrollY: CGFloat
    let keyboard: Bool
}

/// Window-local values that can survive covering or occluding the SoC route.
/// A request, a confirmation and a chart cursor expire on hiding.
@MainActor
final class SocRouteRestoration {
    var scrollY: CGFloat?
    private var handledSerial: Int?
    var usageLayout: SocUsageLayout?
    var usageReadings: SocUsageReadings?
    var usageRegisterHasGPU: Bool?
    var coresPresentation: SocCoresPresentation?
    var chartTogether: Bool?
    var coresExpanded: Bool?
    var metric: Metric?
    var showsAllProcesses: Bool?
    var inspectedProcess: SocProcessID?
    var processOrder: [SocProcessID] = []
    var processResult: (name: String, outcome: SocActionOutcome)?
    var processCover: (@MainActor () -> SocProcessCover)?
    var appeared = false

    func pendingFocus(in destination: Destination, serial: Int) -> CardID? {
        guard destination.page == .cpu, handledSerial != serial else { return nil }
        return destination.focus
    }

    func consumeFocus(in destination: Destination, serial: Int) -> CardID? {
        let focus = pendingFocus(in: destination, serial: serial)
        if destination.page == .cpu { handledSerial = serial }
        return focus
    }
}

struct SocUsageLayout: Equatable {
    var hasGPU = false
    var waiting = true
    var showsSelector = false
}

struct SocUsageReadings: Equatable {
    let cpu: String
    let gpu: String
    let activeCores: Int
    let gpuCores: Int?
    let warningMinutes: Int?
    let warningSince: Date?
    let failure: String?
}

struct SocCoresPresentation: Equatable {
    var groups: [CoreGroup] = []
    var failed = false
    var hasReading = false

    var canDisclose: Bool { hasReading && !failed && !groups.isEmpty }
}

/// Keep the original offset while the scroll view can only reach an intermediate limit.
struct SocScrollRestore {
    private(set) var target: CGFloat?
    private var commanded: CGFloat?

    init(target: CGFloat? = nil) { self.target = target }

    mutating func update(y: CGFloat, limit: CGFloat, settled: Bool) -> CGFloat? {
        guard let target else { return nil }
        let reachable = min(target, limit)
        if abs(y - reachable) < 1 {
            if settled { cancel() }
            else { commanded = nil }
            return nil
        }
        guard commanded != reachable else { return nil }
        commanded = reachable
        return reachable
    }

    mutating func cancel() { self = Self() }
}

/// An activation belongs to one route serial and one continuous CPU warning.
struct SocWarningFocus {
    struct Request: Equatable {
        let serial: Int
        let since: Date
    }

    private(set) var request: Request?

    mutating func activate(serial: Int, since: Date) {
        request = Request(serial: serial, since: since)
    }

    mutating func cancel() { request = nil }

    mutating func take(serial: Int, since: Date?, revealed: Date?, visible: Bool) -> Bool {
        guard let request else { return false }
        guard visible, request.serial == serial, request.since == since else {
            cancel()
            return false
        }
        guard revealed == request.since else { return false }
        cancel()
        return true
    }
}

@MainActor
@Observable
final class NavigationRouter {
    var mode: AppMode = .mac {
        didSet { if mode != oldValue { clearHomeReturn() } }
    }
    /// REDESIGN-REPORT: the Report sheet is presented while this is true (`MainWindowView` `.sheet(isPresented:)`).
    var isReportShown = false
    private(set) var destination: Destination = .home
    /// +1 on every navigation, a repeat of the current destination included, so a page can
    /// re-run scroll + focus pulse for a second tap on the same deep link.
    private(set) var navigationSerial = 0
    /// REDESIGN-CPU D17: true while an inline destructive confirm owns Esc; MainWindowView then removes the Esc/⌘[ Back shortcuts.
    var isInlineConfirmOpen = false
    @ObservationIgnored var homeScrollY: CGFloat = 0
    @ObservationIgnored var homeCoverDisclosure: (@MainActor () -> Bool)?
    @ObservationIgnored var homeCoverDisclosureOwner: UUID?
    @ObservationIgnored var socEscape: (() -> Bool)?
    @ObservationIgnored private var socHomeEntry: SocHomeReturn?
    @ObservationIgnored private(set) var socRouteRestoration = SocRouteRestoration()
    private(set) var socHomeReturn: SocHomeReturn?

    var canGoBack: Bool { destination.page != .home || isReportShown }

    /// Shows `destination` in This Mac mode, in place of an open report.
    func navigate(to destination: Destination) {
        clearHomeReturn()
        if self.destination.page != .cpu || destination.page != .cpu {
            socRouteRestoration = SocRouteRestoration()
            isInlineConfirmOpen = false
            socEscape = nil
        }
        mode = .mac
        isReportShown = false
        self.destination = destination
        navigationSerial += 1
        PerfSignposts.pageShown(destination.page)
    }

    func openSocFromHome(_ origin: SocHomeReturn.Origin, keyboard: Bool) {
        let entry = SocHomeReturn(origin: origin, scrollY: homeScrollY, keyboard: keyboard)
        let originatedAtHome = mode == .mac && destination.page == .home && !isReportShown
        navigate(to: Destination(.cpu, focus: .cpu))
        if originatedAtHome { socHomeEntry = entry }
    }

    func consumeSocHomeReturn(serial: Int) -> SocHomeReturn? {
        guard navigationSerial == serial, destination == .home else { return nil }
        defer { socHomeReturn = nil }
        return socHomeReturn
    }

    private func clearHomeReturn() {
        socHomeEntry = nil
        socHomeReturn = nil
    }

    @discardableResult
    func keyboardBack(escape: Bool) -> Bool {
        if isReportShown { return back() }
        if destination.page == .cpu, escape, socEscape?() == true { return true }
        guard !isInlineConfirmOpen else { return false }
        return back()
    }

    /// Back chip, Esc, ⌘[: the sheet closes (the page underneath stays); a section page returns to Home;
    /// on Home it does nothing.
    @discardableResult
    func back() -> Bool {
        guard canGoBack else { return false }
        if isReportShown {
            isReportShown = false
            return true
        }
        let entry = destination.page == .cpu ? socHomeEntry : nil
        navigate(to: .home)
        socHomeReturn = entry
        return true
    }
}
