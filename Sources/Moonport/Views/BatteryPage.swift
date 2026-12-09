// Views/BatteryPage.swift
// REDESIGN-BATTERY / BATTERY-PAGE-DESIGN: the Battery section page: page bar (Back, icon, title, sub line, macOS
// condition capsule) over three cards: Now (BatteryNowCard), Capacity and health (BatteryCapacityCard) and Battery in
// use (BatteryUseCard). All texts and states come from the pure `BatteryPageModel`; this file places the cards, runs the
// 3 s read loop and holds the capsule's scroll-to-condition state.

import SwiftUI

@MainActor
struct BatteryPage: View {
    let model: AppModel
    let router: NavigationRouter
    let width: LiveWindowWidth

    /// Named coordinate space of the page root: the condition label's and the bar's frames are compared in it.
    nonisolated static let space = "battery-page"

    @State private var pulse: CardID? = nil
    @State private var barBottom: CGFloat = 0
    @State private var conditionHidden = false
    @State private var conditionFocusRequest = 0
    /// R16: the Use card's latched controller-current row is showing; keeps the card mounted when nothing else is left.
    @State private var useRowLatched = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var animated: Bool { !reduceMotion && !DS3Motion.isFrozen && !model.isPaused }

    /// Builds the page model once per input change and passes it to the bar and the three cards.
    var body: some View {
        let m = BatteryPageModel.make(batteryPageInput(model))
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    BatteryNowCard(model: model, width: width, page: m)
                        .id(CardID.batnow)
                        .sectionFocusPulse(pulse == .batnow)
                        .ds3Appear(delay: 0.08)
                    // The lower cards are wrapped only when they render: no empty wrapper takes part in layout.
                    if m.capacity != nil {
                        BatteryCapacityCard(model: model, width: width, barBottom: barBottom,
                                            onConditionHidden: { conditionHidden = $0 },
                                            conditionFocusRequest: conditionFocusRequest, page: m)
                            .id(CardID.bathero)
                            .sectionFocusPulse(pulse == .bathero)
                            .ds3Appear(delay: 0.14)
                    }
                    if m.history != nil || m.details != nil || useRowLatched {
                        BatteryUseCard(model: model, router: router, width: width, page: m,
                                       onLatchChange: { useRowLatched = $0 })
                            .id(CardID.bathist)
                            .sectionFocusPulse(pulse == .bathist)
                            .ds3Appear(delay: 0.20)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 36)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentMargins(.top, 16, for: .scrollContent)
            .ds3KeepFocusScroll(pulse, top: .batnow, proxy: proxy, router: router)
            .safeAreaInset(edge: .top, spacing: 0) {
                BatteryPageBar(model: model, onBack: { _ = router.back() },
                               onStatus: {
                                   withAnimation(animated ? .smooth(duration: 0.4) : nil) {
                                       proxy.scrollTo(BatteryCapacityCard.conditionAnchor, anchor: .top)
                                   }
                                   conditionFocusRequest += 1
                               },
                               conditionHidden: conditionHidden, page: m)
                    .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .named(Self.space)).maxY }) {
                        barBottom = $0
                    }
            }
            .coordinateSpace(.named(Self.space))
            .task(id: router.navigationSerial) {
                // Deep link: scroll the focused card under the bar (Now is already on top) and pulse it.
                let d = router.destination
                guard d.page == .battery, let f = d.focus else { return }
                if f != .batnow { proxy.scrollTo(f, anchor: .top) }
                pulse = f
                try? await Task.sleep(for: .seconds(3))
                pulse = nil
            }
            .task { await model.runBatteryLoop() }
        }
        .ds3Appear(offset: CGSize(width: 28, height: 0), scale: 1, animation: DS3Motion.page)
    }
}

// MARK: - Input

/// Internal: the snapshot states build the cards from fixture models through the same input.
@MainActor
func batteryPageInput(_ model: AppModel) -> BatteryPageModel.Input {
    // Same input as Home (BATTERY-HEALTH-UNIFY): the report the assessment came from, then the live sample.
    let merged = BatteryInfo.merged(live: model.battery, report: model.homeReport.battery)
    return .init(detail: model.batteryDetail, condition: merged?.condition, block: model.batteryBlock.phase,
                 history: model.history.state.mac_history, capacityPercent: merged?.maxCapacity,
                 prefersRaw: model.settings.batteryShowsRawMac)
}

// MARK: - Page bar

/// Internal (not private): the visual fixture renders it. No Refresh: readings update every 3 s.
@MainActor
struct BatteryPageBar: View {
    let model: AppModel
    let onBack: () -> Void
    /// Activating the capsule scrolls to the condition label; nil for the visual fixture.
    var onStatus: (() -> Void)? = nil
    /// Less than half of the condition label shows below the bar: the capsule expands to its text.
    var conditionHidden = false
    /// The page passes its once-built model; nil (fixtures) builds it here.
    var page: BatteryPageModel? = nil

    var body: some View {
        let m = page ?? BatteryPageModel.make(batteryPageInput(model))
        SectionPageBar(symbol: m.symbol, title: Page.battery.title, sub: m.sub, subIsFailure: false, onBack: onBack) {
            DS3StatusTag(tone: m.status.tone.tagTone, text: m.status.text, form: conditionHidden ? .expanded : .compact,
                         action: m.status.navigates ? onStatus : nil, animated: !model.isPaused,
                         a11yLabel: m.status.a11yLabel)
                .accessibilityIdentifier("battery-status")
        } trailing: {
            EmptyView()
        }
    }
}
