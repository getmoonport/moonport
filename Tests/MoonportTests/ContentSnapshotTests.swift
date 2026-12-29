// Tests/MoonportTests/ContentSnapshotTests.swift
// HARNESS-REDESIGN-RETARGET: offscreen content states (dark + light) rendered from the fixed VisualFixture dataset.
// Runs only through tools/visual/snapshots.sh (MACDASH_SNAPSHOTS set); a plain `swift test` skips it.
// Add one `run.snap` per new visible state (Live constraint "Visual fixture coverage").

import AppKit
import SwiftUI
import Testing
@testable import Moonport


/// The same static stack as the page without its scroll container.
@MainActor
private struct SocPageBodyFixture: View {
    let model: AppModel
    var width: CGFloat = 1150

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SoCCards(model: model, width: width)
            SocCoresCard(model: model, width: width)
            SocSensorsCard(model: model, width: width)
            SocProcessCard(model: model, transport: model.socFixtureTransport)
        }
    }
}

@MainActor
private struct SocR18ContentFixture: View {
    let model: AppModel
    let state: String
    let width: CGFloat

    var body: some View {
        let tier = WidthTier.initial(width: width)
        let router = NavigationRouter()
        let contrast = state == "ic-light" || state == "ic-dark"
        VStack(alignment: .leading, spacing: 16) {
            if ["home-now", "home-tile", "return"].contains(state) {
                HomeNowCard(model: model, router: router, tier: tier, animatesEntrance: false)
                    .padding(.horizontal, 28)
                HomeSectionsGrid(model: model, router: router, tier: tier, animatesEntrance: false)
                    .padding(.horizontal, 28)
            } else {
                CPUPageBar(model: model, narrow: width < 1040, compactWarning: model.socInitialCompactWarning) {}
                SocPageBodyFixture(model: model, width: width).padding(.horizontal, 28)
            }
        }
        .environment(\.ds3ContrastOverride, contrast ? .increased : nil)
        .environment(\.socSolidMaterial, state == "solid")
        .environment(\.socReducedMotion, state == "still")
        .transaction { if state == "still" { $0.animation = nil; $0.disablesAnimations = true } }
    }
}

extension SerialTests {
    @Suite(.enabled(if: SnapshotEnv.outDir != nil, "set MACDASH_SNAPSHOTS: run tools/visual/snapshots.sh"))
    struct SnapshotTests {
        @Test @MainActor func contentStates() throws {
            try #require(ProcessInfo.processInfo.environment[SnapshotReadiness.environmentKey] == "candidate", "snapshot capture requires candidate readiness")
            let outDir: URL
            if let scope = SnapshotFamilyScope.current {
                outDir = try scope.verifiedOutput()
            } else {
                outDir = try #require(SnapshotEnv.outDir)
                try BatteryEnginePaths.verifyControlIfPresent(output: outDir)
            }
            let restoreScroller = SnapshotContentInputs.saveScroller()
            defer { restoreScroller() }
            SnapshotEnv.pinOverlayScrollers()
            try #require(NSScroller.preferredScrollerStyle == .overlay, "scroller pin did not take effect in this process")
            // SNAPSHOT-DRIFT-HUNT: the formatting pins come from snapshots.sh's command line (argument domain). Log the
            // process name (= its defaults domain), the effective AppleLocale (argument domain first) and the value in
            // this process's own app domain (the layer below the pins, where the hostile-host check writes).
            let appDomainLocale = CFPreferencesCopyValue("AppleLocale" as CFString, kCFPreferencesCurrentApplication,
                                                         kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? String
            print("SNAPSHOT-ENV: process=\(ProcessInfo.processInfo.processName) "
                  + "effective AppleLocale=\(UserDefaults.standard.string(forKey: "AppleLocale") ?? "unset") "
                  + "app-domain AppleLocale=\(appDomainLocale ?? "unset")")
            print("SNAPSHOT-ENV: \(SnapshotEnv.localeReport())")
            try #require(SnapshotEnv.formattingLocaleIsPinned(),
                         "formatting pins missing or overridden (run through tools/visual/snapshots.sh): \(SnapshotEnv.localeReport())")
            // D7: never against the real home (AppModel() reads the history file at init).
            let realHome = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? ""
            try #require(!realHome.isEmpty && NSHomeDirectory() != realHome,
                         "run through tools/visual/snapshots.sh (CFFIXED_USER_HOME bench home)")
            let home = NSHomeDirectory()
            try #require(home.range(of: #"^/Users/[^/]+/?$"#, options: .regularExpression) == nil,
                         """
                         bench home \(home) is an account's home folder; \
                         snapshots.sh uses tools/visual/out/snapshot-home
                         """)
            for folder in [AppInfo.legacySupportFolderName, AppInfo.supportFolderName] {
                try #require(!FileManager.default.fileExists(atPath: home + "/Library/Application Support/" + folder),
                             """
                             bench home \(home) already holds \(folder) user data; \
                             refuse (Live constraint: user data is off-limits to tests)
                             """)
            }
            try SnapshotContentInputs.validateProcess(home: home, account: realHome, output: outDir)
            let inputs = try SnapshotContentInputs(output: outDir)
            defer { inputs.finish() }
            let run = try SnapshotRun(out: outDir)
            run.contentInputs = inputs
            try traverse(inputs: inputs, run: run, outDir: outDir) { cleanup in
                try run.finishAfterCleanup(cleanup)
            }
        }

        @MainActor func traverse(inputs: SnapshotContentInputs, run: SnapshotRun, outDir: URL,
                                 finish: (() throws -> Void) throws -> Void) throws {
            try SnapshotFixtureReadiness.$traversal.withValue(SnapshotFamilyScope.current == nil ? nil : inputs.readiness) {
            inputs.seedControlIfNeeded()
            var m: AppModel { inputs.controlBase }
            let iphoneControls = SnapshotIPhone.makeControls()
            // REDESIGN-HOME: the same fixture with one thing changed per Home state (one model per state).
            @MainActor func fixtureHome(_ tweak: (AppModel) -> Void) -> AppModel {
                let h = inputs.makeModel()
                tweak(h)
                return h
            }
            let homeRef = VisualFixture.referenceDate
            let homeControls = SnapshotHome.makeControls(base: { m }, reference: homeRef)
            // SOC-DETAILS Stage 2: SoC page states. One model per state; `applySocFixture` sets the same values the
            // `-fixtureCores`, `-fixtureTemp`, ... launch arguments set in the app (D29).
            typealias SocOptions = VisualFixture.SocFixtureOptions
            @MainActor func socModel(_ options: SocOptions, _ tweak: (AppModel) -> Void = { _ in }) -> AppModel {
                fixtureHome { $0.applySocFixture(options); tweak($0) }
            }
            @MainActor func snapshotBaseModel() -> AppModel { fixtureHome { _ in } }
            // SOC-DETAILS Stage 4: the Home SoC cell and the Sections SoC row. `socHome` sets temperature and thermal
            // state on the reference model (high load = the `-fixtureCPU high` model).
            @MainActor func socHome(_ temp: Int?, _ thermal: ThermalLevel?, high: Bool = false) -> AppModel {
                socModel(SocOptions(cpu: high ? .high : .reference)) { $0.socTempC = temp; $0.applyFixtureThermal(thermal) }
            }
            let socMemoryControls = SnapshotSocMemory.makeControls(base: { m }, makeModel: snapshotBaseModel,
                                                                   makeRow: socHome, reference: homeRef)
            @MainActor func renderSocMemory(_ site: SnapshotSocMemory.Site, _ mode: String) throws {
                SnapshotSocMemory.render(site, in: run, mode: mode, controls: socMemoryControls,
                                         makeModel: snapshotBaseModel, makeRow: socHome, reference: homeRef,
                                         page: { model, width in SocPageBodyFixture(model: model, width: width) },
                                         grid: { rows, columns, narrow in
                    EqualColumnsLayout(columns: columns, spacing: 16) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                            VStack(alignment: .leading, spacing: 6) {
                                HarnessLabel(text: row.label)
                                HomeSectionTile(tile: row.tile(narrow: narrow)) {}
                            }
                        }
                    }
                })
                try run.finishIfCandidateStopped()
            }
            let batteryControls = try SnapshotBattery.makeControls(reference: homeRef)
            defer { batteryControls?.closeOnExit() }
            let pageControls = try SnapshotPages.makeControls(base: { m }, makeModel: snapshotBaseModel, reference: homeRef)

            for mode in ["dark", "light"] {

                SnapshotProcessCards.render(in: run, mode: mode, control: { m }, makeModel: { fixtureHome { _ in } })
                try run.finishIfCandidateStopped()
                try renderSocMemory(.cards, mode)
                try SnapshotSocR18.render(in: run, mode: mode, makeModel: { fixtureHome { _ in } }, homeControl: { m }) { model, state, width in
                    SocR18ContentFixture(model: model, state: state, width: width).frame(width: width)
                }
                try run.finishIfCandidateStopped()
                run.storageStates(mode)
                try run.finishIfCandidateStopped()
                try SnapshotBattery.render(in: run, mode: mode, controls: batteryControls,
                                           reference: homeRef, makeModel: { fixtureHome { _ in } })
                try run.finishIfCandidateStopped()
                SnapshotPages.render(in: run, mode: mode, controls: pageControls,
                                     makeModel: snapshotBaseModel, reference: homeRef)
                try run.finishIfCandidateStopped()
                SnapshotHome.render(in: run, mode: mode, controls: homeControls,
                                    makeModel: snapshotBaseModel, makeRow: socHome, reference: homeRef)
                try run.finishIfCandidateStopped()
                try renderSocMemory(.rows, mode)
                let iphoneArchive: SnapshotIPhoneArchive?
                if SnapshotFamilyScope.current != nil {
                    iphoneArchive = try SnapshotIPhone.render(in: run, mode: mode, controls: iphoneControls, exclusiveOutput: outDir)
                } else {
                    iphoneArchive = try SnapshotIPhone.render(in: run, mode: mode, controls: iphoneControls)
                }
                defer { iphoneArchive?.closeOnExit() }
                try run.finishIfCandidateStopped()
                try SnapshotSettings.render(in: run, mode: mode, base: { m }, makeModel: snapshotBaseModel, spinner: {
                    VStack(alignment: .leading, spacing: 18) {
                        HarnessSection(label: "Spinner: primary 30 (.onSolid 12) · header primary 34 (.onSolidRing 13)") {
                            HStack(spacing: 12) {
                                Button {} label: { Text("Apply 3 changes").dsSwapInPlace(true) { DS3Spinner(role: .onSolid, size: 12) } }
                                    .buttonStyle(DS3ButtonStyle(kind: .primary, height: 30, hPad: 13, fontSize: 12.5))
                                Button {} label: { Text("Refresh report").dsSwapInPlace(true) { DS3Spinner(role: .onSolidRing, size: 13) } }
                                    .buttonStyle(DS3ButtonStyle(kind: .primary, height: 34, hPad: 16))
                            }
                        }
                        HarnessSection(label: "Spinner: secondary 30 (.softRing 12) · secondary 28 (.softRing 13) · card 32 (.track 13 + label)") {
                            HStack(spacing: 12) {
                                Button {} label: { Text("Stop").dsSwapInPlace(true) { DS3Spinner(role: .softRing, size: 12) } }
                                    .buttonStyle(DS3ButtonStyle(kind: .secondary, height: 30, hPad: 13, fontSize: 12.5))
                                Button {} label: { Text("Relaunch now").dsSwapInPlace(true) { DS3Spinner(role: .softRing, size: 13) } }
                                    .buttonStyle(DS3ButtonStyle(kind: .secondary, height: 28, hPad: 13, fontSize: 13))
                                Button {} label: {
                                    Text("Check for stale").dsSwapInPlace(true) {
                                        HStack(spacing: 8) { DS3Spinner(role: .track, size: 13); Text("Checking…") }
                                    }
                                }
                                .buttonStyle(DS3ButtonStyle(kind: .secondary, height: 32, hPad: 14, disabledOpacity: 1))
                            }
                        }
                        HarnessSection(label: "Spinner: wait (.track 14) · info panel (.tinted 14)") {
                            VStack(alignment: .leading, spacing: 10) {
                                SectionWait(text: "Collecting data…")
                                HStack(spacing: 12) {
                                    DS3Spinner(role: .tinted, size: 14)
                                    Text("Updating 3 packages…").font(.system(size: 13.5, weight: .semibold)).foregroundStyle(DS3.accentInk)
                                    Spacer(minLength: 0)
                                }
                                .padding(.vertical, 12).padding(.horizontal, 14)
                                .ds3TintPanel(DS3.accent, from: 0.16, to: 0.06, ring: 0.42, cornerRadius: 20)
                            }
                        }
                        HarnessSection(label: "Spinner rings: .accentRing 14 / 13 · .accentInkRing 14 · .softRing 14 · .mutedRing 20") {
                            HStack(spacing: 16) {
                                DS3Spinner(role: .accentRing, size: 14)
                                DS3Spinner(role: .accentRing, size: 13)
                                DS3Spinner(role: .accentInkRing, size: 14)
                                DS3Spinner(role: .softRing, size: 14)
                                DS3Spinner(role: .mutedRing, size: 20)
                            }
                        }
                    }
                }, backdrop: {
                    Color.clear.frame(width: 1000, height: 733).ds3Backdrop(orbs: DS3OrbSpec.window)
                })
                try run.finishIfCandidateStopped()
                try SnapshotIPhone.closeControl(iphoneArchive, in: run)
            }
            try finish { try batteryControls?.closeBeforeFinish() }
            }
        }
    }
}

@MainActor
private extension SnapshotRun {
    func storageStates(_ mode: String) {
        SnapshotStorage.forEach(in: mode) { entry in
            storageState(entry.state, name: entry.name, mode: mode, width: entry.width, constrained: entry.constrained)
        }
    }

    func storageState(_ state: String, name: String, mode: String, width: CGFloat, constrained: Bool = false) {
        let content = width - (constrained ? 44 : 100)
        let full = ["ok", "loading", "narrow", "medium", "wide", "contrast", "reduced", "opaque"].contains(state)
        let bar = state.hasPrefix("status-") || state == "bars"
        let page = !constrained && (bar || full)
        let bounds = page || constrained ? width : width - 56
        // SnapshotSupport adds 20 pt outside every edge. Keep its padding outside the tested content.
        SnapshotStorage.render(in: self, state: state, name: name, mode: mode, width: bounds + 40, makeBar: { kind in
            let sample = StorageBarSample(state: kind, inputs: self.contentInputs)
            return (sample, sample.model)
        }) { fixture in
            let model = fixture.model
            let ui = fixture.ui
            VStack(spacing: 16) {
                if page { StoragePageBar(model: model, ui: ui) {} }
                if state == "bars" {
                    ForEach(SnapshotStorage.barKinds, id: \.self) { kind in
                        fixture.bar(for: kind)
                    }
                } else if full || constrained {
                    StorageCards(model: model, ui: ui, width: content).frame(width: content + 44)
                } else if state.hasPrefix("smart-") || state.hasPrefix("tools-") || state == "status-other" {
                    StorageSmartCard(model: model, ui: ui, width: content, proxy: nil).frame(width: content + 44)
                } else if state.hasPrefix("folders-") || state.hasPrefix("trash-") || state == "fda-missing" {
                    StorageFoldersCard(model: model, ui: ui, width: content, proxy: nil).frame(width: content + 44)
                } else if state != "status-hidden" {
                    StorageDiskCard(model: model, ui: ui, width: content).frame(width: content + 44)
                }
            }
            .frame(width: bounds)
            .environment(GlassSettings(fixture: true))
            .environment(\.ds3ContrastOverride, state == "contrast" ? .increased : nil)
            .transaction { if state == "reduced" { $0.animation = nil; $0.disablesAnimations = true } }
        }
    }
}

private struct StorageBarSample: View {
    let model: AppModel
    let ui: StorageInteraction
    init(state: String, inputs: SnapshotContentInputs?) {
        if let inputs, inputs.readiness == "candidate" {
            model = inputs.makeModel()
        } else {
            model = AppModel()
            model.applyVisualFixture()
        }
        model.applyStorageFixture(state)
        ui = StorageInteraction(router: NavigationRouter(), presentation: model.storage.presentation)
    }
    var body: some View { StoragePageBar(model: model, ui: ui) {} }
}
