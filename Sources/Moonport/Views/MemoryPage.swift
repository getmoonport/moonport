// Views/MemoryPage.swift
// REDESIGN-MEMORY / MEMORY-PAGE-DESIGN: the Memory section page: page bar (Back, icon, title, sub line, pressure
// status tag) over the Overview card (MemoryOverviewCard.swift) and the ranking card (MemoryRankingCard.swift).
// The bar's texts and the card captions come from the pure `MemoryPageModel`; this file only places them.

import SwiftUI

@MainActor
struct MemoryPage: View {
    let model: AppModel
    let router: NavigationRouter

    /// Named coordinate space of the page root: the pressure reading's and the bar's frames are compared in it (D19).
    nonisolated static let space = "memory-page"

    @State private var pulse: CardID? = nil
    @State private var barBottom: CGFloat = 0
    @State private var pressureHidden = false
    @State private var pressureFocusRequest = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var animated: Bool { !reduceMotion && !DS3Motion.isFrozen }

    /// Reads no live model field (only `router.navigationSerial` / `destination`): the bar and the cards do the
    /// reading, so a 2 s tick never re-evaluates the page itself (same rule as `CPUPage`).
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    MemoryOverviewCard(model: model, router: router, barBottom: barBottom,
                                       onPressureHidden: { pressureHidden = $0 },
                                       pressureFocusRequest: pressureFocusRequest)
                        .id(CardID.usage)
                        .sectionFocusPulse(pulse == .usage || pulse == .comp)
                        .ds3Appear(delay: 0.08)
                    MemoryRankingCard(model: model)
                        .id(CardID.procs)
                        .sectionFocusPulse(pulse == .procs)
                        .ds3Appear(delay: 0.14)
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 36)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentMargins(.top, 16, for: .scrollContent)
            .ds3KeepFocusScroll(pulse, top: .usage, proxy: proxy, router: router)
            .safeAreaInset(edge: .top, spacing: 0) {
                MemoryPageBar(model: model, onBack: { _ = router.back() },
                              onPressure: {
                                  withAnimation(animated ? .smooth(duration: 0.4) : nil) {
                                      proxy.scrollTo(MemoryOverviewCard.pressureAnchor, anchor: .top)
                                  }
                                  pressureFocusRequest += 1
                              },
                              pressureHidden: pressureHidden)
                    .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .named(Self.space)).maxY }) {
                        barBottom = $0
                    }
            }
            .coordinateSpace(.named(Self.space))
            .task(id: router.navigationSerial) {
                // Deep link: scroll the focused card under the bar (Usage is already on top) and pulse it.
                let d = router.destination
                guard d.page == .memory, let f = d.focus else { return }
                if f != .usage { proxy.scrollTo(f, anchor: .top) }
                pulse = f
                try? await Task.sleep(for: .seconds(3))
                pulse = nil
            }
        }
        .ds3Appear(offset: CGSize(width: 28, height: 0), scale: 1, animation: DS3Motion.page)
    }
}

// MARK: - Page bar

/// Internal (not private): the visual fixture renders it.
@MainActor
struct MemoryPageBar: View {
    let model: AppModel
    let onBack: () -> Void
    /// Activating the pressure tag scrolls to the pressure reading; nil for the visual fixture.
    var onPressure: (() -> Void)? = nil
    /// Less than half of the pressure reading shows below the bar: the status tag expands to its text.
    var pressureHidden = false

    var body: some View {
        let m = MemoryPageModel.header(memoryPageInput(model, narrow: false))
        SectionPageBar(symbol: Page.memory.symbol, title: Page.memory.title, sub: m.sub, subIsFailure: m.subIsFailure,
                       onBack: onBack) {
            DS3StatusTag(tone: tone(m.tag), text: m.tagText, form: pressureHidden ? .expanded : .compact,
                         action: [.low, .medium, .high].contains(m.tag) ? onPressure : nil,
                         animated: !model.isPaused)
        } trailing: {
            EmptyView()
        }
    }

    private func tone(_ t: MemoryTagKind) -> DS3Tag.Tone {
        switch t {
        case .low: return .green
        case .medium: return .amber
        case .high: return .hot
        case .unknown, .loading: return .neutral
        case .failed: return .hot
        }
    }
}

@MainActor
func memoryPageInput(_ model: AppModel, narrow: Bool) -> MemoryPageModel.Input {
    MemoryPageModel.Input(mem: model.mem, swap: model.swap, pressure: model.memPressure,
                          installedBytes: model.headerSystem?.memBytes, block: model.memoryBlock.phase,
                          intervalSeconds: model.settings.fastIntervalSeconds, narrow: narrow)
}
