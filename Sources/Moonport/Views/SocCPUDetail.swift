// Views/SocCPUDetail.swift
// SOC-DETAILS 2.1 (design 7.4): the CPU card's detail area, two panels of 105 pt in a fixed 218 pt stack: the
// user / system / idle split (a stacked bar and three values) and the load-average tile. Both read pure view models
// (`SocSplit`, `SocLoadAverage`); the bar is a `BarFillLayer`, so a tick is one Core Animation commit.

import SwiftUI

/// The lower register is independent of the inspected history timestamp.
@MainActor
struct SocUsageRegister: View {
    let model: AppModel
    let fallbackHasGPU: Bool
    var restoration: SocRouteRestoration? = nil
    var enabled = true

    @Environment(\.macDisplay) private var macDisplay

    struct Readings: Equatable {
        let split: SocSplit
        let load: [Double]?
        let coreCount: Int
        let hasGPU: Bool
    }

    var body: some View {
        if macDisplay.held {
            let _ = macDisplay.access?("register", true)
            register(macDisplay.values?.register, active: false)
        } else {
            SocViewportContent(enabled: enabled, onRead: { restoration?.usageRegisterHasGPU = $0.hasGPU }, read: {
                macDisplay.access?("register", false)
                let value = Readings(split: SocSplit.make(cpu: model.socCurrentCPU), load: model.load,
                                     coreCount: model.socActiveCPUCount, hasGPU: model.socGPUAvailable)
                macDisplay.values?.register = value
                return value
            }) { value, active in
                register(value, active: active)
            }
        }
    }

    private func register(_ value: Readings?, active: Bool) -> some View {
        let split = value?.split ?? SocSplit.make(cpu: nil)
        return EqualColumnsLayout(columns: 2, spacing: 36) {
            if value?.hasGPU ?? restoration?.usageRegisterHasGPU ?? fallbackHasGPU {
                VStack(alignment: .leading, spacing: 15) {
                    breakdown(split, active: active)
                    averages(value, active: active)
                }
                SocGPUList(model: model, enabled: active)
            } else {
                breakdown(split, active: active)
                averages(value, active: active)
            }
        }
        .overlay { Rectangle().fill(DS3.line).frame(width: 1).accessibilityHidden(true) }
        .padding(.top, 15)
        .overlay(alignment: .top) { Rectangle().fill(DS3.line).frame(height: 1).accessibilityHidden(true) }
    }

    private func breakdown(_ split: SocSplit, active: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(L.socBreakdown).font(.system(size: 14, weight: .semibold))
                Spacer(minLength: 0)
                Text(L.socAllCores).font(.system(size: 12.5)).foregroundStyle(DS3.muted)
            }
            .lineLimit(1)
            SocSplitPanel(split: split, active: active).equatable()
        }
    }

    private func averages(_ readings: Readings?, active: Bool) -> some View {
        let load = readings?.load
        let values = SocLoadAverage.make(load: load)
        let labels = [values.one, values.five, values.fifteen]
        let extent = SocUsageScale.tasks(values: load ?? [], cores: readings?.coreCount ?? 0)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L.socLoadAverage).font(.system(size: 14, weight: .semibold))
                Spacer()
                if let extent {
                    Text(L.socAverageRange(extent)).font(.system(size: 11.5)).foregroundStyle(DS3.muted)
                }
            }
            EqualColumnsLayout(columns: 3, spacing: 10) {
                ForEach(Array([1, 5, 15].enumerated()), id: \.element) { index, minutes in
                    let raw = load.flatMap { $0.indices.contains(index) ? $0[index] : nil }
                    let fraction = raw.flatMap { value in
                        extent.flatMap { SocUsageScale.validTaskAverage(value) ? value / Double($0) : nil }
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L.socLoadMin(minutes)).font(.system(size: 12.5)).foregroundStyle(DS3.muted)
                        Text(labels[index]).font(.system(size: 19, weight: .bold)).monospacedDigit()
                            .foregroundStyle(labels[index] == "—" ? DS3.muted : DS3.ink)
                        if active || (macDisplay.held && readings != nil) {
                            SocRail(fraction: fraction, color: DS3.muted, height: 5, dashedWhenMissing: true)
                        } else {
                            Color.clear.frame(height: 5).accessibilityHidden(true)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 13)
            .background(DS3.field, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .socHelp(L.socLoadAverageHelp, active: active)
        .accessibilityHint(L.socLoadAverageHelp)
    }
}

/// Panel surface shared by both tiles: row fill, 0.5 pt hairline, radius 20 (the `SectionTile` look).
private extension View {
    func socPanel() -> some View {
        padding(.horizontal, 13)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(DS3.row))
            .ds3InsetRims(RoundedRectangle(cornerRadius: 20, style: .continuous), top: DS3.rimLo, ring: DS3.line)
    }
}

// MARK: - Split

struct SocSplitPanel: View, Equatable {
    let split: SocSplit
    var active = true

    /// Explicit: the panel holds an `@Environment` value, so the synthesized comparison is not available (Stage 5a).
    nonisolated static func == (a: Self, b: Self) -> Bool { a.split == b.split && a.active == b.active }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.socReducedMotion) private var fixtureMotion
    @Environment(\.socEffectsVisible) private var effectsVisible
    @Environment(\.socFrozen) private var frozen
    @Environment(\.macDisplay) private var macDisplay

    private struct Part: Identifiable {
        let id: String
        let label: String
        let value: String
        let fraction: Double
        let color: Color
    }

    private var parts: [Part] {
        [Part(id: "user", label: L.cpuUser, value: split.user, fraction: split.userFraction, color: DS3.s1),
         Part(id: "system", label: L.cpuSystem, value: split.system, fraction: split.systemFraction, color: DS3.s2),
         Part(id: "idle", label: L.cpuIdle, value: split.idle, fraction: split.idleFraction, color: DS3.sidle)]
    }

    var body: some View {
        let parts = parts
        VStack(alignment: .leading, spacing: 10) {
            Capsule().fill(DS3.track)
                .frame(height: 8)
                .overlay {
                    if active || macDisplay.held {
                        BarFillLayer(spans: parts.map { BarSpan(key: $0.id, fraction: CGFloat($0.fraction), color: $0.color) },
                                 layout: .segments(gap: 2, minWidth: 0, cornerRadius: 4),
                                 animated: effectsVisible && !reduceMotion && !fixtureMotion && !frozen,
                                 storageStyle: true)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            EqualColumnsLayout(columns: 3, spacing: 10) {
                ForEach(parts) { part in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(part.color)
                                .frame(width: 7, height: 7)
                            Text(part.label)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(DS3.inkSoft)
                                .lineLimit(1)
                                // The Russian label for "User" is within a point of the 108 pt column at the 900 pt minimum.
                                .minimumScaleFactor(0.85)
                        }
                        Text(part.value)
                            .font(.system(size: 19, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(part.value == "—" ? DS3.muted : DS3.ink)
                            .lineLimit(1)
                    }
                }
            }
        }
        .socPanel()
    }
}

// MARK: - Load average

struct SocLoadAverageTile: View, Equatable {
    let load: SocLoadAverage

    nonisolated static func == (a: Self, b: Self) -> Bool { a.load == b.load }

    var body: some View {
        let columns: [(value: String, caption: String)] = [(load.one, L.socLoadMin(1)), (load.five, L.socLoadMin(5)),
                                                           (load.fifteen, L.socLoadMin(15))]
        VStack(alignment: .leading, spacing: 8) {
            Text(L.socLoadAverage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(DS3.inkSoft)
                .lineLimit(1)
            Spacer(minLength: 0)
            EqualColumnsLayout(columns: 3, spacing: 8) {
                ForEach(columns.indices, id: \.self) { i in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(columns[i].value)
                            .font(.system(size: 17, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(load.available ? DS3.ink : DS3.muted)
                            .lineLimit(1)
                        Text(columns[i].caption)
                            .font(.system(size: 12.5))
                            .foregroundStyle(DS3.muted)
                            .lineLimit(1)
                    }
                }
            }
        }
        .socPanel()
        .hoverTip(load.available ? L.socLoadAverageHelp : L.socLoadAverageUnavailable)
    }
}
