// Views/HomeAttentionCard.swift
// REDESIGN-HOME (stage B): the top of Home — scan-failed banner, the attention card (hero count,
// task rows, "You can" shortcuts), the All-good line and the First-scan card. Values are
// 02-home.md §1 and the prototype `This Mac Home v2.dc.html:60-120`.
//
// Decision 1 = option A (user, 2026-10-18): while a section page is still the interim page, a row's verb
// button runs today's action (`HomeTask.legacyAction`); the row itself always navigates.

import SwiftUI

// MARK: - Small shared pieces

/// Dot with a 4 pt halo at 0.16 (00 §4.1).
private struct HomeToneDot: View {
    let tone: HomeTone
    var size: CGFloat = 8

    var body: some View {
        Circle().fill(tone.base)
            .frame(width: size, height: size)
            .background(Circle().fill(tone.base.opacity(0.16)).frame(width: size + 8, height: size + 8))
            .accessibilityHidden(true)
    }
}

/// "checked at hh:mm" (muted) or, after a failed scan, "last check hh:mm" (hotInk); nothing without a time.
private struct HomeCheckedLine: View {
    let scan: HomeScan

    var body: some View {
        switch scan {
        case .ok(let t), .refreshing(let t):
            Text(L.homeCheckedAt(HomeModel.hhmm(t)))
                .font(.system(size: 12.5)).monospacedDigit().foregroundStyle(DS3.muted).lineLimit(1)
        case .failed(_, let t?):
            Text(L.homeLastCheck(HomeModel.hhmm(t)))
                .font(.system(size: 12.5)).monospacedDigit().foregroundStyle(DS3.hotInk).lineLimit(1)
        case .failed(_, nil), .firstScan:
            EmptyView()
        }
    }
}

extension View {
    /// 1 pt ring around a card whose content holds a hot item (attention card, hot tiles).
    func homeHotRing(_ on: Bool, cornerRadius r: CGFloat = 30) -> some View {
        overlay {
            if on {
                RoundedRectangle(cornerRadius: r, style: .continuous)
                    .strokeBorder(DS3.hot.opacity(0.40), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - Scan banner

@MainActor
struct HomeScanBannerSlot: View {
    let model: AppModel
    @Environment(\.macDisplay) private var macDisplay

    var body: some View {
        if case .failed(let failure, let lastGood) = scan {
            HStack(spacing: 12) {
                Text(L.homeScanFailed(timedOut: failure == .timedOut, lastGood: lastGood.map(HomeModel.hhmm)))
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(DS3.hotInk)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isStaticText)
                if macDisplay.held {
                    Text(L.commonTryAgain).font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DS3.ink).padding(.horizontal, 14).frame(height: 30)
                        .background(DS3.chip, in: Capsule()).layoutPriority(1)
                } else {
                    Button(L.commonTryAgain) { model.refreshReport(trigger: .button) }
                        .buttonStyle(DS3ButtonStyle(kind: .secondary, height: 30, hPad: 14))
                        .accessibilityLabel(L.commonTryAgain)
                        .layoutPriority(1)
                }
            }
            .padding(EdgeInsets(top: 7, leading: 18, bottom: 7, trailing: 7))
            .ds3TintPanel(DS3.hot, from: 0.12, to: 0.12, ring: 0.40, cornerRadius: 999)
        }
    }
    private var scan: HomeScan {
        macDisplay.access?("scan", macDisplay.held)
        if macDisplay.held { return macDisplay.values?.home.map { HomeModel.scan($0.input.scan) } ?? .firstScan }
        return HomeModel.scan(model.blockState(.scan))
    }
}

// MARK: - Attention slot

/// Chooses between the First-scan card, the attention card, the All-good line and nothing.
@MainActor
struct HomeAttentionSlot: View {
    let model: AppModel
    let router: NavigationRouter
    let width: LiveWindowWidth
    /// The first supplied value selects the entrance branch for this mount.
    @State var animatesEntrance: Bool = true
    var coverShowAll: Bool? = nil
    @Environment(\.macDisplay) private var macDisplay

    var body: some View {
        let (scan, hasTasks) = status
        slot(scan: scan, hasTasks: hasTasks)
            .homeEntrance(delay: 0.06, enabled: animatesEntrance)
    }

    private var status: (HomeScan, Bool) {
        macDisplay.access?("attention", macDisplay.held)
        if macDisplay.held {
            guard let input = macDisplay.values?.home?.input else { return (.firstScan, false) }
            return (HomeModel.scan(input.scan), !input.assessment.items.isEmpty)
        }
        return (HomeModel.scan(model.blockState(.scan)), !model.assessment.items.isEmpty)
    }

    @ViewBuilder
    private func slot(scan: HomeScan, hasTasks: Bool) -> some View {
        if scan == .firstScan {
            HomeFirstScanCard(inert: macDisplay.held)
        } else if hasTasks {
            HomeAttentionCard(model: model, router: router, width: width,
                              initialShowAll: coverShowAll ?? macDisplay.values?.expanded ?? false,
                              rendersCover: coverShowAll != nil)
        } else if case .failed(_, nil) = scan {
            EmptyView()
        } else {
            HomeAllGoodLine(model: model, heldScan: macDisplay.held ? scan : nil)
        }
    }
}

// MARK: - Attention card

@MainActor
struct HomeAttentionCard: View {
    let model: AppModel
    let router: NavigationRouter
    let width: LiveWindowWidth

    /// The model-owned dispatch for the rows' verb buttons (HIDDEN-CONTENT-WORK: Home is unmounted while a page is
    /// open, so this state must not live in the card). Internal so HomeAdviceDispatchTests can check the sharing.
    var dispatch: AdviceActionDispatch { model.homeAdviceDispatch }
    @State private var showAll: Bool
    @State private var disclosureOwner: UUID = UUID()
    private let rendersCover: Bool
    @Environment(\.macDisplay) private var macDisplay

    init(model: AppModel, router: NavigationRouter, width: LiveWindowWidth, initialShowAll: Bool = false, rendersCover: Bool = false) {
        self.model = model
        self.router = router
        self.width = width
        self.rendersCover = rendersCover
        _showAll = State(initialValue: initialShowAll)
    }

    var body: some View {
        let (scan, tasks, chips) = readings
        let anyHot = tasks.contains { $0.tone == .hot }
        let card = HStack(alignment: .top, spacing: 16) {
            hero(tasks: tasks, scan: scan, anyHot: anyHot)
                .modifier(HeroColumnWidth(width: width))
                .frame(maxHeight: .infinity)
            right(tasks: tasks, chips: chips)
                .frame(maxWidth: .infinity)
        }
        // Vertical only: equal column heights. (The horizontal variant is the header-row trap.)
        .fixedSize(horizontal: false, vertical: true)
        .padding(22)
        .ds3GlassCard(cornerRadius: 30)
        .homeHotRing(anyHot)
        if rendersCover || macDisplay.held {
            card
        } else {
            let owner = disclosureOwner
            card
                .adviceActionDialogs(dispatch)
                .onAppear {
                    macDisplay.values?.expanded = showAll
                    router.homeCoverDisclosureOwner = owner
                    router.homeCoverDisclosure = { [value = $showAll] in value.wrappedValue }
                }
                .onChange(of: showAll) { _, expanded in macDisplay.values?.expanded = expanded }
                .onDisappear {
                    if router.homeCoverDisclosureOwner == owner {
                        router.homeCoverDisclosure = nil
                        router.homeCoverDisclosureOwner = nil
                    }
                    dispatch.dismissConfirmations()   // a confirmation must not reappear on remount
                }
        }
    }

    private var readings: (HomeScan, [HomeTask], [HomeChip]) {
        macDisplay.access?("tasks", macDisplay.held)
        if macDisplay.held {
            guard let input = macDisplay.values?.home?.input else { return (.firstScan, [], []) }
            let tasks = HomeModel.tasks(input.assessment, report: input.report, disk: input.disk, battery: input.battery)
            return (HomeModel.scan(input.scan), tasks, macDisplay.values?.chips ?? [])
        }
        let input = HomeInput.attention(model)
        let tasks = HomeModel.tasks(input.assessment, report: input.report, disk: input.disk, battery: input.battery)
        let chips = HomeModel.chips(input)
        macDisplay.values?.chips = chips
        return (HomeModel.scan(input.scan), tasks, chips)
    }

    // MARK: Hero

    private func hero(tasks: [HomeTask], scan: HomeScan, anyHot: Bool) -> some View {
        let tone: HomeTone = anyHot ? .hot : .amber
        let hot = tasks.filter { $0.tone == .hot }.count
        let warn = tasks.count - hot
        return VStack(alignment: .leading, spacing: 0) {
            Text(L.homeMacStatus)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tone.ink)
                .lineLimit(1)
            Spacer(minLength: 12)
            VStack(alignment: .leading, spacing: 4) {
                Text(L.homeTaskCount(tasks.count))
                    .font(.system(size: 40, weight: .heavy))
                    .tracking(-1.2)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(L.homeNeedAttention(tasks.count))
                    .font(.system(size: 13))
                    .foregroundStyle(DS3.inkSoft)
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            VStack(spacing: 6) {
                countRow(tone: .hot, label: L.homeCriticalCount, count: hot)
                countRow(tone: .amber, label: L.homeWarnings, count: warn)
            }
            Spacer(minLength: 12)
            HomeCheckedLine(scan: scan)
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .ds3TintPanel(tone.base, from: 0.18, to: 0.06, ring: 0.42, cornerRadius: 20, top: DS3.rimMid)
        .accessibilityElement(children: .combine)
    }

    private func countRow(tone: HomeTone, label: String, count: Int) -> some View {
        HStack(spacing: 11) {
            HomeToneDot(tone: tone)
            Text(label).font(.system(size: 13.5)).foregroundStyle(DS3.inkSoft).lineLimit(1)
            Spacer(minLength: 4)
            Text("\(count)").font(.system(size: 17, weight: .bold)).monospacedDigit()
        }
        .padding(.vertical, 9)
        .padding(.horizontal, 12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(DS3.row))
        .ds3InsetRims(RoundedRectangle(cornerRadius: 14, style: .continuous), ring: DS3.line)
    }

    // MARK: Right column

    private func right(tasks: [HomeTask], chips: [HomeChip]) -> some View {
        let expanded = macDisplay.held ? (macDisplay.values?.expanded ?? showAll) : showAll
        let shown = (expanded || tasks.count <= 4) ? tasks : Array(tasks.prefix(4))
        let errors = currentErrors
        let taskDispatch = macDisplay.held ? nil : dispatch
        return VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 4) {
                ForEach(shown) { task in
                    HomeTaskRow(task: task, model: model, dispatch: taskDispatch) {
                        router.navigate(to: task.destination)
                    }
                }
                if tasks.count > 4 {
                    let title = expanded ? L.commonShowLess : L.homeShowAll(tasks.count)
                    if macDisplay.held {
                        Text(title).font(.system(size: 13, weight: .semibold)).monospacedDigit()
                            .foregroundStyle(DS3.accentInk).frame(maxWidth: .infinity).frame(height: 38)
                    } else {
                        HomeShowAllButton(title: title) { showAll.toggle() }
                    }
                }
            }
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(DS3.row))
            .ds3InsetRims(RoundedRectangle(cornerRadius: 22, style: .continuous), ring: DS3.line)

            if !chips.isEmpty { youCan(chips) }
            if let e = errors.advice {
                Text(e).font(.system(size: 12.5)).foregroundStyle(DS3.hotInk)
            }
            if let e = errors.brew {
                Text(e).font(.system(size: 12.5)).foregroundStyle(DS3.hotInk)
            }
        }
    }

    private var currentErrors: (advice: String?, brew: String?) {
        if macDisplay.held { return macDisplay.values?.errors ?? (nil, nil) }
        let errors = (model.security.adviceError, model.brew.upgradeError)
        macDisplay.values?.errors = errors
        return errors
    }

    /// What a «You can» chip does. Static so a test can press it without a window. The confirmation opens first, then the page.
    static func activate(_ chip: HomeChip, timeMachine: TimeMachineController, router: NavigationRouter) {
        if chip.opensDeleteConfirm { timeMachine.requestSnapshotDelete() }
        router.navigate(to: chip.destination)
    }

    private func youCan(_ chips: [HomeChip]) -> some View {
        FlowLayout(spacing: 8) {
            Text(L.homeYouCan)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(DS3.muted)
                .padding(.trailing, 2)
                .frame(height: 28)
            ForEach(chips) { chip in
                let label = HStack(spacing: 6) {
                        Text(chip.object).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(DS3.ink)
                        if let v = chip.value {
                            Text(v).font(.system(size: 12.5, weight: .medium)).foregroundStyle(DS3.muted).monospacedDigit()
                        }
                    }
                    .lineLimit(1)
                    .padding(.horizontal, 11)
                    .frame(height: 28)
                    .background(Capsule().fill(DS3.chip))
                    .ds3InsetRims(Capsule(), ring: DS3.lineStrong)
                    .contentShape(Capsule())
                if macDisplay.held {
                    label
                } else {
                    Button { Self.activate(chip, timeMachine: model.timeMachine, router: router) } label: { label }
                        .buttonStyle(.plain)
                        .accessibilityLabel(chip.accessibilityText)
                }
            }
        }
    }
}

/// RESIZE-WIDTH-STATE: the hero column's width, derived from the window width, never from this card's own size
/// (`no-measured-size-feedback`): 0.8 fr of 0.8 fr + 2 fr over the card's inner width. The one per-drag-frame read
/// of `LiveWindowWidth.value` lives in this modifier's body, so a live resize re-evaluates only this frame,
/// not the card body (tasks, chips, rows, glass).
struct HeroColumnWidth: ViewModifier {
    let width: LiveWindowWidth
    nonisolated static func heroWidth(window w: CGFloat) -> CGFloat { max(220, (w - 56 - 44 - 16) * 0.8 / 2.8) }
    func body(content: Content) -> some View {
        content.frame(width: Self.heroWidth(window: width.value))
    }
}

// MARK: - Show all

/// Internal: the History table's «Show all (n) / Show less» reuses it (10-history: Home button verbatim).
struct HomeShowAllButton: View {
    let title: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(DS3.accentInk)
                .frame(maxWidth: .infinity)
                .frame(height: 38)
                .background {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(hover ? DS3.lens : Color.clear)
                        .animation(.easeOut(duration: 0.16), value: hover)
                }
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityLabel(title)
    }
}

// MARK: - Task row

/// NOT a `Button`: it contains one. The row opens the section; the verb button runs the action.
@MainActor
private struct HomeTaskRow: View {
    let task: HomeTask
    let model: AppModel
    let dispatch: AdviceActionDispatch?
    let onOpen: () -> Void

    @State private var hover = false

    private var busy: Bool { dispatch?.busy(for: task.legacyAction) == true }

    private var help: String {
        task.wakeHolderKeys.isEmpty ? task.help : "\(task.help) \(L.attnWakeIgnoreHint)"
    }

    /// Object, then the state in the tone's ink, as one Text so both truncate as one line.
    private var objectAndState: Text {
        let font = Font.system(size: 14.5, weight: .semibold)
        let object = Text(task.object).font(font)
        let state = Text(" " + task.state).font(font).foregroundStyle(task.tone.ink)
        return Text("\(object)\(state)")
    }

    private func runVerb() {
        guard let dispatch, !busy else { return }
        if let a = task.legacyAction { dispatch.handle(a, id: task.id) } else { onOpen() }
    }

    var body: some View {
        if dispatch == nil {
            layout
        } else {
            layout
                .background {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(hover ? DS3.lens : Color.clear)
                        .animation(.easeOut(duration: 0.16), value: hover)
                }
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .onHover { hover = $0 }
                .onTapGesture(perform: onOpen)
                .help(help)
                .focusable()
                .onKeyPress(.return) { onOpen(); return .handled }
                .onKeyPress(.space) { onOpen(); return .handled }
                .modifier(WakeIgnoreMenu(keys: task.wakeHolderKeys, model: model))
                .accessibilityElement(children: .contain)
        }
    }

    private var layout: some View {
        HStack(spacing: 12) {
            HomeToneDot(tone: task.tone)
            let labels = HStack(alignment: .firstTextBaseline, spacing: 10) {
                objectAndState.lineLimit(1).truncationMode(.tail)
                    .socHelp("\(task.object) \(task.state)", active: dispatch != nil)
                Text(task.section.title).font(.system(size: 12.5)).foregroundStyle(DS3.muted).lineLimit(1)
                    .socHelp(task.section.title, active: dispatch != nil)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if dispatch == nil {
                labels
            } else {
                labels
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel("\(task.object) \(task.state), \(task.section.title)")
                    .accessibilityHint(Text(help))
                    .accessibilityAction { onOpen() }
            }
            if let verb = task.verb {
                if dispatch == nil {
                    Text(verb).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(DS3.ink)
                        .padding(.horizontal, 13).frame(height: 30).background(DS3.chip, in: Capsule())
                        .layoutPriority(1)
                } else {
                    Button(action: runVerb) {
                        Text(verb).dsSwapInPlace(busy) { DS3Spinner(role: .softRing, size: 12) }
                    }
                    .buttonStyle(DS3ButtonStyle(kind: .secondary, height: 30, hPad: 13, fontSize: 12.5))
                    .disabled(busy)
                    .accessibilityLabel("\(verb) — \(task.object)")
                    .ds3BusyValue(busy)
                    .layoutPriority(1)
                }
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(DS3.muted)
                .accessibilityHidden(true)
        }
        .padding(EdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 8))
        .frame(minHeight: 50) // border-box 50 per 02-home.md: padding is inside the min height
    }
}

/// SLEEP-IGNORE-APP: right-click menu on the Sleep row, one entry per holder the item names — never an
/// "ignore all" entry (user decision 2026-10-05). Rows of every other kind have no keys and get no menu;
/// the branch cannot flip for a mounted row because a `.wakeHolders` item always names ≥ 1.
private struct WakeIgnoreMenu: ViewModifier {
    let keys: [WakeHolderKey]
    let model: AppModel

    func body(content: Content) -> some View {
        if keys.isEmpty {
            content
        } else {
            content.contextMenu {
                ForEach(keys, id: \.self) { key in
                    let title = L.attnWakeIgnore(WakeHolders.label(for: key, language: L10nStore.shared.language))
                    Button(title) { model.settings.setWakeHolderIgnored(key, ignored: true) }
                        .accessibilityLabel(title)
                }
            }
        }
    }
}

// MARK: - All good, first scan

@MainActor
struct HomeAllGoodLine: View {
    let model: AppModel
    var heldScan: HomeScan? = nil

    var body: some View {
        HStack(spacing: 12) {
            // Static on purpose (PULSE-COST, user 2026-10-29): motion means «look here»; nothing needs a look when all is good.
            Circle().fill(DS3.green)
                .frame(width: 9, height: 9)
                .background(Circle().fill(DS3.green.opacity(0.22)).frame(width: 15, height: 15))
            Text(L.commonAllGood)
                .font(.system(size: 18, weight: .bold))
                .tracking(-0.22)
                .foregroundStyle(DS3.greenInk)
                .lineLimit(1)
            Text(L.homeNothingNeedsAttention)
                .font(.system(size: 13))
                .foregroundStyle(DS3.muted)
                .lineLimit(1)
                .help(L.homeNothingNeedsAttention)
            Spacer(minLength: 8)
            HomeCheckedLine(scan: heldScan ?? HomeModel.scan(model.blockState(.scan)))
        }
        .padding(.vertical, 18)
        .padding(.horizontal, 22)
        .ds3GlassCard(cornerRadius: 30)
        .accessibilityElement(children: .combine)
    }
}

struct HomeFirstScanCard: View {
    var inert = false

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                if inert { Circle().strokeBorder(DS3.accentInk, lineWidth: 1.5).frame(width: 14, height: 14) }
                else { DS3Spinner(role: .accentRing, size: 14) }
                Text(L.homeFirstScanTitle).font(.system(size: 14, weight: .semibold))
                Text(L.homeFirstScanCaption)
                    .font(.system(size: 13))
                    .foregroundStyle(DS3.muted)
                    .lineLimit(1)
                    .help(L.homeFirstScanCaption)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 14)
            .padding(.horizontal, 18)
            .ds3RowPanel(cornerRadius: 20)
            if inert { ProgressView(value: 0).progressViewStyle(.linear) }
            else { ProgressView().progressViewStyle(.linear) }
        }
        .padding(22)
        .ds3GlassCard(cornerRadius: 30)
        .accessibilityElement(children: .combine)
    }
}
