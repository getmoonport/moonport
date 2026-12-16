// Views/SocChartCard.swift
// The fixed history lanes and their shared AppKit inspection overlay.
import SwiftUI
import Charts

enum SocChartMode: Hashable, CaseIterable {
    case separate, together
    @MainActor var title: String { self == .separate ? L.socChartSeparate : L.socChartTogether }
}

@MainActor
struct SocChartCard: View {
    let model: AppModel
    var initialHover: Int? = nil

    var body: some View {
        let hasGPU = model.gpuUtil != nil || model.socChartReadiness.hasGPU
        SocCard(title: hasGPU ? L.socChartTitle : L.socChartCPU) {
            SocChartRegion(model: model, initialHover: initialHover, includeGPU: hasGPU)
        }
    }
}

/// An offscreen lane preserves the scroll geometry without observing or preparing the series.
struct SocChartRegion: View {
    let model: AppModel
    var initialHover: Int? = nil
    var seedTopCPU = false
    var pinInitialHover = true
    var mode: SocChartMode = .separate
    let includeGPU: Bool
    var interactions: SocPageInteractions? = nil
    var enabled = true

    @Environment(\.socInScrollViewport) private var scrollViewport
    @Environment(\.macDisplay) private var macDisplay
    @State private var onScreen: Bool?
    @State private var seeded = false

    var body: some View {
        Group {
            if macDisplay.held {
                let _ = macDisplay.access?("chart", true)
                if let series = macDisplay.values?.chart {
                    SocLoadChart(series: series, mode: mode, includeGPU: includeGPU)
                } else {
                    Color.clear.accessibilityHidden(true)
                }
            } else {
                Group {
                    if enabled && (onScreen ?? !scrollViewport) { plot }
                    else { Color.clear.accessibilityHidden(true) }
                }
                .onScrollVisibilityChange(threshold: 0.001) { onScreen = $0 }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: (includeGPU ? SocLoadChart.plotHeight : SocLoadChart.cpuOnlyHeight) + SocLoadChart.stripHeight)
    }

    private var plot: some View {
        macDisplay.access?("chart", false)
        let series = model.socChartSeries
        macDisplay.values?.chart = series
        let seed = seeded ? nil : initialHover ?? (seedTopCPU ? SocChartModel.topCPUIndex(series.hoverSamples) : nil)
        return SocLoadChart(series: series, initialHover: seed, pinInitialHover: pinInitialHover,
                            mode: mode, includeGPU: includeGPU, interactions: interactions,
                            onInitialHover: { seeded = true })
    }
}

struct SocLoadChart: View {
    let series: SocChartSeries
    var initialHover: Int? = nil
    var pinInitialHover = true
    var mode: SocChartMode = .separate
    var includeGPU = true
    var interactions: SocPageInteractions? = nil
    var onInitialHover: () -> Void = {}

    static let gutter: CGFloat = 44
    static let laneHeight: CGFloat = 87
    static let laneGap: CGFloat = 18
    static let cpuOnlyHeight: CGFloat = 135
    static let plotHeight: CGFloat = 192
    static let stripHeight: CGFloat = 26
    static let bodyHeight = plotHeight + stripHeight
    private var chartHeight: CGFloat { includeGPU ? Self.plotHeight : Self.cpuOnlyHeight }
    private var combined: Bool { includeGPU && mode == .together }

    /// Keep isolated samples visible and mark the latest point of each series.
    static func markedPoints(in segments: [SocChartSegment]) -> [SocChartPoint] {
        segments.compactMap { segment in
            guard segment.isDot || segment.id == segments.last?.id else { return nil }
            return segment.points.last
        }
    }

    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.ds3ContrastOverride) private var contrastOverride
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.socReducedMotion) private var fixtureMotion
    @Environment(\.socFrozen) private var frozen
    @Environment(\.socEffectsVisible) private var effectsVisible
    @Environment(\.macDisplay) private var macDisplay
    private var contrast: ColorSchemeContrast { contrastOverride ?? systemContrast }

    var body: some View {
        VStack(spacing: 0) {
            if series.state == .collecting {
                SocWait().frame(height: chartHeight)
            } else if series.state == .unavailable {
                Text(L.socUnavailable).foregroundStyle(DS3.muted)
                    .frame(maxWidth: .infinity).frame(height: chartHeight)
            } else {
                plots
            }
            if series.state != .collecting && series.state != .unavailable {
                timeLabels
            } else {
                Color.clear.frame(height: Self.stripHeight).accessibilityHidden(true)
            }
        }
        .overlay(alignment: .topLeading) {
            if !macDisplay.held && series.state != .collecting && series.state != .unavailable {
                GeometryReader { geometry in
                    let frame = CGRect(x: 0, y: 0, width: max(0, geometry.size.width - Self.gutter), height: chartHeight)
                    SocChartHoverLayer(frame: hoverFrame(in: frame), samples: series.hoverSamples,
                                       reduceMotion: reduceMotion || fixtureMotion, initialHover: initialHover,
                                       pinInitialHover: pinInitialHover, now: series.windowEnd,
                                       includeGPU: includeGPU, interactions: interactions, tracksPointer: effectsVisible,
                                       animatesPointer: effectsVisible && !frozen)
                        .onAppear { if initialHover != nil { onInitialHover() } }
                }
                .frame(height: chartHeight)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("soc-chart")
    }

    private var timeLabels: some View {
        CentredToolbarLayout(spacing: 8) {
            ForEach(series.xLabels, id: \.self) { label in
                Text(label).font(.system(size: 11.5)).foregroundStyle(DS3.muted).monospacedDigit().lineLimit(1)
            }
        }
        .padding(.trailing, Self.gutter)
        .padding(.top, 9)
        .frame(height: Self.stripHeight, alignment: .top)
        .accessibilityHidden(true)
    }

    private var plots: some View {
        let moves = effectsVisible && !reduceMotion && !fixtureMotion && !frozen
        let plot = SocChartPlot(series: series, combined: combined, includeGPU: includeGPU, contrast: contrast).equatable()
        return Group {
            if moves {
                plot.keyframeAnimator(initialValue: 1.0, trigger: combined) { content, opacity in
                    content.opacity(opacity)
                } keyframes: { _ in
                    MoveKeyframe(0.65)
                    LinearKeyframe(1.0, duration: 0.17, timingCurve: .easeOut)
                }
            } else {
                plot
            }
        }
    }

    private func hoverFrame(in plot: CGRect) -> SocChartHoverFrame {
        let points = series.hoverSamples
        let separate = includeGPU && !combined
        let cpuHeight = separate ? Self.laneHeight : chartHeight
        let gpuOffset = separate ? Self.laneHeight + Self.laneGap : 0
        return SocChartHoverFrame(plot: plot,
            xs: points.map { plot.width * $0.t.timeIntervalSince(series.windowStart) / SocChartModel.windowSeconds },
            cpuYs: points.map { $0.cpu.map { cpuHeight * (1 - $0 / 100) } },
            gpuYs: points.map { sample in includeGPU ? sample.gpu.map { gpuOffset + cpuHeight * (1 - $0 / 100) } : nil })
    }
}

/// Opacity motion leaves the marks and lane scales at their current inputs.
private struct SocChartPlot: View, Equatable {
    let series: SocChartSeries
    let combined: Bool
    let includeGPU: Bool
    let contrast: ColorSchemeContrast

    var body: some View {
        VStack(spacing: SocLoadChart.laneGap) {
            if combined {
                lane(cpu: series.cpu, gpu: series.gpu, height: SocLoadChart.plotHeight)
            } else {
                lane(cpu: series.cpu, gpu: [], height: includeGPU ? SocLoadChart.laneHeight : SocLoadChart.cpuOnlyHeight)
                if includeGPU { lane(cpu: [], gpu: series.gpu, height: SocLoadChart.laneHeight) }
            }
        }
    }

    private func lane(cpu: [SocChartSegment], gpu: [SocChartSegment], height: CGFloat) -> some View {
        HStack(spacing: 0) {
            Chart {
                ForEach([0, 50, 100], id: \.self) { level in
                    RuleMark(y: .value("%", level)).foregroundStyle(contrast == .increased ? DS3.lineStrong : DS3.line)
                }
                if combined {
                    ForEach([25, 75], id: \.self) { level in
                        RuleMark(y: .value("%", level)).foregroundStyle(DS3.line)
                    }
                }
                ForEach([30.0, 60.0, 90.0], id: \.self) { step in
                    RuleMark(x: .value("t", series.windowStart.addingTimeInterval(step)))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 4]))
                        .foregroundStyle(contrast == .increased ? DS3.lineStrong : DS3.line)
                }
                ForEach(gpu) { area($0, DS3.s6) }
                ForEach(cpu) { area($0, DS3.s1) }
                ForEach(gpu) { signal($0, SocPalette.gpuStroke, dashed: combined) }
                ForEach(cpu) { signal($0, DS3.s1, dashed: false) }
                endpoints(SocLoadChart.markedPoints(in: gpu), color: SocPalette.gpuStroke)
                endpoints(SocLoadChart.markedPoints(in: cpu), color: DS3.s1)
            }
            .chartXScale(domain: series.windowStart...series.windowEnd, range: .plotDimension(padding: 0))
            .chartYScale(domain: 0...100, range: .plotDimension(padding: 0))
            .chartLegend(.hidden)
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .accessibilityHidden(true)

            GeometryReader { geometry in
                ForEach([100, 50, 0], id: \.self) { level in
                    Text("\(level)%")
                        .font(.system(size: 11.5)).foregroundStyle(DS3.muted).monospacedDigit()
                        .frame(width: SocLoadChart.gutter, alignment: .trailing)
                        .position(x: SocLoadChart.gutter / 2, y: geometry.size.height * (1 - CGFloat(level) / 100))
                }
            }
            .frame(width: SocLoadChart.gutter)
            .accessibilityHidden(true)
        }
        .frame(height: height)
    }

    @ChartContentBuilder
    private func area(_ segment: SocChartSegment, _ color: Color) -> some ChartContent {
        if !segment.isDot {
            ForEach(segment.points, id: \.t) { point in
                AreaMark(x: .value("t", point.t), yStart: .value("%", 0), yEnd: .value("%", point.v),
                         series: .value("segment", segment.id))
                    .interpolationMethod(.monotone)
                    .foregroundStyle(LinearGradient(colors: [color.opacity(combined ? 0.27 : 0.46), color.opacity(0.045)],
                                                    startPoint: .top, endPoint: .bottom))
            }
        }
    }

    @ChartContentBuilder
    private func signal(_ segment: SocChartSegment, _ color: Color, dashed: Bool) -> some ChartContent {
        if !segment.isDot {
            ForEach(segment.points, id: \.t) { point in
                LineMark(x: .value("t", point.t), y: .value("%", point.v), series: .value("segment", segment.id))
                    .interpolationMethod(.monotone)
                    .foregroundStyle(color)
                    .lineStyle(StrokeStyle(lineWidth: contrast == .increased ? 2.6 : 2, lineCap: .round,
                                           lineJoin: .round, dash: dashed ? [5, 4] : []))
            }
        }
    }

    @ChartContentBuilder
    private func endpoints(_ points: [SocChartPoint], color: Color) -> some ChartContent {
        ForEach(points, id: \.t) { point in
            PointMark(x: .value("t", point.t), y: .value("%", point.v))
                .symbol {
                    Circle().fill(color)
                        .overlay { Circle().strokeBorder(DS3.ink.opacity(contrast == .increased ? 1 : 0.42), lineWidth: 1.4) }
                        .frame(width: 9, height: 9)
                        .background { Circle().fill(contrast == .increased ? DS3.ink : DS3.glassStrong).padding(-1.8) }
                }
        }
    }
}
