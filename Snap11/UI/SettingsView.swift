import AppKit
import Combine
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

/// Snap11's Settings window.
///
/// A native sidebar layout (in the spirit of Windows 11 Settings, but
/// built from standard macOS controls): General, Snapping, Keyboard,
/// Apps, Permissions, About. All state lives in `AppSettings.shared`;
/// feature toggles take effect immediately because `AppDelegate` observes
/// the same object and starts/stops controllers to match.
struct SettingsView: View {

    private enum Section: String, CaseIterable, Identifiable {
        case general = "General"
        case snapping = "Snapping"
        case keyboard = "Keyboard"
        case apps = "Apps"
        case permissions = "Permissions"
        case about = "About"

        var id: String { rawValue }

        var symbol: String {
            switch self {
            case .general: return "gearshape"
            case .snapping: return "rectangle.split.2x1"
            case .keyboard: return "keyboard"
            case .apps: return "app.badge"
            case .permissions: return "hand.raised"
            case .about: return "info.circle"
            }
        }
    }

    @State private var selection: Section? = .general

    var body: some View {
        NavigationSplitView {
            List(Section.allCases, selection: $selection) { section in
                Label(section.rawValue, systemImage: section.symbol)
                    .tag(section)
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 230)
        } detail: {
            switch selection ?? .general {
            case .general: GeneralSettingsView()
            case .snapping: SnappingSettingsView()
            case .keyboard: KeyboardSettingsView()
            case .apps: AppsSettingsView()
            case .permissions: PermissionsSettingsView()
            case .about: AboutSettingsView()
            }
        }
        .frame(minWidth: 760, minHeight: 520)
    }
}

// MARK: - Shared row helpers

/// A toggle with a title and an explanatory subtitle, Win11-Settings style.
private struct FeatureToggle: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - General

private struct GeneralSettingsView: View {
    @ObservedObject private var settings = AppSettings.shared

    @State private var launchAtLogin = false
    @State private var loginItemNeedsApproval = false
    @State private var loginItemError: String?

    var body: some View {
        Form {
            SwiftUI.Section("Startup") {
                Toggle("Launch Snap11 at login", isOn: launchAtLoginBinding)
                if loginItemNeedsApproval {
                    HStack {
                        Text("Snap11 is waiting for approval in "
                             + "System Settings → General → Login Items.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Login Items") {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                    }
                }
                if let loginItemError {
                    Text(loginItemError)
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }

            SwiftUI.Section("Layout") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Gap between snapped windows")
                        Spacer()
                        Text("\(Int(settings.gapPixels.rounded())) px")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $settings.gapPixels, in: 0...32, step: 1) {
                        Text("Gap between snapped windows")
                    } minimumValueLabel: {
                        Text("0")
                    } maximumValueLabel: {
                        Text("32")
                    }
                    Text("Space left between neighbouring snapped windows, "
                         + "and the same margin at screen edges. "
                         + "0 is flush tiling.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("General")
        .onAppear { syncLoginItemState() }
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
                // Always re-read the real status: register() can succeed
                // into a "requires approval" state rather than "enabled".
                syncLoginItemState()
            }
        )
    }

    private func syncLoginItemState() {
        switch SMAppService.mainApp.status {
        case .enabled:
            launchAtLogin = true
            loginItemNeedsApproval = false
        case .requiresApproval:
            launchAtLogin = true
            loginItemNeedsApproval = true
        default:
            launchAtLogin = false
            loginItemNeedsApproval = false
        }
    }
}

// MARK: - Snapping

private struct SnappingSettingsView: View {
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        Form {
            SwiftUI.Section("Drag snapping") {
                FeatureToggle(
                    title: "Drag windows to snap",
                    detail: "Drag a window to a screen edge or corner and "
                        + "release to snap it, with a live preview.",
                    isOn: $settings.dragSnapEnabled
                )
                FeatureToggle(
                    title: "Snap Assist",
                    detail: "After snapping, offer the remaining zones with "
                        + "thumbnails of your other windows to fill them.",
                    isOn: $settings.snapAssistEnabled
                )
                FeatureToggle(
                    title: "Aero Shake",
                    detail: "Shake a window by its title bar to minimize "
                        + "every other window; shake again to restore them.",
                    isOn: $settings.shakeEnabled
                )
            }

            SwiftUI.Section("Layouts & groups") {
                FeatureToggle(
                    title: "Snap Layouts on hover",
                    detail: "Rest the pointer on a window's green button to "
                        + "show the Snap Layouts flyout.",
                    isOn: $settings.snapLayoutsHoverEnabled
                )
                FeatureToggle(
                    title: "Shared-edge resizing",
                    detail: "Drag the shared edge between two snapped "
                        + "windows to resize both at once.",
                    isOn: $settings.sharedEdgeEnabled
                )
            }

            SwiftUI.Section("Window switching") {
                FeatureToggle(
                    title: "Option+Tab switcher",
                    detail: "Windows-style Alt+Tab window switcher on "
                        + "Option+Tab (Command+Tab itself can't be replaced).",
                    isOn: $settings.altTabEnabled
                )
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Snapping")
    }
}

// MARK: - Keyboard

private struct KeyboardSettingsView: View {
    @ObservedObject private var settings = AppSettings.shared
    @StateObject private var recorder = HotkeyRecorder()

    var body: some View {
        Form {
            SwiftUI.Section {
                ForEach(HotkeyAction.allCases, id: \.rawValue) { action in
                    hotkeyRow(for: action)
                }
            } header: {
                Text("Shortcuts")
            } footer: {
                Text(recorder.recordingActionRawValue == nil
                     ? "Defaults mirror Windows 11 with the Win key mapped "
                       + "to ⌘⌥ (Win+← becomes ⌘⌥←). Click a shortcut, then "
                       + "press the new key combination. "
                       + "A modifier key (⌘ ⌥ ⌃ ⇧) is required, except for "
                       + "function keys. Press Esc to cancel."
                     : "Recording… press a key combination, or Esc to cancel.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Keyboard")
        .onDisappear { recorder.cancel() }
    }

    @ViewBuilder
    private func hotkeyRow(for action: HotkeyAction) -> some View {
        let binding = settings.hotkeyOverrides[action.rawValue]
            ?? action.defaultBinding
        let isCustom = settings.hotkeyOverrides[action.rawValue] != nil
        let isRecording = recorder.recordingActionRawValue == action.rawValue

        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(action.displayName)
                Text(action.windowsEquivalent)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if hasConflict(action: action, binding: binding) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
                    .help("Another Snap11 shortcut uses this combination.")
            }
            Spacer()

            Button(isRecording ? "Press keys…" : binding.snap11DisplayString) {
                if isRecording {
                    recorder.cancel()
                } else {
                    recorder.begin(forActionRawValue: action.rawValue)
                }
            }
            .buttonStyle(.bordered)
            .frame(minWidth: 110)
            .help("Click, then press the new shortcut")

            Button("Reset") {
                settings.hotkeyOverrides.removeValue(forKey: action.rawValue)
                HotkeyManager.shared.reloadBindings()
            }
            .disabled(!isCustom)
            .help("Restore the default shortcut "
                  + "(\(action.defaultBinding.snap11DisplayString))")
        }
    }

    private func hasConflict(action: HotkeyAction, binding: HotkeyBinding) -> Bool {
        HotkeyAction.allCases.contains { other in
            other.rawValue != action.rawValue
                && (settings.hotkeyOverrides[other.rawValue]
                    ?? other.defaultBinding) == binding
        }
    }
}

/// Captures the next key press as a new hotkey binding.
///
/// Uses a local event monitor (the Settings window is key while
/// recording). The captured combination is written to
/// `AppSettings.hotkeyOverrides` and `HotkeyManager` is told to reload.
///
/// Note on modifier encoding: `HotkeyBinding.modifierRawValue` stores a
/// *Carbon* modifier mask (cmdKey/optionKey/shiftKey/controlKey), not
/// `NSEvent.ModifierFlags`, so conversion happens here on capture and in
/// `HotkeyBinding.snap11DisplayString` on display.
@MainActor
private final class HotkeyRecorder: ObservableObject {

    @Published private(set) var recordingActionRawValue: String?

    private var monitor: Any?

    /// Carbon modifier mask bits (Carbon Events.h).
    private enum CarbonModifier {
        static let command: UInt = 1 << 8   // cmdKey
        static let shift: UInt = 1 << 9     // shiftKey
        static let option: UInt = 1 << 11   // optionKey
        static let control: UInt = 1 << 12  // controlKey
    }

    /// F1–F12 virtual key codes; these may be bound without a modifier.
    private static let functionKeyCodes: Set<UInt16> =
        [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]

    func begin(forActionRawValue rawValue: String) {
        cancel()
        recordingActionRawValue = rawValue
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // Local monitors are always invoked on the main thread.
            // Consume the event either way: while recording, key presses
            // must not leak into the Settings window.
            MainActor.assumeIsolated {
                self?.handle(event)
            }
            return nil
        }
    }

    func cancel() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
        recordingActionRawValue = nil
    }

    private func handle(_ event: NSEvent) {
        // Esc cancels recording (unless combined with a modifier, in
        // which case it is a legitimate binding).
        let flags = event.modifierFlags
            .intersection([.command, .option, .control, .shift])
        if event.keyCode == 53 && flags.isEmpty {
            cancel()
            return
        }

        // Require a modifier for ordinary keys, so a bare letter can
        // never become a global hotkey. Keep recording until a valid
        // combination (or Esc) arrives.
        guard !flags.isEmpty
                || Self.functionKeyCodes.contains(event.keyCode) else {
            NSSound.beep()
            return
        }

        guard let rawValue = recordingActionRawValue else {
            cancel()
            return
        }

        var carbonMask: UInt = 0
        if flags.contains(.command) { carbonMask |= CarbonModifier.command }
        if flags.contains(.shift) { carbonMask |= CarbonModifier.shift }
        if flags.contains(.option) { carbonMask |= CarbonModifier.option }
        if flags.contains(.control) { carbonMask |= CarbonModifier.control }

        AppSettings.shared.hotkeyOverrides[rawValue] = HotkeyBinding(
            keyCode: event.keyCode,
            modifierRawValue: carbonMask
        )
        HotkeyManager.shared.reloadBindings()
        cancel()
    }
}

extension HotkeyBinding {

    /// Human-readable form, e.g. "⌃⌥←". `modifierRawValue` is a Carbon
    /// modifier mask (see `HotkeyRecorder`).
    var snap11DisplayString: String {
        var result = ""
        if modifierRawValue & (1 << 12) != 0 { result += "⌃" }  // controlKey
        if modifierRawValue & (1 << 11) != 0 { result += "⌥" }  // optionKey
        if modifierRawValue & (1 << 9) != 0 { result += "⇧" }   // shiftKey
        if modifierRawValue & (1 << 8) != 0 { result += "⌘" }   // cmdKey
        result += Self.snap11KeyName(for: keyCode)
        return result
    }

    /// US-layout names for Carbon virtual key codes. Layout-independent
    /// enough for display; unmapped codes fall back to "Key <code>".
    private static func snap11KeyName(for keyCode: UInt16) -> String {
        switch keyCode {
        case 0: return "A"; case 1: return "S"; case 2: return "D"
        case 3: return "F"; case 4: return "H"; case 5: return "G"
        case 6: return "Z"; case 7: return "X"; case 8: return "C"
        case 9: return "V"; case 11: return "B"; case 12: return "Q"
        case 13: return "W"; case 14: return "E"; case 15: return "R"
        case 16: return "Y"; case 17: return "T"; case 18: return "1"
        case 19: return "2"; case 20: return "3"; case 21: return "4"
        case 22: return "6"; case 23: return "5"; case 24: return "="
        case 25: return "9"; case 26: return "7"; case 27: return "-"
        case 28: return "8"; case 29: return "0"; case 30: return "]"
        case 31: return "O"; case 32: return "U"; case 33: return "["
        case 34: return "I"; case 35: return "P"; case 37: return "L"
        case 38: return "J"; case 39: return "'"; case 40: return "K"
        case 41: return ";"; case 42: return "\\"; case 43: return ","
        case 44: return "/"; case 45: return "N"; case 46: return "M"
        case 47: return "."; case 50: return "`"
        case 36: return "↩"; case 48: return "⇥"; case 49: return "Space"
        case 51: return "⌫"; case 53: return "⎋"; case 76: return "⌤"
        case 115: return "↖"; case 116: return "⇞"; case 117: return "⌦"
        case 119: return "↘"; case 121: return "⇟"
        case 123: return "←"; case 124: return "→"
        case 125: return "↓"; case 126: return "↑"
        case 122: return "F1"; case 120: return "F2"; case 99: return "F3"
        case 118: return "F4"; case 96: return "F5"; case 97: return "F6"
        case 98: return "F7"; case 100: return "F8"; case 101: return "F9"
        case 109: return "F10"; case 103: return "F11"; case 111: return "F12"
        default: return "Key \(keyCode)"
        }
    }
}

// MARK: - Apps (exclusions)

private struct AppsSettingsView: View {
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        Form {
            SwiftUI.Section {
                if settings.excludedBundleIDs.isEmpty {
                    Text("No excluded apps. Snap11 can snap windows from "
                         + "every app.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(settings.excludedBundleIDs, id: \.self) { bundleID in
                        excludedRow(bundleID: bundleID)
                    }
                }
            } header: {
                Text("Excluded apps")
            } footer: {
                Text("Snap11 never moves, resizes, or offers windows from "
                     + "excluded apps — useful for games, VMs, and apps "
                     + "with their own window management.")
            }

            SwiftUI.Section {
                HStack(spacing: 10) {
                    Button("Add App…") { addAppFromPanel() }

                    Menu("Add Running App") {
                        let candidates = runningAppCandidates
                        if candidates.isEmpty {
                            Text("No other running apps")
                        } else {
                            ForEach(candidates, id: \.bundleID) { candidate in
                                Button(candidate.name) {
                                    add(bundleID: candidate.bundleID)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: 220)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Apps")
    }

    @ViewBuilder
    private func excludedRow(bundleID: String) -> some View {
        HStack(spacing: 10) {
            if let icon = appIcon(forBundleID: bundleID) {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 24, height: 24)
            } else {
                Image(systemName: "app.dashed")
                    .frame(width: 24, height: 24)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(appName(forBundleID: bundleID))
                Text(bundleID)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                settings.excludedBundleIDs.removeAll { $0 == bundleID }
            } label: {
                Image(systemName: "minus.circle.fill")
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .help("Stop excluding this app")
        }
    }

    // MARK: Adding apps

    private func add(bundleID: String) {
        guard !settings.excludedBundleIDs.contains(bundleID) else { return }
        settings.excludedBundleIDs.append(bundleID)
        settings.excludedBundleIDs.sort {
            appName(forBundleID: $0).localizedCaseInsensitiveCompare(
                appName(forBundleID: $1)) == .orderedAscending
        }
    }

    private func addAppFromPanel() {
        let panel = NSOpenPanel()
        panel.title = "Choose an app to exclude"
        panel.prompt = "Exclude"
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")

        // Accessory apps must activate or the panel can appear unfocused.
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }

        for url in panel.urls {
            if let bundleID = Bundle(url: url)?.bundleIdentifier {
                add(bundleID: bundleID)
            }
        }
    }

    private struct RunningAppCandidate {
        let name: String
        let bundleID: String
    }

    private var runningAppCandidates: [RunningAppCandidate] {
        var seen: Set<String> = []
        var result: [RunningAppCandidate] = []
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular,
                  let bundleID = app.bundleIdentifier,
                  bundleID != Bundle.main.bundleIdentifier,
                  !settings.excludedBundleIDs.contains(bundleID),
                  !seen.contains(bundleID) else { continue }
            seen.insert(bundleID)
            result.append(RunningAppCandidate(
                name: app.localizedName ?? bundleID,
                bundleID: bundleID
            ))
        }
        return result.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    // MARK: Name / icon lookup

    private func appURL(forBundleID bundleID: String) -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
    }

    private func appName(forBundleID bundleID: String) -> String {
        guard let url = appURL(forBundleID: bundleID) else { return bundleID }
        if let bundle = Bundle(url: url),
           let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
               ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String {
            return name
        }
        return url.deletingPathExtension().lastPathComponent
    }

    private func appIcon(forBundleID bundleID: String) -> NSImage? {
        guard let url = appURL(forBundleID: bundleID) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }
}

// MARK: - Permissions

private struct PermissionsSettingsView: View {
    @State private var accessibilityGranted = AccessibilityPermission.isTrusted
    @State private var screenRecordingGranted =
        ThumbnailProvider.shared.hasScreenRecordingPermission

    var body: some View {
        Form {
            SwiftUI.Section("Permissions") {
                permissionRow(
                    title: "Accessibility",
                    detail: "Required. Lets Snap11 see, move, and resize "
                        + "other apps' windows.",
                    granted: accessibilityGranted
                ) {
                    HStack(spacing: 8) {
                        Button("Request") {
                            AccessibilityPermission.requestPrompt()
                            refresh()
                        }
                        Button("Open System Settings") {
                            AccessibilityPermission.openSystemSettings()
                        }
                    }
                }

                permissionRow(
                    title: "Screen Recording",
                    detail: "Optional. Only for live window thumbnails in "
                        + "Snap Assist and the Option+Tab switcher; without "
                        + "it, app icons are shown instead.",
                    granted: screenRecordingGranted
                ) {
                    HStack(spacing: 8) {
                        Button("Request") {
                            ThumbnailProvider.shared
                                .requestScreenRecordingPermission()
                            refresh()
                        }
                        Button("Open System Settings") {
                            openScreenRecordingSettings()
                        }
                    }
                }
            }

            SwiftUI.Section("Avoiding conflicts with macOS") {
                guidance(
                    title: "Turn off built-in window tiling",
                    detail: "macOS 15 and later can tile windows when you "
                        + "drag them to screen edges — the same gesture "
                        + "Snap11 uses. For predictable behaviour, turn it "
                        + "off in System Settings → Desktop & Dock → "
                        + "Windows (\"Drag windows to screen edges to "
                        + "tile\" and friends), and let Snap11 handle it."
                )
                guidance(
                    title: "Stage Manager",
                    detail: "Stage Manager rearranges windows on its own "
                        + "and conflicts with snapping and Snap Groups. "
                        + "Snap11 works best with Stage Manager off "
                        + "(System Settings → Desktop & Dock → Stage "
                        + "Manager)."
                )
                guidance(
                    title: "After granting permission",
                    detail: "If snapping still doesn't respond after you "
                        + "grant Accessibility, quit and relaunch Snap11 "
                        + "from its menu bar icon — macOS occasionally "
                        + "only applies the change to a fresh process."
                )
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Permissions")
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    @ViewBuilder
    private func permissionRow<Actions: View>(
        title: String,
        detail: String,
        granted: Bool,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.headline)
                Spacer()
                if granted {
                    Label("Granted", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Label("Not granted", systemImage: "xmark.circle")
                        .foregroundStyle(.secondary)
                }
            }
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !granted {
                actions()
            }
        }
        .padding(.vertical, 2)
    }

    private func guidance(title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    private func refresh() {
        accessibilityGranted = AccessibilityPermission.isTrusted
        screenRecordingGranted =
            ThumbnailProvider.shared.hasScreenRecordingPermission
    }

    private func openScreenRecordingSettings() {
        guard let url = URL(string: "x-apple.systempreferences:"
            + "com.apple.preference.security?Privacy_ScreenCapture") else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}

// MARK: - About

private struct AboutSettingsView: View {

    private var versionString: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.2.0"
        if let build = info?["CFBundleVersion"] as? String, build != version {
            return "Version \(version) (\(build))"
        }
        return "Version \(version)"
    }

    var body: some View {
        Form {
            SwiftUI.Section {
                HStack(spacing: 14) {
                    Image(systemName: "rectangle.split.2x1")
                        .font(.system(size: 40))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Snap11")
                            .font(.title2.bold())
                        Text(versionString)
                            .foregroundStyle(.secondary)
                        Text("Windows 11-style window snapping for macOS.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }

            SwiftUI.Section("Good to know") {
                limit("Accessibility permission is required for all "
                      + "snapping; Screen Recording only affects thumbnails.")
                limit("Full-screen windows, windows on other Spaces, and "
                      + "apps that refuse Accessibility resizing can't be "
                      + "snapped. Some apps enforce a minimum window size, "
                      + "so a snapped window may end up slightly larger "
                      + "than its zone.")
                limit("Snap Groups last for the current session only and "
                      + "are forgotten when Snap11 quits.")
                limit("Command+Tab can't be replaced by any app, so the "
                      + "Windows-style switcher lives on Option+Tab.")
                limit("Excluded apps (Apps tab) are never moved, resized, "
                      + "or offered in Snap Assist or the switcher.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("About")
    }

    private func limit(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }
}
