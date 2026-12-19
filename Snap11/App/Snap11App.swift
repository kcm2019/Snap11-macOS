import SwiftUI

/// Snap11 entry point.
///
/// Snap11 is a menu-bar (LSUIElement) accessory app: there is deliberately
/// no `WindowGroup`, because a WindowGroup would open a window on launch.
/// The only SwiftUI scene is `Settings`, present because an `App` needs a
/// scene; the actual Settings window is owned by `AppDelegate` and opened
/// from the menu bar via the `Snap11ShowSettings` notification, because
/// the scene's `showSettingsWindow:` responder action never reaches
/// anyone from an accessory app with no key window (reported Dec 19, 2026).
/// Everything else — the status item, the onboarding window, and the
/// background controllers — is also owned by `AppDelegate`.
@main
struct Snap11App: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            SettingsView()
        }
    }
}
