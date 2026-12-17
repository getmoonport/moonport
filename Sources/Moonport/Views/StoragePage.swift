// Views/StoragePage.swift
import SwiftUI
import Synchronization

@MainActor
extension AppModel {
    var storageDisk: StorageDisk {
        let sizes = storage.folderSizes
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let items = StoragePageModel.freeable(homeDirs: sizes?.homeDirs, homeCaches: sizes?.homeCaches, home: home,
                                              trash: sizes?.storageTrashMeasurement(at: home + "/.Trash") ?? .unknown,
                                              includeTrash: storage.trashPhase != .refreshing && storage.trashPhase != .stale)
        return StorageDisk(disk, lowPercent: storage.presentation.lowPercent ?? settings.lowSpacePercent, items: items)
    }

    var storageInventory: StorageInventory {
        let report = homeReport
        return StorageInventory(report.smart, smartctlPresent: report.smartctlPresent)
    }

    func storageStatus(selected: String?) -> StorageStatus {
        let inventory = storageInventory
        return StorageStatus(disk: storageDisk, inventory: inventory, selected: inventory.selection(selected))
    }
}

struct StorageScrollMeasurement: Equatable {
    let extent: StorageScrollExtent
    let contentHeight: CGFloat
}

@MainActor @Observable
final class StorageInteraction: StorageTopologyRecipient {
    let router: NavigationRouter
    var segment: FoldersSegment
    var selection = StorageInventory.Selection()
    var pin: StorageDisk.Field?
    var preview: StorageDisk.Field?
    var trash = StorageTrashPanel()
    var visible = Set<StorageStatus.Target>()
    private var resumeCompactTarget: StorageStatus.Target?
    var viewport: CGRect = .zero
    var stickyBottom: CGFloat = 0
    var jump: StorageJump?
    @ObservationIgnored private var dispatchedJump: (id: UUID, y: CGFloat)?
    var scrollMeasurement: StorageScrollMeasurement?
    var scrollExtent: StorageScrollExtent? { scrollMeasurement?.extent }
    var viewportCards: Set<CardID> = [.disk, .folders, .smart]
    var focusTag = false

    // Store settled display values independently of each slot's mounted views.
    // A visible window may return from full occlusion while the app is still inactive.
    let diskPresentation = StoragePresentationCache<StorageDiskCard.Presented>()
    let folderPresentation = StoragePresentationCache<FolderDisplay>()
    let smartPresentation = StoragePresentationCache<StorageSmartCard.Presented>()
    let barPresentation = StoragePresentationCache<StoragePageBar.Presented>()

    var ownsEscape: Bool { selection.pickerOpen || trash.open || pin != nil }

    init(router: NavigationRouter, presentation: StoragePresentation = .init()) {
        self.router = router
        segment = router.destination.foldersSegment ?? presentation.segment
        selection.id = presentation.selected
        selection.pickerOpen = presentation.picker
        pin = presentation.pin
        preview = presentation.preview
        focusTag = presentation.focusTag
        if let visibleTarget = presentation.visible { visible.insert(visibleTarget) }
        trash = StorageTrashPanel(initial: presentation.panel)
    }

    var storageSelectionID: String? { selection.id }

    func storageTopologyChanged(_ inventory: StorageInventory) {
        var next = selection
        next.reconcile(inventory)
        if next != selection { selection = next }
    }

    func storageTopologyResumed(selectionID: String?) {
        let next = StorageInventory.Selection(id: selectionID)
        if next != selection { selection = next }
    }

    func activate(_ model: AppModel) {
        let status = model.storageStatus(selected: selection.id)
        guard let target = status.navigationTarget, router.destination.page == .storage else { return }
        selection.pickerOpen = false
        if case .drive(let id, _) = target { selection.id = id }
        jump = StorageJump(route: router.navigationSerial, target: target, kind: status.kind)
    }

    func valid(_ request: StorageJump, model: AppModel) -> Bool {
        request == jump && request.matches(model.storageStatus(selected: selection.id), route: router.navigationSerial,
                                           active: router.destination.page == .storage && router.mode == .mac
                                               && !router.isReportShown && !model.isPaused)
    }

    func pendingScrollY(_ request: StorageJump, landing: StorageJumpLanding) -> CGFloat? {
        guard request == jump, landing.isReady, !landing.hasLanded else { return nil }
        let scroll = landing.scroll
        let y = min(max(0, landing.scrollY), scroll.maximum - scroll.minimum)
        // We reached the closest attainable placement and the source still
        // cannot be read. Release the forced mount without moving focus.
        guard abs(y - (scroll.offset - scroll.minimum)) > 1 else {
            jump = nil
            return nil
        }
        return y
    }

    func takeScrollCommand(_ request: StorageJump, y: CGFloat, model: AppModel) -> Bool {
        guard valid(request, model: model) else { return false }
        if let dispatchedJump, dispatchedJump.id == request.id, dispatchedJump.y == y { return false }
        dispatchedJump = (request.id, y)
        return true
    }

    func scrollPhaseChanged(_ phase: ScrollPhase) {
        if phase == .interacting || phase == .decelerating { jump = nil }
    }

    func finishJump(_ request: StorageJump, at target: StorageStatus.Target, landing: StorageJumpLanding,
                    model: AppModel, keyboard: () -> Void, accessibility: () -> Void) {
        guard request.target == target, landing.hasLanded, valid(request, model: model) else { return }
        // The diagnostic has observed the new viewport. Hold its slot even if
        // the slot's separate visibility callback has yet to be delivered.
        viewportCards.insert(target.card)
        keyboard()
        accessibility()
        jump = nil
    }

    func escape() {
        if selection.pickerOpen {
            selection.pickerOpen = false
        } else if trash.open {
            trash.cancel()
        } else if pin != nil {
            pin = nil
            AccessibilityNotification.Announcement(L.memSelectionCleared).post()
        }
        router.isInlineConfirmOpen = ownsEscape
    }

    func statusIsCompact(_ target: StorageStatus.Target?) -> Bool {
        if let target, resumeCompactTarget == target, viewportCards.contains(target.card) { return true }
        return StorageVisibility.compact(target, visible: visible)
    }

    func recordDiagnosticVisibility(_ target: StorageStatus.Target, readable: Bool) {
        if readable != visible.contains(target) {
            if readable { visible.insert(target) } else { visible.remove(target) }
        }
        if resumeCompactTarget == target { resumeCompactTarget = nil }
    }

    func statusTargetChanged(_ target: StorageStatus.Target?) {
        if let resumeCompactTarget, resumeCompactTarget != target { self.resumeCompactTarget = nil }
    }

    func suspend(preservingPresentation: Bool) {
        // The inactive presentation keeps its tag form. Geometry for the
        // same diagnostic replaces this seed on its first live reading.
        let last = barPresentation.last
        resumeCompactTarget = preservingPresentation && last?.compact == true ? last?.status.target : nil
        jump = nil
        preview = nil
        selection.pickerOpen = false
        router.isInlineConfirmOpen = false
    }

    func reset() {
        resumeCompactTarget = nil
        jump = nil
        selection.pickerOpen = false
        selection.focusID = nil
        trash.invalidate()
        pin = nil
        preview = nil
        router.isInlineConfirmOpen = false
    }
}

enum StoragePageActivity: Equatable {
    case live, inactive, hidden

    static func resolve(routed: Bool, onScreen: Bool, paused: Bool) -> Self {
        guard routed && onScreen else { return .hidden }
        return paused ? .inactive : .live
    }
}

struct StoragePage: View {
    let model: AppModel
    let router: NavigationRouter
    let breakpoints: PageBreakpoints
    @State private var ui: StorageInteraction
    @State private var pulse: CardID?
    @State private var statusPosition = ScrollPosition()
    @State private var onScreen = true
    @State private var lastRoute: Int?
    private var activity: StoragePageActivity {
        StoragePageActivity.resolve(
            routed: router.mode == .mac && router.destination.page == .storage && !router.isReportShown,
            onScreen: onScreen && !(DS3Motion.isFrozen && model.isPaused), paused: model.isPaused
        )
    }
    nonisolated static let space = "storage-page"
    nonisolated static let contentSpace = "storage-scroll-content"
    nonisolated static let scrollTopMargin: CGFloat = 16

    init(model: AppModel, router: NavigationRouter, breakpoints: PageBreakpoints) {
        self.init(model: model, ui: StorageInteraction(router: router, presentation: model.storage.presentation),
                  breakpoints: breakpoints)
    }

    init(model: AppModel, ui: StorageInteraction, breakpoints: PageBreakpoints) {
        self.model = model
        router = ui.router
        self.breakpoints = breakpoints
        _ui = State(initialValue: ui)
    }

    var body: some View {
        let activity = activity
        let showing = activity == .live
        GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    StorageCards(model: model, ui: ui, width: max(0, viewport.size.width - 100), proxy: proxy,
                                 pulse: pulse, active: showing, visibleInactive: activity == .inactive)
                        .environment(\.storageFillViewport, ui)
                        .environment(\.storageStatusPosition, $statusPosition)
                        .padding(.horizontal, 28)
                        .padding(.bottom, 36)
                        .coordinateSpace(.named(Self.contentSpace))
                }
                .scrollPosition($statusPosition)
                .scrollDisabled(!showing)
                .onScrollPhaseChange { _, phase in
                    if showing { ui.scrollPhaseChanged(phase) }
                }
                .onChange(of: statusPosition.isPositionedByUser) { _, byUser in
                    if showing && byUser { ui.jump = nil }
                }
                .contentMargins(.top, Self.scrollTopMargin, for: .scrollContent)
                .onScrollGeometryChange(for: StorageScrollMeasurement?.self) { geometry in
                    guard showing else { return nil }
                    let first = -geometry.contentInsets.top
                    // Translate both scroll limits into the inset-relative contentOffset coordinates.
                    let length = geometry.contentSize.height - geometry.containerSize.height + geometry.contentInsets.bottom
                    let extent = StorageScrollExtent(offset: geometry.contentOffset.y, minimum: first,
                                                     maximum: first + max(0, length))
                    return StorageScrollMeasurement(extent: extent, contentHeight: geometry.contentSize.height)
                } action: { _, measurement in ui.scrollMeasurement = measurement }
                .ds3KeepFocusScroll(showing && ui.jump == nil ? pulse : nil, top: .disk, proxy: proxy, router: router)
                .safeAreaInset(edge: .top, spacing: 0) {
                    StorageSlot(mounted: activity != .hidden, activity: showing) {
                        StoragePageBar(model: model, ui: ui) { _ = router.back() }
                    }
                    .onGeometryChange(for: CGFloat?.self) {
                        showing ? $0.frame(in: .named(Self.space)).maxY : nil
                    } action: { if let bottom = $0 { ui.stickyBottom = bottom } }
                }
                .coordinateSpace(.named(Self.space))
                .onChange(of: ui.jump) { _, request in
                    if request != nil { pulse = nil }
                }
                .onChange(of: showing ? viewport.size : nil, initial: true) { _, size in
                    if let size { ui.viewport = CGRect(origin: .zero, size: size) }
                }
                .task(id: showing ? router.navigationSerial : nil) {
                    guard showing, lastRoute != router.navigationSerial else { return }
                    lastRoute = router.navigationSerial
                    let d = router.destination
                    guard d.page == .storage, let f = d.focus else { return }
                    if f != .disk { proxy.scrollTo(f, anchor: .top) }
                    pulse = f
                    try? await Task.sleep(for: .seconds(3))
                    if !Task.isCancelled { pulse = nil }
                }
            }
        }
        .modifier(StorageEntrance(active: showing, delay: 0))
        .transaction { if !showing { $0.disablesAnimations = true; $0.animation = nil } }
        .background {
            if !DS3Motion.isFrozen { StorageWindowObserver(visible: $onScreen) }
        }
        .onChange(of: activity) { _, activity in
            guard activity != .live else { return }
            pulse = nil
            ui.suspend(preservingPresentation: activity == .inactive)
        }
        .onChange(of: router.navigationSerial) { ui.reset(); ui.segment = router.destination.foldersSegment ?? .home; pulse = nil }
        .onChange(of: showing && ui.ownsEscape, initial: true) { _, owns in router.isInlineConfirmOpen = owns }
        .background {
            if showing && ui.ownsEscape {
                Button(action: ui.escape) { EmptyView() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel(L.storageConfirmCancel)
                    .accessibilityHidden(true).allowsHitTesting(false).focusable(false)
                    .frame(width: 0, height: 0).opacity(0)
            }
        }
        .onDisappear { ui.reset() }
    }
}

struct StorageCards: View {
    let model: AppModel
    let ui: StorageInteraction
    let width: CGFloat
    var proxy: ScrollViewProxy?
    var pulse: CardID?
    var active = true
    var visibleInactive = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            card(.disk, delay: 0.08) {
                StorageDiskCard(model: model, ui: ui, width: width)
            }
            card(.folders, delay: 0.14) {
                StorageFoldersCard(model: model, ui: ui, width: width, proxy: proxy)
            }
            card(.smart, delay: 0.20) {
                StorageSmartCard(model: model, ui: ui, width: width, proxy: proxy)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: active, initial: true) { _, showing in
            if showing { model.storage.topologyMonitor.start(model, recipient: ui) }
            else { model.storage.topologyMonitor.suspend(model, recipient: ui) }
        }
        .onDisappear { model.storage.topologyMonitor.stop(ui) }
    }
    private func card<Content: View>(_ id: CardID, delay: Double, @ViewBuilder content: @escaping () -> Content) -> some View {
        StorageViewportCard(ui: ui, id: id, active: active, visibleInactive: visibleInactive, anchored: proxy != nil, pulse: pulse == id,
                            delay: delay, content: content).id(id)
    }
}

struct StoragePageBar: View {
    // Same diagnostic pattern as DS3Appear. Tests compare a delta across teardown.
    static var bodyUpdates = 0
    private static func recordUpdate() { bodyUpdates += 1 }
    let model: AppModel
    let ui: StorageInteraction
    let onBack: () -> Void
    @StoragePalette private var pal
    @Environment(\.storageIsLive) private var live
    struct Presented {
        let name: String
        let status: StorageStatus
        let compact: Bool
        let busy: Bool
    }

    var body: some View {
        if let shown = presented(live: live) { bar(shown) }
    }

    func presented(live: Bool) -> Presented? {
        ui.barPresentation.read(live: live, current: presentation)
    }

    private func presentation() -> Presented {
        Self.recordUpdate()
        let name = model.homeReport.smart?.first { $0.device == "internal" }?.title ?? L.storageInternalDrive
        let status = model.storageStatus(selected: ui.selection.id)
        return Presented(name: name, status: status, compact: ui.statusIsCompact(status.target),
                         busy: model.storage.isCountingSizes)
    }

    private func bar(_ shown: Presented) -> some View {
        let status = shown.status
        return HStack(spacing: 14) {
            Button(action: onBack) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left").font(.system(size: 11, weight: .bold))
                    Text(L.commonThisMac)
                }.padding(.leading, -4)
            }
            .buttonStyle(DS3ButtonStyle(kind: .secondary, height: 32, hPad: 14, topRim: 1))
            .accessibilityLabel(L.homeBackA11y).accessibilityIdentifier("page-back").layoutPriority(1)
            Image(systemName: Page.storage.symbol).font(.system(size: 25)).foregroundStyle(DS3.accentInk)
                .frame(width: 44, height: 44)
                .background(DS3.chip, in: RoundedRectangle(cornerRadius: 16))
                .ds3InsetRims(RoundedRectangle(cornerRadius: 16), top: DS3.rimHi, ring: pal.lineStrong)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(Page.storage.title).font(.system(size: 22, weight: .bold)).tracking(-0.65).lineLimit(1)
                Text(shown.name).font(.system(size: 13)).foregroundStyle(pal.muted).lineLimit(1).help(shown.name)
            }
            Spacer(minLength: 0)
            DS3StatusTag(tone: status.tone.tag, text: status.text, form: shown.compact ? .compact : .expanded,
                         action: status.target == nil ? nil : { ui.activate(model) }, animated: live && !DS3Motion.isFrozen,
                         a11yLabel: label(status), storageStyle: true, showFocus: live && ui.focusTag, inert: !live)
                .id(live)
                .accessibilityIdentifier("storage-status").layoutPriority(1)
            refresh(busy: shown.busy).layoutPriority(1)
        }
        .padding(.horizontal, 28).padding(.vertical, 14).frame(minHeight: 72)
        .background { DS3GlassBar() }
        .overlay(alignment: .bottom) { pal.line.frame(height: 1) }
        .onChange(of: status) {
            guard live else { return }
            ui.statusTargetChanged(status.target)
            if let jump = ui.jump, !ui.valid(jump, model: model) { ui.jump = nil }
        }
    }

    private func label(_ status: StorageStatus) -> String {
        guard let target = status.target else { return status.text }
        if case .drive = target { return "\(status.text), \(L.storageGoSmart)" }
        return "\(status.text), \(L.storageGoDisk)"
    }

    private func refresh(busy: Bool) -> some View {
        Button { model.storage.refreshNow() } label: {
            ZStack {
                Text(L.commonRefresh).opacity(busy ? 0 : 1)
                Text(L.commonRefreshing).opacity(busy ? 1 : 0)
            }.frame(minWidth: 80).accessibilityHidden(true)
        }
        .buttonStyle(DS3ButtonStyle(kind: .secondary, height: 32, hPad: 14))
        .disabled(busy).ds3BusyValue(busy)
        .accessibilityLabel(busy ? L.commonRefreshing : L.storageRefreshA11y)
        .accessibilityIdentifier("storage-refresh")
    }
}

extension EnvironmentValues {
    @Entry var storageStatusPosition: Binding<ScrollPosition>? = nil
}

struct StorageDiagnostic: ViewModifier {
    let target: StorageStatus.Target
    let model: AppModel
    let ui: StorageInteraction
    var supported = true
    @Environment(\.storageIsLive) private var live
    @Environment(\.storageStatusPosition) private var statusPosition
    @FocusState private var focused: Bool
    @AccessibilityFocusState private var accessibilityFocused: Bool
    @State private var command: Command?

    private struct Command: Equatable {
        let request: StorageJump
        let y: CGFloat
    }

    private struct Reading: Equatable {
        let target: StorageStatus.Target
        let visible: Bool
        let jump: StorageJump?
        let landing: StorageJumpLanding?
    }

    @ViewBuilder func body(content: Content) -> some View {
        if live {
            diagnostic(content)
        } else {
            content
        }
    }

    private func diagnostic(_ content: Content) -> some View {
        let viewport = ui.viewport, bottom = ui.stickyBottom
        let request = supported && ui.jump?.target == target ? ui.jump : nil
        let scroll = request == nil ? nil : ui.scrollMeasurement
        let isDiskTop = target == .diskTop
        let clearance = isDiskTop ? StoragePage.scrollTopMargin : 12
        return content
            .focusable(supported, interactions: .edit).focused($focused)
            .accessibilityFocused($accessibilityFocused)
            .onGeometryChange(for: Reading.self) { geometry in
                let frame = geometry.frame(in: .named(StoragePage.space))
                let visible = supported && StorageVisibility.readable(frame, viewport: viewport, stickyBottom: bottom)
                let landing = scroll.flatMap { measurement -> StorageJumpLanding? in
                    let contentSpace = NamedCoordinateSpace.named(StoragePage.contentSpace)
                    guard let contentBounds = geometry.bounds(of: contentSpace),
                          abs(contentBounds.height - measurement.contentHeight) <= 1 else { return nil }
                    // Read the offset and anchor from this layout pass. A
                    // separately reported scroll offset can lag this frame.
                    let contentY = geometry.frame(in: contentSpace).minY
                    let scrollY = geometry.frame(in: .scrollView(axis: .vertical)).minY
                    // The named scroll space starts at the inset content top.
                    let minimum = measurement.extent.minimum
                    let extent = StorageScrollExtent(offset: minimum + contentY - scrollY, minimum: minimum,
                                                    maximum: measurement.extent.maximum)
                    let anchor = isDiskTop ? frame.minY - contentY : frame.minY
                    return StorageJumpLanding(focusFrame: frame, anchorTop: anchor, viewport: viewport,
                                              stickyBottom: bottom, clearance: clearance, scroll: extent)
                }
                return Reading(target: target, visible: visible, jump: request, landing: landing)
            } action: { old, new in
                guard !model.isPaused else { return }
                if old.target != new.target { ui.visible.remove(old.target) }
                if !isDiskTop, !viewport.isEmpty { ui.recordDiagnosticVisibility(new.target, readable: new.visible) }
                guard let request = new.jump, let landing = new.landing, landing.isReady else {
                    command = nil
                    return
                }
                if landing.hasLanded {
                    ui.finishJump(request, at: target, landing: landing, model: model,
                                  keyboard: { focused = true }, accessibility: { accessibilityFocused = true })
                } else {
                    command = ui.pendingScrollY(request, landing: landing).map { Command(request: request, y: $0) }
                }
            }
            .task(id: command) {
                guard let command, let statusPosition, !Task.isCancelled,
                      ui.takeScrollCommand(command.request, y: command.y, model: model) else { return }
                var position = statusPosition.wrappedValue
                position.scrollTo(y: command.y)
                statusPosition.wrappedValue = position
            }
            .onDisappear {
                ui.visible.remove(target)
                if let request, request == ui.jump { ui.jump = nil }
            }
    }
}

// Keep only the slot's last placement when its child is absent. A mounted child
// always sizes from the current proposal, including on the first pass after resize.
private struct StorageSlotLayout: Layout {
    final class Placement: Sendable { let size = Mutex(CGSize.zero) }
    let placement: Placement
    let live: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let previous = placement.size.withLock { $0 }
        guard let child = subviews.first else { return previous }
        let size = child.sizeThatFits(proposal)
        return live ? size : CGSize(width: size.width, height: max(size.height, previous.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        if live { placement.size.withLock { $0 = bounds.size } }
        child.place(at: bounds.origin, proposal: .init(width: bounds.width, height: live ? bounds.height : nil))
    }
}

struct StorageSlot<Content: View>: View {
    let mounted: Bool
    var activity: Bool? = nil
    @Environment(\.storageIsLive) private var inheritedActivity
    @State private var placement = StorageSlotLayout.Placement()
    @ViewBuilder let content: () -> Content
    var body: some View {
        let live = activity ?? inheritedActivity
        StorageSlotLayout(placement: placement, live: live) {
            if mounted {
                content().transition(.identity)
                    .environment(\.storageIsLive, live)
                    .transformEnvironment(\.ds3PointerTracker) { if !live { $0 = nil } }
                    .allowsHitTesting(live).accessibilityHidden(!live)
            }
        }
    }
}

private struct StorageViewportCard<Content: View>: View {
    let ui: StorageInteraction
    let id: CardID
    let active: Bool
    let visibleInactive: Bool
    let anchored: Bool
    let pulse: Bool
    let delay: Double
    let content: () -> Content
    var body: some View {
        let viewport = ui.viewport, top = ui.stickyBottom
        let active = self.active, anchored = self.anchored
        let requested = ui.jump?.target.card == id
        let inViewport = !anchored || ui.viewportCards.contains(id) || viewport.isEmpty
        let mounted = (active && (inViewport || requested)) || (visibleInactive && inViewport)
        StorageSlot(mounted: mounted, activity: active) {
            content().sectionFocusPulse(active && pulse)
        }
        .modifier(StorageEntrance(active: active && mounted, delay: delay))
        .onGeometryChange(for: Bool?.self) { g in
            guard active else { return nil }
            guard anchored, !viewport.isEmpty, g.size.height > 0 else { return true }
            let rect = g.frame(in: .named(StoragePage.space))
            return rect.maxY > top && rect.minY < viewport.maxY
        } action: { visible in
            guard let visible, visible != ui.viewportCards.contains(id) else { return }
            if visible { ui.viewportCards.insert(id) } else { ui.viewportCards.remove(id) }
        }
    }
}

private struct StorageEntrance: ViewModifier {
    let active: Bool
    let delay: Double
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var shown = false

    func body(content: Content) -> some View {
        let snap = !active || reduced || DS3Motion.isFrozen
        let page = delay == 0
        content
            .opacity(shown || snap ? 1 : 0)
            .scaleEffect(shown || snap || page ? 1 : DS3Motion.appearScale)
            .offset(shown || snap ? .zero : CGSize(width: page ? 28 : 0, height: page ? 0 : DS3Motion.appearOffsetY))
            .task(id: snap) {
                guard !shown else { return }
                if snap { shown = true; return }
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                guard !Task.isCancelled else { return }
                withAnimation(page ? DS3Motion.page : DS3Motion.appear) { shown = true }
            }
    }
}

// The app gate can stay open for a second window. Observe this window independently.
private struct StorageWindowObserver: NSViewRepresentable {
    @Binding var visible: Bool
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.visible = $visible }
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.stop() }

    final class Probe: NSView {
        var visible: Binding<Bool>?
        private var pending: Task<Void, Never>?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                         NSWindow.didDeminiaturizeNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: name, object: window)
            }
            refresh()
        }
        @objc private func refresh() {
            pending?.cancel()
            pending = Task { @MainActor [weak self] in
                guard !Task.isCancelled, let self, let window else { return }
                visible?.wrappedValue = window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
            }
        }
        func stop() {
            pending?.cancel()
            NotificationCenter.default.removeObserver(self)
        }
    }
}
