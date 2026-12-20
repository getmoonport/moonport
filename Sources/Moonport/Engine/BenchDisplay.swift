// BenchDisplay.swift
// BENCH-WINDOW-DISPLAY: pure argument and frame rules for placing the bench copy's window on a chosen display.
// Nothing here runs in a normal launch: only the bench bundle with `-benchDisplay <id>` gets a value.

import CoreGraphics
import Foundation

enum BenchDisplay {
    static let flag = "-benchDisplay"
    static let benchBundleID = "app.moonport.bench"

    /// The CGDirectDisplayID after the first `-benchDisplay`, only in the bench bundle. ASCII digits, 1...UInt32.max.
    static func requestedDisplayID(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        bundleID: String? = Bundle.main.bundleIdentifier
    ) -> UInt32? {
        guard bundleID == benchBundleID else { return nil }
        guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
        let token = arguments[i + 1]
        guard !token.isEmpty, token.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        guard let id = UInt32(token), id > 0 else { return nil }
        return id
    }

    /// Cocoa-coordinate frame: 24 pt from the left and top of `visibleFrame`, size clamped to `visibleFrame` minus 48 pt
    /// per axis. Nil when the clamped size is below `minSize`.
    static func frame(
        windowSize: CGSize,
        visibleFrame: CGRect,
        minSize: CGSize = CGSize(width: 900, height: 620)
    ) -> CGRect? {
        let inset: CGFloat = 24
        let w = min(windowSize.width, visibleFrame.width - 2 * inset)
        let h = min(windowSize.height, visibleFrame.height - 2 * inset)
        guard w >= minSize.width, h >= minSize.height else { return nil }
        return CGRect(x: visibleFrame.minX + inset, y: visibleFrame.maxY - inset - h, width: w, height: h)
    }
}
