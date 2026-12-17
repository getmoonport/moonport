// Views/StorageDiskCard.swift
import SwiftUI

extension SpaceLevel {
    var storageTone: KVTone {
        switch self {
        case .ok: .good
        case .low: .amber
        case .critical: .hot
        }
    }
}

extension StorageDisk.Field {
    @MainActor var label: String {
        switch self {
        case .available: L.storageAvailable
        case .data: L.storageData
        case .system: L.storageSystem
        case .other: L.storageOther
        }
    }

    @MainActor var explanation: String {
        switch self {
        case .available: L.storageAvailableHelp
        case .data: L.storageDataHelp
        case .system: L.storageSystemHelp
        case .other: L.storageOtherHelp
        }
    }

    func color(_ pal: MemoryPalette) -> Color {
        switch self {
        case .available, .data: pal.rankTone
        case .system: StorageColors.system
        case .other: StorageColors.plum
        }
    }
}

// Include the 1.5 pt backing on each side of the 12 pt marker.
private let storageMarkerHeight: CGFloat = 15

struct StorageMarkerSlot<Marker: View>: View {
    let ui: StorageInteraction
    let fraction: Double?
    let moves: Bool
    @ViewBuilder let marker: () -> Marker
    @State private var visible = false
    @Environment(\.storageIsLive) private var live

    var body: some View {
        if live { liveMarker } else { marker() }
    }

    private var liveMarker: some View {
        let viewport = ui.viewport, sticky = ui.stickyBottom
        return Color.clear
            .onGeometryChange(for: Bool.self) { geometry in
                let frame = geometry.frame(in: .named(StoragePage.space))
                return frame.maxY > max(viewport.minY, sticky) && frame.minY < viewport.maxY
            } action: { visible = $0 }
            .overlay {
                // Removal also cancels a running glide. A fresh mount has no prior fraction.
                if visible || viewport.isEmpty {
                    marker()
                        .animation(moves ? .easeOut(duration: 0.2) : nil, value: fraction)
                        .transition(.identity)
                }
            }
    }
}

struct StorageDiskCard: View {
    typealias Field = StorageDisk.Field
    let model: AppModel
    let ui: StorageInteraction
    let width: CGFloat
    @StoragePalette private var pal
    @FocusState private var focus: Field?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(GlassSettings.self) private var glass: GlassSettings?
    private var solid: Bool { reduceTransparency || glass?.usesMaterial == false }
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var pressed: Field?
    @Environment(\.storageIsLive) private var live
    private var pin: Field? { live ? ui.pin : ui.diskPresentation.last?.pin }
    private var moves: Bool { live && !reduced && !DS3Motion.isFrozen }

    struct Presented {
        let disk: StorageDisk
        let caption: String
        let pin: Field?
    }
    private var compact: Bool { width <= 720 }
    private var stacked: Bool { width <= 480 }
    private var fields: [Field] { [.data, .system, .other] }

    var body: some View {
        if let shown = ui.diskPresentation.read(live: live, current: presentation) { card(shown) }
    }

    private func presentation() -> Presented {
        Presented(disk: model.storageDisk,
                  caption: L.storageSmartUpdatedCaption(HomeModel.hhmm(model.diskSampledAt ?? model.lastSampleAt)),
                  pin: ui.pin)
    }

    private func card(_ shown: Presented) -> some View {
        let disk = shown.disk
        return StorageCard(title: L.storageDiskTitle, caption: shown.caption, gap: 16,
                    wait: disk.waiting ? L.commonCollectingData : nil,
                    headingDiagnostic: StorageDiagnostic(target: .diskTop, model: model, ui: ui,
                                                         supported: disk.level == .ok)) { EmptyView() } content: {
            VStack(spacing: 16) {
                let gap: CGFloat = compact ? 12 : 20
                let left = stacked ? width : max(compact ? 190 : 218, (width - gap) * (compact ? 0.84 / 2.49 : 0.92 / 3))
                let layout = stacked ? AnyLayout(VStackLayout(spacing: gap)) : AnyLayout(HStackLayout(spacing: gap))
                layout {
                    VStack(alignment: .leading, spacing: 11) {
                        inspect(.available, disk: disk) { hero(disk) }
                        summary(disk)
                    }
                    .frame(width: left)
                    register(disk, width: stacked ? width : width - left - gap)
                        .padding(.leading, stacked ? 0 : gap)
                        .padding(.top, stacked ? gap : 0)
                        .overlay(alignment: .topLeading) {
                            if stacked { pal.line.frame(height: 1) }
                        }
                }
                .overlay(alignment: .leading) {
                    if !stacked { pal.line.frame(width: 1).padding(.leading, left + gap) }
                }
                if let note = disk.note {
                    StorageNote(tone: disk.level?.storageTone ?? .muted, text: note, stack: stacked) {
                        Button(L.storageSettingsButton) { AdviceActionRunner.openPane(AdvicePanes.storage) }
                            .buttonStyle(DS3ButtonStyle(kind: .secondary, height: 32, hPad: 14))
                            .accessibilityLabel(L.storageSettingsA11y)
                    }
                    .accessibilityElement(children: .contain).accessibilityLabel(note)
                    .modifier(StorageDiagnostic(target: .diskNote, model: model, ui: ui))
                }
            }
        }
        .onChange(of: live) { if !live { focus = nil; pressed = nil } }
        .onChange(of: disk, initial: true) { _, next in
            guard live else { return }
            ui.pin = next.validPin(ui.pin)
            ui.preview = next.validPin(ui.preview)
            if next.validPin(focus) == nil { focus = nil }
        }
    }

    private func active(_ disk: StorageDisk) -> Field? {
        if live, let preview = disk.validPin(ui.preview) ?? disk.validPin(focus) { return preview }
        return disk.validPin(pin)
    }

    private func description(_ field: Field, _ disk: StorageDisk) -> String {
        let amount = field == .available ? disk.accessibilityValue : storageCapacity(disk.bytes(field))
        let share = disk.share(field).map { StoragePageModel.percent(fmtNum($0 * 100)) }
        return [field.label, amount, share, disk.validPin(pin) == field ? L.memPinned : nil]
            .compactMap { $0 }.joined(separator: ", ")
    }

    private func inspect<Label: View>(_ field: Field, disk: StorageDisk, @ViewBuilder label: () -> Label) -> some View {
        let valid = disk.validPin(field) != nil
        let value = description(field, disk)
        return Button {
            guard live, model.storageDisk.validPin(field) != nil else { return }
            ui.pin = ui.pin == field ? nil : field
            AccessibilityNotification.Announcement(ui.pin == nil ? L.memSelectionCleared : description(field, disk)).post()
        } label: { label().contentShape(Rectangle()) }
        .buttonStyle(StorageInspectionButton(field: field, pressed: $pressed))
        .focusable(valid && live, interactions: .activate).focused($focus, equals: field)
        .disabled(!valid)
        .accessibilityLabel(value).accessibilityHint(field.explanation)
        .accessibilityAddTraits(disk.validPin(pin) == field ? .isSelected : [])
        .help(valid ? "\(value)\n\(field.explanation)" : field.explanation)
        .onHover { inside in
            guard live else { return }
            if inside && valid { ui.preview = field }
            else if ui.preview == field { ui.preview = nil }
        }
    }

    private func hero(_ disk: StorageDisk) -> some View {
        let parts = disk.available.map { fmtCapacityParts($0) }
        let tone = disk.level?.storageTone ?? .muted
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                if tone == .hot || tone == .amber { Circle().fill(tone.fill).frame(width: 7, height: 7) }
                Text(L.storageAvailable).font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(active(disk) == .available ? DS3.accentInk : pal.inkSoft)
            }.frame(minHeight: 19)
            let size: CGFloat = stacked ? 34 : compact ? 36 : 40
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(parts?.value ?? "—").font(.system(size: size, weight: .bold)).tracking(-1.2)
                    .storageNumber(parts?.value ?? "—").monospacedDigit().foregroundStyle(tone.ink(pal)).lineLimit(1).minimumScaleFactor(0.55)
                    .fixedSize(horizontal: false, vertical: true)
                if let parts {
                    Text(parts.unit).font(.system(size: 18, weight: .semibold)).tracking(-0.18)
                        .foregroundStyle(pal.muted).layoutPriority(1)
                }
            }.frame(height: size * 1.04)
            Text(disk.total.map { L.storageOf(storageCapacity($0)) } ?? "—")
                .font(.system(size: 12.5)).monospacedDigit().foregroundStyle(pal.muted).frame(minHeight: 18)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func summary(_ disk: StorageDisk) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 4) {
                Text(L.storageUsed)
                Spacer(minLength: 0)
                amount(disk.usedPercent ?? "—")
            }.frame(minHeight: 19)
            gauge(disk)
                .padding(.horizontal, 1).padding(.top, 2).padding(.bottom, 3)
                .accessibilityElement(children: .ignore).accessibilityLabel(L.storageUsed)
                .accessibilityValue(disk.occupancyHelp ?? "—").help(disk.occupancyHelp ?? "—")
                .modifier(StorageDiagnostic(target: .occupancy, model: model, ui: ui, supported: disk.level != nil))
            HStack(spacing: 7) {
                Circle().fill(StorageColors.system).frame(width: 7, height: 7)
                    .background(StorageColors.system.opacity(0.22), in: Circle().inset(by: -3))
                Text(L.storageIncluded).baselineOffset(0.5)
                Spacer(minLength: 0)
                amount(storageCapacity(disk.purgeable))
            }.frame(minHeight: 19)
        }
        .font(.system(size: 13, weight: .medium)).foregroundStyle(pal.inkSoft)
    }

    private func amount(_ value: String) -> some View {
        Text(value).storageNumber(value).font(.system(size: 14, weight: .bold)).monospacedDigit()
            .foregroundStyle(DS3.ink).lineLimit(1).layoutPriority(1)
    }

    private func gauge(_ disk: StorageDisk) -> some View {
        GeometryReader { g in
            if let scale = disk.scale(width: g.size.width) {
                ForEach(scale.zones.indices, id: \.self) { i in
                    let zone = scale.zones[i]
                    Capsule().fill(zone.level.storageTone.fill)
                        .opacity(zone.level == disk.level ? 1 : pal.increased ? 0.62 : 0.28)
                        .frame(width: zone.end - zone.start, height: 6).offset(x: zone.start)
                }
                StorageMarkerSlot(ui: ui, fraction: disk.fraction, moves: moves) {
                    RoundedRectangle(cornerRadius: 1).fill(DS3.ink)
                        .frame(width: 2, height: 12)
                        .background {
                            RoundedRectangle(cornerRadius: 2.5)
                                .fill(pal.increased || solid ? BatteryPalette.solid : DS3.glassStrong)
                                .overlay(RoundedRectangle(cornerRadius: 2.5).strokeBorder(pal.lineStrong, lineWidth: 0.3))
                                .padding(-1.5)
                        }
                        .position(x: scale.marker, y: storageMarkerHeight / 2)
                        .animation(nil, value: g.size.width)
                        .animation(nil, value: disk.zones)
                }
                .frame(height: storageMarkerHeight)
                .position(x: g.size.width / 2, y: 3)
            } else { Capsule().fill(DS3.track) }
        }.frame(height: 6)
    }

    private func register(_ disk: StorageDisk, width: CGFloat) -> some View {
        let gap: CGFloat = compact ? 8 : 14
        let font = NSFont.monospacedDigitSystemFont(ofSize: 17, weight: .bold)
        let values = fields.map { storageCapacity(disk.bytes($0)) }
        let valueWidth = max(compact ? 68 : 80, ceil(values.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0))
        let usable = width - (stacked ? 0 : compact ? 12 : 20) - 24 - valueWidth - gap * 2
        let labelWidth = max(compact ? 85 : 92, usable * 0.78 / (compact ? 1.98 : 2.43))
        return VStack(spacing: 5) {
            ForEach(fields, id: \.self) { field in
                let color = field.color(pal)
                let selected = active(disk) == field
                let pinned = disk.validPin(pin) == field
                inspect(field, disk: disk) {
                    HStack(spacing: gap) {
                        HStack(spacing: 8) {
                            RoundedRectangle(cornerRadius: 2.6).fill(color).frame(width: 9, height: 9)
                                .scaleEffect(selected && moves ? 1.1 : 1)
                                .animation(moves ? CubicBezierCurve.pressSpring.animation(0.45) : nil, value: selected)
                            Text(field.label).font(.system(size: 13, weight: .semibold)).frame(minHeight: 19)
                        }.frame(width: labelWidth, alignment: .leading)
                        StorageRail(fraction: disk.share(field), color: color, height: 8,
                                    dim: pal.increased || selected || active(disk) == nil ? 1 : 0.65)
                            .frame(minWidth: compact ? 30 : 52)
                        Text(storageCapacity(disk.bytes(field))).font(.system(size: 17, weight: .bold))
                            .tracking(-0.15).monospacedDigit().storageNumber(storageCapacity(disk.bytes(field)))
                            .frame(width: valueWidth, alignment: .trailing).frame(minHeight: 25)
                    }
                    .foregroundStyle(DS3.ink)
                    .padding(.horizontal, 12).padding(.vertical, 8).frame(minHeight: 39)
                    .background {
                        if !selected && pinned {
                            Capsule(style: .circular).strokeBorder(pal.increased ? DS3.ink : color.opacity(0.48))
                        }
                    }
                }
            }
        }
        .background {
            let index = active(disk).flatMap { fields.firstIndex(of: $0) }
            if live {
                StorageDiskLens(index: index, moves: moves) { shown in
                    let field = fields[shown]
                    inspectionLens(field.color(pal), pinned: disk.validPin(pin) == field)
                        .animation(moves ? .easeOut(duration: 0.19) : nil, value: shown)
                        .animation(moves ? .easeOut(duration: 0.19) : nil, value: pin)
                        .scaleEffect(pressed == field && moves ? 0.985 : 1)
                        .animation(moves ? CubicBezierCurve.pressSpring.animation(0.45) : nil, value: pressed)
                }
            } else if let index {
                GeometryReader { geometry in
                    let rowHeight = (geometry.size.height - 10) / 3
                    inspectionLens(fields[index].color(pal), pinned: true)
                        .frame(height: rowHeight).offset(y: CGFloat(index) * (rowHeight + 5))
                }
            }
        }
    }

    private func inspectionLens(_ color: Color, pinned: Bool) -> some View {
        let shape = Capsule(style: .circular)
        let ring = DS3.rimMid.mix(with: color, by: pinned ? 0.64 : 0.34, in: .device)
        return shape.fill(solid ? BatteryPalette.solid : DS3.lens)
            .overlay(shape.fill(color.opacity(solid ? 0.12 : pinned ? 0.19 : 0.11)))
            .overlay(shape.strokeBorder(pal.increased ? DS3.ink : ring, lineWidth: pal.increased ? 1 : 0.6))
            .overlay {
                shape.inset(by: 1.1).strokeBorder(LinearGradient(stops: [
                    .init(color: DS3.rimHi.opacity(0.82), location: 0),
                    .init(color: DS3.rimHi.opacity(0.22), location: 0.48),
                    .init(color: .clear, location: 1),
                ], startPoint: .top, endPoint: .bottom), lineWidth: 0.8)
            }
            .padding(0.5).allowsHitTesting(false)
    }
}

private struct StorageInspectionButton: ButtonStyle {
    let field: StorageDisk.Field
    @Binding var pressed: StorageDisk.Field?
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.onChange(of: configuration.isPressed) { _, down in
            if down { pressed = field } else if pressed == field { pressed = nil }
        }
    }
}

private struct StorageDiskLens<Lens: View>: View {
    let index: Int?
    let moves: Bool
    @ViewBuilder let lens: (Int) -> Lens
    @State private var last: Int?
    @State private var stretch: CGFloat = 1
    @State private var anchor: UnitPoint = .bottom
    @State private var reset: Task<Void, Never>?

    var body: some View {
        GeometryReader { geometry in
            let rowHeight = (geometry.size.height - 10) / 3
            let shown = index ?? last ?? 0
            lens(shown)
                .frame(height: rowHeight * stretch)
                .frame(height: rowHeight, alignment: anchor == .bottom ? .bottom : .top)
                .offset(y: CGFloat(shown) * (rowHeight + 5))
                .animation(moves && last != nil ? .timingCurve(0.3, 1.35, 0.5, 1, duration: 0.38) : nil, value: shown)
                .opacity(index == nil ? 0 : 1)
                .animation(DS3Motion.isFrozen ? nil : .easeOut(duration: 0.12), value: index == nil)
        }
        .allowsHitTesting(false)
        .onChange(of: index, initial: true) { _, next in
            guard let next else { return }
            defer { last = next }
            guard moves, let last, last != next else { return }
            reset?.cancel()
            anchor = next > last ? .bottom : .top
            stretch = 1.09
            reset = Task { @MainActor in
                await Task.yield()
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.19)) { stretch = 1 }
            }
        }
        .onChange(of: moves) { _, enabled in if !enabled { reset?.cancel(); stretch = 1 } }
        .onDisappear { reset?.cancel() }
    }
}
