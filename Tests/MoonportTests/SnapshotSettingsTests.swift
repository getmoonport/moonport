import AppKit
import Darwin
import SwiftUI
import Synchronization
import Testing
@testable import Moonport

private let modes = ["dark", "light"]
private let tailNames = [
    "content-spinner-roles", "content-backdrop-window", "content-settings-general",
    "content-settings-general-relaunch", "content-settings-monitoring", "content-settings-monitoring-denied",
    "content-settings-backup", "content-settings-backup-missing", "content-settings-backup-permission",
    "content-settings-iphone", "content-settings-iphone-movefailed", "content-settings-about",
    "content-settings-about-oldapp"
]
private let failureFilters = ["content-settings-monitoring-denied-dark", "content-settings-about-dark"]
private let orderFilters = [
    "content-spinner-roles-dark", "content-settings-general-dark", "content-settings-general-relaunch-dark",
    "content-settings-monitoring-dark", "content-settings-monitoring-denied-dark", "content-settings-backup-dark",
    "content-settings-backup-missing-dark", "content-settings-backup-permission-dark",
    "content-backdrop-window-light", "content-settings-general-light", "content-settings-monitoring-denied-light",
    "content-settings-iphone-light", "content-settings-iphone-movefailed-light", "content-settings-about-light",
    "content-settings-about-oldapp-light"
]
private let injectedFailure = "injected Settings setup failure"
private let priorTrial = "settings-outer-trial"
private var live: Bool { ProcessInfo.processInfo.environment["MACDASH_LIVE"] == "1" }
private var candidate: Bool { ProcessInfo.processInfo.environment[SnapshotReadiness.environmentKey] == "candidate" }
private var offline: Bool { !live && candidate && SnapshotEnv.outDir == nil }
private var offlineInventory: Bool { offline && SnapshotEnv.onlyPatterns == ["fixture-selected-*"] }
private typealias Inputs = SnapshotContentInputs
private typealias Tail = SnapshotSettings

extension SerialTests {
    @Suite @MainActor
    struct SnapshotSettingsTests {
        @Test(.enabled(if: offlineInventory))
        func inventoryAndInputs() throws {
            let output = try disposableOutput()
            defer { try? FileManager.default.removeItem(at: output) }
            let inputs = try Inputs(output: output)
            defer { inputs.finish() }
            let seedProbe = SeedProbe()
            let evidence = SnapshotSettingsEvidence.install(.inventory)
            defer { evidence.close() }
            for mode in modes {
                var rows: [SnapshotSettingsEvidence.Row] = []
                let names = tailNames.map { "\($0)-\(mode)" }
                let entries = Tail.inventory(reversed: false)
                #expect(entries.map { $0.name(in: mode) } == names)
                #expect(Tail.inventory(reversed: true).map { $0.name(in: mode) } == Array(names.reversed()))
                #expect(entries.map(\.width) == [460, 1000] + Array(repeating: 680, count: 11))
                for reverse in [false, true] {
                    let actual = Tail.inventory(reversed: reverse).map { $0.name(in: mode) }
                        .filter { SnapshotEnv.selects($0, patterns: orderFilters) }
                    let expected = orderFilters.filter { $0.hasSuffix("-\(mode)") }
                    #expect(actual == (reverse ? Array(expected.reversed()) : expected))
                }
                var reports: Set<URL> = []
                var phones: Set<URL> = []
                var retainedPanes: [Tail.Pane] = []
                for (entry, name) in zip(entries, names) {
                    try inputs.enter(name)
                    defer { inputs.leave() }
                    let cleanup = SnapshotFixtureCleanup()
                    defer { cleanup.restore() }
                    if entry.section == nil {
                        let prior = seedProbe.seeds
                        #expect(name == names[0] || name == names[1])
                        #expect(seedProbe.seeds == prior)
                    } else {
                        let pane = try Inputs.$observer.withValue(seedProbe) {
                            try Tail.preparePane(entry, output: output, cleanup: cleanup, makeModel: inputs.makeModel)
                        }
                        try checkPane(pane, state: name, output: output)
                        #expect(reports.insert(pane.model.reportURL).inserted)
                        #expect(phones.insert(pane.phone.namespace).inserted)
                        retainedPanes.append(pane)
                    }
                    rows.append(evidence.row(name: entry.name(in: mode), width: entry.width, pane: entry.section == nil ? nil : retainedPanes.last))
                }
                evidence.checkInventory(rows, names: names)
                #expect(Set(retainedPanes.map { ObjectIdentifier($0.model) }).count == 11)
                #expect(Set(retainedPanes.map { ObjectIdentifier($0.phone.model) }).count == 11)
                #expect(retainedPanes.filter { $0.phone.model.devices.isEmpty }.count == 9)
                #expect(retainedPanes.filter { !$0.phone.model.devices.isEmpty }.count == 2)
                #expect(reports.count == 11 && phones.count == 11)
                let normal = retainedPanes[0]
                #expect(!matchesPane(normal, index: 3))
                #expect(!matchesPane(retainedPanes[6], index: 7))
                let swappedPhone = matchesPane(retainedPanes[7], index: 10)
                #expect(!swappedPhone)
            }
            #expect(seedProbe.seeds == 22)
        }

        @Test(.enabled(if: offlineInventory))
        func scopeRoundTrips() throws {
            let output = try disposableOutput()
            defer { try? FileManager.default.removeItem(at: output) }
            let migration = Inputs.migrationKeys
            let (suite, name) = makeIsolatedDefaults()
            defer { removeIsolatedDefaults(suite, name) }
            suite.set(3, forKey: migration[0])
            suite.set(168, forKey: migration[2])
            suite.set("old limit", forKey: migration[3])
            let coldBefore = suite.persistentDomain(forName: name)! as NSDictionary
            let cold = Inputs.RawDefaults(migration, application: name as CFString)
            let migrated = AppSettings(defaults: suite)
            #expect(migrated.fastIntervalSeconds == 2 && migrated.backupStaleDays == 7)
            #expect(suite.object(forKey: migration[2]) == nil && suite.object(forKey: migration[3]) == nil)
            cold.restore()
            #expect(suite.persistentDomain(forName: name)! as NSDictionary == coldBefore)
            #expect(SnapshotSettingsEvidence.rawEqual(suite.persistentDomain(forName: name)! as NSDictionary, coldBefore))
            SnapshotSettingsEvidence.checkRawControls()

            let outer = Scope()
            let cleanup = SnapshotFixtureCleanup()
            defer {
                cleanup.restore()
                #expect(Scope() == outer)
            }
            saveOuterScope(cleanup)
            let settings = AppSettings.shared
            let defaults = UserDefaults.standard
            let volatile = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
            let unrelated = "snapshot-settings-unrelated"
            var arguments = volatile
            arguments[AppSettings.fastIntervalKey] = 10
            defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
            defaults.set("keep", forKey: unrelated)
            let overrides: [NotificationAuthorization?] = [nil, .authorized, .denied, nil, .authorized, .denied]
            for (index, override) in overrides.enumerated() {
                var calls = 0
                let sentinel = index.isMultiple(of: 2)
                settings.onAssessmentSettingsChange = nil
                let holder = IgnoredWakeHolder(owner: "caffeinate", requester: "Terminal", since: nil)
                settings.ignoredWakeHolderEntries = [holder]
                settings.backupStaleDays = 7
                settings.lowSpacePercent = 10
                settings.appearance = .dark
                settings.orbsEnabled = false
                settings.snapshotMinutes = 420
                #expect(settings.ignoredWakeHolderEntries == [holder] && settings.backupStaleDays == 7)
                #expect(settings.lowSpacePercent == 10 && settings.appearance == .dark)
                #expect(!settings.orbsEnabled && settings.snapshotMinutes == 420)
                settings.claudeLogPath = output.appendingPathComponent("unused.log").path
                settings.batteryShowsRawMac = true
                settings.rimProfile = .wide
                settings.iphoneWifi = false
                settings.iphoneAutoRead = false
                settings.keepImportedArchives = false
                settings.iphoneKeepRequestedOnPhone = true
                settings.batteryShowsRawIPhone = true
                settings.notifyEnabled = []
                settings.fastIntervalSeconds = 5
                if sentinel { settings.onAssessmentSettingsChange = { _ in calls += 1 } }
                L10nStore.shared.choice = .ru
                L10nStore.shared.language = .en
                VisualFixture.forced = index < 3
                NotificationCenterClient.fixtureStatus = override
                defaults.set("malformed", forKey: AppSettings.fastIntervalKey)
                defaults.removeObject(forKey: AppSettings.snapshotMinutesKey)
                defaults.set("malformed legacy hours", forKey: AppSettings.legacyBackupStaleHoursKey)
                defaults.set(17, forKey: AppSettings.legacyProcessLimitKey)
                defaults.set("malformed category", forKey: NotifyCategory.allCases[0].defaultsKey)
                let before = Scope()
                let inputs = try Inputs(output: output)
                defer { inputs.finish() }
                try SnapshotSettingsEvidence.checkPartialEntry(inputs, state: failureFilters[0])
                #expect(calls == 0 && Scope() == before)
                func picked() throws {
                    try inputs.enter(failureFilters[0])
                    defer { inputs.leave() }
                    let local = SnapshotFixtureCleanup()
                    defer { local.restore() }
                    _ = try Tail.preparePane(.monitoringDenied, output: output, cleanup: local, makeModel: inputs.makeModel)
                    #expect(NotificationCenterClient.fixtureStatusOverride == .denied)
                    if index.isMultiple(of: 2) { throw WindowCaptureError(description: injectedFailure) }
                }
                do {
                    try picked()
                    #expect(!index.isMultiple(of: 2))
                } catch let error as WindowCaptureError {
                    #expect(index.isMultiple(of: 2) && error.description == injectedFailure)
                }
                #expect(calls == 0)
                #expect(Scope() == before)
                #expect(defaults.string(forKey: unrelated) == "keep")
                #expect(defaults.integer(forKey: AppSettings.fastIntervalKey) == 10)
                defaults.set(180, forKey: AppSettings.snapshotMinutesKey)
                #expect(Scope() != before)
                defaults.removeObject(forKey: AppSettings.snapshotMinutesKey)
                L10nStore.shared.language = .ru
                #expect(Scope() != before)
                L10nStore.shared.language = before.language
                if override == nil {
                    NotificationCenterClient.fixtureStatus = .authorized
                    #expect(Scope() != before)
                    NotificationCenterClient.fixtureStatus = nil
                }
                settings.onAssessmentSettingsChange?(settings.assessmentSettings)
                #expect(calls == (sentinel ? 1 : 0))
            }
            for readiness in [nil, "legacy"] as [String?] {
                let before = Scope()
                let controls = try Inputs(output: output, readiness: readiness)
                #expect(VisualFixture.forced && L10nStore.shared.choice == .en)
                controls.seedControlIfNeeded()
                #expect(controls.controlBase === controls.controlBase)
                #expect(controls.controlBase.claudeBackup == referenceBackup)
                controls.finish()
                #expect(Scope() == before)
            }
            try FileManager.default.removeItem(at: AppInfo.supportFolderURL)
            for prior: Any? in [nil, 42] {
                arguments["AppleShowScrollBars"] = prior
                defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
                let restore = Inputs.saveScroller()
                SnapshotEnv.pinOverlayScrollers()
                var during = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
                during["snapshot-argument"] = "later"
                defaults.setVolatileDomain(during, forName: UserDefaults.argumentDomain)
                restore()
                let after = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
                #expect(after["AppleShowScrollBars"] as? Int == prior as? Int)
                var expected = arguments
                expected["snapshot-argument"] = "later"
                #expect(SnapshotSettingsEvidence.rawEqual(after as NSDictionary, expected as NSDictionary))
                if prior == nil { #expect(after["AppleShowScrollBars"] == nil) }
                #expect(after["snapshot-argument"] as? String == "later")
            }
            try checkGuards(output)
        }

        @Test(.enabled(if: offlineInventory))
        func selectionAndProcessIdentity() throws {
            let output = try disposableOutput()
            defer { try? FileManager.default.removeItem(at: output) }
            let before = Scope()
            let run = try SnapshotRun(out: output)
            let inputs = try Inputs(output: output)
            run.contentInputs = inputs
            defer { inputs.finish() }
            let probe = TailProbe()
            var unwanted = 0
            try Inputs.$observer.withValue(probe) {
                try Tail.$observer.withValue(probe) {
                    for mode in modes {
                        SnapshotProcessCards.render(in: run, mode: mode, control: {
                            unwanted += 1
                            preconditionFailure("unselected process control")
                        }, makeModel: {
                            unwanted += 1
                            return inputs.makeModel()
                        })
                        try Tail.render(in: run, mode: mode, base: {
                            unwanted += 1
                            preconditionFailure("unselected Settings control")
                        }, makeModel: {
                            unwanted += 1
                            return inputs.makeModel()
                        }, spinner: {
                            let _ = { unwanted += 1 }()
                            Color.clear
                        }, backdrop: {
                            let _ = { unwanted += 1 }()
                            Color.clear
                        })
                    }
                }
            }
            #expect(unwanted == 0 && probe.events.isEmpty && probe.phones == 0 && probe.seeds == 0)
            #expect(Scope() == before)
            try checkProcessIdentity(inputs)

            // Both controls keep the two backup variants and the two phone preps on a miss.
            for readiness in [nil, "legacy"] as [String?] {
                let controls = try Inputs(output: output, readiness: readiness)
                defer { controls.finish() }
                run.contentInputs = controls
                let controlProbe = TailProbe()
                var sequence: [String] = []
                let base = AppModel(dataDirectory: output.appendingPathComponent("control"))
                base.applyVisualFixture()
                weak var missing: AppModel?
                try Tail.$observer.withValue(controlProbe) {
                    try Tail.render(in: run, mode: "dark", base: {
                        sequence.append("base")
                        return base
                    }, makeModel: {
                        if sequence.isEmpty { sequence.append("variant") }
                        else {
                            #expect(missing?.claudeBackup == nil && missing != nil)
                            sequence.append("variant")
                        }
                        let model = AppModel(dataDirectory: output.appendingPathComponent("variant-\(sequence.count)"))
                        model.applyVisualFixture()
                        missing = model
                        return model
                    }, spinner: { Color.clear }, backdrop: { Color.clear })
                    #expect(controlProbe.events.isEmpty && controlProbe.phones == 2 && controlProbe.populated == 2)
                    #expect(sequence == ["variant", "variant"] + Array(repeating: "base", count: 9))
                    let first = Tail.controlPhone(in: run)
                    let second = Tail.controlPhone(in: run)
                    #expect(first.model === second.model && first.model.devices.isEmpty)
                    #expect(controlProbe.phones == 3 && controlProbe.populated == 2)
                }
            }
            #expect(Scope() == before)
        }

        @Test(.enabled(if: offline && SnapshotEnv.onlyPatterns == failureFilters))
        func selectedSettingsPreparationStopsRun() throws {
            let output = try disposableOutput()
            defer { try? FileManager.default.removeItem(at: output) }
            try checkFailure(output: output, throughContent: false)
        }

        @Test(.enabled(if: live && candidate && SnapshotEnv.outDir != nil && SnapshotEnv.onlyPatterns == failureFilters))
        func liveCanarySnapshotSettingsFailure() throws {
            let output = try #require(SnapshotEnv.outDir)
            try validate(output)
            try checkFailure(output: output, throughContent: true)
        }

        @Test(.enabled(if: live && candidate && SnapshotEnv.outDir != nil && SnapshotEnv.onlyPatterns == orderFilters))
        func liveCanarySnapshotSettingsOrder() throws {
            let output = try #require(SnapshotEnv.outDir)
            try validate(output)
            let outer = Scope()
            let probe = TailProbe(output: output, reverses: true)
            let evidence = SnapshotSettingsEvidence.install(.order)
            defer { evidence.close() }
            try withPriorAppearance {
                try withProbes(probe) {
                    try SerialTests.SnapshotTests().contentStates()
                }
                #expect(Scope() == outer)
            }
            let reversed = Array(orderFilters.prefix(8).reversed()) + Array(orderFilters.suffix(7).reversed())
            #expect(probe.states == reversed && probe.seeds == 13 && probe.phones == 13 && probe.populated == 2)
            #expect(probe.reportPaths.count == 13 && probe.phonePaths.count == 13)
            #expect(probe.events == reversed.flatMap { state in
                ["enter", "prepare", "complete", "build", "place", "write", "cleanup", "restore", "leave"]
                    .map { "\($0) \(state)" }
            })
            #expect(probe.survivors == 0 && Scope() == outer)
            try checkLiveOutputs(output, states: reversed, probe: probe)
            evidence.checkNextTurn(states: reversed)
            #expect(probe.events.count == reversed.count * 9 && probe.survivors == 0 && Scope() == outer)
        }
    }
}

@MainActor
private func validate(_ output: URL) throws {
    let account = try #require(getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) })
    try Inputs.validateProcess(home: NSHomeDirectory(), account: account, output: output)
}

@MainActor
private func disposableOutput() throws -> URL {
    let fixed = try #require(ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"])
    let output = URL(fileURLWithPath: fixed, isDirectory: true).deletingLastPathComponent()
        .appendingPathComponent("tmp", isDirectory: true).appendingPathComponent("settings-test-\(UUID().uuidString)")
    try validate(output)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
    return output
}

@MainActor
private func checkGuards(_ output: URL) throws {
    let home = NSHomeDirectory()
    let fmHome = FileManager.default.homeDirectoryForCurrentUser
    let account = try #require(getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) })
    let env = ProcessInfo.processInfo.environment
    let support = [AppInfo.supportFolderURL, AppInfo.legacySupportFolderURL]
    func check(fixed: [String: String] = ProcessInfo.processInfo.environment, args: [String] = [],
               paths: [URL], observedHome: URL) throws {
        try Inputs.validateProcess(home: home, account: account, output: output, fileManagerHome: observedHome,
                                   support: paths, environment: fixed, arguments: args)
    }
    try check(paths: support, observedHome: fmHome)
    #expect(throws: WindowCaptureError.self) {
        try check(paths: support, observedHome: output)
    }
    #expect(throws: WindowCaptureError.self) {
        try check(paths: [output.appendingPathComponent("support")] + support, observedHome: fmHome)
    }
    for key in ["MACDASH_FIXTURE_IPHONE", "MACDASH_FIXTURE_REQUEST", "MACDASH_FIXTURE_IPSW"] {
        var hostile = env
        hostile[key] = ""
        #expect(throws: WindowCaptureError.self) { try check(fixed: hostile, paths: support, observedHome: fmHome) }
    }
    #expect(throws: WindowCaptureError.self) {
        try check(args: ["test", "-fixtureBackup"], paths: support, observedHome: fmHome)
    }
    let absent = output.appendingPathComponent("absent")
    try Inputs.requireAbsent(absent, context: "probe")
    let link = output.appendingPathComponent("dangling")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: absent)
    #expect(throws: WindowCaptureError.self) { try Inputs.requireAbsent(link, context: "probe") }
    #expect(throws: WindowCaptureError.self) { try Inputs.requireAbsent(output, context: "probe") }
}

@MainActor
private func rawValues(_ keys: [String]) -> NSDictionary {
    var result: [String: Any] = [:]
    for key in keys {
        result[key] = CFPreferencesCopyValue(key as CFString, kCFPreferencesCurrentApplication,
                                             kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }
    return result as NSDictionary
}

@MainActor
private struct Scope: Equatable {
    let raw = rawValues(Inputs.commonKeys + Inputs.settingsKeys + ["snapshot-settings-unrelated"])
    let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain) as NSDictionary
    let choice = L10nStore.shared.choice
    let language = L10nStore.shared.language
    let forced = VisualFixture.forced
    let authorization = NotificationCenterClient.fixtureStatusOverride
    let effectiveAuthorization = NotificationCenterClient.fixtureStatus
    let hasCallback = AppSettings.shared.onAssessmentSettingsChange != nil
    let assessment = AppSettings.shared.assessmentSettings
    let fast = AppSettings.shared.fastIntervalSeconds
    let appearance = AppSettings.shared.appearance
    let orbs = AppSettings.shared.orbsEnabled
    let snapshot = AppSettings.shared.snapshotMinutes
    let notify = AppSettings.shared.notifyEnabled
    let rim = AppSettings.shared.rimProfile
    let wifi = AppSettings.shared.iphoneWifi
    let auto = AppSettings.shared.iphoneAutoRead
    let archives = AppSettings.shared.keepImportedArchives
    let requested = AppSettings.shared.iphoneKeepRequestedOnPhone
    let rawPhone = AppSettings.shared.batteryShowsRawIPhone

    nonisolated static func == (lhs: Scope, rhs: Scope) -> Bool {
        MainActor.assumeIsolated {
            lhs.raw == rhs.raw && lhs.arguments == rhs.arguments && lhs.choice == rhs.choice
                && SnapshotSettingsEvidence.rawEqual(lhs.raw, rhs.raw)
                && SnapshotSettingsEvidence.rawEqual(lhs.arguments, rhs.arguments)
                && lhs.language == rhs.language && lhs.forced == rhs.forced && lhs.authorization == rhs.authorization
                && lhs.effectiveAuthorization == rhs.effectiveAuthorization && lhs.hasCallback == rhs.hasCallback
                && lhs.assessment == rhs.assessment && lhs.fast == rhs.fast && lhs.appearance == rhs.appearance
                && lhs.orbs == rhs.orbs && lhs.snapshot == rhs.snapshot && lhs.notify == rhs.notify
                && lhs.rim == rhs.rim && lhs.wifi == rhs.wifi && lhs.auto == rhs.auto && lhs.archives == rhs.archives
                && lhs.requested == rhs.requested && lhs.rawPhone == rhs.rawPhone
        }
    }
}

@MainActor
private func saveOuterScope(_ cleanup: SnapshotFixtureCleanup) {
    let saved = Scope()
    let raw = Inputs.RawDefaults(Inputs.commonKeys + Inputs.settingsKeys + ["snapshot-settings-unrelated"])
    let settings = AppSettings.shared
    cleanup.preserveAssessmentCallback(of: settings)
    let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
    cleanup.register {
        settings.onAssessmentSettingsChange = nil
        settings.ignoredWakeHolderEntries = saved.assessment.ignoredWakeHolderEntries
        settings.backupStaleDays = saved.assessment.backupStaleDays
        settings.lowSpacePercent = saved.assessment.lowSpacePercent
        settings.claudeLogPath = saved.assessment.claudeLogPath
        settings.batteryShowsRawMac = saved.assessment.batteryShowsRawMac
        settings.fastIntervalSeconds = saved.fast
        settings.appearance = saved.appearance
        settings.orbsEnabled = saved.orbs
        settings.snapshotMinutes = saved.snapshot
        settings.notifyEnabled = saved.notify
        settings.rimProfile = saved.rim
        settings.iphoneWifi = saved.wifi
        settings.iphoneAutoRead = saved.auto
        settings.keepImportedArchives = saved.archives
        settings.iphoneKeepRequestedOnPhone = saved.requested
        settings.batteryShowsRawIPhone = saved.rawPhone
        L10nStore.shared.choice = saved.choice
        L10nStore.shared.language = saved.language
        raw.restore()
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        VisualFixture.forced = saved.forced
        NotificationCenterClient.fixtureStatus = saved.authorization
    }
}

private var referenceBackup: ClaudeBackupStatus {
    .lastSuccess(VisualFixture.referenceDate.addingTimeInterval(-7200))
}

@MainActor
private func matchesPane(_ pane: Tail.Pane, index: Int) -> Bool {
    let sections: [SettingsSection] = [.general, .general, .monitoring, .monitoring, .backup, .backup,
                                      .backup, .iphone, .iphone, .about, .about]
    let launch: AppLanguage = index == 3 ? .ru : .en
    let backup: ClaudeBackupStatus? = index == 7 ? nil : index == 8 ? .unreadable : referenceBackup
    let old = index == 12 ? "/Applications/MacDashboard.app" : nil
    let moveError: IPhoneModel.ArchiveFolderError? = index == 10 ? .couldNotMove(2) : nil
    let devices = index == 9 || index == 10 ? 2 : 0
    return pane.section == sections[index - 2] && pane.launch == launch && pane.model.claudeBackup == backup
        && pane.oldApp?.url.path == old && pane.phone.model.archiveFolderError == moveError
        && pane.phone.model.devices.count == devices && pane.frame == CGSize(width: 680, height: 420)
}

@MainActor
private func checkPane(_ pane: Tail.Pane, state: String, output: URL) throws {
    let name = String(state.prefix(upTo: try #require(state.lastIndex(of: "-"))))
    let index = try #require(tailNames.firstIndex(of: name))
    try #require(index >= 2)
    #expect(matchesPane(pane, index: index))
    let authorization: NotificationAuthorization? = index == 5 ? .denied : nil
    #expect(NotificationCenterClient.fixtureStatusOverride == authorization)
    #expect(NotificationCenterClient.fixtureStatus == (authorization ?? .authorized))
    let settings = pane.model.settings
    #expect(VisualFixture.forced && L10nStore.shared.choice == .en && L10nStore.shared.language == .en)
    #expect(settings.fastIntervalSeconds == 2 && settings.backupStaleDays == 2 && settings.lowSpacePercent == 20)
    #expect(settings.ignoredWakeHolderEntries.isEmpty && settings.claudeLogPath == nil)
    #expect(settings.appearance == .system && settings.orbsEnabled && settings.snapshotMinutes == 180)
    #expect(settings.notifyEnabled == NotifyCategory.allOnByDefault && settings.rimProfile == .medium)
    #expect(!settings.batteryShowsRawMac && !settings.batteryShowsRawIPhone)
    #expect(settings.iphoneWifi && settings.iphoneAutoRead && settings.keepImportedArchives && !settings.iphoneKeepRequestedOnPhone)
    #expect(pane.phone.model.archiveRoot.path == "/Users/fixture/Documents/Moonport/iPhone")
    #expect(pane.phone.oldArchiveRoot.path == "/Users/fixture/Documents/OldApp/iPhone")
    let phoneParent = pane.phone.namespace.deletingLastPathComponent().standardizedFileURL.path
    #expect(phoneParent == output.standardizedFileURL.path)
    #expect(pane.model.reportURL.path.hasPrefix(output.path + "/"))
    #expect(pane.model.lastSampleAt == VisualFixture.referenceDate && !pane.model.isCollectingReport)
    try Inputs.requireAbsent(pane.phone.namespace, context: state)
    try Inputs.requireAbsent(pane.model.reportURL.deletingLastPathComponent().deletingLastPathComponent(), context: state)
    checkPhoneIdle(pane.phone)
}

@MainActor
private func checkPhoneIdle(_ phone: Tail.Phone) {
    #expect(phone.firmware.downloader.calls.isEmpty && phone.firmware.fetch.requests.isEmpty)
    #expect(!phone.model.archiveFolderBusy && phone.firmware.model.download == nil)
    for device in phone.model.devices {
        #expect(!phone.model.isPolling(deviceKey: device.id) && !phone.model.isLiveBatteryRunning(deviceKey: device.id))
    }
}

@MainActor
private final class SeedProbe: Inputs.Observer {
    var seeds = 0
    func didEnter(_ state: String) {}
    func didLeave(_ state: String) {}
    func didSeed(_ model: AppModel) {
        #expect(L10nStore.shared.choice == .en && L10nStore.shared.language == .en)
        #expect(model.claudeBackup == referenceBackup)
        seeds += 1
    }
}

@MainActor
private final class ProcessProbe: SnapshotProcessCards.Observer {
    let reversesOrder = false
    var callbackHits = 0
    var checks = 0
    weak var comparison: AppModel?
    weak var actual: AppModel?
    func willPrepare(_ state: String, control: AppModel, settings: AppSettings, cleanup: SnapshotFixtureCleanup) {
        comparison = control
        settings.onAssessmentSettingsChange = { _ in self.callbackHits += 1 }
        cleanup.register {
            #expect(self.callbackHits == 0)
            settings.onAssessmentSettingsChange?(settings.assessmentSettings)
            #expect(self.callbackHits == 1)
        }
    }
    func didPrepare(_ model: AppModel) {
        #expect(isDistinct(model, from: comparison))
        actual = model
        checks += 1
    }
}

@MainActor
private func isDistinct(_ actual: AppModel, from comparison: AppModel?) -> Bool {
    comparison.map { $0 !== actual } ?? false
}

@MainActor
private func checkProcessIdentity(_ inputs: Inputs) throws {
    let state = "content-processes-cpu-dark"
    let prior = Scope()
    for observed in [false, true] {
        try inputs.enter(state)
        defer { inputs.leave() }
        let settings = AppSettings.shared
        var priorHits = 0
        settings.onAssessmentSettingsChange = { _ in priorHits += 1 }
        let cleanup = SnapshotFixtureCleanup()
        let probe = ProcessProbe()
        var seeds = 0
        var actual: AppModel? = Inputs.prepareProcess(state, observer: observed ? probe : nil, cleanup: cleanup) {
            seeds += 1
            return inputs.makeModel()
        }
        #expect(seeds == (observed ? 2 : 1) && priorHits == 0)
        #expect(probe.checks == (observed ? 1 : 0) && probe.comparison == nil)
        do {
            let model = try #require(actual)
            #expect(!isDistinct(model, from: model) && !isDistinct(model, from: probe.comparison))
        }
        cleanup.restore()
        settings.onAssessmentSettingsChange?(settings.assessmentSettings)
        #expect(priorHits == 1)
        weak let weakModel = actual
        actual = nil
        #expect(weakModel == nil && probe.actual == nil)
    }
    #expect(Scope() == prior)
}

@MainActor
private final class TailProbe: Inputs.Observer, Tail.Observer, SnapshotLifetime.Probe {
    let output: URL?
    let reversesOrder: Bool
    let failing: Bool
    var seeds = 0
    var phones = 0
    var populated = 0
    var events: [String] = []
    var states: [String] = []
    var reportPaths: Set<URL> = []
    var phonePaths: Set<URL> = []
    var offeredAbout = false
    var bytes: [String: Int] = [:]
    var expectedScope: Scope?
    private var state: String?
    private weak var model: AppModel?
    private weak var phone: IPhoneModel?
    private weak var store: IPhoneStore?
    private weak var types: IPhoneLogTypeStore?
    private weak var downloader: StubDownloader?
    private weak var fetch: IPSWStubFetch?
    private weak var host: NSView?
    private weak var window: NSWindow?
    private var path: URL?

    init(output: URL? = nil, reverses: Bool = false, failing: Bool = false) {
        self.output = output
        reversesOrder = reverses
        self.failing = failing
    }

    var survivors: Int {
        [model != nil, phone != nil, store != nil, types != nil, downloader != nil, fetch != nil,
         host != nil, window != nil].filter { $0 }.count
    }

    func expectPriorTrial() {
        #expect(SnapshotReadiness.current?.mode == .legacy && SnapshotReadiness.current?.state == priorTrial)
    }

    func expectSelectedAppearance(_ state: String) {
        #expect(NSApplication.shared.appearance?.name == (state.hasSuffix("-dark") ? .darkAqua : .aqua))
    }

    func didEnter(_ state: String) {
        #expect(self.state == nil && survivors == 0)
        expectPriorTrial()
        expectSelectedAppearance(state)
        #expect(VisualFixture.forced)
        if live {
            let style = NSScroller.preferredScrollerStyle
            let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
            print("SETTINGS-ACTIVE state=\(state) scroller=\(style) short=\(String(describing: short)) build=\(String(describing: build))")
        }
        events.append("enter \(state)")
        self.state = state
    }

    func didSeed(_ model: AppModel) {
        seeds += 1
        #expect(reportPaths.insert(model.reportURL).inserted)
        #expect(model.claudeBackup == referenceBackup && L10nStore.shared.language == .en)
    }

    func didLeave(_ state: String) {
        expectPriorTrial()
        #expect(NSApplication.shared.appearance?.name == .aqua)
        #expect(survivors == 0 && self.state == state)
        if let expectedScope { #expect(Scope() == expectedScope) }
        events.append("leave \(state)")
        states.append(state)
        self.state = nil
    }

    func didMakePhone(_ phone: Tail.Phone, populated: Bool) {
        phones += 1
        if populated { self.populated += 1 }
        #expect(phonePaths.insert(phone.namespace).inserted)
        checkPhoneIdle(phone)
    }

    func willPrepare(_ state: String) {
        expectPriorTrial()
        expectSelectedAppearance(state)
        #expect(self.state == state && survivors == 0)
        events.append("prepare \(state)")
    }

    func didPrepare(_ state: String, pane: Tail.Pane?) throws {
        expectPriorTrial()
        expectSelectedAppearance(state)
        if let pane {
            try checkPane(pane, state: state, output: try #require(output))
            model = pane.model
            phone = pane.phone.model
            store = pane.phone.store
            types = pane.phone.types
            downloader = pane.phone.firmware.downloader
            fetch = pane.phone.firmware.fetch
            path = pane.phone.namespace
        } else {
            #expect(state.contains("spinner") || state.contains("backdrop"))
            path = nil
        }
        SnapshotSettingsEvidence.current?.prepared(state, pane: pane)
        events.append("complete \(state)")
        if failing {
            #expect(state == failureFilters[0] && pane != nil)
            throw WindowCaptureError(description: injectedFailure)
        }
    }

    func willBuild(_ state: String, pane: Tail.Pane?) {
        precondition(!failing, "offline Settings failure must stop before building a view")
        #expect(SnapshotReadiness.current?.mode == .candidate && SnapshotReadiness.current?.state == state)
        expectSelectedAppearance(state)
        #expect(pane?.phone.model === phone && pane?.model === model)
        if let pane, let output {
            do { try checkPane(pane, state: state, output: output) }
            catch { Issue.record("invalid Settings builder inputs: \(error)") }
        }
        SnapshotSettingsEvidence.current?.build(state)
        events.append("build \(state)")
    }

    func didPlace(_ host: NSView, _ window: NSWindow) throws {
        let state = try #require(state)
        #expect(!failing && host.window === window && host.superview === window.contentView)
        #expect(window.backingScaleFactor == 2 && SnapshotReadiness.current?.mode == .candidate)
        expectSelectedAppearance(state)
        self.host = host
        self.window = window
        SnapshotSettingsEvidence.current?.placed(state, host: host, window: window)
        events.append("place \(state)")
    }

    func willWrite() {
        expectPriorTrial()
        guard let state else { Issue.record("unpaired Settings write"); return }
        expectSelectedAppearance(state)
        #expect(!failing)
        if path != nil {
            #expect(model != nil && phone != nil && store != nil && types != nil && downloader != nil && fetch != nil)
            #expect(downloader?.calls == [] && fetch?.requests.isEmpty == true)
        }
        SnapshotSettingsEvidence.current?.write(state)
        events.append("write \(state)")
    }

    func didClean(_ state: String) {
        expectPriorTrial()
        expectSelectedAppearance(state)
        #expect(downloader?.calls.isEmpty != false && fetch?.requests.isEmpty != false)
        for device in phone?.devices ?? [] {
            #expect(phone?.isPolling(deviceKey: device.id) == false && phone?.isLiveBatteryRunning(deviceKey: device.id) == false)
        }
        SnapshotSettingsEvidence.current?.clean(state)
        events.append("cleanup \(state)")
    }

    func willRestore() {
        expectPriorTrial()
        guard let state else { Issue.record("unpaired Settings appearance restore"); return }
        expectSelectedAppearance(state)
        if !state.contains("backdrop") {
            #expect(L10nStore.shared.choice == .en && L10nStore.shared.language == .en)
        }
        #expect(survivors == 0)
        if !failing, let output {
            let file = output.appendingPathComponent("current/\(state).png")
            bytes[state] = (try? Data(contentsOf: file).count) ?? 0
        }
        SnapshotSettingsEvidence.current?.drained(state)
        events.append("restore \(state)")
    }

    func didDispatch(_ entry: Tail.Entry, in run: SnapshotRun, mode: String) {
        guard failing && entry == .monitoringDenied && mode == "dark" else { return }
        offeredAbout = true
        Tail.dispatchPane(.about, in: run, mode: mode, makeModel: {
            preconditionFailure("latched Settings run constructed a later model")
        })
    }
}

@MainActor
private func withProbes(_ probe: TailProbe, _ operation: () throws -> Void) rethrows {
    try Tail.$observer.withValue(probe) {
        try Inputs.$observer.withValue(probe) {
            try SnapshotLifetime.$probe.withValue(probe, operation: operation)
        }
    }
}

@MainActor
private func withPriorAppearance(_ operation: () throws -> Void) throws {
    let previous = NSApplication.shared.appearance
    NSApplication.shared.appearance = NSAppearance(named: .aqua)
    defer { NSApplication.shared.appearance = previous }
    try SnapshotReadiness.withState(priorTrial, modeValue: "legacy", operation)
}

@MainActor
private func checkFailure(output: URL, throughContent: Bool) throws {
    try validate(output)
    let outer = Scope()
    let probe = TailProbe(output: output, failing: true)
    let evidence = SnapshotSettingsEvidence.install(.failure(live: throughContent))
    defer { evidence.close() }
    let state = failureFilters[0]
    let diagnostic = "\(state): snapshot failed, run stopped: \(injectedFailure)"
    let matched = Mutex(false)
    var outcome: Result<Void, Error>?
    try withPriorAppearance {
        let appearance = NSApplication.shared.appearance
        if !throughContent { probe.expectedScope = outer }
        withKnownIssue("The selected Settings state records its deliberate setup failure") {
            outcome = Result {
                try withProbes(probe) {
                    if throughContent {
                        try SerialTests.SnapshotTests().contentStates()
                    } else {
                        let run = try SnapshotRun(out: output)
                        let inputs = try Inputs(output: output)
                        run.contentInputs = inputs
                        defer { inputs.finish() }
                        try Tail.render(in: run, mode: "dark", base: {
                            preconditionFailure("candidate Settings failure used a control")
                        }, makeModel: inputs.makeModel, spinner: { Color.clear }, backdrop: { Color.clear })
                    }
                }
            }
        } matching: { issue in
            guard case .unconditional = issue.kind, issue.comments.count == 1,
                  issue.comments.first?.rawValue == diagnostic else { return false }
            return matched.withLock { seen in
                guard !seen else { return false }
                seen = true
                return true
            }
        }
        #expect(NSApplication.shared.appearance === appearance)
    }
    guard case .failure(let error) = outcome else {
        Issue.record("Settings run did not return its setup failure")
        return
    }
    #expect((error as? WindowCaptureError)?.description ==
            "snapshot run stopped at \(state): \(injectedFailure); rendered.tsv not written")
    #expect(matched.withLock { $0 })
    evidence.checkFailure(state)
    #expect(probe.events == ["enter", "prepare", "complete", "cleanup", "restore", "leave"].map { "\($0) \(state)" })
    #expect(probe.states == [state] && probe.seeds == 1 && probe.phones == 1 && probe.populated == 0)
    #expect(probe.survivors == 0 && probe.offeredAbout && probe.bytes.isEmpty && Scope() == outer)
    #expect(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
    print("SETTINGS-FAILURE state=\(state) events=\(probe.events) cause=\(injectedFailure) survivors=\(probe.survivors)")
}

@MainActor
private func checkLiveOutputs(_ output: URL, states: [String], probe: TailProbe) throws {
    let fm = FileManager.default
    let home = NSHomeDirectory()
    let fixed = try #require(ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"])
    let account = try #require(getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) })
    let overlay = NSScroller.preferredScrollerStyle
    let calendar = Calendar.current
    let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: VisualFixture.referenceDate)
    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    let support = URL(fileURLWithPath: home).appendingPathComponent("Library/Application Support/Moonport")
    let backup = URL(fileURLWithPath: home).appendingPathComponent("Library/Logs/claude-backup.log")
    #expect(AppInfo.supportFolderURL.path == support.path && BackupLog.logURL.path == backup.path)
    #expect(AppInfo.shortVersion == (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"))
    #expect(AppInfo.build == (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""))
    #expect(components.year == 2026 && components.month == 1 && components.day == 15)
    #expect(components.hour == 10 && components.minute == 30)
    #expect(SnapshotEnv.formattingLocaleIsPinned())
    let current = output.appendingPathComponent("current")
    #expect(Set(try fm.contentsOfDirectory(atPath: current.path)) == Set(states.map { "\($0).png" }))
    for state in states {
        let file = current.appendingPathComponent("\(state).png")
        var info = stat()
        try #require(lstat(file.path, &info) == 0)
        #expect(info.st_mode & S_IFMT == S_IFREG && info.st_size > 0)
        #expect(probe.bytes[state].map(Int64.init) == info.st_size)
    }
    for path in probe.phonePaths { try Inputs.requireAbsent(path, context: "Settings cleanup") }
    for path in probe.reportPaths {
        try Inputs.requireAbsent(path.deletingLastPathComponent().deletingLastPathComponent(), context: "Settings cleanup")
    }
    print("SETTINGS-LIVE home=\(home) fixed=\(fixed) fm=\(fm.homeDirectoryForCurrentUser.path) account=\(account) "
          + "support=\(support.path) backup=\(backup.path) overlays=\(overlay) \(SnapshotEnv.localeReport())")
    print("SETTINGS-LIVE calendar=\(calendar.identifier) zone=\(calendar.timeZone.identifier) "
          + "day=\(calendar.startOfDay(for: Date())) reference=\(components) reduceMotion=\(reduceMotion) "
          + "about=\(AppInfo.versionText) modelCount=\(probe.seeds) phoneCount=\(probe.phones) bytes=\(probe.bytes)")
}
