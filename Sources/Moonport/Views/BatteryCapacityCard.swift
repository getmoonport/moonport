// Views/BatteryCapacityCard.swift
// BATTERY-PAGE-DESIGN: the Capacity and health card: the health figure and cycles, one horizontal mAh scale (the
// measured maximum, the design capacity at its true place, a tick at the present charge) and the current maximum.
// The card's header carries macOS's condition and, when the health needs attention, the Battery Settings button.

import SwiftUI

@MainActor
struct BatteryCapacityCard: View {
    let model: AppModel
    let width: LiveWindowWidth
    /// Bottom of the page bar in the page's named space, for the condition label's visibility (the bar's capsule).
    var barBottom: CGFloat = 0
    var onConditionHidden: ((Bool) -> Void)? = nil
    /// Incremented by the capsule's action: moves VoiceOver focus to the condition label.
    var conditionFocusRequest = 0
    /// The page builds the model once per input change and passes it; nil (fixtures) builds it here.
    var page: BatteryPageModel? = nil

    static let conditionAnchor = "battery-condition"

    @AccessibilityFocusState private var conditionA11yFocus: Bool

    var body: some View {
        let m = page ?? BatteryPageModel.make(batteryPageInput(model))
        if let c = m.capacity {
            DS3Card(title: L.batCapacityTitle, trailing: { header(c) }) {
                BatteryMetricsReader(width: width) { metrics in
                    BatteryColumnsLayout(
                        columns: [.fraction(weight: 1, min: BatteryColumnsLayout.idealMinimum), .fraction(weight: 4.5, min: 0),
                                  .fraction(weight: 1, min: 136)],
                        spacing: metrics.capacityColumnGap, alignment: .center) {
                        ledger(c)
                        chart(c)
                        maximum(c)
                    }
                    .padding(.bottom, 2)
                }
            }
            .onChange(of: conditionFocusRequest) { conditionA11yFocus = true }
            .batteryMotionScope(paused: model.isPaused)
        }
    }

    // MARK: Header

    private func header(_ c: BatteryCapacityModel) -> some View {
        HStack(spacing: 8) {
            let tone = c.conditionLive && c.conditionTone != .neutral ? BatteryPalette.ink(c.conditionTone) : DS3.muted
            Text("\(Text(L.batMacOSPrefix + " ").foregroundStyle(DS3.muted))\(Text(c.condition).foregroundStyle(tone))")
                .font(.system(size: 12.5))
                .lineLimit(1)
                .background(alignment: .top) { Color.clear.frame(height: 1).offset(y: -12).id(Self.conditionAnchor) }
                .accessibilityFocused($conditionA11yFocus)
                .modifier(BatteryConditionVisibilityReader(barBottom: barBottom, onChange: onConditionHidden))
            if c.showsSettings {
                Button(L.batBatterySettings) { AdviceActionRunner.openPane(AdvicePanes.battery) }
                    .buttonStyle(DS3ButtonStyle(kind: .secondary, height: 30, hPad: 13, fontSize: 12.5))
                    .batteryContrastOutline(Capsule())
                    .accessibilityLabel(L.batBatterySettingsA11y)
                    .accessibilityIdentifier("battery-settings")
            }
        }
    }

    // MARK: Ledger

    private func ledger(_ c: BatteryCapacityModel) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 0) {
                Text(L.batHealth).font(.system(size: 12.5, weight: .medium)).foregroundStyle(DS3.inkSoft)
                Text(c.health).font(.system(size: 32, weight: .bold)).tracking(-0.65)
                    .batteryColour(c.healthMissing ? DS3.muted : BatteryPalette.fill(c.healthTone))
                    .lineLimit(1).frame(height: 32 * 1.15).padding(.top, 2)
                if !c.healthMissing {
                    if let wear = c.wearLabel {
                        Text(wear).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(BatteryPalette.amberInk)
                            .frame(minHeight: 15).padding(.top, 2)
                    }
                    // R16: the source line's slot is reserved while health is present (spec R16 amendment 2026-12-10), so a health
                    // figure appearing or going away in a live update does not move the card below. No slots while health is missing.
                    Text(c.source ?? " ").font(.system(size: 11)).foregroundStyle(DS3.muted).frame(minHeight: 14).padding(.top, 2)
                        .opacity(c.source == nil ? 0 : 1)
                        .accessibilityHidden(c.source == nil)
                }
            }
            .accessibilityElement(children: .combine)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(L.batCycles).font(.system(size: 12.5, weight: .medium)).foregroundStyle(DS3.inkSoft)
                Text(c.cycles).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(DS3.inkSoft)
                if let limit = c.cycleLimit {
                    Text(limit).font(.system(size: 12.5, weight: .medium)).foregroundStyle(DS3.muted).padding(.leading, -4)
                }
            }
            .lineLimit(1)
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: Chart

    private func captionText(_ cap: BatteryCaption) -> Text {
        Text("\(Text(cap.label + " ").foregroundStyle(DS3.muted))\(Text(cap.value).fontWeight(.semibold).foregroundStyle(DS3.ink))")
    }

    private func chart(_ c: BatteryCapacityModel) -> some View {
        VStack(spacing: 5) {
            if let scale = c.scale {
                if let d = c.designCaption {
                    BatteryAnchoredCaption(fraction: scale.design, centered: false) {
                        captionText(d).font(.system(size: 12)).lineLimit(1).fixedSize()
                    }
                }
                BatteryScaleRail(scale: scale)
                    .padding(.vertical, 2)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(L.batCapacityTitle)
                    .accessibilityValue(L.batScaleA11y(L.batMAh(c.maximum ?? BatteryPageModel.dash),
                                                       c.designCaption?.value ?? BatteryPageModel.dash,
                                                       c.chargeCaption?.value ?? BatteryPageModel.dash))
                if let ch = c.chargeCaption, let f = scale.charge {
                    BatteryAnchoredCaption(fraction: f, centered: true) {
                        captionText(ch).font(.system(size: 12)).lineLimit(1).fixedSize()
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    if let d = c.designCaption { captionText(d).font(.system(size: 12)) }
                    if let ch = c.chargeCaption { captionText(ch).font(.system(size: 12)) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: Maximum

    private func maximum(_ c: BatteryCapacityModel) -> some View {
        VStack(alignment: .trailing, spacing: 3) {
            Text(L.batCurrentMaximum).font(.system(size: 12.5, weight: .medium)).foregroundStyle(DS3.inkSoft).lineLimit(1)
            if let value = c.maximum {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(value).font(.system(size: 24, weight: .bold)).tracking(-0.35).foregroundStyle(DS3.ink)
                    Text(L.batMAh("").trimmingCharacters(in: .whitespaces)).font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(DS3.inkSoft)
                }
                .lineLimit(1)
            } else {
                Text(BatteryPageModel.dash).font(.system(size: 24, weight: .bold)).foregroundStyle(DS3.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Scale rail

/// The rail: track, tone fill to min(maximum, design), accent excess past design with a 2 pt solid cut at the design
/// boundary, and the charge tick. Positions are fractions of the rail width read in overlays (the DS3Bar pattern); the
/// tick sits in an overlay outside the clip because it overhangs the rail by 3 pt on each side (`clipped-vs-bleed`).
private struct BatteryScaleRail: View {
    let scale: BatteryScaleModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.batteryMotion) private var motion

    var body: some View {
        let track = colorScheme == .light && scale.tone == .amber ? DS3.row : DS3.track
        Color.clear.frame(height: 12)
            .overlay {
                GeometryReader { g in
                    let w = g.size.width
                    ZStack(alignment: .leading) {
                        Rectangle().fill(track)
                        Rectangle().frame(width: w * scale.fillEnd)
                            .animation(motion ? .easeInOut(duration: 0.12) : nil) { $0.foregroundStyle(BatteryPalette.fill(scale.tone)) }
                        if let ext = scale.extensionEnd {
                            Rectangle().fill(DS3.accent).frame(width: w * (ext - scale.fillEnd)).offset(x: w * scale.fillEnd)
                            Rectangle().fill(BatteryPalette.solid).frame(width: 2).offset(x: w * scale.design - 1)
                        }
                    }
                    .clipShape(Capsule())
                }
            }
            .batteryContrastOutline(Capsule())
            .overlay {
                if let c = scale.charge {
                    GeometryReader { g in
                        RoundedRectangle(cornerRadius: 2, style: .continuous).fill(DS3.ink)
                            .frame(width: 3, height: 18)
                            .background {
                                RoundedRectangle(cornerRadius: 3, style: .continuous).fill(BatteryPalette.solid)
                                    .frame(width: 5, height: 20)
                            }
                            .position(x: g.size.width * c, y: g.size.height / 2)
                    }
                }
            }
    }
}

/// Places its one subview at `fraction` of the proposed width: its trailing edge on the fraction, or centered on it,
/// kept inside `0...width` (the leading clamp keeps a 1 % charge caption readable).
private struct BatteryAnchoredCaption<Content: View>: View {
    let fraction: Double
    let centered: Bool
    @ViewBuilder let content: () -> Content

    var body: some View { BatteryAnchoredLayout(fraction: fraction, centered: centered) { content() } }
}

private struct BatteryAnchoredLayout: Layout {
    let fraction: Double
    let centered: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let ideal = subviews.first?.sizeThatFits(.unspecified) ?? .zero
        return CGSize(width: proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? ideal.width, height: ideal.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let s = subviews.first else { return }
        let size = s.sizeThatFits(.unspecified)
        let w = bounds.width
        let x = min(max(fraction * w - (centered ? size.width / 2 : size.width), 0), max(w - size.width, 0))
        s.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY), anchor: .topLeading, proposal: ProposedViewSize(size))
    }
}

/// Reports whether less than half of the condition label is visible below the page bar. Applied only when the page
/// passed a callback (the snapshots have no named space); the branch depends on the call site, never on runtime state.
private struct BatteryConditionVisibilityReader: ViewModifier {
    let barBottom: CGFloat
    let onChange: ((Bool) -> Void)?

    func body(content: Content) -> some View {
        if let onChange {
            content.onGeometryChange(for: Bool.self, of: { proxy in
                let f = proxy.frame(in: .named(BatteryPage.space))
                return MemoryPressureVisibility.isHidden(minY: f.minY, maxY: f.maxY, barBottom: barBottom)
            }) { onChange($0) }
        } else {
            content
        }
    }
}
