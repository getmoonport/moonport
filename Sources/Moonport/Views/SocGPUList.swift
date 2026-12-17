// Views/SocGPUList.swift
// The Usage card's five GPU client slots. Rows are keyed by creator PID.

import SwiftUI

/// Internal: the visual fixture renders it through `SoCCards`.
@MainActor
struct SocGPUList: View {
    let model: AppModel
    var enabled = true
    @Environment(\.macDisplay) private var macDisplay

    private struct Presentation: Equatable {
        let shape: SocGPUListShape
        let scale: Double?
    }

    var body: some View {
        if macDisplay.held {
            let _ = macDisplay.access?("gpu", true)
            let presentation = macDisplay.values?.gpu
            list(shape: presentation?.shape ?? .notYet, scale: presentation?.scale, active: false)
        } else {
            SocViewportContent(enabled: enabled, read: currentPresentation) { presentation, active in
                list(shape: presentation?.shape ?? .notYet, scale: presentation?.scale, active: active)
            }
        }
    }

    private func currentPresentation() -> Presentation {
        macDisplay.access?("gpu", false)
        let shape = model.socLive.gpuShape
        // Only the common scale depends on shares across rows.
        let pids = shape.pids.prefix(5)
        let shares = pids.map { model.socLive.gpuRowSlots[$0]?.row.sharePct }
        let scale = SocUsageScale.clients(shares: shares)
        if let values = macDisplay.values {
            if values.gpu?.shape != shape { values.rows = values.rows.filter { pids.contains($0.key) } }
            values.gpu = (shape, scale)
        }
        return Presentation(shape: shape, scale: scale)
    }

    private func list(shape: SocGPUListShape, scale: Double?, active: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L.socGPUClients).font(.system(size: 14, weight: .semibold))
                Spacer()
                if let scale {
                    Text("0–\(fmtFixed(scale, decimals: 0))%")
                        .font(.system(size: 11.5)).foregroundStyle(DS3.muted).monospacedDigit()
                }
            }
            .socHelp(L.socGPUIndependent, active: active)
            container {
                switch shape {
                // Clients without a previous sample are still collecting.
                case .notYet, .rows([]):
                    if active || macDisplay.held {
                        SocWait().frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                case .empty:
                    message(L.socNoClients)
                case .unavailable:
                    message(L.socUnavailable)
                case .rows(let pids):
                    let displayed = Array(pids.prefix(5))
                    VStack(spacing: 0) {
                        ForEach(displayed, id: \.self) { pid in
                            SocGPUSlotRow(model: model, pid: pid, scale: scale, enabled: active).equatable()
                                .overlay(alignment: .bottom) {
                                    if pid != displayed.last { Rectangle().fill(DS3.line).frame(height: 1) }
                                }
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
            Text(L.socGPUIndependent)
                .font(.system(size: 12.5)).foregroundStyle(DS3.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func container<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(.vertical, 7).padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 159, maxHeight: 159, alignment: .top)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(DS3.row))
            .ds3InsetRims(RoundedRectangle(cornerRadius: 22, style: .continuous), ring: DS3.line)
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13.5))
            .foregroundStyle(DS3.muted)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct SocGPUSlotRow: View, Equatable {
    let model: AppModel
    let pid: Int32
    let scale: Double?
    let enabled: Bool
    @Environment(\.macDisplay) private var macDisplay

    private struct Presentation: Equatable {
        let row: SocGPUListModel.Row
        let marker: Double?
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.pid == rhs.pid && lhs.scale == rhs.scale && lhs.enabled == rhs.enabled
    }

    var body: some View {
        if macDisplay.held {
            let _ = macDisplay.access?("gpuRow", true)
            row(macDisplay.values?.rows[pid].map(presentation), active: false)
        } else {
            SocViewportContent(enabled: enabled, read: currentPresentation) { value, active in
                row(value ?? nil, active: active)
            }
        }
    }

    private func currentPresentation() -> Presentation? {
        macDisplay.access?("gpuRow", false)
        let row = model.socLive.gpuRowSlots[pid]?.row
        macDisplay.values?.rows[pid] = row
        return row.map(presentation)
    }

    @ViewBuilder private func row(_ presentation: Presentation?, active: Bool) -> some View {
        if let presentation {
            SocGPURowView(row: presentation.row, marker: presentation.marker, active: active)
        } else {
            Color.clear.frame(height: 29).accessibilityHidden(true)
        }
    }

    private func presentation(_ row: GPUProcessRow) -> Presentation {
        return Presentation(row: SocGPUListModel.row(row), marker: SocUsageScale.clientMarker(share: row.sharePct, scale: scale))
    }
}

/// The process name, its marker on the current scale and the localized share.
struct SocGPURowView: View {
    let row: SocGPUListModel.Row
    var marker: Double? = nil
    var active = true
    @Environment(\.macDisplay) private var macDisplay

    var body: some View {
        HStack(spacing: 12) {
            EqualColumnsLayout(columns: 2, spacing: 12) {
                Text(row.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(DS3.ink)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .socHelp(row.name, active: active)
                if active || macDisplay.held {
                    SocMarkerRail(fraction: marker, color: DS3.s6, midpoint: false)
                } else {
                    Color.clear.frame(height: 9).accessibilityHidden(true)
                }
            }
            Text(row.valueText.replacingOccurrences(of: " %", with: "%"))
                .font(.system(size: 17, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(row.muted ? DS3.muted : DS3.ink)
                .lineLimit(1)
                .frame(width: 62, alignment: .trailing)
                .layoutPriority(1)
        }
        .frame(maxWidth: .infinity, minHeight: 29, maxHeight: 29, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(row.name), \(row.valueText)")
        .accessibilityAddTraits(.isStaticText)
    }
}
