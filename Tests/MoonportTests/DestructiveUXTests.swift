// Tests/MoonportTests/DestructiveUXTests.swift
// Port of Checks/main.swift lines 2904-2997 (CHECKS-SWIFT-TESTING).
import Foundation
import Testing
@testable import Moonport

extension SerialTests {
    struct DestructiveUXTests {
        @Test func destructiveUX() async {
            // =====================================================================
            // MARK: - V2-DESTRUCTIVE-UX (optimistic-delete restore + AppleScript outcome)
            // =====================================================================

            do {
                func orphan(_ path: String) -> LaunchdPlistInfo {
                    LaunchdPlistInfo(path: path, label: nil, executablePath: nil, isOrphan: true)
                }
                let a = orphan("/Users/x/Library/LaunchAgents/a.plist")
                let b = orphan("/Library/LaunchAgents/b.plist")
                let c = orphan("/Library/LaunchDaemons/c.plist")
                let canonical = [a, b, c]

                // --- pathsNotDeleted: the mixed-batch rule (finding A4) ---
                #expect(LaunchdPlistInspector.pathsNotDeleted(results: [(a.path, .success), (b.path, .success)]).isEmpty,
                      "pathsNotDeleted: an all-success batch restores nothing")
                #expect(LaunchdPlistInspector.pathsNotDeleted(
                        results: [(a.path, .success), (b.path, .cancelled), (c.path, .cancelled)]) == [b.path, c.path],
                      "pathsNotDeleted: mixed batch restores only the cancelled system-level paths")
                #expect(LaunchdPlistInspector.pathsNotDeleted(
                        results: [(a.path, .failed("boom")), (b.path, .cancelled)]) == [a.path, b.path],
                      "pathsNotDeleted: failed and cancelled both restore")
                #expect(LaunchdPlistInspector.pathsNotDeleted(
                        results: [(a.path, .success), (b.path, .timedOut), (c.path, .timedOut)]) == [b.path, c.path],
                      "pathsNotDeleted: a timed-out system batch keeps its rows like a cancelled one")
                #expect(LaunchdPlistInspector.pathsNotDeleted(results: []).isEmpty,
                      "pathsNotDeleted: empty results restore nothing")

                // --- restoredOrphanList: where a row comes back (finding A3) ---
                #expect(LaunchdPlistInspector.restoredOrphanList(display: [a, c], restoring: [], canonical: canonical) == [a, c],
                      "restoredOrphanList: an empty restore set is the identity")
                #expect(LaunchdPlistInspector.restoredOrphanList(display: [a, c], restoring: [b.path], canonical: canonical) == [a, b, c],
                      "restoredOrphanList: a middle row comes back in the middle")
                #expect(LaunchdPlistInspector.restoredOrphanList(display: [b, c], restoring: [a.path], canonical: canonical) == [a, b, c],
                      "restoredOrphanList: the first row comes back at the front")
                #expect(LaunchdPlistInspector.restoredOrphanList(display: [a, b], restoring: [c.path], canonical: canonical) == [a, b, c],
                      "restoredOrphanList: the last row comes back at the end")
                #expect(LaunchdPlistInspector.restoredOrphanList(display: [], restoring: [a.path, b.path, c.path], canonical: canonical) == canonical,
                      "restoredOrphanList: a whole bulk batch comes back in canonical order")
                #expect(LaunchdPlistInspector.restoredOrphanList(display: [a, c], restoring: [c.path], canonical: canonical) == [a, c],
                      "restoredOrphanList: an already-displayed path is not duplicated")
                #expect(LaunchdPlistInspector.restoredOrphanList(display: [b, c], restoring: [a.path], canonical: [b, c]) == [b, c],
                      "restoredOrphanList: a path the model no longer lists is NOT resurrected")
                #expect(LaunchdPlistInspector.restoredOrphanList(display: [], restoring: [a.path, b.path, c.path], canonical: [b, c]) == [b, c],
                      "restoredOrphanList: mixed batch — the successfully deleted path stays gone")

                // --- the signal itself ---
                #expect(PlistDeleteRestoreSignal(paths: [a.path], stamp: 1) != PlistDeleteRestoreSignal(paths: [a.path], stamp: 2),
                      "PlistDeleteRestoreSignal: Equatable includes `stamp`, so the same failure twice is two signals")

                // --- AppleScriptResult: the -128 rule (finding A5) ---
                #expect(AppleScriptResult.classify(error: nil) == .ok,
                      "AppleScriptResult: no error dictionary is a clean run")
                #expect(AppleScriptResult.classify(error: [NSAppleScript.errorNumber: -128]) == .cancelled,
                      "AppleScriptResult: -128 is a cancel, not a failure")
                #expect(AppleScriptResult.classify(
                        error: [NSAppleScript.errorNumber: -1728, NSAppleScript.errorMessage: "Finder got an error"])
                        == .failed(message: "Finder got an error"),
                      "AppleScriptResult: any other error carries Finder's own message")
                #expect(AppleScriptResult.classify(error: [:]) == .failed(message: nil),
                      "AppleScriptResult: an empty error dictionary is a failure, never a success")
                #expect(AppleScriptResult.classify(error: [NSAppleScript.errorNumber: -1743]) == .notPermitted,
                      "AppleScriptResult: -1743 is a declined Automation grant, not a generic failure")
                #expect(AppleScriptResult.classify(
                        error: [NSAppleScript.errorNumber: -1743, NSAppleScript.errorMessage: "Not authorized"])
                        == .notPermitted,
                      "AppleScriptResult: -1743 wins over Finder's own message")

                // --- PrivilegedRunner: cancellation is the ERROR NUMBER, not a substring ---
                #expect(PrivilegedRunner.isUserCancellation(exitCode: 1, stderr: "0:79: execution error: User canceled. (-128)\n"),
                      "isUserCancellation: osascript's -128 error line is a cancel")
                #expect(PrivilegedRunner.isUserCancellation(exitCode: 1, stderr: "0:79: execution error: Пользователь отменил операцию. (-128)"),
                      "isUserCancellation: locale-independent — the number, not the message")
                #expect(!PrivilegedRunner.isUserCancellation(
                        exitCode: 1,
                        stderr: "0:126: execution error: rm: /Users/x/Library/LaunchAgents/com.foo-128.plist: Operation not permitted (1)"),
                      "isUserCancellation: a path containing -128 in a genuinely FAILED delete is not a cancel")
                #expect(!PrivilegedRunner.isUserCancellation(exitCode: 0, stderr: ""),
                      "isUserCancellation: a clean run is not a cancel")
                #expect(!PrivilegedRunner.isUserCancellation(exitCode: 1, stderr: ""),
                      "isUserCancellation: empty stderr is not a cancel")

                // --- PrivilegedRunner: isSudoOwnFailure distinguishes sudo's own errors from a
                // privileged command that ran and failed (V21-HONEST-EXITS) ---
                #expect(PrivilegedRunner.isSudoOwnFailure(exitCode: 1, stderr: "sudo: a password is required\n"),
                      "isSudoOwnFailure: \"sudo: a password is required\" ⇒ true")
                #expect(PrivilegedRunner.isSudoOwnFailure(exitCode: 1, stderr: "sudo: a terminal is required to read the password; either use the -S option to read from standard input or configure an askpass helper\n"),
                      "isSudoOwnFailure: \"sudo: a terminal is required...\" ⇒ true")
                #expect(!PrivilegedRunner.isSudoOwnFailure(exitCode: 1, stderr: "rm: /Library/LaunchDaemons/x.plist: Operation not permitted\n"),
                      "isSudoOwnFailure: command ran and failed (no sudo: line) ⇒ false")
                #expect(!PrivilegedRunner.isSudoOwnFailure(exitCode: 1, stderr: ""),
                      "isSudoOwnFailure: empty stderr ⇒ false")
                #expect(!PrivilegedRunner.isSudoOwnFailure(exitCode: 127, stderr: "sudo: command not found\n"),
                      "isSudoOwnFailure: only exit 1 is sudo's own error code ⇒ false")
                #expect(!PrivilegedRunner.isSudoOwnFailure(exitCode: 0, stderr: ""),
                      "isSudoOwnFailure: exit 0 ⇒ false")
            }
        }
    }
}

@MainActor
private final class StorageFinderFake {
    let host = FakeHost()
    let storage = FakeStorage()
    let clock = VirtualClock()
    lazy var controller = StorageController(host: host.host, time: clock.source, deps: storage.deps)
    var count: (@MainActor (Int?) -> Void)?
    var finish: (@MainActor (StorageTrashOutcome) -> Void)?
    var counts = 0
    var submissions = 0
    var reads = 0
    var released = false
    var context: StorageTrashPanel.Context? = .init(route: 1, segment: .home, row: "/Users/u/.Trash")
    var actions: StorageTrashActions {
        .init(count: { self.counts += 1; self.count = $0 }, empty: {
            #expect(self.released)
            self.submissions += 1
            self.finish = $0
        })
    }
    func begin(_ panel: StorageTrashPanel) {
        panel.begin(controller: controller, actions: actions, context: { [weak self] in self?.context })
    }
    func submit(_ panel: StorageTrashPanel) {
        panel.submit(controller: controller, actions: actions, context: { [weak self] in self?.context },
                     release: { self.released = !panel.open }, requestDiskRead: { [weak self] in self?.reads += 1 })
    }
}

extension SerialTests.DestructiveUXTests {
    @MainActor @Test func storageTrashRequiresExplicitCurrentConfirmation() {
        let counts: [Int?] = [0, 1, 2, 5, 21, nil]
        for count in counts {
            let finder = StorageFinderFake(), panel = StorageTrashPanel()
            finder.begin(panel)
            finder.begin(panel)
            finder.submit(panel)
            #expect(finder.counts == 1 && finder.submissions == 0)
            finder.count?(count)
            finder.count?(100)
            #expect(panel.open == (count != 0) && finder.controller.trashPhase == .idle)
            if count != 0 {
                #expect(panel.count == count && panel.takeFocus(active: true, rowExists: true) == .cancel)
                panel.cancel()
                #expect(!panel.open && panel.takeFocus(active: true, rowExists: true) == .row)
            }
            finder.submit(panel)
            #expect(finder.submissions == 0)
        }
        #expect(storageCapacity(nil) == "—")
        #expect(AppLanguage.en.strings.storageItemCount(1) == "1 item")
        #expect(AppLanguage.en.strings.storageItemCount(2) == "2 items")
        for (n, word) in [(1, "объект"), (2, "объекта"), (5, "объектов"), (21, "объект")] {
            #expect(AppLanguage.ru.strings.storageItemCount(n) == "\(n) \(word)")
        }
    }

    @MainActor @Test func storageTrashStaleCountDoesNotReopen() {
        for scenario in 0..<4 {
            let finder = StorageFinderFake(), panel = StorageTrashPanel()
            finder.begin(panel)
            let old = finder.count
            switch scenario {
            case 0: panel.cancel()
            case 1: finder.context = nil
            case 2: finder.context = .init(route: 3, segment: .home, row: "/Users/u/.Trash")
            default:
                finder.context = .init(route: 1, segment: .system, row: "/Users/u/.Trash")
                panel.invalidate()
                finder.context = .init(route: 1, segment: .home, row: "/Users/u/.Trash")
            }
            old?(2)
            #expect(!panel.open && finder.controller.trashPhase == .idle)
            if finder.context != nil {
                finder.begin(panel)
                old?(5)
                #expect(!panel.open)
                finder.count?(1)
                #expect(panel.open && panel.count == 1)
            }
        }
    }

    @MainActor @Test func storageTrashFinderOutcomesAndDelayedFocus() async {
        for result in [StorageTrashOutcome.cancelled, .notPermitted, .failed(detail: "locked"), .emptied] {
            let finder = StorageFinderFake(), panel = StorageTrashPanel()
            finder.begin(panel)
            finder.count?(2)
            finder.submit(panel)
            finder.submit(panel)
            finder.begin(StorageTrashPanel())
            #expect(!panel.open && finder.submissions == 1 && finder.counts == 1 && finder.released)
            finder.finish?(result)
            finder.finish?(.emptied)
            await finder.controller.sizeCountTask?.value
            #expect(panel.takeFocus(active: false, rowExists: true) == nil)
            #expect(finder.reads == (result == .emptied ? 1 : 0))
            switch result {
            case .cancelled, .emptied:
                #expect(panel.error == nil && !panel.open)
                #expect(panel.takeFocus(active: true, rowExists: result != .emptied) == (result == .emptied ? .heading : .row))
            case .notPermitted, .failed:
                #expect(panel.open && panel.error == result)
                #expect(panel.takeFocus(active: true, rowExists: true) == .cancel)
                finder.submit(panel)
                #expect(finder.submissions == 2)
                finder.finish?(.cancelled)
                #expect(!panel.open && panel.error == nil)
            }
        }
    }

    @MainActor @Test func storageTrashSubmittedWorkOutlivesPage() async {
        let finder = StorageFinderFake()
        var panel: StorageTrashPanel? = StorageTrashPanel()
        if let panel {
            finder.begin(panel)
            finder.count?(1)
            finder.submit(panel)
            panel.invalidate()
        }
        panel = nil
        let replacement = StorageTrashPanel()
        finder.context = .init(route: 3, segment: .home, row: "/Users/u/.Trash")
        finder.begin(replacement)
        #expect(finder.counts == 1)
        finder.finish?(.emptied)
        await finder.controller.sizeCountTask?.value
        #expect(finder.reads == 1 && finder.storage.countTriggers == [.button])
        #expect(!replacement.open && replacement.focus == nil && finder.host.mergeCalls == 1)
    }
}
