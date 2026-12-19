import AppKit
import Combine
import Foundation

/// Windows 11-style shared-edge resizing: dragging the border shared by
/// two snapped neighbours resizes both windows at once, preserving the
/// configured gap between them.
///
/// Approach: a listen-only `NSEvent` global monitor for left mouse
/// down/dragged/up. We deliberately do not consume events (a global
/// monitor cannot), because the grabbed window's own app also needs to
/// see the drag; we simply re-assert both frames during the drag
/// (coalesced to ~60 Hz, latest point wins) and once more,
/// unthrottled and synchronously, on mouse-up, after which the actual
/// frames are re-read so SnapManager records what the apps really
/// settled on (an app may clamp to its own minimum size). Grabs in
/// either window's title-bar strip or near the shared edge's endpoints
/// (corners) are not treated as shared-edge resizes — those belong to
/// title-bar dragging and corner resizing. This relies on the
/// Accessibility trust the app already holds for AX window control
/// (`WindowEngine`).
///
/// Honest limitation — this is best-effort against app-driven resize:
/// when the pointer grabs a window's resize border, that window's app
/// is simultaneously resizing it from the same drag, and our
/// `setFrame` calls fight it. Because every application of the drag is
/// computed absolutely from the frames/mouse position captured at
/// mouse-down (never incrementally), the fight cannot accumulate
/// drift: each drag event re-derives the intended pair of frames, and
/// the final correction on mouse-up runs after the app's own resize
/// has ended, so the resting geometry is the intended one. Mid-drag
/// there may be visible flicker or one-frame lag on the grabbed
/// window, and an app that enforces its own minimum size larger than
/// ours (or refuses AX resize entirely) will win over our frame for
/// that window, which can break the gap until the next correction.
///
/// Performance shape: the global monitor sees every left-button drag
/// in every app, so the handler first consults a lock-guarded gate
/// (`EventGate`) and returns without hopping to the main actor unless
/// a shared-edge session is (or may be) in progress, or the event is
/// a mouse-down while at least two windows are snapped. Idle drags
/// therefore cost one lock + flag check and no `Task`. During a drag,
/// applications are coalesced latest-point-wins at ~60 Hz (a single
/// trailing work item, never a queue of stale points), and a window
/// whose computed frame is within 0.5 pt of the last frame actually
/// applied to it is not re-set. Mouse-up always re-asserts both
/// frames synchronously — even if unchanged since the last drag
/// application, because the grabbed app may have fought the last
/// application — then reconciles from `WindowEngine.freshFrame`
/// (one cached-element position+size read per window, no walk).
///
/// Coordinate assumption: `SnapManager.snappedFrames` are AppKit
/// global coordinates (bottom-left origin), consistent with
/// `WindowInfo.frame` and `WindowEngine.setFrame`. `NSEvent.mouseLocation`
/// is in the same space, so no conversion is needed here.
@MainActor
final class SharedEdgeResizeController {

    static let shared = SharedEdgeResizeController()

    private init() {}

    // MARK: - Tunables

    /// How close (points) the mouse-down must be to the shared edge —
    /// measured to the midpoint of the gap between the two windows —
    /// for a drag to be treated as a shared-edge resize.
    private static let edgeProximity: CGFloat = 6

    /// How far the actual separation between two snapped frames may
    /// deviate from the configured gap and still count as a shared
    /// edge. Snapped frames should be exact, but an app that clamped
    /// its size when snapped can leave the pair a few points off.
    private static let gapTolerance: CGFloat = 4

    /// Minimum size either window may be shrunk to by a shared-edge
    /// drag, regardless of the app's own minimum.
    private static let minWidth: CGFloat = 200
    private static let minHeight: CGFloat = 150

    /// Height of the strip at the top of a window treated as its
    /// title bar. A grab inside either window's strip is a title-bar
    /// drag (DragSnapController's territory), not a shared-edge
    /// resize. For a horizontal edge this only excludes grabs below
    /// the bottom window's top edge (inside its title bar); grabbing
    /// in the gap / on the top window's bottom edge still resizes.
    private static let titleBarHeight: CGFloat = 28

    /// Distance from either endpoint of the shared edge (the
    /// corners) within which grabs are excluded: those are corner
    /// resizes, and at a four-window crossing the pair would be
    /// ambiguous anyway.
    private static let endpointExclusion: CGFloat = 24

    /// Minimum interval between `setFrame` applications during a
    /// drag (~60 Hz). Drag events can arrive far faster than the
    /// apps can honour AX resizes; events inside the interval are
    /// coalesced latest-point-wins and applied by one trailing work
    /// item, and the final application on mouse-up is never
    /// throttled.
    private static let applyThrottle: TimeInterval = 0.016

    /// A computed frame within this distance (points, per component)
    /// of the last frame applied to that window is not re-set during
    /// the drag. Mouse-up ignores this and always re-asserts.
    private static let unchangedThreshold: CGFloat = 0.5

    // MARK: - State

    private enum Orientation {
        /// Windows side by side; the shared edge is a vertical line
        /// and dragging moves it left/right. Leading = left window,
        /// trailing = right window.
        case vertical
        /// Windows stacked; the shared edge is a horizontal line and
        /// dragging moves it up/down. Leading = bottom window,
        /// trailing = top window (AppKit y grows upward).
        case horizontal
    }

    /// Everything captured at mouse-down. Drag math is always derived
    /// from these initial values, so a failed or overridden `setFrame`
    /// mid-drag never compounds.
    private struct DragSession {
        let id: Int
        let orientation: Orientation
        let leadingID: WindowID
        let trailingID: WindowID
        let initialLeadingFrame: CGRect
        let initialTrailingFrame: CGRect
        let startMouse: CGPoint
        let gap: CGFloat
        /// `systemUptime` of the last applied drag step, for the
        /// ~16 ms throttle. Zero means "nothing applied yet", so
        /// the first drag event always applies.
        var lastAppliedAt: TimeInterval = 0
        /// Last frame `setFrame` successfully applied to each window
        /// (initially the mouse-down frames, which is what the
        /// windows already show). Drives the unchanged-frame skip; a
        /// failed `setFrame` deliberately does not update these, so
        /// the next drag event retries that window.
        var lastAppliedLeading: CGRect
        var lastAppliedTrailing: CGRect
        /// Latest pointer location seen inside the throttle interval,
        /// applied by the trailing work item. Overwritten by every
        /// newer drag event (latest point wins, no backlog).
        var pendingLocation: CGPoint?
    }

    private var monitor: Any?
    private var session: DragSession?
    private var nextSessionID = 0

    /// Bumped on every start/stop so a handler hop queued before a
    /// stop (or a previous start) cannot act in a later incarnation.
    private var generation = 0

    /// The one scheduled trailing application, if any. At most one
    /// exists at a time; newer drag events only overwrite
    /// `session.pendingLocation`.
    private var trailingWorkItem: DispatchWorkItem?

    /// Thread-safe pre-filter consulted by the monitor handler before
    /// any main-actor hop. See `EventGate`.
    private let eventGate = EventGate()

    /// Keeps `eventGate.pairPossible` in step with the snapped-window
    /// count. Subscribed in `start()`, cancelled in `stop()`; the
    /// sink itself is one lock + Bool store, and it only runs when
    /// `snappedFrames` actually changes.
    private var snappedFramesCancellable: AnyCancellable?

    // MARK: - Lifecycle

    func start() {
        guard monitor == nil else { return }
        generation += 1
        let gate = eventGate
        gate.begin(generation: generation,
                   pairPossible: SnapManager.shared.snappedFrames.count >= 2)
        snappedFramesCancellable?.cancel()
        // `@Published` emits the new value (in `willSet`), so the
        // argument — not a re-read of the property — is the count to
        // mirror. It also emits the current value on subscribe.
        snappedFramesCancellable = SnapManager.shared.$snappedFrames
            .sink { [gate] frames in
                gate.setPairPossible(frames.count >= 2)
            }
        monitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { [weak self, gate] event in
            // Cheap early exit, before any allocation or actor hop:
            // idle drags/ups (no session, no mouse-down in flight)
            // and mouse-downs with fewer than two snapped windows
            // return here. This handler sees every left-button drag
            // system-wide, so this is the hot idle path.
            guard let eventGeneration = gate.shouldHandle(event.type) else {
                return
            }
            // Capture type and location synchronously, in the handler,
            // so a queued hop to the main actor cannot read a stale
            // mouse position. `locationInWindow` is meaningless for
            // global events; `NSEvent.mouseLocation` is the AppKit
            // screen-space pointer position.
            let type = event.type
            let location = NSEvent.mouseLocation
            guard let self else { return }
            Task { @MainActor in
                self.handle(type: type, location: location,
                            generation: eventGeneration)
            }
        }
    }

    func stop() {
        generation += 1
        cancelTrailing()
        session = nil
        eventGate.reset()
        snappedFramesCancellable?.cancel()
        snappedFramesCancellable = nil
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    // MARK: - Event handling

    private func handle(type: NSEvent.EventType, location: CGPoint,
                        generation eventGeneration: Int) {
        guard eventGeneration == generation, monitor != nil else { return }
        switch type {
        case .leftMouseDown:
            cancelTrailing()
            session = nil
            // `sharedEdgeEnabled` is a stored @Published Bool (no
            // UserDefaults read); AppDelegate also stops this
            // controller when it flips off. Checked on down/up only,
            // not per drag event — a mid-drag toggle-off reaches us
            // as `stop()`, which clears the session.
            if AppSettings.shared.sharedEdgeEnabled {
                session = makeSession(at: location)
            }
            eventGate.downHandled(sessionActive: session != nil)
        case .leftMouseDragged:
            guard session != nil else { return }
            applyDrag(to: location)
        case .leftMouseUp:
            guard let finishedSession = session else {
                eventGate.sessionEnded()
                return
            }
            cancelTrailing()
            // Final correction, synchronously and never throttled:
            // re-assert the intended frames now that the grabbed
            // app's own resize drag is over. This application decides
            // the resting geometry.
            if AppSettings.shared.sharedEdgeEnabled {
                applyDrag(to: location, force: true)
                reconcileActualFrames(finishedSession)
            }
            session = nil
            eventGate.sessionEnded()
        default:
            break
        }
    }

    // MARK: - Shared-edge detection

    /// Finds the snapped pair whose shared edge is nearest to `point`
    /// (within `edgeProximity`), or `nil` if the mouse-down is not on
    /// any shared edge. Pairs are derived purely from
    /// `SnapManager.snappedFrames` (cached geometry, no AX): a
    /// vertical edge where `A.maxX + gap ≈ B.minX` with overlapping y
    /// ranges, or a horizontal edge where `A.maxY + gap ≈ B.minY`
    /// with overlapping x ranges. The pointer must also fall inside
    /// the overlap range, so grabbing the extension of an edge past a
    /// window's corner does not start a resize. Grabs within
    /// `endpointExclusion` of either endpoint of the overlap (the
    /// corners) and grabs inside either window's top `titleBarHeight`
    /// strip are likewise excluded — corner resize and title-bar drag
    /// respectively. Runs on mouse-down only, over the (small)
    /// snapped set.
    private func makeSession(at point: CGPoint) -> DragSession? {
        let gap = CGFloat(AppSettings.shared.gapPixels)
        let snapped = SnapManager.shared.snappedFrames
        guard snapped.count >= 2 else { return nil }

        var best: (session: DragSession, distance: CGFloat, overlap: CGFloat)?

        func consider(_ candidate: DragSession, distance: CGFloat, overlap: CGFloat) {
            if let current = best {
                // Nearest edge wins; on a tie (e.g. the crossing point
                // of four windows) prefer the pair with more overlap.
                let better = distance < current.distance
                    || (distance == current.distance && overlap > current.overlap)
                guard better else { return }
            }
            best = (candidate, distance, overlap)
        }

        func makeCandidate(orientation: Orientation,
                           leadingID: WindowID, leading: CGRect,
                           trailingID: WindowID, trailing: CGRect) -> DragSession {
            nextSessionID += 1
            return DragSession(
                id: nextSessionID,
                orientation: orientation,
                leadingID: leadingID,
                trailingID: trailingID,
                initialLeadingFrame: leading,
                initialTrailingFrame: trailing,
                startMouse: point,
                gap: gap,
                lastAppliedLeading: leading,
                lastAppliedTrailing: trailing
            )
        }

        for (leadingID, leading) in snapped {
            for (trailingID, trailing) in snapped where trailingID != leadingID {
                // Vertical shared edge: leading on the left. Distance
                // to the edge is checked before building a candidate,
                // so pairs the pointer is nowhere near cost only
                // arithmetic.
                if abs((trailing.minX - leading.maxX) - gap) <= Self.gapTolerance {
                    let edgeX = (leading.maxX + trailing.minX) / 2
                    let distance = abs(point.x - edgeX)
                    if distance <= Self.edgeProximity {
                        let overlapLow = max(leading.minY, trailing.minY)
                        let overlapHigh = min(leading.maxY, trailing.maxY)
                        if overlapHigh > overlapLow,
                           point.y >= overlapLow + Self.endpointExclusion,
                           point.y <= overlapHigh - Self.endpointExclusion,
                           !Self.isInTitleBarStrip(point, of: leading),
                           !Self.isInTitleBarStrip(point, of: trailing) {
                            consider(
                                makeCandidate(
                                    orientation: .vertical,
                                    leadingID: leadingID, leading: leading,
                                    trailingID: trailingID, trailing: trailing),
                                distance: distance,
                                overlap: overlapHigh - overlapLow
                            )
                        }
                    }
                }

                // Horizontal shared edge: leading on the bottom
                // (AppKit coordinates, y grows upward).
                if abs((trailing.minY - leading.maxY) - gap) <= Self.gapTolerance {
                    let edgeY = (leading.maxY + trailing.minY) / 2
                    let distance = abs(point.y - edgeY)
                    if distance <= Self.edgeProximity {
                        let overlapLow = max(leading.minX, trailing.minX)
                        let overlapHigh = min(leading.maxX, trailing.maxX)
                        if overlapHigh > overlapLow,
                           point.x >= overlapLow + Self.endpointExclusion,
                           point.x <= overlapHigh - Self.endpointExclusion,
                           !Self.isInTitleBarStrip(point, of: leading),
                           !Self.isInTitleBarStrip(point, of: trailing) {
                            consider(
                                makeCandidate(
                                    orientation: .horizontal,
                                    leadingID: leadingID, leading: leading,
                                    trailingID: trailingID, trailing: trailing),
                                distance: distance,
                                overlap: overlapHigh - overlapLow
                            )
                        }
                    }
                }
            }
        }

        return best?.session
    }

    /// Whether `point` lies in the top `titleBarHeight` strip of
    /// `frame` (AppKit coordinates, so the strip is just below
    /// `maxY`). Only the y-band is tested: the grab point is already
    /// known to be at the pair's shared edge, i.e. horizontally (or,
    /// for a horizontal edge, vertically) adjacent to both windows,
    /// and may sit in the gap between them rather than inside
    /// either frame. The `point.y <= frame.maxY` bound is what
    /// keeps horizontal edges grabbable from the gap above the
    /// bottom window while excluding grabs inside its title bar.
    private static func isInTitleBarStrip(_ point: CGPoint, of frame: CGRect) -> Bool {
        point.y >= frame.maxY - titleBarHeight && point.y <= frame.maxY
    }

    // MARK: - Drag application

    /// Resizes both windows for the pointer at `location`. The outer
    /// edges of the pair stay fixed (leading window's origin edge and
    /// trailing window's far edge), only the shared edge moves, and
    /// the gap is preserved exactly. The delta is clamped so neither
    /// window goes below the minimum size.
    ///
    /// Coalescing: applications run at most once per `applyThrottle`
    /// (~16 ms). An event inside the interval does not queue work —
    /// it overwrites `session.pendingLocation` (latest point wins)
    /// and ensures the single trailing work item is scheduled for
    /// the end of the interval, so a pointer that stops mid-interval
    /// still gets its final in-drag position applied, and a fast
    /// pointer never builds a backlog of stale points. The forced
    /// final application on mouse-up (`force: true`) bypasses both
    /// the throttle and the unchanged-frame skip and lands
    /// synchronously before `handle` returns.
    private func applyDrag(to location: CGPoint, force: Bool = false) {
        guard var session else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if !force, now - session.lastAppliedAt < Self.applyThrottle {
            session.pendingLocation = location
            self.session = session
            scheduleTrailing(sessionID: session.id,
                             after: Self.applyThrottle - (now - session.lastAppliedAt))
            return
        }
        let leading = session.initialLeadingFrame
        let trailing = session.initialTrailingFrame

        let newLeading: CGRect
        let newTrailing: CGRect
        let delta: CGFloat

        switch session.orientation {
        case .vertical:
            let rawDelta = location.x - session.startMouse.x
            // Leading width grows by delta, trailing width shrinks by
            // delta; clamp so both stay >= minWidth.
            let lowerBound = Self.minWidth - leading.width
            let upperBound = trailing.width - Self.minWidth
            // Pair too narrow to satisfy both minimums (e.g. both
            // already below minWidth): leave geometry untouched
            // rather than violating one minimum to satisfy the other.
            guard lowerBound <= upperBound else { return }
            delta = min(max(rawDelta, lowerBound), upperBound)

            newLeading = CGRect(
                x: leading.minX,
                y: leading.minY,
                width: leading.width + delta,
                height: leading.height
            )
            let trailingX = newLeading.maxX + session.gap
            newTrailing = CGRect(
                x: trailingX,
                y: trailing.minY,
                // Far edge anchored: width absorbs both the delta and
                // any small gap error tolerated at detection time, so
                // the resting gap is exact.
                width: trailing.maxX - trailingX,
                height: trailing.height
            )

        case .horizontal:
            let rawDelta = location.y - session.startMouse.y
            let lowerBound = Self.minHeight - leading.height
            let upperBound = trailing.height - Self.minHeight
            guard lowerBound <= upperBound else { return }
            delta = min(max(rawDelta, lowerBound), upperBound)

            newLeading = CGRect(
                x: leading.minX,
                y: leading.minY,
                width: leading.width,
                height: leading.height + delta
            )
            let trailingY = newLeading.maxY + session.gap
            newTrailing = CGRect(
                x: trailing.minX,
                y: trailingY,
                width: trailing.width,
                height: trailing.maxY - trailingY
            )
        }

        // Skip windows already showing (within 0.5 pt) the computed
        // frame: pointer jitter, a delta clamped at a minimum, or a
        // first event at the grab point. `force` (mouse-up) always
        // re-asserts both, since the grabbed app may have moved its
        // window after our last application.
        let leadingChanged = force
            || Self.framesDiffer(newLeading, session.lastAppliedLeading)
        let trailingChanged = force
            || Self.framesDiffer(newTrailing, session.lastAppliedTrailing)
        guard leadingChanged || trailingChanged else {
            // Nothing to apply; deliberately leave `lastAppliedAt`
            // untouched so the next real movement applies immediately
            // instead of waiting out a throttle interval.
            session.pendingLocation = nil
            self.session = session
            return
        }

        // Order matters only cosmetically (avoid a transient overlap
        // frame): when the leading window grows, move/shrink the
        // trailing window out of its way first; when it shrinks, pull
        // it back before expanding the trailing window into the space.
        // A failed setFrame (window closed, app refusing) is not
        // fatal: `lastApplied*` is only updated on success, so the
        // next drag event recomputes from the initial frames and
        // retries that window.
        if delta > 0 {
            if trailingChanged,
               WindowEngine.shared.setFrame(newTrailing, for: session.trailingID) {
                session.lastAppliedTrailing = newTrailing
            }
            if leadingChanged,
               WindowEngine.shared.setFrame(newLeading, for: session.leadingID) {
                session.lastAppliedLeading = newLeading
            }
        } else {
            if leadingChanged,
               WindowEngine.shared.setFrame(newLeading, for: session.leadingID) {
                session.lastAppliedLeading = newLeading
            }
            if trailingChanged,
               WindowEngine.shared.setFrame(newTrailing, for: session.trailingID) {
                session.lastAppliedTrailing = newTrailing
            }
        }
        // Keep SnapManager's record current so the next shared-edge
        // drag starts from these frames, not the pre-resize ones.
        // During the drag these are the *intended* frames; the actual
        // frames are re-read once on mouse-up
        // (`reconcileActualFrames`). `updateSnappedFrame` also notes
        // the frame into WindowEngine's cached snapshot, so no
        // separate `noteFrame` call (or walk) is needed here. The
        // equality check avoids a redundant @Published emission when
        // only one window's frame actually changed.
        if SnapManager.shared.snappedFrames[session.leadingID] != newLeading {
            SnapManager.shared.updateSnappedFrame(newLeading, for: session.leadingID)
        }
        if SnapManager.shared.snappedFrames[session.trailingID] != newTrailing {
            SnapManager.shared.updateSnappedFrame(newTrailing, for: session.trailingID)
        }

        session.lastAppliedAt = now
        session.pendingLocation = nil
        self.session = session
    }

    /// Whether any component of the two frames differs by more than
    /// `unchangedThreshold`.
    private static func framesDiffer(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) > unchangedThreshold
            || abs(a.minY - b.minY) > unchangedThreshold
            || abs(a.width - b.width) > unchangedThreshold
            || abs(a.height - b.height) > unchangedThreshold
    }

    /// Schedules the single trailing application for the end of the
    /// current throttle interval. If one is already scheduled this is
    /// a no-op — it will read whatever `pendingLocation` is latest
    /// when it fires.
    private func scheduleTrailing(sessionID: Int, after delay: TimeInterval) {
        guard trailingWorkItem == nil else { return }
        let workItem = DispatchWorkItem { [weak self] in
            // Scheduled on the main queue, so the main actor is the
            // current executor.
            MainActor.assumeIsolated {
                guard let self else { return }
                self.trailingWorkItem = nil
                guard let session = self.session, session.id == sessionID,
                      let pending = session.pendingLocation else { return }
                self.applyDrag(to: pending)
            }
        }
        trailingWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func cancelTrailing() {
        trailingWorkItem?.cancel()
        trailingWorkItem = nil
    }

    /// Mouse-up only: re-read both windows' actual frames and record
    /// those in SnapManager, replacing the intended frames from the
    /// drag. An app may have clamped the resize (its own minimum
    /// size) or refused it, and the next shared-edge drag must start
    /// from reality, not from what we asked for. `freshFrame` is a
    /// single cached-element position+size read per window (and it
    /// notes the actual frame into the engine's cached snapshot) —
    /// this used to be two full `allWindows()` walks via
    /// `window(for:)`. A window whose element no longer answers
    /// (closed mid-drag) keeps its last intended record;
    /// `updateSnappedFrame` is a no-op for windows that are no
    /// longer snapped.
    private func reconcileActualFrames(_ session: DragSession) {
        if let actual = WindowEngine.shared.freshFrame(for: session.leadingID),
           SnapManager.shared.snappedFrames[session.leadingID] != actual {
            SnapManager.shared.updateSnappedFrame(actual, for: session.leadingID)
        }
        if let actual = WindowEngine.shared.freshFrame(for: session.trailingID),
           SnapManager.shared.snappedFrames[session.trailingID] != actual {
            SnapManager.shared.updateSnappedFrame(actual, for: session.trailingID)
        }
    }
}

// MARK: - Event gate

/// Lock-guarded mirror of the few facts the global-monitor handler
/// needs to decide, on whatever thread AppKit calls it, whether an
/// event is worth a main-actor hop:
///
/// - mouse-down: only if at least two windows are snapped (a shared
///   edge cannot exist otherwise). Passing downs are counted, because
///   the drag/up events that follow must also pass until the main
///   actor has processed the down and reported whether a session
///   actually started — dropping that mouse-up would strand a
///   session the queued down then creates.
/// - dragged/up: only while a session is active or a mouse-down is
///   still in flight to the main actor.
///
/// Everything else — in particular every drag in every other app
/// while no shared-edge resize is in progress — is dropped in the
/// handler with no `Task`, no settings read, and no AX.
private final class EventGate: @unchecked Sendable {

    private let lock = NSLock()
    private var generation = 0
    private var pairPossible = false
    private var pendingDowns = 0
    private var sessionActive = false

    func begin(generation: Int, pairPossible: Bool) {
        lock.lock()
        self.generation = generation
        self.pairPossible = pairPossible
        pendingDowns = 0
        sessionActive = false
        lock.unlock()
    }

    func reset() {
        lock.lock()
        pairPossible = false
        pendingDowns = 0
        sessionActive = false
        lock.unlock()
    }

    func setPairPossible(_ possible: Bool) {
        lock.lock()
        pairPossible = possible
        lock.unlock()
    }

    /// Returns the current generation if the event should be handed
    /// to the main actor, `nil` to drop it in the handler.
    func shouldHandle(_ type: NSEvent.EventType) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        switch type {
        case .leftMouseDown:
            guard pairPossible else { return nil }
            pendingDowns += 1
            return generation
        case .leftMouseDragged, .leftMouseUp:
            guard sessionActive || pendingDowns > 0 else { return nil }
            return generation
        default:
            return nil
        }
    }

    /// The main actor processed a mouse-down; `sessionActive` says
    /// whether it started a shared-edge session.
    func downHandled(sessionActive: Bool) {
        lock.lock()
        if pendingDowns > 0 { pendingDowns -= 1 }
        self.sessionActive = sessionActive
        lock.unlock()
    }

    func sessionEnded() {
        lock.lock()
        sessionActive = false
        lock.unlock()
    }
}
