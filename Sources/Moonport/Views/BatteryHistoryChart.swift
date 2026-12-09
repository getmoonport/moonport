// Views/BatteryHistoryChart.swift
// BATTERY-PAGE-DESIGN: the monthly capacity line chart of the Battery in use card. The static layer (grid, month
// guides, area, curve, single dots) is one `Canvas` drawn per data or size change; the inspection (guide, marker,
// tooltip) is the History page's hover layer (`HistoryHoverLayer`, D27), which owns the pointer. Keyboard inspection
// drives the same layer through `pinnedIndex`.

import SwiftUI

struct BatteryHistoryChart: View {
    let model: BatteryHistoryModel
    /// Reports whether a month is being inspected (the card hides its last-month readout meanwhile).
    var onInspecting: (Bool) -> Void = { _ in }
    /// The month the layer shows (pointer or keyboard), reported by the layer.
    @State private var hovered: Int?
    /// The keyboard selection handed to the layer; nil when the keyboard is not driving.
    @State private var pinned: Int?
    @FocusState private var focused: Bool
    /// The Battery page's motion scope (Reduce Motion, frozen, paused): the hover layer plays no transition without it.
    @Environment(\.batteryMotion) private var motion

    private enum Layout {
        static let gutter: CGFloat = 37
        static let top: CGFloat = 6
        static let field: CGFloat = 76
        static let margin: CGFloat = 3
        static let datesGap: CGFloat = 5
        static let dates: CGFloat = 17
        static var height: CGFloat { top + field + datesGap + dates }
    }

    /// `inspectionOverride` is the snapshot-only initial inspection.
    init(model: BatteryHistoryModel, inspectionOverride: Int? = nil, onInspecting: @escaping (Bool) -> Void = { _ in }) {
        self.model = model
        self.onInspecting = onInspecting
        _hovered = State(initialValue: inspectionOverride)
        _pinned = State(initialValue: inspectionOverride)
    }

    private func px(_ x: Double, _ fieldWidth: CGFloat) -> CGFloat {
        Layout.margin + CGFloat(x) * max(fieldWidth - 2 * Layout.margin, 0)
    }

    /// An inspected index outside the points (the history shrank under a stale selection) is no selection.
    nonisolated static func validIndex(_ i: Int?, count: Int) -> Int? {
        guard let i, (0..<count).contains(i) else { return nil }
        return i
    }

    private var valid: Int? { Self.validIndex(hovered, count: model.points.count) }

    private func summary(_ i: Int?) -> String {
        guard !model.points.isEmpty else { return "" }
        let p = model.points[Self.validIndex(i, count: model.points.count) ?? model.points.count - 1]
        return p.fullMonth + " · " + p.valueText
    }

    /// The layer's geometry in the chart's own space: the plot is the field rect, each month sits at its pixel x / y.
    private func hoverFrame(_ fieldWidth: CGFloat) -> HistoryHoverFrame {
        HistoryHoverFrame(plot: CGRect(x: 0, y: Layout.top, width: fieldWidth, height: Layout.field),
                          xs: model.points.map { px($0.x, fieldWidth) },
                          ys: model.points.map { Layout.top + CGFloat($0.y) * Layout.field })
    }

    /// The layer reports the shown month. While the keyboard drives (pinned or focused), a pointer move re-pins to it so
    /// that the pointer leaving brings back the last shown month (last input wins).
    private func hoverChanged(_ i: Int?) {
        hovered = i
        if let i, pinned != nil || focused { pinned = i }
    }

    var body: some View {
        GeometryReader { g in
            let fieldW = max(g.size.width - Layout.gutter, 0)
            ZStack(alignment: .topLeading) {
                BatteryHistoryStaticLayer(model: model, inspected: valid)
                    .frame(width: g.size.width, height: Layout.height)
                HistoryHoverLayer(frame: hoverFrame(fieldW), texts: model.points.map { HistoryHoverText(date: $0.fullMonth, value: $0.valueText) },
                                  reduceMotion: !motion, pinnedIndex: pinned, onHoverChange: hoverChanged)
                    .frame(width: g.size.width, height: Layout.height)
            }
            .frame(width: g.size.width, height: Layout.height, alignment: .topLeading)
            .overlay {
                if focused {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS3.accentInk, lineWidth: 2)
                        .padding(-2).allowsHitTesting(false)
                }
            }
        }
        .frame(height: Layout.height)
        .focusable(interactions: .activate)
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .home, .end]) { press in
            guard !model.points.isEmpty else { return .ignored }
            let last = model.points.count - 1
            let current = valid ?? last
            let next: Int
            switch press.key {
            case .leftArrow: next = max(current - 1, 0)
            case .rightArrow: next = min(current + 1, last)
            case .home: next = 0
            default: next = last
            }
            pinned = next
            hovered = next
            AccessibilityNotification.Announcement(summary(next)).post()
            return .handled
        }
        // Focus keeps the month already inspected by the pointer, so the pointer leaving does not drop it.
        .onChange(of: focused) { _, now in pinned = now ? valid : nil }
        // The hover layer re-selects under a resting pointer after a refresh and reports its final month itself.
        .onChange(of: model.points) { pinned = nil }
        .onChange(of: valid != nil) { _, now in onInspecting(now) }
        .onDisappear { hovered = nil; pinned = nil; onInspecting(false) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L.batCapacityHistory)
        .accessibilityHint(L.batTrendKeyboard)
        .accessibilityValue(summary(valid))
        .accessibilityChildren {
            VStack {
                ForEach(Array(model.points.enumerated()), id: \.offset) { _, p in Text(p.fullMonth + " · " + p.valueText) }
            }
        }
    }
}

// MARK: - Static layer

/// The axis labels and the date row over the grid canvas. `inspected` only changes the weight and colour of the date
/// labels (text); it is not passed to the canvas, which is rebuilt on data or size changes only.
private struct BatteryHistoryStaticLayer: View {
    let model: BatteryHistoryModel
    let inspected: Int?

    private let gutter: CGFloat = 37, top: CGFloat = 6, field: CGFloat = 76, margin: CGFloat = 3

    var body: some View {
        GeometryReader { g in
            let fieldW = max(g.size.width - gutter, 0)
            ZStack(alignment: .topLeading) {
                BatteryHistoryCanvas(model: model).equatable()
                    .frame(width: g.size.width, height: top + field)
                // Axis labels
                ForEach(Array(model.ticks.enumerated()), id: \.offset) { _, t in
                    Text(t.text).font(.system(size: 11)).foregroundStyle(DS3.muted).lineLimit(1)
                        .fixedSize()
                        // The leading edge sits 5 pt from the field whatever the text's width: pad, then centre the frame.
                        .padding(.leading, fieldW + 5)
                        .frame(width: g.size.width, alignment: .leading)
                        .position(x: g.size.width / 2, y: top + CGFloat(t.y) * field)
                }
                BatteryDateLabels(fractions: model.points.map { Double(margin + CGFloat($0.x) * max(fieldW - 2 * margin, 0)) },
                                  fieldWidth: fieldW) {
                    ForEach(Array(model.points.enumerated()), id: \.offset) { i, p in
                        Text(p.shortMonth).font(.system(size: 10.5, weight: inspected == i ? .bold : .regular))
                            .foregroundStyle(inspected == i ? DS3.ink : DS3.muted).lineLimit(1).fixedSize()
                    }
                }
                .frame(width: fieldW, height: 17)
                .offset(y: top + field + 5)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Grid, month guides, area, curve and single-month dots.
private struct BatteryHistoryCanvas: View, Equatable {
    let model: BatteryHistoryModel

    private let gutter: CGFloat = 37, top: CGFloat = 6, field: CGFloat = 76, margin: CGFloat = 3

    var body: some View {
        let accent = DS3.accent, line = DS3.line, strong = DS3.lineStrong, ring = DS3.overlaySolid
        Canvas { ctx, size in
                    let w = max(size.width - gutter, 0)
                    func point(_ p: BatteryHistoryPoint) -> CGPoint {
                        CGPoint(x: margin + CGFloat(p.x) * max(w - 2 * margin, 0), y: top + CGFloat(p.y) * field)
                    }
                    for t in model.ticks {
                        var l = Path()
                        let y = top + CGFloat(t.y) * field
                        l.move(to: CGPoint(x: 0, y: y)); l.addLine(to: CGPoint(x: w, y: y))
                        ctx.stroke(l, with: .color(line), lineWidth: 1)
                    }
                    for p in model.points where p.x > 0 && p.x < 1 {
                        var l = Path()
                        let x = point(p).x
                        l.move(to: CGPoint(x: x, y: top)); l.addLine(to: CGPoint(x: x, y: top + field))
                        ctx.stroke(l, with: .color(strong), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    }
                    for run in model.runs where run.count >= 2 {
                        let pts = run.map { point(model.points[$0]) }
                        let curve = Self.monotonePath(pts)
                        var area = curve
                        area.addLine(to: CGPoint(x: pts[pts.count - 1].x, y: top + field))
                        area.addLine(to: CGPoint(x: pts[0].x, y: top + field))
                        area.closeSubpath()
                        ctx.fill(area, with: .linearGradient(
                            Gradient(colors: [accent.opacity(0.42), accent.opacity(0.02)]),
                            startPoint: CGPoint(x: 0, y: top), endPoint: CGPoint(x: 0, y: top + field)))
                        ctx.stroke(curve, with: .color(accent), style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                    }
                    for p in model.points where p.single {
                        let c = point(p)
                        // 9 pt dot, 2 pt ring (13 pt), 6 pt halo beyond the dot (21 pt): the same as the hover marker.
                        ctx.fill(Path(ellipseIn: CGRect(x: c.x - 10.5, y: c.y - 10.5, width: 21, height: 21)), with: .color(accent.opacity(0.22)))
                        ctx.fill(Path(ellipseIn: CGRect(x: c.x - 6.5, y: c.y - 6.5, width: 13, height: 13)), with: .color(ring))
                        ctx.fill(Path(ellipseIn: CGRect(x: c.x - 4.5, y: c.y - 4.5, width: 9, height: 9)), with: .color(accent))
                    }
                }
    }

    /// Monotone cubic through `pts` (the mockup's `trendPath`): end tangents are the end slopes, inner tangents are zero at
    /// a slope sign change and otherwise the smallest of the neighbour slopes and their mean.
    static func monotonePath(_ pts: [CGPoint]) -> Path {
        var path = Path()
        guard let first = pts.first else { return path }
        path.move(to: first)
        guard pts.count > 1 else { return path }
        let n = pts.count
        let s: [CGFloat] = (0..<(n - 1)).map { i in
            let dx = pts[i + 1].x - pts[i].x
            return dx == 0 ? 0 : (pts[i + 1].y - pts[i].y) / dx
        }
        var t = [CGFloat](repeating: 0, count: n)
        t[0] = s[0]; t[n - 1] = s[n - 2]
        if n > 2 {
            for i in 1..<(n - 1) {
                if s[i - 1] * s[i] <= 0 { t[i] = 0 } else {
                    let sign: CGFloat = s[i - 1] < 0 ? -1 : 1
                    t[i] = sign * min(abs(s[i - 1]), abs(s[i]), abs((s[i - 1] + s[i]) / 2))
                }
            }
        }
        for i in 0..<(n - 1) {
            let off = (pts[i + 1].x - pts[i].x) / 3
            path.addCurve(to: pts[i + 1],
                          control1: CGPoint(x: pts[i].x + off, y: pts[i].y + t[i] * off),
                          control2: CGPoint(x: pts[i + 1].x - off, y: pts[i + 1].y - t[i + 1] * off))
        }
        return path
    }
}

/// The date row: the first label's leading edge and the last label's trailing edge sit on their points, the others are
/// centered on theirs.
private struct BatteryDateLabels<Content: View>: View {
    let fractions: [Double]
    let fieldWidth: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View { BatteryDateLayout(positions: fractions) { content() } }
}

private struct BatteryDateLayout: Layout {
    let positions: [Double]   // x of each point in points

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 0, height: subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (i, s) in subviews.enumerated() where i < positions.count {
            let size = s.sizeThatFits(.unspecified)
            let x = positions[i]
            let left: CGFloat = subviews.count == 1 ? x - size.width / 2 : i == 0 ? x : (i == subviews.count - 1 ? x - size.width : x - size.width / 2)
            s.place(at: CGPoint(x: bounds.minX + left, y: bounds.minY), anchor: .topLeading, proposal: ProposedViewSize(size))
        }
    }
}
