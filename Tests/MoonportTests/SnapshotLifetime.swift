import AppKit

enum SnapshotLifetime {
    @MainActor
    protocol Probe: AnyObject, Sendable {
        func didPlace(_ host: NSView, _ window: NSWindow) throws
        func willWrite()
        func willRestore()
    }

    @TaskLocal static var probe: (any Probe)?

    @MainActor
    static func withAppearance(_ mode: String, readiness: String?, operation: () -> Void) {
        let isolated = readiness == "candidate"
        func withOverride() {
            let previous = NSApplication.shared.appearance
            NSApplication.shared.appearance = NSAppearance(named: mode == "dark" ? .darkAqua : .aqua)
            defer { NSApplication.shared.appearance = previous }
            if isolated {
                autoreleasepool(invoking: operation)
                probe?.willRestore()
            } else {
                operation()
            }
        }

        if isolated {
            autoreleasepool(invoking: withOverride)
        } else {
            withOverride()
        }
    }
}
