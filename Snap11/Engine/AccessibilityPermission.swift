import AppKit
import ApplicationServices

/// Thin wrapper around the Accessibility (TCC) trust check.
///
/// Snap11 cannot enumerate or move other apps' windows without this
/// permission; every AX call simply fails with `.apiDisabled` /
/// `.notImplemented`-style errors until it is granted.
enum AccessibilityPermission {

    /// Whether this process is currently trusted for Accessibility.
    /// Cheap, side-effect free; safe to poll (e.g. on a timer while
    /// showing onboarding, since there is no change notification).
    static var isTrusted: Bool {
        AXIsProcessTrusted()
    }

    /// Check trust and, if not trusted, ask macOS to show the system
    /// prompt that deep-links the user to Privacy & Security >
    /// Accessibility. The prompt is shown at most once per app
    /// identity by the system; after that this is a silent check,
    /// so pair it with `openSystemSettings()` for repeat attempts.
    static func requestPrompt() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    /// Open System Settings directly on the Accessibility pane so the
    /// user can toggle Snap11 on (works even after the one-shot
    /// system prompt has been spent).
    static func openSystemSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}
