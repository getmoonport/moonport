// BenchDisplayAnchor.swift
// BENCH-WINDOW-DISPLAY: puts the bench copy's main window on the display named by `-benchDisplay`.
// Present in the view tree only when BenchDisplay.requestedDisplayID() is non-nil (bench bundle).

import AppKit
import SwiftUI

struct BenchDisplayAnchor: NSViewRepresentable {
    let displayID: UInt32

    func makeNSView(context: Context) -> NSView { AnchorView(displayID: displayID) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class AnchorView: NSView {
        let displayID: UInt32
        private var placed = false

        init(displayID: UInt32) {
            self.displayID = displayID
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            guard !placed, let window = newWindow else { return }
            placed = true
            let id = displayID
            MainActor.assumeIsolated { _ = BenchDisplayPlacer.place(window, id) }
            // One main-queue turn later: SwiftUI may reposition the window at first show.
            DispatchQueue.main.async { [weak window] in
                guard let window else { return }
                MainActor.assumeIsolated { BenchDisplayPlacer.recheck(window, id) }
            }
        }
    }
}

@MainActor
enum BenchDisplayPlacer {
    static func screen(for id: UInt32) -> NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }
    }

    /// Sets the window frame onto the screen with `id`. False (with one stderr line) when the screen is missing
    /// or the window cannot fit; the default placement stays.
    @discardableResult
    static func place(_ window: NSWindow, _ id: UInt32) -> Bool {
        guard let screen = screen(for: id) else { log("display \(id) not found"); return false }
        guard let frame = BenchDisplay.frame(windowSize: window.frame.size, visibleFrame: screen.visibleFrame) else {
            log("window \(Int(window.frame.width))x\(Int(window.frame.height)) does not fit display \(id)")
            return false
        }
        window.setFrame(frame, display: true)
        log("placed display=\(id) x=\(Int(frame.minX)) y=\(Int(frame.minY)) w=\(Int(frame.width)) h=\(Int(frame.height))")
        return true
    }

    /// If the window is still not on the target screen, order it out, set the frame and order it front (no activation)
    /// so it joins that display's current Space.
    static func recheck(_ window: NSWindow, _ id: UInt32) {
        guard let screen = screen(for: id), window.screen != screen,
              let frame = BenchDisplay.frame(windowSize: window.frame.size, visibleFrame: screen.visibleFrame) else { return }
        window.orderOut(nil)
        window.setFrame(frame, display: true)
        window.orderFrontRegardless()
        log("re-placed display=\(id)")
    }

    private static func log(_ message: String) {
        FileHandle.standardError.write(Data("bench-display: \(message)\n".utf8))
    }
}
