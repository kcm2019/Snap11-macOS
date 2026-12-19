import AppKit

// MARK: - Hover trigger for the Snap Layouts flyout
//
// Windows 11 shows the snap-layouts flyout when you hover the maximise
// button. macOS gives third-party apps no access to another app's traffic
// lights — there is no API to observe hovering the green button, and the
// button itself is owned and drawn by the window server / owning app.
//
// So this is an honest approximation: watch the global mouse position, and
// when the cursor *dwells* (~450 ms) in the region where the focused
// window's green traffic light normally sits (top-left of the window frame,
// roughly x+52...72, 8...28 pt below the top edge), show the flyout for
// that window. Caveats that follow from the approximation:
//   - Apps with custom title bars / toolbar layouts may put their traffic
//     lights elsewhere (or hide them); the dwell region will then be
//     slightly wrong for those windows.
//   - A window whose top-left corner is covered by another window can
//     still trigger if it is the focused window, since we test against
//     the focused window's frame, not hit-testing.
//   - Full-screen and minimised windows are skipped.
//
// Throttling: mouse-moved events fire constantly, so they are first
// coalesced (only the latest position is handled, at most one handler
// runs at a time), and the focused window (an Accessibility query in
// WindowEngine) is cached. It is refreshed at most once every 250 ms,
// and only when the cursor is near a known green-button region (the
// cached window's, or any window's in the last enumeration snapshot);
// while the cursor is far from every known region the refresh drops
// to once every 2 s, which bounds how stale the cache can be if the
// focused window changed under a stale snapshot. No AX query at all
// happens while a dwell is in progress inside the cached region.

@MainActor
final class HoverTriggerController {
    static let shared = HoverTriggerController()

    /// How long the cursor must rest in the green-button region before the
    /// flyout appears. Matches the Windows 11 hover delay feel.
    private static let dwellInterval: TimeInterval = 0.45
    /// Minimum interval between focused-window (AX) queries while
    /// the cursor is near a known green-button region.
    private static let cacheRefreshInterval: TimeInterval = 0.25
    /// Minimum interval between AX queries while the cursor is far
    /// from every known region. Also the bound on cache staleness:
    /// if the focused window changed in a way the snapshot pre-check
    /// cannot see, a refresh happens at least this often (while the
    /// mouse is moving), after which the dwell can start.
    private static let farRefreshInterval: TimeInterval = 2.0

    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var isRunning = false
    /// Coalesces mouse-moved events between the (non-isolated)
    /// monitor closures and the main actor.
    private let moveCoalescer = MoveCoalescer()

    /// Cached focused window, its green-button region, and when it
    /// was fetched (`systemUptime` seconds; monotonic, no `Date`
    /// allocation per mouse move).
    private var cachedWindow: WindowInfo?
    private var cachedRegion: CGRect?
    private var lastCacheRefresh: TimeInterval = 0

    /// Pending dwell, cancelled if the cursor leaves the region.
    private var dwellTask: Task<Void, Never>?
    /// Window the current dwell is counting towards.
    private var dwellWindow: WindowInfo?
    /// True once the flyout has fired for the current entry into the
    /// region; reset when the cursor leaves, so dismissing the flyout
    /// while still hovering the green button doesn't immediately reopen it.
    private var hasTriggeredForCurrentEntry = false

    private init() {}

    // MARK: Lifecycle

    func start() {
        guard !isRunning else { return }
        isRunning = true

        // Global monitor sees mouse movement over other apps (the normal
        // case: hovering another app's traffic lights). Local monitor
        // covers movement over our own windows/panels.
        //
        // The closures only record the latest position; if a handler
        // is already queued on the main actor, the event is folded
        // into it instead of spawning a Task per mouse move (moves
        // can arrive well above display refresh rate).
        let coalescer = moveCoalescer
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            guard coalescer.offer(NSEvent.mouseLocation) else { return }
            Task { @MainActor [weak self] in
                guard let self, let location = self.moveCoalescer.take() else { return }
                self.mouseMoved(to: location)
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            if coalescer.offer(NSEvent.mouseLocation) {
                Task { @MainActor [weak self] in
                    guard let self, let location = self.moveCoalescer.take() else { return }
                    self.mouseMoved(to: location)
                }
            }
            return event
        }
    }

    func stop() {
        isRunning = false
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
        moveCoalescer.reset()
        cancelDwell()
        cachedWindow = nil
        cachedRegion = nil
        hasTriggeredForCurrentEntry = false
    }

    // MARK: Mouse handling

    private func mouseMoved(to location: CGPoint) {
        guard isRunning else { return }

        guard AppSettings.shared.snapLayoutsHoverEnabled else {
            cancelDwell()
            hasTriggeredForCurrentEntry = false
            return
        }

        // While the flyout is up, hovering does nothing; the flyout owns
        // dismissal (click-away / Esc / picking a zone).
        guard !SnapLayoutsFlyoutController.shared.isVisible else {
            cancelDwell()
            return
        }

        // Fast path: cursor still inside the cached window's green-button
        // region — no AX query needed, just let the dwell run. The
        // dwell timer is not recreated per move: `beginDwellIfNeeded`
        // returns immediately while one is counting for this window,
        // and after the flyout has fired for this entry.
        if let cachedWindow, let cachedRegion, cachedRegion.contains(location) {
            if !hasTriggeredForCurrentEntry, dwellTask == nil {
                beginDwellIfNeeded(for: cachedWindow)
            }
            return
        }

        // Cursor is outside the cached region: any pending dwell is void
        // and the next entry may trigger again.
        cancelDwell()
        hasTriggeredForCurrentEntry = false

        // Refresh the cached focused window, throttled, and only
        // after a cheap geometry pre-check: an AX query is worth it
        // at the fast rate only near a known green-button region.
        let now = ProcessInfo.processInfo.systemUptime
        let sinceRefresh = now - lastCacheRefresh
        guard sinceRefresh >= Self.cacheRefreshInterval else { return }
        if sinceRefresh < Self.farRefreshInterval,
           !isNearKnownGreenRegion(location) {
            return
        }
        lastCacheRefresh = now
        cachedWindow = WindowEngine.shared.focusedWindow()
        cachedRegion = cachedWindow.map { Self.greenButtonRegion(of: $0) }

        if let cachedWindow, let cachedRegion, cachedRegion.contains(location) {
            beginDwellIfNeeded(for: cachedWindow)
        }
    }

    /// Whether `location` is near any green-button region we already
    /// know about, without touching AX: the cached focused window's
    /// region (generously expanded, the cursor is usually heading
    /// for the title bar), or any window in WindowEngine's last
    /// enumeration snapshot, however old — frames there can be
    /// stale, so this only gates the *fast* refresh rate; the
    /// `farRefreshInterval` refresh still bounds staleness.
    private func isNearKnownGreenRegion(_ location: CGPoint) -> Bool {
        if let cachedRegion,
           cachedRegion.insetBy(dx: -120, dy: -60).contains(location) {
            return true
        }
        // Existing snapshot only, never walk (cachedWindows would
        // enumerate if no snapshot existed yet — Checker M2).
        let snapshot = WindowEngine.shared.snapshotIfAny()
        return snapshot.contains {
            Self.greenButtonRegion(of: $0)
                .insetBy(dx: -40, dy: -40)
                .contains(location)
        }
    }

    // MARK: Dwell

    private func beginDwellIfNeeded(for window: WindowInfo) {
        guard !hasTriggeredForCurrentEntry else { return }
        guard !window.isMinimized, !window.isFullscreen else { return }
        // Already counting down for this window — leave the timer alone so
        // small movements inside the region don't restart it.
        if dwellTask != nil, let dwellWindow,
           dwellWindow.pid == window.pid, dwellWindow.frame == window.frame {
            return
        }

        cancelDwell()
        dwellWindow = window
        dwellTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.dwellInterval * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.dwellTask = nil
            self.fireDwell()
        }
    }

    private func cancelDwell() {
        dwellTask?.cancel()
        dwellTask = nil
        dwellWindow = nil
    }

    private func fireDwell() {
        guard isRunning, AppSettings.shared.snapLayoutsHoverEnabled else { return }
        guard !SnapLayoutsFlyoutController.shared.isVisible else { return }
        guard let window = dwellWindow else { return }
        dwellWindow = nil

        // Final sanity checks at fire time: cursor still in the region,
        // and the same window is still focused (one fresh AX query here
        // is fine — it happens once per dwell, not per mouse move).
        guard Self.greenButtonRegion(of: window).contains(NSEvent.mouseLocation) else {
            return
        }
        if let focused = WindowEngine.shared.focusedWindow() {
            cachedWindow = focused
            cachedRegion = Self.greenButtonRegion(of: focused)
            lastCacheRefresh = ProcessInfo.processInfo.systemUptime
            guard focused.pid == window.pid,
                  focused.frame == window.frame,
                  !focused.isMinimized, !focused.isFullscreen else {
                return
            }
            hasTriggeredForCurrentEntry = true
            SnapLayoutsFlyoutController.shared.show(for: focused)
        } else {
            // Focused window vanished between dwell start and fire.
            cachedWindow = nil
            cachedRegion = nil
        }
    }

    // MARK: Geometry

    /// Approximate green traffic-light region in AppKit screen coordinates
    /// (origin bottom-left, y up): the third button sits roughly 52-72 pt
    /// from the window's left edge and 8-28 pt below its top edge in a
    /// standard title bar. This is an approximation of where macOS draws
    /// the button — see the file header for the caveats.
    private static func greenButtonRegion(of window: WindowInfo) -> CGRect {
        let frame = window.frame
        return CGRect(
            x: frame.minX + 52,
            y: frame.maxY - 28,
            width: 20,   // x+52 ... x+72
            height: 20   // top-28 ... top-8
        )
    }
}

/// Latest-position-wins coalescing for mouse-moved events. The
/// monitor closures (not main-actor isolated) `offer` positions;
/// only the first offer while no handler is queued returns `true`,
/// telling the caller to schedule the handler, which `take`s the
/// most recent position. Intermediate positions are dropped — only
/// where the cursor ended up matters for dwell detection.
private final class MoveCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: CGPoint?
    private var scheduled = false

    /// Records `location`; returns whether the caller must schedule
    /// the main-actor handler.
    func offer(_ location: CGPoint) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        pending = location
        if scheduled { return false }
        scheduled = true
        return true
    }

    /// Returns the latest offered position and re-arms scheduling.
    func take() -> CGPoint? {
        lock.lock()
        defer { lock.unlock() }
        scheduled = false
        let location = pending
        pending = nil
        return location
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        pending = nil
        scheduled = false
    }
}
