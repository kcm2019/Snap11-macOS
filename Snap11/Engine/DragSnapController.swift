import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import OSLog

// MARK: - Drag snap + Aero Shake
//
// Observes left-mouse down/dragged/up system-wide with a listen-only
// CGEventTap and layers two Windows 11 behaviours on top of ordinary
// title-bar drags:
//
//   1. Drag snap. Dragging a window's title bar to a screen edge shows
//      the GhostPreview at the half/quarter/maximized frame; releasing
//      there snaps via SnapManager (and chains into Snap Assist for
//      multi-zone layouts). Exception (SPEC §3): the top edge's centre
//      band (middle 40% of the visible frame's width) does NOT
//      maximize and shows no ghost; releasing there opens the Snap
//      Layouts flyout for the dragged window instead. Top corners
//      still quarter and the top edge outside the centre band still
//      maximizes. Dragging a *snapped* window away first
//      restores its pre-snap size under the cursor, keeping the
//      cursor's relative horizontal position in the title bar, as
//      Windows 11 does.
//   2. Aero Shake. Shaking the title bar horizontally (>= 4 direction
//      reversals within 800 ms, each leg > 30 pt, little vertical
//      movement) minimizes every other window on the same screen;
//      shaking again restores exactly the set that was minimized.
//
// The tap is `.listenOnly`: this controller never modifies, delays, or
// swallows an event. The window server performs the actual drag; we
// only watch, show the ghost, and act on release (or, for unsnap and
// shake, mid-drag via WindowEngine's Accessibility calls).
//
// Permissions: a session event tap for mouse events requires the app
// to be Accessibility-trusted (and, on some macOS versions, granted
// Input Monitoring). Tap creation failing is non-fatal: it is logged
// and retried on the next `start()`.
//
// Title-bar detection is an approximation (documented at
// `titleBarWindow(at:in:)`): there is no public API for "the user
// grabbed this window's title bar", so we infer it from the mouse-down
// position relative to a cached window frame.
//
// MARK: Performance design (v1.0.4 jank fix)
//
// The previous shape hopped every tap event through `Task { @MainActor }`,
// so on a busy machine a backlog of stale dragged events queued ahead of
// mouse-up: the ghost lagged the cursor and the snap on release waited
// behind work for points the cursor had already left. Mouse-down also
// paid a full AX enumeration of every app on most clicks
// (`cachedWindows(maxAge: 0.25)`), and mouse-up paid another one
// (`window(for:)`), as did drag-away restore in the fallback path.
//
// The tap's run-loop source is installed on the *main* run loop, so the
// callback already runs on the main thread. It now does only O(1)
// bookkeeping synchronously (plus the mouse-down hit test below) and
// never AX work that can wait:
//
//   - leftMouseDragged with no title-bar session (the overwhelming
//     majority system-wide: text selection, scroll-bar drags, …) is a
//     nil check and return. With a session, the callback updates the
//     drag threshold and feeds the Aero Shake tracker — pure arithmetic
//     on the raw Quartz point, so shake detection sees *every* point,
//     exactly as before — then stores the point as the single pending
//     drag point (latest wins; overwritten points are never processed)
//     and schedules one flush on the main queue if none is pending.
//   - The flush (at most one ever pending) does the deferrable work
//     once per run-loop turn: drag-away unsnap check, snap-target
//     resolution against screen geometry cached at mouse-down, and a
//     ghost show/hide *only if the target zone/frame changed*.
//   - leftMouseUp stores the release point, *cancels* any pending drag
//     point, and schedules the same single flush (or rides the one
//     already scheduled). Release therefore can never queue behind
//     stale drag work: there is at most one pending flush and it
//     processes the release, including the final point's unsnap check,
//     first thing. The callback itself returns immediately, so the
//     mouse-up event's delivery to the dragged app is not blocked
//     behind AX snap calls (a slow listen-only tap callback delays the
//     event stream and risks the tap being disabled by timeout); the
//     snap lands one main-queue turn later, ahead of everything the
//     old Task-per-event backlog would have put in front of it.
//   - Mouse-down hit-tests against WindowEngine's snapshot *however
//     old* (stale-while-revalidate; see `handleMouseDown`) and
//     validates only the hit candidate with a single-element
//     `freshFrame(for:)` read. A deferred, coalesced refresh keeps the
//     snapshot warm off the click path. No full AX walk on clicks.
//   - Mouse-up and drag-away restore use `cachedWindow(for:)` +
//     `freshFrame(for:)` + `noteFrame(_:for:)` instead of
//     `window(for:)`; no full AX walk between release and `setFrame`.
//     (Snap Assist presentation still runs after the snap, as before;
//     whatever it enumerates cannot delay the snap itself.)
//
// Shared contracts used (defined by sibling modules, not redefined):
//   WindowInfo / WindowID / SnapZone / SnapLayout / SnapDirection
//     (Snap11/Core/Contracts.swift; frames AppKit bottom-left origin,
//      normalized rects likewise: top zones have y == 0.5)
//   AppSettings.shared  (dragSnapEnabled, shakeEnabled, gapPixels,
//                        snapAssistEnabled)
//   WindowEngine.shared (cachedWindows(maxAge:), allWindows,
//                        cachedWindow(for:), freshFrame(for:),
//                        noteFrame(_:for:), setFrame(_:for:), minimize,
//                        unminimize, restoreFrame(for:), screen(for:))
//   SnapManager.shared  (snap(_:to:in:on:), restoreForDragAway(_:),
//                        isSnapped(_:), snappedFrames)
//   SnapGeometry        (frame(for:in:gap:), halfFrame, quarterFrame,
//                        maximizedFrame)
//   LayoutCatalog.all   (halves / quarters preferred for drag targets)
//   SnapAssistController.shared.present(layout:filledZoneIDs:screen:excluding:)
//   GhostPreviewController.shared.show(frame:) / hide()
//
// Verified against the landed SnapManager: `isSnapped(_ id:
// WindowID) -> Bool`, `restoreForDragAway(_ window: WindowInfo)`
// (clears snapped state but keeps the original restore frame, so
// re-snapping after a drag-away does not overwrite it with the dragged
// position), and `snap(_ window: WindowInfo, to zone: SnapZone, in
// layout: SnapLayout?, on screen: NSScreen?)`, and
// `SnapAssistController.present(layout: filledZoneIDs: Set<String>,
// screen: NSScreen?, excluding: WindowID?)`. All sibling calls are
// isolated in the "Contract adapters" section at the bottom.

@MainActor
final class DragSnapController {

    static let shared = DragSnapController()

    private let log = Logger(subsystem: "Snap11", category: "DragSnap")

    // MARK: Tuning constants

    /// Height of the strip at the top of a window treated as its title
    /// bar. Standard macOS title bars are ~28 pt; toolbar/tab-bar
    /// windows are taller (see approximation notes below).
    private static let titleBarHeight: CGFloat = 28
    /// Width excluded at the title bar's left end for the traffic-light
    /// buttons (close/minimize/zoom end around x = 68; 80 adds margin).
    private static let trafficLightWidth: CGFloat = 80
    /// Width excluded at the title bar's right end, where the resize
    /// handle lives.
    private static let resizeEdgeWidth: CGFloat = 8
    /// Cursor must come within this distance of a visible-frame edge
    /// to arm a snap zone.
    private static let edgeThreshold: CGFloat = 6
    /// Along an edge, being within this distance of the perpendicular
    /// edge makes it a corner (quarter) instead of a half/maximize.
    private static let cornerBand: CGFloat = 80
    /// Top-centre strip: the middle 40% of the visible frame's width
    /// (i.e. inset 30% from each side). Releasing a title-bar drag in
    /// this band at the top edge opens the Snap Layouts flyout
    /// instead of maximizing (SPEC §3); see `isTopCenterStrip`.
    private static let topCenterBandInsetFraction: CGFloat = 0.30
    /// Movement before a mouse-down counts as a drag at all (clicks,
    /// double-clicks to zoom, etc. must not trigger anything).
    private static let dragThreshold: CGFloat = 4
    /// Movement before a snapped window is unsnapped/restored to its
    /// pre-snap size. Slightly larger than `dragThreshold` so a small
    /// nudge of a snapped window does not resize it.
    private static let unsnapThreshold: CGFloat = 10

    /// `cachedWindows(maxAge:)` age used for the mouse-down hit test.
    /// Capped at 30s (Checker M1): `freshFrame` validation proves the
    /// hit candidate exists and the point is in its title strip, but
    /// not occlusion — with an unbounded age, the first grab after
    /// hours idle could session a covered window and snap it instead
    /// of the covering one actually grabbed. During click activity
    /// the deferred refresh (≤4s cadence) keeps the snapshot younger
    /// than this, so no walk returns to the click path; the only
    /// enumeration is the first click after >30s idle, which is
    /// exactly the click that needs correctness.
    private static let hitTestSnapshotMaxAge: TimeInterval = 30
    /// Deferred snapshot refresh: scheduled this long after a
    /// mouse-down (so it lands after the click/drag it followed, never
    /// during it — it also skips entirely if a drag is in progress),
    /// at most once per `snapshotRefreshMinInterval`, and itself a
    /// no-op cache hit if some other feature enumerated within that
    /// interval. Bounds snapshot staleness during click activity to a
    /// few seconds while keeping the walk off every input path.
    private static let snapshotRefreshDelay: TimeInterval = 0.75
    private static let snapshotRefreshMinInterval: TimeInterval = 4

    // Aero Shake tuning.
    fileprivate static let shakeReversalsRequired = 4
    fileprivate static let shakeWindow: TimeInterval = 0.8
    fileprivate static let shakeMinAmplitude: CGFloat = 30
    fileprivate static let shakeMaxVerticalDrift: CGFloat = 60
    /// After a shake fires, ignore shaking for this long. This is what
    /// makes "keep shaking" restore the windows instead of toggling
    /// them several times a second: the gesture must continue past the
    /// cooldown and produce a fresh set of reversals.
    private static let shakeCooldown: TimeInterval = 0.9

    // MARK: Event tap state

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var isRunning = false

    // MARK: Drag state

    private var session: DragSession?
    /// Windows minimized by the last Aero Shake, awaiting a second
    /// shake to restore. Empty means "not currently shaken".
    private var shakeMinimizedIDs: [WindowID] = []
    private var shakeCooldownUntil: TimeInterval = 0
    /// Timestamp of the last processed event; events that arrive out
    /// of order (only possible on the non-main-thread fallback hop in
    /// the tap callback) are dropped.
    private var lastEventTime: TimeInterval = 0

    // MARK: Coalesced pending work (see header)
    //
    // Invariants: at most one flush is ever scheduled; `pendingDrag`
    // holds only the latest dragged point; `pendingUp` supersedes and
    // cancels `pendingDrag`. All of this is touched only on the main
    // actor, and the tap callback reaches it synchronously on the main
    // thread, so no locking is involved.

    private var pendingFlush: DispatchWorkItem?
    private var pendingDrag: PendingPoint?
    private var pendingUp: PendingPoint?
    /// Shakes detected in the callback whose AX work (minimize/restore
    /// every other window) is deferred to the flush. A queue, not a
    /// slot: if the main queue is blocked past the shake cooldown and
    /// the user shakes again, both toggles must apply, in order.
    private var pendingShakes: [PendingShake] = []

    private var pendingSnapshotRefresh: DispatchWorkItem?
    private var lastSnapshotRefreshScheduledAt: TimeInterval = 0

    /// Layout/zone resolution cache keyed by normalized rect (each
    /// drag-target variant — two halves, four quarters, maximized —
    /// has a unique rect). `layoutAndZone` otherwise scans and sorts
    /// LayoutCatalog on every call; with the target-unchanged guard it
    /// now runs only on zone changes, and this makes even those a
    /// dictionary lookup after the first drag.
    private static var layoutZoneCache: [CGRect: (SnapLayout, SnapZone)] = [:]

    private init() {}

    // MARK: - Lifecycle

    /// Starts observing mouse drags. Idempotent. If tap creation fails
    /// (typically missing Accessibility / Input Monitoring permission)
    /// the failure is logged and creation is retried on the next call,
    /// so the app can simply call `start()` again after the user
    /// grants permission.
    func start() {
        guard !isRunning else { return }
        isRunning = true

        if eventTap == nil {
            createEventTap()
        }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: true)
            log.info("DragSnap event tap enabled")
            // Prime WindowEngine's snapshot off the click path so the
            // first title-bar grab does not pay the one enumeration
            // `cachedWindows` performs when no snapshot exists yet.
            scheduleSnapshotRefresh(
                delay: 0.1, force: true,
                now: ProcessInfo.processInfo.systemUptime
            )
        } else {
            // Stay "running" with no tap: a later start() after a
            // stop(), or the permission-grant flow calling start()
            // again, retries creation. (start() is idempotent, so
            // reset the flag to allow that retry.)
            isRunning = false
            log.error("""
                DragSnap event tap creation failed. Accessibility trusted: \
                \(AXIsProcessTrusted(), privacy: .public). Drag snap and \
                Aero Shake are inactive until start() succeeds.
                """)
        }
    }

    /// Stops observing, hides the ghost, abandons any in-progress
    /// drag, and restores any windows Aero Shake minimized (so
    /// disabling the feature never strands windows in the Dock).
    func stop() {
        isRunning = false
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            self.runLoopSource = nil
        }
        if let eventTap {
            CFMachPortInvalidate(eventTap)
            self.eventTap = nil
            dragSnapTapBox.tap = nil
        }
        pendingFlush?.cancel()
        pendingFlush = nil
        pendingDrag = nil
        pendingUp = nil
        pendingShakes = []
        pendingSnapshotRefresh?.cancel()
        pendingSnapshotRefresh = nil
        session = nil
        GhostPreviewController.shared.hide()
        restoreShakeMinimizedWindows()
    }

    private func createEventTap() {
        let mask: CGEventMask =
            (CGEventMask(1) << CGEventMask(CGEventType.leftMouseDown.rawValue)) |
            (CGEventMask(1) << CGEventMask(CGEventType.leftMouseDragged.rawValue)) |
            (CGEventMask(1) << CGEventMask(CGEventType.leftMouseUp.rawValue))

        // Listen-only: we observe the drag, the window server performs
        // it. No refcon is needed — the callback reaches the singleton
        // through a global box (see below), which also lets it
        // re-enable the tap if the system disables it. The source is
        // added to the main run loop, which is what makes the
        // callback's synchronous main-actor entry sound.
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: dragSnapEventTapCallback,
            userInfo: nil
        ) else {
            return
        }
        guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            CFMachPortInvalidate(tap)
            return
        }
        eventTap = tap
        runLoopSource = source
        dragSnapTapBox.tap = tap
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    // MARK: - Event handling (main actor, from the tap callback)
    //
    // Everything in this section runs synchronously inside the tap
    // callback on the main thread and is kept O(1) / allocation-light:
    // no AX walks, no NSScreen.screens, no coordinate conversion for
    // dragged/up (points stay in Quartz coordinates until the flush;
    // distances and shake arithmetic are identical in either space).
    // The one exception is mouse-down's candidate validation, a single
    // `freshFrame` read, only when the snapshot hit-tests a title bar.

    /// Entry point from the C callback. `quartzPoint` is in Quartz
    /// coordinates (top-left origin, y down) as delivered by CGEvent.
    fileprivate func handle(type: CGEventType, quartzPoint: CGPoint, time: TimeInterval) {
        // Drop anything out of order so a stale event cannot resurrect
        // a session after mouse-up. (With synchronous delivery this
        // only guards the callback's non-main-thread fallback hop.)
        // Mouse-down always resets state regardless.
        if type != .leftMouseDown, time < lastEventTime { return }
        lastEventTime = max(lastEventTime, time)

        switch type {
        case .leftMouseDown:
            handleMouseDown(quartzPoint: quartzPoint, time: time)
        case .leftMouseDragged:
            handleMouseDragged(quartzPoint: quartzPoint, time: time)
        case .leftMouseUp:
            handleMouseUp(quartzPoint: quartzPoint, time: time)
        default:
            break
        }
    }

    private func handleMouseDown(quartzPoint: CGPoint, time: TimeInterval) {
        // Burst guard: if a previous release/shake is still pending
        // (the main queue has not turned since it was stored — the
        // machine was busy enough that down/up/down arrived back to
        // back), apply it now, in order, before this down abandons
        // the session it belongs to. In normal use the flush has long
        // since run and this is two nil/empty checks.
        if pendingUp != nil || !pendingShakes.isEmpty {
            pendingFlush?.cancel()
            pendingFlush = nil
            processPending()
        }
        pendingDrag = nil
        // A fresh down abandons any previous session (missed mouse-up,
        // e.g. the tap was disabled mid-drag).
        session = nil
        GhostPreviewController.shared.hide()

        let settings = AppSettings.shared
        guard settings.dragSnapEnabled || settings.shakeEnabled else { return }

        // Keep the snapshot warm for the *next* click, off this
        // click's path (see scheduleSnapshotRefresh).
        scheduleSnapshotRefresh(delay: Self.snapshotRefreshDelay, now: time)

        // Title-bar hit-testing at mouse-down. This runs on *every*
        // left mouse-down system-wide, so it must never enumerate:
        // the previous `cachedWindows(maxAge: 0.25)` paid a full AX
        // walk of every app on most clicks, blocking the main thread
        // (and therefore this tap's dragged/up delivery) before the
        // drag even started.
        //
        // Instead: hit-test against the snapshot however old it is,
        // then validate the one hit candidate with `freshFrame` (a
        // single-element AX read). The candidate is accepted only if
        // the window still exists and the click point is still inside
        // its *fresh* title-bar strip, and the session is built from
        // the fresh frame — so a window that moved or closed since
        // the snapshot cannot be snapped by mistake. Residual risks,
        // both bounded by the deferred refresh keeping the snapshot
        // seconds old during click activity:
        //   - Miss: a window opened/moved into place since the
        //     snapshot is not in it (or fails validation), so no
        //     session starts and that one drag behaves stock. The
        //     refresh scheduled above makes the next attempt work.
        //   - Occlusion change: another window moved over the
        //     candidate's title bar since the snapshot, so the click
        //     really went to the covering window while the candidate
        //     still validates. Requires a window to have been moved
        //     over this title bar within the snapshot's age and then
        //     dragged to an edge; the refresh cadence keeps that
        //     window small.
        // An AX hit-test (AXUIElementCopyElementAtPosition + walk to
        // the window) would fix occlusion properly, but was rejected
        // as the riskier change untested: the WindowID it yields
        // depends on CFHash identity matching WindowEngine's
        // enumeration, the element would not be in WindowEngine's
        // cache (so setFrame would walk anyway), and element-at-point
        // behaviour over custom title bars/toolbars varies by app.
        //
        // CGEvent locations are Quartz coordinates — the same space
        // AX uses — so CoordinateConverter's AX->AppKit flip applies
        // as-is. Once per click; dragged/up convert in the flush
        // against the session's cached pivot instead of re-reading
        // NSScreen.screens per event.
        let point = CoordinateConverter.appKitPoint(fromAX: quartzPoint)
        let windows = WindowEngine.shared.cachedWindows(maxAge: Self.hitTestSnapshotMaxAge)
        guard let candidate = Self.titleBarWindow(at: point, in: windows),
              let freshFrame = WindowEngine.shared.freshFrame(for: candidate.id),
              Self.isTitleBarPoint(point, in: freshFrame)
        else { return }

        var window = candidate
        window.frame = freshFrame
        WindowEngine.shared.noteFrame(freshFrame, for: candidate.id)

        // Cache everything the drag path needs, once per title-bar
        // grab: screen frames/visibleFrames, gap, feature flags, and
        // the coordinate-flip pivot. Screens or settings changing
        // mid-drag is negligible, and using one consistent snapshot
        // keeps the ghost frame and the release snap in agreement.
        let screens = NSScreen.screens.map {
            CachedScreen(screen: $0, frame: $0.frame, visibleFrame: $0.visibleFrame)
        }
        let proportion = freshFrame.width > 0
            ? (point.x - freshFrame.minX) / freshFrame.width
            : 0.5
        session = DragSession(
            window: window,
            startPoint: point,
            startQuartzPoint: quartzPoint,
            grabProportionX: min(max(proportion, 0), 1),
            grabTopOffset: freshFrame.maxY - point.y,
            wasSnapped: isSnapped(window.id),
            screens: screens,
            gap: CGFloat(settings.gapPixels),
            dragSnapEnabled: settings.dragSnapEnabled,
            shakeEnabled: settings.shakeEnabled,
            snapAssistEnabled: settings.snapAssistEnabled,
            primaryScreenHeight: screens.first?.frame.height ?? 0,
            shake: ShakeTracker(startPoint: quartzPoint)
        )
    }

    private func handleMouseDragged(quartzPoint: CGPoint, time: TimeInterval) {
        // No session (not a title-bar drag) or release already stored:
        // the common system-wide case, and it costs a nil check.
        guard var session, pendingUp == nil else { return }
        defer { self.session = session }

        if !session.isDragging {
            guard hypot(quartzPoint.x - session.startQuartzPoint.x,
                        quartzPoint.y - session.startQuartzPoint.y) >= Self.dragThreshold
            else { return }
            session.isDragging = true
        }

        // Aero Shake first: it is independent of edge snapping, and a
        // shake near an edge should minimize/restore, not snap. The
        // tracker is fed every point here, synchronously, so
        // coalescing the ghost work cannot lose shake extremes; only
        // the AX minimize/restore is deferred to the flush. Cooldown
        // and tracker reset also happen now, so points arriving before
        // the flush are gated/reset exactly as if the shake had been
        // performed inline.
        if session.shakeEnabled, time >= shakeCooldownUntil {
            if session.shake.update(point: quartzPoint, time: time) {
                shakeCooldownUntil = time + Self.shakeCooldown
                session.shake = ShakeTracker(startPoint: quartzPoint)
                pendingShakes.append(PendingShake(window: session.window, time: time))
                scheduleFlush()
                return
            }
        }

        guard session.dragSnapEnabled else { return }
        // Latest point wins; any previously stored point is discarded
        // unprocessed. At most one flush is ever scheduled.
        pendingDrag = PendingPoint(quartzPoint: quartzPoint, time: time)
        scheduleFlush()
    }

    private func handleMouseUp(quartzPoint: CGPoint, time: TimeInterval) {
        guard let session, pendingUp == nil else { return }

        // Plain click (never crossed the drag threshold): nothing was
        // shown or armed; clear synchronously, no flush needed.
        guard session.isDragging else {
            self.session = nil
            pendingDrag = nil
            GhostPreviewController.shared.hide()
            return
        }

        // Store the release and cancel any pending drag work. The
        // flush — already scheduled if a drag point was pending, so
        // release adds no extra hop in that case — processes the
        // release first thing (see processPending). Nothing stale can
        // be queued ahead of it.
        pendingUp = PendingPoint(quartzPoint: quartzPoint, time: time)
        pendingDrag = nil
        scheduleFlush()
    }

    // MARK: - Coalesced flush (main queue, once per run-loop turn)

    private func scheduleFlush() {
        guard pendingFlush == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            // Scheduled on the main queue, so main-actor isolation
            // holds; assume it explicitly.
            MainActor.assumeIsolated {
                guard let self else { return }
                self.flushPending()
            }
        }
        pendingFlush = item
        DispatchQueue.main.async(execute: item)
    }

    private func flushPending() {
        pendingFlush = nil
        processPending()
    }

    /// Applies pending work in event order: shakes first (they were
    /// detected on dragged events), then the release if one is stored
    /// (pending drag was already cancelled by mouse-up), else the
    /// latest drag point.
    private func processPending() {
        if !pendingShakes.isEmpty {
            let shakes = pendingShakes
            pendingShakes = []
            for shake in shakes {
                performShake(draggedWindow: shake.window, time: shake.time)
            }
        }
        if let up = pendingUp {
            pendingUp = nil
            pendingDrag = nil
            processMouseUp(quartzPoint: up.quartzPoint, time: up.time)
            return
        }
        if let drag = pendingDrag {
            pendingDrag = nil
            processDragged(quartzPoint: drag.quartzPoint, time: drag.time)
        }
    }

    /// Deferrable per-drag work, run at most once per run-loop turn
    /// with the latest point: drag-away unsnap, then ghost target.
    private func processDragged(quartzPoint: CGPoint, time: TimeInterval) {
        guard var session, session.isDragging, session.dragSnapEnabled else { return }
        let point = Self.appKitPoint(fromQuartz: quartzPoint, session: session)

        // Unsnap-on-drag-away: restore pre-snap size under cursor.
        if session.wasSnapped, !session.didRestoreSize,
           hypot(point.x - session.startPoint.x,
                 point.y - session.startPoint.y) >= Self.unsnapThreshold {
            restoreSizeUnderCursor(session: &session, cursor: point)
        }

        // snapTarget returns nil in the top-centre strip, so no ghost
        // is shown there — deliberately: that band is not a snap
        // zone, releasing there opens the Snap Layouts flyout
        // (processMouseUp), and a maximized ghost would promise the
        // wrong outcome.
        let target = snapTarget(at: point, screens: session.screens, gap: session.gap)

        // Target unchanged (the common case while held against an
        // edge, and while dragging through the screen interior with no
        // target): no ghost call, no redraw, nothing.
        guard !Self.targetsEqual(target, session.currentTarget) else {
            self.session = session
            return
        }
        session.currentTarget = target
        self.session = session
        if let target {
            GhostPreviewController.shared.show(frame: target.ghostFrame)
        } else {
            GhostPreviewController.shared.hide()
        }
    }

    /// Release handling. Runs in the first flush after the mouse-up
    /// callback, with all pending drag work already cancelled. Work
    /// between release and `setFrame`: ghost hide (state-guarded),
    /// optional drag-away restore (below), snap-target arithmetic
    /// against cached screens, one `freshFrame` read, then
    /// SnapManager.snap. No AX enumeration, no timers, no debounce.
    private func processMouseUp(quartzPoint: CGPoint, time: TimeInterval) {
        guard var session else { return }
        self.session = nil
        GhostPreviewController.shared.hide()

        guard session.isDragging, session.dragSnapEnabled else { return }
        let point = Self.appKitPoint(fromQuartz: quartzPoint, session: session)

        // Final-point unsnap: if the drag-away threshold was crossed
        // but the coalesced drag flush never ran before release (fast
        // flick, busy main queue), apply the restore now, exactly as
        // the queued dragged event would have before mouse-up in the
        // old shape. Without this, a snapped window flicked away and
        // released would stay snapped-size and marked snapped.
        if session.wasSnapped, !session.didRestoreSize,
           hypot(point.x - session.startPoint.x,
                 point.y - session.startPoint.y) >= Self.unsnapThreshold {
            restoreSizeUnderCursor(session: &session, cursor: point)
        }

        // Top-centre strip (SPEC §3): releasing in the middle 40% of
        // the top edge opens the Snap Layouts flyout for the dragged
        // window instead of maximizing. Checked before snapTarget
        // (which also excludes the band, so no ghost was shown); the
        // ghost is already hidden above, and the flyout is shown only
        // now, after the drag has ended. The window's frame is
        // refreshed with a single-element read so the flyout anchors
        // to where the window was actually dropped, not its
        // mouse-down frame — no full enumeration.
        if Self.isTopCenterStrip(at: point, screens: session.screens) {
            SnapLayoutsFlyoutController.shared.show(for: refreshedWindow(for: session))
            return
        }

        // Recompute at the release point rather than trusting the last
        // dragged event: the cursor may have left the zone since.
        guard let target = snapTarget(at: point, screens: session.screens, gap: session.gap)
        else { return }

        let window = refreshedWindow(for: session)
        snap(window, to: target.zone, in: target.layout, on: target.screen)

        if session.snapAssistEnabled, target.layout.zones.count > 1 {
            presentSnapAssist(
                layout: target.layout,
                filledZoneIDs: [target.zone.id],
                screen: target.screen,
                excluding: window.id
            )
        }
    }

    /// The dragged window with its frame refreshed by a single-element
    /// read (and the snapshot updated to match), replacing the old
    /// `window(for:)` full enumeration on the release path. Falls back
    /// to the cached/session copy if the window no longer answers.
    private func refreshedWindow(for session: DragSession) -> WindowInfo {
        var window = WindowEngine.shared.cachedWindow(for: session.window.id)
            ?? session.window
        if let freshFrame = WindowEngine.shared.freshFrame(for: session.window.id) {
            window.frame = freshFrame
            WindowEngine.shared.noteFrame(freshFrame, for: session.window.id)
        }
        return window
    }

    /// Quartz -> AppKit using the pivot cached at mouse-down.
    /// CoordinateConverter.appKitPoint(fromAX:) is exactly
    /// `(x, primaryScreenHeight - y)`; caching the pivot avoids its
    /// `NSScreen.screens` read on every drag flush. The pivot cannot
    /// change meaningfully mid-drag (display reconfiguration during a
    /// title-bar drag is negligible, and the session's cached screens
    /// already commit us to mouse-down geometry).
    private static func appKitPoint(fromQuartz quartzPoint: CGPoint,
                                    session: DragSession) -> CGPoint {
        CGPoint(x: quartzPoint.x, y: session.primaryScreenHeight - quartzPoint.y)
    }

    private static func targetsEqual(_ lhs: SnapTarget?, _ rhs: SnapTarget?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (lhs?, rhs?):
            return lhs.kind == rhs.kind
                && lhs.normalizedRect == rhs.normalizedRect
                && lhs.ghostFrame == rhs.ghostFrame
                && lhs.screen === rhs.screen
        default:
            return false
        }
    }

    // MARK: - Deferred snapshot refresh

    /// Schedules the stale-while-revalidate refresh described at
    /// `handleMouseDown`. Coalesced (one pending at a time), rate
    /// limited, and skipped if a drag is in progress when it fires —
    /// the walk must never land mid-drag. The refresh itself is
    /// `cachedWindows(maxAge: snapshotRefreshMinInterval)`: a no-op if
    /// another feature enumerated recently, one walk otherwise.
    private func scheduleSnapshotRefresh(delay: TimeInterval,
                                         force: Bool = false,
                                         now: TimeInterval) {
        guard pendingSnapshotRefresh == nil else { return }
        guard force || now - lastSnapshotRefreshScheduledAt >= Self.snapshotRefreshMinInterval
        else { return }
        lastSnapshotRefreshScheduledAt = now
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingSnapshotRefresh = nil
                guard self.session == nil, self.pendingUp == nil else {
                    // Drag in progress: do not walk now, and do not
                    // let the rate limiter suppress the next attempt.
                    self.lastSnapshotRefreshScheduledAt = 0
                    return
                }
                _ = WindowEngine.shared.cachedWindows(
                    maxAge: Self.snapshotRefreshMinInterval
                )
            }
        }
        pendingSnapshotRefresh = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: - Title-bar detection (approximation)

    /// Whether `point` lies in the assumed title-bar strip of a window
    /// with `frame`: top 28 pt, excluding the leftmost 80 pt (traffic
    /// lights) and rightmost 8 pt (resize handle), and only for
    /// windows large enough to have such a strip.
    private static func isTitleBarPoint(_ point: CGPoint, in frame: CGRect) -> Bool {
        guard frame.width > trafficLightWidth + 40, frame.height > titleBarHeight else {
            return false
        }
        return point.x > frame.minX + trafficLightWidth
            && point.x < frame.maxX - resizeEdgeWidth
            && point.y >= frame.maxY - titleBarHeight
            && point.y <= frame.maxY
    }

    /// Finds the window whose title bar contains `point`, if any.
    ///
    /// Approximation, and its known failure modes:
    /// - The title bar is assumed to be the top 28 pt of the window,
    ///   excluding the leftmost 80 pt (traffic lights) and rightmost
    ///   8 pt (resize handle). Windows with tall toolbars/tab bars
    ///   have a larger draggable area than this; dragging those lower
    ///   parts will not snap/shake. Conversely, controls sitting in
    ///   the top 28 pt (toolbar buttons, search fields) are treated
    ///   as title bar: dragging from them can arm the ghost, though a
    ///   snap still requires releasing at a screen edge, and a shake
    ///   requires deliberate oscillation.
    /// - Enumeration order is per-application, not z-order, so
    ///   occlusion is inferred: a focused candidate wins; otherwise a
    ///   candidate whose title bar is not covered by any other window
    ///   wins; ties break to the smallest window. Dragging a covered
    ///   background title bar (impossible with a real mouse — the
    ///   covering window gets the click) therefore cannot start a
    ///   session for the wrong window in the common cases.
    ///
    /// Minimized/fullscreen windows are excluded here (previously the
    /// caller pre-filtered the snapshot, allocating a copy on every
    /// click; the checks are now inline).
    private static func titleBarWindow(at point: CGPoint, in windows: [WindowInfo]) -> WindowInfo? {
        let candidates = windows.filter { window in
            !window.isMinimized && !window.isFullscreen
                && isTitleBarPoint(point, in: window.frame)
        }
        guard !candidates.isEmpty else { return nil }

        if let focused = candidates.first(where: { $0.isFocused }) {
            return focused
        }
        let uncovered = candidates.filter { candidate in
            !windows.contains { other in
                other.id != candidate.id
                    && !other.isMinimized && !other.isFullscreen
                    && other.frame.contains(point)
            }
        }
        let pool = uncovered.isEmpty ? candidates : uncovered
        return pool.min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    // MARK: - Unsnap on drag-away

    /// Restores a snapped window to its pre-snap size, positioned so
    /// the cursor keeps the same relative horizontal position in the
    /// title bar and the same distance below the top edge (Windows 11
    /// behaviour). Runs once per drag.
    ///
    /// Note the window server is simultaneously performing the user's
    /// drag; resizing via Accessibility mid-drag is what every macOS
    /// tiling utility does here, but some apps may jitter or clamp
    /// the size, in which case the cursor proportion is approximate.
    private func restoreSizeUnderCursor(session: inout DragSession, cursor: CGPoint) {
        session.didRestoreSize = true
        let id = session.window.id

        // Capture the pre-snap size before restoring.
        let preSnapFrame = WindowEngine.shared.restoreFrame(for: id)
        // Clears SnapManager's snapped state but — unlike restore() —
        // keeps the original restore frame on record, so if this same
        // drag re-snaps the window, the eventual restore still returns
        // to the true pre-snap frame rather than wherever the window
        // was dragged. We immediately reposition under the cursor
        // below.
        restoreSnappedForDragAway(session.window)

        // Pre-snap size from the restore frame; fallbacks are a
        // single-element read, then the mouse-down frame — never the
        // old `window(for:)` full enumeration.
        let restoredSize = preSnapFrame?.size
            ?? WindowEngine.shared.freshFrame(for: id)?.size
            ?? session.window.frame.size
        guard restoredSize.width > 0, restoredSize.height > 0 else { return }
        // Already the right size (e.g. snapped frame == pre-snap
        // frame): the window server's own drag is enough.
        if abs(restoredSize.width - session.window.frame.width) < 1,
           abs(restoredSize.height - session.window.frame.height) < 1 {
            return
        }

        let frame = CGRect(
            x: cursor.x - session.grabProportionX * restoredSize.width,
            y: (cursor.y + session.grabTopOffset) - restoredSize.height,
            width: restoredSize.width,
            height: restoredSize.height
        )
        // setFrame already notes the clamp-corrected actual frame;
        // noting the requested frame here would overwrite it with
        // the unclamped target (Checker minor).
        _ = WindowEngine.shared.setFrame(frame, for: id)
    }

    // MARK: - Edge detection
    //
    // Pure arithmetic against the session's cached screens/gap: no
    // NSScreen.screens, no AppSettings reads, no allocation beyond the
    // returned target (layout/zone come from the static cache).

    /// Resolves the cursor position to a snap target, if it is in an
    /// edge/corner zone of some screen.
    ///
    /// Zones are measured against `visibleFrame` (menu bar / Dock
    /// excluded): pushing the cursor into the menu bar counts as
    /// "top", and a side Dock moves that side's edge to the Dock's
    /// inner boundary. Corners (within `cornerBand` of the
    /// perpendicular edge) take precedence over halves/maximize.
    /// The bottom edge alone does nothing, matching Windows 11.
    /// The top edge's centre band (middle 40% of the visible width)
    /// is not a snap target at all — it is the Snap Layouts flyout
    /// strip (`isTopCenterStrip`), so it returns nil here (no
    /// maximize, no ghost); top corners still quarter because the
    /// left/right branch is checked first, and the top edge outside
    /// the centre band still maximizes.
    ///
    /// Multi-monitor caveat: at a shared internal edge the cursor
    /// normally crosses into the neighbouring screen, so the 6 pt
    /// band is hard to hit except by approaching slowly; outer edges
    /// (where the cursor stops) work reliably. This matches the
    /// behaviour of comparable macOS utilities.
    private func snapTarget(at point: CGPoint,
                            screens: [CachedScreen],
                            gap: CGFloat) -> SnapTarget? {
        guard let cached = Self.screen(containing: point, in: screens) else { return nil }
        let visible = cached.visibleFrame

        let nearLeft = point.x <= visible.minX + Self.edgeThreshold
        let nearRight = point.x >= visible.maxX - Self.edgeThreshold
        let nearTop = point.y >= visible.maxY - Self.edgeThreshold
        let inTopBand = point.y >= visible.maxY - Self.cornerBand
        let inBottomBand = point.y <= visible.minY + Self.cornerBand

        let kind: SnapTarget.Kind
        let normalized: CGRect
        let ghostFrame: CGRect

        if nearLeft || nearRight {
            let horizontal: SnapDirection = nearLeft ? .left : .right
            if inTopBand || inBottomBand {
                let vertical: SnapDirection = inTopBand ? .up : .down
                kind = .quarter
                normalized = CGRect(
                    x: nearLeft ? 0 : 0.5,
                    y: inTopBand ? 0.5 : 0,
                    width: 0.5, height: 0.5
                )
                ghostFrame = SnapGeometry.quarterFrame(
                    horizontal: horizontal, vertical: vertical,
                    in: visible, gap: gap
                )
            } else {
                kind = .half
                normalized = CGRect(x: nearLeft ? 0 : 0.5, y: 0, width: 0.5, height: 1)
                ghostFrame = SnapGeometry.halfFrame(horizontal, in: visible, gap: gap)
            }
        } else if nearTop {
            // Top-centre strip: flyout territory, not maximize.
            guard !Self.isTopCenterBand(point, in: visible) else { return nil }
            kind = .maximized
            normalized = CGRect(x: 0, y: 0, width: 1, height: 1)
            ghostFrame = SnapGeometry.maximizedFrame(in: visible, gap: gap)
        } else {
            return nil
        }

        let (layout, zone) = Self.layoutAndZone(kind: kind, normalizedRect: normalized)
        return SnapTarget(
            kind: kind, normalizedRect: normalized, layout: layout, zone: zone,
            screen: cached.screen, ghostFrame: ghostFrame
        )
    }

    /// Whether `point` is in the top-centre strip of some screen:
    /// within `edgeThreshold` of the visible frame's top edge and in
    /// the middle 40% of its width. Releasing a drag here opens the
    /// Snap Layouts flyout instead of maximizing (SPEC §3).
    private static func isTopCenterStrip(at point: CGPoint,
                                         screens: [CachedScreen]) -> Bool {
        guard let cached = screen(containing: point, in: screens) else { return false }
        let visible = cached.visibleFrame
        guard point.y >= visible.maxY - edgeThreshold else { return false }
        // Corners win: a point at the extreme left/right edge is a
        // quarter target, never the flyout strip. (On any real
        // display the centre band is far from those edges; this
        // only matters for pathologically narrow visible frames.)
        guard point.x > visible.minX + edgeThreshold,
              point.x < visible.maxX - edgeThreshold
        else { return false }
        return isTopCenterBand(point, in: visible)
    }

    /// The horizontal centre-band test alone (middle 40% of the
    /// visible width), for callers that have already established
    /// the point is at the top edge.
    private static func isTopCenterBand(_ point: CGPoint, in visible: CGRect) -> Bool {
        let inset = visible.width * topCenterBandInsetFraction
        return point.x >= visible.minX + inset
            && point.x <= visible.maxX - inset
    }

    /// Picks the catalog layout/zone matching a drag target so Snap
    /// Assist can chain into the remaining zones: halves use the 50/50
    /// layout, quarters the 2x2. (Rect-matching alone would be
    /// ambiguous — e.g. a top-right quarter also exists in
    /// main-plus-stacked.) Maximized has no multi-zone layout, so it
    /// gets a synthetic single-zone layout. Falls back to any catalog
    /// layout containing an equal zone, then to a synthetic layout.
    /// Results are cached by normalized rect (see `layoutZoneCache`);
    /// LayoutCatalog is static, so the cache never invalidates.
    private static func layoutAndZone(
        kind: SnapTarget.Kind,
        normalizedRect: CGRect
    ) -> (SnapLayout, SnapZone) {
        if let cached = layoutZoneCache[normalizedRect] {
            return cached
        }

        let preferredID: String?
        switch kind {
        case .half: preferredID = "halves"
        case .quarter: preferredID = "quarters"
        case .maximized: preferredID = nil
        }

        func matchingZone(in layout: SnapLayout) -> SnapZone? {
            layout.zones.first { zone in
                let rect = zone.normalizedRect
                let tolerance: CGFloat = 0.01
                return abs(rect.minX - normalizedRect.minX) < tolerance
                    && abs(rect.minY - normalizedRect.minY) < tolerance
                    && abs(rect.width - normalizedRect.width) < tolerance
                    && abs(rect.height - normalizedRect.height) < tolerance
            }
        }

        if let preferredID,
           let layout = LayoutCatalog.all.first(where: { $0.id == preferredID }),
           let zone = matchingZone(in: layout) {
            layoutZoneCache[normalizedRect] = (layout, zone)
            return (layout, zone)
        }
        // Fewest zones first, so a half prefers a 2-zone layout over a
        // 3-zone layout that happens to contain the same rect.
        for layout in LayoutCatalog.all.sorted(by: { $0.zones.count < $1.zones.count }) {
            if let zone = matchingZone(in: layout) {
                layoutZoneCache[normalizedRect] = (layout, zone)
                return (layout, zone)
            }
        }
        let zone = SnapZone(id: "drag-\(kind)", normalizedRect: normalizedRect)
        let layout = SnapLayout(id: "drag-\(kind)", name: "Drag snap", zones: [zone])
        layoutZoneCache[normalizedRect] = (layout, zone)
        return (layout, zone)
    }

    /// The cached screen whose frame contains `point`, else the
    /// nearest screen (cursor in a gap between displays of different
    /// sizes).
    private static func screen(containing point: CGPoint,
                               in screens: [CachedScreen]) -> CachedScreen? {
        if let cached = screens.first(where: { $0.frame.contains(point) }) {
            return cached
        }
        return screens.min { lhs, rhs in
            distance(from: point, to: lhs.frame) < distance(from: point, to: rhs.frame)
        }
    }

    private static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return hypot(dx, dy)
    }

    // MARK: - Aero Shake

    /// Applies a shake detected in the tap callback (cooldown and
    /// tracker reset already happened there): toggles the shaken
    /// state. First shake minimizes every other window *on the same
    /// screen as the dragged window* (windows on other displays are
    /// left alone) and remembers the set; second shake restores
    /// exactly that set (windows the user minimized/restored by hand
    /// in the meantime are simply unminimized again / left alone).
    ///
    /// This still enumerates (`allWindows()`) — deliberately: it is a
    /// rare, deliberate gesture, it needs the freshest window set to
    /// minimize/restore correctly, and it now runs in the flush, off
    /// the event-delivery path.
    private func performShake(draggedWindow: WindowInfo, time: TimeInterval) {
        GhostPreviewController.shared.hide()
        session?.currentTarget = nil

        if shakeMinimizedIDs.isEmpty {
            let windows = WindowEngine.shared.allWindows()
            // The dragged window has moved since mouse-down; use its
            // current frame to pick the screen, falling back to the
            // mouse-down frame if it vanished from enumeration.
            let draggedFrame = windows.first { $0.id == draggedWindow.id }?.frame
                ?? draggedWindow.frame
            let visibleFrame = WindowEngine.shared.screen(for: draggedFrame)?.visibleFrame
            // Same screen only: a window counts as on the dragged
            // window's screen when its centre lies in that screen's
            // visible frame (a window straddling a display boundary
            // belongs to the display holding its centre). If the
            // screen cannot be determined, minimize nothing rather
            // than everything.
            let others = windows.filter { window in
                guard window.id != draggedWindow.id,
                      !window.isMinimized, !window.isFullscreen,
                      let visibleFrame
                else { return false }
                let centre = CGPoint(x: window.frame.midX, y: window.frame.midY)
                return visibleFrame.contains(centre)
            }
            shakeMinimizedIDs = others.map(\.id)
            for window in others {
                WindowEngine.shared.minimize(window.id)
            }
            log.info("Aero Shake: minimized \(others.count, privacy: .public) windows")
        } else {
            restoreShakeMinimizedWindows()
            log.info("Aero Shake: restored windows")
        }
    }

    private func restoreShakeMinimizedWindows() {
        guard !shakeMinimizedIDs.isEmpty else { return }
        for id in shakeMinimizedIDs {
            WindowEngine.shared.unminimize(id)
        }
        shakeMinimizedIDs = []
    }

    // MARK: - Contract adapters
    //
    // The only call sites for sibling-module APIs whose full
    // signatures the shared contract names but does not spell out.
    // If integration finds a mismatch, it is fixed here, once.

    private func isSnapped(_ id: WindowID) -> Bool {
        SnapManager.shared.isSnapped(id)
    }

    private func restoreSnappedForDragAway(_ window: WindowInfo) {
        SnapManager.shared.restoreForDragAway(window)
    }

    private func snap(_ window: WindowInfo, to zone: SnapZone,
                      in layout: SnapLayout, on screen: NSScreen) {
        SnapManager.shared.snap(window, to: zone, in: layout, on: screen)
    }

    private func presentSnapAssist(layout: SnapLayout, filledZoneIDs: Set<String>,
                                   screen: NSScreen, excluding windowID: WindowID) {
        SnapAssistController.shared.present(
            layout: layout,
            filledZoneIDs: filledZoneIDs,
            screen: screen,
            excluding: windowID
        )
    }
}

// MARK: - Drag session

/// Screen geometry cached at mouse-down for the whole drag session.
private struct CachedScreen {
    let screen: NSScreen
    let frame: CGRect
    let visibleFrame: CGRect
}

private struct DragSession {
    let window: WindowInfo
    /// Mouse-down point, AppKit coordinates.
    let startPoint: CGPoint
    /// Mouse-down point, Quartz coordinates, for the callback's
    /// threshold/shake arithmetic (identical distances either way).
    let startQuartzPoint: CGPoint
    /// Cursor x as a fraction of the window width at mouse-down.
    let grabProportionX: CGFloat
    /// Distance from cursor up to the window's top edge at mouse-down.
    let grabTopOffset: CGFloat
    let wasSnapped: Bool
    /// Geometry/settings snapshot taken at mouse-down; see
    /// `handleMouseDown`.
    let screens: [CachedScreen]
    let gap: CGFloat
    let dragSnapEnabled: Bool
    let shakeEnabled: Bool
    let snapAssistEnabled: Bool
    /// Coordinate-flip pivot (primary screen height) at mouse-down.
    let primaryScreenHeight: CGFloat
    var isDragging = false
    var didRestoreSize = false
    var currentTarget: SnapTarget?
    var shake: ShakeTracker
}

private struct SnapTarget {
    enum Kind: String {
        case half, quarter, maximized
    }
    let kind: Kind
    let normalizedRect: CGRect
    let layout: SnapLayout
    let zone: SnapZone
    let screen: NSScreen
    let ghostFrame: CGRect
}

/// A stored dragged/up point awaiting the coalesced flush.
private struct PendingPoint {
    let quartzPoint: CGPoint
    let time: TimeInterval
}

/// A shake detected in the callback, awaiting its AX work in the flush.
private struct PendingShake {
    let window: WindowInfo
    let time: TimeInterval
}

// MARK: - Shake detection

/// Detects horizontal shaking from a stream of drag points.
///
/// A "reversal" is recorded when the cursor, having travelled more
/// than `shakeMinAmplitude` in one direction, retreats more than a
/// small hysteresis (12 pt, to ignore jitter at the turning point)
/// back the other way. Four reversals inside 800 ms with less than
/// 60 pt of total vertical drift is a shake. Diagonal or circular
/// dragging therefore does not trigger it.
///
/// Fed raw Quartz points from the tap callback: x is identical in
/// Quartz and AppKit space and vertical drift is a range, so the
/// y-flip cannot change the outcome.
private struct ShakeTracker {
    private var direction = 0 // -1 left, 0 undecided, +1 right
    private var legStartX: CGFloat
    private var extremeX: CGFloat
    private var minY: CGFloat
    private var maxY: CGFloat
    private var reversalTimes: [TimeInterval] = []

    init(startPoint: CGPoint) {
        legStartX = startPoint.x
        extremeX = startPoint.x
        minY = startPoint.y
        maxY = startPoint.y
    }

    /// Feeds one drag point; returns true exactly once, when the
    /// shake threshold is crossed.
    mutating func update(point: CGPoint, time: TimeInterval) -> Bool {
        minY = min(minY, point.y)
        maxY = max(maxY, point.y)

        if direction == 0 {
            if abs(point.x - legStartX) > 8 {
                direction = point.x > legStartX ? 1 : -1
                extremeX = point.x
            }
            return false
        }

        // Still extending the current leg: track the extreme.
        if (direction > 0 && point.x >= extremeX)
            || (direction < 0 && point.x <= extremeX) {
            extremeX = point.x
            return false
        }

        // Retreating from the extreme. Only count it as a reversal
        // once the retreat clears the hysteresis, so pausing/jitter
        // at the turning point does not flip direction repeatedly.
        guard abs(point.x - extremeX) > 12 else { return false }

        let amplitude = abs(extremeX - legStartX)
        legStartX = extremeX
        direction = -direction
        extremeX = point.x

        guard amplitude > DragSnapController.shakeMinAmplitude else {
            // A short leg breaks the rhythm; also reset the vertical
            // drift window so a later shake is measured on its own.
            if reversalTimes.isEmpty {
                minY = point.y
                maxY = point.y
            }
            return false
        }

        reversalTimes.append(time)
        reversalTimes.removeAll { time - $0 > DragSnapController.shakeWindow }

        guard reversalTimes.count >= DragSnapController.shakeReversalsRequired,
              maxY - minY < DragSnapController.shakeMaxVerticalDrift
        else { return false }

        reversalTimes = []
        minY = point.y
        maxY = point.y
        return true
    }
}

// MARK: - CGEventTap plumbing
//
// The callback is a C function pointer and cannot capture context, and
// DragSnapController is MainActor-isolated. The tap's run-loop source
// is installed on the main run loop (see `createEventTap`), so the
// callback runs on the main thread and can enter the main actor
// synchronously with `MainActor.assumeIsolated` — no Task hop, hence
// no per-event task allocation and no queue of stale events. The
// handler it calls is O(1) bookkeeping for dragged/up (see header);
// the only synchronous work of any size is mouse-down's snapshot scan
// plus, on a title-bar hit, one `freshFrame` read.
//
// If the callback ever ran off the main thread (it should not: the
// source lives only on the main run loop), it falls back to a Task
// hop; the coalescing state machine is main-actor confined either
// way, and `handle` drops out-of-order events.
//
// The singleton lives for the app's lifetime, so no retain/release
// dance (Unmanaged passRetained) is needed for a refcon.

/// Holds the live tap so the C callback can re-enable it without
/// touching MainActor-isolated state. Written only on the main actor
/// (start/stop); read from the callback, which is installed on the
/// main run loop, so in practice all access is on the main thread.
private final class EventTapBox: @unchecked Sendable {
    var tap: CFMachPort?
}

private let dragSnapTapBox = EventTapBox()

private func dragSnapEventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap = dragSnapTapBox.tap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        return Unmanaged.passUnretained(event)
    }

    // Extract only Sendable values; the event itself never crosses
    // threads and is returned unretained immediately.
    let location = event.location // Quartz coordinates.
    let time = ProcessInfo.processInfo.systemUptime
    if Thread.isMainThread {
        MainActor.assumeIsolated {
            DragSnapController.shared.handle(type: type, quartzPoint: location, time: time)
        }
    } else {
        Task { @MainActor in
            DragSnapController.shared.handle(type: type, quartzPoint: location, time: time)
        }
    }
    // Listen-only tap: the return value is ignored, but returning the
    // event unretained is the documented convention.
    return Unmanaged.passUnretained(event)
}
