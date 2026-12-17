// Views/SocCoresCard.swift
// Group summaries and the optional equal-scale core register.
import SwiftUI

@MainActor
struct SocCoresCard: View {
    let model: AppModel
    var width: CGFloat = 1150
    var interactions: SocPageInteractions? = nil
    var restoration: SocRouteRestoration? = nil
    var enabled = true
    @State private var disclosure: Bool?
    @State private var fold = SocFoldState()
    @State private var onscreen = true
    @FocusState private var toggleFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.socReducedMotion) private var fixtureMotion
    @Environment(\.socFrozen) private var frozen
    @Environment(\.macDisplay) private var macDisplay
    @Environment(\.socEffectsVisible) private var effectsVisible
    private var expanded: Bool {
        if macDisplay.held { return restoration?.coresExpanded ?? macDisplay.values?.expandedCores ?? false }
        return disclosure ?? restoration?.coresExpanded ?? model.socInitialCoreDisclosure
    }
    private var moves: Bool { !macDisplay.held && effectsVisible && onscreen && !reduceMotion && !fixtureMotion && !frozen }

    var body: some View {
        if macDisplay.held {
            let _ = macDisplay.access?("cores", true)
            card(restoration?.coresPresentation ?? SocCoresPresentation(), active: false)
        } else {
            SocViewportContent(enabled: enabled, retained: restoration?.coresPresentation,
                               onRead: { restoration?.coresPresentation = $0 }, read: currentPresentation) { value, active in
                liveCard(value ?? SocCoresPresentation(), active: active)
            }
        }
    }

    private func currentPresentation() -> SocCoresPresentation {
        macDisplay.access?("cores", false)
        let sampler = model.socLive
        let value = SocCoresPresentation(groups: sampler.coreSlots?.map(\.group) ?? [], failed: sampler.coreLoadsFailed,
                                         hasReading: sampler.hasCoreReading)
        if let values = macDisplay.values {
            let shape = value.groups.map(\.coreIndices)
            if restoration?.coresPresentation?.groups.map(\.coreIndices) != shape {
                values.headings = values.headings.filter { shape.contains($0.key) }
                values.loads.removeAll()
            }
            restoration?.coresPresentation = value
        }
        return value
    }

    private func card(_ presentation: SocCoresPresentation, active: Bool) -> some View {
        let groups = presentation.groups
        let gap: CGFloat = width < 1040 && groups.count >= 3 ? 28 : width < 1160 || groups.count >= 3 ? 36 : 48
        return SocCard(title: L.socCoresTitle, caption: presentation.failed ? L.socCoreOffline : L.socGroupAverage, trailing: {
            if presentation.canDisclose {
                if active && effectsVisible { toggle }
                else { toggleLabel.accessibilityHidden(true) }
            }
        }) {
            if groups.isEmpty || (!presentation.hasReading && !presentation.failed) {
                Group {
                    if active || macDisplay.held { SocWait() }
                    else { Color.clear.accessibilityHidden(true) }
                }
                .frame(height: 56)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    SocDividedColumns(count: groups.count, spacing: gap) {
                        ForEach(groups, id: \.coreIndices) { group in
                            SocCoreGroupHeading(group: group, sampler: macDisplay.held ? nil : model.socLive, compact: width < 1040,
                                                failed: presentation.failed, enabled: active)
                        }
                    }
                    if presentation.canDisclose && expanded {
                        detail(groups, active: active)
                            .padding(.vertical, 16).padding(.horizontal, 17)
                            .background(DS3.row, in: RoundedRectangle(cornerRadius: 18))
                            .padding(.top, 18)
                            .transition(moves ? .socFold(entrance: 0.17, delay: 0.045, exit: 0.12) : .identity)
                    }
                }
            }
        }
    }

    private func liveCard(_ presentation: SocCoresPresentation, active: Bool) -> some View {
        card(presentation, active: active)
        .onChange(of: active && effectsVisible, initial: true) { _, visible in
            onscreen = visible
            if visible {
                interactions?.coresEscape = {
                    guard expanded, toggleFocused else { return false }
                    setExpanded(false)
                    return true
                }
            } else {
                fold.cancel()
                interactions?.coresEscape = nil
            }
        }
        .onChange(of: presentation.canDisclose) { _, available in
            if !available { fold.cancel() }
        }
        .onDisappear {
            fold.cancel()
            interactions?.coresEscape = nil
        }
    }

    private var toggle: some View {
        Button { setExpanded(!expanded) } label: { toggleLabel.contentShape(Rectangle()) }
        .buttonStyle(.plain)
        .focused($toggleFocused)
        .accessibilityLabel(expanded ? L.socCollapse : L.socCoresDisclose)
        .accessibilityValue(expanded ? L.socCoresDisclose : "")
        .accessibilityIdentifier("soc-core-disclosure")
    }

    private var toggleLabel: some View {
        HStack(spacing: 6) {
            Text(expanded ? L.socCollapse : L.socCoresDisclose)
            Image(systemName: "chevron.down").rotationEffect(.degrees(expanded ? 180 : 0)).font(.system(size: 12))
        }
        .font(.system(size: 12.5, weight: .semibold))
        .frame(minWidth: 108, minHeight: 29)
        .foregroundStyle(expanded ? DS3.accentInk : DS3.inkSoft)
        .background(DS3.field, in: Capsule())
        .overlay { Capsule().strokeBorder(DS3.lineStrong, lineWidth: 1) }
    }

    private func setExpanded(_ expanded: Bool) {
        restoration?.coresExpanded = expanded
        guard moves else {
            fold.cancel()
            disclosure = expanded
            return
        }
        let token = fold.begin()
        withAnimation(SocMotion.tier(0.45), completionCriteria: .removed) {
            disclosure = expanded
        } completion: {
            _ = fold.settle(token)
        }
    }

    private func detail(_ groups: [CoreGroup], active: Bool) -> some View {
        let total = groups.reduce(0) { $0 + $1.coreIndices.count }
        let rows = total <= 8 ? 1 : width >= 1160 ? 2 : total >= 20 ? 4 : total >= 18 ? 3 : 2
        let counts = groups.map { ($0.coreIndices.count + rows - 1) / rows }
        return VStack(spacing: 16) {
            ForEach(0..<rows, id: \.self) { row in
                SocDividedColumns(count: counts.reduce(0, +), spacing: 26,
                                  divisions: counts.dropLast().indices.map { counts.prefix($0 + 1).reduce(0, +) }) {
                    ForEach(Array(groups.enumerated()), id: \.element.coreIndices) { index, group in
                        let groupColumns = counts[index]
                        ForEach(0..<groupColumns, id: \.self) { column in
                            let cellIndex = row * groupColumns + column
                            if group.coreIndices.indices.contains(cellIndex) {
                                SocCoreCell(group: group, index: cellIndex, sampler: macDisplay.held ? nil : model.socLive, enabled: active)
                            } else {
                                Color.clear.frame(height: 29).accessibilityHidden(true)
                            }
                        }
                    }
                }
            }
        }
    }

    static func groupColor(_ name: String?) -> Color {
        switch name {
        case "Performance": return DS3.s1
        case "Efficiency": return DS3.s8
        case "Super": return DS3.s9
        default: return DS3.s4
        }
    }

    static func hue(_ index: Int) -> Color {
        switch index % 3 {
        case 0: return DS3.s1
        case 1: return DS3.s8
        default: return DS3.s9
        }
    }
}

/// The dividers sit inside the gutters and never change the cell proposal.
struct SocDividedColumns<Content: View>: View {
    let count: Int
    let spacing: CGFloat
    var divisions: [Int]? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        EqualColumnsLayout(columns: max(1, count), spacing: spacing) { content() }
            .overlay {
                if count > 1 {
                    GeometryReader { geometry in
                        let cell = max(0, (geometry.size.width - CGFloat(count - 1) * spacing) / CGFloat(count))
                        ForEach(divisions ?? Array(1..<count), id: \.self) { slot in
                            Rectangle().fill(DS3.line).frame(width: 1)
                                .position(x: CGFloat(slot) * (cell + spacing) - spacing / 2, y: geometry.size.height / 2)
                        }
                    }
                    .accessibilityHidden(true).allowsHitTesting(false)
                }
            }
    }
}

private struct SocCoreGroupHeading: View {
    let group: CoreGroup
    let sampler: SocLiveSampler?
    let compact: Bool
    let failed: Bool
    let enabled: Bool
    @Environment(\.macDisplay) private var macDisplay

    private struct Readings: Equatable {
        let mean: Double?
        let frequency: FrequencyState
    }

    var body: some View {
        if macDisplay.held {
            let _ = macDisplay.access?("heading", true)
            let saved = macDisplay.values?.headings[group.coreIndices]
            heading(saved.map { Readings(mean: failed ? nil : $0.mean, frequency: $0.frequency) }, active: false)
        } else {
            SocViewportContent(enabled: enabled, read: {
                macDisplay.access?("heading", false)
                let slot = sampler?.coreSlots?.first { $0.group.coreIndices == group.coreIndices }
                let mean = failed ? nil : sampler?.groupMeans[group.coreIndices]
                let frequency = slot?.frequency ?? .notYet
                macDisplay.values?.headings[group.coreIndices] = (mean, frequency)
                return Readings(mean: mean, frequency: frequency)
            }) { value, active in
                heading(value, active: active)
            }
        }
    }

    private func heading(_ value: Readings?, active: Bool) -> some View {
        let mean = value?.mean
        let color = SocCoresCard.groupColor(group.name)
        let title = group.name == "Super" ? L.socCoreSuper : SocCoresCardModel.typeName(group.name)
        let context = L.socCoreCount(group.count)
        let frequency = SocCoresCardModel.frequency(value?.frequency ?? .notYet)
        let extra = frequency.text == "—" ? nil : frequency.text
        let help = failed ? L.socCoreOffline : mean == nil ? L.socGroupMissingHelp
            : mean == 0 ? L.socGroupIdleHelp : L.socGroupMeanHelp
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center, spacing: 7) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: compact ? 14 : 14.5, weight: .bold))
                        .tracking(-0.1).lineLimit(1)
                    Text([context, extra].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 12.5)).foregroundStyle(DS3.muted).lineLimit(1)
                        .socHelp(frequency.text == "—" ? L.socGroupClockMissing : frequency.help ?? L.socFrequencyHelp,
                                 active: active)
                }
                Spacer(minLength: 0)
                if !failed {
                    Text(mean.map { "\(SocGroupSummary.wholePercent($0))%" } ?? "—")
                        .font(.system(size: compact ? 24 : 26, weight: .heavy)).tracking(-0.78)
                        .monospacedDigit().lineLimit(1).layoutPriority(1)
                }
            }
            .frame(minHeight: 42)
            if (active || macDisplay.held) && !failed {
                SocRail(fraction: mean.map { $0 / 100 }, color: color, height: 7,
                        dashedWhenMissing: true, outlined: group.name == "Efficiency")
            } else {
                Color.clear.frame(height: 7).accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(help)
        .socHelp(help, active: active)
    }
}

private struct SocCoreCell: View {
    let group: CoreGroup
    let index: Int
    let sampler: SocLiveSampler?
    let enabled: Bool
    @Environment(\.macDisplay) private var macDisplay

    var body: some View {
        if macDisplay.held {
            let _ = macDisplay.access?("cell", true)
            let key = group.coreIndices.indices.contains(index) ? group.coreIndices[index] : nil
            cell(key.flatMap { macDisplay.values?.loads[$0] }, active: false)
        } else {
            SocViewportContent(enabled: enabled, read: {
                macDisplay.access?("cell", false)
                guard group.coreIndices.indices.contains(index) else { return nil as Int? }
                let slot = sampler?.coreSlots?.first { $0.group.coreIndices == group.coreIndices }
                let load = slot.flatMap { $0.cells.indices.contains(index) ? $0.cells[index].load : nil }
                macDisplay.values?.loads[group.coreIndices[index]] = load
                return load
            }) { value, active in
                cell(value ?? nil, active: active)
            }
        }
    }

    private func cell(_ load: Int?, active: Bool) -> some View {
        let id = SocCoresCardModel.cellID(groupName: group.name, index: index)
        let text = load.map { "\(fmtFixed(Double($0), decimals: 0))%" } ?? "—"
        let help = load == nil ? L.socCoreMissing(id) : "\(id), \(text)"
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(id).font(.system(size: 12, weight: .medium)).foregroundStyle(DS3.muted)
                Spacer(minLength: 0)
                Text(text).font(.system(size: 15, weight: .bold)).monospacedDigit()
                    .foregroundStyle(load == nil ? DS3.muted : DS3.ink)
            }
            .lineLimit(1)
            if active || macDisplay.held {
                SocRail(fraction: load.map { Double($0) / 100 }, color: SocCoresCard.groupColor(group.name),
                        height: 5, dashedWhenMissing: true)
                    .accessibilityIdentifier("soc-core-bar")
            } else {
                Color.clear.frame(height: 5).accessibilityHidden(true)
            }
        }
        .socHelp(help, active: active)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(help)
    }
}

// MARK: - Grid layout

/// Cells in `k` equal columns (gap 12 x 10), `k` from `SocCoresCardModel.columns(count:cellsArea:)`. The cells area is
/// the proposed width, nothing measured from the cells, so no size feeds back (`no-measured-size-feedback`).
/// Modelled on `EqualColumnsLayout` (Views/HomeSectionTiles.swift).
struct SocCoreGridLayout: Layout {
    static let columnGap: CGFloat = 12
    static let rowGap: CGFloat = 10
    static let cellHeight: CGFloat = 26
    /// Design 7.5: a cell is at least 96 pt wide.
    static let minCellWidth: CGFloat = 96

    private func width(_ proposal: ProposedViewSize, count n: Int) -> CGFloat {
        if let w = proposal.width, w.isFinite { return w }
        // nil or infinite proposal: one row at the minimum cell width (never infinite, so the result is finite).
        return CGFloat(n) * Self.minCellWidth + CGFloat(max(0, n - 1)) * Self.columnGap
    }

    private func height(rows: Int) -> CGFloat {
        CGFloat(rows) * Self.cellHeight + CGFloat(max(0, rows - 1)) * Self.rowGap
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let n = subviews.count
        guard n > 0 else { return .zero }
        let w = width(proposal, count: n)
        let k = SocCoresCardModel.columns(count: n, cellsArea: w)
        return CGSize(width: w, height: height(rows: (n + k - 1) / k))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let n = subviews.count
        guard n > 0 else { return }
        let k = SocCoresCardModel.columns(count: n, cellsArea: bounds.width)
        let cellWidth = max(0, (bounds.width - Self.columnGap * CGFloat(k - 1)) / CGFloat(k))
        for (i, subview) in subviews.enumerated() {
            let row = i / k, col = i % k
            subview.place(at: CGPoint(x: bounds.minX + CGFloat(col) * (cellWidth + Self.columnGap),
                                      y: bounds.minY + CGFloat(row) * (Self.cellHeight + Self.rowGap)),
                          anchor: .topLeading,
                          proposal: ProposedViewSize(width: cellWidth, height: Self.cellHeight))
        }
    }
}
