import AppKit
import Combine
import Foundation

/// Coordinates snapping: applies frames through `WindowEngine`, remembers
/// pre-snap frames so windows can be restored, tracks snap groups, and
/// implements the Windows 11 arrow-key cycling behavior.
///
/// All frames are AppKit coordinates. The gap applied to every snap comes
/// from `AppSettings.shared.gapPixels`.
@MainActor
final class SnapManager: ObservableObject {

    static let shared = SnapManager()

    /// Most recent snap groups first, capped at `maxGroups`.
    @Published private(set) var groups: [SnapGroup] = []

    /// The frame each currently snapped window was snapped to, keyed by
    /// window. Presence in this dictionary is what `isSnapped(_:)` reports.
    @Published private(set) var snappedFrames: [WindowID: CGRect] = [:]

    /// Maximum number of remembered snap groups.
    private static let maxGroups = 10

    /// Per-window arrow-key cycle state. Kept separately from
    /// `snappedFrames` because the frame alone cannot distinguish, say, a
    /// maximized window from a custom full-screen-sized snap, and because
    /// a window snapped via a layout zone needs a state the next arrow
    /// press can transition from.
    private var cycleStates: [WindowID: CycleState] = [:]

    /// Windows minimized by the most recent `showDesktopToggle()` that
    /// minimized. Empty means the next toggle minimizes; non-empty means
    /// the next toggle restores exactly this set.
    private var showDesktopMinimized: Set<WindowID> = []

    private init() {}

    // MARK: - Snapping

    /// Snaps `window` into `zone`. The screen is `screen` if given,
    /// otherwise the screen the window is currently on, otherwise the
    /// main screen. `layout` is the layout the zone came from, if any;
    /// it is carried in the `.snapDidComplete` notification but does not
    /// by itself record a snap group (see `recordGroup(layout:members:)`).
    ///
    /// Before the first snap of a sequence — i.e. when the window is not
    /// already snapped — the window's current frame is remembered as its
    /// restore frame. Snapping an already-snapped window to another zone
    /// keeps the original restore frame.
    /// - Returns: `true` iff the snap frame was applied. Minimized,
    ///   fullscreen, and settings-excluded windows are never snapped.
    @discardableResult
    func snap(_ window: WindowInfo, to zone: SnapZone, in layout: SnapLayout?, on screen: NSScreen?) -> Bool {
        guard !window.isMinimized, !window.isFullscreen else { return false }
        guard !AppSettings.shared.isExcluded(bundleID: window.bundleID) else { return false }
        guard let visibleFrame = visibleFrame(for: window, preferredScreen: screen) else { return false }

        let target = SnapGeometry.frame(for: zone, in: visibleFrame, gap: gap)
        return apply(
            target,
            to: window,
            state: CycleState(zone: zone),
            zoneID: zone.id,
            layoutID: layout?.id
        )
    }

    /// Snaps the currently focused window into `zone`, if there is one.
    /// - Returns: `true` iff the snap frame was applied.
    @discardableResult
    func snapFocused(to zone: SnapZone, in layout: SnapLayout?) -> Bool {
        guard let window = WindowEngine.shared.focusedWindow() else { return false }
        return snap(window, to: zone, in: layout, on: nil)
    }

    /// Returns `window` to the frame it had before it was first snapped
    /// and clears its snapped state. If no restore frame is remembered,
    /// the window is left where it is and only the snapped state clears.
    func restore(_ window: WindowInfo) {
        let engine = WindowEngine.shared
        if let restoreFrame = engine.restoreFrame(for: window.id) {
            guard engine.setFrame(restoreFrame, for: window.id) else { return }
            engine.clearRestoreFrame(for: window.id)
        }
        snappedFrames[window.id] = nil
        cycleStates[window.id] = .unsnapped
    }

    /// Clears `window`'s snapped state for a drag-away unsnap, without
    /// moving the window and *without* clearing the engine's remembered
    /// restore frame. The drag controller repositions the window itself
    /// (pre-snap size under the cursor); preserving the restore frame
    /// means a subsequent re-snap followed by `restore(_:)` still
    /// returns the window to its original pre-snap frame rather than
    /// to wherever the drag left it. `apply` therefore only remembers
    /// a restore frame when none exists yet.
    func restoreForDragAway(_ window: WindowInfo) {
        snappedFrames[window.id] = nil
        cycleStates[window.id] = .unsnapped
    }

    /// Whether the window is currently in a snapped position managed by
    /// Snap11.
    func isSnapped(_ id: WindowID) -> Bool {
        snappedFrames[id] != nil
    }

    /// Record a new frame for an already-snapped window (shared-edge
    /// resize moves both neighbours without a fresh snap). No-op for
    /// windows that are not snapped, so this cannot create state.
    func updateSnappedFrame(_ frame: CGRect, for id: WindowID) {
        guard snappedFrames[id] != nil else { return }
        snappedFrames[id] = frame
        // Keep the engine's cached snapshot coherent too, so
        // `cachedWindow(for:)` agrees with `snappedFrames`.
        WindowEngine.shared.noteFrame(frame, for: id)
    }

    // MARK: - Arrow-key cycling

    /// Where a window sits in the arrow-key state machine.
    ///
    /// `custom` covers windows snapped into a layout zone that is not a
    /// half, quarter, or full screen (e.g. a third-width column); arrow
    /// presses treat it like `unsnapped` for Left/Right/Up and like a
    /// snapped state for Down (restore rather than minimize).
    private enum CycleState: Equatable {
        case unsnapped
        case custom
        case leftHalf
        case rightHalf
        case topHalf
        case bottomHalf
        case topLeft
        case topRight
        case bottomLeft
        case bottomRight
        case maximized

        /// Best-effort state for a layout zone, so arrow keys pressed
        /// after a layout snap transition from the right place. Zones
        /// that are not an exact half/quarter/full-screen are `custom`.
        init(zone: SnapZone) {
            let rect = zone.normalizedRect
            let tolerance: CGFloat = 0.001
            func matches(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> Bool {
                abs(rect.minX - x) < tolerance
                    && abs(rect.minY - y) < tolerance
                    && abs(rect.width - width) < tolerance
                    && abs(rect.height - height) < tolerance
            }
            switch true {
            case matches(0, 0, 1, 1): self = .maximized
            case matches(0, 0, 0.5, 1): self = .leftHalf
            case matches(0.5, 0, 0.5, 1): self = .rightHalf
            case matches(0, 0.5, 1, 0.5): self = .topHalf
            case matches(0, 0, 1, 0.5): self = .bottomHalf
            case matches(0, 0.5, 0.5, 0.5): self = .topLeft
            case matches(0.5, 0.5, 0.5, 0.5): self = .topRight
            case matches(0, 0, 0.5, 0.5): self = .bottomLeft
            case matches(0.5, 0, 0.5, 0.5): self = .bottomRight
            default: self = .custom
            }
        }

        /// The state reached by pressing `direction` from this state, or
        /// `nil` for the two transitions that are not frame changes:
        /// restoring and minimizing (see `TerminalTransition`).
        ///
        /// Mapping (mirroring Windows 11 arrow behavior, simplified to a
        /// single display; crossing to another display is
        /// `moveFocusedToAdjacentScreen(left:)`):
        ///
        /// Left:
        ///   unsnapped/custom/maximized -> left half
        ///   right half -> left half
        ///   left half -> restore
        ///   top-right -> top-left, bottom-right -> bottom-left
        ///   top-left -> left half, bottom-left -> left half
        ///   top half -> top-left, bottom half -> bottom-left
        /// Right: mirror image of Left.
        ///
        /// Up:
        ///   unsnapped/custom -> maximized
        ///   left half -> top-left, right half -> top-right
        ///   bottom-left -> left half, bottom-right -> right half
        ///   top-left/top-right/top half/bottom half/maximized -> maximized
        /// Down:
        ///   maximized -> restore
        ///   top-left -> left half, top-right -> right half
        ///   left half -> bottom-left, right half -> bottom-right
        ///   bottom-left/bottom-right/custom/top half/bottom half -> restore
        ///   unsnapped -> minimize
        ///
        /// So vertically the states form a ladder —
        /// minimized/restored, bottom quarter, half, top quarter,
        /// maximized — and Up/Down walk it one rung at a time, while
        /// Left/Right move between columns and restore when pressed
        /// again against the edge the window already occupies.
        func transition(_ direction: SnapDirection) -> Transition {
            switch direction {
            case .left:
                switch self {
                case .unsnapped, .custom, .maximized, .rightHalf, .topLeft, .bottomLeft:
                    return .state(.leftHalf)
                case .leftHalf:
                    return .restore
                case .topRight, .topHalf:
                    return .state(.topLeft)
                case .bottomRight, .bottomHalf:
                    return .state(.bottomLeft)
                }
            case .right:
                switch self {
                case .unsnapped, .custom, .maximized, .leftHalf, .topRight, .bottomRight:
                    return .state(.rightHalf)
                case .rightHalf:
                    return .restore
                case .topLeft, .topHalf:
                    return .state(.topRight)
                case .bottomLeft, .bottomHalf:
                    return .state(.bottomRight)
                }
            case .up:
                switch self {
                case .leftHalf, .bottomLeft:
                    // Bottom-left first expands to the left half, which
                    // the next Up turns into the top-left quarter.
                    return self == .leftHalf ? .state(.topLeft) : .state(.leftHalf)
                case .rightHalf, .bottomRight:
                    return self == .rightHalf ? .state(.topRight) : .state(.rightHalf)
                case .unsnapped, .custom, .topHalf, .bottomHalf,
                     .topLeft, .topRight, .maximized:
                    return .state(.maximized)
                }
            case .down:
                switch self {
                case .topLeft:
                    return .state(.leftHalf)
                case .topRight:
                    return .state(.rightHalf)
                case .leftHalf:
                    return .state(.bottomLeft)
                case .rightHalf:
                    return .state(.bottomRight)
                case .unsnapped:
                    return .minimize
                case .custom, .topHalf, .bottomHalf,
                     .bottomLeft, .bottomRight, .maximized:
                    return .restore
                }
            }
        }

        enum Transition: Equatable {
            case state(CycleState)
            case restore
            case minimize
        }
    }

    /// Applies one Windows 11 arrow-key press to the focused window,
    /// following the state machine documented on `CycleState`.
    func cycleFocused(_ direction: SnapDirection) {
        let engine = WindowEngine.shared
        guard let window = engine.focusedWindow(), !window.isFullscreen else { return }

        let current = cycleStates[window.id]
            ?? (isSnapped(window.id) ? .custom : .unsnapped)

        switch current.transition(direction) {
        case .restore:
            restore(window)
        case .minimize:
            engine.minimize(window.id)
            cycleStates[window.id] = .unsnapped
        case .state(let next):
            guard let visibleFrame = visibleFrame(for: window, preferredScreen: nil) else { return }
            let target: CGRect
            switch next {
            case .leftHalf:
                target = SnapGeometry.halfFrame(.left, in: visibleFrame, gap: gap)
            case .rightHalf:
                target = SnapGeometry.halfFrame(.right, in: visibleFrame, gap: gap)
            case .topHalf:
                target = SnapGeometry.halfFrame(.up, in: visibleFrame, gap: gap)
            case .bottomHalf:
                target = SnapGeometry.halfFrame(.down, in: visibleFrame, gap: gap)
            case .topLeft:
                target = SnapGeometry.quarterFrame(horizontal: .left, vertical: .up, in: visibleFrame, gap: gap)
            case .topRight:
                target = SnapGeometry.quarterFrame(horizontal: .right, vertical: .up, in: visibleFrame, gap: gap)
            case .bottomLeft:
                target = SnapGeometry.quarterFrame(horizontal: .left, vertical: .down, in: visibleFrame, gap: gap)
            case .bottomRight:
                target = SnapGeometry.quarterFrame(horizontal: .right, vertical: .down, in: visibleFrame, gap: gap)
            case .maximized:
                target = SnapGeometry.maximizedFrame(in: visibleFrame, gap: gap)
            case .unsnapped, .custom:
                // Transitions never produce these states.
                return
            }
            apply(target, to: window, state: next, zoneID: nil, layoutID: nil)
        }
    }

    /// Windows 11 Win+Alt+Up/Down: snap the focused window directly
    /// to the top or bottom half, without cycling through quarters
    /// or maximize the way plain Win+Up/Down does.
    func snapFocused(toHalf direction: SnapDirection) {
        let engine = WindowEngine.shared
        guard direction == .up || direction == .down,
              let window = engine.focusedWindow(), !window.isFullscreen,
              let visibleFrame = visibleFrame(for: window, preferredScreen: nil)
        else { return }
        let target = SnapGeometry.halfFrame(direction, in: visibleFrame, gap: gap)
        apply(target, to: window,
              state: direction == .up ? .topHalf : .bottomHalf,
              zoneID: nil, layoutID: nil)
    }

    /// Windows 11 Win+Shift+Up: stretch the focused window to the
    /// full height of the work area, keeping its x position and
    /// width. The pre-snap restore frame is remembered by `apply`
    /// as usual, so Win+Down (or restore-vertical) undoes it.
    func stretchFocusedVertically() {
        let engine = WindowEngine.shared
        guard let window = engine.focusedWindow(), !window.isFullscreen,
              let visibleFrame = visibleFrame(for: window, preferredScreen: nil)
        else { return }
        let current = engine.freshFrame(for: window.id) ?? window.frame
        let target = CGRect(
            x: current.minX,
            y: visibleFrame.minY + gap,
            width: current.width,
            height: max(0, visibleFrame.height - 2 * gap)
        )
        apply(target, to: window, state: .custom, zoneID: nil, layoutID: nil)
    }

    /// Windows 11 Win+Shift+Down: restore only the vertical size
    /// and position from the remembered pre-snap frame, keeping
    /// the current x position and width. No-op when no restore
    /// frame is remembered (the window was never snapped).
    func restoreFocusedVertically() {
        let engine = WindowEngine.shared
        guard let window = engine.focusedWindow(), !window.isFullscreen,
              let restoreFrame = engine.restoreFrame(for: window.id)
        else { return }
        let current = engine.freshFrame(for: window.id) ?? window.frame
        let target = CGRect(
            x: current.minX,
            y: restoreFrame.minY,
            width: current.width,
            height: restoreFrame.height
        )
        apply(target, to: window, state: .custom, zoneID: nil, layoutID: nil)
    }

    // MARK: - Moving between screens

    /// Moves the focused window to the adjacent screen on the left or
    /// right (screens ordered by their frame's x origin). The window's
    /// position and size are mapped proportionally between the two
    /// screens' visible frames, so a snapped window keeps its snapped
    /// shape and an unsnapped window keeps its relative placement. The
    /// remembered restore frame is mapped along too, so restoring after
    /// the move lands on the new screen. At the outermost screen this is
    /// a no-op (no wraparound), matching Windows 11.
    func moveFocusedToAdjacentScreen(left: Bool) {
        let engine = WindowEngine.shared
        guard let window = engine.focusedWindow(), !window.isFullscreen else { return }

        let screens = NSScreen.screens.sorted {
            ($0.frame.minX, $0.frame.minY) < ($1.frame.minX, $1.frame.minY)
        }
        guard screens.count > 1 else { return }

        let currentScreen = engine.screen(for: window.frame) ?? NSScreen.main
        guard let currentScreen,
              let currentIndex = screens.firstIndex(where: { $0 === currentScreen || $0.frame == currentScreen.frame })
        else { return }

        let targetIndex = left ? currentIndex - 1 : currentIndex + 1
        guard screens.indices.contains(targetIndex) else { return }
        let targetScreen = screens[targetIndex]

        let sourceVisible = currentScreen.visibleFrame
        let targetVisible = targetScreen.visibleFrame
        func mapped(_ frame: CGRect) -> CGRect {
            guard sourceVisible.width > 0, sourceVisible.height > 0 else { return frame }
            return CGRect(
                x: targetVisible.minX
                    + (frame.minX - sourceVisible.minX) / sourceVisible.width * targetVisible.width,
                y: targetVisible.minY
                    + (frame.minY - sourceVisible.minY) / sourceVisible.height * targetVisible.height,
                width: frame.width / sourceVisible.width * targetVisible.width,
                height: frame.height / sourceVisible.height * targetVisible.height
            )
        }

        // `window` came from `focusedWindow()` moments ago, but prefer
        // an exact two-copy re-read over the snapshot, as `apply` does
        // — this used to be a full enumeration walk.
        let currentFrame = engine.freshFrame(for: window.id) ?? window.frame
        let target = mapped(currentFrame)
        guard engine.setFrame(target, for: window.id) else { return }

        if isSnapped(window.id) {
            // Actual frame, not just target: the app may clamp on the
            // new screen (same reasoning as `apply`).
            snappedFrames[window.id] = engine.freshFrame(for: window.id) ?? target
            if let restoreFrame = engine.restoreFrame(for: window.id) {
                engine.rememberRestoreFrame(mapped(restoreFrame), for: window.id)
            }
            NotificationCenter.default.post(
                name: .snapDidComplete,
                object: self,
                userInfo: [SnapUserInfoKeys.windowID: window.id]
            )
        }
        engine.raise(window.id)
    }

    // MARK: - Minimize / show desktop

    /// Minimizes every window except the focused one.
    func minimizeOthers() {
        let engine = WindowEngine.shared
        let focusedID = engine.focusedWindow()?.id
        for window in engine.allWindows()
        where window.id != focusedID && !window.isMinimized && !window.isFullscreen {
            engine.minimize(window.id)
        }
    }

    /// Minimizes every window.
    func minimizeAll() {
        let engine = WindowEngine.shared
        for window in engine.allWindows() where !window.isMinimized && !window.isFullscreen {
            engine.minimize(window.id)
        }
    }

    /// Unminimizes every minimized window.
    func restoreAllMinimized() {
        let engine = WindowEngine.shared
        for window in engine.allWindows() where window.isMinimized {
            engine.unminimize(window.id)
        }
    }

    /// Windows 11 "show desktop" toggle: the first call minimizes all
    /// windows and remembers exactly which ones it minimized; the second
    /// call restores exactly that set (windows minimized by other means
    /// in between are left alone, and windows the user already restored
    /// manually are simply unminimized again, which is harmless).
    func showDesktopToggle() {
        let engine = WindowEngine.shared
        if showDesktopMinimized.isEmpty {
            var minimized: Set<WindowID> = []
            for window in engine.allWindows() where !window.isMinimized && !window.isFullscreen {
                engine.minimize(window.id)
                minimized.insert(window.id)
            }
            showDesktopMinimized = minimized
        } else {
            // One enumeration for the whole existence check. This used
            // to call `window(for:)` per remembered window — a full AX
            // walk of every app, once per window. Same semantics:
            // `allWindows()` is exactly the set `window(for:)` could
            // find (still exists, manageable, not since excluded),
            // and it refreshes the element cache `unminimize` uses.
            let live = Set(engine.allWindows().map(\.id))
            for id in showDesktopMinimized where live.contains(id) {
                engine.unminimize(id)
            }
            showDesktopMinimized = []
        }
    }

    // MARK: - Snap groups

    /// Records a completed snap group: the set of windows placed into
    /// `layout` together. Groups are deduplicated by member set (an
    /// identical set replaces the older entry and moves to the front),
    /// most recent first, capped at 10. Posts `.snapGroupCompleted`.
    func recordGroup(layout: SnapLayout, members: [WindowInfo]) {
        guard !members.isEmpty else { return }

        let memberIDs = members.map(\.id)
        let memberSet = Set(memberIDs)
        groups.removeAll { Set($0.members) == memberSet }

        var memberFrames: [WindowID: CGRect] = [:]
        for member in members where memberFrames[member.id] == nil {
            memberFrames[member.id] = snappedFrames[member.id] ?? member.frame
        }

        let group = SnapGroup(
            id: UUID(),
            layoutID: layout.id,
            layoutName: layout.name,
            members: memberIDs,
            memberTitles: members.map(\.title),
            memberFrames: memberFrames,
            createdAt: Date()
        )
        groups.insert(group, at: 0)
        if groups.count > Self.maxGroups {
            groups.removeLast(groups.count - Self.maxGroups)
        }

        NotificationCenter.default.post(
            name: .snapGroupCompleted,
            object: self,
            userInfo: ["groupID": group.id, SnapUserInfoKeys.layoutID: layout.id]
        )
    }

    /// Brings every member of `group` to the front, unminimizing as
    /// needed and re-applying the frame recorded for each member (when
    /// the group has one), so the arrangement is restored as well as
    /// the stacking order. Members are raised in reverse order so the
    /// first member is raised last and therefore ends up
    /// frontmost/focused, with the rest stacked behind it in group
    /// order. Members whose window no longer exists, or whose app has
    /// since been excluded in settings, are skipped.
    func raiseGroup(_ group: SnapGroup) {
        let engine = WindowEngine.shared
        // One enumeration for all members. This used to call
        // `window(for:)` per member — a full AX walk of every app per
        // member. A single walk keeps the exact semantics (fresh
        // existence + bundle ID for the exclusion check, element cache
        // refreshed for the unminimize/setFrame/raise below) at one
        // walk total; a cached snapshot could not prove a member
        // still exists, and acting on a dead element would make
        // `setFrame` pay its failure walk per dead member.
        let liveByID = Dictionary(
            engine.allWindows().map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first })
        for id in group.members.reversed() {
            guard let window = liveByID[id] else { continue }
            guard !AppSettings.shared.isExcluded(bundleID: window.bundleID) else { continue }
            engine.unminimize(id)
            if let frame = group.memberFrames[id] {
                engine.setFrame(frame, for: id)
            }
            engine.raise(id)
        }
    }

    /// Drops snapped/cycle state and group members for windows that no
    /// longer exist (or are no longer manageable, e.g. their app was
    /// excluded), and drops groups left with fewer than two members.
    /// One full enumeration — deliberately not the cached snapshot,
    /// since pruning against stale data could drop live state or keep
    /// dead state. Call it on cold paths (e.g. menu rebuild), not per
    /// snap.
    func pruneStaleState() {
        let live = Set(WindowEngine.shared.allWindows().map(\.id))

        snappedFrames = snappedFrames.filter { live.contains($0.key) }
        cycleStates = cycleStates.filter { live.contains($0.key) }

        groups = groups.compactMap { group in
            var pruned = group
            let keptIndices = group.members.indices.filter { live.contains(group.members[$0]) }
            pruned.members = keptIndices.map { group.members[$0] }
            pruned.memberTitles = keptIndices.map {
                group.memberTitles.indices.contains($0) ? group.memberTitles[$0] : ""
            }
            pruned.memberFrames = group.memberFrames.filter { live.contains($0.key) }
            return pruned.members.count >= 2 ? pruned : nil
        }
    }

    // MARK: - Internals

    private var gap: CGFloat {
        CGFloat(AppSettings.shared.gapPixels)
    }

    private func visibleFrame(for window: WindowInfo, preferredScreen: NSScreen?) -> CGRect? {
        let screen = preferredScreen
            ?? WindowEngine.shared.screen(for: window.frame)
            ?? NSScreen.main
        return screen?.visibleFrame
    }

    /// Shared tail of `snap` and `cycleFocused`: remembers the restore
    /// frame when none exists yet, applies the frame through the
    /// engine, records the snapped state, and posts
    /// `.snapDidComplete`. Nothing is recorded if the engine fails to
    /// set the frame.
    ///
    /// An existing restore frame is never overwritten: it survives
    /// re-snaps of an already-snapped window and, crucially, a
    /// drag-away unsnap (`restoreForDragAway`) followed by a re-snap,
    /// so `restore(_:)` still returns to the original pre-snap frame.
    /// - Returns: `true` iff the frame was applied.
    @discardableResult
    private func apply(
        _ target: CGRect,
        to window: WindowInfo,
        state: CycleState,
        zoneID: String?,
        layoutID: String?
    ) -> Bool {
        let engine = WindowEngine.shared

        var didRememberRestoreFrame = false
        if engine.restoreFrame(for: window.id) == nil {
            // Remember where the window is right now. `freshFrame`
            // (two attribute copies on the cached element) is exact
            // even when the caller's snapshot is seconds old (flyout /
            // Snap Assist), where a cached snapshot's age relative to
            // the caller's is unknowable — and it replaces what used
            // to be a full AX walk of every app here. Falls back to
            // the caller's snapshot on a cache miss.
            let currentFrame = engine.freshFrame(for: window.id) ?? window.frame
            engine.rememberRestoreFrame(currentFrame, for: window.id)
            didRememberRestoreFrame = true
        }

        guard engine.setFrame(target, for: window.id) else {
            if didRememberRestoreFrame {
                engine.clearRestoreFrame(for: window.id)
            }
            return false
        }

        // Record the frame the window actually ended up with (apps may
        // clamp size/position, which shared-edge resize and drag-away
        // later trust), falling back to the target if the re-read
        // fails. `freshFrame` is two copies on the cached element —
        // worth it for clamp accuracy, ~1000x cheaper than the full
        // enumeration this used to do. It also notes the frame into
        // the engine's cache; on the fallback path, note the target.
        if let actualFrame = engine.freshFrame(for: window.id) {
            snappedFrames[window.id] = actualFrame
        } else {
            snappedFrames[window.id] = target
            engine.noteFrame(target, for: window.id)
        }
        cycleStates[window.id] = state

        // A snapped window comes to the front, like Windows 11.
        // Without this, Snap Assist picks (and flyout snaps of a
        // background window) landed in their zone but stayed buried
        // under whatever was already on top (reported Dec 19, 2026).
        engine.raise(window.id)

        var userInfo: [AnyHashable: Any] = [SnapUserInfoKeys.windowID: window.id]
        if let zoneID { userInfo[SnapUserInfoKeys.zoneID] = zoneID }
        if let layoutID { userInfo[SnapUserInfoKeys.layoutID] = layoutID }
        NotificationCenter.default.post(name: .snapDidComplete, object: self, userInfo: userInfo)
        return true
    }
}
