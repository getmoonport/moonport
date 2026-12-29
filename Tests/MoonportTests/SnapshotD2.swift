import AppKit
import CoreGraphics
import Darwin
@testable import Moonport

enum SnapshotD2 {
    typealias Object = BatteryWorkerJSON.Object
    @TaskLocal static var ordered = false
    @TaskLocal static var current: Source?

    @MainActor
    final class Input {
        let card: SnapshotProcessCards.Card?
        private let mode: String
        private weak var model: AnyObject?
        private var didPrepare = false
        private var builds = 0
        private var matches = true

        init(item: SnapshotFamilyPlan.Item) {
            switch item.state {
            case "content-processes-cpu-\(item.theme)": card = .cpu
            case "content-processes-mem-\(item.theme)": card = .memory
            default: card = nil
            }
            mode = item.theme
        }

        func prepared(card: SnapshotProcessCards.Card, mode: String, model: AnyObject) throws {
            try batteryWorkerRequire(!didPrepare && builds == 0 && card == self.card && mode == self.mode,
                                     "wrong D2 process preparation")
            didPrepare = true
            self.model = model
        }

        func building(card: SnapshotProcessCards.Card, mode: String, model: AnyObject) {
            builds += 1
            matches = matches && builds == 1 && didPrepare && card == self.card && mode == self.mode && model === self.model
        }

        func fact() throws -> Object? {
            guard let card else {
                try batteryWorkerRequire(!didPrepare && builds == 0, "unexpected D2 process input")
                return nil
            }
            try batteryWorkerRequire(matches && builds == 1 && didPrepare, "wrong D2 process view input")
            return ["card": card == .cpu ? "cpu" : "memory", "mode": mode, "builds": builds, "sameModel": true]
        }
    }

    struct Window: Equatable {
        let name: String
        let pid: Int
        let windowID: Int

        var json: Object { ["name": name, "pid": pid, "windowID": windowID] }
    }

    static func target(in records: [Object], name: String, pid: Int, selectedID: Int) throws -> Window {
        let named = records.filter { ($0[kCGWindowName as String] as? String)?.utf8.elementsEqual(name.utf8) == true }
        guard named.count == 1, let record = named.first,
              let id = BatteryWorkerJSON.integer(record[kCGWindowNumber as String]), id > 0, id == selectedID,
              pid > 0, BatteryWorkerJSON.integer(record[kCGWindowOwnerPID as String]) == pid,
              records.lazy.filter({ BatteryWorkerJSON.integer($0[kCGWindowNumber as String]) == id }).count == 1 else {
            throw BatteryWorkerError("D2 server window does not uniquely match the intended capture target")
        }
        return Window(name: name, pid: pid, windowID: id)
    }

    struct Pair {
        struct Pending: Equatable {
            let index: Int
            let before: Window
            let path: String
        }

        private var pending: Pending?
        private var completed: [Object] = []
        private var first: Pending?
        private var consumed = false

        mutating func begin(before: Window, path: String) throws -> Pending {
            try batteryWorkerRequire(!consumed && pending == nil && completed.count < 2 && !path.isEmpty
                                     && (first.map { $0.before == before && $0.path != path } ?? true),
                                     "invalid D2 capture request transition")
            let request = Pending(index: completed.count + 1, before: before, path: path)
            pending = request
            return request
        }

        mutating func end(_ request: Pending, after: Window, bytes: Data) throws {
            try batteryWorkerRequire(!consumed && pending == request && request.before == after && !bytes.isEmpty,
                                     "invalid D2 capture return transition")
            completed.append(["index": request.index, "before": request.before.json, "selectedID": after.windowID,
                              "after": after.json, "path": request.path, "length": bytes.count,
                              "sha256": batteryWorkerSHA(bytes)])
            if first == nil { first = request }
            pending = nil
        }

        mutating func finish() throws -> [Object] {
            try batteryWorkerRequire(!consumed && pending == nil && completed.count == 2, "incomplete or consumed D2 capture pair")
            consumed = true
            return completed
        }
    }

    struct Request {
        fileprivate let source: ObjectIdentifier
        fileprivate let process: ObjectIdentifier
        fileprivate let pending: Pair.Pending
    }

    @MainActor
    final class Source {
        private let item: SnapshotFamilyPlan.Item
        private let planSHA: String
        private let input: Input
        private let pid = Int(getpid())
        private var name: String { "Moonport-D2-\(item.occurrence)" }
        private weak var host: NSView?
        private weak var window: NSWindow?
        private var scope: ObjectIdentifier?
        private var localID: Int?
        private var pair = Pair()

        init(item: SnapshotFamilyPlan.Item, planSHA: String) {
            self.item = item
            self.planSHA = planSHA
            input = Input(item: item)
        }

        func prepared(card: SnapshotProcessCards.Card, mode: String, model: AppModel) throws {
            try input.prepared(card: card, mode: mode, model: model)
        }

        func building(card: SnapshotProcessCards.Card, mode: String, model: AppModel) {
            input.building(card: card, mode: mode, model: model)
        }

        func bind(_ host: NSView, _ window: NSWindow) throws {
            _ = try input.fact()
            guard Self.currentOccurrence === self, scope == nil,
                  let active = SnapshotFamilyScope.current, active.state == item.state,
                  SnapshotReadiness.current?.state == item.state, SnapshotReadiness.current?.mode == .candidate,
                  let content = window.contentView, host.superview === content,
                  host.window === window, !window.isVisible, window.styleMask == .borderless,
                  window.windowNumber > 0 else {
                throw BatteryWorkerError("invalid D2 host or occurrence binding")
            }
            scope = ObjectIdentifier(active)
            localID = window.windowNumber
            self.host = host
            self.window = window
            window.title = name
        }

        private static var currentOccurrence: Source? { SnapshotD2.ordered ? SnapshotD2.current : nil }

        private func observation(selectedID: Int) throws -> Window {
            guard Self.currentOccurrence === self, let active = SnapshotFamilyScope.current,
                  scope == ObjectIdentifier(active), active.state == item.state,
                  SnapshotReadiness.current?.state == item.state, SnapshotReadiness.current?.mode == .candidate,
                  let host, let window, let content = window.contentView, host.superview === content,
                  host.window === window, !window.isVisible, window.styleMask == .borderless,
                  window.title.utf8.elementsEqual(name.utf8), window.windowNumber == localID,
                  window.windowNumber == selectedID, (input.card == nil || host.frame.width == 589),
                  let records = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [Object] else {
                throw BatteryWorkerError("D2 capture lost its intended offscreen host")
            }
            return try SnapshotD2.target(in: records, name: name, pid: pid, selectedID: selectedID)
        }

        private func verify(_ process: Process, selectedID: Int, path: String) throws {
            try batteryWorkerRequire(process.executableURL?.path == "/usr/sbin/screencapture"
                                     && process.arguments == ["-x", "-l", String(selectedID), path],
                                     "D2 capture executable or arguments changed")
        }

        fileprivate func begin(_ process: Process, selectedID: Int, path: String) throws -> Request {
            let before = try observation(selectedID: selectedID)
            try verify(process, selectedID: before.windowID, path: path)
            let pending = try pair.begin(before: before, path: path)
            return Request(source: ObjectIdentifier(self), process: ObjectIdentifier(process), pending: pending)
        }

        fileprivate func end(_ request: Request, process: Process, bytes: Data) throws {
            try batteryWorkerRequire(request.source == ObjectIdentifier(self) && request.process == ObjectIdentifier(process),
                                     "D2 capture returned for a different source or process")
            let selectedID = request.pending.before.windowID
            try verify(process, selectedID: selectedID, path: request.pending.path)
            let after = try observation(selectedID: selectedID)
            try pair.end(request.pending, after: after, bytes: bytes)
        }

        func finish() throws -> Object {
            ["version": 1, "planSHA": planSHA, "occurrence": item.occurrence,
             "input": try input.fact().map { $0 as Any } ?? NSNull(), "reads": try pair.finish()]
        }
    }

    static func begin(_ process: Process, windowNumber: Int, destination: URL) throws -> Request? {
        guard let current else { return nil }
        try batteryWorkerRequire(Thread.isMainThread, "D2 capture request outside the main actor")
        return try MainActor.assumeIsolated {
            try current.begin(process, selectedID: windowNumber, path: destination.path)
        }
    }

    static func end(_ request: Request?, process: Process, bytes: Data) throws {
        guard let current else {
            try batteryWorkerRequire(request == nil, "D2 capture returned outside its occurrence")
            return
        }
        guard let request else { throw BatteryWorkerError("D2 capture returned without a request") }
        try batteryWorkerRequire(Thread.isMainThread, "D2 capture return outside the main actor")
        try MainActor.assumeIsolated {
            try current.end(request, process: process, bytes: bytes)
        }
    }
}
