import AppKit
import CoreGraphics
import Foundation

// MARK: - Hotkey actions

/// Every remappable global hotkey Snap11 offers.
///
/// The raw value is the key used in `AppSettings.hotkeyOverrides`
/// (e.g. `"snapLeft"`); the Settings recorder UI iterates `allCases`
/// and shows `displayName` next to the effective binding
/// (`hotkeyOverrides[rawValue] ?? defaultBinding`).
///
/// Defaults follow the Windows 11 scheme with the Win key mapped to
/// Cmd+Option, e.g. Win+Left becomes Cmd+Opt+Left.
enum HotkeyAction: String, CaseIterable {
    case snapLeft
    case snapRight
    case snapUp
    case snapDown
    case snapTopHalf
    case snapBottomHalf
    case stretchVertical
    case restoreVertical
    case layouts
    case taskView
    case moveMonitorLeft
    case moveMonitorRight
    case minimizeOthers
    case showDesktop
    case minimizeAll
    case restoreAll

    var displayName: String {
        switch self {
        case .snapLeft: return "Snap Left"
        case .snapRight: return "Snap Right"
        case .snapUp: return "Snap Up (Maximize)"
        case .snapDown: return "Snap Down (Restore / Minimize)"
        case .snapTopHalf: return "Snap to Top Half"
        case .snapBottomHalf: return "Snap to Bottom Half"
        case .stretchVertical: return "Stretch Vertically"
        case .restoreVertical: return "Restore Vertical Size"
        case .layouts: return "Snap Layouts"
        case .taskView: return "Task View (Window Switcher)"
        case .moveMonitorLeft: return "Move to Monitor on Left"
        case .moveMonitorRight: return "Move to Monitor on Right"
        case .minimizeOthers: return "Minimize Other Windows"
        case .showDesktop: return "Show Desktop"
        case .minimizeAll: return "Minimize All Windows"
        case .restoreAll: return "Restore All Minimized Windows"
        }
    }

    /// The built-in binding, used when the user has not recorded an
    /// override. `modifierRawValue` is a Carbon modifier mask, per the
    /// `HotkeyBinding` contract in Contracts.swift.
    var defaultBinding: HotkeyBinding {
        switch self {
        case .snapLeft:
            return Self.binding(keyCode: KeyCode.leftArrow)
        case .snapRight:
            return Self.binding(keyCode: KeyCode.rightArrow)
        case .snapUp:
            return Self.binding(keyCode: KeyCode.upArrow)
        case .snapDown:
            return Self.binding(keyCode: KeyCode.downArrow)
        // Win+Alt+Up/Down in Windows 11. Alt is already spent in
        // the Win = Cmd+Opt mapping, so Control stands in for it.
        case .snapTopHalf:
            return Self.binding(keyCode: KeyCode.upArrow, control: true)
        case .snapBottomHalf:
            return Self.binding(keyCode: KeyCode.downArrow, control: true)
        // Win+Shift+Up/Down in Windows 11.
        case .stretchVertical:
            return Self.binding(keyCode: KeyCode.upArrow, shift: true)
        case .restoreVertical:
            return Self.binding(keyCode: KeyCode.downArrow, shift: true)
        case .layouts:
            return Self.binding(keyCode: KeyCode.z)
        // Win+Tab in Windows 11. Option+Tab remains the Alt+Tab
        // switcher; this chord opens the same switcher.
        case .taskView:
            return Self.binding(keyCode: KeyCode.tab)
        case .moveMonitorLeft:
            return Self.binding(keyCode: KeyCode.leftArrow, shift: true)
        case .moveMonitorRight:
            return Self.binding(keyCode: KeyCode.rightArrow, shift: true)
        case .minimizeOthers:
            return Self.binding(keyCode: KeyCode.home)
        case .showDesktop:
            return Self.binding(keyCode: KeyCode.d)
        case .minimizeAll:
            return Self.binding(keyCode: KeyCode.m)
        case .restoreAll:
            return Self.binding(keyCode: KeyCode.m, shift: true)
        }
    }

    /// The Windows 11 shortcut this action mirrors, shown in
    /// Settings > Keyboard so the mapping is discoverable.
    var windowsEquivalent: String {
        switch self {
        case .snapLeft: return "Win + ←"
        case .snapRight: return "Win + →"
        case .snapUp: return "Win + ↑"
        case .snapDown: return "Win + ↓"
        case .snapTopHalf: return "Win + Alt + ↑"
        case .snapBottomHalf: return "Win + Alt + ↓"
        case .stretchVertical: return "Win + Shift + ↑"
        case .restoreVertical: return "Win + Shift + ↓"
        case .layouts: return "Win + Z"
        case .taskView: return "Win + Tab"
        case .moveMonitorLeft: return "Win + Shift + ←"
        case .moveMonitorRight: return "Win + Shift + →"
        case .minimizeOthers: return "Win + Home"
        case .showDesktop: return "Win + D"
        case .minimizeAll: return "Win + M"
        case .restoreAll: return "Win + Shift + M"
        }
    }

    /// Cmd+Option (+ optional Shift/Control) with the given Carbon
    /// virtual key code — the Win-key mapping used by every default.
    private static func binding(keyCode: UInt16, shift: Bool = false,
                                control: Bool = false) -> HotkeyBinding {
        var mask = CarbonModifier.command | CarbonModifier.option
        if shift { mask |= CarbonModifier.shift }
        if control { mask |= CarbonModifier.control }
        return HotkeyBinding(keyCode: keyCode, modifierRawValue: mask)
    }
}

/// Carbon virtual key codes used by the defaults and the switcher.
/// (Values are the standard `kVK_*` constants from Carbon Events.h.)
private enum KeyCode {
    static let d: UInt16 = 2
    static let z: UInt16 = 6
    static let m: UInt16 = 46
    static let tab: UInt16 = 48
    static let escape: UInt16 = 53
    static let home: UInt16 = 115
    static let leftArrow: UInt16 = 123
    static let rightArrow: UInt16 = 124
    static let downArrow: UInt16 = 125
    static let upArrow: UInt16 = 126
}

/// Carbon modifier mask bits (Carbon Events.h), the encoding stored in
/// `HotkeyBinding.modifierRawValue`.
private enum CarbonModifier {
    static let command: UInt = 1 << 8   // cmdKey
    static let shift: UInt = 1 << 9     // shiftKey
    static let option: UInt = 1 << 11   // optionKey
    static let control: UInt = 1 << 12  // controlKey
}

// MARK: - Hotkey manager

/// Owns the global keyboard hook: the remappable Cmd+Opt hotkeys and
/// the Option+Tab window switcher trigger.
///
/// Implementation is a session-level `CGEventTap` with `.defaultTap`
/// (not listen-only), because matched hotkeys and Option+Tab must be
/// *consumed* — returning `nil` from the callback — so they never also
/// reach the front app. That requires Accessibility trust; without it
/// `CGEvent.tapCreate` returns `nil`, `start()` logs and stays inert,
/// and a later `start()` / `reloadBindings()` (AppDelegate restarts
/// controllers when trust is granted) retries creation.
///
/// Matching is exact on the four real modifiers (Cmd/Opt/Shift/Ctrl):
/// Cmd+Opt+Left does not fire when Shift or Control is also held.
/// Caps Lock, Fn, and the numeric-pad flag are ignored — arrow/Home
/// keys report Fn/numeric-pad flags on many keyboards, and Caps Lock
/// state must not disable every hotkey.
///
/// While Snap11 itself is the active app (Settings / onboarding
/// frontmost) key presses pass through untouched, so the Settings
/// shortcut recorder can capture combinations that are currently
/// bound, and hotkeys don't snap windows behind the Settings window.
/// Normal operation is unaffected: Snap11 is an accessory app and its
/// panels are non-activating, so it is not active while the user works
/// in other apps.
@MainActor
final class HotkeyManager {

    static let shared = HotkeyManager()

    /// Whether the event tap is currently installed.
    private(set) var isRunning = false

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    /// Set by `start()`, cleared by `stop()`. Lets `reloadBindings()`
    /// retry tap creation (e.g. after Accessibility is granted) only
    /// when the manager is supposed to be running.
    private var wantsRunning = false

    /// Effective bindings indexed by chord, rebuilt by
    /// `reloadBindings()`. On a duplicate chord the earlier action in
    /// `HotkeyAction.allCases` order wins; Settings flags conflicts.
    /// Cached here so the per-keystroke tap path never reads
    /// settings: one dictionary lookup, no linear scan.
    private var actionsByChord: [Chord: HotkeyAction] = [:]

    /// Key codes appearing in any effective binding, rebuilt with
    /// `actionsByChord`. Lets the tap reject ordinary typing (the
    /// overwhelming majority of keyDowns system-wide) with one set
    /// lookup, before modifier decoding or chord hashing. Tab is
    /// always let through this gate because Option+Tab is not a
    /// remappable binding.
    private var boundKeyCodes: Set<UInt16> = []

    /// Cached `AppSettings.altTabEnabled`, refreshed by
    /// `reloadBindings()` — which AppDelegate calls whenever the
    /// toggle flips, and Settings calls after recording/resetting a
    /// shortcut — so the tap path reads no settings at all.
    private var altTabEnabledCached = true

    /// Bumped by `stop()` so a hotkey action queued for deferred
    /// execution (see `scheduleExecute`) cannot fire after the
    /// manager has been stopped.
    private var executionGeneration = 0

    private init() {
        reloadBindings()
    }

    // MARK: - Lifecycle

    func start() {
        wantsRunning = true
        reloadBindings()
        ensureTap()
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: true)
            isRunning = true
        }
    }

    func stop() {
        wantsRunning = false
        executionGeneration += 1
        AltTabSwitcherController.shared.cancel()
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        if let eventTap {
            CFMachPortInvalidate(eventTap)
        }
        eventTap = nil
        runLoopSource = nil
        isRunning = false
    }

    /// Rebuilds the chord table from `AppSettings.hotkeyOverrides`
    /// (falling back to each action's `defaultBinding`) and refreshes
    /// the cached `altTabEnabled`. Called by Settings after
    /// recording/resetting a shortcut and by AppDelegate when
    /// `altTabEnabled` flips; those are the only ways either value
    /// changes, so the tap path can rely on the caches.
    func reloadBindings() {
        let overrides = AppSettings.shared.hotkeyOverrides
        altTabEnabledCached = AppSettings.shared.altTabEnabled
        var table: [Chord: HotkeyAction] = [:]
        var keyCodes: Set<UInt16> = []
        for action in HotkeyAction.allCases {
            let binding = overrides[action.rawValue] ?? action.defaultBinding
            // (0, 0) is not a recordable combination (bare "A" needs a
            // modifier); treat it as an explicit "unbound" sentinel.
            guard !(binding.keyCode == 0 && binding.modifierRawValue == 0) else {
                continue
            }
            keyCodes.insert(binding.keyCode)
            let chord = Chord(binding: binding)
            if table[chord] == nil {
                table[chord] = action
            }
        }
        actionsByChord = table
        boundKeyCodes = keyCodes

        // Accessibility may have been granted since a failed start.
        if wantsRunning {
            ensureTap()
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
                isRunning = true
            }
        }
    }

    private func ensureTap() {
        guard eventTap == nil else { return }

        let mask = (CGEventMask(1) << CGEventMask(CGEventType.keyDown.rawValue))
            | (CGEventMask(1) << CGEventMask(CGEventType.flagsChanged.rawValue))

        // The tap source is added to the main run loop below, so the
        // callback always runs on the main thread; the singleton is
        // never deallocated, so an unretained pointer is safe.
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: snap11HotkeyEventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            NSLog("Snap11: could not create keyboard event tap "
                + "(Accessibility permission missing?); hotkeys inert.")
            isRunning = false
            return
        }

        eventTap = tap
        if let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) {
            runLoopSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
        CGEvent.tapEnable(tap: tap, enable: true)
        isRunning = true
    }

    // MARK: - Event handling

    /// Handles one tapped event. Returns `true` to consume it (the
    /// front app never sees it), `false` to pass it through.
    /// `fileprivate` because the C callback below is a free function.
    fileprivate func handle(type: CGEventType, event: CGEvent) -> Bool {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // The system disables a tap whose callback is too slow or
            // when the user toggles it; re-enable immediately or every
            // hotkey silently dies for the rest of the session.
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return false

        case .flagsChanged:
            // Releasing Option commits the switcher. Never consume
            // flagsChanged: swallowing modifier transitions leaves
            // other apps with stuck-modifier state.
            if AltTabSwitcherController.shared.isActive,
               !event.flags.contains(.maskAlternate) {
                AltTabSwitcherController.shared.commit()
            }
            return false

        case .keyDown:
            return handleKeyDown(event)

        default:
            return false
        }
    }

    /// The tap sees every keyDown system-wide, so this is ordered
    /// cheapest-rejection-first: key code, switcher state, app-active
    /// state, bound-key gate — and only then modifier decoding,
    /// repeat-flag reads, and the chord dictionary lookup. No
    /// settings reads, no allocations, no linear scans on the
    /// ordinary-typing path.
    private func handleKeyDown(_ event: CGEvent) -> Bool {
        let keyCodeValue = event.getIntegerValueField(.keyboardEventKeycode)
        guard keyCodeValue >= 0, keyCodeValue <= Int64(UInt16.max) else {
            return false
        }
        let keyCode = UInt16(keyCodeValue)
        let switcher = AltTabSwitcherController.shared

        // 1. Switcher already up: it owns the keyboard until Option
        //    is released (commit, via flagsChanged) or Esc (cancel).
        //    Consume everything so no key leaks into the front app
        //    mid-switch; Tab/Shift+Tab and arrows move the selection.
        //    Modifier/repeat decoding happens only for those keys.
        if switcher.isActive {
            switch keyCode {
            case KeyCode.escape:
                switcher.cancel()
            case KeyCode.tab:
                // Deliberate presses only; holding Tab down must not
                // machine-gun through the list.
                if !isRepeat(event) {
                    switcher.cycle(
                        reverse: Modifiers(eventFlags: event.flags).contains(.shift))
                }
            case KeyCode.leftArrow:
                if !isRepeat(event) { switcher.cycle(reverse: true) }
            case KeyCode.rightArrow:
                if !isRepeat(event) { switcher.cycle(reverse: false) }
            case KeyCode.upArrow:
                if !isRepeat(event) { switcher.moveSelection(byRows: -1) }
            case KeyCode.downArrow:
                if !isRepeat(event) { switcher.moveSelection(byRows: 1) }
            default:
                break
            }
            return true
        }

        // 2. Snap11 itself is frontmost (Settings/onboarding): let
        //    keys through so the shortcut recorder can capture them.
        if NSApplication.shared.isActive {
            return false
        }

        // 3. Bound-key gate: a key code in no effective binding (and
        //    not Tab, for Option+Tab) cannot match anything, whatever
        //    modifiers are held. This rejects ordinary typing before
        //    any modifier decoding.
        guard keyCode == KeyCode.tab || boundKeyCodes.contains(keyCode) else {
            return false
        }
        let modifiers = Modifiers(eventFlags: event.flags)

        // 4. Option+Tab / Option+Shift+Tab starts the switcher. This
        //    takes precedence over any user binding on the same chord
        //    while the switcher is enabled; when disabled, the chord
        //    falls through to normal binding matching (and normally
        //    passes through to the front app untouched). The enabled
        //    flag is the cached copy refreshed by `reloadBindings()`.
        //    Begin/cycle/commit stay synchronous in the tap: the
        //    switcher state machine gates the very next key event.
        if keyCode == KeyCode.tab,
           modifiers == [.option] || modifiers == [.option, .shift],
           altTabEnabledCached {
            if !isRepeat(event) {
                switcher.begin(reverse: modifiers.contains(.shift))
            }
            return true
        }

        // 5. Remappable hotkeys, matched exactly, one dictionary
        //    lookup.
        guard let action = actionsByChord[Chord(keyCode: keyCode, modifiers: modifiers)]
        else {
            return false
        }
        // Holding a snap chord repeats the cycle (Win11 behaviour);
        // other actions fire once per physical press.
        if isRepeat(event) && !action.isSnapCycle {
            return true
        }
        scheduleExecute(action)
        return true
    }

    private func isRepeat(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.keyboardEventAutorepeat) != 0
    }

    /// Runs a matched hotkey action on the next main-runloop turn
    /// instead of inside the event-tap callback. The consume/pass
    /// decision is already made synchronously; deferring the work
    /// (AX sets, and for minimize/show-desktop actions a full window
    /// enumeration) keeps the tap callback itself minimal, so key
    /// delivery to the front app is never blocked behind Snap11's
    /// AX traffic and a slow action cannot trip the tap timeout.
    /// Actions run in press order (main-queue FIFO), so arrow-cycle
    /// repeats step in sequence; `stop()` invalidates anything
    /// still queued via `executionGeneration`.
    private func scheduleExecute(_ action: HotkeyAction) {
        let generation = executionGeneration
        DispatchQueue.main.async { [weak self] in
            // Main queue, so the main actor is the current executor.
            MainActor.assumeIsolated {
                guard let self, self.wantsRunning,
                      self.executionGeneration == generation else { return }
                self.execute(action)
            }
        }
    }

    private func execute(_ action: HotkeyAction) {
        let snapManager = SnapManager.shared
        switch action {
        case .snapLeft:
            snapManager.cycleFocused(.left)
        case .snapRight:
            snapManager.cycleFocused(.right)
        case .snapUp:
            snapManager.cycleFocused(.up)
        case .snapDown:
            snapManager.cycleFocused(.down)
        case .snapTopHalf:
            snapManager.snapFocused(toHalf: .up)
        case .snapBottomHalf:
            snapManager.snapFocused(toHalf: .down)
        case .stretchVertical:
            snapManager.stretchFocusedVertically()
        case .restoreVertical:
            snapManager.restoreFocusedVertically()
        case .taskView:
            // Same switcher as Option+Tab; releasing Option commits,
            // Esc cancels, Tab/arrows cycle while it is up.
            if !AltTabSwitcherController.shared.isActive {
                AltTabSwitcherController.shared.begin(reverse: false)
            }
        case .layouts:
            SnapLayoutsFlyoutController.shared.show(
                for: WindowEngine.shared.focusedWindow())
        case .moveMonitorLeft:
            snapManager.moveFocusedToAdjacentScreen(left: true)
        case .moveMonitorRight:
            snapManager.moveFocusedToAdjacentScreen(left: false)
        case .minimizeOthers:
            snapManager.minimizeOthers()
        case .showDesktop:
            snapManager.showDesktopToggle()
        case .minimizeAll:
            snapManager.minimizeAll()
        case .restoreAll:
            snapManager.restoreAllMinimized()
        }
    }

    // MARK: - Chord matching

    /// The four modifiers that participate in exact matching.
    private struct Modifiers: OptionSet, Hashable {
        let rawValue: Int

        init(rawValue: Int) { self.rawValue = rawValue }

        static let command = Modifiers(rawValue: 1 << 0)
        static let option = Modifiers(rawValue: 1 << 1)
        static let shift = Modifiers(rawValue: 1 << 2)
        static let control = Modifiers(rawValue: 1 << 3)

        /// From a stored binding. The contract encoding is the Carbon
        /// mask; values with high bits set are decoded as
        /// `NSEvent.ModifierFlags` instead, so a binding recorded
        /// either way still matches rather than silently never firing.
        init(binding: HotkeyBinding) {
            var result: Modifiers = []
            let raw = binding.modifierRawValue
            if raw & ~UInt(0xFFFF) != 0 {
                let flags = NSEvent.ModifierFlags(rawValue: raw)
                if flags.contains(.command) { result.insert(.command) }
                if flags.contains(.option) { result.insert(.option) }
                if flags.contains(.shift) { result.insert(.shift) }
                if flags.contains(.control) { result.insert(.control) }
            } else {
                if raw & CarbonModifier.command != 0 { result.insert(.command) }
                if raw & CarbonModifier.option != 0 { result.insert(.option) }
                if raw & CarbonModifier.shift != 0 { result.insert(.shift) }
                if raw & CarbonModifier.control != 0 { result.insert(.control) }
            }
            self = result
        }

        /// From a live event. Only the four real modifiers are read;
        /// Caps Lock / Fn / numeric-pad flags are deliberately ignored
        /// (see the class doc comment).
        init(eventFlags: CGEventFlags) {
            var result: Modifiers = []
            if eventFlags.contains(.maskCommand) { result.insert(.command) }
            if eventFlags.contains(.maskAlternate) { result.insert(.option) }
            if eventFlags.contains(.maskShift) { result.insert(.shift) }
            if eventFlags.contains(.maskControl) { result.insert(.control) }
            self = result
        }
    }

    private struct Chord: Hashable {
        let keyCode: UInt16
        let modifiers: Modifiers

        init(keyCode: UInt16, modifiers: Modifiers) {
            self.keyCode = keyCode
            self.modifiers = modifiers
        }

        init(binding: HotkeyBinding) {
            self.init(keyCode: binding.keyCode,
                      modifiers: Modifiers(binding: binding))
        }
    }
}

private extension HotkeyAction {
    /// Arrow-snap actions repeat while the chord is held.
    var isSnapCycle: Bool {
        switch self {
        case .snapLeft, .snapRight, .snapUp, .snapDown:
            return true
        default:
            return false
        }
    }
}

/// C callback for the event tap. Must be a free function (no captures)
/// to convert to `CGEventTapCallBack`. The tap's run-loop source lives
/// on the main run loop, so this always executes on the main thread
/// and `MainActor.assumeIsolated` is sound; the consume/pass decision
/// has to be made synchronously, before returning.
private func snap11HotkeyEventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else {
        return Unmanaged.passUnretained(event)
    }
    let manager = Unmanaged<HotkeyManager>.fromOpaque(userInfo)
        .takeUnretainedValue()
    let consume = MainActor.assumeIsolated {
        manager.handle(type: type, event: event)
    }
    return consume ? nil : Unmanaged.passUnretained(event)
}
