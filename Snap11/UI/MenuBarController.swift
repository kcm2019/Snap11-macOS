import AppKit

/// Owns Snap11's menu bar status item and its menu.
///
/// The menu is rebuilt every time it is about to open (`menuNeedsUpdate`),
/// so the Snap Groups submenu and the permission status line are always
/// current without needing to observe `SnapManager` / TCC state.
/// Rebuilding is pure item allocation from cached state — nothing here
/// observes settings or snap notifications, so a closed menu costs
/// zero CPU, and opening it never waits on an Accessibility walk:
/// stale-state pruning (which enumerates every window via AX) is
/// deferred to after the menu closes, throttled, so the next open
/// lists fresh groups without this open paying for the walk.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {

    static let shared = MenuBarController()

    private var statusItem: NSStatusItem?
    private let menu = NSMenu()

    /// When stale-state pruning last ran (or was scheduled), for
    /// throttling the post-close prune.
    private var lastPruneDate: Date?

    private override init() {
        super.init()
        menu.delegate = self
        // We manage enabled state ourselves (disabled status lines etc.).
        menu.autoenablesItems = false
    }

    // MARK: - Lifecycle

    func start() {
        guard statusItem == nil else { return }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            let image = NSImage(
                systemSymbolName: "rectangle.split.2x1",
                accessibilityDescription: "Snap11"
            )
            image?.isTemplate = true
            button.image = image
            button.toolTip = "Snap11"
        }
        item.menu = menu
        statusItem = item
        rebuildMenu()
    }

    func stop() {
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
        }
        statusItem = nil
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        // List groups from cached SnapManager state. Pruning stale
        // groups first would mean a full AX enumeration of every
        // app's windows (`pruneStaleState` -> `allWindows()`) on
        // the menu-open path — the one place latency is directly
        // felt. It runs after close instead (see `menuDidClose`);
        // a group whose window just died may be listed once more,
        // and raising it skips the dead members.
        rebuildMenu()
    }

    func menuDidClose(_ menu: NSMenu) {
        // Prune off the menu-open path, at most once per 30s, so
        // repeatedly opening the menu does not trigger repeated
        // full AX walks. Async so the close animation / click
        // handling finishes first.
        let now = Date()
        if let lastPruneDate, now.timeIntervalSince(lastPruneDate) < 30 {
            return
        }
        lastPruneDate = now
        Task { @MainActor in
            SnapManager.shared.pruneStaleState()
        }
    }

    // MARK: - Menu construction

    private func rebuildMenu() {
        menu.removeAllItems()

        menu.addItem(actionItem(
            title: "Snap Layouts…",
            action: #selector(showSnapLayouts)
        ))
        // Stretch module (PowerToys FancyZones, beyond stock Win11).
        menu.addItem(actionItem(
            title: "Custom Zones…",
            action: #selector(showZonePicker)
        ))
        menu.addItem(actionItem(
            title: "Zone Editor…",
            action: #selector(showZoneEditor)
        ))
        menu.addItem(.separator())

        menu.addItem(actionItem(
            title: "Show Desktop",
            action: #selector(showDesktop)
        ))
        menu.addItem(actionItem(
            title: "Minimize All",
            action: #selector(minimizeAll)
        ))
        menu.addItem(actionItem(
            title: "Restore All",
            action: #selector(restoreAll)
        ))
        menu.addItem(.separator())

        // Snap Groups submenu, rebuilt from live SnapManager state.
        let groupsItem = NSMenuItem(title: "Snap Groups", action: nil, keyEquivalent: "")
        let groupsMenu = NSMenu(title: "Snap Groups")
        groupsMenu.autoenablesItems = false
        let groups = SnapManager.shared.groups
        if groups.isEmpty {
            let empty = NSMenuItem(title: "No groups yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            groupsMenu.addItem(empty)
        } else {
            for (index, group) in groups.enumerated() {
                let item = NSMenuItem(
                    title: Self.title(for: group),
                    action: #selector(raiseGroup(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                // Index into the snapshot taken when the menu opened;
                // re-validated against live state in the action.
                item.representedObject = index
                groupsMenu.addItem(item)
            }
        }
        groupsItem.submenu = groupsMenu
        menu.addItem(groupsItem)
        menu.addItem(.separator())

        // Permission status (informational, disabled).
        let axGranted = AccessibilityPermission.isTrusted
        let srGranted = ThumbnailProvider.shared.hasScreenRecordingPermission
        let status = NSMenuItem(
            title: "Accessibility: \(axGranted ? "Granted" : "Not Granted")"
                + "  •  Screen Recording: \(srGranted ? "Granted" : "Not Granted")",
            action: nil,
            keyEquivalent: ""
        )
        status.isEnabled = false
        menu.addItem(status)

        if !axGranted {
            menu.addItem(actionItem(
                title: "Grant Accessibility Permission…",
                action: #selector(openAccessibilitySettings)
            ))
        }

        // Reopens onboarding (AppDelegate owns that window; it
        // observes this notification). Name is a string literal in
        // both files to avoid touching the shared contracts.
        menu.addItem(actionItem(
            title: "Setup Assistant…",
            action: #selector(showSetupAssistant)
        ))
        menu.addItem(actionItem(
            title: "Settings…",
            action: #selector(openSettings),
            keyEquivalent: ","
        ))
        menu.addItem(.separator())
        menu.addItem(actionItem(
            title: "Quit Snap11",
            action: #selector(quit),
            keyEquivalent: "q"
        ))
    }

    private func actionItem(title: String, action: Selector,
                            keyEquivalent: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = self
        return item
    }

    private static func title(for group: SnapGroup) -> String {
        let titles = group.memberTitles.filter { !$0.isEmpty }
        guard !titles.isEmpty else { return group.layoutName }
        return "\(group.layoutName) — \(titles.joined(separator: ", "))"
    }

    // MARK: - Actions

    @objc private func showSnapLayouts() {
        // nil target = the currently focused window (see
        // SnapLayoutsFlyoutController.show(for:)).
        SnapLayoutsFlyoutController.shared.show(for: nil)
    }

    @objc private func showZonePicker() {
        FancyZonesController.shared.showZonePicker(for: nil)
    }

    @objc private func showZoneEditor() {
        FancyZonesController.shared.showEditor()
    }

    @objc private func showDesktop() {
        SnapManager.shared.showDesktopToggle()
    }

    @objc private func minimizeAll() {
        SnapManager.shared.minimizeAll()
    }

    @objc private func restoreAll() {
        SnapManager.shared.restoreAllMinimized()
    }

    @objc private func raiseGroup(_ sender: NSMenuItem) {
        guard let index = sender.representedObject as? Int,
              SnapManager.shared.groups.indices.contains(index) else { return }
        SnapManager.shared.raiseGroup(SnapManager.shared.groups[index])
    }

    @objc private func showSetupAssistant() {
        NotificationCenter.default.post(
            name: Notification.Name(rawValue: "Snap11ShowOnboarding"),
            object: nil
        )
    }

    @objc private func openAccessibilitySettings() {
        AccessibilityPermission.openSystemSettings()
    }

    @objc private func openSettings() {
        // AppDelegate owns the Settings window (same pattern as
        // Setup Assistant above). The previous implementation sent
        // SwiftUI's `showSettingsWindow:` up the responder chain,
        // but Snap11 is an accessory app with no app menu and
        // usually no key window — nobody is in the chain to receive
        // it, so Settings silently never opened (reported Dec 19, 2026).
        NotificationCenter.default.post(
            name: Notification.Name(rawValue: "Snap11ShowSettings"),
            object: nil
        )
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
