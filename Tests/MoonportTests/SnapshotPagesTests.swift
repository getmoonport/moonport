import AppKit
import Synchronization
import Testing
@testable import Moonport

private typealias Pages = SnapshotPages
private let orderFilters = [
    "content-security-firewall-off-dark", "content-security-crashes-dark", "content-security-narrowest-dark", "content-security-bars-dark",
    "content-backups-backing-dark", "content-backups-claude-run-dark", "content-backups-delete-results-dark", "content-backups-bars-dark",
    "content-system-startup-flow-dark", "content-system-energy-dark",
    "content-history-tooltip-dark", "content-history-states-dark", "content-history-since-states-dark",
    "content-security-crash-actions-light",
    "content-backups-dest-facts-light", "content-backups-delete-confirm-narrowest-light", "content-backups-delete-disabled-light",
    "content-system-sleep-light", "content-system-brew-light", "content-system-bars-light",
    "content-history-tooltip-light", "content-history-narrow-light", "content-history-bars-light",
]
private let failureFilters = ["content-backups-backing-dark", "content-backups-bars-dark"]
private let setupCause = "injected Pages setup failure"
private let invalidSampleCause = "invalid tmutil-status/tmutil-status-backing-synthetic.txt"

extension SerialTests {
    @Test(.enabled(if: PagesLive.enabled(filters: orderFilters)))
    @MainActor
    func liveCanarySnapshotPagesOrder() throws {
        let out = try PagesLive.output(filters: orderFilters)
        let expected = Array(orderFilters.prefix(13).reversed()) + Array(orderFilters.suffix(10).reversed())
        let probe = PagesRenderProbe(expected: expected, reversesOrder: true)
        try probe.runContent()
        probe.verifyTotals(success: true)

        let trailer = orderFilters.map { "# only: \($0)" } + ["# complete 23 states (filtered)"]
        let rows = expected.map { "\($0)\tok" } + trailer
        #expect(try String(contentsOf: out.appendingPathComponent("rendered.tsv"), encoding: .utf8)
                == rows.joined(separator: "\n") + "\n")
        let current = out.appendingPathComponent("current")
        #expect(try FileManager.default.contentsOfDirectory(atPath: current.path).sorted() == expected.map { "\($0).png" }.sorted())
        for name in expected {
            let file = current.appendingPathComponent("\(name).png")
            let bytes = try Data(contentsOf: file).count
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            let length = try #require(attributes[.size] as? NSNumber)
            #expect(attributes[.type] as? FileAttributeType == .typeRegular && bytes > 0 && length.intValue == bytes)
            print("PAGES-FILE state=\(name) bytes=\(bytes) file_bytes=\(length)")
        }
    }

    @Test(.enabled(if: PagesLive.enabled(filters: failureFilters)))
    @MainActor
    func liveCanarySnapshotPagesFailure() throws {
        let out = try PagesLive.output(filters: failureFilters)
        let state = try #require(failureFilters.first)
        let probe = PagesRenderProbe(expected: [state], reversesOrder: false)
        var diagnostic: String?
        expectPagesSetupIssue(state: state, cause: setupCause) {
            do {
                try probe.runContent()
            } catch let error as WindowCaptureError {
                diagnostic = error.description
            } catch {
                Issue.record("unexpected Pages failure: \(error)")
            }
        }
        #expect(diagnostic == pagesStopDiagnostic(state: state, cause: setupCause))
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
        probe.verifyTotals(success: false)
        print("PAGES-FAILURE state=\(state) diagnostic=\(diagnostic ?? "missing")")
    }

    private enum PagesLive {
        static func enabled(filters: [String]) -> Bool {
            let env = ProcessInfo.processInfo.environment
            return env["MACDASH_LIVE"] == "1" && env[SnapshotReadiness.environmentKey] == "candidate"
                && SnapshotEnv.outDir != nil && SnapshotEnv.onlyPatterns == filters
        }

        @MainActor
        static func output(filters: [String]) throws -> URL {
            try #require(PagesLive.enabled(filters: filters))
            let out = try #require(SnapshotEnv.outDir)
            let fixed = try #require(ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"])
            let home = NSHomeDirectory()
            let account = try #require(getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) })
            func canonical(_ path: String) -> URL {
                URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
            }
            try #require(fixed.hasPrefix("/") && canonical(fixed) == canonical(home) && canonical(home) == canonical(FileManager.default.homeDirectoryForCurrentUser.path), "fixed home is ineffective")
            try #require(!account.isEmpty && canonical(home) != canonical(account) && canonical(home) != canonical(out.path),
                         "isolated home must differ from the account home and snapshot output")
            try #require(SnapshotEnv.formattingLocaleIsPinned(), "missing effective pins: \(SnapshotEnv.localeReport())")
            print("PAGES-ENV readiness=candidate home=\(home) fixed_home=\(fixed) account=\(account) output=\(out.path) filters=\(filters) \(SnapshotEnv.localeReport())")
            return out
        }
    }

    private struct PagesInputs: Equatable {
        let language: AppLanguage
        let choice: LanguageChoice
        let rawLanguage: NSObject?
        let rawChoice: NSObject?

        @MainActor
        init() {
            language = L10nStore.shared.language
            choice = L10nStore.shared.choice
            let defaults = UserDefaults.standard
            rawLanguage = defaults.object(forKey: L10nStore.defaultsKey) as? NSObject
            rawChoice = defaults.object(forKey: L10nStore.choiceKey) as? NSObject
        }

        @MainActor
        func restore() {
            let store = L10nStore.shared
            store.choice = choice
            store.language = language
            let defaults = UserDefaults.standard
            for (key, value) in [(L10nStore.defaultsKey, rawLanguage), (L10nStore.choiceKey, rawChoice)] {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
    }

    @MainActor
    private final class PagesRenderProbe: Pages.Observer, SnapshotLifetime.Probe {
        private final class WeakModel {
            weak var model: AppModel?
            init(_ model: AppModel) { self.model = model }
        }

        private final class WeakRouter {
            weak var router: NavigationRouter?
            init(_ router: NavigationRouter) { self.router = router }
        }

        private var routers: [WeakRouter] = []
        private var events: [String] = []
        private var loads: [String] = []
        private var madeRouters = 0

        let expected: [String]
        let reversesOrder: Bool
        private var preparing: [String] = []
        private var seeded: [String] = []
        private var prepared: [String] = []
        private var built: [String] = []
        private var placed: [String] = []
        private var written: [String] = []
        private var cleaned: [String] = []
        private var restored: [String] = []
        private var roles: [Pages.Role] = []
        private var scales: [CGFloat] = []
        private var models: [WeakModel] = []
        private weak var host: NSView?
        private weak var window: NSWindow?
        private var name = ""
        private var callbackHits = 0

        init(expected: [String], reversesOrder: Bool) {
            self.expected = expected
            self.reversesOrder = reversesOrder
        }

        private var appearance: NSAppearance.Name { name.hasSuffix("-dark") ? .darkAqua : .aqua }
        private var released: Bool { models.allSatisfy { $0.model == nil } && routers.allSatisfy { $0.router == nil } && host == nil && window == nil }

        func runContent() throws {
            let appearance = NSApplication.shared.appearance
            let outer = SnapshotReadiness.current
            defer {
                #expect(NSApplication.shared.appearance === appearance && released)
                #expect(SnapshotReadiness.current?.state == outer?.state && SnapshotReadiness.current?.mode == outer?.mode)
            }
            try SnapshotReadiness.withState("pages-prior", modeValue: "legacy") {
                defer { expectPagesPriorTrial() }
                try Pages.$observer.withValue(self) {
                    try SnapshotLifetime.$probe.withValue(self) {
                        try SerialTests.SnapshotTests().contentStates()
                    }
                }
            }
        }

        func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws {
            #expect(released && restored == preparing)
            expectPagesPriorTrial()
            try #require(preparing.count < expected.count, "unexpected Pages preparation: \(name)")
            #expect(name == expected[preparing.count])
            self.name = name
            preparing.append(name)
            roles.removeAll()
            #expect(events.isEmpty)
            events = ["prepare"]
            callbackHits = 0
            #expect(NSApplication.shared.appearance?.name == appearance)
            #expect(VisualFixture.forced && NSScroller.preferredScrollerStyle == .overlay)
            print("PAGES-PREPARE state=\(name) appearance=\(appearance.rawValue)")

            let settings = AppSettings.shared
            let original = PagesInputs()
            let originalCallback = settings.onAssessmentSettingsChange
            cleanup.register {
                original.restore()
                settings.onAssessmentSettingsChange = originalCallback
                #expect(PagesInputs() == original)
            }

            let counting = !reversesOrder || preparing.count.isMultiple(of: 2)
            let defaults = UserDefaults.standard
            let store = L10nStore.shared
            #expect(store.choice == .en)
            store.language = counting ? .en : .ru
            if counting {
                settings.onAssessmentSettingsChange = { _ in self.callbackHits += 1 }
                defaults.set(AppLanguage.ru.rawValue, forKey: L10nStore.defaultsKey)
                defaults.set(LanguageChoice.system.rawValue, forKey: L10nStore.choiceKey)
            } else {
                settings.onAssessmentSettingsChange = nil
                defaults.removeObject(forKey: L10nStore.defaultsKey)
                defaults.removeObject(forKey: L10nStore.choiceKey)
            }
            let incoming = PagesInputs()
            #expect(incoming.language == (counting ? .en : .ru) && incoming.choice == .en)
            #expect(incoming.rawLanguage == (counting ? AppLanguage.ru.rawValue as NSString : nil))
            #expect(incoming.rawChoice == (counting ? LanguageChoice.system.rawValue as NSString : nil))
            cleanup.register {
                let actual = PagesInputs()
                #expect(actual == incoming, "Pages inputs differ after cleanup for \(name)")
                let callback = settings.onAssessmentSettingsChange
                #expect((callback != nil) == counting && self.callbackHits == 0)
                callback?(settings.assessmentSettings)
                #expect(self.callbackHits == (counting ? 1 : 0))
                self.events.append("cleanup")
                self.cleaned.append(name)
                print("PAGES-CLEANUP state=\(name) language=\(actual.language.rawValue) choice=\(actual.choice.rawValue) "
                      + "raw_language=\(String(describing: actual.rawLanguage)) raw_choice=\(String(describing: actual.rawChoice)) "
                      + "callback_hits=\(self.callbackHits)")
            }
        }

        func willSeed(_ role: Pages.Role) {
            events.append("seed " + role.rawValue)
            roles.append(role)
            seeded.append(name)
            let store = L10nStore.shared
            #expect(store.language == .en && store.choice == .en && NSApplication.shared.appearance?.name == appearance)
            print("PAGES-SEED state=\(name) role=\(role) language=\(store.language.rawValue) choice=\(store.choice.rawValue)")
        }

        func willReadHome() { events.append("home") }
        func willLoadSample() {
            events.append("sample")
            loads.append(name)
        }
        func willMakeRouter() {
            events.append("router")
            madeRouters += 1
        }
        func willProject(_ role: Pages.Role, pin: Pages.Pin) {
            #expect(role == .historyAll)
            events.append("project " + pin.rawValue)
        }

        private var cards: [Pages.Role] {
            switch name {
            case orderFilters[0]: return [.secFirewallOff, .secFirewallOff, .secFirewallOff]
            case orderFilters[1]: return [.secCrashes, .secCrashes]
            case orderFilters[2]: return [.secMixed, .secMixed]
            case orderFilters[3]: return [.secAllOn, .secFirewallOff, .secEnabling, .secOffStates, .secUpdates, .secCrashes, .secCollecting, .secRefreshing]
            case orderFilters[4]: return [.bkBacking, .bkStopping, .bkPreparing, .bkFindingChanges, .bkStartFailed, .bkStarting]
            case orderFilters[5]: return [.bkClaudeFailedFresh, .bkClaudeFailedStale, .bkClaudeRunning, .bkClaudeInterrupted, .bkClaudeNoJob]
            case orderFilters[6]: return [.bkDeleteSuccess, .bkDeletePartial, .bkDeleteFailure, .bkDeletePermission]
            case orderFilters[7]: return [.bkNotSet, .bkOk, .bkOverdue7, .bkOverdue30, .bkBacking, .bkClaudeStale, .bkClaudeMissing, .bkWait, .bkClaudeFailedFresh, .bkClaudeRunning]
            case orderFilters[8]: return [.sysChecked, .sysDeleting, .sysRemoved]
            case orderFilters[9]: return [.sysDefault, .sysDefault, .sysDefault]
            case orderFilters[10]: return [.historyAll, .historyAll, .historyAll]
            case orderFilters[11]: return [.history122, .historyTwoDays, .historyOneDay, .historyNoDays, .historyRestarted, .historyUnreadable, .historyReading, .historyNoBattery]
            case orderFilters[12]: return [.historyGap, .historyShortSwap, .historyAll]
            case orderFilters[13]: return [.secCrashActions, .secCrashFailed, .secCrashWorking]
            case orderFilters[14]: return [.bkNetwork, .bkUnknownKind]
            case orderFilters[15]: return [.bkDeleteConfirm]
            case orderFilters[16]: return [.bkBacking, .bkUnread]
            case orderFilters[17]: return [.sysDefault, .sysNone, .sysWait]
            case orderFilters[18]: return [.sysDefault, .sysBrewUpdating, .sysBrewOK, .sysBrewNone, .sysBrewCheckFailed, .sysBrewUpgradeFailed, .sysBrewStopped]
            case orderFilters[19]: return [.sysDefault, .sysBarNoneOutdated, .sysBarUpdating, .sysBarStale, .sysBarApplyFailed, .sysBarClear]
            case orderFilters[20]: return [.historyAll, .historyAll, .historyAll]
            case orderFilters[21]: return [.historyAll, .historyAll]
            case orderFilters[22]: return [.historyAll, .historyOneDay, .historyNoDays, .historyUnreadable, .historyReading]
            default: Issue.record("unplanned Pages state \(name)"); return []
            }
        }

        private var expectedPins: [Pages.Pin] {
            if name == orderFilters[10] || name == orderFilters[20] { return [.diskMonth, .cyclesMonth, .swapMonthTop] }
            return name == orderFilters[12] ? [.swapQuarter] : []
        }

        private var expectedRouters: Int {
            if name == orderFilters[8] || name == orderFilters[9] { return 3 }
            return [10, 11, 12, 20, 21].contains { name == orderFilters[$0] } ? 1 : 0
        }

        private var needsHome: Bool { [1, 3, 8, 13].contains { name == orderFilters[$0] } }
        private var needsSample: Bool { [4, 7, 16].contains { name == orderFilters[$0] } }

        func didPrepare(_ fixture: Pages.Fixture) throws {
            #expect(prepared.count + 1 == preparing.count && released)
            expectPagesPriorTrial()
            var seen: Set<Pages.Role> = []
            let distinct = cards.filter { seen.insert($0).inserted }
            var steps = ["prepare"]
            if needsHome { steps.append("home") }
            if needsSample { steps.append("sample") }
            steps += distinct.map { "seed " + $0.rawValue }
            steps += expectedPins.map { "project " + $0.rawValue }
            steps += Array(repeating: "router", count: expectedRouters)
            #expect(events == steps)
            #expect(roles == distinct && fixture.entry.roles == distinct && fixture.entry.cardRoles == cards)
            #expect(fixture.entry.name(in: name.hasSuffix("-dark") ? "dark" : "light") == name)
            try #require(Set(fixture.models.keys) == seen && fixture.routers.count == expectedRouters)
            #expect(Set(fixture.models.values.map(ObjectIdentifier.init)).count == distinct.count)
            #expect(Set(fixture.routers.map(ObjectIdentifier.init)).count == expectedRouters)
            models = distinct.map { WeakModel(fixture.model($0)) }
            routers = fixture.routers.map(WeakRouter.init)
            try verifyInputs(fixture)
            prepared.append(name)
            events.append("complete")
            verifyDisplay(at: "PREPARED")
            if !reversesOrder { throw WindowCaptureError(description: setupCause) }
        }

        func didBuild(_ fixture: Pages.Fixture) {
            #expect(built.count + 1 == prepared.count && written.count == built.count)
            #expect(fixture.entry.cardRoles == cards && fixture.entry.roles == roles)
            #expect(fixture.models.count == models.count && fixture.routers.count == routers.count)
            for (role, expected) in zip(roles, models) {
                #expect(fixture.models[role] === expected.model && expected.model != nil)
            }
            for (actual, expected) in zip(fixture.routers, routers) { #expect(actual === expected.router) }
            verifyCandidateTrial()
            built.append(name)
            events.append("build")
            verifyDisplay(at: "BUILD")
        }

        func didPlace(_ host: NSView, _ window: NSWindow) {
            #expect(placed.count + 1 == built.count && models.allSatisfy { $0.model != nil })
            #expect(host.window === window && host.superview === window.contentView && window.backingScaleFactor == 2)
            #expect(NSApplication.shared.appearance?.name == appearance)
            verifyCandidateTrial()
            #expect(routers.allSatisfy { $0.router != nil })
            events.append("place")
            placed.append(name)
            scales.append(window.backingScaleFactor)
            self.host = host
            self.window = window
            print("PAGES-PLACE state=\(name) attached=\(host.window === window) scale=\(window.backingScaleFactor)")
        }

        func willWrite() {
            #expect(written.count + 1 == placed.count && cleaned.count == written.count)
            #expect(!models.isEmpty && models.allSatisfy { $0.model != nil })
            expectPagesPriorTrial()
            events.append("write")
            written.append(name)
            verifyDisplay(at: "WRITE")
        }

        func willRestore() {
            #expect(released && cleaned == preparing)
            expectPagesPriorTrial()
            #expect(NSApplication.shared.appearance?.name == appearance)
            events.append("restore")
            let tail = reversesOrder ? ["complete", "build", "place", "write", "cleanup", "restore"] : ["complete", "cleanup", "restore"]
            #expect(Array(events.suffix(tail.count)) == tail)
            let setupCount = 1 + (needsHome ? 1 : 0) + (needsSample ? 1 : 0) + roles.count + expectedPins.count + expectedRouters
            #expect(events.count == setupCount + tail.count)
            print("PAGES-EVENTS state=\(name) order=\(events) router_survivors=\(routers.filter { $0.router != nil }.count)")
            events.removeAll()
            restored.append(name)
            print("PAGES-RESTORE state=\(name) model_survivors=\(models.filter { $0.model != nil }.count) "
                  + "host_released=\(host == nil) window_released=\(window == nil)")
        }

        func verifyTotals(success: Bool) {
            #expect(preparing == expected && prepared == expected && cleaned == expected && restored == expected)
            let rendered = success ? expected : []
            #expect(built == rendered && placed == rendered && written == rendered)
            #expect(scales == Array(repeating: 2, count: rendered.count) && released)
            let darkSeeds = seeded.filter { $0.hasSuffix("-dark") }.count
            let lightSeeds = seeded.filter { $0.hasSuffix("-light") }.count
            let themeSeedCounts = [darkSeeds, lightSeeds]
            #expect(themeSeedCounts == (success ? [52, 31] : [6, 0]))
            let sampleNames = success ? [orderFilters[7], orderFilters[4], orderFilters[16]] : [failureFilters[0]]
            #expect(loads == sampleNames && madeRouters == (success ? 11 : 0) && events.isEmpty)
            print("PAGES-INPUT-TOTAL samples=\(loads) routers=\(madeRouters)")
            print("PAGES-TOTAL prepare=\(preparing) complete=\(prepared) build=\(built) place=\(placed) write=\(written) "
                  + "cleanup=\(cleaned) restore=\(restored) dark_seeds=\(darkSeeds) light_seeds=\(lightSeeds) scales=\(scales)")
        }

        private func verifyCandidateTrial() {
            #expect(SnapshotReadiness.current?.state == name && SnapshotReadiness.current?.mode == .candidate)
        }

        private func verifyDisplay(at phase: String) {
            let store = L10nStore.shared
            #expect(store.language == .en && store.choice == .en)
            #expect(NSApplication.shared.appearance?.name == appearance)
            #expect(models.count == roles.count && routers.count == expectedRouters)
            #expect(routers.allSatisfy { $0.router != nil })
            for (role, ref) in zip(roles, models) {
                let model = ref.model
                #expect(model?.lastReportRender?.language == .en && model?.settings === AppSettings.shared)
                print("PAGES-\(phase) state=\(name) role=\(role) language=\(store.language.rawValue) choice=\(store.choice.rawValue) report=\(model?.lastReportRender?.language.rawValue ?? "missing")")
            }
        }

        private func verifyInputs(_ fixture: Pages.Fixture) throws {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            #expect(fixture.home == (needsHome ? home : nil))
            #expect((fixture.sample != nil) == needsSample)
            if let sample = fixture.sample {
                checkSample(sample)
                print("PAGES-SAMPLE state=\(name) status=\(sample)")
            }
            let pending: [EnergyChange] = name == orderFilters[9]
                ? [.init(bucket: .battery, key: "displaysleep", value: "5"), .init(bucket: .ac, key: "powernap", value: "0")] : []
            #expect(fixture.pending == pending)
            #expect(Set(fixture.hover.keys) == Set(expectedPins))
            print("PAGES-INPUT state=\(name) home=\(String(describing: fixture.home)) pending=\(fixture.pending) hover=\(fixture.hover)")
            for role in roles {
                let model = fixture.model(role)
                switch role {
                case .secCrashes, .secCrashActions, .secCrashFailed, .secCrashWorking:
                    let groups = try #require(model.report.crashes)
                    let root = "/Library/Logs/DiagnosticReports"
                    #expect(groups.map(\.directory) == [home + root, root, home + root])
                    for group in groups {
                        #expect(group.reportPaths.allSatisfy { $0.hasPrefix(group.directory + "/") })
                    }
                    let path = home + root + "/Moonport-2026-01-15-094112.ips"
                    #expect(fixture.openedReport == path && groups.first?.newestReportPath == path)
                    #expect(groups.first?.reportPaths.first == path)
                    print("PAGES-SECURITY role=\(role) opened=\(String(describing: fixture.openedReport)) paths=\(groups.flatMap(\.reportPaths))")
                    if role == .secCrashActions {
                        let hidden = try #require(model.report.crashesHidden)
                        #expect(hidden.count == 2 && Set(hidden.map(\.directory)) == Set([home + root, root]))
                        print("PAGES-HIDDEN paths=\(hidden.flatMap(\.reportPaths))")
                    }
                case .bkBacking, .bkStopping:
                    let backup = try #require(model.timeMachine.backup)
                    checkSample(backup)
                    #expect(model.timeMachine.action == (role == .bkBacking ? .idle : .stopping))
                    print("PAGES-TM role=\(role) backup=\(backup) action=\(model.timeMachine.action)")
                case .bkClaudeRunning:
                    #expect(model.claudeRun.progress == 0.62)
                    print("PAGES-CLAUDE progress=\(String(describing: model.claudeRun.progress))")
                case .bkClaudeNoJob:
                    #expect(model.claudeRun.job == nil)
                    print("PAGES-CLAUDE job=\(String(describing: model.claudeRun.job))")
                case .bkDeleteSuccess, .bkDeletePartial, .bkDeleteFailure, .bkDeletePermission:
                    let tool = SnapshotDeleteFailure.tool("Failed to delete local snapshot '2026-01-15-090000'")
                    let result: SnapshotDeleteResult
                    switch role {
                    case .bkDeleteSuccess: result = .init(deleted: 3, failed: 0, failure: nil)
                    case .bkDeletePartial: result = .init(deleted: 1, failed: 2, failure: tool)
                    case .bkDeleteFailure: result = .init(deleted: 0, failed: 3, failure: tool)
                    default: result = .init(deleted: 0, failed: 3, failure: .permission)
                    }
                    #expect(model.timeMachine.deleteState == .finished(result))
                    print("PAGES-DELETE role=\(role) state=\(model.timeMachine.deleteState)")
                case .bkDeleteConfirm:
                    #expect(model.timeMachine.showDeleteConfirm && model.timeMachine.deleteState == .idle)
                case .bkUnread:
                    #expect(model.report.snapshots == nil)
                case .bkNetwork, .bkUnknownKind:
                    let destination = try #require(model.report.tmDest ?? nil)
                    if role == .bkNetwork {
                        #expect(destination.kind == "Network" && destination.quotaBytes == 500_000_000_000)
                    } else {
                        #expect(destination.kind == nil && destination.quotaBytes == nil)
                    }
                    print("PAGES-DEST role=\(role) destination=\(destination)")
                case .sysChecked, .sysDeleting, .sysRemoved:
                    let items = model.startupItems
                    let info = try #require(model.report.autostart)
                    let orphanPaths: Set<String> = [home + "/Library/LaunchAgents/homebrew.mxcl.postgresql@14.plist",
                                                    "/Library/LaunchAgents/com.adobe.ARMDCHelper.plist"]
                    let paths = Set((info.userAgents + info.systemAgents + info.systemDaemons).filter(\.isOrphan).map(\.path))
                    #expect(paths == (role == .sysRemoved ? [] : orphanPaths))
                    #expect(items.deletingPaths == (role == .sysDeleting ? orphanPaths : []))
                    #expect(items.removedCount == (role == .sysRemoved ? 2 : 0))
                    #expect(items.checkedAt == VisualFixture.referenceDate.addingTimeInterval(-20))
                    print("PAGES-STARTUP role=\(role) orphans=\(paths) deleting=\(items.deletingPaths) removed=\(items.removedCount)")
                case .sysNone, .sysWait:
                    #expect(model.wakeSampled == (role == .sysNone))
                    #expect(model.wakeHolders.isEmpty && model.systemWakeHolders.isEmpty)
                    print("PAGES-SLEEP role=\(role) sampled=\(model.wakeSampled)")
                case .sysBrewStopped:
                    #expect(model.report.brewOutdated == ["node", "python@3.13"])
                    print("PAGES-BREW stopped=\(String(describing: model.report.brewOutdated))")
                default:
                    if name.hasPrefix("content-history-") { try verifyHistory(fixture, role: role, model: model) }
                }
            }
        }

        private func verifyHistory(_ fixture: Pages.Fixture, role: Pages.Role, model: AppModel) throws {
            let counts: [Pages.Role: Int] = [
                .history122: 122, .historyTwoDays: 2, .historyOneDay: 1, .historyNoDays: 0, .historyRestarted: 1,
                .historyUnreadable: 0, .historyReading: 0, .historyNoBattery: 500, .historyAll: 500,
                .historyGap: 498, .historyShortSwap: 500
            ]
            let history = model.history
            let state = history.state
            let entries = state.mac_history
            #expect(entries.count == counts[role] && state.last_run == entries.last?.date)
            let restart = role == .historyRestarted ? "mac_check_state.json.unreadable-20260115-103000" : nil
            #expect(state.unreadable_backup == restart)
            #expect(history.unreadable == (role == .historyUnreadable || role == .historyReading))
            #expect(history.refreshing == (role == .historyReading))
            print("PAGES-HISTORY role=\(role) days=\(entries.count) backup=\(String(describing: state.unreadable_backup)) unreadable=\(history.unreadable) refreshing=\(history.refreshing)")
            if history.unreadable {
                let path = history.filePath
                #expect(path == "~/Library/Application Support/" + AppInfo.supportFolderName + "/mac_check_state.json")
                print("PAGES-HISTORY path=\(path)")
            }
            if role == .historyNoBattery { #expect(entries.allSatisfy { $0.battery_pct == nil && $0.cycles == nil }) }
            if role == .historyShortSwap {
                let swaps = entries.compactMap(\.swap)
                #expect(swaps.count == 4 && entries.suffix(4).compactMap(\.swap) == swaps)
                print("PAGES-SHORT swaps=\(swaps)")
            }
            guard role == .historyAll else { return }
            for pin in expectedPins {
                let metric: HistoryMetric
                let range: HistoryRange
                switch pin {
                case .diskMonth: metric = .disk; range = .month
                case .cyclesMonth: metric = .cycles; range = .month
                case .swapMonthTop: metric = .swap; range = .month
                case .swapQuarter: metric = .swap; range = .quarter
                }
                let points = HistoryPageModel.visiblePoints(entries, metric: metric, range: range, calendar: .current)
                let values = points.map(\.value)
                let actual = try #require(fixture.hover[pin])
                try #require(values.indices.contains(actual))
                let expected: Int
                switch pin {
                case .diskMonth, .swapQuarter: expected = 0
                case .cyclesMonth: expected = 29
                case .swapMonthTop:
                    let high = try #require(values.max())
                    expected = try #require(values.firstIndex(of: high))
                }
                #expect(actual == expected)
                print("PAGES-PIN pin=\(pin) samples=\(values.count) index=\(actual) expected=\(expected) value=\(values[actual])")
            }
        }
    }

    @Suite @MainActor
    struct SnapshotPagesTests {
        @Test func inventoryPreservesOrderAndInputs() {
            let security = """
                firewall-off all-on enabling banners off-states unknown updates crashes crash-actions
                crash-actions-narrow narrow mixed narrowest bars
                """.split(whereSeparator: \.isWhitespace).map { "content-security-\($0)" }
            let backups = """
                notset ok overdue backing claude claude-run claude-click wait narrow narrowest dest-facts
                dest-facts-narrowest delete-enabled delete-confirm delete-confirm-narrowest delete-busy
                delete-results delete-disabled bars
                """.split(whereSeparator: \.isWhitespace).map { "content-backups-\($0)" }
            let system = """
                sleep startup startup-flow startup-fail brew energy energy-result narrow bars
                """.split(whereSeparator: \.isWhitespace).map { "content-system-\($0)" }
            let history = """
                disk battery cycles swap disk-quarter disk-year disk-all tooltip table narrow states since
                since-states since-narrow bars
                """.split(whereSeparator: \.isWhitespace).map { "content-history-\($0)" }
            let cardRoles = """
                secFirewallOff secFirewallOff secFirewallOff
                secAllOn secAllOn
                secEnabling
                secTimeout secCancelled
                secOffStates
                secUnknown secCollecting secCollecting
                secUpdates secChecking secCheckFailed
                secCrashes secCrashes
                secCrashActions secCrashFailed secCrashWorking
                secCrashActions
                secFirewallOff
                secMixed secMixed
                secMixed secMixed
                secAllOn secFirewallOff secEnabling secOffStates secUpdates secCrashes secCollecting secRefreshing
                bkNotSet bkNotSet
                bkOk bkOkNoFDA
                bkOverdue7 bkOverdue30 bkOverdue7Mounted
                bkBacking bkStopping bkPreparing bkFindingChanges bkStartFailed bkStarting
                bkClaudeStale bkClaudeNone bkClaudeMissing bkClaudeUnreadable
                bkClaudeFailedFresh bkClaudeFailedStale bkClaudeRunning bkClaudeInterrupted bkClaudeNoJob
                bkClickStarting bkClickNoDisk bkClickAlreadyRunning bkClickNoResponse bkClickLaunchFailed
                bkWait
                bkOk bkOverdue7
                bkOk
                bkNetwork bkUnknownKind
                bkNetwork
                bkOk bkNotSet bkDeleteOne
                bkDeleteConfirm
                bkDeleteConfirm
                bkDeleteBusy
                bkDeleteSuccess bkDeletePartial bkDeleteFailure bkDeletePermission
                bkBacking bkUnread
                bkNotSet bkOk bkOverdue7 bkOverdue30 bkBacking bkClaudeStale bkClaudeMissing bkWait bkClaudeFailedFresh bkClaudeRunning
                sysDefault sysNone sysWait
                sysDefault sysChecked
                sysChecked sysDeleting sysRemoved
                sysFailError sysFailCancelled sysFailTimedOut
                sysDefault sysBrewUpdating sysBrewOK sysBrewNone sysBrewCheckFailed sysBrewUpgradeFailed sysBrewStopped
                sysDefault sysDefault sysDefault
                sysEnergyApplied sysEnergyCancelled sysEnergyTimedOut sysEnergyError
                sysDefault sysChecked
                sysDefault sysBarNoneOutdated sysBarUpdating sysBarStale sysBarApplyFailed sysBarClear
                historyAll
                historyAll
                historyAll
                historyAll
                historyAll
                historyAll
                historyAll
                historyAll historyAll historyAll
                historyAll historyAll
                historyAll historyAll
                history122 historyTwoDays historyOneDay historyNoDays historyRestarted historyUnreadable historyReading historyNoBattery
                historyAll
                historyGap historyShortSwap historyAll
                historyGap
                historyAll historyOneDay historyNoDays historyUnreadable historyReading
                """.split(separator: "\n").map { $0.split(separator: " ").map(String.init) }
            let kinds: [Pages.Kind] = [
                .securityFirewallOff,
                .securityAllOn,
                .securityEnabling,
                .securityBanners,
                .securityOffStates,
                .securityUnknown,
                .securityUpdates,
                .securityCrashes,
                .securityCrashActions,
                .securityCrashActionsNarrow,
                .securityNarrow,
                .securityMixed,
                .securityNarrowest,
                .securityBars,
                .backupsNotset,
                .backupsOk,
                .backupsOverdue,
                .backupsBacking,
                .backupsClaude,
                .backupsClaudeRun,
                .backupsClaudeClick,
                .backupsWait,
                .backupsNarrow,
                .backupsNarrowest,
                .backupsDestFacts,
                .backupsDestFactsNarrowest,
                .backupsDeleteEnabled,
                .backupsDeleteConfirm(narrow: false),
                .backupsDeleteConfirm(narrow: true),
                .backupsDeleteBusy,
                .backupsDeleteResults,
                .backupsDeleteDisabled,
                .backupsBars,
                .systemSleep,
                .systemStartup,
                .systemStartupFlow,
                .systemStartupFail,
                .systemBrew,
                .systemEnergy,
                .systemEnergyResult,
                .systemNarrow,
                .systemBars,
                .historyChart(metric: .disk, range: .month, narrow: false),
                .historyChart(metric: .battery, range: .month, narrow: false),
                .historyChart(metric: .cycles, range: .month, narrow: false),
                .historyChart(metric: .swap, range: .month, narrow: false),
                .historyChart(metric: .disk, range: .quarter, narrow: false),
                .historyChart(metric: .disk, range: .year, narrow: false),
                .historyChart(metric: .disk, range: .all, narrow: false),
                .historyTooltip,
                .historyTable,
                .historyNarrow,
                .historyStates,
                .historyChart(metric: .swap, range: .quarter, narrow: false),
                .historySinceStates,
                .historyChart(metric: .battery, range: .month, narrow: true),
                .historyBars,
            ]
            let bases = security + backups + system + history
            let counts: [Int] = [security.count, backups.count, system.count, history.count]
            #expect(counts == [14, 19, 9, 15])
            let widths: [Int: CGFloat] = [9: 904, 10: 904, 12: 844, 13: 1150, 22: 904, 23: 844,
                                          25: 844, 28: 844, 32: 1150, 40: 904, 41: 1150, 51: 844, 55: 844, 56: 1150]
            let routers = [34: 2, 35: 3, 36: 3, 38: 3, 39: 4, 40: 1]
            let homeReads: Set = [7, 8, 9, 13, 35]
            let sampleReads: Set = [17, 31, 32]
            let pins: [Int: [Pages.Pin]] = [49: [.diskMonth, .cyclesMonth, .swapMonthTop], 54: [.swapQuarter]]
            var allNames: [String] = []
            for mode in ["dark", "light"] {
                let expectedNames = bases.map { "\($0)-\(mode)" }
                let selected = orderFilters.filter { $0.hasSuffix("-\(mode)") }
                for reverse in [false, true] {
                    let entries = Pages.inventory(reversed: reverse)
                    let names = entries.map { $0.name(in: mode) }
                    #expect(names == (reverse ? Array(expectedNames.reversed()) : expectedNames))
                    #expect(names.filter { SnapshotEnv.selects($0, patterns: orderFilters) }
                            == (reverse ? Array(selected.reversed()) : selected))
                    let indices = reverse ? Array(bases.indices.reversed()) : Array(bases.indices)
                    for (entry, index) in zip(entries, indices) {
                        #expect(entry.captureWidth == (widths[index] ?? 1094))
                        #expect(entry.kind == kinds[index])
                        #expect(entry.displayLanguage == .en)
                        #expect(entry.cardRoles.map(\.rawValue) == cardRoles[index])
                        var seen: Set<String> = []
                        #expect(entry.roles.map(\.rawValue) == cardRoles[index].filter { seen.insert($0).inserted })
                        #expect(entry.routerCount == (routers[index] ?? ((42..<56).contains(index) ? 1 : 0)))
                        #expect(entry.needsHome == homeReads.contains(index))
                        #expect(entry.needsSample == sampleReads.contains(index))
                        #expect(entry.pins == (pins[index] ?? []))
                    }
                    if !reverse { allNames += names }
                }
            }
            #expect(allNames.count == 114 && Set(allNames).count == 114)
        }

        @Test func validationRejectsMissingOrInvalidInputs() throws {
            enum ReadFailure: Error { case sentinel }
            let sampleFile = "tmutil-status/tmutil-status-backing-synthetic.txt"
            let original = try String(contentsOf: fixturesRoot.appendingPathComponent(sampleFile), encoding: .utf8)
            let valid = try Pages.loadSample { url in
                #expect(url == fixturesRoot.appendingPathComponent(sampleFile))
                return original
            }
            checkSample(valid)
            let read = #expect(throws: Pages.SampleReadError.self) {
                _ = try Pages.loadSample { _ in throw ReadFailure.sentinel }
            }
            #expect(read?.underlying as? ReadFailure == .sentinel)
            #expect(read?.description == "could not read \(sampleFile): sentinel")

            func fails(_ reason: String, _ check: () throws -> Void) {
                let error = #expect(throws: WindowCaptureError.self) { try check() }
                #expect(error?.description == reason)
            }
            let noRunning = original.replacingOccurrences(of: "<key>Running</key><integer>1</integer>", with: "")
            let wrongProgress = original.replacingOccurrences(of: "0.140625", with: "0.25")
            #expect(noRunning != original && wrongProgress != original)
            #expect(TimeMachineStatus.parse(text: wrongProgress)?.percent == 0.25)
            for value in ["malformed", noRunning, wrongProgress] {
                fails(invalidSampleCause) { _ = try Pages.loadSample { _ in value } }
            }
            let network = try Pages.requireDestination(VisualFixture.edgeTMDestination(.network), role: .bkNetwork)
            let unknown = try Pages.requireDestination(VisualFixture.edgeTMDestination(.unknownKind), role: .bkUnknownKind)
            #expect(network.kind == "Network" && network.quotaBytes == 500_000_000_000)
            #expect(unknown.kind == nil && unknown.quotaBytes == nil)
            for role: Pages.Role in [.bkNetwork, .bkUnknownKind] {
                fails("\(role.rawValue): missing destination fixture") { _ = try Pages.requireDestination(nil, role: role) }
            }
            for role: Pages.Role in [.historyAll, .historyNoDays] {
                try Pages.validateHistorySource(count: 500, role: role)
                fails("\(role.rawValue): expected 500 source days, got 499") {
                    try Pages.validateHistorySource(count: 499, role: role)
                }
            }
            #expect(try Pages.historyPin(.swapMonthTop, values: [1, 4, 4, 2], role: .historyAll) == 1)
            #expect(try Pages.historyPin(.diskMonth, values: [2], role: .historyAll) == 0)
            #expect(try Pages.historyPin(.swapQuarter, values: [2], role: .historyAll) == 0)
            #expect(try Pages.historyPin(.cyclesMonth, values: Array(repeating: 1, count: 30), role: .historyAll) == 29)
            fails("historyAll: empty diskMonth series") {
                _ = try Pages.historyPin(.diskMonth, values: [], role: .historyAll)
            }
            for index in [-1, 1] {
                fails("historyAll: diskMonth index \(index) outside 1 samples") {
                    _ = try Pages.validatePin(index, count: 1, role: .historyAll, pin: .diskMonth)
                }
            }
        }

        @Test(.enabled(if: pagesCandidateFilter("fixture-selected-*")))
        func unmatchedPagesDoesNoFixtureWork() throws {
            let out = try pagesTempRoot()
            defer { try? FileManager.default.removeItem(at: out) }
            let run = try SnapshotRun(out: out)
            let probe = PagesDispatchProbe()
            let appearance = NSApplication.shared.appearance
            let outer = SnapshotReadiness.current
            try SnapshotReadiness.withState("pages-prior", modeValue: "legacy") {
                try Pages.$observer.withValue(probe) {
                    try SnapshotLifetime.$probe.withValue(probe) {
                        let reference = VisualFixture.referenceDate
                        let controls = try Pages.makeControls(base: probe.base, makeModel: probe.makeModel,
                                                              reference: reference, loadSample: probe.unexpectedLoad)
                        #expect(controls == nil)
                        for theme in ["dark", "light"] {
                            Pages.render(in: run, mode: theme, controls: controls, makeModel: probe.makeModel,
                                         reference: reference, loadSample: probe.unexpectedLoad)
                            try run.finishIfCandidateStopped()
                        }
                    }
                }
                expectPagesPriorTrial()
                #expect(NSApplication.shared.appearance === appearance)
            }
            #expect(NSApplication.shared.appearance === appearance)
            #expect(SnapshotReadiness.current?.state == outer?.state && SnapshotReadiness.current?.mode == outer?.mode)
            #expect(probe.events.isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: out.path) == ["current"])
            #expect(try FileManager.default.contentsOfDirectory(atPath: out.appendingPathComponent("current").path).isEmpty)
        }
    }

    @Test(.enabled(if: pagesCandidateFilter("content-backups-*")))
    @MainActor
    func selectedInvalidPagesSampleStopsRun() throws {
        let out = try pagesTempRoot()
        defer { try? FileManager.default.removeItem(at: out) }
        let run = try SnapshotRun(out: out)
        let probe = PagesDispatchProbe(expected: failureFilters[0])
        let entries = try failureFilters.map { name in
            try #require(Pages.inventory().first { $0.name(in: "dark") == name })
        }
        let appearance = NSApplication.shared.appearance
        let outer = SnapshotReadiness.current
        let originalInputs = PagesInputs()
        try SnapshotReadiness.withState("pages-prior", modeValue: "legacy") {
            expectPagesSetupIssue(state: failureFilters[0], cause: invalidSampleCause) {
                Pages.$observer.withValue(probe) {
                    SnapshotLifetime.$probe.withValue(probe) {
                        for entry in entries {
                            Pages.dispatch(entry, in: run, mode: "dark", controls: nil, makeModel: probe.makeModel,
                                           reference: VisualFixture.referenceDate, loadSample: probe.invalidLoad)
                        }
                    }
                }
            }
            #expect(probe.events == ["prepare \(failureFilters[0])", "load", "cleanup", "restore"])
            #expect(NSApplication.shared.appearance === appearance)
            expectPagesPriorTrial()
            let error = #expect(throws: WindowCaptureError.self) { try run.finishIfCandidateStopped() }
            #expect(error?.description == pagesStopDiagnostic(state: failureFilters[0], cause: invalidSampleCause))
            print("PAGES-INVALID events=\(probe.events) diagnostic=\(error?.description ?? "missing")")
        }
        #expect(NSApplication.shared.appearance === appearance && PagesInputs() == originalInputs)
        #expect(SnapshotReadiness.current?.state == outer?.state && SnapshotReadiness.current?.mode == outer?.mode)
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
    }
}

private func pagesTempRoot() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("moonport-pages-\(UUID().uuidString)")
    guard mkdir(url.path, 0o700) == 0 else {
        throw WindowCaptureError(description: "could not create Pages test root: \(errno)")
    }
    return url
}

private func pagesCandidateFilter(_ filter: String) -> Bool {
    let env = ProcessInfo.processInfo.environment
    return env[SnapshotReadiness.environmentKey] == "candidate" && env["MACDASH_SNAPSHOTS_ONLY"] == filter
}

private func pagesStopDiagnostic(state: String, cause: String) -> String {
    "snapshot run stopped at \(state): \(cause); rendered.tsv not written"
}

@MainActor
private func expectPagesSetupIssue(state: String, cause: String, _ operation: () -> Void) {
    let consumed = Mutex(false)
    withKnownIssue("The selected Pages fixture records its deliberate setup failure") {
        operation()
    } matching: { issue in
        guard case .unconditional = issue.kind, issue.comments.count == 1,
              issue.comments.first?.rawValue == "\(state): snapshot failed, run stopped: \(cause)"
        else { return false }
        return consumed.withLock { matched in
            guard !matched else { return false }
            matched = true
            return true
        }
    }
    #expect(consumed.withLock { $0 })
}

@MainActor
private func expectPagesPriorTrial() {
    #expect(SnapshotReadiness.current?.state == "pages-prior" && SnapshotReadiness.current?.mode == .legacy)
}

private func checkSample(_ sample: TMBackupProgress) {
    #expect(sample.running && !sample.stopping && sample.phase == "Copying")
    #expect(sample.percent == 0.140625 && sample.bytesDone == 1_800_000_000 && sample.bytesTotal == 12_800_000_000)
    #expect(sample.secondsRemaining == 600 && sample.destinationMountPoint == "/Volumes/Backup")
}

@MainActor
private final class PagesDispatchProbe: Pages.Observer, SnapshotLifetime.Probe {
    let reversesOrder = false
    let expected: String?
    private(set) var events: [String] = []

    init(expected: String? = nil) { self.expected = expected }

    func willPrepare(_ name: String, cleanup: SnapshotFixtureCleanup) throws {
        events.append("prepare \(name)")
        guard name == expected else { throw WindowCaptureError(description: "unexpected Pages preparation: \(name)") }
        cleanup.register { self.events.append("cleanup") }
    }

    func willReadHome() { events.append("home") }
    func willLoadSample() { events.append("load") }
    func willSeed(_ role: Pages.Role) { events.append("seed \(role)") }
    func willProject(_ role: Pages.Role, pin: Pages.Pin) { events.append("project \(role) \(pin)") }
    func willMakeRouter() { events.append("router") }
    func didPrepare(_ fixture: Pages.Fixture) throws { events.append("complete") }
    func didBuild(_ fixture: Pages.Fixture) { events.append("build") }
    func didPlace(_ host: NSView, _ window: NSWindow) { events.append("place") }
    func willWrite() { events.append("write") }
    func willRestore() { events.append("restore") }

    func base() -> AppModel { preconditionFailure("unexpected Pages base access") }
    func makeModel() -> AppModel { preconditionFailure("unexpected Pages model construction") }
    func unexpectedLoad() throws -> TMBackupProgress {
        throw WindowCaptureError(description: "unexpected Pages sample load")
    }
    func invalidLoad() throws -> TMBackupProgress { try Pages.loadSample { _ in "malformed" } }
}
