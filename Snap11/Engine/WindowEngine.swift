import AppKit
import ApplicationServices
import Foundation

/// Enumerates and manipulates other applications' windows via the
/// Accessibility API.
///
/// All frames crossing this API are AppKit global coordinates
/// (bottom-left origin); conversion to/from AX coordinates happens
/// exclusively in `CoordinateConverter`.
///
/// Contract types (`WindowID`, `WindowInfo`, `AppSettings`) are defined
/// in Snap11/Core/Contracts.swift and are not redefined here.
@MainActor
final class WindowEngine {

    static let shared = WindowEngine()

    private init() {}

    // MARK: - State

    /// Live AX elements keyed by the IDs handed out in `WindowInfo`,
    /// refreshed on every enumeration so `setFrame`/`raise`/`minimize`
    /// can act without re-walking every app. Elements can go stale
    /// (window closed); callers of the cache re-enumerate once on a
    /// miss or AX failure.
    private var elementCache: [WindowID: AXUIElement] = [:]

    /// Bundle ID of each cached window's app, alongside `elementCache`,
    /// so manipulation entry points can recheck the settings exclusion
    /// list on the cache path (an app excluded after enumeration must
    /// be left alone even though its element is still cached). The
    /// value is itself optional: a present key with a `nil` value
    /// means "known window, unknown bundle ID" (never excluded),
    /// distinct from a missing key. Always write via `updateValue`,
    /// since subscript assignment of `nil` would remove the key.
    private var bundleCache: [WindowID: String?] = [:]

    /// Result of the most recent `allWindows()` enumeration and when
    /// it finished, backing `cachedWindows(maxAge:)`.
    private var lastSnapshot: [WindowInfo] = []
    private var lastSnapshotDate: Date?

    /// Last known `WindowInfo` per window, backing `cachedWindow(for:)`.
    /// Rebuilt wholesale by every `allWindows()` walk (so a frame noted
    /// via `noteFrame(_:for:)` survives until the next walk, which then
    /// re-reads the real frame anyway) and updated in place by
    /// `focusedWindow()`, `freshFrame(for:)`, and `noteFrame(_:for:)`
    /// so the cached frame stays coherent with moves Snap11 itself made.
    private var windowCache: [WindowID: WindowInfo] = [:]

    /// Pre-snap frames, remembered so a snapped window can be restored
    /// (e.g. unsnap on drag-away, Win11 style). AppKit coordinates.
    private var restoreFrames: [WindowID: CGRect] = [:]

    // MARK: - Accessibility trust

    var isAccessibilityTrusted: Bool {
        AccessibilityPermission.isTrusted
    }

    func requestAccessibilityPrompt() {
        AccessibilityPermission.requestPrompt()
    }

    // MARK: - Enumeration

    /// All manageable windows of all regular apps, in AppKit coords.
    /// Excludes Snap11 itself and bundle IDs excluded in settings.
    /// Returns an empty array when Accessibility permission is missing.
    func allWindows() -> [WindowInfo] {
        guard isAccessibilityTrusted else {
            // Do not let `cachedWindows` / `cachedWindow(for:)` keep
            // serving windows we can no longer see.
            lastSnapshot = []
            lastSnapshotDate = Date()
            windowCache = [:]
            return []
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        // `isFocused` means the frontmost app's focused window only,
        // not every app's focused window.
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var results: [WindowInfo] = []
        results.reserveCapacity(lastSnapshot.count)
        var freshCache: [WindowID: AXUIElement] = [:]
        var freshBundleCache: [WindowID: String?] = [:]
        var freshWindowCache: [WindowID: WindowInfo] = [:]

        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular else { continue }
            let pid = app.processIdentifier
            guard pid != ownPID else { continue }

            let bundleID = app.bundleIdentifier
            if AppSettings.shared.isExcluded(bundleID: bundleID) {
                continue
            }

            let appElement = AXUIElementCreateApplication(pid)
            // Bound every AX round-trip so one hung app cannot stall
            // enumeration (or the UI) indefinitely.
            AXUIElementSetMessagingTimeout(appElement, 0.5)

            let windowElements = copyElementArrayAttribute(appElement, kAXWindowsAttribute as CFString)
            // `isFocused` can only be true for the frontmost app (see
            // `makeWindowInfo`), so the focused-window copy is wasted
            // work for every other app — and for a frontmost app with
            // no windows. Skipping it saves one AX round-trip per
            // non-frontmost app per walk, with identical results.
            let focusedElement: AXUIElement? =
                (pid == frontmostPID && !windowElements.isEmpty)
                ? copyElementAttribute(appElement, kAXFocusedWindowAttribute as CFString)
                : nil

            for windowElement in windowElements {
                AXUIElementSetMessagingTimeout(windowElement, 0.5)
                guard let info = makeWindowInfo(
                    element: windowElement,
                    pid: pid,
                    appName: app.localizedName ?? "",
                    bundleID: bundleID,
                    focusedElement: focusedElement,
                    frontmostPID: frontmostPID
                ) else { continue }
                results.append(info)
                freshCache[info.id] = windowElement
                freshBundleCache.updateValue(bundleID, forKey: info.id)
                freshWindowCache[info.id] = info
            }
        }

        elementCache = freshCache
        bundleCache = freshBundleCache
        windowCache = freshWindowCache
        // Drop restore frames for windows that no longer exist.
        restoreFrames = restoreFrames.filter { freshCache[$0.key] != nil }
        lastSnapshot = results
        lastSnapshotDate = Date()
        return results
    }

    /// The most recent `allWindows()` enumeration if it finished within
    /// `maxAge` seconds, otherwise a fresh enumeration. For hot paths
    /// (e.g. mouse-down) where a fraction-of-a-second-old snapshot is
    /// acceptable and a full AX walk of every app is not. Frames in a
    /// cached snapshot may be stale by up to `maxAge` (frames Snap11
    /// itself changed are kept coherent via `noteFrame(_:for:)`).
    /// Callers that need one window's exact frame should use
    /// `freshFrame(for:)`; `allWindows()` / `window(for:)` are the
    /// expensive full-walk options.
    func cachedWindows(maxAge: TimeInterval = 0.25) -> [WindowInfo] {
        if let lastSnapshotDate,
           Date().timeIntervalSince(lastSnapshotDate) <= maxAge {
            return lastSnapshot
        }
        return allWindows()
    }

    /// The last enumeration snapshot if one exists, however old;
    /// empty if none has ever been taken. NEVER walks — for
    /// geometry pre-checks on per-mouse-move paths (HoverTrigger),
    /// where `cachedWindows(maxAge: .infinity)` would still pay a
    /// full enumeration if no snapshot existed yet (Checker M2).
    func snapshotIfAny() -> [WindowInfo] {
        lastSnapshotDate == nil ? [] : lastSnapshot
    }

    /// The frontmost app's focused window, if it is a manageable one.
    func focusedWindow() -> WindowInfo? {
        guard isAccessibilityTrusted,
              let frontApp = NSWorkspace.shared.frontmostApplication,
              frontApp.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else { return nil }

        let pid = frontApp.processIdentifier
        let bundleID = frontApp.bundleIdentifier
        if AppSettings.shared.isExcluded(bundleID: bundleID) {
            return nil
        }

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.5)
        guard let focused = copyElementAttribute(appElement, kAXFocusedWindowAttribute as CFString) else {
            return nil
        }
        AXUIElementSetMessagingTimeout(focused, 0.5)

        guard let info = makeWindowInfo(
            element: focused,
            pid: pid,
            appName: frontApp.localizedName ?? "",
            bundleID: bundleID,
            focusedElement: focused,
            frontmostPID: pid
        ) else { return nil }

        elementCache[info.id] = focused
        bundleCache.updateValue(bundleID, forKey: info.id)
        windowCache[info.id] = info
        if let index = lastSnapshot.firstIndex(where: { $0.id == info.id }) {
            lastSnapshot[index] = info
        }
        return info
    }

    /// Look up one window by ID.
    ///
    /// EXPENSIVE: this re-enumerates every window of every app (a full
    /// AX walk — several attribute copies per window, each with a
    /// 0.5 s messaging timeout). Never call it on a hot path (snap,
    /// drag, mouse move). Use `cachedWindow(for:)` for the last
    /// snapshot or `freshFrame(for:)` for one window's exact frame;
    /// keep this for cold paths that need proof the window still
    /// exists and is still manageable (not closed, not since excluded).
    func window(for id: WindowID) -> WindowInfo? {
        allWindows().first { $0.id == id }
    }

    /// The last snapshot of one window, with NO AX traffic at all.
    ///
    /// The frame is kept coherent with moves Snap11 itself made
    /// (`setFrame`, `noteFrame(_:for:)`, `freshFrame(for:)`), but the
    /// snapshot as a whole may be stale: the window may since have
    /// moved on its own, closed, or had its app excluded in settings.
    /// Callers that need existence/exclusion proof must use
    /// `window(for:)` (expensive) or check `bundleID` themselves.
    /// Returns `nil` if the window was never enumerated/focused, or
    /// Accessibility trust was lost since.
    func cachedWindow(for id: WindowID) -> WindowInfo? {
        windowCache[id]
    }

    /// One window's exact current frame (AppKit coords), read from its
    /// cached AX element only: two attribute copies (position + size),
    /// no enumeration walk. Also refreshes the cached snapshot's frame.
    ///
    /// Returns `nil` on a cache miss (window never enumerated/focused,
    /// or dropped by the last walk) or if the element no longer
    /// answers — deliberately without falling back to a full walk;
    /// callers decide whether a stale snapshot frame is acceptable or
    /// the expensive `window(for:)` is warranted.
    func freshFrame(for id: WindowID) -> CGRect? {
        guard let element = elementCache[id],
              let axFrame = copyFrame(element)
        else { return nil }
        let frame = CoordinateConverter.appKitFrame(fromAX: axFrame)
        noteFrame(frame, for: id)
        return frame
    }

    /// Record that a window is now at `frame` (AppKit coords) after a
    /// snap/move Snap11 performed, so `cachedWindow(for:)` and
    /// `cachedWindows(maxAge:)` stay coherent without a re-walk.
    /// No AX traffic. No-op for a window with no cached snapshot
    /// (there is no `WindowInfo` to attach the frame to). The noted
    /// frame survives until the next `allWindows()` walk rebuilds the
    /// caches from live reads.
    func noteFrame(_ frame: CGRect, for id: WindowID) {
        if windowCache[id] != nil {
            windowCache[id]?.frame = frame
        }
        if let index = lastSnapshot.firstIndex(where: { $0.id == id }) {
            lastSnapshot[index].frame = frame
        }
    }

    // MARK: - Manipulation

    /// Move/resize a window to `frame` (AppKit coords).
    ///
    /// AX set-frame dance (see `applyFrame`): size, then position,
    /// then a size read-back, with a corrective second size set only
    /// if the app clamped/adjusted the size by more than 1 pt. The
    /// common case is 2 sets + 1 copy instead of 3 sets; a copy is
    /// also cheaper than a set, which can trigger app relayout.
    ///
    /// The 0.5 s messaging timeout on cached elements is deliberately
    /// NOT lowered for this path: the timeout is only ever paid in
    /// full by a hung/busy app (a responsive app answers in
    /// milliseconds either way), and a timed-out set reads as failure
    /// here, which triggers the re-enumerate-and-retry below — a full
    /// AX walk plus a second dance. Lowering the timeout would make
    /// busy apps (Xcode indexing, Electron under load) snap *slower*
    /// and less reliably, not faster.
    @discardableResult
    func setFrame(_ frame: CGRect, for id: WindowID) -> Bool {
        guard !isExcludedCached(id) else { return false }
        guard let element = element(for: id) else { return false }
        if applyFrame(frame, to: element, id: id) { return true }

        // Element may be stale (window recreated); re-enumerate once
        // and retry against the fresh element for the same ID.
        _ = allWindows()
        guard let refreshed = elementCache[id] else { return false }
        return applyFrame(frame, to: refreshed, id: id)
    }

    /// Bring a window to the front and give it focus.
    ///
    /// Order matters (the Dec 19, 2026 report: a Snap Assist pick stayed
    /// buried under other windows). AXRaise alone only restacks the
    /// window *within its own app* — if that app is not active, other
    /// apps' windows stay on top. So: activate the app first, then
    /// raise/main/focus the specific window, then activate again,
    /// and repeat once shortly after — cooperative activation on
    /// macOS 14+ can silently drop the first request when it comes
    /// from a non-activating panel (Snap Assist / flyout), and some
    /// apps only honour AXRaise once they are actually frontmost.
    func raise(_ id: WindowID) {
        guard !isExcludedCached(id) else { return }
        guard let element = element(for: id) else { return }

        raiseNow(element, pid: id.pid)

        // Second pass after activation has had a chance to land.
        // 150 ms is short enough not to fight a deliberate user
        // switch, long enough for the window server to restack.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, !self.isExcludedCached(id),
                  let refreshed = self.element(for: id) else { return }
            self.raiseNow(refreshed, pid: id.pid)
        }
    }

    private func raiseNow(_ element: AXUIElement, pid: Int32) {
        let app = NSRunningApplication(processIdentifier: pid)
        if let app, !app.isActive {
            app.activate(options: [.activateAllWindows])
        }
        _ = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        _ = AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        // Tell the app itself which window is its focused window, so
        // activation lands on this window rather than whichever of
        // the app's windows was focused last.
        let appElement = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetAttributeValue(
            appElement, kAXFocusedWindowAttribute as CFString, element)
        if let app, !app.isActive {
            app.activate(options: [.activateAllWindows])
        }
    }

    func minimize(_ id: WindowID) {
        setMinimized(true, for: id)
    }

    func unminimize(_ id: WindowID) {
        setMinimized(false, for: id)
    }

    private func setMinimized(_ minimized: Bool, for id: WindowID) {
        guard !isExcludedCached(id) else { return }
        guard let element = element(for: id) else { return }
        let value: CFBoolean = minimized ? kCFBooleanTrue : kCFBooleanFalse
        if AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, value) != .success {
            _ = allWindows()
            if let refreshed = elementCache[id] {
                _ = AXUIElementSetAttributeValue(refreshed, kAXMinimizedAttribute as CFString, value)
            }
        }
    }

    // MARK: - Restore frames

    func rememberRestoreFrame(_ frame: CGRect, for id: WindowID) {
        restoreFrames[id] = frame
    }

    func restoreFrame(for id: WindowID) -> CGRect? {
        restoreFrames[id]
    }

    func clearRestoreFrame(for id: WindowID) {
        restoreFrames[id] = nil
    }

    // MARK: - Screens

    /// The screen a frame mostly lives on (largest intersection area),
    /// falling back to the screen containing its center, then main.
    func screen(for frame: CGRect) -> NSScreen? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }

        var best: NSScreen?
        var bestArea: CGFloat = 0
        for screen in screens {
            let intersection = screen.frame.intersection(frame)
            guard !intersection.isNull else { continue }
            let area = intersection.width * intersection.height
            if area > bestArea {
                bestArea = area
                best = screen
            }
        }
        if let best { return best }

        let center = CGPoint(x: frame.midX, y: frame.midY)
        return screens.first { $0.frame.contains(center) } ?? NSScreen.main ?? screens.first
    }

    // MARK: - Element lookup

    /// Whether the cached window's app is currently excluded in
    /// settings. Checked before acting on a cached element, since an
    /// app may have been excluded after enumeration. A window with no
    /// cache entry is not refused here: `element(for:)` re-enumerates
    /// on a miss, and enumeration already skips excluded apps.
    private func isExcludedCached(_ id: WindowID) -> Bool {
        guard let bundleID = bundleCache[id] else { return false }
        return AppSettings.shared.isExcluded(bundleID: bundleID)
    }

    /// Cached element for an ID, re-enumerating once on a cache miss.
    private func element(for id: WindowID) -> AXUIElement? {
        if let cached = elementCache[id] { return cached }
        _ = allWindows()
        return elementCache[id]
    }

    private func applyFrame(_ frame: CGRect, to element: AXUIElement, id: WindowID) -> Bool {
        let axFrame = CoordinateConverter.axFrame(fromAppKit: frame)
        var size = axFrame.size
        var position = axFrame.origin

        guard let sizeValue = AXValueCreate(.cgSize, &size),
              let positionValue = AXValueCreate(.cgPoint, &position)
        else { return false }

        // Size -> position. The first size set lets apps that clamp
        // position based on size (and multi-display edge cases)
        // settle before the move. Some apps reject one of the sets
        // (e.g. fixed-size windows reject size but accept position),
        // so success means at least the position landed; a size
        // result is reported only if position also failed.
        let firstSizeResult = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, sizeValue)
        let positionResult = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, positionValue)

        if positionResult == .success {
            // Apps may adjust size in response to the move (clamping
            // to a minimum, snapping to a grid, ...). One size copy
            // detects that; only a >1 pt deviation earns the
            // corrective second size set the old dance always paid.
            var actualSize = frame.size
            if let readSize = copySize(element) {
                if abs(readSize.width - frame.width) > 1
                    || abs(readSize.height - frame.height) > 1 {
                    let correctiveResult = AXUIElementSetAttributeValue(
                        element, kAXSizeAttribute as CFString, sizeValue)
                    // If the corrective set landed, the size should
                    // now be the target (a further clamp would need
                    // another read to know); if it was rejected
                    // (fixed-size window), the read size is the truth.
                    actualSize = correctiveResult == .success ? frame.size : readSize
                } else {
                    actualSize = readSize
                }
            }
            // Keep the cached snapshot coherent. Origin is the target
            // (position set succeeded; an app that silently clamps
            // position is caught by callers that `freshFrame` after).
            noteFrame(CGRect(origin: frame.origin, size: actualSize), for: id)
            return true
        }

        if firstSizeResult == .success {
            // Position rejected but size landed: the old dance's
            // final size set re-sent the value that just succeeded,
            // so success is already established. Note the new size
            // against the *old* origin — the window did not move.
            if let cached = cachedWindow(for: id) {
                noteFrame(
                    CGRect(origin: cached.frame.origin, size: frame.size),
                    for: id)
            }
            return true
        }

        // Both sets failed. Preserve the old dance exactly: one final
        // size attempt, whose result decides success (and, on
        // failure, `setFrame`'s re-enumerate-and-retry).
        let finalSizeResult = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, sizeValue)
        if finalSizeResult == .success, let cached = cachedWindow(for: id) {
            // Size landed, position didn't: note new size at old
            // origin, mirroring the firstSize-success branch.
            noteFrame(
                CGRect(origin: cached.frame.origin, size: frame.size),
                for: id)
        }
        return finalSizeResult == .success
    }

    // MARK: - WindowInfo construction / filtering

    /// Build a `WindowInfo` from an AX window element, or nil if the
    /// element is not a manageable top-level window (sheet, dialog,
    /// tiny utility surface, unreadable frame, ...).
    private func makeWindowInfo(
        element: AXUIElement,
        pid: Int32,
        appName: String,
        bundleID: String?,
        focusedElement: AXUIElement?,
        frontmostPID: Int32?
    ) -> WindowInfo? {
        let role = copyStringAttribute(element, kAXRoleAttribute as CFString)
        let subrole = copyStringAttribute(element, kAXSubroleAttribute as CFString)

        // Sheets and dialogs are attached/transient; never snap them.
        // A sheet is identified by its ROLE (kAXSheetRole, "AXSheet") —
        // there is no kAXSheetSubrole constant in the SDK. The literal
        // subrole check is kept as a belt-and-braces guard for apps
        // that report "AXSheet" as a subrole instead.
        if role == (kAXSheetRole as String)
            || subrole == "AXSheet"
            || subrole == (kAXDialogSubrole as String)
            || subrole == (kAXSystemDialogSubrole as String) {
            return nil
        }

        guard let axFrame = copyFrame(element) else { return nil }

        let isStandardWindow = subrole == (kAXStandardWindowSubrole as String)
        let isSizableWindowRole = role == (kAXWindowRole as String)
            && axFrame.width > 50 && axFrame.height > 50
        guard isStandardWindow || isSizableWindowRole else { return nil }

        let id = WindowID(pid: pid, elementHash: Int(CFHash(element)))
        // Focused means the frontmost app's focused window only; other
        // apps also report a focused window, but it is not the one the
        // user is interacting with.
        let isFocused = pid == frontmostPID
            && (focusedElement.map { CFEqual($0, element) } ?? false)

        return WindowInfo(
            id: id,
            pid: pid,
            appName: appName,
            bundleID: bundleID,
            title: copyStringAttribute(element, kAXTitleAttribute as CFString) ?? "",
            frame: CoordinateConverter.appKitFrame(fromAX: axFrame),
            isMinimized: copyBoolAttribute(element, kAXMinimizedAttribute as CFString) ?? false,
            // No exported Swift constant for this one; the attribute
            // name string is "AXFullScreen".
            isFullscreen: copyBoolAttribute(element, "AXFullScreen" as CFString) ?? false,
            isFocused: isFocused
        )
    }

    // MARK: - AX attribute helpers (no force unwraps; nil on any error)

    private func copyAttribute(_ element: AXUIElement, _ attribute: CFString) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return value
    }

    private func copyStringAttribute(_ element: AXUIElement, _ attribute: CFString) -> String? {
        copyAttribute(element, attribute) as? String
    }

    private func copyBoolAttribute(_ element: AXUIElement, _ attribute: CFString) -> Bool? {
        guard let value = copyAttribute(element, attribute) else { return nil }
        if let number = value as? NSNumber { return number.boolValue }
        return nil
    }

    private func copyElementAttribute(_ element: AXUIElement, _ attribute: CFString) -> AXUIElement? {
        guard let value = copyAttribute(element, attribute),
              CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        // Type ID checked above; safe to reinterpret.
        return (value as! AXUIElement)
    }

    private func copyElementArrayAttribute(_ element: AXUIElement, _ attribute: CFString) -> [AXUIElement] {
        guard let value = copyAttribute(element, attribute),
              let array = value as? [AnyObject]
        else { return [] }
        return array.compactMap { item in
            guard CFGetTypeID(item) == AXUIElementGetTypeID() else { return nil }
            return (item as! AXUIElement)
        }
    }

    /// Window size only (one attribute copy), for `applyFrame`'s
    /// clamp read-back where the position is already known.
    private func copySize(_ element: AXUIElement) -> CGSize? {
        guard let sizeValue = copyAttribute(element, kAXSizeAttribute as CFString),
              CFGetTypeID(sizeValue) == AXValueGetTypeID()
        else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return nil }
        return size
    }

    /// Window frame in AX coordinates (top-left origin), from the
    /// separate position/size attributes.
    private func copyFrame(_ element: AXUIElement) -> CGRect? {
        guard let positionValue = copyAttribute(element, kAXPositionAttribute as CFString),
              CFGetTypeID(positionValue) == AXValueGetTypeID(),
              let sizeValue = copyAttribute(element, kAXSizeAttribute as CFString),
              CFGetTypeID(sizeValue) == AXValueGetTypeID()
        else { return nil }

        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        else { return nil }

        return CGRect(origin: position, size: size)
    }
}
