import Darwin
import Foundation
import Testing
@testable import Moonport

private var offlineInventory: Bool {
    let environment = ProcessInfo.processInfo.environment
    return environment["MACDASH_LIVE"] != "1"
        && environment[SnapshotReadiness.environmentKey] == "candidate"
        && SnapshotEnv.outDir == nil && SnapshotEnv.onlyPatterns == ["fixture-selected-*"]
}

extension SerialTests {
    @Suite @MainActor
    struct SnapshotFixturePathTests {
        @Test(.enabled(if: offlineInventory))
        func isolatedFixturePaths() throws {
            let fm = FileManager.default
            let fixed = try #require(ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"])
            let output = URL(fileURLWithPath: fixed, isDirectory: true).deletingLastPathComponent()
                .appendingPathComponent("tmp", isDirectory: true)
                .appendingPathComponent("fixture-path-test-\(UUID().uuidString)", isDirectory: true)
            let account = try #require(getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) })
            try SnapshotContentInputs.validateProcess(home: NSHomeDirectory(), account: account, output: output)
            try SnapshotContentInputs.requireAbsent(output, context: "fixture path test output")
            try fm.createDirectory(at: output, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: output) }

            func canonical(_ path: String) -> URL {
                URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
            }
            let support = "Library/Application Support/\(AppInfo.supportFolderName)"
            let expectedReport = canonical(fixed + "/\(support)/mac_report.txt")
            let expectedHistory = "~/\(support)/mac_check_state.json"
            let guardedSupport = [AppInfo.supportFolderURL, AppInfo.legacySupportFolderURL]
            func checkAbsent(_ namespace: URL) throws {
                for url in [namespace] + guardedSupport {
                    try SnapshotContentInputs.requireAbsent(url, context: "fixture path test")
                }
            }

            let namespace: URL
            do {
                let inputs = try SnapshotContentInputs(output: output)
                defer { inputs.finish() }
                try inputs.enter("content-report-sheet-dark")
                defer { inputs.leave() }
                let reportModel = inputs.makeModel()
                let historyModel = inputs.makeModel()
                let plain = inputs.makeModel()
                let models = [reportModel, historyModel, plain]
                let files = models.map(\.reportFileURL)
                let directories = files.map { $0.deletingLastPathComponent() }
                namespace = directories[0].deletingLastPathComponent()
                #expect(Set(models.map { ObjectIdentifier($0) }).count == 3)
                #expect(Set(files).count == 3 && Set(directories).count == 3)
                #expect(namespace.deletingLastPathComponent().path == output.path)
                let histories = models.map { $0.history.filePath }
                let english = models.map(\.reportText)
                for index in models.indices {
                    let directory = directories[index]
                    let historyFile = directory.appendingPathComponent("mac_check_state.json", isDirectory: false)
                    #expect(UUID(uuidString: directory.lastPathComponent) != nil)
                    #expect(directory.deletingLastPathComponent().path == namespace.path)
                    #expect(models[index].reportURL == files[index])
                    #expect(histories[index] == (historyFile.path as NSString).abbreviatingWithTildeInPath)
                    #expect(canonical(files[index].path) != expectedReport && histories[index] != expectedHistory)
                    #expect(models[index].lastReportRender?.language == .en && models[index].settings === AppSettings.shared)
                    #expect(english[index]?.isEmpty == false)
                }
                try checkAbsent(namespace)

                for _ in 0..<2 {
                    reportModel.useFixtureReportPath()
                    historyModel.history.useFixtureFilePath()
                    #expect(canonical(reportModel.reportURL.path) == expectedReport)
                    #expect(historyModel.history.filePath == expectedHistory)
                    #expect(reportModel.history.filePath == histories[0] && historyModel.reportURL == files[1])
                    #expect(plain.reportURL == files[2] && plain.history.filePath == histories[2])
                    #expect(models.map(\.reportFileURL) == files)
                    #expect(models.map(\.reportText) == english)
                    #expect(models.allSatisfy { $0.lastReportRender?.language == .en })
                    try checkAbsent(namespace)
                }
            }
            try checkAbsent(namespace)
            #expect(try fm.contentsOfDirectory(atPath: output.path).isEmpty)
        }
    }
}
