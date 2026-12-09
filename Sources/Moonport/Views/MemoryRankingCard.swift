// Views/MemoryRankingCard.swift
// MEMORY-PAGE-DESIGN S2: «Processes by memory» as the v34 ranked table. Read-only rows (no hover, no button, no
// expansion). Rows come from `MemoryRanking`, which already orders, ranks and scales them.

import SwiftUI

@MainActor
struct MemoryRankingCard: View {
    let model: AppModel

    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.ds3ContrastOverride) private var contrastOverride
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Reduce Motion, the frozen snapshot fixture and a hidden window or background app (`model.isPaused`): a tick snaps.
    private var animated: Bool { !reduceMotion && !DS3Motion.isFrozen && !model.isPaused }

    var body: some View {
        let ranking = MemoryRanking.make(entries: model.topMem, sampled: model.processesSampled)
        let pal = MemoryPalette(increased: (contrastOverride ?? systemContrast) == .increased)
        DS3Card(title: L.memProcsTitle, caption: MemoryPageModel.procsCaption(processCount: model.processCount)) {
            switch ranking {
            case .pending, .empty:
                Color.clear.frame(height: 108)
            case .rows(let rows):
                register(rows, pal)
            }
        }
        .overlay {
            switch ranking {
            case .pending: SectionWait(text: L.commonCollectingData).allowsHitTesting(false)
            case .empty:
                Text(L.memRankEmpty).font(.system(size: 13, weight: .medium)).foregroundStyle(pal.muted)
                    .allowsHitTesting(false)
            case .rows: EmptyView()
            }
        }
    }

    private func register(_ rows: [MemoryRankRow], _ pal: MemoryPalette) -> some View {
        VStack(spacing: 4) {
            MemoryRankGridLayout {
                Text(L.memRankColProcess)
                Text(L.memRankColScale)
                Text(L.memRankColCPU)
                Text(L.memRankColMemory)
            }
            .font(.system(size: 12.5))
            .foregroundStyle(pal.muted)
            .padding(.horizontal, 8)
            .frame(minHeight: 27)
            .accessibilityHidden(true)
            ForEach(rows) { row in self.row(row, pal) }
        }
        .padding(.top, 8)
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(DS3.row))
        .accessibilityElement(children: .contain)
    }

    private func row(_ row: MemoryRankRow, _ pal: MemoryPalette) -> some View {
        let memText = fmtBytes(row.memBytes)
        let cpuText = MemoryRanking.cpuText(row.cpu)
        return MemoryRankGridLayout {
            HStack(spacing: 9) {
                Text(MemoryRanking.rankText(row.rank))
                    .font(.system(size: 11.5, weight: .semibold)).monospacedDigit().foregroundStyle(pal.muted)
                    .frame(width: 24, height: 20)
                    .background(Capsule().fill(DS3.field))
                Text(row.name)
                    .font(.system(size: 14, weight: .semibold)).tracking(-0.08).foregroundStyle(DS3.ink)
                    .lineLimit(1).truncationMode(.tail)
                    .help(row.name)
            }
            MemoryRail(fraction: row.railFraction, tone: pal.rankTone, track: DS3.track, solid: pal.increased,
                       outline: pal.increased ? pal.lineStrong : nil, animated: animated)
                .frame(height: 14)
            Text(cpuText).font(.system(size: 13, weight: .medium)).monospacedDigit().foregroundStyle(pal.muted)
                .lineLimit(1)
            Text(memText).font(.system(size: 17, weight: .bold)).tracking(-0.18).monospacedDigit()
                .foregroundStyle(row.memBytes == nil ? pal.muted : DS3.ink).lineLimit(1)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .frame(minHeight: 41)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L.memRankRowA11y(row.rank, row.name, memText, cpuText))
        .accessibilityAddTraits(.isStaticText)
    }
}
