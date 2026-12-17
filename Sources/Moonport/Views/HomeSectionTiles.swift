// Views/HomeSectionTiles.swift
// REDESIGN-HOME (stage B): the "Sections" header and the grid of section tiles (CPU … History).
// Every label, tag and figure comes from `HomeModel.tiles` (`shared-vocabulary`).

import SwiftUI
import AppKit

@MainActor
struct HomeSectionsHeader: View {
    let model: AppModel
    @Environment(\.macDisplay) private var macDisplay

    var body: some View {
        // Seven tiles on a Mac without a battery, eight otherwise (`HomeModel.tiles`).
        let count = sectionCount
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(L.homeSections).font(.system(size: 18, weight: .bold)).tracking(-0.22)
            Text(L.homeSectionCount(count)).font(.system(size: 13)).foregroundStyle(DS3.muted)
        }
        .padding(.top, 4)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var sectionCount: Int {
        macDisplay.access?("header", macDisplay.held)
        let hasBattery = macDisplay.held ? macDisplay.values?.home?.input.hasBattery == true
            : (model.battery ?? model.homeReport.battery) != nil
        return hasBattery ? 8 : 7
    }
}

@MainActor
struct HomeSectionsGrid: View {
    let model: AppModel
    let router: NavigationRouter
    let tier: WidthTier
    /// `false` only in the offscreen visual harness (see `homeEntrance`).
    var animatesEntrance = true
    var socFocus: FocusState<SocHomeReturn.Origin?>.Binding? = nil
    var socAccessibilityFocus: AccessibilityFocusState<SocHomeReturn.Origin?>.Binding? = nil
    var socActive = true
    var socReadingsVisible = true
    @State private var lastSoc: HomeTile?
    @State private var socOnScreen: Bool?
    @Environment(\.ds3PointerTracker) private var tracker
    @Environment(\.macDisplay) private var macDisplay
    @Environment(\.socInScrollViewport) private var scrollViewport

    var body: some View {
        let tiles = currentTiles
        // Equal columns (`equal-split-columns`) from a non-lazy layout: eight static tiles gain nothing from
        // laziness, and a lazy grid leaves the tiles below the fold out of the accessibility tree (the visual
        // and perf harnesses press `home-tile-*` by AX identifier without scrolling).
        EqualColumnsLayout(columns: tier.isNarrow ? 2 : 4, spacing: 16) {
            ForEach(Array(tiles.enumerated()), id: \.element.id) { i, tile in
                if macDisplay.held {
                    HomeSectionTileBody(tile: tile, active: false)
                } else {
                    liveTile(tile, index: i)
                }
            }
        }
    }

    private var currentTiles: [HomeTile] {
        macDisplay.access?("sections", macDisplay.held)
        if macDisplay.held {
            guard let input = macDisplay.values?.home?.input else { return [] }
            let tasks = HomeModel.tasks(input.assessment, report: input.report, disk: input.disk, battery: input.battery)
            return HomeModel.tiles(input, tasks: tasks, scan: HomeModel.scan(input.scan), narrow: tier.isNarrow)
        }
        return HomeInput.tiles(model, narrow: tier.isNarrow, includeSoc: socReadingsVisible)
    }

    private func liveTile(_ tile: HomeTile, index: Int) -> some View {
        Group {
            if tile.page == .cpu {
                if socActive {
                    HomeSectionTile(tile: tile) {
                        router.openSocFromHome(.sections, keyboard: NSApp.currentEvent?.type == .keyDown)
                    }
                    .homeSocFocus(.sections, focus: socFocus, accessibility: socAccessibilityFocus)
                    .environment(\.ds3PointerTracker, (socOnScreen ?? !scrollViewport) ? tracker : nil)
                    .onScrollVisibilityChange(threshold: 0.001) { socOnScreen = $0 }
                } else {
                    HomeSectionTileBody(tile: socReadingsVisible ? tile : lastSoc ?? tile, active: false)
                        .environment(\.ds3PointerTracker, nil)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            } else {
                HomeSectionTile(tile: tile) { router.navigate(to: tile.destination) }
            }
        }
        .onChange(of: tile.page == .cpu && socReadingsVisible ? tile : nil, initial: true) { _, tile in
            if let tile { lastSoc = tile }
        }
        .homeEntrance(delay: 0.18 + 0.05 * Double(index),
                      enabled: animatesEntrance && (tile.page != .cpu || socActive))
    }
}

struct HomeSectionTile: View {
    let tile: HomeTile
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HomeSectionTileBody(tile: tile).equatable()
                .contentShape(Rectangle())
        }
        .homeEntryPress(soc: tile.page == .cpu)
        .accessibilityLabel(tile.accessibilityText)
        .accessibilityIdentifier("home-tile-\(tile.page.rawValue)")
    }
}

private struct HomeSectionTileBody: View, Equatable {
    let tile: HomeTile
    var active = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            top
            if tile.skeleton {
                if active {
                    HomeShimmerCapsule()
                } else {
                    Capsule().fill(DS3.track).frame(width: 96, height: 24).accessibilityHidden(true)
                }
            } else if let row = tile.socRow {
                HomeSocStatusRow(row: row, active: active)
            } else {
                DS3Tag(tone: tile.tagTone.ds3Tag, text: tile.tagText).socHelp(tile.tagText, active: active)
            }
            Spacer(minLength: 0)
            kvGrid
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 188)
        .ds3GlassCard(cornerRadius: 30)
        .homeHotRing(tile.hotRing)
    }

    private var top: some View {
        HStack(spacing: 12) {
            HomeIconTile(symbol: tile.symbol)
            VStack(alignment: .leading, spacing: 1) {
                Text(tile.name)
                    .font(.system(size: 16, weight: .bold))
                    .lineLimit(1)
                    .socHelp(tile.name, active: active)
                Text(tile.sub)
                    .font(.system(size: 12.5))
                    .foregroundStyle(tile.subIsFailure ? DS3.hotInk : DS3.muted)
                    .monospacedDigit()
                    .lineLimit(1)
                    .socHelp(tile.sub, active: active)
            }
        }
    }

    private var kvGrid: some View {
        EqualColumnsLayout(columns: 2, spacing: 8) {
            ForEach(Array(tile.kvs.enumerated()), id: \.offset) { _, kv in
                HomeMiniKV(kv: kv, helpEnabled: active)
            }
        }
    }
}

/// The SoC tile's leading status capsule.
struct HomeSocStatusRow: View {
    let row: HomeSocRow
    var active = true

    var body: some View {
        switch row.kind {
        case .empty:
            Color.clear.frame(height: 23)
        case .thermal(_, let text, let help) where row.rowTone == .green:
            DS3Tag(tone: .green, text: text).socHelp(help, active: active)
        case .thermal(_, let text, let help), .highLoad(let text, let help), .status(let text, let help):
            content(text, help: help)
        }
    }

    private func content(_ text: String, help: String) -> some View {
        let capsule = HStack(spacing: 7) {
            Circle().fill(row.rowTone.fill).frame(width: 7, height: 7)
            Text(text)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(row.textTone.ink)
                .lineLimit(1)
                .offset(y: -1)
        }
        .padding(.horizontal, 11)
        .frame(height: 23)
        .background {
            Capsule().fill(DS3.field)
                .overlay { Capsule().fill(row.rowTone.fill.opacity(0.13)) }
        }
        return Group {
            if active { capsule.hoverTip(help) }
            else { capsule }
        }
    }
}

/// Equal-width columns, row height = tallest cell. The column width comes from the proposed width only, never
/// from a measurement of the cells, so nothing feeds back (`no-measured-size-feedback`).
/// `fillsHeight`: inside `HeroSplitLayout` the rows stretch equally to the proposed height (CSS auto rows under
/// `align-content: normal`, CPU.dc.html:76-83; MOCKUP-DEVIATIONS-REVIEW D5).
struct EqualColumnsLayout: Layout {
    var columns: Int
    var spacing: CGFloat
    var fillsHeight = false

    private func columnWidth(_ width: CGFloat) -> CGFloat {
        max(0, (width - spacing * CGFloat(columns - 1)) / CGFloat(columns))
    }

    private func rowHeights(_ subviews: Subviews, columnWidth w: CGFloat) -> [CGFloat] {
        stride(from: 0, to: subviews.count, by: columns).map { start in
            subviews[start..<min(start + columns, subviews.count)]
                .map { $0.sizeThatFits(ProposedViewSize(width: w, height: nil)).height }
                .max() ?? 0
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width: CGFloat
        if let proposed = proposal.width, proposed.isFinite {
            width = proposed
        } else {
            // nil or infinite proposal: the cells' ideal width (never infinite, so the result is always finite).
            let widest = subviews.map { $0.sizeThatFits(.unspecified).width }.filter { $0.isFinite }.max() ?? 0
            width = widest * CGFloat(columns) + spacing * CGFloat(columns - 1)
        }
        let heights = rowHeights(subviews, columnWidth: columnWidth(width))
        let content = CGSize(width: width, height: heights.reduce(0, +) + spacing * CGFloat(max(0, heights.count - 1)))
        if fillsHeight, let h = proposal.height, h.isFinite, h > content.height {
            return CGSize(width: width, height: h)
        }
        return content
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let w = columnWidth(bounds.width)
        let heights = rowHeights(subviews, columnWidth: w)
        let content = heights.reduce(0, +) + spacing * CGFloat(max(0, heights.count - 1))
        let extra = fillsHeight && bounds.height > content && !heights.isEmpty
            ? (bounds.height - content) / CGFloat(heights.count) : 0
        var y = bounds.minY
        for (row, rowHeight) in heights.enumerated() {
            let h = rowHeight + extra
            for col in 0..<columns {
                let i = row * columns + col
                guard i < subviews.count else { break }
                subviews[i].place(at: CGPoint(x: bounds.minX + CGFloat(col) * (w + spacing), y: y),
                                  anchor: .topLeading, proposal: ProposedViewSize(width: w, height: h))
            }
            y += h + spacing
        }
    }
}

/// 44 × 44 rounded icon (00 §4.3).
struct HomeIconTile: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 21))
            .foregroundStyle(DS3.accentInk)
            .frame(width: 44, height: 44)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(DS3.chip))
            .ds3InsetRims(RoundedRectangle(cornerRadius: 16, style: .continuous), top: DS3.rimHi, ring: DS3.lineStrong)
            .accessibilityHidden(true)
    }
}

/// Mini key/value cell of a tile (00 §4.5).
struct HomeMiniKV: View {
    let kv: HomeKV
    var helpEnabled = true

    private var valueColor: Color {
        switch kv.tone {
        case nil: return DS3.ink
        case .hot?: return DS3.hotInk
        case .amber?: return DS3.amberInk
        case .neutral?: return DS3.muted
        case .green?: return DS3.greenInk
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(kv.label).font(.system(size: 12, weight: .medium)).foregroundStyle(DS3.inkSoft)
                .lineLimit(1).frame(height: 17.5).socHelp(kv.label, active: helpEnabled)
            Text(kv.value).font(.system(size: 14.5, weight: .bold)).monospacedDigit()
                .foregroundStyle(valueColor).lineLimit(1).frame(height: 21).socHelp(kv.value, active: helpEnabled)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ds3RowPanel(cornerRadius: 16)
    }
}
