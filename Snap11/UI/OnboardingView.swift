import AppKit
import Combine
import ServiceManagement
import SwiftUI

/// First-run setup window.
///
/// Snap11 is useless without Accessibility permission (it cannot see or
/// move other apps' windows), so onboarding centres on granting it, with
/// Screen Recording presented as optional (window thumbnails only).
/// Permission state is polled once a second — TCC has no change
/// notification — so the checkmarks flip live while the user toggles
/// Snap11 on in System Settings. The poll only runs while this view
/// is on screen: `AppDelegate` releases the onboarding window when
/// it closes, tearing this view (and its timer subscription) down,
/// and `isVisible` guards the ticks in between.
///
/// `onDone` is supplied by `AppDelegate`, which closes the window and
/// (re)starts the controllers. It defaults to a no-op so the view can be
/// previewed / embedded without a host.
struct OnboardingView: View {

    var onDone: () -> Void = {}

    @State private var accessibilityGranted = AccessibilityPermission.isTrusted
    @State private var screenRecordingGranted =
        ThumbnailProvider.shared.hasScreenRecordingPermission
    @State private var launchAtLogin = false
    @State private var loginItemNeedsApproval = false
    @State private var loginItemError: String?
    @State private var isVisible = false

    // Tolerance lets the system coalesce this wakeup with others.
    private let pollTimer = Timer.publish(
        every: 1, tolerance: 0.25, on: .main, in: .common
    )
    .autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            header

            permissionRow(
                symbol: "hand.raised.fill",
                title: "Accessibility — required",
                detail: "Lets Snap11 see, move, and resize other apps' "
                    + "windows. Without it, snapping cannot work at all.",
                granted: accessibilityGranted
            ) {
                HStack(spacing: 8) {
                    Button("Open System Settings") {
                        AccessibilityPermission.openSystemSettings()
                    }
                    .buttonStyle(.borderedProminent)

                    Button("Request Permission") {
                        AccessibilityPermission.requestPrompt()
                    }
                }
            }

            permissionRow(
                symbol: "rectangle.on.rectangle",
                title: "Screen Recording — optional",
                detail: "Only used to show live window thumbnails in Snap "
                    + "Assist and the Option+Tab switcher. Snap11 works "
                    + "without it; thumbnails fall back to app icons.",
                granted: screenRecordingGranted
            ) {
                Button("Request Permission") {
                    ThumbnailProvider.shared.requestScreenRecordingPermission()
                }
            }

            launchAtLoginRow

            Text("Tip: if you use macOS's built-in window tiling "
                 + "(System Settings → Desktop & Dock → Windows) or Stage "
                 + "Manager, consider turning them off — they fight Snap11 "
                 + "for the same drags and window positions.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)

            HStack {
                if !accessibilityGranted {
                    Button("Skip for Now") { onDone() }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { onDone() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!accessibilityGranted)
            }
        }
        .padding(28)
        .frame(width: 540, height: 700)
        .onReceive(pollTimer) { _ in
            guard isVisible else { return }
            refreshStatus()
        }
        .onAppear {
            isVisible = true
            refreshStatus()
        }
        .onDisappear { isVisible = false }
    }

    // MARK: - Pieces

    /// Launch-at-login choice, same registration Settings → General
    /// uses (`SMAppService.mainApp`), applied immediately when
    /// flipped so the state shown here is always the real state.
    /// A window-snapping utility is only useful if it's already
    /// running, so setup is the right place to offer it (reported Dec 19, 2026) rather than burying it in Settings.
    private var launchAtLoginRow: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "power")
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 32)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                Toggle("Launch Snap11 at login", isOn: launchAtLoginBinding)
                    .font(.headline)
                Text("Recommended — snapping only works while Snap11 "
                     + "is running in your menu bar. You can change "
                     + "this anytime in Settings → General.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if loginItemNeedsApproval {
                    HStack(spacing: 8) {
                        Text("Waiting for approval in System Settings "
                             + "→ General → Login Items.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Button("Open Login Items") {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                    }
                }
                if let loginItemError {
                    Text(loginItemError)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color(nsColor: .separatorColor))
        )
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { launchAtLogin },
            set: { newValue in
                do {
                    if newValue {
                        try SMAppService.mainApp.register()
                    } else {
                        try SMAppService.mainApp.unregister()
                    }
                    loginItemError = nil
                } catch {
                    loginItemError = "Could not \(newValue ? "enable" : "disable") "
                        + "launch at login: \(error.localizedDescription)"
                }
                // register() can land in "requires approval" rather
                // than "enabled"; always show the real status.
                syncLoginItemState()
            }
        )
    }

    private func syncLoginItemState() {
        let enabled: Bool
        let needsApproval: Bool
        switch SMAppService.mainApp.status {
        case .enabled:
            enabled = true
            needsApproval = false
        case .requiresApproval:
            enabled = true
            needsApproval = true
        default:
            enabled = false
            needsApproval = false
        }
        if enabled != launchAtLogin {
            launchAtLogin = enabled
        }
        if needsApproval != loginItemNeedsApproval {
            loginItemNeedsApproval = needsApproval
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: "rectangle.split.2x1")
                .font(.system(size: 44))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text("Welcome to Snap11")
                .font(.largeTitle.bold())
            Text("Windows 11-style window snapping for your Mac: drag "
                 + "windows to edges and corners, hover the green button "
                 + "for Snap Layouts, and resize snapped windows by their "
                 + "shared edge. Snap11 lives in your menu bar.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func permissionRow<Actions: View>(
        symbol: String,
        title: String,
        detail: String,
        granted: Bool,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 32)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.headline)
                    if granted {
                        Label("Granted", systemImage: "checkmark.circle.fill")
                            .font(.callout)
                            .foregroundStyle(.green)
                    } else {
                        Label("Not granted", systemImage: "xmark.circle")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !granted {
                    actions()
                        .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color(nsColor: .separatorColor))
        )
    }

    private func refreshStatus() {
        // Assign only on change: writing @State every second would
        // invalidate and re-render the whole view every tick even
        // though nothing changed.
        let accessibility = AccessibilityPermission.isTrusted
        if accessibility != accessibilityGranted {
            accessibilityGranted = accessibility
        }
        let screenRecording =
            ThumbnailProvider.shared.hasScreenRecordingPermission
        if screenRecording != screenRecordingGranted {
            screenRecordingGranted = screenRecording
        }
        // Login-item approval happens in System Settings too; the
        // same 1s poll keeps the toggle honest while setup is open.
        syncLoginItemState()
    }
}
