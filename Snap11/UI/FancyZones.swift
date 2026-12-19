// FancyZones.swift — Snap11 stretch module
//
// FancyZones is a Microsoft PowerToys feature, NOT stock Windows 11.
// Stock Win11 offers fixed Snap Layouts; FancyZones lets the user draw
// arbitrary custom zones. This module is an optional extra on top of the
// core Win11 replication and is deliberately self-contained: it only
// touches the shared contracts (WindowInfo, SnapZone, SnapLayout,
// AppSettings, SnapManager, WindowEngine) and persists its own layouts.
//
// DROPPED for v1: a Windows 11 taskbar strip. Replacing / supplementing
// the Dock needs private APIs, fights the Dock for the same screen edge,
// and breaks with auto-hide, multiple displays, and full-screen Spaces.
// The menu-bar window groups already cover the "restore / switch to a
// window" use case a taskbar would serve, so no taskbar is implemented.

import AppKit
import Combine
import SwiftUI

// MARK: - Model

/// Normalized rectangle, AppKit convention: origin at the BOTTOM-left of
/// the screen's visible frame, y grows UP, all values in 0...1.
/// This matches `SnapZone.normalizedRect`, so no flip is needed when
/// handing zones to SnapManager. The flip to SwiftUI's y-down canvas
/// happens in exactly one place: `ZoneCanvasGeometry` below.
struct CodableRect: Codable, Equatable, Hashable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    init(_ rect: CGRect) {
        self.init(x: Double(rect.origin.x), y: Double(rect.origin.y),
                  width: Double(rect.width), height: Double(rect.height))
    }

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    /// Keep the rect on-canvas with a usable minimum size.
    func clamped(minSize: Double = 0.05) -> CodableRect {
        var r = self
        r.width = min(max(r.width, minSize), 1)
        r.height = min(max(r.height, minSize), 1)
        r.x = min(max(r.x, 0), 1 - r.width)
        r.y = min(max(r.y, 0), 1 - r.height)
        return r
    }
}

struct CustomZoneLayout: Identifiable, Codable, Equatable {
    var id: UUID
    var name: String
    var zones: [CodableRect]

    init(id: UUID = UUID(), name: String, zones: [CodableRect]) {
        self.id = id; self.name = name; self.zones = zones
    }

    /// Bridge to the shared contract type SnapManager consumes.
    func toSnapLayout() -> SnapLayout {
        SnapLayout(id: "fancyzones-\(id.uuidString)", name: name,
                   zones: zones.enumerated().map {
                       SnapZone(id: "zone-\($0.offset)", normalizedRect: $0.element.cgRect)
                   })
    }

    // PowerToys-style starter layouts (also the picker fallback when the
    // user has not saved anything yet).
    static var presets: [CustomZoneLayout] {
        [
            CustomZoneLayout(name: "Priority Grid", zones: [
                CodableRect(x: 0,    y: 0, width: 0.25, height: 1),
                CodableRect(x: 0.25, y: 0, width: 0.5,  height: 1),
                CodableRect(x: 0.75, y: 0, width: 0.25, height: 1),
            ]),
            CustomZoneLayout(name: "Columns", zones: [
                CodableRect(x: 0,       y: 0, width: 1.0 / 3, height: 1),
                CodableRect(x: 1.0 / 3, y: 0, width: 1.0 / 3, height: 1),
                CodableRect(x: 2.0 / 3, y: 0, width: 1.0 / 3, height: 1),
            ]),
            CustomZoneLayout(name: "Rows", zones: [
                CodableRect(x: 0, y: 2.0 / 3, width: 1, height: 1.0 / 3),
                CodableRect(x: 0, y: 1.0 / 3, width: 1, height: 1.0 / 3),
                CodableRect(x: 0, y: 0,       width: 1, height: 1.0 / 3),
            ]),
        ]
    }
}

// MARK: - Persistence (UserDefaults JSON, own key — no core settings touched)

enum FancyZonesStore {
    private static let key = "snap11.fancyZones.layouts.v1"

    static func load() -> [CustomZoneLayout] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let layouts = try? JSONDecoder().decode([CustomZoneLayout].self, from: data)
        else { return [] }
        return layouts
    }

    static func save(_ layouts: [CustomZoneLayout]) {
        guard let data = try? JSONEncoder().encode(layouts) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}

// MARK: - Coordinate conversion (the ONE place y-up <-> y-down flips)
//
// Stored zones: normalized, AppKit y-UP (origin bottom-left).
// SwiftUI canvas: points, y-DOWN (origin top-left).
// displayRect:  displayY = (1 - y - height) * canvasHeight
// normalized:   y = 1 - (displayY / canvasHeight) - height
// Drag translations are y-down; routing every edit through a display
// rect and back keeps the flip contained here instead of sprinkled
// through the gesture code.

enum ZoneCanvasGeometry {
    static func displayRect(for zone: CodableRect, in size: CGSize) -> CGRect {
        CGRect(x: zone.x * size.width,
               y: (1 - zone.y - zone.height) * size.height,
               width: zone.width * size.width,
               height: zone.height * size.height)
    }

    static func normalized(fromDisplay rect: CGRect, in size: CGSize) -> CodableRect {
        guard size.width > 0, size.height > 0 else { return CodableRect(rect) }
        let w = rect.width / size.width
        let h = rect.height / size.height
        return CodableRect(x: rect.origin.x / size.width,
                           y: 1 - (rect.origin.y / size.height) - h,
                           width: w, height: h).clamped()
    }
}

// MARK: - Controller

@MainActor
final class FancyZonesController {
    static let shared = FancyZonesController()

    private var editorWindow: NSWindow?
    private var pickerPanel: NSPanel?
    private var pickerTarget: WindowInfo?

    private init() {}

    func showEditor() {
        if let editorWindow {
            editorWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = "FancyZones Editor (PowerToys-style)"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 720, height: 480)
        window.contentViewController = NSHostingController(rootView: FancyZonesEditorView())
        window.center()
        editorWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Overlay panel of saved layouts; clicking a zone snaps the target
    /// window (or the focused window when `window` is nil) into it.
    func showZonePicker(for window: WindowInfo?) {
        pickerTarget = window ?? WindowEngine.shared.focusedWindow()
        pickerPanel?.close()

        // The picker (and the snap it commits) belongs on the target
        // window's screen, not unconditionally the main screen —
        // on a multi-display setup NSScreen.main would show the
        // picker on, and snap the window to, the wrong display.
        let screen = pickerTarget.flatMap {
            WindowEngine.shared.screen(for: $0.frame)
        } ?? NSScreen.main ?? NSScreen.screens.first
        let view = FancyZonesPickerView(
            target: pickerTarget,
            onPick: { [weak self] layout, zoneIndex in
                self?.snapTarget(toZoneAt: zoneIndex, in: layout, on: screen)
            },
            onClose: { [weak self] in self?.closePicker() })

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 460),
            styleMask: [.titled, .closable, .utilityWindow],
            backing: .buffered, defer: false)
        panel.title = "FancyZones — Pick a Zone (PowerToys-style)"
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.contentViewController = NSHostingController(rootView: view)
        if let screen {
            let f = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: f.midX - panel.frame.width / 2,
                                         y: f.midY - panel.frame.height / 2))
        } else {
            panel.center()
        }
        pickerPanel = panel
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func snapTarget(toZoneAt index: Int, in layout: CustomZoneLayout,
                            on screen: NSScreen?) {
        defer { closePicker() }
        guard let target = pickerTarget, let screen,
              layout.zones.indices.contains(index) else { return }
        let snapLayout = layout.toSnapLayout()
        SnapManager.shared.snap(target, to: snapLayout.zones[index],
                                in: snapLayout, on: screen)
    }

    private func closePicker() {
        pickerPanel?.close()
        pickerPanel = nil
        pickerTarget = nil
    }
}

// MARK: - Editor

@MainActor
final class FancyZonesEditorModel: ObservableObject {
    struct EditableZone: Identifiable, Equatable {
        let id = UUID()
        var rect: CodableRect
    }

    @Published var layoutName = "My Layout"
    @Published var zones: [EditableZone] = CustomZoneLayout.presets[0].zones
        .map { EditableZone(rect: $0) }
    @Published var selectedID: UUID?
    @Published var savedLayouts: [CustomZoneLayout] = FancyZonesStore.load()

    var selectedIndex: Int? { zones.firstIndex { $0.id == selectedID } }

    func addZone() {
        // New zone cascades slightly so repeated adds stay visible.
        let offset = Double(zones.count % 5) * 0.04
        let zone = EditableZone(rect: CodableRect(
            x: 0.3 + offset, y: 0.3 + offset, width: 0.4, height: 0.4).clamped())
        zones.append(zone)
        selectedID = zone.id
    }

    func deleteSelected() {
        guard let i = selectedIndex else { return }
        zones.remove(at: i)
        selectedID = zones.last?.id
    }

    /// Split H: side-by-side halves. Split V: stacked halves.
    func splitSelected(horizontal: Bool) {
        guard let i = selectedIndex else { return }
        let r = zones[i].rect
        let halves: [CodableRect] = horizontal
            ? [CodableRect(x: r.x, y: r.y, width: r.width / 2, height: r.height),
               CodableRect(x: r.x + r.width / 2, y: r.y, width: r.width / 2, height: r.height)]
            : [CodableRect(x: r.x, y: r.y + r.height / 2, width: r.width, height: r.height / 2),
               CodableRect(x: r.x, y: r.y, width: r.width, height: r.height / 2)]
        zones.replaceSubrange(i...i, with: halves.map { EditableZone(rect: $0.clamped()) })
        selectedID = zones[i].id
    }

    func load(_ layout: CustomZoneLayout) {
        layoutName = layout.name
        zones = layout.zones.map { EditableZone(rect: $0.clamped()) }
        selectedID = zones.first?.id
    }

    func save() {
        let name = layoutName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !zones.isEmpty else { return }
        let layout = CustomZoneLayout(name: name, zones: zones.map(\.rect))
        if let i = savedLayouts.firstIndex(where: { $0.name == name }) {
            savedLayouts[i] = CustomZoneLayout(id: savedLayouts[i].id,
                                               name: name, zones: layout.zones)
        } else {
            savedLayouts.append(layout)
        }
        FancyZonesStore.save(savedLayouts)
    }

    func deleteSaved(_ layout: CustomZoneLayout) {
        savedLayouts.removeAll { $0.id == layout.id }
        FancyZonesStore.save(savedLayouts)
    }
}

@MainActor
struct FancyZonesEditorView: View {
    @StateObject private var model = FancyZonesEditorModel()
    // Gesture anchors: the zone rect when the current drag began.
    @State private var dragStart: CodableRect?
    @State private var resizeStart: CodableRect?

    private var screenAspect: CGFloat {
        let f = (NSScreen.main ?? NSScreen.screens.first)?.frame
        guard let f, f.height > 0 else { return 16.0 / 9.0 }
        return f.width / f.height
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            HStack(alignment: .top, spacing: 16) {
                canvas
                sidebar.frame(width: 220)
            }
            Text("Drag a zone to move it; drag its bottom-right corner to resize. "
                 + "Gap between snapped windows follows Snap11's gap setting "
                 + "(\(Int(Double(AppSettings.shared.gapPixels))) px).")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(minWidth: 720, minHeight: 480)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("FancyZones Editor").font(.title2.bold())
            Text("PowerToys FancyZones-style custom zones — beyond stock Windows 11 Snap Layouts.")
                .font(.subheadline).foregroundStyle(.secondary)
            HStack {
                TextField("Layout name", text: $model.layoutName)
                    .textFieldStyle(.roundedBorder).frame(width: 240)
                Button("Save Layout") { model.save() }
                    .disabled(model.zones.isEmpty)
            }
            .padding(.top, 6)
        }
    }

    private var canvas: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(nsColor: .underPageBackgroundColor))
                ForEach(model.zones) { zone in
                    zoneView(zone, canvasSize: size)
                }
                if model.zones.isEmpty {
                    Text("No zones — add one or load a preset.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .aspectRatio(screenAspect, contentMode: .fit)
        .frame(maxWidth: .infinity, maxHeight: 460)
    }

    private func zoneView(_ zone: FancyZonesEditorModel.EditableZone,
                          canvasSize: CGSize) -> some View {
        let display = ZoneCanvasGeometry.displayRect(for: zone.rect, in: canvasSize)
        let selected = zone.id == model.selectedID
        return ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.accentColor.opacity(selected ? 0.45 : 0.25))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.accentColor, lineWidth: selected ? 2.5 : 1))
                .overlay(
                    Text("\(Int(zone.rect.width * 100))×\(Int(zone.rect.height * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.primary))
            // Resize handle (bottom-right in display space).
            Circle().fill(Color.accentColor)
                .frame(width: 14, height: 14)
                .offset(x: 5, y: 5)
                .highPriorityGesture(resizeGesture(zone: zone, canvasSize: canvasSize))
        }
        .frame(width: max(display.width, 24), height: max(display.height, 24))
        // Gestures before .position, same reason as the flyout tiles:
        // after .position the hit area is the whole canvas, not the zone.
        .contentShape(Rectangle())
        .gesture(moveGesture(zone: zone, canvasSize: canvasSize))
        .onTapGesture { model.selectedID = zone.id }
        .position(x: display.midX, y: display.midY)
    }

    private func moveGesture(zone: FancyZonesEditorModel.EditableZone,
                             canvasSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                model.selectedID = zone.id
                if dragStart == nil { dragStart = zone.rect }
                guard let start = dragStart,
                      let i = model.zones.firstIndex(where: { $0.id == zone.id })
                else { return }
                var display = ZoneCanvasGeometry.displayRect(for: start, in: canvasSize)
                display.origin.x += value.translation.width
                display.origin.y += value.translation.height
                model.zones[i].rect = ZoneCanvasGeometry.normalized(
                    fromDisplay: display, in: canvasSize)
            }
            .onEnded { _ in dragStart = nil }
    }

    private func resizeGesture(zone: FancyZonesEditorModel.EditableZone,
                               canvasSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                model.selectedID = zone.id
                if resizeStart == nil { resizeStart = zone.rect }
                guard let start = resizeStart,
                      let i = model.zones.firstIndex(where: { $0.id == zone.id })
                else { return }
                var display = ZoneCanvasGeometry.displayRect(for: start, in: canvasSize)
                // Display origin (top-left) stays fixed; size follows the
                // corner. The y-up conversion handles the rest.
                display.size.width += value.translation.width
                display.size.height += value.translation.height
                display.size.width = min(display.size.width,
                                         canvasSize.width - display.origin.x)
                display.size.height = min(display.size.height,
                                          canvasSize.height - display.origin.y)
                model.zones[i].rect = ZoneCanvasGeometry.normalized(
                    fromDisplay: display, in: canvasSize)
            }
            .onEnded { _ in resizeStart = nil }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 14) {
            section("Zone") {
                Button("Add Zone") { model.addZone() }
                Button("Split H (side by side)") { model.splitSelected(horizontal: true) }
                    .disabled(model.selectedIndex == nil)
                Button("Split V (stacked)") { model.splitSelected(horizontal: false) }
                    .disabled(model.selectedIndex == nil)
                Button("Delete Zone", role: .destructive) { model.deleteSelected() }
                    .disabled(model.selectedIndex == nil)
            }
            section("Presets") {
                ForEach(CustomZoneLayout.presets) { preset in
                    Button(preset.name) { model.load(preset) }
                }
            }
            section("Saved Layouts") {
                if model.savedLayouts.isEmpty {
                    Text("None saved yet.").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(model.savedLayouts) { layout in
                    HStack {
                        Button(layout.name) { model.load(layout) }
                            .lineLimit(1)
                        Spacer()
                        Button(role: .destructive) { model.deleteSaved(layout) } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("Delete \(layout.name)")
                    }
                }
            }
            Spacer()
        }
    }

    private func section<Content: View>(_ title: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            content()
        }
    }
}

// MARK: - Zone picker

@MainActor
struct FancyZonesPickerView: View {
    let target: WindowInfo?
    let onPick: (CustomZoneLayout, Int) -> Void
    let onClose: () -> Void

    @State private var layouts: [CustomZoneLayout] = {
        let saved = FancyZonesStore.load()
        return saved.isEmpty ? CustomZoneLayout.presets : saved
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("FancyZones — pick a zone").font(.headline)
            Text("PowerToys FancyZones-style custom zones (beyond stock Windows 11).")
                .font(.caption).foregroundStyle(.secondary)
            if let target {
                Text("Snapping: \(target.appName)"
                     + (target.title.isEmpty ? "" : " — \(target.title)"))
                    .font(.subheadline).lineLimit(1)
            } else {
                Text("No focused window found — focus a window, then reopen.")
                    .font(.subheadline).foregroundStyle(.orange)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(layouts) { layout in
                        layoutRow(layout)
                    }
                }
                .padding(.vertical, 4)
            }
            HStack {
                Spacer()
                Button("Cancel") { onClose() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 640, height: 460)
        .onExitCommand { onClose() }
    }

    private func layoutRow(_ layout: CustomZoneLayout) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(layout.name).font(.subheadline.bold())
            GeometryReader { geo in
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(nsColor: .underPageBackgroundColor))
                    ForEach(Array(layout.zones.enumerated()), id: \.offset) { index, zone in
                        let display = ZoneCanvasGeometry.displayRect(for: zone, in: geo.size)
                        Button {
                            onPick(layout, index)
                        } label: {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.accentColor.opacity(0.3))
                                .overlay(RoundedRectangle(cornerRadius: 4)
                                    .stroke(Color.accentColor, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .disabled(target == nil)
                        .frame(width: max(display.width - 4, 16),
                               height: max(display.height - 4, 16))
                        .position(x: display.midX, y: display.midY)
                        .help("Snap into this zone")
                    }
                }
            }
            .frame(height: 110)
        }
    }
}
