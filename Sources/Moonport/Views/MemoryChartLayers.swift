// Views/MemoryChartLayers.swift
// MEMORY-PAGE-DESIGN S2/S3: the Memory overview's marks as CoreAnimation layers (`gpu-per-frame`). Paths come from the
// pure geometry in Engine/MemoryChartGeometry.swift. S3 adds explicit, interruptible Core Animation glides on top: a
// data change glides from the presented state, a bounds change never restarts it. The hosts own no timers, display
// links or tracking areas, and a settled host holds no animation key (`no-unseen-work`); a glide is finite (<= 0.45 s).

import AppKit
import SwiftUI

/// Implicit-animation off switch for every sublayer of the hosts below (D11: no animation code in S2).
func memoryNoActions() -> [String: CAAction] { [
    "bounds": NSNull(), "position": NSNull(), "path": NSNull(), "contents": NSNull(), "transform": NSNull(),
    "colors": NSNull(), "backgroundColor": NSNull(), "hidden": NSNull(), "frame": NSNull(),
    "fillColor": NSNull(), "strokeColor": NSNull(), "borderColor": NSNull(), "opacity": NSNull(),
] }

/// A finite proposal as the size (the same rule as the shared bar renderer): the marks take what the parent offers.
private func memoryFinite(_ proposal: ProposedViewSize) -> CGSize {
    func f(_ v: CGFloat?) -> CGFloat { guard let v, v.isFinite else { return 0 }; return v }
    return CGSize(width: f(proposal.width), height: f(proposal.height))
}

/// Shared shell of the three hosts: flipped, layer-backed, never hit, appearance-aware.
class MemoryLayerHostView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// The clock of every glide (`CACurrentMediaTime`); tests replace it.
    var now: () -> CFTimeInterval = CACurrentMediaTime
    /// False until the first configure has run: the first apply never glides.
    var hasApplied = false

    /// Every layer that needs `contentsScale`.
    var scaledLayers: [CALayer] { [] }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Re-resolves every colour for the current appearance. Overridden by the hosts.
    func resolveColours() {}

    final func resolved(_ colour: Color) -> CGColor { ds3Resolve(colour, in: effectiveAppearance) }

    final func updateScale() {
        let scale = window?.backingScaleFactor ?? 2   // offscreen snapshots have no window and render at 2x
        for l in scaledLayers { l.contentsScale = scale }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        withoutActions { resolveColours() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateScale()
    }

    final func withoutActions(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    /// One finite, self-removing animation keyed by its key path (re-adding the key replaces the running one).
    final func addGlide(_ layer: CALayer, _ keyPath: String, from: Any, to: Any, duration: Double,
                        curve: CAMediaTimingFunction, begin: CFTimeInterval) {
        let a = CABasicAnimation(keyPath: keyPath)
        a.fromValue = from
        a.toValue = to
        a.duration = duration
        a.timingFunction = curve
        a.beginTime = begin
        a.fillMode = .removed
        a.isRemovedOnCompletion = true
        a.repeatCount = 0
        layer.add(a, forKey: keyPath)
    }

    /// Reduce Motion (or a frozen fixture): every running animation of this host's layers goes.
    final func removeAllGlides() {
        var stack: [CALayer] = [layer].compactMap { $0 }
        while let l = stack.popLast() {
            l.removeAllAnimations()
            stack.append(contentsOf: l.sublayers ?? [])
            if let m = l.mask { stack.append(m) }
        }
    }
}

// MARK: - Ring

struct MemoryRingLayer: NSViewRepresentable {
    var fractions: [Double]
    var colours: [Color]
    var leaderColour: Color
    var showLeaders: Bool
    var active: MemorySegmentKey? = nil
    var dim = false
    var markerColour: Color = .clear
    var animated = false
    var driver: MemoryRingDriver? = nil

    func makeNSView(context: Context) -> MemoryRingLayerView {
        let v = MemoryRingLayerView()
        configure(v)
        driver?.view = v
        return v
    }

    func updateNSView(_ v: MemoryRingLayerView, context: Context) {
        configure(v)
        driver?.view = v
    }

    private func configure(_ v: MemoryRingLayerView) {
        v.configure(fractions: fractions, colours: colours, leaderColour: leaderColour, showLeaders: showLeaders,
                    active: active, dim: dim, markerColour: markerColour, animated: animated)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MemoryRingLayerView, context: Context) -> CGSize? {
        memoryFinite(proposal)
    }
}

final class MemoryRingLayerView: MemoryLayerHostView {
    /// Reference 248×248 frame, scaled to the view by one container transform (D5).
    let container = CALayer()
    /// One wedge layer per segment, `MemorySegmentKey.allCases` order.
    let wedgeLayers: [CAShapeLayer] = MemorySegmentKey.allCases.map { _ in CAShapeLayer() }
    let leaderLayer = CAShapeLayer()
    /// Rotates about the ring centre; `needle` is the dot on the ring edge (radius 113 at rotation 0 = 12 o'clock).
    let needleHolder = CALayer()
    let needle = CAShapeLayer()

    private var fractions: [Double] = []
    private var colours: [Color] = []
    private var leaderColour: Color = .clear
    private var showLeaders = false
    private var wedges: [MemoryRingGeometry.Wedge?] = []
    private var active: MemorySegmentKey?
    private var dim = false
    private var markerColour: Color = .clear
    private var animated = false
    /// The running tick: wedges animate from slot vector `from` to `to` over 0.45 s starting at `begin`.
    private var glide: (from: [Double], to: [Double], begin: CFTimeInterval)?
    private var scrubAngle: Double?
    private var needleAngle = 0.0
    private var needleVisible = false

    override var scaledLayers: [CALayer] { [container, leaderLayer, needleHolder, needle] + wedgeLayers }

    override init(frame: NSRect) {
        super.init(frame: frame)
        container.actions = memoryNoActions()
        container.anchorPoint = .zero
        container.bounds = CGRect(x: 0, y: 0, width: MemoryRingGeometry.size, height: MemoryRingGeometry.size)
        container.position = .zero
        for s in wedgeLayers {
            s.actions = memoryNoActions()
            s.strokeColor = nil
            s.isHidden = true
            container.addSublayer(s)
        }
        leaderLayer.actions = memoryNoActions()
        leaderLayer.fillColor = nil
        leaderLayer.lineWidth = 1
        leaderLayer.lineCap = .round
        leaderLayer.isHidden = true
        container.addSublayer(leaderLayer)
        needleHolder.actions = memoryNoActions()
        needleHolder.bounds = container.bounds
        needleHolder.position = CGPoint(x: 124, y: 124)
        needleHolder.opacity = 0
        needle.actions = memoryNoActions()
        needle.lineWidth = 1.5
        needle.path = CGPath(ellipseIn: CGRect(x: 124 - 3.6, y: 11 - 3.6, width: 7.2, height: 7.2), transform: nil)
        needleHolder.addSublayer(needle)
        container.addSublayer(needleHolder)
        layer?.addSublayer(container)
        updateScale()
    }

    // MARK: Configure

    func configure(fractions: [Double], colours: [Color], leaderColour: Color, showLeaders: Bool,
                   active: MemorySegmentKey? = nil, dim: Bool = false, markerColour: Color = .clear,
                   animated: Bool = false) {
        withoutActions {
            self.animated = animated
            if !animated {
                removeAllGlides()
                glide = nil
            }
            let hotChanged = self.active != active
            self.active = active
            self.dim = dim
            self.markerColour = markerColour
            let dataChanged = self.fractions != fractions || wedges.isEmpty
            let leadersChanged = self.showLeaders != showLeaders
            self.showLeaders = showLeaders
            var dataGlides = false
            if dataChanged {
                let from = presentedSlots()
                let to = MemoryRingGeometry.slots(fractions: fractions)
                self.fractions = fractions
                wedges = MemoryRingGeometry.wedges(slots: to)
                if animated, hasApplied, !from.isEmpty,
                   MemoryRingMotion.displayDelta(from: from, to: to, frameWidth: bounds.width) >= 1 {
                    startGlide(from: from, to: to)
                    dataGlides = true
                } else {
                    snapPaths()
                }
            }
            if dataChanged || leadersChanged { rebuildLeaders() }
            self.colours = colours
            self.leaderColour = leaderColour
            // A data change that snaps (under one point, or no glide possible) moves the hot wedge and the needle
            // with it: no animation keys on a tick meant to snap.
            let snapsWithData = dataChanged && !dataGlides
            applyHot(hotChanged: hotChanged, snap: snapsWithData)
            applyDim()
            placeNeedle(duration: dataChanged ? 0.45 : 0.19, curve: dataChanged ? .tick : .canvasOut,
                        snap: snapsWithData)
            resolveColours()
            hasApplied = true
        }
        updateScale()
    }

    /// The slot angles on screen now: analytic from the stored glide (a path cannot be turned back into angles).
    func presentedSlots() -> [Double] {
        if let g = glide {
            let elapsed = now() - g.begin
            if elapsed < MemoryRingMotion.duration {
                return MemoryRingMotion.presented(from: g.from, to: g.to, elapsed: max(0, elapsed))
            }
        }
        return MemoryRingGeometry.slots(fractions: fractions)
    }

    private func snapPaths() {
        glide = nil
        for (i, s) in wedgeLayers.enumerated() {
            s.removeAnimation(forKey: "path")
            if i < wedges.count, let w = wedges[i] {
                s.path = MemoryRingGeometry.path(w)
                s.isHidden = false
            } else {
                s.path = nil
                s.isHidden = true
            }
        }
    }

    /// One path keyframe animation per wedge, 31 values sampled from the eased tick. Every keyframe is a full ring, so
    /// neighbouring wedges share their boundary at every sample.
    private func startGlide(from: [Double], to: [Double]) {
        let begin = now()
        let sets = MemoryRingMotion.keyframeSlots(from: from, to: to)
        let wedgeSets = sets.map { MemoryRingGeometry.wedges(slots: $0) }
        let boundarySets = sets.map { MemoryRingGeometry.boundaries(slots: $0) }
        for (i, s) in wedgeLayers.enumerated() {
            if wedgeSets.allSatisfy({ i >= $0.count || $0[i] == nil }) {
                s.removeAnimation(forKey: "path")
                s.path = nil
                s.isHidden = true
                continue
            }
            let values: [CGPath] = wedgeSets.indices.map { k in
                if i < wedgeSets[k].count, let w = wedgeSets[k][i] { return MemoryRingGeometry.path(w) }
                return MemoryRingGeometry.collapsedPath(angle: i < boundarySets[k].count ? boundarySets[k][i] : 0)
            }
            s.isHidden = false
            s.path = values[values.count - 1]
            let a = CAKeyframeAnimation(keyPath: "path")
            a.values = values
            a.keyTimes = values.indices.map { NSNumber(value: Double($0) / Double(values.count - 1)) }
            a.calculationMode = .linear
            a.timingFunction = CAMediaTimingFunction(name: .linear)
            a.duration = MemoryRingMotion.duration
            a.beginTime = begin
            a.fillMode = .removed
            a.isRemovedOnCompletion = true
            a.repeatCount = 0
            s.add(a, forKey: "path")
        }
        glide = (from, to, begin)
    }

    private func rebuildLeaders() {
        let leaders = CGMutablePath()
        if showLeaders {
            for case let w? in wedges {
                let k = MemoryRingGeometry.key(w)
                guard k.outside else { continue }
                let l = MemoryRingGeometry.leader(w)
                leaders.move(to: l.from)
                leaders.addLine(to: l.to)
            }
        }
        leaderLayer.path = leaders.isEmpty ? nil : leaders
        leaderLayer.isHidden = leaders.isEmpty
    }

    // MARK: Hot wedge, dim, needle

    private func bisector(of key: MemorySegmentKey?) -> Double? {
        guard let key, let i = MemorySegmentKey.allCases.firstIndex(of: key), i < wedges.count,
              let w = wedges[i] else { return nil }
        return w.start + w.span / 2
    }

    private func hotTransform(_ i: Int) -> CATransform3D {
        guard let key = active, MemorySegmentKey.allCases[i] == key, let bis = bisector(of: key) else {
            return CATransform3DIdentity
        }
        return CATransform3DMakeTranslation(CGFloat(2.2 * sin(bis)), CGFloat(-2.2 * cos(bis)), 0)
    }

    private func applyHot(hotChanged: Bool, snap: Bool = false) {
        for (i, s) in wedgeLayers.enumerated() {
            let target = hotTransform(i)
            let model = s.transform
            guard !CATransform3DEqualToTransform(model, target) else { continue }
            s.transform = target
            guard animated, hasApplied, !snap else { s.removeAnimation(forKey: "transform"); continue }
            let from = s.presentation()?.transform ?? model
            let curve: CubicBezierCurve = hotChanged ? .pressSpring : .tick
            addGlide(s, "transform", from: NSValue(caTransform3D: from), to: NSValue(caTransform3D: target),
                     duration: 0.45, curve: curve.timingFunction, begin: now())
        }
    }

    private func applyDim() {
        for (i, s) in wedgeLayers.enumerated() {
            let target: Float = dim && MemorySegmentKey.allCases[i] != active ? 0.68 : 1
            guard s.opacity != target else { continue }
            let from = s.presentation()?.opacity ?? s.opacity
            s.opacity = target
            if animated, hasApplied {
                addGlide(s, "opacity", from: from, to: target, duration: 0.12,
                         curve: CAMediaTimingFunction(name: .easeOut), begin: now())
            } else {
                s.removeAnimation(forKey: "opacity")
            }
        }
    }

    /// Pointer angle over the ring band, nil when the pointer is elsewhere (Reduce Motion still follows it).
    func setScrub(_ angle: Double?) {
        scrubAngle = angle
        withoutActions { placeNeedle(duration: 0.19, curve: .canvasOut) }
    }

    private func placeNeedle(duration: Double, curve: CubicBezierCurve, snap: Bool = false) {
        let target: Double? = bisector(of: active).map { scrubAngle ?? $0 }
        guard let target else {
            guard needleVisible else { return }
            needleVisible = false
            let from = needleHolder.presentation()?.opacity ?? needleHolder.opacity
            needleHolder.opacity = 0
            if animated {
                addGlide(needleHolder, "opacity", from: from, to: Float(0), duration: 0.12,
                         curve: CAMediaTimingFunction(name: .easeOut), begin: now())
            } else {
                needleHolder.removeAnimation(forKey: "opacity")
            }
            return
        }
        if !needleVisible {
            needleVisible = true
            needleAngle = target
            needleHolder.removeAnimation(forKey: "opacity")
            needleHolder.removeAnimation(forKey: "transform.rotation.z")
            needleHolder.opacity = 1
            needleHolder.transform = CATransform3DMakeRotation(CGFloat(target), 0, 0, 1)
            return
        }
        // The same direction (a full turn apart counts as the same): nothing to move.
        guard abs(remainder(target - needleAngle, 2 * Double.pi)) > 1e-9 else { return }
        if animated, !snap {
            let presented = needleHolder.presentation()?.value(forKeyPath: "transform.rotation.z") as? Double
            let from = presented ?? needleAngle
            let to = from + remainder(target - from, 2 * Double.pi)
            addGlide(needleHolder, "transform.rotation.z", from: from, to: to, duration: duration,
                     curve: curve.timingFunction, begin: now())
        } else {
            needleHolder.removeAnimation(forKey: "transform.rotation.z")
        }
        needleAngle = target
        needleHolder.transform = CATransform3DMakeRotation(CGFloat(target), 0, 0, 1)
    }

    override func resolveColours() {
        for (i, s) in wedgeLayers.enumerated() where i < colours.count {
            s.fillColor = resolved(colours[i])
        }
        leaderLayer.strokeColor = resolved(leaderColour)
        needle.fillColor = resolved(markerColour)
        needle.strokeColor = resolved(DS3.glassStrong).copy(alpha: 1)
    }

    override func layout() {
        super.layout()
        withoutActions {
            container.setAffineTransform(CGAffineTransform(scaleX: bounds.width / MemoryRingGeometry.size,
                                                           y: bounds.width / MemoryRingGeometry.size))
        }
    }
}

// MARK: - Spectrum

struct MemorySpectrumLayer: NSViewRepresentable {
    var fractions: [Double]
    var ceiling: Double
    var colours: [Color]
    var solid: Bool
    var guideColour: Color
    var active: MemorySegmentKey? = nil
    var dim = false
    var markerColour: Color = .clear
    var animated = false

    func makeNSView(context: Context) -> MemorySpectrumLayerView {
        let v = MemorySpectrumLayerView()
        configure(v)
        return v
    }

    func updateNSView(_ v: MemorySpectrumLayerView, context: Context) { configure(v) }

    private func configure(_ v: MemorySpectrumLayerView) {
        v.configure(fractions: fractions, ceiling: ceiling, colours: colours, solid: solid, guideColour: guideColour,
                    active: active, dim: dim, markerColour: markerColour, animated: animated)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MemorySpectrumLayerView, context: Context) -> CGSize? {
        memoryFinite(proposal)
    }
}

final class MemorySpectrumLayerView: MemoryLayerHostView {
    /// The plot's height, read from the host's own bounds (the layout proposes `plotHeight + 24`, so this reads what it
    /// was given and feeds nothing back): 144 unless the viewport stretched the Spectrum to the Ring's height (C4.2).
    private var plotHeight: CGFloat {
        max(MemorySpectrumGeometry.basePlotHeight, bounds.height - MemorySpectrumGeometry.hostInset)
    }
    /// Host height: baseline at its bottom (y 168 for the 144 pt plot), guides at 24, 24 + P / 2, 24 + P (D6). The
    /// layout places the host at `top - 24`.
    private var hostHeight: CGFloat { memorySpectrumHostHeight(plotHeight: plotHeight) }
    /// The bar masks are as tall as the plot's top plus the plot: the baseline's distance from the top margin line.
    private var maskHeight: CGFloat { MemorySpectrumGeometry.plotTop + plotHeight }
    /// Plot height the heights, guides and marker were last placed for: a change re-places them and snaps the bars.
    private var placedPlotHeight: CGFloat?

    let guideLayers: [CALayer] = (0..<3).map { _ in CALayer() }
    /// Per segment: one gradient layer anchored at the bottom, clipped to its bounds, shaped by a tall static mask
    /// whose squircle top corners ride on the layer's top edge (D5). It animates on `bounds.size.height`.
    let bars: [CAGradientLayer] = MemorySegmentKey.allCases.map { _ in CAGradientLayer() }
    let masks: [CAShapeLayer] = MemorySegmentKey.allCases.map { _ in CAShapeLayer() }
    /// Guide marker: a 2 pt line with a foot dot, centred on the active column.
    let focusLayer = CALayer()
    let focusLine = CAGradientLayer()
    let focusDot = CAShapeLayer()

    private var fractions: [Double] = []
    private var ceiling = 0.5
    private var colours: [Color] = []
    private var solid = false
    private var guideColour: Color = .clear
    private var active: MemorySegmentKey?
    private var dim = false
    private var markerColour: Color = .clear
    private var animated = false
    private var appliedHeights: (fractions: [Double], ceiling: Double)?
    /// The running height glide of each bar (nil = none): analytic, like the ring's, so a retarget starts from the
    /// value on screen and tests can read it without a presentation layer.
    private var heightGlides: [(from: CGFloat, to: CGFloat, begin: CFTimeInterval)?] = Array(repeating: nil, count: 6)
    private var markerVisible = false
    /// Bar width the six mask paths were built for: hover and pin updates keep the paths.
    private var maskWidth: CGFloat?
    private var maskPathHeight: CGFloat?
    /// Width of the last layout pass: only a width change moves the marker (and ends its glide).
    private var laidOutWidth: CGFloat?

    override var scaledLayers: [CALayer] { guideLayers + bars + masks + [focusLayer, focusLine, focusDot] }

    override init(frame: NSRect) {
        super.init(frame: frame)
        for g in guideLayers { g.actions = memoryNoActions(); layer?.addSublayer(g) }
        for i in bars.indices {
            let g = bars[i], m = masks[i]
            g.actions = memoryNoActions()
            m.actions = memoryNoActions()
            g.anchorPoint = CGPoint(x: 0.5, y: 1)
            g.masksToBounds = true
            g.isHidden = true
            g.startPoint = CGPoint(x: 0.5, y: 0)
            g.endPoint = CGPoint(x: 0.5, y: 1)
            m.fillColor = CGColor(gray: 0, alpha: 1)
            g.mask = m
            layer?.addSublayer(g)
        }
        focusLayer.actions = memoryNoActions()
        focusLayer.anchorPoint = CGPoint(x: 0.5, y: 0)
        focusLayer.bounds = CGRect(x: 0, y: 0, width: 6, height: hostHeight)
        focusLayer.position = CGPoint(x: 0, y: 0)
        focusLayer.opacity = 0
        focusLine.actions = memoryNoActions()
        focusLine.frame = CGRect(x: 2, y: MemorySpectrumGeometry.hostInset, width: 2, height: plotHeight)
        focusLine.startPoint = CGPoint(x: 0.5, y: 0)
        focusLine.endPoint = CGPoint(x: 0.5, y: 1)
        focusLine.locations = [0, 0.2, 1]
        focusDot.actions = memoryNoActions()
        focusDot.path = CGPath(ellipseIn: CGRect(x: 0, y: hostHeight - 3, width: 6, height: 6), transform: nil)
        focusLayer.addSublayer(focusLine)
        focusLayer.addSublayer(focusDot)
        layer?.addSublayer(focusLayer)
        updateScale()
    }

    // MARK: Configure

    func configure(fractions: [Double], ceiling: Double, colours: [Color], solid: Bool, guideColour: Color,
                   active: MemorySegmentKey? = nil, dim: Bool = false, markerColour: Color = .clear,
                   animated: Bool = false) {
        withoutActions {
            self.animated = animated
            if !animated {
                removeAllGlides()
                heightGlides = Array(repeating: nil, count: bars.count)
            }
            self.fractions = fractions
            self.ceiling = ceiling
            self.colours = colours
            self.solid = solid
            self.guideColour = guideColour
            self.active = active
            self.dim = dim
            self.markerColour = markerColour
            placeStatic(moveMarker: false)
            if appliedHeights?.fractions != fractions || appliedHeights?.ceiling != ceiling {
                appliedHeights = (fractions, ceiling)
                applyHeights()
            }
            applyDim()
            placeMarker()
            resolveColours()
            hasApplied = true
        }
        updateScale()
    }

    private var geometry: MemorySpectrumGeometry {
        MemorySpectrumGeometry(width: bounds.width, fractions: fractions, ceiling: ceiling, plotHeight: plotHeight)
    }

    /// Width-dependent placement: guides, bar x and width, masks, marker x. Never touches heights, so a live resize does
    /// not restart or jump a running height glide (R4).
    private func placeStatic(moveMarker: Bool) {
        let geo = geometry
        let w = bounds.width
        let dy = MemorySpectrumGeometry.hostInset - geo.top
        placePlotHeight()
        for (k, g) in guideLayers.enumerated() {
            g.frame = CGRect(x: 38, y: geo.guideY[k] + dy, width: max(0, w - 38), height: 1)
        }
        let bw = geo.barWidth
        for i in bars.indices {
            let bar = bars[i]
            bar.position = CGPoint(x: geo.laneX(i) + geo.laneWidth / 2, y: hostHeight)
            bar.bounds = CGRect(x: 0, y: 0, width: bw, height: bar.bounds.height)
            masks[i].frame = CGRect(x: 0, y: 0, width: bw, height: maskHeight)
            if maskWidth != bw || maskPathHeight != maskHeight {
                masks[i].path = MemorySpectrumGeometry.barPath(width: bw, height: maskHeight)
            }
        }
        maskWidth = bw
        maskPathHeight = maskHeight
        if moveMarker, let k = active, let i = MemorySegmentKey.allCases.firstIndex(of: k), markerVisible {
            // A running glide ends at the old x and would then jump to this model value: a resize replaces it.
            focusLayer.removeAnimation(forKey: "position.x")
            focusLayer.position.x = geo.laneX(i) + geo.laneWidth / 2
        }
    }

    /// A new plot height (the card was resized, so the Ring's height moved): the marker line and dot follow it and the
    /// bars jump to their heights for it. Never a glide: the bars' own targets moved, not the data.
    private func placePlotHeight() {
        let P = plotHeight
        guard placedPlotHeight != P else { return }
        let first = placedPlotHeight == nil
        placedPlotHeight = P
        focusLayer.bounds = CGRect(x: 0, y: 0, width: 6, height: hostHeight)
        focusLine.frame = CGRect(x: 2, y: MemorySpectrumGeometry.hostInset, width: 2, height: P)
        focusDot.path = CGPath(ellipseIn: CGRect(x: 0, y: hostHeight - 3, width: 6, height: 6), transform: nil)
        if !first, appliedHeights != nil { applyHeights(snap: true) }
    }

    /// The bar heights on screen now.
    func presentedHeights() -> [CGFloat] {
        bars.indices.map { i in
            if let g = heightGlides[i] {
                let elapsed = now() - g.begin
                if elapsed < MemoryRingMotion.duration {
                    return g.from + (g.to - g.from) * CGFloat(CubicBezierCurve.tick.value(at: max(0, elapsed) / MemoryRingMotion.duration))
                }
            }
            return bars[i].isHidden ? 0 : bars[i].bounds.height
        }
    }

    /// Data or ceiling change: bars glide from their presented height, 0.45 s on the tick curve.
    private func applyHeights(snap: Bool = false) {
        let geo = geometry
        let targets: [CGFloat] = bars.indices.map { $0 < geo.bars.count ? (geo.bars[$0]?.height ?? 0) : 0 }
        let shown = presentedHeights()
        let glide = !snap && animated && hasApplied && zip(shown, targets).contains { abs($0 - $1) >= 1 }
        let begin = now()
        for (i, bar) in bars.enumerated() {
            let t = targets[i]
            let bw = bar.bounds.width
            if glide, abs(shown[i] - t) >= 1 {
                bar.isHidden = false
                bar.bounds = CGRect(x: 0, y: 0, width: bw, height: t)
                addGlide(bar, "bounds.size.height", from: shown[i], to: t, duration: 0.45,
                         curve: CubicBezierCurve.tick.timingFunction, begin: begin)
                heightGlides[i] = (shown[i], t, begin)
            } else {
                heightGlides[i] = nil
                bar.removeAnimation(forKey: "bounds.size.height")
                bar.isHidden = t <= 0
                bar.bounds = CGRect(x: 0, y: 0, width: bw, height: t)
            }
        }
    }

    private func applyDim() {
        for (i, bar) in bars.enumerated() {
            let target: Float = dim && MemorySegmentKey.allCases[i] != active ? 0.65 : 1
            guard bar.opacity != target else { continue }
            let from = bar.presentation()?.opacity ?? bar.opacity
            bar.opacity = target
            if animated, hasApplied {
                addGlide(bar, "opacity", from: from, to: target, duration: 0.12,
                         curve: CAMediaTimingFunction(name: .easeOut), begin: now())
            } else {
                bar.removeAnimation(forKey: "opacity")
            }
        }
    }

    private func placeMarker() {
        let geo = geometry
        let i = active.flatMap { MemorySegmentKey.allCases.firstIndex(of: $0) }
        let hasBar = i.map { $0 < geo.bars.count && geo.bars[$0] != nil } ?? false
        if let i, hasBar {
            let x = geo.laneX(i) + geo.laneWidth / 2
            if !markerVisible {
                markerVisible = true
                focusLayer.removeAnimation(forKey: "opacity")
                focusLayer.removeAnimation(forKey: "position.x")
                focusLayer.opacity = 1
                focusLayer.position.x = x
            } else if abs(focusLayer.position.x - x) > 1e-6 {
                let from = focusLayer.presentation()?.position.x ?? focusLayer.position.x
                focusLayer.position.x = x
                if animated {
                    addGlide(focusLayer, "position.x", from: from, to: x, duration: 0.19,
                             curve: CubicBezierCurve.canvasOut.timingFunction, begin: now())
                } else {
                    focusLayer.removeAnimation(forKey: "position.x")
                }
            }
        } else if markerVisible {
            markerVisible = false
            let from = focusLayer.presentation()?.opacity ?? focusLayer.opacity
            focusLayer.opacity = 0
            if animated {
                addGlide(focusLayer, "opacity", from: from, to: Float(0), duration: 0.12,
                         curve: CAMediaTimingFunction(name: .easeOut), begin: now())
            } else {
                focusLayer.removeAnimation(forKey: "opacity")
            }
        }
    }

    override func resolveColours() {
        for g in guideLayers { g.backgroundColor = resolved(guideColour) }
        for i in bars.indices where i < colours.count {
            let tone = resolved(colours[i])
            let faded = solid ? tone : (tone.copy(alpha: tone.alpha * 0.65) ?? tone)
            bars[i].colors = [tone, faded]
        }
        let marker = resolved(markerColour)
        let soft = marker.copy(alpha: marker.alpha * 0.4) ?? marker
        focusLine.colors = [marker.copy(alpha: 0) ?? marker, soft, soft]
        focusDot.fillColor = marker
    }

    override func layout() {
        super.layout()
        withoutActions {
            // A pass at the same width (needsLayout, a sibling change) must not cut a running marker glide short.
            let widthChanged = laidOutWidth != bounds.width
            laidOutWidth = bounds.width
            placeStatic(moveMarker: widthChanged)
        }
    }
}
