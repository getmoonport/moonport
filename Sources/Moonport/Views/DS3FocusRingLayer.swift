// Views/DS3FocusRingLayer.swift
// ENTRANCE-GPU-COST A3: the deep-link focus ring as a Core Animation layer. The 0.9 s fade is one CABasicAnimation the
// render server runs (`gpu-per-frame`); SwiftUI only mounts the view while the ring is visible (`no-unseen-work`).

import SwiftUI
import AppKit
import QuartzCore

struct DS3FocusRingLayer: NSViewRepresentable {
    let cornerRadius: CGFloat
    let fading: Bool

    func makeNSView(context: Context) -> DS3FocusRingView {
        let v = DS3FocusRingView(cornerRadius: cornerRadius)
        if fading { v.fadeOut() }
        return v
    }

    func updateNSView(_ nsView: DS3FocusRingView, context: Context) {
        nsView.cornerRadius = cornerRadius
        if fading { nsView.fadeOut() }
    }

    /// Takes whatever the parent offers (same as `DS3RimLayer.sizeThatFits`).
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: DS3FocusRingView, context: Context) -> CGSize? {
        func finite(_ v: CGFloat?) -> CGFloat {
            guard let v, v.isFinite else { return 0 }
            return v
        }
        return CGSize(width: finite(proposal.width), height: finite(proposal.height))
    }
}

/// A 3 pt `strokeBorder`-equivalent ring of a continuous rounded rectangle in `DS3.accent`, at full opacity until
/// `fadeOut()`; no timer, no display link, no hit testing.
final class DS3FocusRingView: NSView {
    static let lineWidth: CGFloat = 3
    static let fadeDuration: Double = 0.9

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var cornerRadius: CGFloat {
        didSet { if cornerRadius != oldValue { needsLayout = true } }
    }
    let ring = CAShapeLayer()
    private(set) var isFading = false

    init(cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        let off = NSNull()
        let keys = ["bounds", "position", "frame", "path", "fillColor", "opacity", "hidden", "contentsScale"]
        ring.actions = Dictionary(uniqueKeysWithValues: keys.map { ($0, off) })
        ring.opacity = 1
        layer?.addSublayer(ring)
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.frame = bounds
        ring.path = Self.ringPath(bounds.size, cornerRadius)
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refreshAppearance()
    }

    private func refreshAppearance() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.fillColor = ds3Resolve(DS3.accent, in: effectiveAppearance)
        ring.contentsScale = window?.backingScaleFactor ?? 2
        CATransaction.commit()
    }

    /// The `lineWidth` `strokeBorder` outline of the continuous rounded rectangle, as a fillable path
    /// (same idiom as `DS3RimView.ringPath`).
    static func ringPath(_ size: CGSize, _ r: CGFloat) -> CGPath {
        RoundedRectangle(cornerRadius: r, style: .continuous)
            .inset(by: lineWidth / 2)
            .path(in: CGRect(origin: .zero, size: size))
            .cgPath
            .copy(strokingWithWidth: lineWidth, lineCap: .butt, lineJoin: .miter, miterLimit: 10)
    }

    /// Model opacity to 0 with actions off, then one explicit ease-out animation from the current presentation value
    /// (as `DS3RimView.fade(to:)`). Idempotent: a second call while fading does nothing.
    func fadeOut() {
        guard !isFading else { return }
        isFading = true
        let from = ring.presentation()?.opacity ?? ring.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.opacity = 0
        CATransaction.commit()
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = from
        a.toValue = Float(0)
        a.duration = Self.fadeDuration
        a.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.add(a, forKey: "fade")
    }
}
