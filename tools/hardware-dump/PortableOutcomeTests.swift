import AppKit
import Darwin
import Foundation

@MainActor
enum PortableOutcomeTests {
    private typealias Row = [String: Any]

    static let partialManifest = Data("""
        {"schemaVersion":1,"result":"partial","sources":[
          {"id":"cpu","status":"ok","path":"cpu.json"},
          {"id":"gpu","status":"ok","path":"gpu.json"},
          {"id":"smc","status":"failed","reason":"kernel"}]}
        """.utf8)
    static let completeManifest = Data("""
        {"schemaVersion":1,"result":"complete","sources":[
          {"id":"cpu","status":"ok","path":"cpu.json"},
          {"id":"gpu","status":"ok","path":"gpu.json"},
          {"id":"smartctl","disk":"disk0","status":"missing","reason":"tool","notes":["smartctl-absent"]}]}
        """.utf8)

    private static let names: [(String, String)] = [
        ("cpu", "процессор"), ("gpu", "графика"), ("storage", "накопители"), ("sysctl", "параметры системы"),
        ("ioreport", "каналы IOReport"), ("smc", "датчики SMC"), ("os", "версия macOS"), ("battery", "аккумулятор"),
        ("sp-hardware", "модель Mac"), ("sp-power", "питание"), ("pmset-batt", "заряд"),
        ("pmset-custom", "профили питания"), ("pmset-general", "настройки питания"),
        ("diskutil-list", "список дисков"), ("diskutil-info", "сведения о дисках"), ("smartctl", "SMART"),
    ]
    private static let sentences: [(String, String)] = [
        ("labels-hidden", "Часть названий каналов скрыта."), ("lines-hidden", "Часть строк скрыта."),
        ("sensors-omitted", "Некоторые показания датчиков пропущены."),
        ("on-battery", "При работе от батареи мощность адаптера не указана."),
        ("smartctl-absent", "Без smartctl данные SMART недоступны."),
    ]
    private static let privateMarker = "/Users/fixture/portable-private-marker"

    private static func manifest(_ rows: [Row], _ result: String, schema: Int = 1) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["schemaVersion": schema, "result": result, "sources": rows])
    }

    private static func expected(affected: Set<String>, notes: Set<String>) -> String {
        let list = names.filter { affected.contains($0.0) }.map(\.1).joined(separator: ", ")
        let title = affected.isEmpty ? "Готово" : "Собрано частично. Не все данные получены (\(list))."
        return ([title] + sentences.filter { notes.contains($0.0) }.map(\.1)).joined(separator: "\n")
    }

    @MainActor
    private final class Window {
        var visible = true
        var progress: [Bool] = []
        var presentations: [CapturePresentation] = []
        var reveals: [URL] = []
        var launches = 0

        var effects: CaptureController.Effects {
            .init(isVisible: { self.visible }, focus: {}, progress: { self.progress.append($0) },
                  present: { self.presentations.append($0) }, reveal: { self.reveals.append($0) }, exit: {})
        }
    }

    static func offline() async throws {
        var name = Array("/private/tmp/moonport-hardware-XXXXXX".utf8CString)
        try PortableAppTests.check(mkdtemp(&name) != nil)
        let path = String(decoding: name.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let manifestURL = folder.appendingPathComponent("manifest.json")
        func write(_ bytes: Data) throws {
            try bytes.write(to: manifestURL)
            try PortableAppTests.check(chmod(manifestURL.path, 0o600) == 0)
        }
        func controller(_ window: Window, result: String, sources: Int, paths: Int) -> CaptureController {
            let summary = Data("\(path)\n\(result) sources=\(sources) payloads=\(paths)\n".utf8)
            let reply = HelperReply.exited(result == "complete" ? 0 : 2, summary)
            return CaptureController(bridge: CaptureBridge(bundleURL: folder, launch: { _, _ in
                await MainActor.run { window.launches += 1 }
                return reply
            }), effects: window.effects)
        }
        func run(_ result: String, sources: Int, paths: Int) async throws -> Window {
            let window = Window()
            let capture = controller(window, result: result, sources: sources, paths: paths)
            await capture.confirm()?.value
            await capture.visibilityChanged()?.value
            try PortableAppTests.check(capture.confirm() == nil && window.launches == 1 && window.progress == [true, false])
            return window
        }

        let clean: [Row] = [["id": "cpu", "status": "ok", "path": "cpu.json"]]
        try write(manifest(clean, "complete"))
        let cleanWindow = try await run("complete", sources: 1, paths: 1)
        try PortableAppTests.check(cleanWindow.presentations.map(\.message) == ["Готово"] && cleanWindow.reveals == [folder])

        let notesByID = ["ioreport": "labels-hidden", "sp-power": "lines-hidden", "pmset-batt": "lines-hidden",
                         "smc": "sensors-omitted", "battery": "on-battery"]
        var mixed: [Row] = names.reversed().map { id, _ in
            var row: Row = ["id": id, "status": "failed", "reason": privateMarker]
            if let note = notesByID[id] {
                row["notes"] = [note]
                row["path"] = id + ".fixture"
            }
            return row
        }
        mixed.append(["id": "diskutil-info", "status": "denied", "disk": privateMarker])
        mixed.append(["id": "smartctl", "status": "missing", "disk": "disk0", "reason": "tool", "notes": ["smartctl-absent"]])
        try write(manifest(mixed, "partial"))
        let all = try await run("partial", sources: mixed.count, paths: notesByID.count)
        let expectedMessage = expected(affected: Set(names.map(\.0)), notes: Set(sentences.map(\.0)))
        try PortableAppTests.check(all.presentations.map(\.message) == [expectedMessage] &&
                                   all.presentations.map(\.path) == [path] && all.reveals == [folder] &&
                                   !expectedMessage.contains(privateMarker))
        _ = NSApplication.shared
        if let presentation = all.presentations.first {
            try PortableAppTests.check(PortableWindow().fits(presentation))
        }

        let malformed: [(Data, String, Int, Int)] = [
            (try manifest(clean, "complete", schema: 2), "complete", 1, 1),
            (try manifest(clean, "partial"), "complete", 1, 1),
            (try manifest(clean, "partial"), "partial", 1, 1),
            (try manifest(mixed, "complete"), "complete", mixed.count, notesByID.count),
            (try manifest(clean, "complete"), "complete", 2, 1),
            (try manifest(clean, "complete"), "complete", 1, 0),
            (completeManifest, "complete", 3, 1),
            (try manifest(clean + [["id": "gpu", "status": "ok", "path": "cpu.json"]], "complete"), "complete", 2, 2),
            (Data(completeManifest.dropLast()), "complete", 3, 2),
            (try manifest([["id": privateMarker, "status": "ok", "path": "cpu.json"]], "complete"), "complete", 1, 1),
            (try manifest([["id": "cpu", "status": privateMarker, "path": "cpu.json"]], "complete"), "complete", 1, 1),
            (try manifest([["id": "cpu", "status": "ok", "path": "cpu.json", "notes": [privateMarker]]], "complete"), "complete", 1, 1),
            (try manifest([["id": "cpu", "status": "ok", "path": "cpu.json", "notes": ["on-battery"]]], "complete"), "complete", 1, 1),
            (try manifest(clean + [["id":"smartctl", "status":"missing", "reason":"tool", "disk":"disk0",
                                    "notes":["smartctl-absent"], "exit":1]], "complete"), "complete", 2, 1),
        ]
        for (bytes, result, sources, paths) in malformed {
            try write(bytes)
            let window = try await run(result, sources: sources, paths: paths)
            try PortableAppTests.check(window.presentations == [.failure] && window.reveals.isEmpty)
        }
        try write(completeManifest)
        try PortableAppTests.check(truncate(manifestURL.path, 64 * 1024 * 1024 + 1) == 0)
        let oversized = try await run("complete", sources: 3, paths: 2)
        try PortableAppTests.check(oversized.presentations == [.failure] && oversized.reveals.isEmpty)

        let replacedSource = try manifest(clean + [
            ["id": "gpu", "status": "ok", "path": "gpu.json"], ["id": "battery", "status": "failed"],
        ], "partial")
        let completeWithoutNote = try manifest(clean + [
            ["id": "gpu", "status": "ok", "path": "gpu.json"], ["id": "smartctl", "status": "ok", "path": "commands/smartctl-disk0.txt"],
        ], "complete")
        let completeWithAnotherNote = try manifest([
            ["id": "cpu", "status": "ok", "path": "cpu.json"],
            ["id": "battery", "status": "ok", "path": "battery.plist", "notes": ["on-battery"]],
            ["id": "smartctl", "status": "missing", "reason": "tool", "disk": "disk0", "notes": ["smartctl-absent"]],
        ], "complete")
        for (before, after, result) in [(partialManifest, replacedSource, "partial"), (completeManifest, completeWithAnotherNote, "complete"),
                                         (completeManifest, completeWithoutNote, "complete")] {
            try write(before)
            let window = Window()
            window.visible = false
            let capture = controller(window, result: result, sources: 3, paths: 2)
            await capture.confirm()?.value
            try PortableAppTests.check(window.progress.isEmpty && window.presentations.isEmpty && window.reveals.isEmpty)
            try write(after)
            window.visible = true
            await capture.visibilityChanged()?.value
            try PortableAppTests.check(window.presentations == [.failure] && window.reveals.isEmpty && window.launches == 1)
        }
    }

    static func live(_ rows: [[String: Any]], _ capture: PublishedCapture, _ presentation: CapturePresentation) throws {
        var affected = Set<String>()
        var notes = Set<String>()
        for row in rows {
            let id = row["id"] as? String ?? ""
            let status = row["status"] as? String ?? ""
            let codes = row["notes"] as? [String] ?? []
            let absent = id == "smartctl" && status == "missing" && row["reason"] as? String == "tool" &&
                codes == ["smartctl-absent"] && Set(row.keys) == ["id", "status", "disk", "reason", "notes"]
            if status != "ok" && !absent { affected.insert(id) }
            notes.formUnion(codes)
        }
        try PortableAppTests.check(affected.isEmpty == (capture.kind == .complete) &&
                                   Set(capture.affected.map(\.rawValue)) == affected && Set(capture.notes.map(\.rawValue)) == notes &&
                                   presentation.message == expected(affected: affected, notes: notes))
        print("D6 affected=\(affected.count) notes=\(notes.count) result=\(capture.kind.rawValue)")
    }
}
