import Combine
import Foundation

/// User-facing Snap11 settings, persisted to `UserDefaults`.
///
/// Every property writes through to `UserDefaults` in its `didSet`
/// (skipped when the value did not actually change). Reads are plain
/// stored-property accesses — no `UserDefaults` hit per get — so hot
/// paths (drag events reading `gapPixels`, window enumeration calling
/// `isExcluded`) stay cheap. Values are loaded in `init`; note that
/// `didSet` does not fire for assignments made during initialization,
/// which is exactly what we want here (loading must not re-persist).
@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    /// Gap, in points, left between adjacent snapped windows and at
    /// screen edges (see SnapGeometry for the exact rule: both the
    /// inter-window separation and the screen-edge margin equal
    /// `gapPixels`). `0` means flush tiling.
    @Published var gapPixels: Double = 8 {
        didSet { if gapPixels != oldValue { defaults.set(gapPixels, forKey: Keys.gapPixels) } }
    }

    /// Dragging a window to a screen edge/corner snaps it (with ghost
    /// preview).
    @Published var dragSnapEnabled: Bool = true {
        didSet { if dragSnapEnabled != oldValue { defaults.set(dragSnapEnabled, forKey: Keys.dragSnapEnabled) } }
    }

    /// Aero Shake: shaking a window by its title bar minimizes every
    /// other window; shaking again restores them.
    @Published var shakeEnabled: Bool = true {
        didSet { if shakeEnabled != oldValue { defaults.set(shakeEnabled, forKey: Keys.shakeEnabled) } }
    }

    /// After a snap, offer the remaining zones with thumbnails of other
    /// windows to fill them (Snap Assist).
    @Published var snapAssistEnabled: Bool = true {
        didSet { if snapAssistEnabled != oldValue { defaults.set(snapAssistEnabled, forKey: Keys.snapAssistEnabled) } }
    }

    /// Hovering (dwelling) over a window's green traffic-light button, or
    /// using the layouts hotkey, shows the Snap Layouts flyout.
    @Published var snapLayoutsHoverEnabled: Bool = true {
        didSet { if snapLayoutsHoverEnabled != oldValue { defaults.set(snapLayoutsHoverEnabled, forKey: Keys.snapLayoutsHoverEnabled) } }
    }

    /// Option+Tab window switcher (Cmd+Tab itself cannot be replaced).
    @Published var altTabEnabled: Bool = true {
        didSet { if altTabEnabled != oldValue { defaults.set(altTabEnabled, forKey: Keys.altTabEnabled) } }
    }

    /// Dragging the shared edge between two snapped windows resizes both.
    @Published var sharedEdgeEnabled: Bool = true {
        didSet { if sharedEdgeEnabled != oldValue { defaults.set(sharedEdgeEnabled, forKey: Keys.sharedEdgeEnabled) } }
    }

    /// Bundle identifiers of apps Snap11 must never move, resize, or
    /// offer in Snap Assist / the switcher.
    @Published var excludedBundleIDs: [String] = [] {
        didSet {
            // Keep the lookup set in sync even for a same-value
            // assignment (cheap, and cannot drift), but skip the
            // redundant defaults write.
            excludedBundleIDSet = Set(excludedBundleIDs)
            if excludedBundleIDs != oldValue {
                defaults.set(excludedBundleIDs, forKey: Keys.excludedBundleIDs)
            }
        }
    }

    /// `excludedBundleIDs` as a set for `isExcluded(bundleID:)`,
    /// which is called per app on every window enumeration: O(1)
    /// hash lookup instead of an O(n) array scan with string
    /// compares. Rebuilt in `excludedBundleIDs`' `didSet` and once
    /// in `init` (where `didSet` does not fire).
    private var excludedBundleIDSet: Set<String> = []

    /// User overrides for the built-in hotkeys, keyed by action name
    /// (e.g. `"snapLeft"`). Actions without an entry use their default
    /// binding. Persisted as JSON because `UserDefaults` has no native
    /// dictionary-of-structs representation.
    @Published var hotkeyOverrides: [String: HotkeyBinding] = [:] {
        didSet {
            guard hotkeyOverrides != oldValue else { return }
            if let data = try? JSONEncoder().encode(hotkeyOverrides) {
                defaults.set(data, forKey: Keys.hotkeyOverrides)
            }
        }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        // Load persisted values. `object(forKey:)` (rather than
        // `bool(forKey:)` / `double(forKey:)`) distinguishes "never set"
        // from an explicitly stored `false` / `0`, so first launch keeps
        // the defaults declared above. These assignments do not trigger
        // `didSet`, so loading never writes back.
        if let value = defaults.object(forKey: Keys.gapPixels) as? Double {
            gapPixels = value
        }
        if let value = defaults.object(forKey: Keys.dragSnapEnabled) as? Bool {
            dragSnapEnabled = value
        }
        if let value = defaults.object(forKey: Keys.shakeEnabled) as? Bool {
            shakeEnabled = value
        }
        if let value = defaults.object(forKey: Keys.snapAssistEnabled) as? Bool {
            snapAssistEnabled = value
        }
        if let value = defaults.object(forKey: Keys.snapLayoutsHoverEnabled) as? Bool {
            snapLayoutsHoverEnabled = value
        }
        if let value = defaults.object(forKey: Keys.altTabEnabled) as? Bool {
            altTabEnabled = value
        }
        if let value = defaults.object(forKey: Keys.sharedEdgeEnabled) as? Bool {
            sharedEdgeEnabled = value
        }
        if let value = defaults.stringArray(forKey: Keys.excludedBundleIDs) {
            excludedBundleIDs = value
        }
        if let data = defaults.data(forKey: Keys.hotkeyOverrides),
           let value = try? JSONDecoder().decode([String: HotkeyBinding].self, from: data) {
            hotkeyOverrides = value
        }

        // `didSet` does not fire during init, so build the lookup
        // set for the just-loaded exclusions explicitly.
        excludedBundleIDSet = Set(excludedBundleIDs)
    }

    /// Whether Snap11 must leave windows of the given app alone.
    /// A `nil` bundle ID (unknown app) is never excluded.
    func isExcluded(bundleID: String?) -> Bool {
        guard let bundleID, !excludedBundleIDSet.isEmpty else { return false }
        return excludedBundleIDSet.contains(bundleID)
    }

    private enum Keys {
        static let gapPixels = "gapPixels"
        static let dragSnapEnabled = "dragSnapEnabled"
        static let shakeEnabled = "shakeEnabled"
        static let snapAssistEnabled = "snapAssistEnabled"
        static let snapLayoutsHoverEnabled = "snapLayoutsHoverEnabled"
        static let altTabEnabled = "altTabEnabled"
        static let sharedEdgeEnabled = "sharedEdgeEnabled"
        static let excludedBundleIDs = "excludedBundleIDs"
        static let hotkeyOverrides = "hotkeyOverrides"
    }
}
