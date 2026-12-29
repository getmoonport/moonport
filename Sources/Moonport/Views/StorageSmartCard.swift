// Views/StorageSmartCard.swift
import SwiftUI

extension StorageDrive {
    var tone: KVTone {
        switch state {
        case .failing: .hot
        case .worn, .temperature: .amber
        case .ok, .verified: .good
        default: .muted
        }
    }

    @MainActor var name: String { title ?? (id == "internal" ? L.storageInternalDrive : L.storageExternal) }
    @MainActor var location: String { id == "internal" ? L.storageInternal : L.storageExternal }
    @MainActor var subtitle: String {
        if id == "internal" {
            let internalConnection = connection?.location == .internal ? connection : nil
            let hasNVMe = internalConnection.map { $0.storageProtocol == .nvme } ?? isInternalNVMe
            var facts: [String] = []
            if hasNVMe { facts.append("NVMe") }
            if internalConnection?.transport == .appleFabric { facts.append("Apple Fabric") }
            return ([location] + (facts.isEmpty ? ["—"] : facts) + [L.storageLink]).joined(separator: " · ")
        }

        let externalConnection = connection?.location == .external ? connection : nil
        let transport: String
        switch externalConnection?.transport {
        case .usb4: transport = "USB4"
        case .usb: transport = "USB"
        default: transport = "—"
        }
        let link: String
        switch (externalConnection?.transport, externalConnection?.negotiatedBitsPerSecond) {
        case (.usb4, 40_000_000_000): link = L.storageLinkGbitPerSecond(40)
        case (.usb, let bitsPerSecond?):
            if let speed = StorageConnectionReader.USBSpeed(bitsPerSecond: bitsPerSecond) {
                if speed == .low { link = L.storageLinkLowSpeedUSB }
                else if bitsPerSecond >= 1_000_000_000 { link = L.storageLinkGbitPerSecond(bitsPerSecond / 1_000_000_000) }
                else { link = L.storageLinkMbitPerSecond(bitsPerSecond / 1_000_000) }
            } else {
                link = L.storageLink
            }
        default: link = L.storageLink
        }
        return [location, transport, link].joined(separator: " · ")
    }
    @MainActor var verdict: String {
        switch state {
        case .failing: L.storageFailing
        case .worn: L.storageWorn
        case .temperature: L.storageTempWarning
        case .verified: L.storageVerified
        case .ok: L.storageTagOK
        case .partial: L.storagePartial
        case .noData, .unavailable: L.storageNoData
        }
    }

    var diagnostic: StorageStatus.Target? {
        switch state {
        case .failing: .drive(id, .failure)
        case .worn: .drive(id, .wear)
        default: nil
        }
    }
}

private enum StoragePickerAlignment: AlignmentID {
    static func defaultValue(in context: ViewDimensions) -> CGFloat { context[.bottom] }
}

private enum StoragePickerTrailing: AlignmentID {
    static func defaultValue(in context: ViewDimensions) -> CGFloat { context[.trailing] }
}

extension HorizontalAlignment {
    static let storagePickerEdge = HorizontalAlignment(StoragePickerTrailing.self)
}

extension VerticalAlignment {
    static let storagePicker = VerticalAlignment(StoragePickerAlignment.self)
}

// Forward the trigger's alignment guide through the card. Only the outer scroll
// extent grows when the menu extends past the card, leaving the card untouched.
struct StoragePickerOverlay<Card: View, Menu: View>: View {
    @ViewBuilder let card: () -> Card
    @ViewBuilder let menu: () -> Menu

    var body: some View {
        ZStack(alignment: Alignment(horizontal: .storagePickerEdge, vertical: .storagePicker)) {
            card()
            menu().alignmentGuide(.storagePicker) { $0[.top] - 7 }
        }
    }
}

struct StorageSmartCard: View {
    let model: AppModel
    @State private var ui: StorageInteraction
    let width: CGFloat
    let proxy: ScrollViewProxy?
    @Environment(GlassSettings.self) private var glass: GlassSettings?
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.storageIsLive) private var live
    @State private var displayedAdvice: StorageDrive?
    @State private var adviceReady = false
    @State private var menuPresented: Bool?
    @State private var triggerVisible = true
    @FocusState private var focused: String?
    @StoragePalette private var pal
    private var singleColumn: Bool { width <= 620 }
    private static let trigger = "storage-all-drives"
    private static let menuAnchor = "storage-drive-menu"

    init(model: AppModel, ui: StorageInteraction, width: CGFloat, proxy: ScrollViewProxy?) {
        self.model = model
        _ui = State(initialValue: ui)
        self.width = width
        self.proxy = proxy
    }

    // Existing tool-install harness.
    init(model: AppModel, breakpoints: PageBreakpoints, initialSelection: String? = nil) {
        let ui = StorageInteraction(router: NavigationRouter(), presentation: model.storage.presentation)
        ui.selection.id = initialSelection
        self.init(model: model, ui: ui, width: breakpoints.narrow ? 824 : 1050, proxy: nil)
    }

    struct Presented {
        let inventory: StorageInventory
        let current: String?
        let tools: StorageToolsPresentation?
        let stamp: String?
    }

    var body: some View {
        if let shown = ui.smartPresentation.read(live: live, current: presentation) {
            if live { interactiveCard(shown) } else { card(shown) }
        }
    }

    private func presentation() -> Presented {
        let inventory = model.storageInventory
        let tools = model.smart.toolsState == .installed ? nil :
            StorageToolsPresentation(brew: model.smart.toolsState == .needsHomebrew || model.smart.installFailure == .noBrew,
                                       failure: model.smart.installFailure, installing: model.smart.installing)
        return Presented(inventory: inventory, current: inventory.selection(ui.selection.id), tools: tools,
                         stamp: model.smart.updatedAt.map { L.storageSmartUpdatedCaption(HomeModel.hhmm($0)) })
    }

    private func card(_ shown: Presented) -> some View {
        let inventory = shown.inventory
        let current = shown.current
        return StoragePickerOverlay {
            StorageCard(title: L.storageSmartCardTitle, caption: shown.stamp,
                        wait: inventory.waiting ? L.commonCollectingData : nil) { EmptyView() } content: {
                VStack(spacing: 12) {
                    if let drive = inventory.drives.first(where: { $0.id == current }) {
                        selector(inventory, current: drive).padding(.bottom, 2).zIndex(1)
                        if let noteDrive = live && adviceReady ? displayedAdvice : drive, noteDrive.note != nil {
                            advice(noteDrive)
                                .modifier(StorageChangeFade(value: noteDrive.id, initialOpacity: 0.72))
                                .transition(.opacity)
                        }
                        if drive.metrics.showsPanels(toolsNote: shown.tools != nil) {
                            StorageHealth(metrics: drive.metrics, width: width)
                                .modifier(StorageChangeFade(value: drive.id, initialOpacity: 0.72))
                        }
                    } else { StorageEmpty(text: L.storageUnavailable) }
                    if let tools = shown.tools { StorageToolsNote(model: model, compact: width <= 700, shown: tools) }
                }
            }
            .overlay {
                if inventory.failing > 0 {
                    RoundedRectangle(cornerRadius: 30, style: .continuous)
                        .strokeBorder(BatteryPalette.hot.opacity(0.55), lineWidth: 1).allowsHitTesting(false)
                }
            }
        } menu: {
            if live, inventory.drives.count >= 5, menuPresented ?? ui.selection.pickerOpen,
               let drive = inventory.drives.first(where: { $0.id == current }) {
                menu(inventory, current: drive)
                    .frame(width: min(singleColumn ? 370 : 560, width - 8))
                    .id(Self.menuAnchor)
                    .transition(.opacity)
                    .task { [weak ui = ui, proxy] in
                        guard let proxy else { return }
                        await Task.yield()
                        guard !Task.isCancelled, ui?.selection.pickerOpen == true else { return }
                        proxy.scrollTo(Self.menuAnchor)
                    }
            }
        }
    }

    private func interactiveCard(_ shown: Presented) -> some View {
        let inventory = shown.inventory
        return card(shown)
        .onChange(of: inventory.drives.first { $0.id == shown.current }, initial: true) { _, drive in
            let animate = adviceReady && !reduced && !DS3Motion.isFrozen
            withAnimation(animate ? .timingCurve(0.4, 0, 0.2, 1, duration: 0.18) : nil) {
                displayedAdvice = drive
                adviceReady = true
            }
        }
        .onChange(of: inventory, initial: true) { _, next in
            if let focused, focused != Self.trigger, !next.drives.contains(where: { $0.id == focused }) { self.focused = nil }
        }
        .onChange(of: ui.selection.pickerOpen) { _, open in
            withAnimation(DS3Motion.isFrozen ? nil : .easeOut(duration: 0.12)) {
                menuPresented = open
            }
            if !open {
                ui.selection.focusID = nil
                if inventory.drives.count >= 5, triggerVisible, ui.jump == nil { focused = Self.trigger }
            }
        }
        .onDisappear {
            ui.selection.pickerOpen = false
            ui.selection.focusID = nil
            displayedAdvice = nil
            adviceReady = false
            menuPresented = nil
            focused = nil
        }
    }

    @ViewBuilder private func advice(_ drive: StorageDrive) -> some View {
        if let note = drive.note {
            let view = Group {
                if drive.state == .worn {
                    StorageNote(tone: drive.tone, text: note) { EmptyView() }
                } else {
                    Text(note).font(.system(size: 13, weight: .bold))
                        .foregroundStyle(drive.tone.ink(pal))
                        .frame(maxWidth: .infinity, minHeight: 18.2, alignment: .leading)
                }
            }
            if let target = drive.diagnostic {
                view.accessibilityElement(children: .combine).accessibilityLabel(note)
                    .modifier(StorageDiagnostic(target: target, model: model, ui: ui))
            } else { view }
        }
    }

    @ViewBuilder private func selector(_ inventory: StorageInventory, current: StorageDrive) -> some View {
        let count = inventory.drives.count
        if count == 1 {
            identity(current)
        } else if count < 5 {
            EqualColumnsLayout(columns: width <= 700 ? 1 : count == 4 && width < 900 ? 2 : count, spacing: 6) {
                ForEach(inventory.drives) { drive in tile(drive, current: current, menu: false) }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    identity(current)
                    if !singleColumn { counts(inventory) }
                    trigger(count: count)
                        .layoutPriority(1)
                        .onScrollVisibilityChange(threshold: 0.001) { visible in
                            guard live else { return }
                            triggerVisible = visible
                            if !visible && !DS3Motion.isFrozen { ui.selection.pickerOpen = false }
                        }
                        .alignmentGuide(.storagePicker) { $0[.bottom] }
                        .alignmentGuide(.storagePickerEdge) { $0[.trailing] }
                }
                .zIndex(1)
                if singleColumn {
                    counts(inventory).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    @ViewBuilder private func counts(_ inventory: StorageInventory) -> some View {
        if inventory.failing + inventory.worn + inventory.noData > 0 {
            HStack(spacing: 8) {
                countLabel(inventory.failing, L.storageFailureCount(inventory.failing), .hot)
                countLabel(inventory.worn, L.storageWornCount(inventory.worn), .amber)
                countLabel(inventory.noData, L.storageNoDataCount(inventory.noData), .muted)
            }
            .layoutPriority(1)
        }
    }

    private func identity(_ drive: StorageDrive) -> some View {
        DriveIdentity(drive: drive, compact: width <= 480, menu: false)
            .background(pal.field, in: RoundedRectangle(cornerRadius: 16))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("storage-drive-\(drive.id)")
    }

    @ViewBuilder private func countLabel(_ n: Int, _ text: String, _ tone: KVTone) -> some View {
        if n > 0 {
            HStack(spacing: 5) {
                Circle().fill(tone.fill).frame(width: 6, height: 6)
                Text(text).font(.system(size: 12)).foregroundStyle(tone.ink(pal))
            }
            .padding(.horizontal, 3)
        }
    }

    private func trigger(count: Int) -> some View {
        let title = "\(L.storageAllDrives) · \(count)"
        return Button {
            ui.jump = nil
            ui.selection.pickerOpen.toggle()
        } label: {
            HStack(spacing: 7) {
                Text(title).font(.system(size: 12.5, weight: .semibold))
                Image(systemName: "chevron.down").font(.system(size: 12))
                    .rotationEffect(.degrees(live && ui.selection.pickerOpen ? 180 : 0))
                    .animation(reduced || DS3Motion.isFrozen ? nil : .easeOut(duration: 0.18), value: ui.selection.pickerOpen)
            }
            .padding(.horizontal, 12).padding(.vertical, 8).frame(minHeight: 43)
            .background(pal.field, in: RoundedRectangle(cornerRadius: 16))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(live, interactions: .edit).focused($focused, equals: Self.trigger)
        .accessibilityIdentifier(Self.trigger).accessibilityLabel(title)
        .accessibilityValue(live && ui.selection.pickerOpen ? L.storageExpanded : L.storageCollapsed)
    }

    private func tile(_ drive: StorageDrive, current: StorageDrive, menu: Bool) -> some View {
        let selected = drive.id == current.id
        return Button {
            ui.jump = nil
            ui.selection.id = drive.id
            ui.selection.pickerOpen = false
        } label: {
            DriveIdentity(drive: drive, compact: width <= 480, menu: menu)
        }
        .buttonStyle(StorageDriveStyle(selected: selected))
        .focusable(live, interactions: menu ? .edit : .automatic).focused($focused, equals: drive.id)
        .accessibilityLabel([drive.name, drive.subtitle, drive.verdict].joined(separator: ", "))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("storage-drive-\(drive.id)")
    }

    private func menu(_ inventory: StorageInventory, current: StorageDrive) -> some View {
        let columns = singleColumn ? 1 : 2
        let ids = inventory.drives.map(\.id)
        return ScrollViewReader { reader in
            ScrollView {
                EqualColumnsLayout(columns: columns, spacing: 5) {
                    ForEach(inventory.drives) { drive in
                        tile(drive, current: current, menu: true).id(drive.id)
                    }
                }
            }
            .onAppear { focused = current.id; reader.scrollTo(current.id) }
            .onChange(of: focused) { _, next in
                guard let next, ids.contains(next) else { return }
                ui.selection.focusID = next
                reader.scrollTo(next)
            }
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .home, .end, .return]) { press in
                let origin = ids.firstIndex(of: focused ?? current.id) ?? 0
                let destination: Int
                switch press.key {
                case .return:
                    ui.selection.id = ids[origin]
                    ui.selection.pickerOpen = false
                    return .handled
                case .home: destination = 0
                case .end: destination = ids.count - 1
                case .leftArrow: destination = origin - 1
                case .rightArrow: destination = origin + 1
                case .upArrow: destination = origin - columns
                default: destination = origin + columns
                }
                if ids.indices.contains(destination) { focused = ids[destination] }
                return .handled
            }
        }
        .frame(height: min(254, CGFloat((ids.count + columns - 1) / columns) * 52 - 5))
        .padding(8)
        .background {
            if glass?.usesMaterial == false { RoundedRectangle(cornerRadius: 20).fill(StorageColors.opaqueOverlay) }
        }
        .ds3PopPanel(cornerRadius: 20)
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(pal.lineStrong, lineWidth: 1).allowsHitTesting(false))
        .background {
            Color.clear.contentShape(Rectangle()).onTapGesture { ui.selection.pickerOpen = false }
                .frame(width: max(width, ui.viewport.width) * 3, height: max(1000, ui.viewport.height * 3))
        }
    }
}

private struct StorageDriveStyle: ButtonStyle {
    let selected: Bool
    @State private var hover = false
    @State private var visible = true
    @Environment(\.storageIsLive) private var live
    @Environment(\.accessibilityReduceMotion) private var reduced
    @StoragePalette private var pal

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let pressed = live && configuration.isPressed
        let hover = live && self.hover
        let interactive = pressed || hover
        let snaps = !live || DS3Motion.isFrozen || !visible
        let feedback = Animation.easeOut(duration: pressed ? 0.09 : 0.12)
        let settling = selected ? Animation.timingCurve(0.20, 0.75, 0.25, 1.12, duration: 0.36) :
            CubicBezierCurve.tick.animation(0.29)
        let opacity = selected ? 1.0 : pressed ? 0.68 : hover ? 0.26 : 0
        let scale = selected || reduced || snaps
        return configuration.label
            .background {
                shape.fill(DS3.lens)
                    .ds3InsetRims(shape, top: DS3.rimHi, ring: pal.lineStrong)
                    .ds3Elevation(.lens, in: shape)
                    .scaleEffect(x: scale ? 1 : pressed ? 0.985 : hover ? 0.995 : 0.985,
                                 y: scale ? 1 : pressed ? 0.965 : hover ? 0.98 : 0.94)
                    .animation(reduced || snaps ? nil : settling, value: selected)
                    .animation(reduced || snaps ? nil : feedback, value: pressed)
                    .animation(reduced || snaps ? nil : feedback, value: interactive)
                    .opacity(opacity)
                    .animation(snaps ? nil : feedback, value: pressed)
                    .animation(snaps ? nil : feedback, value: hover)
                    .animation(snaps ? nil : .easeOut(duration: reduced ? 0.12 : selected ? 0.22 : 0.17), value: selected)
            }
            .background(pal.field, in: shape)
            .contentShape(shape)
            .onHover { if live { self.hover = $0 } }
            .onScrollVisibilityChange(threshold: 0.001) { if live { visible = $0; if !$0 { self.hover = false } } }
    }
}

private struct DriveIdentity: View {
    let drive: StorageDrive
    let compact: Bool
    let menu: Bool
    @StoragePalette private var pal

    var body: some View {
        HStack(spacing: menu ? 7 : 10) {
            if !menu {
                Image(systemName: drive.id == "internal" ? "internaldrive" : "externaldrive")
                    .font(.system(size: 23)).foregroundStyle(pal.inkSoft).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: menu ? 2 : 0) {
                Text(drive.name).font(.system(size: menu ? 13 : 14, weight: .bold))
                    .lineLimit(1).frame(minHeight: menu ? 16 : 19)
                Text(drive.subtitle)
                    .font(.system(size: menu ? 11 : 11.5)).foregroundStyle(pal.muted)
                    .fixedSize(horizontal: false, vertical: true).frame(minHeight: 16)
            }.frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                Circle().fill(drive.tone.fill).frame(width: 7, height: 7)
                Text(drive.verdict).font(.system(size: menu ? 11.5 : compact ? 11 : 12, weight: .semibold))
                    .foregroundStyle(drive.tone.ink(pal, normal: BatteryPalette.greenInk))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: drive.state == .temperature || drive.state == .partial ? 105 : nil, alignment: .trailing)
        }
        .padding(.vertical, menu ? 7 : 10).padding(.horizontal, menu ? 10 : 13)
        .frame(maxWidth: .infinity, minHeight: menu ? 44 : 55, maxHeight: .infinity, alignment: .leading)
        .help(drive.name)
    }
}

struct StorageToolsPresentation {
    let brew: Bool
    let failure: SmartInstallFailure?
    let installing: Bool
}

private struct StorageToolsNote: View {
    let model: AppModel
    let compact: Bool
    let shown: StorageToolsPresentation
    @Environment(\.storageIsLive) private var live

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StoragePalette private var pal

    var body: some View {
        let brew = shown.brew
        let failure = shown.failure
        let text = failure.map(StoragePageModel.installFailureText) ?? (brew ? L.storageToolsNeedsBrew : L.storageToolsInstallable)
        let installing = shown.installing
        let tone: KVTone = failure == nil ? .muted : .hot
        let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) :
            installing ? AnyLayout(EqualColumnsLayout(columns: 2, spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
        HStack(alignment: compact ? .top : .center, spacing: 12) {
            Circle().fill(tone.fill).frame(width: 8, height: 8).padding(.top, compact ? 5 : 0)
                .accessibilityHidden(true)
            layout {
                Text(text).font(.system(size: 13.5)).foregroundStyle(DS3.ink).lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if brew && !installing {
                    Button(L.storageToolsHowToBrew) {
                        if let url = URL(string: "https://brew.sh") { NSWorkspace.shared.open(url) }
                    }
                    .buttonStyle(DS3ButtonStyle(kind: .secondary, height: 32, hPad: 13, fontSize: 12.5))
                    .accessibilityLabel(L.storageToolsHowToBrewA11y)
                } else {
                    Button(failure == nil ? L.storageToolsInstall : L.commonTryAgain) {
                        guard !model.smart.installing else { return }
                        if let install = model.storage.installTools { install() } else { model.smart.installNow() }
                    }
                    .buttonStyle(DS3ButtonStyle(kind: failure == nil ? .primary : .secondary,
                                                height: 32, hPad: 13, fontSize: 12.5, storageStyle: true))
                    .accessibilityLabel(failure == nil ? L.storageToolsInstallA11y : L.storageInstallRetryA11y)
                    .disabled(installing)
                    .accessibilityHidden(installing)
                    .frame(maxWidth: installing ? .infinity : nil, maxHeight: installing && !compact ? .infinity : nil)
                    .dsSwapInPlace(installing) { progress }
                    .allowsHitTesting(!installing)
                }
            }
        }
        .padding(.vertical, 12).padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ds3TintPanel(tone.fill, from: 0.16, to: 0.06, ring: 0.42, cornerRadius: 20)
        .padding(.bottom, 12)
    }

    @State private var progressVisible = true
    private var progress: some View {
        HStack(spacing: 7) {
            Circle().strokeBorder(DS3.track, lineWidth: 2)
                .overlay {
                    if !live || DS3Motion.isFrozen || reduceMotion {
                        Circle().inset(by: 1).trim(from: 0, to: 0.25)
                            .stroke(reduceMotion ? DS3.accent : pal.muted, lineWidth: 2)
                            .rotationEffect(.degrees(-135))
                    } else if progressVisible {
                        DS3SpinnerLayer(role: .track, size: 14, spins: true, label: L.storageInstalling,
                                        storageHead: pal.muted)
                    }
                }
                .frame(width: 14, height: 14)
                .onScrollVisibilityChange(threshold: 0.001) { if live { progressVisible = $0 } }
                .accessibilityHidden(true)
            Text(L.storageInstalling).font(.system(size: 12.5)).foregroundStyle(pal.muted)
        }
        .frame(maxWidth: .infinity, minHeight: 17, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L.storageInstalling)
        .ds3BusyValue(true)
        .disabled(true)
    }
}
