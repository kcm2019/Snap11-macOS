import AppKit
import Combine
import SwiftUI

// MARK: - Snap Layouts flyout (Windows 11 style)
//
// A borderless, non-activating panel that floats below the target window's
// title bar and shows miniature diagrams of every snap layout for that
// window's screen aspect ratio. Hovering (or arrow-keying to) a zone
// highlights it; clicking it (or pressing Return) snaps the target window
// into that zone and, for multi-zone layouts, hands off to Snap Assist.
//
// Shared contracts used here (defined by sibling modules, not redefined):
//   WindowInfo, SnapZone, SnapLayout, AppSettings, LayoutCatalog,
//   SnapManager, SnapAssistController.
//
// Assumed shapes, per the shared contract:
//   SnapZone.normalizedRect is in 0...1 space with a bottom-left origin
//   (AppKit-style, y == 0 at the bottom), so Y is flipped when drawing
//   into SwiftUI's top-left coordinate space.
//   SnapManager.snap(_ window:to zone:in layout:on screen:) and
//   SnapManager.snapFocused(to zone:in layout:).
//   SnapAssistController.present(layout:filledZoneIDs:screen:excluding:).

// MARK: - Metrics

/// Single source of truth for flyout geometry, shared by the SwiftUI view,
/// the panel sizing code, and the keyboard-navigation maths so all three
/// agree on where every zone miniature sits.
private enum FlyoutMetrics {
    static let columns = 3
    static let miniatureSize = CGSize(width: 104, height: 64)
    static let spacing: CGFloat = 10
    static let padding: CGFloat = 12
    static let cornerRadius: CGFloat = 8
    /// Visual inset applied to each zone rect inside a miniature, so
    /// adjacent zones read as separate tiles.
    static let zoneInset: CGFloat = 2
    static let zoneCornerRadius: CGFloat = 4

    static func contentSize(layoutCount: Int) -> CGSize {
        guard layoutCount > 0 else { return .zero }
        let cols = min(columns, layoutCount)
        let rows = Int(ceil(Double(layoutCount) / Double(cols)))
        let width = padding * 2
            + CGFloat(cols) * miniatureSize.width
            + CGFloat(max(cols - 1, 0)) * spacing
        let height = padding * 2
            + CGFloat(rows) * miniatureSize.height
            + CGFloat(max(rows - 1, 0)) * spacing
        return CGSize(width: width, height: height)
    }

    /// Frame of a layout miniature within the flyout content, top-left origin.
    static func miniatureFrame(layoutIndex: Int) -> CGRect {
        let col = layoutIndex % columns
        let row = layoutIndex / columns
        return CGRect(
            x: padding + CGFloat(col) * (miniatureSize.width + spacing),
            y: padding + CGFloat(row) * (miniatureSize.height + spacing),
            width: miniatureSize.width,
            height: miniatureSize.height
        )
    }
}

// MARK: - Flattened zone reference

/// One zone of one layout, flattened across all layouts so hover, click,
/// and keyboard selection all speak in a single index space.
private struct FlatZone: Identifiable {
    let layoutIndex: Int
    let zoneIndex: Int
    let layout: SnapLayout
    let zone: SnapZone

    var id: String { "\(layout.id)/\(zone.id)" }

    /// Centre of this zone within the flyout content (top-left origin),
    /// used for directional (arrow-key) navigation.
    var centerInFlyout: CGPoint {
        let mini = FlyoutMetrics.miniatureFrame(layoutIndex: layoutIndex)
        let r = zone.normalizedRect
        // normalizedRect is bottom-left origin; flyout space is top-left.
        return CGPoint(
            x: mini.minX + (r.minX + r.width / 2) * mini.width,
            y: mini.minY + (1 - (r.minY + r.height / 2)) * mini.height
        )
    }
}

// MARK: - View model

@MainActor
private final class FlyoutModel: ObservableObject {
    @Published var layouts: [SnapLayout] = []
    /// Index into `flatZones`; driven by both mouse hover and arrow keys.
    @Published var selectedIndex: Int = 0

    var onPick: ((SnapLayout, SnapZone) -> Void)?
    /// Zone hover in/out, for the full-size ghost preview on the
    /// target screen (handled by the controller).
    var onHoverZone: ((SnapLayout, SnapZone, Bool) -> Void)?

    /// Flattened zones, rebuilt only in `reset`. This was a computed
    /// property rebuilt on every access — several times per SwiftUI
    /// render (body, per-tile index lookup, tap) and per keypress —
    /// and hover re-renders the body on every zone change.
    private(set) var flatZones: [FlatZone] = []
    /// `(layoutIndex, zoneIndex)` -> flat index, for tile lookup
    /// without a linear scan per tile per render.
    private var flatIndexByPosition: [Int: Int] = [:]

    func flatIndex(layoutIndex: Int, zoneIndex: Int) -> Int? {
        flatIndexByPosition[layoutIndex * 64 + zoneIndex]
    }

    func reset(layouts: [SnapLayout]) {
        // Re-showing for the same aspect bucket hands back the same
        // layouts; reassigning would publish and re-render the
        // whole grid for nothing.
        if self.layouts != layouts {
            self.layouts = layouts
            flatZones = layouts.enumerated().flatMap { layoutIndex, layout in
                layout.zones.enumerated().map { zoneIndex, zone in
                    FlatZone(layoutIndex: layoutIndex, zoneIndex: zoneIndex,
                             layout: layout, zone: zone)
                }
            }
            flatIndexByPosition = Dictionary(
                uniqueKeysWithValues: flatZones.enumerated().map {
                    ($0.element.layoutIndex * 64 + $0.element.zoneIndex, $0.offset)
                })
        }
        if selectedIndex != 0 {
            selectedIndex = 0
        }
    }

    func pick(_ flat: FlatZone) {
        onPick?(flat.layout, flat.zone)
    }

    func pickSelected() {
        let zones = flatZones
        guard zones.indices.contains(selectedIndex) else { return }
        pick(zones[selectedIndex])
    }

    /// Select the first zone of the nth layout (number keys 1-6).
    func selectLayout(_ layoutIndex: Int) {
        guard layouts.indices.contains(layoutIndex) else { return }
        if let idx = flatIndex(layoutIndex: layoutIndex, zoneIndex: 0),
           selectedIndex != idx {
            selectedIndex = idx
        }
    }

    enum Direction { case left, right, up, down }

    /// Move selection to the nearest zone centre in the given direction.
    /// Left/right fall back to sequential movement when nothing lies that
    /// way geometrically (e.g. at a row edge), so the flattened list is
    /// always fully traversable.
    func moveSelection(_ direction: Direction) {
        let zones = flatZones
        guard zones.indices.contains(selectedIndex), zones.count > 1 else { return }
        let current = zones[selectedIndex].centerInFlyout

        var best: (index: Int, score: CGFloat)?
        for (index, candidate) in zones.enumerated() where index != selectedIndex {
            let c = candidate.centerInFlyout
            let dx = c.x - current.x
            let dy = c.y - current.y
            // Primary-axis distance must be positive in the pressed
            // direction; cross-axis offset is penalised so navigation
            // prefers zones roughly in line with the current one.
            let primary: CGFloat
            let cross: CGFloat
            switch direction {
            case .left:  primary = -dx; cross = abs(dy)
            case .right: primary = dx;  cross = abs(dy)
            case .up:    primary = -dy; cross = abs(dx)
            case .down:  primary = dy;  cross = abs(dx)
            }
            guard primary > 1 else { continue }
            let score = primary + cross * 2
            if best == nil || score < best!.score {
                best = (index, score)
            }
        }

        // Assign only on change: @Published re-renders the grid on
        // every set, including clamped no-op moves at the edges.
        let newIndex: Int
        if let best {
            newIndex = best.index
        } else if direction == .right {
            newIndex = min(selectedIndex + 1, zones.count - 1)
        } else if direction == .left {
            newIndex = max(selectedIndex - 1, 0)
        } else {
            return
        }
        if selectedIndex != newIndex {
            selectedIndex = newIndex
        }
    }
}

// MARK: - Panel

/// Borderless panel that can still become key (for arrow/Return/Esc)
/// without activating the app.
private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - Acrylic background

/// NSVisualEffectView bridge for the Windows 11 "acrylic" material.
/// `.behindWindow` blending blurs whatever is behind the transparent panel.
private struct AcrylicBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.isEmphasized = false
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

// MARK: - SwiftUI view

private struct SnapLayoutsFlyoutView: View {
    @ObservedObject var model: FlyoutModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let cols = min(FlyoutMetrics.columns, max(model.layouts.count, 1))
        let gridColumns = Array(
            repeating: GridItem(.fixed(FlyoutMetrics.miniatureSize.width),
                                spacing: FlyoutMetrics.spacing),
            count: cols
        )

        LazyVGrid(columns: gridColumns, spacing: FlyoutMetrics.spacing) {
            ForEach(Array(model.layouts.enumerated()), id: \.element.id) { layoutIndex, layout in
                miniature(layout: layout, layoutIndex: layoutIndex)
            }
        }
        .padding(FlyoutMetrics.padding)
        .background(AcrylicBackground())
        .clipShape(RoundedRectangle(cornerRadius: FlyoutMetrics.cornerRadius,
                                    style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: FlyoutMetrics.cornerRadius,
                             style: .continuous)
                .strokeBorder(borderColor, lineWidth: 1)
        )
    }

    private var borderColor: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.18)
            : Color.black.opacity(0.14)
    }

    private var zoneFill: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.22)
            : Color.black.opacity(0.14)
    }

    private var zoneStroke: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.35)
            : Color.black.opacity(0.28)
    }

    @ViewBuilder
    private func miniature(layout: SnapLayout, layoutIndex: Int) -> some View {
        ZStack {
            ForEach(Array(layout.zones.enumerated()), id: \.element.id) { zoneIndex, zone in
                zoneTile(layout: layout, zone: zone,
                         flatIndex: model.flatIndex(layoutIndex: layoutIndex,
                                                    zoneIndex: zoneIndex))
            }
        }
        .frame(width: FlyoutMetrics.miniatureSize.width,
               height: FlyoutMetrics.miniatureSize.height)
        .help(layout.name)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(layout.name)
    }

    @ViewBuilder
    private func zoneTile(layout: SnapLayout, zone: SnapZone, flatIndex: Int?) -> some View {
        let isSelected = flatIndex != nil && flatIndex == model.selectedIndex
        let mini = FlyoutMetrics.miniatureSize
        let r = zone.normalizedRect
        let width = max(r.width * mini.width - FlyoutMetrics.zoneInset * 2, 4)
        let height = max(r.height * mini.height - FlyoutMetrics.zoneInset * 2, 4)

        RoundedRectangle(cornerRadius: FlyoutMetrics.zoneCornerRadius, style: .continuous)
            .fill(isSelected ? Color.accentColor.opacity(0.85) : zoneFill)
            .overlay(
                RoundedRectangle(cornerRadius: FlyoutMetrics.zoneCornerRadius,
                                 style: .continuous)
                    .strokeBorder(isSelected ? Color.accentColor : zoneStroke,
                                  lineWidth: isSelected ? 1.5 : 1)
            )
            .frame(width: width, height: height)
            // Hit-testing modifiers MUST come before .position:
            // .position returns a view that fills the whole miniature,
            // so a .contentShape/.onHover/.onTapGesture attached after
            // it makes the entire miniature the hit area for every
            // tile — hovering anywhere highlighted the last-drawn
            // zone, offset from the cursor (the Dec 19, 2026 report).
            // Attached to the tile itself, hover/tap track the tile's
            // actual frame wherever .position then places it.
            .contentShape(Rectangle())
            .onHover { hovering in
                // Guard the assignment: @Published fires on every
                // set, and re-entering the already-selected tile
                // would re-render the whole grid for no change.
                if hovering, let flatIndex, model.selectedIndex != flatIndex {
                    model.selectedIndex = flatIndex
                }
                model.onHoverZone?(layout, zone, hovering)
            }
            .onTapGesture {
                if let flatIndex, model.flatZones.indices.contains(flatIndex) {
                    model.pick(model.flatZones[flatIndex])
                }
            }
            .position(
                x: (r.minX + r.width / 2) * mini.width,
                // Flip Y: normalizedRect is bottom-left origin, SwiftUI top-left.
                y: (1 - (r.minY + r.height / 2)) * mini.height
            )
            .accessibilityLabel("\(layout.name) zone")
            .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Controller

@MainActor
final class SnapLayoutsFlyoutController {
    static let shared = SnapLayoutsFlyoutController()

    private(set) var isVisible = false

    private let model = FlyoutModel()
    private var panel: KeyablePanel?
    private var hostingView: NSHostingView<SnapLayoutsFlyoutView>?

    /// Window the flyout will snap; nil means "whatever is focused".
    private var targetWindow: WindowInfo?
    private var targetScreen: NSScreen?

    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    private var localKeyMonitor: Any?
    private var resignKeyObserver: NSObjectProtocol?

    /// `layout.id/zone.id` currently shown as the ghost preview, so a
    /// hover-out that arrives after a neighbouring zone's hover-in
    /// does not hide the new zone's ghost.
    private var ghostZoneKey: String?

    private init() {
        model.onPick = { [weak self] layout, zone in
            self?.commit(layout: layout, zone: zone)
        }
        model.onHoverZone = { [weak self] layout, zone, hovering in
            self?.hoverZone(layout: layout, zone: zone, hovering: hovering)
        }
    }

    /// Hovering a zone miniature previews that zone's actual frame
    /// on the target screen; hovering out hides the preview.
    private func hoverZone(layout: SnapLayout, zone: SnapZone, hovering: Bool) {
        let key = "\(layout.id)/\(zone.id)"
        if hovering {
            // Already previewing this zone (leave+re-enter of the
            // same tile, or a duplicate hover-in): don't re-show
            // the ghost or recompute its frame.
            guard ghostZoneKey != key else { return }
            guard isVisible,
                  let screen = targetScreen ?? NSScreen.main ?? NSScreen.screens.first
            else { return }
            ghostZoneKey = key
            let frame = SnapGeometry.frame(
                for: zone,
                in: screen.visibleFrame,
                gap: CGFloat(AppSettings.shared.gapPixels)
            )
            GhostPreviewController.shared.show(frame: frame)
        } else if ghostZoneKey == key {
            ghostZoneKey = nil
            GhostPreviewController.shared.hide()
        }
    }

    private func hideGhost() {
        ghostZoneKey = nil
        GhostPreviewController.shared.hide()
    }

    // MARK: Show / hide

    func show(for window: WindowInfo?) {
        // Re-showing for a new target must not leave the previous
        // zone's ghost on screen.
        hideGhost()
        let screen = Self.screen(for: window)
        // Aspect of the usable area, not the full frame: menu bar /
        // Dock insets can push a squarish display across a threshold.
        let aspect = screen.map {
            $0.visibleFrame.width / max($0.visibleFrame.height, 1)
        } ?? (16.0 / 9.0)
        let layouts = LayoutCatalog.layouts(forAspect: aspect)
        guard !layouts.isEmpty else {
            hide()
            return
        }

        targetWindow = window
        targetScreen = screen
        model.reset(layouts: layouts)

        let size = FlyoutMetrics.contentSize(layoutCount: layouts.count)
        let panel = ensurePanel()
        panel.setContentSize(size)
        panel.setFrameOrigin(Self.origin(for: window, size: size, screen: screen))

        installMonitors()
        isVisible = true
        panel.orderFrontRegardless()
        // Become key so arrow keys / Return / Esc reach us, without
        // activating the app (non-activating panel).
        panel.makeKey()
    }

    func hide() {
        hideGhost()
        removeMonitors()
        panel?.orderOut(nil)
        isVisible = false
        targetWindow = nil
        targetScreen = nil
    }

    // MARK: Commit

    private func commit(layout: SnapLayout, zone: SnapZone) {
        // Capture before hide() clears the target.
        let window = targetWindow
        let screen = targetScreen
        hide()

        // Resolve the snapped window's ID even on the focused-window
        // path: Snap Assist needs it as the focus-return target when
        // the user cancels (reported Dec 19, 2026). Capture before snapping,
        // while it is still the focused window.
        let snappedWindowID = window?.id ?? WindowEngine.shared.focusedWindow()?.id

        let snapped: Bool
        if let window {
            snapped = SnapManager.shared.snap(window, to: zone, in: layout, on: screen)
        } else {
            snapped = SnapManager.shared.snapFocused(to: zone, in: layout)
        }

        // Snap Assist only follows a snap that actually happened.
        if snapped && layout.zones.count > 1 && AppSettings.shared.snapAssistEnabled {
            SnapAssistController.shared.present(
                layout: layout,
                filledZoneIDs: [zone.id],
                screen: screen,
                excluding: snappedWindowID
            )
        }
    }

    // MARK: Panel construction

    private func ensurePanel() -> KeyablePanel {
        if let panel { return panel }

        let panel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 160),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hasShadow = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .utilityWindow

        let hosting = NSHostingView(rootView: SnapLayoutsFlyoutView(model: model))
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting

        self.panel = panel
        self.hostingView = hosting
        return panel
    }

    // MARK: Positioning

    /// Screen containing the target window (largest intersection), falling
    /// back to the main screen.
    private static func screen(for window: WindowInfo?) -> NSScreen? {
        guard let window else { return NSScreen.main }
        let frame = window.frame
        let best = NSScreen.screens.max { a, b in
            intersectionArea(a.frame, frame) < intersectionArea(b.frame, frame)
        }
        if let best, intersectionArea(best.frame, frame) > 0 {
            return best
        }
        return NSScreen.main
    }

    private static func intersectionArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let r = a.intersection(b)
        return r.isNull ? 0 : r.width * r.height
    }

    /// Top-centre of the target window, just below its title bar, clamped
    /// into the screen's visible frame. With no window, centred on the
    /// main screen.
    private static func origin(for window: WindowInfo?, size: CGSize,
                               screen: NSScreen?) -> NSPoint {
        let visible = screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)

        let desired: NSPoint
        if let window {
            // AppKit coordinates: y grows upward, so "below the title bar"
            // is window.maxY minus title-bar height minus flyout height.
            let titleBarHeight: CGFloat = 32
            let gap: CGFloat = 6
            desired = NSPoint(
                x: window.frame.midX - size.width / 2,
                y: window.frame.maxY - titleBarHeight - gap - size.height
            )
        } else {
            desired = NSPoint(
                x: visible.midX - size.width / 2,
                y: visible.midY - size.height / 2
            )
        }

        let margin: CGFloat = 8
        let x = min(max(desired.x, visible.minX + margin),
                    max(visible.maxX - size.width - margin, visible.minX + margin))
        let y = min(max(desired.y, visible.minY + margin),
                    max(visible.maxY - size.height - margin, visible.minY + margin))
        return NSPoint(x: x, y: y)
    }

    // MARK: Event monitors (click-away + keyboard)

    private func installMonitors() {
        removeMonitors()

        // Clicks in other apps: dismiss if they land outside the panel.
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isVisible else { return }
                if let panel = self.panel,
                   !panel.frame.contains(NSEvent.mouseLocation) {
                    self.hide()
                }
            }
        }

        // Clicks in our own app but outside the panel (global monitors
        // don't see those).
        localClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            // Local monitors are always invoked on the main thread.
            MainActor.assumeIsolated {
                guard let self, self.isVisible else { return event }
                if let panel = self.panel, event.window !== panel {
                    self.hide()
                }
                return event
            }
        }

        // Keyboard: arrows move selection, Return snaps, Esc dismisses,
        // 1-6 select the first zone of that layout.
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.isVisible else { return event }
                return self.handleKey(event) ? nil : event
            }
        }

        // Losing key status (e.g. Cmd-Tab) also dismisses.
        if let panel {
            resignKeyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: panel,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isVisible else { return }
                    self.hide()
                }
            }
        }
    }

    private func removeMonitors() {
        for monitor in [globalClickMonitor, localClickMonitor, localKeyMonitor] {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
        globalClickMonitor = nil
        localClickMonitor = nil
        localKeyMonitor = nil
        if let resignKeyObserver {
            NotificationCenter.default.removeObserver(resignKeyObserver)
            self.resignKeyObserver = nil
        }
    }

    /// Returns true if the key was handled (and should be swallowed).
    private func handleKey(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 53: // Esc
            hide()
            return true
        case 36, 76: // Return / keypad Enter
            model.pickSelected()
            return true
        case 123: // Left
            model.moveSelection(.left)
            return true
        case 124: // Right
            model.moveSelection(.right)
            return true
        case 125: // Down
            model.moveSelection(.down)
            return true
        case 126: // Up
            model.moveSelection(.up)
            return true
        default:
            break
        }

        if let chars = event.charactersIgnoringModifiers,
           chars.count == 1,
           let digit = Int(chars),
           (1...6).contains(digit) {
            model.selectLayout(digit - 1)
            return true
        }
        return false
    }
}
