// Views/StorageHealth.swift
import SwiftUI

struct StorageHealth: View {
    let metrics: StorageMetrics
    let width: CGFloat
    @StoragePalette private var pal
    @Environment(\.storageIsLive) private var live
    @Environment(\.accessibilityReduceMotion) private var reduced
    private var health: SmartHealth { metrics.health }
    private var narrow: Bool { !StorageHealthPairLayout.isSideBySide(width: width) }
    private var stacked: Bool { width <= 480 }
    private var gap: CGFloat { narrow ? 8 : 12 }

    var body: some View {
        VStack(spacing: 12) {
            panel(L.storageCondition, primary: true) {
                EqualColumnsLayout(columns: stacked ? 1 : 3, spacing: gap) {
                    readout(L.storageKVTemp, health.temperatureC, metrics.temperatureTone,
                            marker: 0.7, helper: L.storageHigh(temperature(StoragePageModel.temperatureHighC)), format: temperature)
                    readout(L.storageKVUsed, health.percentageUsed, metrics.enduranceTone,
                            marker: 0.8, helper: L.storageWarning(percent(80)), format: percent)
                    readout(L.storageKVSpare, health.availableSpare, metrics.spareTone,
                            marker: metrics.spareMarker, helper: L.storageThreshold(health.spareThreshold.map(percent) ?? "—"),
                            format: percent)
                }
            }
            let layout = narrow ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(StorageHealthPairLayout(width: width))
            layout {
                reliability
                lifetime
            }
        }
    }

    private func temperature(_ t: Int) -> String { L.storageCelsius(t).replacingOccurrences(of: " ", with: "\u{a0}") }
    private func percent(_ p: Int) -> String { StoragePageModel.percent(String(p)) }

    private func panel<Content: View>(_ title: String, primary: Bool = false, @ViewBuilder content: () -> Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return VStack(alignment: .leading, spacing: primary ? 9 : 8) {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(pal.inkSoft)
                .accessibilityAddTraits(.isHeader)
            content()
        }
        .padding(.vertical, primary && narrow ? 11 : 13).padding(.horizontal, primary && narrow ? 11 : 14)
        .frame(maxWidth: .infinity, maxHeight: !primary && !narrow ? .infinity : nil, alignment: .topLeading)
        .background(pal.field, in: shape)
        .ds3InsetRims(shape, top: DS3.rimLo, ring: pal.line)
    }

    private func readout(_ label: String, _ value: Int?, _ tone: KVTone, marker: Double?,
                         helper: String, format: (Int) -> String) -> some View {
        let text = value.map(format) ?? "—"
        return VStack(alignment: .leading, spacing: 0) {
            Text(label).font(.system(size: 12.5, weight: .medium)).foregroundStyle(pal.inkSoft)
                .frame(minHeight: 17)
            Text(text).storageNumber(text).font(.system(size: 25, weight: .bold)).tracking(-0.55).monospacedDigit()
                .foregroundStyle(tone.ink(pal)).frame(minHeight: 32)
            StorageRail(fraction: StorageMetrics.rail(value), color: tone.fill, marker: marker)
                .padding(.top, 8)
            Text(helper).font(.system(size: 11.5)).foregroundStyle(pal.muted)
                .frame(minHeight: 16).padding(.top, 6)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
        .accessibilityValue([text, helper].joined(separator: ", "))
    }

    private var reliability: some View {
        panel(L.storageReliability) {
            EqualColumnsLayout(columns: 1, spacing: 0, fillsHeight: !narrow) {
                fact(L.storageKVMediaErrors, metrics.mediaText, metrics.mediaTone, divides: true)
                fact(L.storageKVErrorLog, metrics.logText, metrics.logTone, divides: true)
                fact(L.storageKVCritical, metrics.warningText, metrics.warningTone)
            }
        }
    }

    private func fact(_ label: String, _ value: String, _ tone: KVTone, divides: Bool = false) -> some View {
        HStack(spacing: 8) {
            Circle().fill(tone.fill).frame(width: 7, height: 7)
                .background(tone.fill.opacity(0.16), in: Circle().inset(by: -3))
            Text(label).font(.system(size: 12.5)).foregroundStyle(pal.inkSoft).frame(minHeight: 17)
            Spacer(minLength: 0)
            Text(value).storageNumber(value).font(.system(size: 14, weight: .bold)).monospacedDigit()
                .foregroundStyle(tone.ink(pal)).frame(minHeight: 18)
        }
        .padding(.vertical, 5).frame(minHeight: narrow ? 30 : 25, maxHeight: narrow ? nil : .infinity)
        .padding(.bottom, divides ? 1 : 0)
        .overlay(alignment: .bottom) { if divides { pal.line.frame(height: 1) } }
        .accessibilityElement(children: .combine)
    }

    private var lifetime: some View {
        panel(L.storageLifetime) {
            EqualColumnsLayout(columns: 3, spacing: gap) {
                counter(metrics.hoursText, L.storageKVHours)
                counter(metrics.cyclesText, L.storageKVCycles)
                counter(metrics.unsafeText, L.storageKVUnsafe)
            }
            VStack(spacing: 7) {
                EqualColumnsLayout(columns: 2, spacing: 12) {
                    legend(L.storageKVRead, metrics.readText, pal.rankTone, trailing: false)
                    legend(L.storageKVWritten, metrics.writtenText, StorageColors.plum, trailing: true)
                }
                ioTrack
            }
            .padding(.top, 9).overlay(alignment: .top) { pal.line.frame(height: 1) }
        }
    }

    private func counter(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).storageNumber(value).font(.system(size: 17, weight: .bold)).monospacedDigit()
                .foregroundStyle(DS3.ink).frame(minHeight: 22)
            Text(label).font(.system(size: 12)).foregroundStyle(pal.muted).frame(minHeight: 16)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .ignore).accessibilityLabel(label).accessibilityValue(value)
    }

    private func legend(_ label: String, _ value: String, _ color: Color, trailing: Bool) -> some View {
        let layout = width <= 440 ? AnyLayout(VStackLayout(alignment: trailing ? .trailing : .leading, spacing: 4)) :
            AnyLayout(HStackLayout(spacing: 6))
        return layout {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 2.5).fill(color).frame(width: 8, height: 8)
                Text(label).font(.system(size: 12)).foregroundStyle(pal.inkSoft).frame(minHeight: 17)
            }
            Text(value).storageNumber(value).font(.system(size: 14, weight: .bold)).monospacedDigit()
                .foregroundStyle(DS3.ink).frame(minHeight: 18)
        }
        .frame(maxWidth: .infinity, alignment: trailing ? .trailing : .leading)
        .accessibilityElement(children: .combine)
    }

    private var ioTrack: some View {
        Capsule().fill(DS3.track).frame(height: 8)
            .overlay {
                if let shares = metrics.shares {
                    let spans = [BarSpan(key: "read", fraction: shares.read, color: pal.rankTone),
                                 BarSpan(key: "written", fraction: shares.written, color: StorageColors.plum)]
                        .filter { $0.fraction > 0 }
                    let layout = BarFillLayout.segments(gap: 2, minWidth: 0, cornerRadius: 4)
                    if live {
                        BarFillLayer(spans: spans, layout: layout, animated: !reduced && !DS3Motion.isFrozen, storageStyle: true)
                            .modifier(StorageVisibleFill())
                    } else {
                        GeometryReader { geometry in
                            let rects = barSpanRects(spans, layout: layout, width: geometry.size.width)
                            ForEach(spans.indices, id: \.self) { index in
                                Capsule(style: .circular).fill(spans[index].color)
                                    .frame(width: rects[index].width).offset(x: rects[index].x)
                            }
                        }
                    }
                }
            }
            .accessibilityHidden(true)
    }
}

// Measure intrinsic heights after assigning widths, then propose the common height to both panels.
struct StorageHealthPairLayout: Layout {
    let width: CGFloat
    private static let gap: CGFloat = 12

    static func isSideBySide(width: CGFloat) -> Bool { width > 700 }

    static func widths(for width: CGFloat) -> (reliability: CGFloat, lifetime: CGFloat) {
        let content = max(0, width - gap)
        let reliability = content / 2.6
        return (reliability, content - reliability)
    }

    private func height(for width: CGFloat, subviews: Subviews) -> CGFloat {
        guard subviews.count == 2 else { return 0 }
        let columns = Self.widths(for: width)
        return max(subviews[0].sizeThatFits(.init(width: columns.reliability, height: nil)).height,
                   subviews[1].sizeThatFits(.init(width: columns.lifetime, height: nil)).height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? self.width
        return CGSize(width: width, height: height(for: width, subviews: subviews))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let columns = Self.widths(for: bounds.width)
        subviews[0].place(at: bounds.origin, anchor: .topLeading,
                          proposal: .init(width: columns.reliability, height: bounds.height))
        subviews[1].place(at: CGPoint(x: bounds.minX + columns.reliability + Self.gap, y: bounds.minY),
                          anchor: .topLeading, proposal: .init(width: columns.lifetime, height: bounds.height))
    }
}
