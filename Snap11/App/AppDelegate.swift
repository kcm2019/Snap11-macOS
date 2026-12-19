import AppKit
import Combine
import SwiftUI

/// Application lifecycle owner for Snap11.
///
/// Responsibilities:
/// - Run as an accessory (menu-bar only) app.
/// - Start the menu bar item and the background controllers, honouring the
///   feature toggles in `AppSettings`, and start/stop them live when those
///   toggles change.
/// - Show the onboarding window on first launch if Accessibility permission
///   has not been granted yet (once only; afterwards it is reopened from
///   the menu bar's "Setup Assistant…" item, via the
///   `Snap11ShowOnboarding` notification).
/// - Re-check Accessibility permission whenever the app becomes active
///   (the user typically grants it in System Settings, then switches back)
///   and, while untrusted, poll it — granting in System Settings does
///   not necessarily activate Snap11. Polling is fast (2s) for the
///   first minute after launch / activation / onboarding, then backs
///   off to 10s so a never-granted install does not wake the CPU every
///   2s forever; it stops entirely once trusted. On a not-trusted ->
///   trusted transition the controllers are restarted so they can install
///   their event taps / AX observers with permission; if trust is lost,
///   polling resumes (detected on next activation).
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {

    private var cancellables: Set<AnyCancellable> = []
    private var onboardingWindow: NSWindow?
    /// Retained for the life of the process once created, so
    /// reopening Settings preserves the selected section and
    /// scroll position. Unlike onboarding it has no polling view,
    /// so retaining it costs nothing while closed.
    private var settingsWindow: NSWindow?

    /// Last known Accessibility trust state, used to detect the
    /// not-trusted -> trusted transition on activation / polling.
    private var wasAccessibilityTrusted = false

    /// One-shot Accessibility trust poll, rescheduled while untrusted;
    /// nil while trusted. See `updateAccessibilityPolling()`.
    private var accessibilityPollTimer: Timer?

    /// Polls since the last reset (launch / activation / onboarding).
    /// Drives the 2s -> 10s backoff in `updateAccessibilityPolling()`.
    private var accessibilityPollCount = 0

    /// Coalesces bursts of `AppSettings.objectWillChange` (e.g. the
    /// gap slider publishing continuously) into one reconcile per
    /// main-runloop turn. Only touched on the main thread: settings
    /// mutations are `@MainActor`, and the reset runs in a
    /// `DispatchQueue.main` block.
    private var reconcileScheduled = false

    /// Toggle values seen by the last `reconcileControllers()` run, so
    /// settings changes that touch no toggle (gap, exclusions, hotkey
    /// overrides) skip reconciling entirely.
    private struct ToggleSnapshot: Equatable {
        var dragSnap: Bool
        var shake: Bool
        var snapLayoutsHover: Bool
        var sharedEdge: Bool
        var altTab: Bool
    }
    private var lastToggleSnapshot: ToggleSnapshot?

    /// UserDefaults flag: onboarding has been shown at least once, so
    /// it no longer auto-shows on launch.
    private static let onboardingShownKey = "snap11.onboardingShown"

    /// Which toggle-driven controllers we believe are currently running,
    /// so reconciling settings only issues real start/stop transitions
    /// (controllers are not required to make start/stop idempotent).
    private var running: Set<String> = []
    private var hotkeyManagerStarted = false
    private var lastAltTabEnabled: Bool?

    // MARK: - NSApplicationDelegate

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu-bar only: no Dock icon, no app menu. LSUIElement in
        // Info.plist already implies this, but set it explicitly so the
        // behaviour does not depend on plist plumbing.
        NSApp.setActivationPolicy(.accessory)

        MainActor.assumeIsolated {
            wasAccessibilityTrusted = AccessibilityPermission.isTrusted

            MenuBarController.shared.start()
            observeSettings()
            observeOnboardingRequests()
            observeSettingsRequests()
            reconcileControllers()

            // Auto-show onboarding only when untrusted AND it has
            // never been shown; after that, the menu bar's
            // "Setup Assistant…" item reopens it on demand.
            if !AccessibilityPermission.isTrusted,
               !UserDefaults.standard.bool(forKey: Self.onboardingShownKey) {
                showOnboarding()
            }
            updateAccessibilityPolling()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        MainActor.assumeIsolated {
            let trusted = AccessibilityPermission.isTrusted
            if trusted && !wasAccessibilityTrusted {
                // Permission was just granted (presumably in System
                // Settings). Restart the controllers so anything that
                // failed to install without AX trust gets another chance.
                reconcileControllers(forceRestart: true)
            }
            wasAccessibilityTrusted = trusted
            // Stops polling if now trusted; (re)starts it if trust
            // was lost while we were in the background. Activation is
            // also a sign the user may be about to grant permission,
            // so reset the backoff to the fast interval.
            accessibilityPollCount = 0
            updateAccessibilityPolling(reschedule: true)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Closing Settings / onboarding must never quit the menu-bar app.
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            accessibilityPollTimer?.invalidate()
            accessibilityPollTimer = nil
            NotificationCenter.default.removeObserver(
                self,
                name: Notification.Name(rawValue: "Snap11ShowOnboarding"),
                object: nil
            )
            NotificationCenter.default.removeObserver(
                self,
                name: Notification.Name(rawValue: "Snap11ShowSettings"),
                object: nil
            )
            DragSnapController.shared.stop()
            HoverTriggerController.shared.stop()
            SharedEdgeResizeController.shared.stop()
            HotkeyManager.shared.stop()
            MenuBarController.shared.stop()
            running.removeAll()
            hotkeyManagerStarted = false
        }
    }

    // MARK: - Accessibility trust polling

    /// Keeps a poll running exactly while Accessibility is
    /// untrusted, and stops it permanently once trusted (until a
    /// later activation finds trust lost again). Granting permission
    /// in System Settings does not activate Snap11, so
    /// `applicationDidBecomeActive` alone would miss it until the
    /// user happens to switch back.
    ///
    /// Interval: 2s for the first 30 polls (~1 minute, covering the
    /// onboarding grant flow, where prompt detection matters), then
    /// 10s. A user who never grants permission therefore costs one
    /// wakeup per 10s instead of one per 2s, and the common grant
    /// path (switch back to Snap11) is still caught instantly by
    /// `applicationDidBecomeActive`. `reschedule` drops any pending
    /// slow poll so a backoff reset takes effect immediately.
    @MainActor
    private func updateAccessibilityPolling(reschedule: Bool = false) {
        if AccessibilityPermission.isTrusted {
            accessibilityPollTimer?.invalidate()
            accessibilityPollTimer = nil
            accessibilityPollCount = 0
            return
        }
        if reschedule {
            accessibilityPollTimer?.invalidate()
            accessibilityPollTimer = nil
        }
        guard accessibilityPollTimer == nil else { return }
        let interval: TimeInterval = accessibilityPollCount < 30 ? 2 : 10
        let timer = Timer(
            timeInterval: interval,
            target: self,
            selector: #selector(accessibilityPollTimerFired(_:)),
            userInfo: nil,
            repeats: false
        )
        // Tolerance lets the system coalesce this wakeup with others
        // instead of waking the CPU for Snap11 alone.
        timer.tolerance = interval * 0.25
        // .common so polling continues during menu tracking etc.
        RunLoop.main.add(timer, forMode: .common)
        accessibilityPollTimer = timer
    }

    /// Timer fires on the main run loop (see above), hence
    /// `assumeIsolated`.
    @objc private func accessibilityPollTimerFired(_ timer: Timer) {
        MainActor.assumeIsolated {
            accessibilityPollTimer = nil
            accessibilityPollCount += 1
            let trusted = AccessibilityPermission.isTrusted
            if trusted && !wasAccessibilityTrusted {
                // Just granted: restart controllers so they can
                // install their event taps / AX observers.
                reconcileControllers(forceRestart: true)
            }
            wasAccessibilityTrusted = trusted
            updateAccessibilityPolling()
        }
    }

    // MARK: - Onboarding requests (menu bar)

    /// The menu bar's "Setup Assistant…" item posts this notification;
    /// AppDelegate owns the onboarding window. The name is a string
    /// literal in both files to avoid touching the shared contracts.
    @MainActor
    private func observeOnboardingRequests() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(showOnboardingRequested),
            name: Notification.Name(rawValue: "Snap11ShowOnboarding"),
            object: nil
        )
    }

    @objc private func showOnboardingRequested() {
        // Posted from a menu action (main thread) today, but hop
        // explicitly so any future poster is safe.
        Task { @MainActor [weak self] in
            self?.showOnboarding()
        }
    }

    // MARK: - Settings requests (menu bar)

    /// The menu bar's "Settings…" item posts this notification.
    /// AppDelegate owns the Settings window directly because the
    /// SwiftUI Settings scene's `showSettingsWindow:` responder
    /// action never reaches anyone from an accessory app with no
    /// key window — Settings silently failed to open (reported Dec 19, 2026). The SwiftUI scene remains in `Snap11App` only as
    /// the app's required scene; this window is the real one.
    @MainActor
    private func observeSettingsRequests() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(showSettingsRequested),
            name: Notification.Name(rawValue: "Snap11ShowSettings"),
            object: nil
        )
    }

    @objc private func showSettingsRequested() {
        Task { @MainActor [weak self] in
            self?.showSettings()
        }
    }

    @MainActor
    private func showSettings() {
        if let settingsWindow {
            NSApp.activate(ignoringOtherApps: true)
            settingsWindow.makeKeyAndOrderFront(nil)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Snap11 Settings"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 760, height: 520)
        // Remember position/size across opens and launches.
        window.setFrameAutosaveName("Snap11SettingsWindow")
        window.contentViewController =
            NSHostingController(rootView: SettingsView())
        if window.frame.origin == .zero {
            window.center()
        }
        settingsWindow = window

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: - Settings observation

    /// `AppSettings` is an `ObservableObject`; `objectWillChange` fires
    /// *before* the new value is stored, so hop to the next main-runloop
    /// turn before reading the toggles back.
    @MainActor
    private func observeSettings() {
        AppSettings.shared.objectWillChange
            .sink { [weak self] _ in
                // `objectWillChange` fires for every published
                // property, including the gap slider publishing
                // continuously while dragged. Coalesce a burst into
                // a single reconcile on the next runloop turn;
                // `reconcileControllers` itself early-exits when no
                // toggle actually changed.
                guard let self, !self.reconcileScheduled else { return }
                self.reconcileScheduled = true
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self.reconcileScheduled = false
                        self.reconcileControllers()
                    }
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Controller lifecycle

    /// Bring the running controllers in line with the current settings.
    ///
    /// Toggle mapping:
    /// - `dragSnapEnabled`           -> DragSnapController
    ///   (shake + snap assist are read from settings by that controller)
    /// - `snapLayoutsHoverEnabled`   -> HoverTriggerController
    /// - `sharedEdgeEnabled`         -> SharedEdgeResizeController
    /// - HotkeyManager always runs; `altTabEnabled` is applied by
    ///   reloading its bindings when it flips.
    @MainActor
    private func reconcileControllers(forceRestart: Bool = false) {
        let settings = AppSettings.shared

        let snapshot = ToggleSnapshot(
            dragSnap: settings.dragSnapEnabled,
            shake: settings.shakeEnabled,
            snapLayoutsHover: settings.snapLayoutsHoverEnabled,
            sharedEdge: settings.sharedEdgeEnabled,
            altTab: settings.altTabEnabled
        )
        // Most settings publishes (gap, exclusions, hotkeys) change
        // no toggle; don't walk the controller lifecycle for them.
        if !forceRestart, hotkeyManagerStarted,
           snapshot == lastToggleSnapshot {
            return
        }
        lastToggleSnapshot = snapshot

        if forceRestart {
            if running.contains("drag") { DragSnapController.shared.stop() }
            if running.contains("hover") { HoverTriggerController.shared.stop() }
            if running.contains("sharedEdge") { SharedEdgeResizeController.shared.stop() }
            if hotkeyManagerStarted { HotkeyManager.shared.stop() }
            running.removeAll()
            hotkeyManagerStarted = false
        }

        if !hotkeyManagerStarted {
            HotkeyManager.shared.start()
            hotkeyManagerStarted = true
            lastAltTabEnabled = settings.altTabEnabled
        } else if lastAltTabEnabled != settings.altTabEnabled {
            lastAltTabEnabled = settings.altTabEnabled
            HotkeyManager.shared.reloadBindings()
        }

        // DragSnapController hosts both drag-snap and Aero Shake and
        // reads each toggle itself, so it runs if either is enabled.
        apply("drag", desired: settings.dragSnapEnabled || settings.shakeEnabled,
              start: { DragSnapController.shared.start() },
              stop: { DragSnapController.shared.stop() })
        apply("hover", desired: settings.snapLayoutsHoverEnabled,
              start: { HoverTriggerController.shared.start() },
              stop: { HoverTriggerController.shared.stop() })
        apply("sharedEdge", desired: settings.sharedEdgeEnabled,
              start: { SharedEdgeResizeController.shared.start() },
              stop: { SharedEdgeResizeController.shared.stop() })
    }

    @MainActor
    private func apply(_ key: String, desired: Bool,
                       start: () -> Void, stop: () -> Void) {
        let isRunning = running.contains(key)
        if desired && !isRunning {
            start()
            running.insert(key)
        } else if !desired && isRunning {
            stop()
            running.remove(key)
        }
    }

    // MARK: - Onboarding window

    @MainActor
    private func showOnboarding() {
        UserDefaults.standard.set(true, forKey: Self.onboardingShownKey)
        // The user is looking at the permission flow again: poll at
        // the fast interval so a grant is picked up promptly.
        accessibilityPollCount = 0
        updateAccessibilityPolling(reschedule: true)
        if let onboardingWindow {
            onboardingWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let view = OnboardingView { [weak self] in
            // Invoked from a SwiftUI button action, i.e. on the main actor.
            MainActor.assumeIsolated {
                self?.finishOnboarding()
            }
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 700),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Welcome to Snap11"
        window.isReleasedWhenClosed = false
        // Release our reference when the window closes (red button
        // included) so the hosting controller and view are torn
        // down — otherwise the retained view's 1s permission poll
        // keeps firing for the life of the process. Reopening
        // builds a fresh window.
        window.delegate = self
        window.center()
        window.contentViewController = NSHostingController(rootView: view)
        onboardingWindow = window

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// Onboarding's Done / Skip action: close the window and (re)start the
    /// controllers, now hopefully with Accessibility permission granted.
    @MainActor
    private func finishOnboarding() {
        onboardingWindow?.close()
        onboardingWindow = nil
        wasAccessibilityTrusted = AccessibilityPermission.isTrusted
        reconcileControllers(forceRestart: true)
        // Keep polling (fast at first — the user may still go grant
        // permission) if onboarding finished untrusted; stop if
        // permission was granted along the way.
        accessibilityPollCount = 0
        updateAccessibilityPolling(reschedule: true)
    }

    // MARK: - NSWindowDelegate (onboarding window)

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        // Defer releasing until the close has completed, and only
        // release if this is still the current onboarding window
        // and it was not re-shown in the meantime.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.onboardingWindow === window,
                      !window.isVisible else { return }
                self.onboardingWindow = nil
            }
        }
    }
}
