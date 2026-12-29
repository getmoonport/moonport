// Views/StorageFoldersCard.swift
import SwiftUI

/// Only the latest revision can finish a disclosure. Finder and recounting
/// continue to publish independently of this temporary display buffer.
struct StorageDisclosure<Value> {
    private(set) var revision: UUID?
    private(set) var pending: Value?
    mutating func begin() -> UUID {
        let id = UUID()
        revision = id
        return id
    }
    mutating func buffer(_ next: Value) { pending = next }
    mutating func settle(_ id: UUID) -> Value? {
        guard revision == id else { return nil }
        defer { cancel() }
        return pending
    }
    mutating func cancel() { revision = nil; pending = nil }
}

struct FolderDisplay: Equatable {
    let segment: FoldersSegment
    let trashPhase: StorageController.TrashPhase
    let unknownSize: Bool
    let awaitingPrivacy: Bool
    let phase: FoldersPhase
    let rows: [FolderRow]
    let caption: String
    let fda: String?
    let cachePath: String?
    let missingSystem: Bool
    let trashBytes: Int64?
    var open: Bool
    var error: StorageTrashOutcome?
    var count: Int?
}

struct StorageFoldersCard: View {
    let model: AppModel
    let ui: StorageInteraction
    let width: CGFloat
    let proxy: ScrollViewProxy?

    #if DEBUG
    static var contentEvaluated: (() -> Void)?
    static var testTimelineDate: Date?
    #endif

    @Environment(GlassSettings.self) private var glass: GlassSettings?
    @Environment(\.accessibilityReduceMotion) private var reduced
    private var segment: FoldersSegment { ui.segment }
    @State private var headerVisible = true
    @Environment(\.storageIsLive) private var live
    @State private var display: FolderDisplay?
    @State private var disclosure = StorageDisclosure<FolderDisplay>()
    @State private var focusTask: Task<Void, Never>?
    private var moves: Bool { !reduced && !DS3Motion.isFrozen }
    @FocusState private var focus: StorageTrashPanel.Focus?
    @FocusState private var heading: Bool
    @StoragePalette private var pal

    private var home: String { FileManager.default.homeDirectoryForCurrentUser.path }
    private var trashPath: String { home + "/.Trash" }
    private func trashMeasurement(in sizes: FolderSizes?) -> StorageTrashMeasurement {
        sizes?.storageTrashMeasurement(at: trashPath) ?? .unknown
    }

    private func positiveTrashBytes(_ measurement: StorageTrashMeasurement) -> Int64? {
        guard let bytes = measurement.allocatedBytes, bytes > 0 else { return nil }
        return bytes
    }
    private var compact: Bool { width <= 700 }
    private var stacked: Bool { width <= 480 }
    private var panel: StorageTrashPanel { ui.trash }
    private var controller: StorageController { model.storage }
    private var currentTrashBytes: Int64? { positiveTrashBytes(trashMeasurement(in: controller.folderSizes)) }

    var trashContext: StorageTrashPanel.Context? {
        guard ui.router.destination.page == .storage, ui.router.mode == .mac, segment == .home,
              currentTrashBytes != nil else { return nil }
        return .init(route: ui.router.navigationSerial, segment: segment, row: trashPath)
    }

    var body: some View {
        if live {
            interactiveCard
        } else if let shown = ui.folderPresentation.last {
            card(shown)
        }
    }

    private var interactiveCard: some View {
        Group {
            if DS3Motion.isFrozen {
                card(now: model.now(or: Date()))
            } else {
                liveCard
            }
        }
        .onChange(of: moves) { if !moves { snapDisplay() } }
        .onChange(of: width) {
            if let pending = disclosure.pending { display = pending }
            disclosure.cancel()
        }
        .onChange(of: ui.router.navigationSerial) {
            snapDisplay()
            ui.segment = ui.router.destination.foldersSegment ?? .home
            panel.invalidate()
        }
        .onChange(of: currentTrashBytes != nil) { _, exists in
            if !exists {
                let restore = focus == .row || panel.open || panel.focus == .row || panel.focus == .heading
                panel.invalidate()
                if restore && segment == .home { heading = true }
            }
        }
        .onChange(of: panel.focus, initial: true) { restoreFocus() }
        .onChange(of: controller.trashPhase) { restoreFocus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in restoreFocus() }
        .onDisappear {
            focusTask?.cancel()
            snapDisplay()
            focus = nil
            heading = false
            if case .counting = controller.trashPhase { panel.invalidate() }
            else if panel.open { panel.invalidate() }
        }
    }

    @ViewBuilder private var liveCard: some View {
        #if DEBUG
        if let date = Self.testTimelineDate {
            TimelineView(.explicit([date])) { clock in card(now: model.now(or: clock.date)) }
        } else {
            minuteCard
        }
        #else
        minuteCard
        #endif
    }

    private var minuteCard: some View {
        TimelineView(.everyMinute) { clock in card(now: model.now(or: clock.date)) }
    }

    private func snapDisplay() {
        disclosure.cancel()
        display = nil
    }

    private func update(_ next: FolderDisplay) {
        guard let old = display, moves else {
            disclosure.cancel()
            display = next
            return
        }
        if disclosure.revision != nil {
            disclosure.buffer(next)
            // Cancel is immediate. A failure arriving during close waits for the
            // lower panel to leave before reopening with the matching outcome.
            if !old.open || next.open { return }
        }
        if old.open != next.open {
            let token = disclosure.begin()
            disclosure.buffer(next)
            let motion: Animation = next.open ? .spring(response: 0.35, dampingFraction: 0.7)
                : .timingCurve(0.4, 0, 0.2, 1, duration: 0.26)
            var intermediate = old
            intermediate.open = next.open
            intermediate.count = next.count
            intermediate.error = next.error
            withAnimation(motion, completionCriteria: .removed) {
                display = intermediate
            } completion: {
                guard let buffered = disclosure.settle(token) else { return }
                update(buffered)
                restoreFocus()
            }
        } else {
            let removed = old.trashBytes != nil && next.trashBytes == nil && segment == .home
            let reranked = old.rows.map(\.id) != next.rows.map(\.id) && Set(old.rows.map(\.id)) == Set(next.rows.map(\.id))
            let animation = removed ? CubicBezierCurve.tick.animation(0.28) :
                reranked ? CubicBezierCurve.tick.animation(0.45) : nil
            withAnimation(animation) { display = next }
        }
    }

    private func restoreFocus() {
        guard disclosure.revision == nil, segment == .home, ui.router.destination.page == .storage,
              controller.trashPhase != .refreshing else { return }
        let serial = ui.router.navigationSerial
        focusTask?.cancel()
        guard panel.focus != nil else { return }
        focusTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled, disclosure.revision == nil, ui.router.navigationSerial == serial, segment == .home,
                  let next = panel.takeFocus(active: NSApp.isActive, rowExists: currentTrashBytes != nil) else { return }
            if next == .heading || controller.trashPhase == .stale { heading = true } else { focus = next }
        }
    }

    private func card(now: Date) -> some View {
        #if DEBUG
        Self.contentEvaluated?()
        #endif
        let sizes = controller.folderSizes
        let phase = StoragePageModel.foldersPhase(block: model.foldersBlock.phase, hasCount: sizes != nil)
        let names = segment == .home
            ? StoragePageModel.homeHiddenNames(sizes: sizes, home: home, denied: controller.fdaDenied,
                                               language: L10nStore.shared.language) : []
        let fda = StoragePageModel.fdaNote(names)
        let trash = trashMeasurement(in: sizes)
        let caption = StoragePageModel.foldersCaption(phase: phase, counting: controller.isCountingSizes,
            countedAt: sizes?.countedAt, now: now, trashFreed: nil, someHidden: fda != nil)
        let rows = segment == .home
            ? StoragePageModel.homeRows(homeDirs: sizes?.homeDirs ?? [], homeCaches: sizes?.homeCaches, home: home, trash: trash)
            : StoragePageModel.systemRows(sizes?.serviceDirs ?? [])
        let next = FolderDisplay(segment: segment, trashPhase: controller.trashPhase,
                                 unknownSize: controller.presentation.unknownSize,
                                 awaitingPrivacy: controller.fdaAwaitingReturn,
                                 phase: phase, rows: rows, caption: caption, fda: fda,
                                 cachePath: sizes?.homeCaches?.path, missingSystem: sizes?.serviceDirs == nil,
                                 trashBytes: positiveTrashBytes(trash), open: panel.open, error: panel.error, count: panel.count)
        let shown = ui.folderPresentation.read(live: true) { display ?? next } ?? next
        return card(shown)
            .onChange(of: next, initial: true) { _, new in update(new) }
    }

    private func card(_ shown: FolderDisplay) -> some View {
        StorageCard(title: L.storageFoldersTitle, caption: shown.caption,
                    wait: shown.phase == .wait ? L.storageCounting : nil, headingFocus: live ? $heading : nil) {
            if live {
                StorageSlot(mounted: headerVisible || DS3Motion.isFrozen) {
                    selector(Binding(get: { segment }, set: {
                        guard $0 != segment else { return }
                        panel.invalidate()
                        snapDisplay()
                        ui.segment = $0
                    }))
                }
                .onScrollVisibilityChange(threshold: 0.001) { headerVisible = $0 }
            } else {
                selector(.constant(shown.segment))
            }
        } content: {
            VStack(alignment: .leading, spacing: 14) {
                switch shown.phase {
                case .failedEmpty(let failure): failureNote(failure)
                case .failedWithList(let failure):
                    failureNote(failure)
                    list(shown)
                case .list:
                    if shown.segment == .system && shown.missingSystem { StorageEmpty(text: L.storageUnavailable) }
                    else { list(shown) }
                case .wait: EmptyView()
                }
                permissionNote(shown)
            }
        } waitingFooter: {
            permissionNote(shown)
        }
    }

    private func selector(_ selection: Binding<FoldersSegment>) -> some View {
        DSSlidingSegmented(options: FoldersSegment.allCases, selection: selection, size: .section,
                           groupLabel: L.storageSegA11y, kinetic: true, storageStyle: true, compactLift: width <= 600) {
            $0 == .home ? L.storageSegHome : L.storageSegSystem
        }
    }

    @ViewBuilder private func permissionNote(_ shown: FolderDisplay) -> some View {
        if shown.segment == .home, let text = shown.fda {
            StorageNote(tone: .amber, text: text, stack: compact) {
                Button(L.commonOpenPrivacySettings) { controller.openFullDiskAccessSettings() }
                    .buttonStyle(DS3ButtonStyle(kind: .secondary, height: 32, hPad: 14))
                    .disabled(shown.awaitingPrivacy).ds3BusyValue(shown.awaitingPrivacy)
                    .accessibilityLabel(L.storageFDAButtonA11y)
            }
            .padding(.top, 16)
        }
    }

    private func failureNote(_ failure: BlockFailure) -> some View {
        StorageNote(tone: .hot, text: StoragePageModel.failureNote(failure), stack: stacked) {
            Button(L.commonTryAgain) { controller.retryFolderCount() }
                .buttonStyle(DS3ButtonStyle(kind: .secondary, height: 32, hPad: 14))
                .accessibilityLabel(L.storageCountTryAgainA11y)
        }
        .padding(.top, 16)
    }

    @ViewBuilder private func list(_ shown: FolderDisplay) -> some View {
        let rows = shown.rows
        if rows.isEmpty {
            StorageEmpty(text: L.storageNoFolders)
        } else {
            let columns = FolderColumns(width: width, rows: rows, home: shown.segment == .home)
            VStack(alignment: .leading, spacing: 14) {
                VStack(spacing: 3) {
                    ForEach(rows, id: \.id) { row($0, columns, shown) }
                }
                Text(L.storageRelative).font(.system(size: 12)).foregroundStyle(pal.muted)
                    .frame(minHeight: 18).padding(.horizontal, columns.side).padding(.top, 2)
            }
        }
    }

    private func row(_ row: FolderRow, _ columns: FolderColumns, _ shown: FolderDisplay) -> some View {
        let confirming = row.action == .emptyTrash && shown.open
        let nested = row.id == shown.cachePath
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return VStack(spacing: 0) {
            VStack(spacing: columns.gap) {
                HStack(spacing: columns.gap) {
                    HStack(spacing: 6) {
                        if nested { elbow }
                        Text(row.label).font(.system(size: compact ? 13 : 14, weight: .medium))
                            .lineLimit(1).baselineOffset(0.45)
                    }
                    .frame(width: columns.label, alignment: .leading)
                    .help(nested ? "\(row.id) · \(L.storageNested)" : row.id)
                    StorageRail(fraction: row.fraction, color: pal.rankTone, height: 8, capsuleStyle: .circular)
                    Text(row.value.replacingOccurrences(of: " ", with: "\u{a0}"))
                        .font(.system(size: 15, weight: .bold)).monospacedDigit().tracking(-0.1)
                        .storageNumber(row.value)
                        .frame(width: columns.value, alignment: .trailing)
                    if columns.action > 0 {
                        action(row, confirming: confirming, phase: shown.trashPhase).frame(width: columns.action, alignment: .trailing)
                    }
                }
                .frame(minHeight: 28)
                if stacked && row.action != nil {
                    action(row, confirming: confirming, phase: shown.trashPhase).frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .foregroundStyle(DS3.ink)
            .padding(.vertical, 6).padding(.horizontal, columns.side)
            if confirming {
                VStack(spacing: 0) {
                    pal.line.frame(height: 1).padding(.horizontal, 14)
                    confirmation(shown)
                }
                .transition(moves ? .asymmetric(
                    insertion: .opacity.combined(with: .offset(y: 14)).combined(with: .scale(scale: 0.98)),
                    removal: .opacity.combined(with: .offset(y: 8)).combined(with: .scale(scale: 0.98))
                        .animation(.easeOut(duration: 0.18))) : .identity)
            }
        }
        .background {
            if confirming { shape.fill(glass?.usesMaterial == false ? StorageColors.opaqueOverlay : DS3.overlay) }
        }
        .overlay { if confirming { shape.strokeBorder(pal.lineStrong, lineWidth: 1).allowsHitTesting(false) } }
    }

    private var elbow: some View {
        // The prototype uses a 16-unit viewBox in a 14 pt slot.
        let scale = CGAffineTransform(scaleX: 14.0 / 16, y: 14.0 / 16)
        return Color.clear.frame(width: 14, height: 14).overlay {
            Path { path in
                path.move(to: CGPoint(x: 3.2, y: 3.1))
                path.addLine(to: CGPoint(x: 3.2, y: 7.3))
                path.addArc(center: CGPoint(x: 6.5, y: 7.3), radius: 3.3, startAngle: .degrees(180),
                            endAngle: .degrees(90), clockwise: true)
                path.addLine(to: CGPoint(x: 10.7, y: 10.6))
            }.applying(scale).stroke(DS3.accentInk, style: StrokeStyle(lineWidth: 2.2 * scale.a, lineCap: .round))
            Path { path in
                path.move(to: CGPoint(x: 10.1, y: 7.5))
                path.addQuadCurve(to: CGPoint(x: 10.99, y: 7.07), control: CGPoint(x: 10.1, y: 6.64))
                path.addLine(to: CGPoint(x: 14.24, y: 10.06))
                path.addQuadCurve(to: CGPoint(x: 14.24, y: 11.14), control: CGPoint(x: 14.75, y: 10.6))
                path.addLine(to: CGPoint(x: 10.99, y: 14.13))
                path.addQuadCurve(to: CGPoint(x: 10.1, y: 13.7), control: CGPoint(x: 10.1, y: 14.56))
                path.closeSubpath()
            }.applying(scale).fill(DS3.accentInk)
        }.accessibilityHidden(true)
    }

    @ViewBuilder private func action(_ row: FolderRow, confirming: Bool, phase: StorageController.TrashPhase) -> some View {
        switch row.action {
        case .show(let path):
            Button(L.storageFinder) { AdviceActionRunner.reveal(path) }
                .buttonStyle(FolderActionStyle(compact: compact, danger: false))
                .help(path).accessibilityLabel(L.storageShowA11y(row.label))
        case .emptyTrash:
            if confirming {
                Color.clear.frame(width: 1, height: 28).accessibilityHidden(true).allowsHitTesting(false)
            } else {
                let current = live ? controller.trashPhase : phase
                let stale = current == .stale
                let busy = current != .idle && !stale
                Button {
                    panel.begin(controller: controller, actions: controller.trashActions ?? .finder, context: { trashContext })
                } label: {
                    Text(stale ? L.storageStale : L.storageEmptyTrashButton)
                        .dsSwapInPlace(busy) { StorageBusy(size: 13) }
                }
                .buttonStyle(FolderActionStyle(compact: compact, danger: true))
                .focusable(live && !busy && !stale, interactions: .edit).focused($focus, equals: .row)
                .disabled(busy || stale).ds3BusyValue(busy)
                .accessibilityLabel(stale ? L.storageStale : L.storageEmptyTrashA11y)
                .accessibilityIdentifier("storage-trash")
            }
        case nil: Color.clear.frame(height: 1).accessibilityHidden(true).allowsHitTesting(false)
        }
    }

    private func confirmation(_ shown: FolderDisplay) -> some View {
        let stack = width <= 540
        let layout = stack ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) :
            AnyLayout(HStackLayout(spacing: 18))
        return layout {
            VStack(alignment: .leading, spacing: 6) {
                Text(L.storageConfirmTitle).font(.system(size: 15, weight: .bold)).frame(minHeight: 18.75)
                if let error = shown.error { failure(error) }
                facts(shown)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            confirmationActions(shown).layoutPriority(1)
        }
        .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 12)
        .id("storage-trash-confirm")
        .accessibilityElement(children: .contain).accessibilityIdentifier("storage-trash-confirm")
        .onAppear { if live && panel.open && NSApp.isActive { focus = .cancel } }
        .background { if live && disclosure.revision == nil { StoragePanelReveal(ui: ui, proxy: proxy) } }
    }

    @ViewBuilder private func failure(_ outcome: StorageTrashOutcome) -> some View {
        if case .failed(let detail) = outcome {
            Text(detail.map { "\(L.adviceTrashError): \($0)" } ?? L.adviceTrashError)
                .font(.system(size: 13)).foregroundStyle(BatteryPalette.hotInk)
        } else if outcome == .notPermitted {
            Text(L.adviceTrashNotPermitted).font(.system(size: 13)).foregroundStyle(BatteryPalette.hotInk)
            Button(L.adviceTrashOpenAutomation) { AdviceActionRunner.openPane(AdvicePanes.automation) }
                .buttonStyle(DS3ButtonStyle(kind: .secondary, height: 28, hPad: 12, fontSize: 12.5))
                .accessibilityLabel(L.adviceTrashOpenAutomation)
        }
    }

    private func facts(_ shown: FolderDisplay) -> some View {
        FlowLayout(spacing: 6) {
            HStack(spacing: 10) {
                Text(shown.count.map { L.storageItemCount($0) } ?? L.storageEntire)
                pal.lineStrong.frame(width: 1, height: 12)
                Text(storageCapacity(shown.unknownSize ? nil : shown.trashBytes))
            }.font(.system(size: 14, weight: .bold)).monospacedDigit()
            HStack(spacing: 6) {
                Circle().fill(BatteryPalette.hot).frame(width: 6, height: 6)
                Text(L.storagePermanent).font(.system(size: 11.5, weight: .semibold))
            }
            .foregroundStyle(BatteryPalette.hotInk)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(BatteryPalette.hot.opacity(0.1), in: Capsule())
        }
    }

    private func confirmationActions(_ shown: FolderDisplay) -> some View {
        let layout = width < 255 ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            Button { panel.cancel() } label: { Text(L.storageConfirmCancel).frame(minWidth: 60) }
                .buttonStyle(DS3ButtonStyle(kind: .secondary, height: 30, hPad: 13, fontSize: 12.5))
                .keyboardShortcut(live ? .defaultAction : nil)
                .focusable(live, interactions: .edit).focused($focus, equals: .cancel)
                .accessibilityLabel(L.storageConfirmCancel).accessibilityIdentifier("storage-trash-cancel")
            let title = shown.error == nil ? L.storageConfirmEmpty : L.commonTryAgain
            Button {
                panel.submit(controller: controller, actions: controller.trashActions ?? .finder,
                             context: { trashContext }, release: { ui.router.isInlineConfirmOpen = ui.ownsEscape },
                             requestDiskRead: { [weak model = model] in model?.requestDiskRead() })
            } label: { Text(title).frame(minWidth: 60) }
            .buttonStyle(DS3ButtonStyle(kind: .dangerSolid, height: 30, hPad: 13, fontSize: 12.5, storageStyle: true))
            .accessibilityLabel(title).accessibilityIdentifier("storage-trash-empty")
        }
        .frame(maxWidth: width <= 540 ? .infinity : nil, alignment: .trailing)
    }
}

private struct StoragePanelReveal: View {
    let ui: StorageInteraction
    let proxy: ScrollViewProxy?
    @State private var checked = false
    @State private var revealTask: Task<Void, Never>?

    var body: some View {
        let viewport = ui.viewport, top = ui.stickyBottom
        Color.clear.onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(StoragePage.space)) }) { frame in
            guard !checked, !viewport.isEmpty, !frame.isEmpty else { return }
            checked = true
            guard frame.maxY > viewport.maxY || frame.minY < top else { return }
            revealTask = Task { @MainActor in
                await Task.yield()
                guard !Task.isCancelled, ui.trash.open else { return }
                proxy?.scrollTo("storage-trash-confirm", anchor: frame.minY < top ? .top : .bottom)
            }
        }.onDisappear { revealTask?.cancel() }
    }
}

private struct FolderColumns {
    let side, gap, action, value, label: CGFloat

    @MainActor init(width: CGFloat, rows: [FolderRow], home: Bool) {
        let compact = width <= 700, stack = width <= 480
        side = stack ? 6 : compact ? 10 : 12
        gap = stack ? 7 : compact ? 8 : 12
        let font = NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .bold)
        let button = NSFont.systemFont(ofSize: compact ? 12 : 12.5, weight: .semibold)
        let longest = rows.map { ($0.value as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        value = max(stack ? 0 : compact ? 74 : 88, ceil(longest))
        let actions = [L.storageFinder, L.storageEmptyTrashButton, L.storageStale]
        let widest = actions.map { ($0 as NSString).size(withAttributes: [.font: button]).width }.max() ?? 0
        action = stack || !home ? 0 : max(compact ? 134 : 148, ceil(widest) + (compact ? 16 : 24))
        let available = width - side * 2 - gap * (action > 0 ? 3 : 2) - value - action
        let ratio: CGFloat = stack ? 1 / 1.7 : compact ? 1.1 / 2.1 : 1.15 / 2.7
        label = max(stack ? 95 : compact ? 122 : 150, min(available - (stack ? 32 : compact ? 38 : 65), available * ratio))
    }
}

private struct FolderActionStyle: ButtonStyle {
    let compact: Bool
    let danger: Bool
    @State private var hovering = false
    @Environment(\.storageIsLive) private var live
    @Environment(\.isFocused) private var focused
    @StoragePalette private var pal

    func makeBody(configuration: Configuration) -> some View {
        let active = live && (hovering || focused || configuration.isPressed)
        let red = danger && active
        return configuration.label.font(.system(size: compact ? 12 : 12.5, weight: .semibold)).lineLimit(1)
            .foregroundStyle(red ? BatteryPalette.hotInk : DS3.ink)
            .padding(.horizontal, compact ? 8 : 12).frame(height: 28)
            .background(active && !danger ? DS3.lens : DS3.chip, in: Capsule())
            .overlay { if red { Capsule().fill(BatteryPalette.hot.opacity(0.1)).allowsHitTesting(false) } }
            .ds3InsetRims(Capsule(), top: DS3.rimMid, ring: red ? BatteryPalette.hot.opacity(0.45) : pal.lineStrong)
            .contentShape(Capsule()).onHover { if live { hovering = $0 } }
    }
}
