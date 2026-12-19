import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// Live window thumbnails for Snap Assist, via ScreenCaptureKit.
///
/// Screen Recording permission is required for real captures. Without it
/// `thumbnail(for:maxSize:)` returns `nil` (it never prompts — prompting is
/// `requestScreenRecordingPermission()`, called from onboarding/settings)
/// and the UI falls back to the app icon.
///
/// Matching a `WindowInfo` to an `SCWindow`: there is no shared identifier
/// (`WindowID.elementHash` is an AX element hash, not a `CGWindowID`), so
/// windows are matched by owning process, then scored by title equality and
/// frame proximity. `WindowInfo.frame` is AppKit coordinates (bottom-left
/// origin); `SCWindow.frame` is Quartz coordinates (top-left origin of the
/// primary display), so the frame is converted before scoring. If several
/// windows of the same app exist and none matches plausibly, `nil` is
/// returned rather than showing the wrong window's thumbnail.
///
/// Captures use `SCScreenshotManager.captureImage(contentFilter:configuration:)`
/// (macOS 14+) with an `SCContentFilter(desktopIndependentWindow:)`, which
/// captures the window's own contents even where other windows overlap it.
/// Results are cached per window + size bucket + aspect with a short TTL
/// so Snap Assist advancing zone-to-zone does not recapture the whole
/// grid, while thumbnails still stay reasonably live across separate
/// assists. Capture size is the requested point size at the backing
/// scale of the screen the window is on (never upscaled past the
/// window's own size), at most `maxConcurrentCaptures` captures run at
/// once, and a request cancelled while queued behind that cap never
/// captures at all. Match/capture failures are also cached briefly so
/// a grid advancing zone-to-zone does not retry hopeless captures.
///
/// The class is not main-actor isolated: `thumbnail(for:maxSize:)` may be
/// called from any context and never blocks the UI. All mutable state is
/// guarded by `lock`, hence `@unchecked Sendable`.
final class ThumbnailProvider: @unchecked Sendable {

    static let shared = ThumbnailProvider()

    /// How long a captured thumbnail is reused.
    private static let cacheTTL: TimeInterval = 4
    /// How long the `SCShareableContent` snapshot is reused. Enumerating
    /// shareable content is comparatively expensive, and Snap Assist asks
    /// for a whole grid of thumbnails at once.
    private static let contentTTL: TimeInterval = 2
    /// Hard cap on cached images; oldest entries are evicted beyond this.
    private static let maxCacheEntries = 80
    /// How long a match/capture failure suppresses retries for the
    /// same window + size. Aligned with `contentTTL`: a window that
    /// was missing from the shareable-content snapshot gets another
    /// chance once that snapshot is refetched.
    private static let failureTTL: TimeInterval = 2
    /// Simultaneous `SCScreenshotManager` captures. A Snap Assist
    /// grid asks for every candidate at once; uncapped, a dozen
    /// captures contend on the window server / GPU exactly while
    /// the panel is animating in. Excess requests queue and are
    /// dropped if cancelled (panel dismissed / zone advanced)
    /// before a permit frees up.
    private static let maxConcurrentCaptures = 4

    private struct CacheKey: Hashable {
        let id: WindowID
        let widthBucket: Int
        let heightBucket: Int
        /// Window aspect (w/h x10, rounded), so a window resized to
        /// a different shape does not reuse a stale-aspect capture.
        /// Candidates do not move during an assist, so this does
        /// not reduce zone-to-zone cache hits.
        let aspectBucket: Int
    }

    private struct CacheEntry {
        let image: NSImage
        let storedAt: Date
    }

    /// Shareable-content snapshot plus its windows indexed by owning
    /// PID, built once per fetch so each thumbnail's match scans
    /// only its own app's windows instead of every window.
    private struct ContentSnapshot {
        let content: SCShareableContent
        let windowsByPID: [Int32: [SCWindow]]
        let fetchedAt: Date
    }

    private let lock = NSLock()
    private var cache: [CacheKey: CacheEntry] = [:]
    private var failures: [CacheKey: Date] = [:]
    private var cachedContent: ContentSnapshot?
    private var inFlightContent: (token: UUID, task: Task<SCShareableContent, Error>)?
    // Literal 4 (= maxConcurrentCaptures): avoids a Self-static
    // reference in a property initializer on the first build.
    private let captureGate = CaptureGate(permits: 4)

    private init() {}

    // MARK: - Permission

    /// Whether Screen Recording access is currently granted. This is a
    /// preflight only; it never prompts.
    var hasScreenRecordingPermission: Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Asks the system for Screen Recording access. The system prompt is
    /// shown at most once per app; if the user previously denied access
    /// this returns without prompting and the grant must be flipped in
    /// System Settings → Privacy & Security → Screen Recording. macOS may
    /// also require an app relaunch before captures start succeeding after
    /// a fresh grant — until then `thumbnail(for:maxSize:)` keeps
    /// returning `nil` and the UI shows app icons.
    func requestScreenRecordingPermission() {
        _ = CGRequestScreenCaptureAccess()
    }

    // MARK: - Thumbnails

    /// A thumbnail of `window` fitted into `maxSize` points (aspect
    /// preserved), or `nil` when permission is missing, the window cannot
    /// be matched to an `SCWindow`, or the capture fails. Never prompts
    /// and never blocks the calling thread on the capture itself.
    func thumbnail(for window: WindowInfo, maxSize: CGSize) async -> NSImage? {
        guard maxSize.width > 1, maxSize.height > 1,
              window.frame.width > 1, window.frame.height > 1 else {
            return nil
        }
        guard hasScreenRecordingPermission else { return nil }

        let key = CacheKey(
            id: window.id,
            widthBucket: Self.bucket(maxSize.width),
            heightBucket: Self.bucket(maxSize.height),
            aspectBucket: Int((window.frame.width / window.frame.height * 10).rounded())
        )
        if let cached = cachedImage(for: key) {
            return cached
        }
        if recentlyFailed(for: key) {
            return nil
        }
        guard !Task.isCancelled else { return nil }

        let snapshot: ContentSnapshot
        do {
            snapshot = try await shareableContent()
        } catch {
            // Permission revoked mid-flight, TCC not yet effective
            // after a grant, etc. Degrade to the app-icon fallback;
            // not negative-cached, since the next caller may succeed
            // once the coalesced fetch is retried.
            return nil
        }
        guard !Task.isCancelled else { return nil }

        // AppKit (bottom-left) -> Quartz/AX (top-left of primary
        // display), through CoordinateConverter — the single place
        // frames are flipped. It reads NSScreen, so run it on the
        // main actor, and read the backing scale of the screen the
        // window sits on in the same hop: capturing at a fixed 2x
        // quadruples the pixels on a 1x external display for no
        // visible gain.
        let (quartzFrame, backingScale) = await MainActor.run {
            () -> (CGRect, CGFloat) in
            let center = CGPoint(x: window.frame.midX, y: window.frame.midY)
            let scale = NSScreen.screens.first { $0.frame.contains(center) }?
                .backingScaleFactor
                ?? NSScreen.main?.backingScaleFactor
                ?? 2
            return (CoordinateConverter.axFrame(fromAppKit: window.frame),
                    min(max(scale, 1), 2))
        }
        guard let scWindow = Self.match(
            window,
            in: snapshot.windowsByPID[window.pid] ?? [],
            quartzFrame: quartzFrame
        ) else {
            recordFailure(for: key)
            return nil
        }

        // Cap simultaneous captures; a request cancelled while
        // queued (panel dismissed, zone advanced past this cell)
        // returns nil without capturing.
        let gate = captureGate
        let gateID = UUID()
        let acquired = await withTaskCancellationHandler {
            await gate.acquire(id: gateID)
        } onCancel: {
            Task { await gate.cancel(id: gateID) }
        }
        guard acquired else { return nil }
        if Task.isCancelled {
            await captureGate.release(id: gateID)
            return nil
        }

        let fitSize = Self.aspectFit(window.frame.size, into: maxSize)
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int((fitSize.width * backingScale).rounded()))
        configuration.height = max(1, Int((fitSize.height * backingScale).rounded()))
        configuration.showsCursor = false

        var image: NSImage?
        do {
            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let cgImage = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: configuration
            )
            image = NSImage(cgImage: cgImage, size: fitSize)
        } catch {
            // Window closed between enumeration and capture, etc.
            // Degrades to the app-icon fallback.
            image = nil
        }
        await captureGate.release(id: gateID)

        if let image {
            // Stored even if this caller was cancelled mid-capture:
            // the next zone / presentation reuses it.
            store(image, for: key)
            return image
        }
        recordFailure(for: key)
        return nil
    }

    /// Kicks off the shareable-content fetch ahead of a batch of
    /// thumbnail requests (Snap Assist presentation), so the
    /// enumeration overlaps panel construction. No-op without
    /// permission or while a fresh snapshot is already cached
    /// (`shareableContent()` coalesces and caches).
    func prewarmShareableContent() {
        guard hasScreenRecordingPermission else { return }
        Task { [weak self] in
            guard let self else { return }
            _ = try? await self.shareableContent()
        }
    }

    // MARK: - SCWindow matching

    /// Finds the `SCWindow` that corresponds to `window`, or `nil` if no
    /// candidate is a plausible match. `windows` is pre-filtered to
    /// the owning app's windows (see `ContentSnapshot.windowsByPID`).
    /// `quartzFrame` is `window.frame` converted to Quartz
    /// coordinates by the caller (see `thumbnail(for:maxSize:)`).
    private static func match(_ window: WindowInfo, in windows: [SCWindow],
                              quartzFrame: CGRect) -> SCWindow? {
        var candidates = windows
        guard !candidates.isEmpty else { return nil }

        // Prefer on-screen, normal-layer windows when the app has any;
        // this drops sheets' backing windows, shadows helpers, etc.
        let onScreen = candidates.filter { $0.isOnScreen }
        if !onScreen.isEmpty { candidates = onScreen }
        let normalLayer = candidates.filter { $0.windowLayer == 0 }
        if !normalLayer.isEmpty { candidates = normalLayer }

        // The app's only window is unambiguous even if it moved or was
        // retitled since the WindowInfo snapshot was taken.
        if candidates.count == 1 { return candidates[0] }

        func score(_ scWindow: SCWindow) -> CGFloat {
            var value = abs(scWindow.frame.minX - quartzFrame.minX)
                + abs(scWindow.frame.minY - quartzFrame.minY)
                + abs(scWindow.frame.width - quartzFrame.width)
                + abs(scWindow.frame.height - quartzFrame.height)
            // An exact title match outweighs any frame drift (the window
            // may have been snapped/moved after the snapshot).
            if !window.title.isEmpty, scWindow.title == window.title {
                value -= 100_000
            }
            return value
        }

        guard let best = candidates.min(by: { score($0) < score($1) }) else {
            return nil
        }
        // With several same-app windows and neither a title match nor a
        // nearby frame, guessing would show another window's contents.
        guard score(best) <= 600 else { return nil }
        return best
    }

    // MARK: - Shareable content (coalesced + briefly cached)

    private enum ContentRequest {
        case cached(ContentSnapshot)
        case task(token: UUID, task: Task<SCShareableContent, Error>)
    }

    private func shareableContent() async throws -> ContentSnapshot {
        switch beginContentRequest() {
        case .cached(let snapshot):
            return snapshot
        case .task(let token, let task):
            do {
                let content = try await task.value
                if let snapshot = finishContentRequest(token: token, content: content) {
                    return snapshot
                }
                // Unreachable in practice (a fetched content always
                // yields a snapshot); build one uncached rather
                // than failing the thumbnail.
                return Self.snapshot(of: content)
            } catch {
                _ = finishContentRequest(token: token, content: nil)
                throw error
            }
        }
    }

    /// Synchronous so the lock is never taken from an async context.
    private func beginContentRequest() -> ContentRequest {
        lock.lock()
        defer { lock.unlock() }
        if let cachedContent,
           Date().timeIntervalSince(cachedContent.fetchedAt) < Self.contentTTL {
            return .cached(cachedContent)
        }
        if let inFlightContent {
            return .task(token: inFlightContent.token, task: inFlightContent.task)
        }
        let task = Task<SCShareableContent, Error> { try await SCShareableContent.current }
        let token = UUID()
        inFlightContent = (token: token, task: task)
        return .task(token: token, task: task)
    }

    /// Records a finished fetch and returns its snapshot. Every
    /// coalesced waiter calls this with the same content object;
    /// only the first builds the PID index, the rest reuse it.
    @discardableResult
    private func finishContentRequest(token: UUID,
                                      content: SCShareableContent?) -> ContentSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        if inFlightContent?.token == token {
            inFlightContent = nil
        }
        guard let content else { return nil }
        if let cachedContent, cachedContent.content === content {
            return cachedContent
        }
        let snapshot = Self.snapshot(of: content)
        cachedContent = snapshot
        return snapshot
    }

    private static func snapshot(of content: SCShareableContent) -> ContentSnapshot {
        var windowsByPID: [Int32: [SCWindow]] = [:]
        for window in content.windows {
            if let pid = window.owningApplication?.processID {
                windowsByPID[pid, default: []].append(window)
            }
        }
        return ContentSnapshot(content: content,
                               windowsByPID: windowsByPID,
                               fetchedAt: Date())
    }

    // MARK: - Image cache

    private func cachedImage(for key: CacheKey) -> NSImage? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = cache[key] else { return nil }
        guard Date().timeIntervalSince(entry.storedAt) < Self.cacheTTL else {
            cache.removeValue(forKey: key)
            return nil
        }
        return entry.image
    }

    private func store(_ image: NSImage, for key: CacheKey) {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        cache = cache.filter { now.timeIntervalSince($0.value.storedAt) < Self.cacheTTL }
        cache[key] = CacheEntry(image: image, storedAt: now)
        failures.removeValue(forKey: key)
        while cache.count > Self.maxCacheEntries,
              let oldest = cache.min(by: { $0.value.storedAt < $1.value.storedAt })?.key {
            cache.removeValue(forKey: oldest)
        }
    }

    private func recentlyFailed(for key: CacheKey) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let failedAt = failures[key] else { return false }
        guard Date().timeIntervalSince(failedAt) < Self.failureTTL else {
            failures.removeValue(forKey: key)
            return false
        }
        return true
    }

    private func recordFailure(for key: CacheKey) {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        failures = failures.filter { now.timeIntervalSince($0.value) < Self.failureTTL }
        failures[key] = now
    }

    // MARK: - Geometry helpers

    /// Rounds a requested dimension to a 64pt bucket so slightly different
    /// cell sizes across zones share cache entries.
    private static func bucket(_ value: CGFloat) -> Int {
        Int((value / 64).rounded()) * 64
    }

    private static func aspectFit(_ size: CGSize, into maxSize: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else { return maxSize }
        // Never upscale past the window's own point size: capturing
        // a small window into a larger box only manufactures pixels
        // the cell would scale back down.
        let scale = min(maxSize.width / size.width, maxSize.height / size.height, 1)
        return CGSize(width: max(1, size.width * scale),
                      height: max(1, size.height * scale))
    }
}

/// Counting semaphore for captures, with cancellation: a waiter
/// cancelled while queued is resumed with `false` and never runs.
/// Cancellation can race registration (cancel before `acquire`
/// runs, or after the permit was granted), so cancelled/granted
/// IDs are tracked until the matching `acquire`/`release` settles
/// them; IDs are per-request UUIDs, so the sets stay bounded by
/// the number of requests in flight.
private actor CaptureGate {
    private var permits: Int
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private var cancelled: Set<UUID> = []
    private var granted: Set<UUID> = []

    init(permits: Int) {
        self.permits = permits
    }

    /// `true` when a permit was granted (caller must `release`),
    /// `false` when cancelled while queued.
    func acquire(id: UUID) async -> Bool {
        if cancelled.remove(id) != nil { return false }
        if permits > 0, waiters.isEmpty {
            permits -= 1
            granted.insert(id)
            return true
        }
        return await withCheckedContinuation { continuation in
            waiters.append((id: id, continuation: continuation))
        }
    }

    func cancel(id: UUID) {
        if granted.contains(id) {
            // Already running; the caller checks `Task.isCancelled`
            // after acquiring and releases without capturing.
            return
        }
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: index)
            waiter.continuation.resume(returning: false)
        } else {
            // Cancel arrived before `acquire` registered (or,
            // rarely, after `release` — the handler task can lag).
            // Bound the set: forgetting a stale entry only means
            // that request queues, then sees `Task.isCancelled`
            // after acquiring and releases without capturing.
            if cancelled.count > 64 { cancelled.removeAll() }
            cancelled.insert(id)
        }
    }

    func release(id: UUID) {
        granted.remove(id)
        cancelled.remove(id)
        if waiters.isEmpty {
            permits += 1
        } else {
            // Hand the permit straight to the longest-waiting
            // request instead of returning it to the pool.
            let waiter = waiters.removeFirst()
            granted.insert(waiter.id)
            waiter.continuation.resume(returning: true)
        }
    }
}
