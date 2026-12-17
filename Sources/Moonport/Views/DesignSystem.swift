// Views/DesignSystem.swift
// Block V2-FOUND: v2.0 design-system motion constants, disclosure transition, in-place swap and bleed clip.
// Pure SwiftUI Views code (not Foundation-only) — deliberately app-only, not
// covered by Tests/MoonportTests (see PLAN.md block spec: the tested Engine code stays Foundation-only).
//
// Reduce Motion contract (project-wide, wired here as a deliverable of this block):
// keyframe-style/transform animations play once at ~0 ms (i.e. no animation) under
// `@Environment(\.accessibilityReduceMotion)`; only 0.12 s color/opacity/border/
// shadow transitions remain. Every modifier below reads the environment value
// where it matters and degrades accordingly.

import SwiftUI

// MARK: - Motion constants

/// Named animation curves shared across the v2.0 UI so no later block re-derives
/// timing. `reduceMotionFallback` is a plain duration (seconds) — callers pick
/// their own curve for it; the rest are ready-to-use `Animation`s.
enum DSMotion {
    static let expand = Animation.easeInOut(duration: 0.18)
    /// Paired with `.dsDisclosure(reduceMotion:)`: the disclosed content rises by
    /// this many points while it fades in/out.
    static let discloseRiseY: CGFloat = -7
    /// Reduce Motion fallback duration for color/opacity/border/shadow transitions.
    static let reduceMotionFallback: Double = 0.12
}

// MARK: - Disclosure transition

/// Fade + slight rise, shared by every collapse/expand disclosure in the v2.0 UI
/// (the process-row panels, SectionRows) so appearing/disappearing content reads as one
/// consistent motion instead of each call site inventing its own combination.
private struct DSFadeSlide: ViewModifier {
    let progress: Double            // 1 = hidden, 0 = shown
    func body(content: Content) -> some View {
        content.opacity(1 - progress).offset(y: DSMotion.discloseRiseY * progress)
    }
}
extension AnyTransition {
    static func dsDisclosure(reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity
                     : .modifier(active: DSFadeSlide(progress: 1), identity: DSFadeSlide(progress: 0))
    }
}

// MARK: - In-place state swap

/// Draws `replacement` in place of the receiver WITHOUT letting the container
/// resize: the receiver stays the layout's size determinant (hidden, never
/// removed) and the replacement is drawn centred on top of it.
///
/// Use wherever a spinner or a ✓ takes a label's place mid-action. Mounting
/// them as `HStack` siblings instead measured a +22 pt width jump on
/// a capsule button (since removed) and a −48 pt swing on the attention chip
/// (V2-FIX-OPTICAL, 2026-08-09) — enough to reflow the whole row around the
/// control while a single action runs.
struct DSSwapInPlace<Replacement: View>: ViewModifier {
    let isActive: Bool
    @ViewBuilder let replacement: () -> Replacement

    func body(content: Content) -> some View {
        content
            .opacity(isActive ? 0 : 1)
            .overlay { if isActive { replacement() } }
    }
}

extension View {
    func dsSwapInPlace<R: View>(_ isActive: Bool, @ViewBuilder replacement: @escaping () -> R) -> some View {
        modifier(DSSwapInPlace(isActive: isActive, replacement: replacement))
    }
}

// MARK: - Sliding segmented control

/// `DSSlidingSegmented<T: Hashable>` — a flat-track segmented control (MOCKUP-DEVIATIONS-REVIEW) with
/// a sliding capsule thumb (never a per-button background). The
/// thumb is rendered BEHIND the labels (zIndex 0 vs 1); its motion is a
/// `.spring(response: 0.38, dampingFraction: 0.68)` slide plus a `scaleX(1.09)`
/// stretch anchored to the trailing edge that relaxes back to 1.0 over 0.19 s
/// ease-out. Labels cross-fade color over 0.18 s. Each segment is sized from
/// its own label + padding (`DSSegmentedSize`) — the control never fixes its
/// own width; callers must not pin one via `.frame`.
enum DSSegmentedSize {
    /// Toolbar-level tabs (e.g. the Overview/Report switch): larger type, more
    /// breathing room.
    case tabs
    /// The shared window header's «This Mac | iPhone» switch (capsule table S5, 01-window-chrome.md):
    /// 13 / 600, segment padding 8 × 16.
    case header
    /// In-card controls (metric pickers, folder tabs): the default, tighter fit.
    case card
    /// Settings row segment (REDESIGN-SETTINGS, `Settings.dc.html:87-90`): 12.5 / 600, segment height 24 (padding 4.5 × 12), gap 2.
    case settingsRow
    /// Section page card trailing control (REDESIGN-CPU, 00-shared §8): 12.5 / 600, segment padding 6 × 12.
    case section

    var font: Font {
        switch self {
        case .tabs: return .system(size: 12.5, weight: .semibold)
        case .header: return .system(size: 13, weight: .semibold)
        case .card: return .system(size: 11, weight: .semibold)
        case .settingsRow: return .system(size: 12.5, weight: .semibold)
        case .section: return .system(size: 12.5, weight: .semibold)
        }
    }
    var hPad: CGFloat {
        switch self {
        case .tabs: return 16
        case .header: return 16
        case .card: return 11
        case .settingsRow: return 12
        case .section: return 12
        }
    }
    var vPad: CGFloat {
        switch self {
        case .tabs: return 6
        case .header: return 8
        case .card: return 5
        case .settingsRow: return 4.5
        case .section: return 6
        }
    }
    /// Gap between segments, matching the prototype track's `gap` (2px for
    /// tabs/card/settings row).
    var gap: CGFloat {
        switch self {
        case .tabs: return 2
        case .header: return 2
        case .card: return 2
        case .settingsRow: return 2
        case .section: return 2
        }
    }
}

/// Applies `.accessibilityIdentifier` only when `id` is non-nil, so a `nil`
/// identifier leaves a segment exactly as it was before (no empty-string
/// identifier set).
private struct DSOptionalAXIdentifier: ViewModifier {
    let id: String?
    func body(content: Content) -> some View {
        if let id {
            content.accessibilityIdentifier(id)
        } else {
            content
        }
    }
}

/// Makes the control one AX container labelled `label` (the group name
/// VoiceOver announces on entry) while each segment keeps its own label.
/// Without `.contain`, a label applied to the control from outside is passed
/// down to every segment and replaces its name (A11Y-SEGMENTS). `nil` leaves
/// the control exactly as before (no container element). The branch depends
/// only on whether the call site passed a label, never on runtime state, so it
/// does not break the control's identity (rule control-identity-branch).
private struct DSOptionalAXGroupLabel: ViewModifier {
    let label: String?
    func body(content: Content) -> some View {
        if let label {
            content
                .accessibilityElement(children: .contain)
                .accessibilityLabel(label)
        } else {
            content
        }
    }
}

/// State of the kinetic lens (S3): the travel in flight, the drag, the lift. Value type kept in one `@State`.
struct KineticLensState {
    /// Travel in flight: `from` -> `to` over `KineticLensMotion.travel` from `start`; nil = at rest or dragging.
    var from: CGRect = .zero
    var to: CGRect = .zero
    var start: Date?
    var pulse = false
    var generation = 0
    var dragging = false
    var dragFraction: CGFloat = 0
    var originFraction: CGFloat = 0
    var lifted = false
    var lastChange: Date?
    /// The first move of this gesture was vertical: nothing moves until it ends.
    var rejected = false
    /// The control's own committed index, set on every write it makes and re-synced from `selection` on external
    /// changes. nil until the first write or change: then the binding is read (nothing has been written yet).
    var committed: Int?
    /// Index the travel in flight heads to (nil at rest): an external selection change retargets only when it differs.
    var toIndex: Int?
    /// The committed index when the current drag began (an index, never the binding's value: B1.1).
    var committedAtDragStart: Int?

    /// The index every kinetic read uses: never the binding getter, which may return a render-time value after a write.
    /// `selected` (the getter's index) is read only before the control has written or been told anything.
    func committedIndex(selected: Int) -> Int { committed ?? selected }

    /// A click on option `index`: records it as committed and returns the travel target; nil for the committed option
    /// (a reselect).
    mutating func click(index: Int, selected: Int) -> Int? {
        guard let target = KineticLensMotion.clickTarget(index: index, committed: committedIndex(selected: selected)) else {
            return nil
        }
        committed = target
        return target
    }

    /// The lens box on screen at `date` (row-local): the drag box, the travel in flight, or the rest box of the committed
    /// option.
    func box(at date: Date, selected: Int, widths: [CGFloat], gap: CGFloat, height: CGFloat) -> CGRect {
        if dragging {
            return KineticLensMotion.dragBox(fraction: dragFraction, widths: widths, gap: gap, height: height)
        }
        if let start {
            return KineticLensMotion.box(from: from, to: to, elapsed: date.timeIntervalSince(start), pulse: pulse)
        }
        return KineticLensMotion.restBox(index: committedIndex(selected: selected), widths: widths, gap: gap,
                                         height: height)
    }

    /// A click on option `index`: the travel starts from the box on screen BEFORE the click commits (from rest, that is
    /// the old option's rest box; read after `click` it would already be the target). Returns the target, nil for a
    /// reselect. With `animates` false the lens only settles (`start` nil).
    mutating func clickTravel(index: Int, selected: Int, at now: Date, widths: [CGFloat], gap: CGFloat,
                              height: CGFloat, animates: Bool) -> Int? {
        let origin = box(at: now, selected: selected, widths: widths, gap: gap, height: height)
        guard let target = click(index: index, selected: selected) else { return nil }
        if animates {
            travel(from: origin, toIndex: target, pulse: true, at: now, widths: widths, gap: gap, height: height)
        } else {
            start = nil
        }
        return target
    }

    /// A drag release: the enabled segment nearest to the thrown centre. Returns the segment to travel to and whether it
    /// differs from the committed one (the selection must then be written); nil when no segment is enabled.
    mutating func release(centre: CGFloat, velocity: CGFloat, centres: [CGFloat], enabled: [Int], selected: Int)
        -> (target: Int, changed: Bool)? {
        guard let picked = KineticLensMotion.releaseTarget(centre: centre, velocity: velocity, centres: centres,
                                                           enabled: enabled) else { return nil }
        let changed = picked != committedIndex(selected: selected)
        committed = picked
        return (picked, changed)
    }

    /// A drag release: ends the drag and starts the travel from the dragged box to the picked segment (`animates` false
    /// only settles). The destination is the picked index, never the binding's value, which may be stale right after a
    /// write. Returns the index the selection must be written to, nil when the committed option stays.
    mutating func endDrag(box: CGRect, velocity: CGFloat, centres: [CGFloat], enabled: [Int], selected: Int, at now: Date,
                          widths: [CGFloat], gap: CGFloat, height: CGFloat, animates: Bool) -> Int? {
        var target = committedIndex(selected: selected)
        var write: Int?
        if let r = release(centre: box.midX, velocity: velocity, centres: centres, enabled: enabled, selected: selected) {
            target = r.target
            if r.changed { write = r.target }
        }
        dragging = false
        lifted = false
        lastChange = nil
        committedAtDragStart = nil
        if animates {
            travel(from: box, toIndex: target, pulse: false, at: now, widths: widths, gap: gap, height: height)
        } else {
            start = nil
        }
        return write
    }

    /// A drag that did not finish (focus lost, gesture reset): back to the option committed when it began, settling
    /// from the dragged box. `gestureActive`: the gesture is still running, so the rest of it is ignored (its next
    /// change must not start a new drag and commit on release). Returns the index to settle on and whether the
    /// selection must be written back.
    mutating func cancelDrag(selected: Int, optionCount: Int, gestureActive: Bool) -> (target: Int, restore: Bool) {
        var target = committedIndex(selected: selected)
        var restore = false
        if let c = committedAtDragStart, c >= 0, c < optionCount {
            restore = c != target
            target = c
            committed = c
        }
        dragging = false
        lifted = false
        lastChange = nil
        rejected = gestureActive
        committedAtDragStart = nil
        return (target, restore)
    }

    /// The index an arrow key moves from: the focused segment (Tab may have focused one that is not selected), else the
    /// committed one.
    func keyOrigin(focused: Int?, selected: Int, enabled: [Int]) -> Int {
        if let focused, enabled.contains(focused) { return focused }
        return committedIndex(selected: selected)
    }

    /// The selection changed from outside while the lens travels (a shared setting): records it and returns the index to
    /// retarget the running travel to, nil when the travel already heads there or nothing travels.
    mutating func externalSelection(_ index: Int?) -> Int? {
        committed = index
        guard let index, !dragging, start != nil, toIndex != index else { return nil }
        return index
    }

    /// Starts a spring travel from `from` to the rest box of option `toIndex`. The target is always an explicit index:
    /// the caller's `selection` binding may still return the old value right after a write (B1.1).
    mutating func travel(from: CGRect, toIndex: Int, pulse: Bool, at now: Date, widths: [CGFloat], gap: CGFloat,
                         height: CGFloat) {
        self.from = from
        to = KineticLensMotion.restBox(index: toIndex, widths: widths, gap: gap, height: height)
        self.toIndex = toIndex
        start = now
        self.pulse = pulse
        generation += 1
    }
}

struct DSSlidingSegmented<T: Hashable>: View {
    let options: [T]
    @Binding var selection: T
    let label: (T) -> String
    let size: DSSegmentedSize
    /// Group name for the whole control (e.g. "History chart period"), set on
    /// an `.accessibilityElement(children: .contain)` container. Pass it here,
    /// never as `.accessibilityLabel` on the control from outside: that label
    /// would replace every segment's own name. `nil` = no container element.
    let groupLabel: String?
    /// Optional stable AX identifier per segment (VISUAL-COVERAGE Amendment 1):
    /// `.accessibilityLabel` below lands in AXAttributedDescription, which
    /// System Events (osascript UI automation) cannot read — `AXIdentifier` is
    /// the language-independent, script-readable handle. `nil` for every
    /// existing call site (no identifier set, unchanged from before).
    let identifier: (T) -> String?
    /// REDESIGN-HISTORY: segments that cannot be chosen (History ranges longer than the data). Default: none.
    let disabled: (T) -> Bool
    /// `.help` shown on every disabled segment (one reason for all of them), nil = no tooltip.
    let disabledHelp: String?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var stretch: CGFloat = 1.0
    /// Transform-origin for the stretch scale, direction-aware: anchored at the
    /// side the thumb is moving TO, so the stretch smears back toward the side it
    /// came from. Updated in `select(_:)`, the sole mutator of `selection`.
    @State private var stretchAnchor: UnitPoint = .trailing
    /// Outer container inset (spec §2.3): track, thumb, and labels all sit
    /// inset 3 pt from the control's own bounds.
    private let containerPadding: CGFloat = 3
    /// Thumb inset beyond `containerPadding` — 0 per Desktop/Segmented Control Spec.md
    /// §2 ("top: 3px; bottom: 3px — insets equal the capsule padding", nothing extra).
    private let thumbInset: CGFloat = 0
    /// Each segment's rendered width, keyed by index — read from the label's
    /// own laid-out geometry (`.onGeometryChange`, not a `GeometryReader`
    /// inside the animated subtree: that previously collapsed the row to
    /// ~6 pt mid-transition). Drives both the thumb's width and its offset.
    @State private var widths: [Int: CGFloat] = [:]
    /// Label row height, measured the same way as `widths`. The `.background`
    /// this control's thumb sits in is proposed the FULL padded frame (labels
    /// + `containerPadding` on every side), so without an explicit height the
    /// thumb — constrained only in width — stretches to fill that full height
    /// instead of matching the label row. Uniform across segments (same font/
    /// `vPad` per size variant), so the last write wins.
    @State private var rowHeight: CGFloat = 0
    /// Called when the already-selected segment is clicked again (selection does not change).
    private let onReselect: ((T) -> Void)?
    /// Opt-in kinetic lens (S3): spring travel with a pulse, drag and throw, arrow/Home/End keys. Off = the classic
    /// stretch-and-spring thumb, unchanged.
    private let kinetic: Bool
    @Environment(\.storageIsLive) private var storageIsLive
    @Environment(\.socFrozen) private var socFrozen
    @Environment(\.socReducedMotion) private var socReducedMotion
    private let storageStyle: Bool
    private let compactLift: Bool
    private let socActive: Bool?
    private let socFocus: Binding<Bool>?
    private let socCanUseInput: (() -> Bool)?
    @State private var segmentVisible = true
    @State private var lens = KineticLensState()
    @FocusState private var focusedIndex: Int?
    @GestureState private var dragActive = false

    init(options: [T], selection: Binding<T>, size: DSSegmentedSize = .card,
         groupLabel: String? = nil,
         identifier: @escaping (T) -> String? = { _ in nil },
         disabled: @escaping (T) -> Bool = { _ in false }, disabledHelp: String? = nil,
         onReselect: ((T) -> Void)? = nil, kinetic: Bool = false, storageStyle: Bool = false, compactLift: Bool = false,
         socActive: Bool? = nil, socFocus: Binding<Bool>? = nil, socCanUseInput: (() -> Bool)? = nil,
         label: @escaping (T) -> String) {
        self.options = options
        self._selection = selection
        self.size = size
        self.groupLabel = groupLabel
        self.identifier = identifier
        self.disabled = disabled
        self.disabledHelp = disabledHelp
        self.onReselect = onReselect
        self.compactLift = compactLift
        self.kinetic = kinetic
        self.storageStyle = storageStyle
        self.socActive = socActive
        self.socFocus = socFocus
        self.socCanUseInput = socCanUseInput
        self.label = label
    }

    private var selectedIndex: Int {
        options.firstIndex(of: selection) ?? 0
    }

    private var thumbWidth: CGFloat {
        widths[selectedIndex] ?? 0
    }

    private var thumbOffset: CGFloat {
        let precedingWidths = (0..<selectedIndex).reduce(CGFloat(0)) { $0 + (widths[$1] ?? 0) }
        return precedingWidths + size.gap * CGFloat(selectedIndex)
    }

    private func segmentButton(_ index: Int, _ option: T) -> some View {
        Button {
            if socActive != nil && isPointerEvent { focusedIndex = nil }
            select(option)
        } label: {
            segmentLabel(option)
        }
        .buttonStyle(.plain)
        .disabled(disabled(option))
        .opacity(disabled(option) ? 0.45 : 1)
        .accessibilityLabel(label(option))
        .accessibilityAddTraits(option == selection ? .isSelected : [])
        .modifier(DSOptionalAXIdentifier(id: identifier(option)))
        .animation(
            reduceMotion ? .easeInOut(duration: DSMotion.reduceMotionFallback) : .easeInOut(duration: 0.18),
            value: selection
        )
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { newSize in
            widths[index] = newSize.width
            rowHeight = newSize.height
        }
    }

    private func segmentLabel(_ option: T) -> some View {
        Text(label(option))
            .font(size.font)
            .foregroundStyle(option == selection ? DS3.ink : DS3.muted)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(height: storageStyle ? 16 : nil)
            .padding(.horizontal, size.hPad)
            .padding(.vertical, size.vPad)
            .contentShape(Rectangle())
            // macOS shows no help tag on a disabled button, so the tooltip sits on the label
            // view, which stays hit-testable (History.dc.html:82 `title` on a wrapper).
            .help(disabled(option) ? (disabledHelp ?? "") : "")
    }

    private var settledStorageBody: some View {
        HStack(spacing: size.gap) {
            ForEach(options, id: \.self) { option in
                segmentLabel(option).background {
                    if option == selection { thumb }
                }
            }
        }
        .padding(containerPadding)
        .background { track }
    }

    var body: some View {
        if kinetic && (socActive == false || (storageStyle && !storageIsLive)) {
            settledStorageBody
                .accessibilityHidden(socActive == false)
        } else if kinetic && storageStyle {
            kineticBody
                .gesture(StorageLensGesture(changed: storageChanged, ended: storageEnded, cancelled: cancelDrag))
                .onScrollVisibilityChange(threshold: 0.001) { visible in
                    segmentVisible = visible
                    if !visible { stopStorageLens() }
                }
                .onDisappear { stopStorageLens() }
        } else if kinetic { kineticBody } else { classicBody }
    }

    private var classicBody: some View {
        HStack(spacing: size.gap) {
            ForEach(Array(options.enumerated()), id: \.element) { index, option in
                segmentButton(index, option)
            }
        }
        .padding(containerPadding)
        .background(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                track

                thumb
                    .frame(width: max(0, thumbWidth - 2 * thumbInset), height: max(0, rowHeight - 2 * thumbInset))
                    .offset(x: containerPadding + thumbInset + thumbOffset, y: containerPadding + thumbInset)
                    .scaleEffect(x: stretch, y: 1, anchor: stretchAnchor)
                    .animation(nil, value: widths)
                    .animation(nil, value: rowHeight)
                    .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.68), value: selection)
            }
        }
        .modifier(DSOptionalAXGroupLabel(label: groupLabel))
    }

    /// Mockup track (S:87, CPU:67, I:197): flat `--field` fill with a 1 pt inset `--line` ring. The card/header
    /// tracks' `inset 0 1px 3px rgba(0,0,0,.08)` is not drawn (MOCKUP-DEVIATIONS-REVIEW D2).
    private var track: some View {
        // `.circular`: the default (continuous) capsule stroke leaves square nubs at both ends (see `DS3Switch`).
        Capsule(style: .circular).fill(DS3.field)
            .ds3InsetRims(Capsule(style: .circular), ring: DS3.line, ringWidth: 1)
    }

    /// Mockup lens (S:88, H:124): `--lens` fill, `inset 0 1px 0 rim-hi`, `inset 0 0 0 .5px rim-mid`, `--lens-sh`
    /// (= `DS3Shadow.lens`). Same recipe as the Settings sidebar pill (`SettingsView.navRow`).
    private var thumb: some View {
        Capsule(style: .circular).fill(DS3.lens)
            .ds3InsetRims(Capsule(style: .circular), top: DS3.rimHi, ring: DS3.rimMid)
            .ds3Elevation(.lens, in: Capsule(style: .circular))
    }

    private func select(_ option: T) {
        guard !disabled(option), socCanUseInput?() != false else { return }
        if kinetic { selectKinetic(option); return }
        guard option != selection else {
            onReselect?(option)
            return
        }
        let oldIndex = selectedIndex
        let newIndex = options.firstIndex(of: option) ?? oldIndex
        // Anchor at the side the thumb is moving TO, so it visually smears
        // back toward where it came from (prototype: transform-origin follows
        // movement direction, not the departure side).
        stretchAnchor = newIndex > oldIndex ? .trailing : .leading
        selection = option
        guard !reduceMotion else { return }
        // Two sequential eased legs (1 -> 1.09 -> 1), each 0.19s, mirroring the
        // prototype's `transform .19s ease-out` transition being retriggered
        // twice: once when the stretch is applied, once 190ms later when it's
        // cleared.
        withAnimation(.easeOut(duration: 0.19)) {
            stretch = 1.09
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.19) { [self] in
            withAnimation(.easeOut(duration: 0.19)) {
                stretch = 1.0
            }
        }
    }
}

// MARK: - Kinetic lens (MEMORY-PAGE-DESIGN S3)

extension DSSlidingSegmented {
    /// Reduce Motion or a frozen snapshot: the lens snaps and does not lift.
    private var snaps: Bool {
        reduceMotion || DS3Motion.isFrozen || (storageStyle && !segmentVisible)
            || (socActive != nil && (socFrozen || socReducedMotion))
    }

    private var isPointerEvent: Bool {
        switch NSApp.currentEvent?.type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged: true
        default: false
        }
    }

    private var widthArray: [CGFloat] { options.indices.map { widths[$0] ?? 0 } }

    private var enabledIndices: [Int] { options.indices.filter { !disabled(options[$0]) } }

    /// The lens box on screen at `date` (row-local).
    private func lensBox(at date: Date) -> CGRect {
        lens.box(at: date, selected: selectedIndex, widths: widthArray, gap: size.gap, height: rowHeight)
    }

    /// The index every kinetic read uses: never the binding getter, which may return a render-time value after a write.
    private var committedIndex: Int { lens.committedIndex(selected: selectedIndex) }

    /// Starts a spring travel from `from` to the rest box of option `index`. The target is explicit and `selection` is
    /// never read back after a write: a binding whose getter returns a value captured at render would give the old option.
    private func travel(from: CGRect, to index: Int, pulse: Bool, at now: Date) {
        guard !snaps else { lens.start = nil; return }
        lens.travel(from: from, toIndex: index, pulse: pulse, at: now, widths: widthArray, gap: size.gap,
                    height: rowHeight)
    }

    /// Click or key on another option: commits once and animates the lens from where it is on screen. The same option, or
    /// the one already travelling to, is not a change (`onReselect` only).
    fileprivate func selectKinetic(_ option: T) {
        guard let index = options.firstIndex(of: option),
              lens.clickTravel(index: index, selected: selectedIndex, at: Date(), widths: widthArray, gap: size.gap,
                               height: rowHeight, animates: !snaps) != nil else {
            onReselect?(option)
            return
        }
        selection = option
    }

    fileprivate var kineticBody: some View {
        HStack(spacing: size.gap) {
            ForEach(Array(options.enumerated()), id: \.element) { index, option in
                segmentButton(index, option)
                    .focused($focusedIndex, equals: index)
                    .focusEffectDisabled(socActive != nil)
                    .overlay {
                        if socActive != nil, focusedIndex == index {
                            Capsule(style: .circular).strokeBorder(DS3.accentInk, lineWidth: 2)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
            }
        }
        .coordinateSpace(.named("ds-kinetic"))
        .padding(containerPadding)
        .background(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                track
                if storageStyle && !DS3Motion.isFrozen && segmentVisible {
                    let rest = KineticLensMotion.restBox(index: selectedIndex, widths: widthArray, gap: size.gap, height: rowHeight)
                    StorageLensLayer(lens: lens, box: snaps ? rest : lensBox(at: Date()), rest: rest,
                                     moves: !snaps, compact: compactLift)
                        .padding(containerPadding).allowsHitTesting(false).accessibilityHidden(true)
                } else if storageStyle {
                    let box = lensBox(at: Date())
                    thumb.frame(width: box.width, height: box.height)
                        .offset(x: containerPadding + box.minX, y: containerPadding + box.minY)
                } else if socActive != nil && snaps {
                    let box = lensBox(at: Date())
                    thumb.frame(width: box.width, height: box.height)
                        .offset(x: containerPadding + box.minX, y: containerPadding + box.minY)
                } else { kineticThumb }
            }
        }
        .highPriorityGesture(
            DragGesture(minimumDistance: KineticLensMotion.activation, coordinateSpace: .named("ds-kinetic"))
                .updating($dragActive) { _, state, _ in state = true }
                .onChanged { dragChanged($0) }
                .onEnded { dragEnded($0) }, including: storageStyle ? .subviews : .all
        )
        .onKeyPress(keys: [.leftArrow, .rightArrow, .home, .end, .return]) { press in
            guard socCanUseInput?() != false else { return .ignored }
            if press.key == .return {
                guard storageStyle || socActive != nil, let focusedIndex else { return .ignored }
                select(options[focusedIndex])
                return .handled
            }
            return keyMove(press.key)
        }
        .onChange(of: dragActive) { _, active in
            guard !active else { return }
            if lens.dragging { cancelDrag() } else { lens.rejected = false }
        }
        .onChange(of: focusedIndex) { _, index in
            guard socActive != nil else { return }
            if index != nil && isPointerEvent { focusedIndex = nil }
            let isFocused = focusedIndex != nil
            if socFocus?.wrappedValue != isFocused { socFocus?.wrappedValue = isFocused }
        }
        .onChange(of: socFocus?.wrappedValue, initial: true) { _, requested in
            if requested == true && focusedIndex == nil { focusedIndex = committedIndex }
            else if requested == false { focusedIndex = nil }
        }
        .onChange(of: widths) { _, _ in retarget() }
        .onChange(of: selection) { _, new in
            // Mid-travel, an outside write retargets the lens from where it is (its own writes already head there).
            if let index = lens.externalSelection(options.firstIndex(of: new)) {
                let now = Date()
                travel(from: lensBox(at: now), to: index, pulse: false, at: now)
            }
        }
        // Reduce Motion switched on mid-travel: the lens settles at once instead of finishing the spring.
        .onChange(of: snaps) { _, now in
            if now {
                if storageStyle { stopStorageLens() } else { lens.start = nil }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            if socActive == nil { cancelDrag() }
            else { revokeSocInput() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if socActive == nil { cancelDrag() }
            else { revokeSocInput() }
        }
        .task(id: storageStyle && lens.start == nil ? nil : lens.generation) {
            guard lens.start != nil else { return }
            let generation = lens.generation
            try? await Task.sleep(for: .seconds(KineticLensMotion.travel))
            if !Task.isCancelled, lens.generation == generation { lens.start = nil }
        }
        .onDisappear {
            if socActive != nil {
                lens = KineticLensState()
                focusedIndex = nil
                socFocus?.wrappedValue = false
            }
        }
        .modifier(DSOptionalAXGroupLabel(label: groupLabel))
    }

    /// Drawn in a timeline that runs only while a travel is in flight; at rest and while dragging it is paused and the
    /// box comes from state.
    private var kineticThumb: some View {
        TimelineView(.animation(minimumInterval: nil, paused: lens.start == nil)) { ctx in
            let box = lensBox(at: ctx.date)
            let lifted = lens.lifted
            thumb
                .overlay(Capsule(style: .circular).fill(DS3.chip).opacity(lifted ? 0.16 : 0))
                .shadow(color: .black.opacity(lifted ? 0.35 : 0), radius: 12, y: 10)
                .animation(.easeOut(duration: snaps ? 0.12 : 0.25), value: lifted)
                .scaleEffect(x: lifted && !snaps ? KineticLensMotion.lift.width : 1,
                             y: lifted && !snaps ? KineticLensMotion.lift.height : 1)
                .animation(snaps ? nil : CubicBezierCurve.lift.animation(0.4), value: lifted)
                .frame(width: max(0, box.width), height: max(0, box.height))
                .offset(x: containerPadding + box.minX, y: containerPadding + box.minY)
        }
    }

    // MARK: Drag

    private func storageChanged(_ dx: CGFloat, _ began: Bool) {
        if began { lens.rejected = false }
        guard !lens.rejected && segmentVisible else { return }
        let centres = KineticLensMotion.centres(widths: widthArray, gap: size.gap)
        guard let first = centres.first, let last = centres.last, last > first else { return }
        if !lens.dragging {
            lens.originFraction = (lensBox(at: Date()).midX - first) / (last - first)
            lens.committedAtDragStart = committedIndex
            lens.start = nil
            lens.dragging = true
            lens.lifted = true
        }
        lens.dragFraction = min(1, max(0, lens.originFraction + dx / (last - first)))
    }

    private func storageEnded(_ velocity: CGFloat) {
        defer { lens.rejected = false }
        guard lens.dragging else { return }
        let now = Date()
        let box = lensBox(at: now)
        let centres = KineticLensMotion.centres(widths: widthArray, gap: size.gap)
        let target = StorageLensDrag.target(centre: box.midX, velocity: velocity, centres: centres)
        if let write = lens.endDrag(box: box, velocity: 0, centres: centres, enabled: [target],
                                    selected: selectedIndex, at: now, widths: widthArray, gap: size.gap,
                                    height: rowHeight, animates: !snaps) {
            selection = options[write]
        }
    }

    private func stopStorageLens() {
        if lens.dragging {
            _ = lens.cancelDrag(selected: selectedIndex, optionCount: options.count, gestureActive: true)
        }
        lens.start = nil
    }

    private func dragChanged(_ v: DragGesture.Value) {
        guard !lens.rejected, socCanUseInput?() != false else { return }
        let dx = v.translation.width, dy = v.translation.height
        let centres = KineticLensMotion.centres(widths: widthArray, gap: size.gap)
        guard let first = centres.first, let last = centres.last, last > first else { return }
        if !lens.dragging {
            // A vertical-dominant first move is not ours: nothing moves for this gesture.
            if abs(dy) > abs(dx) {
                lens.rejected = true
                return
            }
            if socActive != nil { focusedIndex = nil }
            let presented = lensBox(at: Date())
            lens.originFraction = min(max((presented.midX - first) / (last - first), 0), 1)
            lens.dragging = true
            lens.start = nil
            lens.lifted = true
            lens.committedAtDragStart = committedIndex
        }
        lens.dragFraction = min(max(lens.originFraction + dx / (last - first), 0), 1)
        lens.lastChange = Date()
    }

    private func dragEnded(_ v: DragGesture.Value) {
        defer { lens.rejected = false }
        guard lens.dragging else { return }
        guard socCanUseInput?() != false else { revokeSocInput(); return }
        let now = Date()
        let box = lensBox(at: now)
        let stale = lens.lastChange.map { now.timeIntervalSince($0) > KineticLensMotion.staleVelocity } ?? true
        let velocity: CGFloat = stale ? 0 : v.velocity.width
        // The throw lands on the nearest enabled segment.
        let centres = KineticLensMotion.centres(widths: widthArray, gap: size.gap)
        if let write = lens.endDrag(box: box, velocity: velocity, centres: centres, enabled: enabledIndices,
                                    selected: selectedIndex, at: now, widths: widthArray, gap: size.gap,
                                    height: rowHeight, animates: !snaps) {
            selection = options[write]
        }
    }

    /// The gesture ended without `onEnded` (reset), or the window or app lost focus mid-drag: restore the selection
    /// and settle from the dragged box.
    private func cancelDrag() {
        guard lens.dragging else { return }
        let box = lensBox(at: Date())
        let r = lens.cancelDrag(selected: selectedIndex, optionCount: options.count, gestureActive: storageStyle || dragActive)
        if r.restore { selection = options[r.target] }
        travel(from: box, to: r.target, pulse: false, at: Date())
    }

    private func revokeSocInput() {
        // Native key loss is delivered even if SwiftUI coalesces a rapid regain.
        // Discard the rest of this gesture and settle without starting a travel.
        _ = lens.cancelDrag(selected: selectedIndex, optionCount: options.count, gestureActive: dragActive)
        lens.start = nil
        focusedIndex = nil
        socFocus?.wrappedValue = false
    }

    // MARK: Keys, width changes

    private func keyMove(_ key: KeyEquivalent) -> KeyPress.Result {
        let enabled = enabledIndices
        guard !enabled.isEmpty else { return .ignored }
        let current = lens.keyOrigin(focused: focusedIndex, selected: selectedIndex, enabled: enabled)
        let motionKey: KineticLensMotion.Key
        switch key {
        case .leftArrow: motionKey = .left
        case .rightArrow: motionKey = .right
        case .home: motionKey = .home
        default: motionKey = .end
        }
        guard let target = KineticLensMotion.keyTarget(motionKey, committed: current, enabled: enabled) else {
            return .handled
        }
        if target != committedIndex { select(options[target]) }
        focusedIndex = target
        return .handled
    }

    /// Label widths changed (a language switch, the first measurement): at rest the lens follows them, mid-travel it
    /// retargets from where it is, mid-drag the fraction remaps by itself.
    private func retarget() {
        guard !lens.dragging else { return }
        let now = Date()
        if let start = lens.start, now.timeIntervalSince(start) < KineticLensMotion.travel {
            travel(from: lensBox(at: now), to: committedIndex, pulse: false, at: now)
        }
    }
}

// MARK: - Bleed-rect clip shape

/// A clip shape that crops the edges an animation needs cropped while letting
/// an outer glow or shadow survive on the edges left at their default 0.
struct BleedRect: Shape {
    var top: CGFloat = 0
    var leading: CGFloat = 0
    var trailing: CGFloat = 0
    var bottom: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        Path(CGRect(
            x: rect.minX - leading,
            y: rect.minY - top,
            width: rect.width + leading + trailing,
            height: rect.height + top + bottom
        ))
    }
}

// AppKit leaves the sequence possible until an axis wins. Delaying primary events
// until failure preserves native clicks without delivering a second click on release.
private struct StorageLensGesture: NSGestureRecognizerRepresentable {
    let changed: (CGFloat, Bool) -> Void
    let ended: (CGFloat) -> Void
    let cancelled: () -> Void

    func makeNSGestureRecognizer(context: Context) -> Recognizer {
        let recognizer = Recognizer(target: nil, action: nil)
        recognizer.delaysPrimaryMouseButtonEvents = true
        return recognizer
    }

    func handleNSGestureRecognizerAction(_ recognizer: Recognizer, context: Context) {
        switch recognizer.state {
        case .began, .changed: changed(recognizer.dx, recognizer.state == .began)
        case .ended: ended(recognizer.throwSpeed)
        case .cancelled: cancelled()
        default: break
        }
    }

    final class Recognizer: NSGestureRecognizer {
        private var origin = CGPoint.zero
        private var sample = StorageLensDrag(time: 0)
        var dx: CGFloat = 0
        var throwSpeed: CGFloat = 0

        override func mouseDown(with event: NSEvent) {
            super.mouseDown(with: event)
            origin = event.locationInWindow
            sample = StorageLensDrag(time: event.timestamp)
        }
        override func mouseDragged(with event: NSEvent) {
            super.mouseDragged(with: event)
            dx = event.locationInWindow.x - origin.x
            sample.update(dx: dx, dy: event.locationInWindow.y - origin.y, time: event.timestamp)
            switch sample.axis {
            case .pending: break
            case .vertical: state = .failed
            case .horizontal: state = state == .possible ? .began : .changed
            }
        }
        override func mouseUp(with event: NSEvent) {
            super.mouseUp(with: event)
            throwSpeed = sample.release(at: event.timestamp)
            state = state == .possible ? .failed : .ended
        }
        override func mouseCancelled(with event: NSEvent) {
            super.mouseCancelled(with: event)
            state = state == .possible ? .failed : .cancelled
        }
    }
}

// One surface at rest and in flight. Core Animation interpolates capsule paths
// in points, leaving the border widths and exterior-only shadows independent of size.
private struct StorageLensLayer: NSViewRepresentable {
    let lens: KineticLensState
    let box: CGRect
    let rest: CGRect
    let moves: Bool
    let compact: Bool

    func makeNSView(context: Context) -> Host { Host(frame: .zero) }
    func updateNSView(_ view: Host, context: Context) { view.apply(self) }
    static func dismantleNSView(_ view: Host, coordinator: ()) { view.stop() }

    final class Host: NSView {
        private let carrier = CALayer()
        private let shadowGroup = CALayer()
        private let cutout = CAShapeLayer()
        private let shadows = DS3Shadow.lens.layers.map { _ in CALayer() }
        private let liftShadow = CALayer()
        private let face = CAShapeLayer()
        private let chip = CAShapeLayer()
        private let border = CAShapeLayer()
        private let highlight = CAGradientLayer()
        private let highlightMask = CAShapeLayer()
        private var generation: Int?
        private var dragging = false
        private var liftDeadline: CFTimeInterval?
        private var baseBox: CGRect = .zero
        private var envelope: CGRect = .zero
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layerContentsRedrawPolicy = .never
            layer?.addSublayer(carrier)
            carrier.anchorPoint = .zero

            carrier.addSublayer(shadowGroup)
            shadowGroup.mask = cutout
            cutout.fillRule = .evenOdd
            cutout.fillColor = NSColor.black.cgColor
            for shadow in shadows + [liftShadow] { shadowGroup.addSublayer(shadow) }

            carrier.addSublayer(face)
            carrier.addSublayer(chip)
            carrier.addSublayer(border)
            carrier.addSublayer(highlight)
            border.fillColor = nil
            border.lineWidth = 0.5
            highlight.startPoint = CGPoint(x: 0.5, y: 0)
            highlight.endPoint = CGPoint(x: 0.5, y: 1)
            highlight.mask = highlightMask
            highlightMask.strokeColor = NSColor.black.cgColor
            highlightMask.fillColor = nil
            highlightMask.lineWidth = 1
            liftShadow.shadowColor = NSColor.black.cgColor
            liftShadow.shadowOffset = CGSize(width: 0, height: 10)
            liftShadow.shadowRadius = 12
            chip.opacity = 0
            updateColors()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateColors()
        }

        private func updateColors() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            face.fillColor = ds3Resolve(DS3.lens, in: effectiveAppearance)
            border.strokeColor = ds3Resolve(DS3.rimMid, in: effectiveAppearance)
            chip.fillColor = ds3Resolve(DS3.chip, in: effectiveAppearance)
            let ramp = RimAmbient.ramp(alpha: 0.55, ground: DS3.rimGroundDark)
            highlight.colors = ramp.map { ds3Resolve(DS3.rimHi.opacity($0.multiplier), in: effectiveAppearance) }
            highlight.locations = ramp.map { NSNumber(value: 0.18 * $0.location) }
            for (shadow, style) in zip(shadows, DS3Shadow.lens.layers) {
                shadow.shadowColor = ds3Resolve(style.color, in: effectiveAppearance)
                shadow.shadowOpacity = 1
                shadow.shadowRadius = style.radius
                shadow.shadowOffset = CGSize(width: 0, height: style.y)
            }
            CATransaction.commit()
        }

        private var animatedLayers: [CALayer] {
            [carrier, cutout, face, chip, border, highlight, highlightMask, liftShadow] + shadows
        }

        func stop() {
            for layer in animatedLayers { layer.removeAllAnimations() }
        }

        func apply(_ input: StorageLensLayer) {
            let lens = input.lens
            let drag = input.moves && lens.dragging
            let travel = input.moves && !drag && lens.start != nil
            let next = drag ? input.box : input.rest
            guard next.width > 0, next.height > 0 else { stop(); return }
            if generation == lens.generation && baseBox == next && dragging == drag && travelling == travel { return }

            let now = CACurrentMediaTime()
            let old = carrier.presentation() ?? carrier
            let oldPosition = old.position
            let oldSize = old.bounds.size
            let hadBox = !baseBox.isEmpty
            let oldTint = chip.presentation()?.opacity ?? chip.opacity
            let oldShadow = liftShadow.presentation()?.shadowOpacity ?? liftShadow.shadowOpacity
            let wasDragging = dragging
            let startsTravel = travel && generation != lens.generation
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }

            let target = drag ? KineticLensMotion.liftedBox(next, compact: input.compact) : next
            if envelope.width < target.width + 96 || envelope.height < target.height + 96 {
                let width = max(target.width + 120, envelope.width)
                let height = max(target.height + 120, envelope.height)
                envelope = CGRect(x: -width / 2, y: -height / 2, width: width, height: height)
                let localLayers: [CALayer] = [shadowGroup, cutout, highlightMask, face, chip, border, liftShadow] + shadows
                for layer in localLayers {
                    layer.anchorPoint = .zero
                    layer.bounds = envelope
                    layer.position = envelope.origin
                }
            }

            generation = lens.generation
            baseBox = next
            dragging = drag
            travelling = travel

            if startsTravel {
                stop()
                let origin = hadBox ? CGRect(x: oldPosition.x - oldSize.width / 2, y: oldPosition.y - oldSize.height / 2,
                                             width: oldSize.width, height: oldSize.height) : lens.from
                let elapsed = max(0, Date().timeIntervalSince(lens.start ?? Date()))
                let frames = (0...124).map { i in
                    KineticLensMotion.box(from: origin, to: target, elapsed: Double(i) / 200, pulse: lens.pulse)
                }
                let duration = max(KineticLensMotion.travel - elapsed, 0.001)
                applyGeometry(frames, duration: duration, movesPosition: true)
                liftDeadline = nil
            } else if drag {
                if !wasDragging { liftDeadline = now + 0.4 }
                let remaining = liftDeadline.map { max(0, $0 - now) } ?? 0
                if remaining > 0 {
                    let from = CGRect(x: next.midX - oldSize.width / 2, y: next.midY - oldSize.height / 2,
                                      width: oldSize.width, height: oldSize.height)
                    applyGeometry([hadBox ? from : next, target], duration: remaining, movesPosition: false)
                } else {
                    applyGeometry([target], duration: 0, movesPosition: false)
                }
            } else if !travel {
                stop()
                applyGeometry([target], duration: 0, movesPosition: false)
                liftDeadline = nil
            }
            chip.opacity = drag ? 0.16 : 0
            liftShadow.shadowOpacity = drag ? 0.35 : 0
            if drag != wasDragging && input.moves {
                animate(chip, key: "opacity", values: [oldTint, chip.opacity], duration: 0.4, eased: true)
                animate(liftShadow, key: "shadowOpacity", values: [oldShadow, liftShadow.shadowOpacity], duration: 0.4, eased: true)
            }
        }

        private var travelling = false

        private func applyGeometry(_ frames: [CGRect], duration: CFTimeInterval, movesPosition: Bool) {
            let local = frames.map { CGRect(x: -$0.width / 2, y: -$0.height / 2, width: $0.width, height: $0.height) }
            let positions = frames.map { CGPoint(x: $0.midX, y: $0.midY) }
            let bounds = frames.map { CGRect(origin: .zero, size: $0.size) }
            let paths = local.map { KineticLensMotion.capsulePath(in: $0) }
            let rings = local.map { KineticLensMotion.capsulePath(in: $0, inset: 0.25) }
            let highlights = local.map { KineticLensMotion.capsulePath(in: $0, inset: 0.5) }
            let shields = paths.map { path in
                let cutout = CGMutablePath()
                cutout.addRect(envelope)
                cutout.addPath(path)
                return cutout
            }

            guard let last = frames.indices.last else { return }
            carrier.position = positions[last]
            carrier.bounds = bounds[last]
            face.path = paths[last]
            chip.path = paths[last]
            border.path = rings[last]
            highlight.bounds = local[last]
            highlightMask.path = highlights[last]
            cutout.path = shields[last]
            for (shadow, inset) in zip(shadows + [liftShadow], DS3Shadow.lens.layers.map(\.inset) + [8]) {
                let outlines = local.map { KineticLensMotion.capsulePath(in: $0, inset: inset) }
                shadow.shadowPath = outlines[last]
                animate(shadow, key: "shadowPath", values: outlines, duration: duration, eased: !movesPosition)
            }
            animate(carrier, key: "position", values: positions.map(NSValue.init(point:)),
                    duration: movesPosition ? duration : 0)
            animate(carrier, key: "bounds", values: bounds.map(NSValue.init(rect:)), duration: duration, eased: !movesPosition)
            animate(face, key: "path", values: paths, duration: duration, eased: !movesPosition)
            animate(chip, key: "path", values: paths, duration: duration, eased: !movesPosition)
            animate(border, key: "path", values: rings, duration: duration, eased: !movesPosition)
            animate(highlight, key: "bounds", values: local.map(NSValue.init(rect:)), duration: duration, eased: !movesPosition)
            animate(highlightMask, key: "path", values: highlights, duration: duration, eased: !movesPosition)
            animate(cutout, key: "path", values: shields, duration: duration, eased: !movesPosition)
        }

        private func animate<T>(_ layer: CALayer, key: String, values: [T], duration: CFTimeInterval, eased: Bool = false) {
            guard duration > 0, values.count > 1 else { layer.removeAnimation(forKey: key); return }
            let animation = CAKeyframeAnimation(keyPath: key)
            animation.values = values
            animation.duration = duration
            if eased {
                animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.68, 0.25, 1.2)
            }
            layer.add(animation, forKey: key)
        }
    }
}
