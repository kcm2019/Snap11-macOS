import AppKit
import Foundation

/// Windows 11 Snap Assist: after a window is snapped into one zone of a
/// multi-zone layout, a panel overlays the first still-empty zone offering
/// the other open windows as thumbnail cards. Picking one snaps it into
/// that zone and the panel advances to the next empty zone, until the
/// layout is full.
///
/// Dismissal: Esc, the close button, clicking outside the panel, switching
/// Space, or another app activating. Number keys 1-9 pick the matching
/// card (badges shown on the first nine cards).
///
/// Partial groups: however the assist ends — completed, dismissed, or out
/// of candidates — the windows placed so far are recorded as a snap group
/// via `SnapManager.recordGroup(layout:members:)` provided at least two
/// windows were placed (the originally snapped window plus at least one
/// assist pick, or two or more picks). A lone snapped window is not a
/// group, so nothing is recorded for it. Recording happens exactly once
/// per presentation.
///
/// Candidates exclude: the originally snapped window (`excluding`), any
/// window already placed in a filled zone (tracked by ID and by frame
/// match against filled-zone frames, so windows placed before the assist
/// opened are recognised too), minimized and full-screen windows, Snap11
/// itself, apps excluded in settings, and tiny utility windows. If there
/// are no candidates for the next empty zone, the assist dismisses
/// silently (still recording a partial group per the rule above).
@MainActor
final class SnapAssistController: NSObject {

    static let shared = SnapAssistController()

    // NSObject so the close button can use target-action
    // (`closeButton.target = self`, `#selector(closeClicked)`).
    private override init() {
        super.init()
    }

    // MARK: - Presentation state

    private var panel: SnapAssistPanel?
    private var layout: SnapLayout?
    private var screen: NSScreen?
    private var filledZoneIDs: Set<String> = []
    private var excludedID: WindowID?
    /// Windows placed into the layout so far, in placement order. This is
    /// what gets recorded as the snap group.
    private var placedMembers: [WindowInfo] = []
    private var placedIDs: Set<WindowID> = []
    /// The last candidate the user explicitly picked in this assist,
    /// if any. Focus returns to this window when the assist ends —
    /// or, if nothing was picked (cancel), to `excludedID`, the
    /// window that was just snapped. Never to a frame-matched
    /// "discovered occupant": a window underneath the snapped one
    /// can share roughly the filled zone's frame, and raising it on
    /// cancel handed focus to the wrong app (reported Dec 19, 2026).
    private var lastPickedID: WindowID?
    /// Candidates currently shown, for number-key selection.
    private var currentCandidates: [WindowInfo] = []
    /// Candidate cells reused across zone transitions, keyed by window.
    /// A cell carries its loaded thumbnail, so advancing a zone does
    /// not recreate the grid's views or re-request thumbnails for
    /// candidates that were already shown. Pruned to the visible
    /// candidates on every `showPanel` and cleared when the assist
    /// finishes, so it never outlives a presentation.
    private var cellPool: [WindowID: SnapAssistCellView] = [:]

    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    private var workspaceObservers: [NSObjectProtocol] = []
    /// Snapping a picked candidate activates its app; activation-based
    /// dismissal is suppressed briefly around a pick so advancing to the
    /// next zone doesn't immediately dismiss the panel.
    private var suppressActivationDismissUntil = Date.distantPast
    private var isFinishing = false

    private var gap: CGFloat {
        CGFloat(AppSettings.shared.gapPixels)
    }

    // MARK: - Public API

    /// Shows Snap Assist for the first unfilled zone of `layout` on
    /// `screen`. `filledZoneIDs` are the zones already occupied (including
    /// the one just snapped into); `excluding` is the window that was just
    /// snapped. No-ops silently when Snap Assist is disabled, the layout
    /// has a single zone, every zone is filled, or there are no candidate
    /// windows to offer.
    func present(layout: SnapLayout, filledZoneIDs: Set<String>,
                 screen: NSScreen?, excluding: WindowID?) {
        guard AppSettings.shared.snapAssistEnabled else { return }
        guard layout.zones.count > 1 else { return }
        guard layout.zones.contains(where: { !filledZoneIDs.contains($0.id) }) else { return }
        guard let targetScreen = screen ?? NSScreen.main ?? NSScreen.screens.first else { return }

        // A new snap supersedes any assist already on screen; finishing
        // the old one records its partial group if it qualifies. Don't
        // raise its last pick — the window just snapped for this new
        // assist is the one that should be frontmost.
        if panel != nil {
            finish(raiseLastPlaced: false)
        }

        self.layout = layout
        self.screen = targetScreen
        self.filledZoneIDs = filledZoneIDs
        self.excludedID = excluding
        self.placedMembers = []
        self.placedIDs = []
        self.lastPickedID = nil
        self.currentCandidates = []

        // ONE window enumeration for the whole presentation: occupant
        // discovery and candidate filtering both read from this
        // snapshot instead of each walking every app over AX.
        let windows = WindowEngine.shared.allWindows()
        discoverPlacedMembers(from: windows)

        guard let zone = nextUnfilledZone() else {
            resetState()
            return
        }
        let candidates = candidateWindows(from: windows)
        guard !candidates.isEmpty else {
            resetState()
            return
        }

        // The snap that triggered this assist raises/activates the snapped
        // window's app; don't let that activation dismiss us immediately.
        suppressActivationDismissUntil = Date().addingTimeInterval(0.8)
        // Start the (expensive, coalesced) shareable-content fetch now
        // so it overlaps panel construction instead of serialising
        // behind the first cell's thumbnail request.
        ThumbnailProvider.shared.prewarmShareableContent()
        showPanel(for: zone, candidates: candidates)
        installDismissalHandlers()
    }

    /// Dismisses the assist if it is showing, recording a partial group
    /// when at least two windows were placed (see the type documentation).
    func dismiss() {
        finish()
    }

    // MARK: - Candidate selection

    private func nextUnfilledZone() -> SnapZone? {
        layout?.zones.first { !filledZoneIDs.contains($0.id) }
    }

    /// Seeds `placedMembers`/`placedIDs` from the zones that were already
    /// filled when the assist opened: the excluded (just-snapped) window,
    /// plus any window whose frame matches a filled zone's frame.
    /// Reads the caller's single enumeration; never walks AX itself.
    private func discoverPlacedMembers(from windows: [WindowInfo]) {
        guard let layout, let screen else { return }
        let gap = self.gap

        // Seed the just-snapped window FIRST, by ID. It is the known
        // occupant of one filled zone; frame-matching that zone
        // afterwards could instead (or additionally) claim a window
        // underneath it that happens to share roughly the same frame,
        // which then polluted the group and — worse — received focus
        // when the assist was cancelled (reported Dec 19, 2026).
        var accountedFilledZones = 0
        if let excludedID,
           let initial = windows.first(where: { $0.id == excludedID }) {
            placedMembers.append(initial)
            placedIDs.insert(excludedID)
            accountedFilledZones = 1
        }

        // Frame-match only the remaining filled zones (windows placed
        // before this assist opened, in multi-zone starting states).
        let filledZones = layout.zones.filter { filledZoneIDs.contains($0.id) }
        for zone in filledZones.dropFirst(accountedFilledZones) {
            let zoneFrame = SnapGeometry.frame(for: zone, in: screen.visibleFrame, gap: gap)
            let occupant = windows
                .filter { !placedIDs.contains($0.id) && Self.framesApproximatelyEqual($0.frame, zoneFrame) }
                .min { Self.frameDistance($0.frame, zoneFrame) < Self.frameDistance($1.frame, zoneFrame) }
            if let occupant {
                placedMembers.append(occupant)
                placedIDs.insert(occupant.id)
            }
        }
    }

    /// Filters `windows` (the caller's single enumeration — this never
    /// walks AX itself) down to offerable candidates, MRU-first.
    private func candidateWindows(from windows: [WindowInfo]) -> [WindowInfo] {
        guard let layout, let screen else { return [] }
        // Hoisted out of the per-window loop: settings reads, the
        // exclusion list (as a Set, not a linear scan per window),
        // and the filled-zone frames are all computed once.
        let gap = self.gap
        let filledFrames = layout.zones
            .filter { filledZoneIDs.contains($0.id) }
            .map { SnapGeometry.frame(for: $0, in: screen.visibleFrame, gap: gap) }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let excludedBundleIDs = Set(AppSettings.shared.excludedBundleIDs)

        var seen: Set<WindowID> = []
        var result: [WindowInfo] = []
        // allWindows() already excludes Snap11 itself and excluded apps;
        // the checks below are repeated defensively so the assist stays
        // correct even if that contract changes.
        for window in windows {
            guard seen.insert(window.id).inserted else { continue }
            if let excludedID, window.id == excludedID { continue }
            if placedIDs.contains(window.id) { continue }
            if window.isMinimized || window.isFullscreen { continue }
            if window.pid == ownPID { continue }
            if let bundleID = window.bundleID,
               excludedBundleIDs.contains(bundleID) { continue }
            // Skip palettes/inspectors too small to be snap targets.
            if window.frame.width < 80 || window.frame.height < 60 { continue }
            // Already occupying a filled zone (placed before the assist
            // opened, or by an earlier pick whose ID tracking missed).
            if filledFrames.contains(where: { Self.framesApproximatelyEqual(window.frame, $0) }) {
                continue
            }
            result.append(window)
        }

        // Most-recently-used first (the Alt+Tab switcher's MRU order);
        // windows the switcher has never seen sort after all known
        // ones, then alphabetical by app and title.
        let mruRank = Dictionary(
            AltTabSwitcherController.shared.mruOrder.enumerated()
                .map { ($0.element, $0.offset) },
            uniquingKeysWith: { first, _ in first })
        return result.sorted { a, b in
            let rankA = mruRank[a.id] ?? Int.max
            let rankB = mruRank[b.id] ?? Int.max
            if rankA != rankB { return rankA < rankB }
            let byApp = a.appName.localizedCaseInsensitiveCompare(b.appName)
            if byApp != .orderedSame { return byApp == .orderedAscending }
            return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
        }
    }

    private func selectCandidate(at index: Int) {
        guard currentCandidates.indices.contains(index) else { return }
        select(currentCandidates[index])
    }

    private func select(_ candidate: WindowInfo) {
        guard let layout, let screen, let zone = nextUnfilledZone() else {
            finish()
            return
        }

        suppressActivationDismissUntil = Date().addingTimeInterval(0.8)
        // Only mark the zone filled / record the member if the snap
        // actually happened. On failure the panel stays on this zone
        // so the user can pick another candidate (or dismiss).
        guard SnapManager.shared.snap(candidate, to: zone, in: layout, on: screen) else {
            return
        }

        filledZoneIDs.insert(zone.id)
        placedIDs.insert(candidate.id)
        lastPickedID = candidate.id

        guard let nextZone = nextUnfilledZone() else {
            // Layout complete: no next grid to build, so no full AX
            // walk just to refresh one member. The cached snapshot
            // entry plus a single fresh-frame read carries the
            // post-snap frame/title the group records; fall back to
            // the candidate snapshot we already have.
            var refreshed = WindowEngine.shared.cachedWindow(for: candidate.id)
                ?? candidate
            if let frame = WindowEngine.shared.freshFrame(for: candidate.id) {
                refreshed.frame = frame
            }
            placedMembers.append(refreshed)
            finish() // Records the group.
            return
        }

        // Advancing: ONE enumeration after the snap serves both the
        // refreshed placed member (post-snap frame/title for the
        // recorded group) and the next zone's candidate filtering.
        let windows = WindowEngine.shared.allWindows()
        let refreshed = windows.first { $0.id == candidate.id }
        placedMembers.append(refreshed ?? candidate)

        let candidates = candidateWindows(from: windows)
        guard !candidates.isEmpty else {
            finish() // Nothing left to offer; records the partial group.
            return
        }
        showPanel(for: nextZone, candidates: candidates)
    }

    // MARK: - Finishing

    /// Single exit path for completion and every dismissal route. Records
    /// the group exactly once when at least two windows were placed.
    ///
    /// Focus returns after the panel goes away: to the last window
    /// the user explicitly picked, or — on cancel with no pick — to
    /// the window that was just snapped (`excludedID`), so cancelling
    /// leaves the user interacting with the snapped app, not whatever
    /// was underneath it (reported Dec 19, 2026). Deliberately NOT
    /// `placedMembers.last`: that list can contain frame-matched
    /// discovered occupants, which are guesses, not user choices.
    /// The snap itself also raises (see `SnapManager.apply`), but the
    /// panel taking key status could undo that; this final raise —
    /// after `orderOut` — is the one that sticks.
    private func finish(raiseLastPlaced: Bool = true) {
        guard panel != nil || layout != nil else { return }
        guard !isFinishing else { return }
        isFinishing = true
        defer { isFinishing = false }

        if let layout, placedMembers.count >= 2 {
            SnapManager.shared.recordGroup(layout: layout, members: placedMembers)
        }
        let focusReturnID = lastPickedID ?? excludedID
        removeDismissalHandlers()
        panel?.orderOut(nil)
        panel = nil
        resetState()

        if raiseLastPlaced, let focusReturnID {
            WindowEngine.shared.raise(focusReturnID)
        }
    }

    private func resetState() {
        layout = nil
        screen = nil
        filledZoneIDs = []
        excludedID = nil
        placedMembers = []
        placedIDs = []
        lastPickedID = nil
        currentCandidates = []
        // Release pooled cells and cancel any thumbnail loads still
        // queued for them, so a dismissed assist leaves no captures
        // running behind it.
        for cell in cellPool.values { cell.cancelThumbnailLoad() }
        cellPool = [:]
    }

    // MARK: - Dismissal handlers

    private func installDismissalHandlers() {
        removeDismissalHandlers()

        // Clicks in other apps (global monitors don't see our own events).
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let panel = self.panel else { return }
                if !panel.frame.contains(NSEvent.mouseLocation) {
                    self.dismiss()
                }
            }
        }

        // Clicks in our own app but outside the panel.
        localClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            // Local monitors are always invoked on the main thread.
            MainActor.assumeIsolated {
                guard let self, let panel = self.panel else { return event }
                if event.window !== panel {
                    self.dismiss()
                }
                return event
            }
        }

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(workspaceCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, Date() > self.suppressActivationDismissUntil else { return }
                self.dismiss()
            }
        })
        workspaceObservers.append(workspaceCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] notification in
            let activatedPID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication)?.processIdentifier
            Task { @MainActor [weak self] in
                guard let self,
                      Date() > self.suppressActivationDismissUntil,
                      let activatedPID,
                      activatedPID != ProcessInfo.processInfo.processIdentifier
                else { return }
                self.dismiss()
            }
        })
    }

    private func removeDismissalHandlers() {
        if let globalClickMonitor { NSEvent.removeMonitor(globalClickMonitor) }
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor) }
        globalClickMonitor = nil
        localClickMonitor = nil
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            workspaceCenter.removeObserver(observer)
        }
        workspaceObservers = []
    }

    @objc private func closeClicked() {
        dismiss()
    }

    // MARK: - Panel

    /// Shows (or moves) the panel over `zone`'s screen area with a grid of
    /// `candidates`.
    private func showPanel(for zone: SnapZone, candidates: [WindowInfo]) {
        guard let layout, let screen else { return }
        currentCandidates = candidates

        let frame = SnapGeometry.frame(for: zone, in: screen.visibleFrame, gap: gap)
        let isNewPanel = panel == nil
        let panel = self.panel ?? makePanel()
        self.panel = panel

        panel.contentView = makeContentView(
            size: frame.size, layout: layout, candidates: candidates
        )
        // Drop pooled cells for windows no longer offered (the pick
        // just placed, windows that vanished), cancelling their
        // queued thumbnail loads. Cells still offered were reused
        // by `layoutCells` with their thumbnails intact.
        let candidateIDs = Set(candidates.map(\.id))
        for (id, cell) in cellPool where !candidateIDs.contains(id) {
            cell.cancelThumbnailLoad()
            cellPool.removeValue(forKey: id)
        }

        if isNewPanel {
            panel.setFrame(frame, display: false)
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            // Non-activating, but key so Esc / number keys reach us
            // without activating Snap11 over the snapped app.
            panel.makeKey()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                panel.animator().alphaValue = 1
            }
        } else {
            panel.setFrame(frame, display: true, animate: true)
            panel.orderFrontRegardless()
            panel.makeKey()
        }
    }

    private func makePanel() -> SnapAssistPanel {
        let panel = SnapAssistPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hasShadow = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .utilityWindow
        panel.onEscape = { [weak self] in
            Task { @MainActor [weak self] in self?.dismiss() }
        }
        panel.onSelectIndex = { [weak self] index in
            Task { @MainActor [weak self] in self?.selectCandidate(at: index) }
        }
        return panel
    }

    private func makeContentView(size: CGSize, layout: SnapLayout,
                                 candidates: [WindowInfo]) -> NSView {
        let effectView = NSVisualEffectView(frame: CGRect(origin: .zero, size: size))
        effectView.material = .popover
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 12
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 0.5
        effectView.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
        effectView.autoresizingMask = [.width, .height]

        let padding: CGFloat = 14
        let headerHeight: CGFloat = 48
        let footerHeight: CGFloat = 26
        let contentWidth = max(0, size.width - padding * 2)

        // Header: title, progress subtitle, close button.
        let titleLabel = NSTextField(labelWithString: "Snap Assist")
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.frame = CGRect(x: padding, y: size.height - 30,
                                  width: contentWidth - 32, height: 20)
        titleLabel.autoresizingMask = [.width, .minYMargin]
        effectView.addSubview(titleLabel)

        let areaNumber = filledZoneIDs.count + 1
        let subtitle = layout.name.isEmpty
            ? "Choose a window for area \(areaNumber) of \(layout.zones.count)"
            : "\(layout.name) — choose a window for area \(areaNumber) of \(layout.zones.count)"
        let subtitleLabel = NSTextField(labelWithString: subtitle)
        subtitleLabel.font = .systemFont(ofSize: 11)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.frame = CGRect(x: padding, y: size.height - headerHeight + 4,
                                     width: contentWidth - 32, height: 15)
        subtitleLabel.autoresizingMask = [.width, .minYMargin]
        effectView.addSubview(subtitleLabel)

        let closeButton = NSButton(frame: CGRect(x: size.width - padding - 22,
                                                 y: size.height - 32,
                                                 width: 22, height: 22))
        closeButton.isBordered = false
        closeButton.imageScaling = .scaleProportionallyUpOrDown
        if let symbol = NSImage(systemSymbolName: "xmark.circle.fill",
                                accessibilityDescription: "Dismiss Snap Assist") {
            closeButton.image = symbol.withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: 16, weight: .regular)
            )
        }
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        closeButton.autoresizingMask = [.minXMargin, .minYMargin]
        effectView.addSubview(closeButton)

        // Candidate grid in a scroll view (zones can be small, candidate
        // lists long).
        let scrollHeight = max(0, size.height - headerHeight - footerHeight)
        let scrollView = NSScrollView(frame: CGRect(x: padding, y: footerHeight,
                                                    width: contentWidth, height: scrollHeight))
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.autoresizingMask = [.width, .height]

        let grid = SnapAssistGridView()
        grid.frame = CGRect(x: 0, y: 0, width: contentWidth,
                            height: max(scrollHeight, gridHeight(candidates: candidates,
                                                                 width: contentWidth)))
        layoutCells(in: grid, candidates: candidates, width: contentWidth)
        scrollView.documentView = grid
        effectView.addSubview(scrollView)

        // Footer hint.
        let hintLabel = NSTextField(labelWithString: "Click a window to snap it here · 1–9 to choose · Esc to dismiss")
        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.frame = CGRect(x: padding, y: 5, width: contentWidth, height: 15)
        hintLabel.autoresizingMask = [.width, .maxYMargin]
        effectView.addSubview(hintLabel)

        return effectView
    }

    // MARK: - Grid layout

    private static let cellSpacing: CGFloat = 12
    private static let labelRowHeight: CGFloat = 24

    private func gridMetrics(candidates: [WindowInfo], width: CGFloat)
        -> (columns: Int, cellWidth: CGFloat, cellHeight: CGFloat, rows: Int) {
        let spacing = Self.cellSpacing
        var columns = max(1, min(6, Int((width + spacing) / (190 + spacing))))
        columns = min(columns, max(1, candidates.count))
        let cellWidth = min(300, (width - spacing * CGFloat(columns - 1)) / CGFloat(columns))
        let thumbnailHeight = cellWidth * 0.62
        let cellHeight = thumbnailHeight + Self.labelRowHeight + 12
        let rows = Int(ceil(Double(candidates.count) / Double(columns)))
        return (columns, cellWidth, cellHeight, rows)
    }

    private func gridHeight(candidates: [WindowInfo], width: CGFloat) -> CGFloat {
        let metrics = gridMetrics(candidates: candidates, width: width)
        return CGFloat(metrics.rows) * metrics.cellHeight
            + CGFloat(max(0, metrics.rows - 1)) * Self.cellSpacing + 4
    }

    private func layoutCells(in grid: SnapAssistGridView, candidates: [WindowInfo],
                             width: CGFloat) {
        let metrics = gridMetrics(candidates: candidates, width: width)
        let spacing = Self.cellSpacing
        let gridWidth = metrics.cellWidth * CGFloat(metrics.columns)
            + spacing * CGFloat(metrics.columns - 1)
        let xOffset = max(0, (width - gridWidth) / 2)

        for (index, candidate) in candidates.enumerated() {
            let column = index % metrics.columns
            let row = index / metrics.columns
            // Reuse the pooled cell for this window when advancing
            // zones: it keeps its loaded thumbnail, so neither the
            // view nor the capture is redone. Adding it to the new
            // grid removes it from the old one.
            let cell = cellPool[candidate.id] ?? SnapAssistCellView(frame: .zero)
            cellPool[candidate.id] = cell
            cell.frame = CGRect(
                x: xOffset + CGFloat(column) * (metrics.cellWidth + spacing),
                y: CGFloat(row) * (metrics.cellHeight + spacing),
                width: metrics.cellWidth,
                height: metrics.cellHeight
            )
            cell.configure(window: candidate, index: index)
            cell.onClick = { [weak self] in
                Task { @MainActor [weak self] in self?.select(candidate) }
            }
            grid.addSubview(cell)
            // A pooled cell may have been resized for this zone;
            // its hover tracking area is sized from `bounds`.
            cell.updateTrackingAreas()
        }
    }

    // MARK: - Frame comparison

    private static func framesApproximatelyEqual(_ a: CGRect, _ b: CGRect,
                                                 tolerance: CGFloat = 14) -> Bool {
        abs(a.minX - b.minX) <= tolerance
            && abs(a.minY - b.minY) <= tolerance
            && abs(a.width - b.width) <= tolerance
            && abs(a.height - b.height) <= tolerance
    }

    private static func frameDistance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        abs(a.minX - b.minX) + abs(a.minY - b.minY)
            + abs(a.width - b.width) + abs(a.height - b.height)
    }
}

// MARK: - Panel

/// Borderless non-activating panel that can still become key, so Esc and
/// number keys work without activating Snap11.
private final class SnapAssistPanel: NSPanel {

    var onEscape: (() -> Void)?
    var onSelectIndex: ((Int) -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc
            onEscape?()
            return
        }
        // Bare digits only: Cmd/Control/Option+digit belongs to the
        // system / other apps, not to card selection.
        if event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           let characters = event.charactersIgnoringModifiers,
           let number = Int(characters), (1...9).contains(number) {
            onSelectIndex?(number - 1)
            return
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

// MARK: - Grid + cell views

/// Flipped so grid rows lay out top-to-bottom inside the scroll view.
private final class SnapAssistGridView: NSView {
    override var isFlipped: Bool { true }
}

/// One candidate window: live thumbnail (app icon until it loads, and as
/// the permanent fallback without Screen Recording permission), app icon,
/// and title. The whole card is clickable; hover highlights it.
private final class SnapAssistCellView: NSView {

    var onClick: (() -> Void)?

    private let thumbnailView = NSView()
    private let placeholderIconView = NSImageView()
    private let appIconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let badgeLabel = NSTextField(labelWithString: "")
    private var isHovered = false
    private var thumbnailToken = UUID()
    /// Window this cell currently represents (cells are pooled and
    /// reused across Snap Assist zone transitions).
    private var configuredWindowID: WindowID?
    /// In-flight thumbnail load, so dismissal/pruning can cancel it
    /// instead of letting captures run for a panel that is gone.
    /// Cleared when the load finishes, so a failed load can retry
    /// on the next zone transition.
    private var thumbnailTask: Task<Void, Never>?
    private var hasThumbnail = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        thumbnailView.wantsLayer = true
        thumbnailView.layer?.cornerRadius = 6
        thumbnailView.layer?.masksToBounds = true
        thumbnailView.layer?.backgroundColor =
            NSColor.quaternaryLabelColor.withAlphaComponent(0.35).cgColor
        thumbnailView.layer?.contentsGravity = .resizeAspectFill
        addSubview(thumbnailView)

        placeholderIconView.imageScaling = .scaleProportionallyUpOrDown
        thumbnailView.addSubview(placeholderIconView)

        appIconView.imageScaling = .scaleProportionallyUpOrDown
        addSubview(appIconView)

        titleLabel.font = .systemFont(ofSize: 12)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        addSubview(titleLabel)

        badgeLabel.font = .systemFont(ofSize: 10, weight: .semibold)
        badgeLabel.textColor = .white
        badgeLabel.alignment = .center
        badgeLabel.drawsBackground = false
        badgeLabel.isBezeled = false
        badgeLabel.wantsLayer = true
        badgeLabel.layer?.cornerRadius = 4
        badgeLabel.layer?.masksToBounds = true
        badgeLabel.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        badgeLabel.isHidden = true
        addSubview(badgeLabel)

        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) {
        fatalError("SnapAssistCellView is created in code only")
    }

    func configure(window: WindowInfo, index: Int) {
        let isSameWindow = configuredWindowID == window.id
        configuredWindowID = window.id
        isHovered = false

        if !isSameWindow {
            // New window for this (possibly pooled) cell: reset to
            // the app-icon placeholder and drop any previous load.
            cancelThumbnailLoad()
            hasThumbnail = false
            thumbnailView.layer?.contents = nil
            placeholderIconView.isHidden = false
            let icon = Self.appIcon(for: window)
            placeholderIconView.image = icon
            appIconView.image = icon
        }
        titleLabel.stringValue = window.title.isEmpty ? window.appName : window.title
        toolTip = window.title.isEmpty ? window.appName : "\(window.appName) — \(window.title)"
        setAccessibilityLabel(toolTip)

        if index < 9 {
            badgeLabel.stringValue = "\(index + 1)"
            badgeLabel.isHidden = false
        } else {
            badgeLabel.isHidden = true
        }

        // Same window as last zone: the loaded thumbnail (or the
        // load still in flight) is still valid — do not re-request
        // a capture just because the panel advanced. A load that
        // finished with no image retries (the provider negative-
        // caches failures briefly, so this stays cheap).
        if isSameWindow, hasThumbnail || thumbnailTask != nil { return }

        // Load the live thumbnail asynchronously; the app icon stays as
        // placeholder/fallback if capture returns nil (no permission,
        // unmatched window, capture failure).
        let token = UUID()
        thumbnailToken = token
        let maxSize = CGSize(width: max(1, bounds.width - 12),
                             height: max(1, (bounds.width - 12) * 0.62))
        thumbnailTask = Task { @MainActor [weak self] in
            let image = await ThumbnailProvider.shared.thumbnail(
                for: window, maxSize: maxSize
            )
            guard let self, self.thumbnailToken == token else { return }
            self.thumbnailTask = nil
            guard let image else { return }
            self.hasThumbnail = true
            self.thumbnailView.layer?.contents =
                image.cgImage(forProposedRect: nil, context: nil, hints: nil)
            self.placeholderIconView.isHidden = true
        }
    }

    /// Cancels any in-flight thumbnail load and invalidates its
    /// result. Called when the assist finishes or this cell leaves
    /// the candidate pool.
    func cancelThumbnailLoad() {
        thumbnailTask?.cancel()
        thumbnailTask = nil
        thumbnailToken = UUID()
    }

    override func layout() {
        super.layout()
        let inset: CGFloat = 6
        let labelHeight: CGFloat = 18
        let thumbnailHeight = bounds.height - labelHeight - inset * 2 - 4
        thumbnailView.frame = CGRect(x: inset, y: inset + labelHeight + 4,
                                     width: bounds.width - inset * 2,
                                     height: max(0, thumbnailHeight))
        let placeholderSize: CGFloat = 48
        placeholderIconView.frame = CGRect(
            x: (thumbnailView.bounds.width - placeholderSize) / 2,
            y: (thumbnailView.bounds.height - placeholderSize) / 2,
            width: placeholderSize, height: placeholderSize
        )
        appIconView.frame = CGRect(x: inset, y: inset, width: 16, height: 16)
        titleLabel.frame = CGRect(x: inset + 22, y: inset - 1,
                                  width: bounds.width - inset * 2 - 22, height: labelHeight)
        badgeLabel.frame = CGRect(x: inset + 5,
                                  y: thumbnailView.frame.maxY - 21,
                                  width: 16, height: 16)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard isHovered else { return }
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                                xRadius: 9, yRadius: 9)
        NSColor.controlAccentColor.withAlphaComponent(0.14).setFill()
        path.fill()
        NSColor.controlAccentColor.withAlphaComponent(0.55).setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self, userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    /// App icon via the running application (bundle URL), falling back to
    /// a generic window symbol.
    private static func appIcon(for window: WindowInfo) -> NSImage? {
        if let app = NSRunningApplication(processIdentifier: window.pid) {
            if let icon = app.icon {
                return icon
            }
            if let bundleURL = app.bundleURL {
                return NSWorkspace.shared.icon(forFile: bundleURL.path)
            }
        }
        return NSImage(systemSymbolName: "macwindow",
                       accessibilityDescription: window.appName)
    }
}
