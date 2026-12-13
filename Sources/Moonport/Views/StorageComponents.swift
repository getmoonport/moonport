// Views/StorageComponents.swift
import SwiftUI

@propertyWrapper
struct StoragePalette: DynamicProperty {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.ds3ContrastOverride) private var override
    var wrappedValue: MemoryPalette { MemoryPalette(increased: (override ?? contrast) == .increased) }
}

enum StorageColors {
    static let opaqueOverlay = Color(light: Color(hex: 0xFAF8F4), dark: Color(hex: 0x1E1D1B))
    static let system = Color(light: Color(hex: 0x5F5A52), dark: Color(hex: 0x948E83))
    static let plum = Color(light: Color(hex: 0x8A3E7A), dark: Color(hex: 0xD58EB6))
    static let danger = Color(light: Color(hex: 0xC21924), dark: Color(hex: 0xD12E35))
    static let primary = [
        Gradient.Stop(color: Color(light: Color(hex: 0x1F6FD6), dark: Color(hex: 0x2B70C7)), location: 0),
        Gradient.Stop(color: Color(light: Color(hex: 0x1A5FBE), dark: Color(hex: 0x1C5CBA)), location: 1),
    ]
}

extension KVTone {
    var tag: DS3Tag.Tone {
        switch self {
        case .good: .green
        case .amber: .amber
        case .hot: .hot
        default: .neutral
        }
    }

    var fill: Color {
        switch self {
        case .good: BatteryPalette.green
        case .amber: BatteryPalette.amber
        case .hot: BatteryPalette.hot
        default: DS3.muted
        }
    }

    func ink(_ pal: MemoryPalette, normal: Color = DS3.ink) -> Color {
        switch self {
        case .hot: BatteryPalette.hotInk
        case .amber: BatteryPalette.amberInk
        case .muted: pal.muted
        default: normal
        }
    }
}

@MainActor func storageCapacity(_ value: Int64?) -> String {
    value.map { fmtCapacity($0).replacingOccurrences(of: " ", with: "\u{a0}") } ?? "—"
}

/// The mounted slot retains its latest rendered inputs without observing a
/// publisher. Reading an inactive slot never evaluates its live projection.
@MainActor final class StoragePresentationCache<Value> {
    private(set) var last: Value?

    func read(live: Bool, current: () -> Value) -> Value? {
        if live { last = current() }
        return last
    }
}

struct StorageCard<Trailing: View, Content: View, WaitingFooter: View>: View {
    let title: String
    var caption: String?
    var gap: CGFloat = 14
    var wait: String?
    var headingFocus: FocusState<Bool>.Binding?
    var headingDiagnostic: StorageDiagnostic?
    @ViewBuilder var trailing: () -> Trailing
    @ViewBuilder var content: () -> Content
    let waitingFooter: () -> WaitingFooter
    @StoragePalette private var pal

    init(title: String, caption: String? = nil, gap: CGFloat = 14, wait: String? = nil,
         headingFocus: FocusState<Bool>.Binding? = nil, headingDiagnostic: StorageDiagnostic? = nil,
         @ViewBuilder trailing: @escaping () -> Trailing, @ViewBuilder content: @escaping () -> Content,
         @ViewBuilder waitingFooter: @escaping () -> WaitingFooter) {
        self.title = title
        self.caption = caption
        self.gap = gap
        self.wait = wait
        self.headingFocus = headingFocus
        self.headingDiagnostic = headingDiagnostic
        self.trailing = trailing
        self.content = content
        self.waitingFooter = waitingFooter
    }

    var body: some View {
        VStack(alignment: .leading, spacing: gap) {
            core
            if wait != nil { waitingFooter() }
        }
        .padding(22).frame(maxWidth: .infinity, alignment: .leading)
        .ds3GlassCard(cornerRadius: 30)
    }

    private var core: some View {
        VStack(alignment: .leading, spacing: gap) {
            HStack(spacing: 10) {
                let heading = Text(title).font(.system(size: 18, weight: .bold)).tracking(-0.22)
                    .foregroundStyle(DS3.ink).lineLimit(1).accessibilityAddTraits(.isHeader)
                if let headingFocus {
                    heading.focusable(true, interactions: .edit).focused(headingFocus).layoutPriority(1)
                } else if let headingDiagnostic {
                    heading.modifier(headingDiagnostic).layoutPriority(1)
                } else {
                    heading.layoutPriority(1)
                }
                if let caption, wait == nil {
                    Text(caption).font(.system(size: 13)).foregroundStyle(pal.muted)
                        .lineLimit(1).help(caption)
                }
                Spacer(minLength: 0)
                trailing().layoutPriority(1)
            }
            .frame(minHeight: 32)
            if wait != nil {
                Color.clear.frame(height: 120).accessibilityHidden(true)
            } else { content() }
        }
        .overlay {
            if let wait {
                HStack(spacing: 9) {
                    StorageBusy(size: 14).accessibilityHidden(true)
                    Text(wait).font(.system(size: 13.5)).foregroundStyle(pal.muted)
                        .frame(height: 20).baselineOffset(0.45)
                }
            }
        }
    }
}

extension StorageCard where WaitingFooter == EmptyView {
    init(title: String, caption: String? = nil, gap: CGFloat = 14, wait: String? = nil,
         headingFocus: FocusState<Bool>.Binding? = nil, headingDiagnostic: StorageDiagnostic? = nil,
         @ViewBuilder trailing: @escaping () -> Trailing, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, caption: caption, gap: gap, wait: wait, headingFocus: headingFocus,
                  headingDiagnostic: headingDiagnostic, trailing: trailing, content: content) { EmptyView() }
    }
}

struct StorageEmpty: View {
    let text: String
    @StoragePalette private var pal
    var body: some View {
        Text(text).font(.system(size: 13.5)).foregroundStyle(pal.muted)
            .padding(.vertical, 12).padding(.horizontal, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(pal.field, in: RoundedRectangle(cornerRadius: 20))
    }
}

struct StorageNote<Actions: View>: View {
    let tone: KVTone
    let text: String
    var stack = false
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        let layout = stack ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) :
            AnyLayout(HStackLayout(spacing: 12))
        layout {
            HStack(alignment: .top, spacing: 12) {
                Circle().fill(tone.fill).frame(width: 8, height: 8).padding(.top, 5)
                Text(text).font(.system(size: 13.5)).foregroundStyle(DS3.ink).lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .leading)
            actions().padding(.leading, stack ? 20 : 0)
        }
        .padding(.vertical, 12).padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            LinearGradient(colors: [tone.fill.opacity(0.16), tone.fill.opacity(0.06)], startPoint: .top, endPoint: .bottom),
            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
        )
        .ds3InsetRims(RoundedRectangle(cornerRadius: 20, style: .continuous),
                      top: DS3.rimMid, ring: tone.fill.opacity(0.4), ringWidth: 0.6)
    }
}

struct StorageRail: View {
    let fraction: Double?
    let color: Color
    var height: CGFloat = 6
    var capsuleStyle: RoundedCornerStyle = .continuous
    var dim: Double = 1
    var marker: Double?
    @Environment(\.accessibilityReduceMotion) private var reduced
    @StoragePalette private var pal
    @Environment(\.storageIsLive) private var live

    var body: some View {
        Capsule(style: capsuleStyle).fill(DS3.track)
            .overlay {
                if let fraction, fraction > 0 {
                    if live {
                        BarFillLayer(spans: [BarSpan(key: "share", fraction: fraction, color: color, dim: dim)],
                                     layout: .single(minWidth: 0, cornerRadius: nil),
                                     animated: !reduced && !DS3Motion.isFrozen, storageStyle: true)
                            .modifier(StorageVisibleFill())
                    } else {
                        GeometryReader { geometry in
                            Capsule(style: .circular).fill(color.opacity(dim))
                                .frame(width: geometry.size.width * fraction)
                        }
                    }
                }
            }
            .overlay {
                if let marker {
                    GeometryReader { g in
                        RoundedRectangle(cornerRadius: 1).fill(pal.inkSoft)
                            .frame(width: 2, height: 12)
                            .background(BatteryPalette.solid, in: RoundedRectangle(cornerRadius: 2).inset(by: -1))
                            .position(x: max(1, min(g.size.width - 1, g.size.width * marker)), y: height / 2)
                    }
                }
            }
            .frame(height: height).allowsHitTesting(false).accessibilityHidden(true)
    }
}

extension EnvironmentValues {
    @Entry var storageFillViewport: StorageInteraction? = nil
    @Entry var storageIsLive = true
}

// The page installs its viewport while standalone cards and frozen snapshots
// render their complete tracks. Wait for both page measurements on live mounts.
struct StorageVisibleFill: ViewModifier {
    @Environment(\.storageFillViewport) private var ui

    func body(content: Content) -> some View {
        if DS3Motion.isFrozen || ui == nil {
            content
        } else if let ui, !ui.viewport.isEmpty, ui.stickyBottom > 0 {
            StorageFillSlot(viewport: ui.viewport, stickyBottom: ui.stickyBottom) { content }
        }
    }
}

private struct StorageFillSlot<Fill: View>: View {
    let viewport: CGRect
    let stickyBottom: CGFloat
    @ViewBuilder let fill: () -> Fill
    @State private var visible = false

    var body: some View {
        let viewport = self.viewport, stickyBottom = self.stickyBottom
        Color.clear
            .onGeometryChange(for: Bool.self) { geometry in
                StorageVisibility.overlapsRail(geometry.frame(in: .named(StoragePage.space)),
                                               viewport: viewport, stickyBottom: stickyBottom)
            } action: { visible = $0 }
            .overlay {
                if visible { fill().transition(.identity) }
            }
    }
}

struct StorageBusy: View {
    let size: CGFloat
    @State private var visible = true
    @Environment(\.storageIsLive) private var live

    var body: some View {
        if live {
            Color.clear.frame(width: size, height: size).overlay {
                if visible || DS3Motion.isFrozen { DS3Spinner(role: .softRing, size: size) }
            }
            .onScrollVisibilityChange(threshold: 0.001) { visible = $0 }
        } else {
            Circle().inset(by: 1).trim(from: 0.125, to: 0.875)
                .stroke(DS3.inkSoft, lineWidth: 2).rotationEffect(.degrees(-90))
                .frame(width: size, height: size)
        }
    }
}

extension View {
    func storageNumber(_ value: String) -> some View {
        modifier(StorageChangeFade(value: value, initialOpacity: 0))
    }
}

struct StorageChangeFade: ViewModifier {
    let value: String
    let initialOpacity: Double
    @State private var opacity = 1.0
    @State private var fade: Task<Void, Never>?
    @State private var visible = true
    @Environment(\.storageIsLive) private var live

    @ViewBuilder func body(content: Content) -> some View {
        if live { animated(content) } else { content }
    }

    private func animated(_ content: Content) -> some View {
        content.opacity(opacity)
            .onScrollVisibilityChange(threshold: 0.001) { now in
                visible = now
                if !now { fade?.cancel(); opacity = 1 }
            }
            .onChange(of: value) {
                guard visible, !DS3Motion.isFrozen else { return }
                fade?.cancel()
                withAnimation(nil) { opacity = initialOpacity }
                fade = Task { @MainActor in
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeOut(duration: 0.12)) { opacity = 1 }
                }
            }
            .onDisappear { fade?.cancel(); opacity = 1 }
    }
}
