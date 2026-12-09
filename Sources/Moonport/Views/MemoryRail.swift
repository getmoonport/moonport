// Views/MemoryRail.swift
// MEMORY-PAGE-DESIGN S3: the Memory page's one rail renderer (Used, the four additional readings and the ranking
// rows). A track and a fill layer; the fill glides on `bounds.size.width`, 0.45 s on the tick curve, from its presented
// width. A bounds change re-adds the running glide in normalised terms with its original start time, so a live resize
// neither restarts nor jumps it (the shared bar renderer snaps on every bounds change, so it is not used here).

import AppKit
import SwiftUI

struct MemoryRail: NSViewRepresentable {
    var fraction: Double?
    var tone: Color
    var track: Color
    var solid: Bool
    var outline: Color?
    var animated = false

    func makeNSView(context: Context) -> MemoryRailView {
        let v = MemoryRailView()
        configure(v)
        return v
    }

    func updateNSView(_ v: MemoryRailView, context: Context) { configure(v) }

    private func configure(_ v: MemoryRailView) {
        v.configure(fraction: fraction, tone: tone, track: track, solid: solid, outline: outline, animated: animated)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MemoryRailView, context: Context) -> CGSize? {
        func f(_ v: CGFloat?) -> CGFloat { guard let v, v.isFinite else { return 0 }; return v }
        return CGSize(width: f(proposal.width), height: f(proposal.height))
    }
}

final class MemoryRailView: MemoryLayerHostView {
    let trackLayer = CALayer()
    let fillLayer = CAGradientLayer()
    /// The Increase Contrast outline, above the fill: an opaque fill must not cover the track's border.
    let outlineLayer = CALayer()

    private var fraction: Double?
    private var tone: Color = .clear
    private var track: Color = .clear
    private var solid = false
    private var outline: Color?
    private var animated = false
    /// Running glide in fractions of the rail width.
    private var glide: (fromNorm: CGFloat, toNorm: CGFloat, begin: CFTimeInterval)?

    override var scaledLayers: [CALayer] { [trackLayer, fillLayer, outlineLayer] }

    override init(frame: NSRect) {
        super.init(frame: frame)
        trackLayer.actions = memoryNoActions()
        fillLayer.actions = memoryNoActions()
        outlineLayer.actions = memoryNoActions()
        fillLayer.anchorPoint = CGPoint(x: 0, y: 0.5)
        fillLayer.startPoint = CGPoint(x: 0, y: 0.5)
        fillLayer.endPoint = CGPoint(x: 1, y: 0.5)
        fillLayer.isHidden = true
        layer?.addSublayer(trackLayer)
        layer?.addSublayer(fillLayer)
        layer?.addSublayer(outlineLayer)
        updateScale()
    }

    func configure(fraction: Double?, tone: Color, track: Color, solid: Bool, outline: Color?, animated: Bool) {
        withoutActions {
            let changed = self.fraction != fraction
            self.fraction = fraction
            self.tone = tone
            self.track = track
            self.solid = solid
            self.outline = outline
            self.animated = animated
            if !animated {
                fillLayer.removeAllAnimations()
                glide = nil
            }
            if changed || !hasApplied { apply() } else { placeTrack() }
            resolveColours()
            hasApplied = true
        }
        updateScale()
    }

    /// Target width as a fraction of the rail; nil for a missing reading.
    private var target: CGFloat? {
        guard let f = fraction, f.isFinite else { return nil }
        return CGFloat(min(max(f, 0), 1))
    }

    private func placeTrack() {
        trackLayer.frame = bounds
        trackLayer.cornerRadius = bounds.height / 2
        outlineLayer.frame = bounds
        outlineLayer.cornerRadius = bounds.height / 2
        outlineLayer.borderWidth = outline == nil ? 0 : 1
        fillLayer.cornerRadius = bounds.height / 2
        fillLayer.position = CGPoint(x: 0, y: bounds.height / 2)
    }

    /// Fill width on screen now, from the stored glide (its start time and normalised endpoints), not from the layer:
    /// a second update before Core Animation has committed the first has no presentation layer, and the model bounds
    /// already hold the first glide's destination.
    private func presentedWidth() -> CGFloat {
        if fillLayer.isHidden { return 0 }
        if let g = glide {
            let elapsed = now() - g.begin
            if elapsed < MemoryRingMotion.duration {
                return Self.presentedNorm(from: g.fromNorm, to: g.toNorm, elapsed: elapsed) * bounds.width
            }
        }
        return fillLayer.bounds.width
    }

    /// Normalised fill width `elapsed` seconds into a glide on the tick curve.
    nonisolated static func presentedNorm(from: CGFloat, to: CGFloat, elapsed: Double) -> CGFloat {
        from + (to - from) * CGFloat(CubicBezierCurve.tick.value(at: max(0, elapsed) / MemoryRingMotion.duration))
    }

    /// Data change: glide from the presented width, or snap.
    private func apply() {
        placeTrack()
        let w = bounds.width, h = bounds.height
        guard let f = target else {
            fillLayer.removeAnimation(forKey: "bounds.size.width")
            fillLayer.isHidden = true
            glide = nil
            return
        }
        let shown = presentedWidth()
        let glides = animated && hasApplied && abs(shown - f * w) >= 1
        fillLayer.bounds = CGRect(x: 0, y: 0, width: f * w, height: h)
        if glides {
            fillLayer.isHidden = false
            let begin = now()
            addGlide(fillLayer, "bounds.size.width", from: shown, to: f * w, duration: 0.45,
                     curve: CubicBezierCurve.tick.timingFunction, begin: begin)
            glide = (w > 0 ? shown / w : 0, f, begin)
        } else {
            fillLayer.removeAnimation(forKey: "bounds.size.width")
            glide = nil
            fillLayer.isHidden = f <= 0
        }
    }

    override func resolveColours() {
        trackLayer.backgroundColor = resolved(track)
        outlineLayer.borderColor = outline.map { resolved($0) }
        let t = resolved(tone)
        let start = solid ? t : (t.copy(alpha: t.alpha * 0.84) ?? t)
        fillLayer.colors = [start, t]
    }

    /// A bounds change keeps the glide's progress: the model width follows the new bounds and the running animation is
    /// re-added with the same normalised from/to and its original start time.
    override func layout() {
        super.layout()
        withoutActions {
            placeTrack()
            guard let f = target, !fillLayer.isHidden else { return }
            let w = bounds.width
            fillLayer.bounds = CGRect(x: 0, y: 0, width: f * w, height: bounds.height)
            if let g = glide, animated, now() < g.begin + 0.45 {
                addGlide(fillLayer, "bounds.size.width", from: g.fromNorm * w, to: g.toNorm * w, duration: 0.45,
                         curve: CubicBezierCurve.tick.timingFunction, begin: g.begin)
            } else {
                glide = nil
            }
        }
    }
}
