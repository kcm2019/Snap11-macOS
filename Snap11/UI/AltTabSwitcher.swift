import AppKit
import Foundation

// MARK: - Option+Tab switcher

/// Windows 11-style Alt+Tab, on Option+Tab (Cmd+Tab belongs to the
/// system and cannot be replaced).
///
/// Driven by `HotkeyManager`'s event tap: `begin` on the first
/// Option+Tab, `cycle` on further Tab / Shift+Tab (arrow keys too),
/// `commit` when Option is released, `cancel` on Esc. Mouse click on
/// a card also commits; hovering moves the selection.
///
/// The panel is a non-activating `NSPanel`, so showing it never steals
/// focus from the window being switched away from. Keyboard input
/// therefore arrives through the event tap, not the panel.
///
/// Order is most-recently-used: the controller keeps its own MRU list
/// of `WindowID`s, seeded from `WindowEngine.allWindows()` order on
/// first use and updated on every commit (the chosen window/group
/// moves to the front). The currently focused window is always pinned
/// first, so the initial selection (second entry, or last when
/// reversing) is the previously used window even if focus changed by
/// mouse since the last switch.
///
/// Snap groups appear as one stacked entry in place of their member
/// windows (at the position of the most recent member); selecting it
/// raises the whole group (un-minimize, re-apply recorded frames,
/// raise in reverse order — the `SnapManager.raiseGroup` effect,
/// minus its enumeration walk, since entries were just enumerated).
/// A group with fewer than two members still present degrades to
/// plain window entries.
///
/// Performance shape: opening costs exactly one `allWindows()`
/// enumeration (the focused window comes from its `isFocused` mark,
/// not a second AX read); the panel/backdrop/grid shell and cells
/// are reused across showings; cycling while held is O(1) (index
/// arithmetic + restyling two cells); thumbnail loads are sized to
/// the cell, selection-first, and cancelled on commit/cancel;
/// commit is raise-only with no walk.
@MainActor
final class AltTabSwitcherController {

    static let shared = AltTabSwitcherController()

    private(set) var isActive = false

    /// One card in the strip: a single window, or a snap group whose
    /// `members` are the member windows still present, in group order.
    private enum Entry {
        case window(WindowInfo)
        case group(SnapGroup, members: [WindowInfo])

        var memberWindows: [WindowInfo] {
            switch self {
            case .window(let window):
                return [window]
            case .group(_, let members):
                return members
            }
        }

        /// Window whose thumbnail/icon represents the card. Switched
        /// directly instead of via `memberWindows`, which allocates
        /// an array for the single-window case on every access.
        var primaryWindow: WindowInfo? {
            switch self {
            case .window(let window):
                return window
            case .group(_, let members):
                return members.first
            }
        }

        /// Second member, shown on the stacked card behind the first.
        var secondaryWindow: WindowInfo? {
            switch self {
            case .window:
                return nil
            case .group(_, let members):
                return members.count > 1 ? members[1] : nil
            }
        }

        var title: String {
            switch self {
            case .window(let window):
                return window.title.isEmpty ? window.appName : window.title
            case .group(let group, let members):
                var seen: Set<String> = []
                var appNames: [String] = []
                for member in members where seen.insert(member.appName).inserted {
                    appNames.append(member.appName)
                }
                if !appNames.isEmpty {
                    return appNames.joined(separator: " + ")
                }
                return group.memberTitles.first ?? group.layoutName
            }
        }

        var subtitle: String {
            switch self {
            case .window(let window):
                return window.isMinimized
                    ? "\(window.appName) · Minimized"
                    : window.appName
            case .group(let group, let members):
                return "Snap Group · \(group.layoutName) · \(members.count) windows"
            }
        }

        var isGroup: Bool {
            if case .group = self { return true }
            return false
        }
    }

    /// Panel, backdrop, and grid shell are created once and reused
    /// across showings (only the row stacks and cell contents are
    /// rebuilt); recreating an `NSPanel` + visual-effect view on
    /// every Option+Tab was pure window-server churn on the open
    /// path. Retained while idle — a few views, no timers or
    /// observers — and emptied on teardown so no thumbnails are
    /// held between showings.
    private var panel: NSPanel?
    private var backdrop: NSVisualEffectView?
    private var grid: NSStackView?

    /// Cells returned on teardown for reuse on the next showing,
    /// capped so a one-off many-window showing does not retain
    /// dozens of views forever.
    private var cellPool: [AltTabCellView] = []
    private static let maxPooledCells = 24

    private var cells: [AltTabCellView] = []
    private var entries: [Entry] = []
    private var selectedIndex = 0
    private var columnCount = 1

    /// Frame of the focused window as found during `buildEntries`,
    /// so `showPanel` can pick a screen without a second
    /// `focusedWindow()` AX read.
    private var focusedFrameForPanel: NSRect?

    /// Thumbnail request size for the current showing, derived from
    /// the actual (possibly shrunk) cell size in `showPanel`.
    private var thumbnailMaxSize = NSSize(width: 400, height: 250)

    /// In-flight thumbnail loads for the current showing, cancelled
    /// on commit/cancel so a quick tap-and-release does not leave a
    /// grid's worth of captures competing with the raise.
    private var thumbnailTasks: [Task<Void, Never>] = []

    /// Most-recently-used window IDs, front = most recent. Seeded
    /// from `allWindows()` order the first time the switcher opens;
    /// see the class doc comment.
    private var mruWindowIDs: [WindowID] = []

    /// Read-only view of the MRU list (front = most recent), exposed
    /// so Snap Assist can offer candidates in most-recently-used
    /// order. Empty until the switcher has opened at least once.
    var mruOrder: [WindowID] { mruWindowIDs }

    /// Bumped on every begin/commit/cancel so thumbnail loads from a
    /// previous showing can never paint into a later one.
    private var generation = 0

    /// Pointer position when the panel appeared; hover selection is
    /// ignored until the pointer actually moves, so the card that
    /// happens to be under the cursor does not steal the selection.
    private var mouseLocationAtShow: NSPoint = .zero

    private init() {}

    // MARK: - Lifecycle (called by HotkeyManager)

    func begin(reverse: Bool) {
        guard !isActive else {
            cycle(reverse: reverse)
            return
        }

        let built = buildEntries()
        guard !built.isEmpty else { return }

        entries = built
        // Forward: pre-select the previous window (index 1), so a
        // quick Option+Tab tap-and-release toggles between two
        // windows. Reverse: pre-select the least recent entry.
        if reverse {
            selectedIndex = entries.count - 1
        } else {
            selectedIndex = entries.count > 1 ? 1 : 0
        }

        generation += 1
        isActive = true
        mouseLocationAtShow = NSEvent.mouseLocation
        showPanel()
        updateSelection(previousIndex: nil)
        loadThumbnails(generation: generation)
    }

    /// Per-keypress cost while held is O(1): index arithmetic plus
    /// restyling the previously and newly selected cells only. No
    /// re-enumeration, no thumbnail refetch, no walk over all cells.
    func cycle(reverse: Bool) {
        guard isActive, entries.count > 1 else { return }
        let previous = selectedIndex
        let delta = reverse ? -1 : 1
        selectedIndex = (selectedIndex + delta + entries.count) % entries.count
        updateSelection(previousIndex: previous)
    }

    /// Arrow Up/Down movement in the grid (same row wrap semantics as
    /// Tab cycling). Internal: used by `HotkeyManager`.
    func moveSelection(byRows rows: Int) {
        guard isActive, entries.count > 1 else { return }
        let previous = selectedIndex
        let delta = rows * columnCount
        selectedIndex = ((selectedIndex + delta) % entries.count
            + entries.count) % entries.count
        updateSelection(previousIndex: previous)
    }

    func commit() {
        guard isActive, entries.indices.contains(selectedIndex) else {
            cancel()
            return
        }
        let entry = entries[selectedIndex]
        teardown()

        // The chosen window(s) become most-recently-used.
        let chosenIDs = entry.memberWindows.map(\.id)
        if !chosenIDs.isEmpty {
            let chosenSet = Set(chosenIDs)
            mruWindowIDs = chosenIDs + mruWindowIDs.filter { !chosenSet.contains($0) }
        }

        // Commit is raise-only: no enumeration walk on the key-up
        // path. Entries were enumerated at `begin`, so member
        // existence/exclusion facts are already in hand.
        switch entry {
        case .window(let window):
            if window.isMinimized {
                WindowEngine.shared.unminimize(window.id)
            }
            WindowEngine.shared.raise(window.id)
        case .group(let group, let members):
            // Same effect as `SnapManager.raiseGroup` — un-minimize,
            // re-apply the recorded frame, raise, in reverse order
            // so the first member ends frontmost — but without its
            // existence-proof `allWindows()` walk, which would repeat
            // the enumeration `begin` just did. A member closed
            // while the switcher was held is skipped via a cheap
            // freshFrame existence check (2 AX copies); without it,
            // each failing engine call would pay a failure walk —
            // up to 3 enumerations on the commit path (Checker M4).
            for member in members.reversed() {
                guard !AppSettings.shared.isExcluded(bundleID: member.bundleID),
                      WindowEngine.shared.freshFrame(for: member.id) != nil
                else { continue }
                WindowEngine.shared.unminimize(member.id)
                if let frame = group.memberFrames[member.id] {
                    WindowEngine.shared.setFrame(frame, for: member.id)
                }
                WindowEngine.shared.raise(member.id)
            }
        }
    }

    func cancel() {
        guard isActive else { return }
        teardown()
    }

    private func teardown() {
        isActive = false
        generation += 1
        // Stop thumbnail work for the showing that just ended; the
        // generation bump above also stops any load that completes
        // anyway from painting into a later showing.
        for task in thumbnailTasks { task.cancel() }
        thumbnailTasks = []
        panel?.orderOut(nil)
        // Empty the reused shell so cells/thumbnails are not retained
        // between showings; the panel/backdrop/grid themselves stay
        // for the next open.
        if let grid {
            for row in grid.arrangedSubviews {
                grid.removeArrangedSubview(row)
                row.removeFromSuperview()
            }
        }
        for cell in cells where cellPool.count < Self.maxPooledCells {
            cellPool.append(cell)
        }
        cells = []
        entries = []
        selectedIndex = 0
        focusedFrameForPanel = nil
    }

    // MARK: - Entry building / MRU

    private func buildEntries() -> [Entry] {
        // allWindows() already excludes Snap11 itself, excluded apps,
        // and (without Accessibility) returns empty.
        var seen: Set<WindowID> = []
        let windows = WindowEngine.shared.allWindows().filter {
            seen.insert($0.id).inserted
        }
        guard !windows.isEmpty else { return [] }
        let windowsByID = Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0) })

        // MRU order: focused window pinned first, then known MRU
        // order, then never-seen windows in allWindows() order
        // (sorted(by:) is stable, so unknowns keep that order).
        let rank = Dictionary(
            mruWindowIDs.enumerated().map { ($0.element, $0.offset) },
            uniquingKeysWith: { first, _ in first })
        var ordered = windows.sorted {
            (rank[$0.id] ?? Int.max) < (rank[$1.id] ?? Int.max)
        }
        // The enumeration already marks the frontmost app's focused
        // window (`isFocused`), so pinning it needs no second AX
        // read. Only when no enumerated window is focused — the
        // focused window was filtered out of the enumeration (sheet,
        // dialog) or its app is excluded — fall back to a direct
        // `focusedWindow()` read, purely to keep the panel on the
        // same screen as before; it cannot be pinned either way if
        // it is not in `windowsByID`.
        if let current = windows.first(where: { $0.isFocused }) {
            focusedFrameForPanel = current.frame
            if let index = ordered.firstIndex(where: { $0.id == current.id }),
               index != 0 {
                ordered.remove(at: index)
                ordered.insert(current, at: 0)
            }
        } else if let focused = WindowEngine.shared.focusedWindow() {
            focusedFrameForPanel = focused.frame
            if let current = windowsByID[focused.id],
               let index = ordered.firstIndex(where: { $0.id == current.id }),
               index != 0 {
                ordered.remove(at: index)
                ordered.insert(current, at: 0)
            }
        } else {
            focusedFrameForPanel = nil
        }

        // Resolve snap groups against windows that still exist.
        // Groups with >= 2 live members become a single entry and
        // suppress their members' individual cards.
        struct ResolvedGroup {
            let group: SnapGroup
            let members: [WindowInfo]
        }
        var resolvedGroups: [ResolvedGroup] = []
        var groupedIDs: Set<WindowID> = []
        for group in SnapManager.shared.groups {
            let members = group.members.compactMap { windowsByID[$0] }
            guard members.count >= 2 else { continue }
            // A window belongs to at most one shown group; the most
            // recent group (groups are newest-first) claims it.
            guard members.allSatisfy({ !groupedIDs.contains($0.id) }) else { continue }
            resolvedGroups.append(ResolvedGroup(group: group, members: members))
            groupedIDs.formUnion(members.map(\.id))
        }
        // Anchor each group card at its most recent member's
        // position in the MRU order. Position lookup via a map keeps
        // this O(windows + members) instead of scanning `ordered`
        // (with a linear member search) once per group. Anchors are
        // distinct members — a window belongs to at most one shown
        // group — so plain assignment cannot collide.
        let positionByID = Dictionary(
            ordered.enumerated().map { ($0.element.id, $0.offset) },
            uniquingKeysWith: { first, _ in first })
        var groupByFirstMemberID: [WindowID: ResolvedGroup] = [:]
        for resolved in resolvedGroups {
            guard let anchor = resolved.members.min(by: {
                (positionByID[$0.id] ?? Int.max) < (positionByID[$1.id] ?? Int.max)
            }) else { continue }
            groupByFirstMemberID[anchor.id] = resolved
        }

        var result: [Entry] = []
        for window in ordered {
            if let resolved = groupByFirstMemberID[window.id] {
                result.append(.group(resolved.group, members: resolved.members))
            } else if groupedIDs.contains(window.id) {
                continue // represented by its group card
            } else {
                result.append(.window(window))
            }
        }

        // Refresh the MRU seed to exactly what was shown (group
        // members expanded at the group's position), so ordering
        // stays coherent across showings even after cancels.
        mruWindowIDs = result.flatMap { $0.memberWindows.map(\.id) }
        return result
    }

    // MARK: - Panel

    private func showPanel() {
        let visible = targetVisibleFrame()

        // Card geometry: Win11-ish 212x172 cards, up to 7 across,
        // wrapping into a grid; shrink uniformly if many windows
        // would overflow the screen height.
        let spacing: CGFloat = 8
        let padding: CGFloat = 16
        var cellWidth: CGFloat = 212
        var cellHeight: CGFloat = 172

        let maxColumnsByWidth = max(1, Int(
            (visible.width * 0.94 - padding * 2 + spacing) / (cellWidth + spacing)))
        let columns = max(1, min(entries.count, maxColumnsByWidth, 7))
        let rows = Int(ceil(Double(entries.count) / Double(columns)))
        columnCount = columns

        let neededHeight = CGFloat(rows) * cellHeight
            + CGFloat(rows - 1) * spacing + padding * 2
        if neededHeight > visible.height * 0.94 {
            let scale = max(0.6,
                (visible.height * 0.94 - padding * 2 - CGFloat(rows - 1) * spacing)
                    / (CGFloat(rows) * cellHeight))
            cellWidth *= scale
            cellHeight *= scale
        }
        let contentSize = NSSize(
            width: CGFloat(columns) * cellWidth
                + CGFloat(columns - 1) * spacing + padding * 2,
            height: CGFloat(rows) * cellHeight
                + CGFloat(rows - 1) * spacing + padding * 2)

        // Thumbnail area is the cell minus padding/labels (see
        // AltTabCellView.layout), in POINTS: ThumbnailProvider
        // multiplies by the window screen's backing scale itself,
        // so requesting 2x here double-scaled to 4x cell pixels on
        // Retina (Checker M3). Caps are the old 400x250 halved.
        thumbnailMaxSize = NSSize(
            width: min(200, max(80, cellWidth - 16)),
            height: min(125, max(60, cellHeight - 54)))

        // Build cells, reusing pooled ones where possible. App icons
        // are fetched once per app, not once per window.
        var iconByPID: [Int32: NSImage] = [:]
        cells = entries.enumerated().map { index, entry in
            let cell = dequeueCell(isGroup: entry.isGroup)
            let icon = entry.primaryWindow.flatMap { window -> NSImage? in
                if let cached = iconByPID[window.pid] { return cached }
                let fetched = Self.appIcon(for: window)
                if let fetched { iconByPID[window.pid] = fetched }
                return fetched
            }
            cell.configure(
                title: entry.title,
                subtitle: entry.subtitle,
                icon: icon,
                badgeText: entry.isGroup ? "Group" : nil)
            cell.onClick = { [weak self] in
                guard let self, self.isActive,
                      self.entries.indices.contains(index) else { return }
                self.selectedIndex = index
                self.commit()
            }
            cell.onHover = { [weak self] in
                guard let self, self.isActive,
                      self.entries.indices.contains(index) else { return }
                let mouse = NSEvent.mouseLocation
                let moved = hypot(mouse.x - self.mouseLocationAtShow.x,
                                  mouse.y - self.mouseLocationAtShow.y)
                guard moved > 4, index != self.selectedIndex else { return }
                let previous = self.selectedIndex
                self.selectedIndex = index
                self.updateSelection(previousIndex: previous)
            }
            cell.setSize(width: cellWidth, height: cellHeight)
            return cell
        }

        // Reused panel/backdrop/grid shell; only row stacks are new.
        let panel = ensurePanelShell(padding: padding, spacing: spacing)
        guard let grid else { return }
        for row in 0..<rows {
            let rowStack = NSStackView()
            rowStack.orientation = .horizontal
            rowStack.alignment = .centerY
            rowStack.spacing = spacing
            for column in 0..<columns {
                let index = row * columns + column
                if index < cells.count {
                    rowStack.addArrangedSubview(cells[index])
                } else {
                    let spacer = NSView()
                    spacer.widthAnchor.constraint(equalToConstant: cellWidth).isActive = true
                    spacer.heightAnchor.constraint(equalToConstant: cellHeight).isActive = true
                    rowStack.addArrangedSubview(spacer)
                }
            }
            grid.addArrangedSubview(rowStack)
        }

        panel.setContentSize(contentSize)
        panel.setFrameOrigin(NSPoint(
            x: visible.midX - contentSize.width / 2,
            y: visible.midY - contentSize.height / 2))
        panel.orderFrontRegardless()
    }

    /// A pooled cell of the right kind, or a fresh one. Pooled cells
    /// are reset by `configure` before use.
    private func dequeueCell(isGroup: Bool) -> AltTabCellView {
        if let index = cellPool.firstIndex(where: { $0.isGroupCard == isGroup }) {
            return cellPool.remove(at: index)
        }
        return AltTabCellView(isGroup: isGroup)
    }

    /// Creates the panel/backdrop/grid shell on first use and
    /// returns the (possibly reused) panel. The shell's geometry
    /// constraints are installed once; per showing only the grid's
    /// row stacks and the panel size/origin change.
    private func ensurePanelShell(padding: CGFloat, spacing: CGFloat) -> NSPanel {
        if let panel, backdrop != nil, grid != nil {
            return panel
        }

        // Grid of row stacks; pad the last row with spacers so cards
        // stay column-aligned (rows are added per showing).
        let grid = NSStackView()
        grid.orientation = .vertical
        grid.alignment = .leading
        grid.spacing = spacing
        grid.translatesAutoresizingMaskIntoConstraints = false

        // Acrylic-style backdrop, forced dark like Win11's switcher.
        let backdrop = NSVisualEffectView()
        backdrop.material = .hudWindow
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = 12
        backdrop.layer?.masksToBounds = true
        backdrop.layer?.borderWidth = 1
        backdrop.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        backdrop.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor, constant: padding),
            grid.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor, constant: -padding),
            grid.topAnchor.constraint(equalTo: backdrop.topAnchor, constant: padding),
            grid.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor, constant: -padding),
        ])

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: NSSize(width: 320, height: 200)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary,
                                    .transient, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        panel.contentView = backdrop

        self.panel = panel
        self.backdrop = backdrop
        self.grid = grid
        return panel
    }

    /// Visible frame of the screen the switcher appears on: the one
    /// holding the focused window, else the main screen. Uses the
    /// focused frame captured during `buildEntries` — no AX read
    /// here. Window frames are AppKit coordinates (see
    /// Contracts.swift), same space as NSScreen.
    private func targetVisibleFrame() -> NSRect {
        if let frame = focusedFrameForPanel, !frame.isEmpty {
            let center = NSPoint(x: frame.midX, y: frame.midY)
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
                return screen.visibleFrame
            }
        }
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            return screen.visibleFrame
        }
        return NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    /// Restyles only the previously and newly selected cells — O(1)
    /// per cycle keypress/hover, independent of entry count.
    /// `previousIndex` is `nil` on first show, when every cell is
    /// already in the unselected state (fresh or reset on reuse).
    private func updateSelection(previousIndex: Int?) {
        if let previousIndex, previousIndex != selectedIndex,
           cells.indices.contains(previousIndex) {
            cells[previousIndex].setSelected(false)
        }
        if cells.indices.contains(selectedIndex) {
            cells[selectedIndex].setSelected(true)
        }
    }

    // MARK: - Thumbnails

    /// Every entry is visible in the grid (it shrinks to fit rather
    /// than scrolling), so every card gets a thumbnail request — but
    /// sized to the actual cell, ordered nearest-the-selection
    /// first, and stored so commit/cancel can cancel the lot. The
    /// stacked second member is mostly occluded by the primary card,
    /// so it is requested at half size and utility priority.
    /// Cancellation is cooperative: a capture already inside
    /// `ThumbnailProvider` may still finish, but it will not paint
    /// (generation check) and no further requests start.
    private func loadThumbnails(generation: Int) {
        let maxSize = thumbnailMaxSize
        let secondaryMaxSize = NSSize(
            width: max(80, maxSize.width / 2),
            height: max(60, maxSize.height / 2))
        let selected = selectedIndex
        let orderedIndices = entries.indices.sorted {
            abs($0 - selected) < abs($1 - selected)
        }
        for index in orderedIndices {
            let entry = entries[index]
            if let primary = entry.primaryWindow {
                thumbnailTasks.append(Task(priority: .userInitiated) { [weak self] in
                    guard !Task.isCancelled else { return }
                    let image = await ThumbnailProvider.shared.thumbnail(
                        for: primary, maxSize: maxSize)
                    guard !Task.isCancelled, let self, self.isActive,
                          self.generation == generation,
                          self.cells.indices.contains(index) else { return }
                    self.cells[index].setThumbnail(image)
                })
            }
            if let secondary = entry.secondaryWindow {
                thumbnailTasks.append(Task(priority: .utility) { [weak self] in
                    guard !Task.isCancelled else { return }
                    let image = await ThumbnailProvider.shared.thumbnail(
                        for: secondary, maxSize: secondaryMaxSize)
                    guard !Task.isCancelled, let self, self.isActive,
                          self.generation == generation,
                          self.cells.indices.contains(index) else { return }
                    self.cells[index].setStackThumbnail(image)
                })
            }
        }
    }

    /// Shared fallback icon, created once instead of per entry.
    private static let fallbackIcon = NSImage(
        systemSymbolName: "macwindow", accessibilityDescription: nil)

    private static func appIcon(for window: WindowInfo) -> NSImage? {
        if let app = NSRunningApplication(processIdentifier: window.pid),
           let icon = app.icon {
            return icon
        }
        if let bundleID = window.bundleID,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return fallbackIcon
    }
}

// MARK: - Card view

/// One switcher card: window thumbnail (app-icon fallback), app icon,
/// title, and subtitle. Group cards get offset stacked cards behind
/// the thumbnail, the second member's thumbnail on the top stack card,
/// and a "Group" badge.
///
/// Layout is manual (frames in `layout()`) because the card is a fixed
/// size chosen by the controller and may be scaled down for grids.
private final class AltTabCellView: NSView {

    var onClick: (() -> Void)?
    var onHover: (() -> Void)?

    private let isGroup: Bool

    /// Whether this is a group (stacked) card; the controller pools
    /// cells by kind, since the stack cards are fixed at init.
    var isGroupCard: Bool { isGroup }

    private var selectedState = false
    private var widthConstraint: NSLayoutConstraint?
    private var heightConstraint: NSLayoutConstraint?
    private let stackCards: [NSImageView]
    private let thumbnailBackdrop = NSView()
    private let thumbnailView = NSImageView()
    private let fallbackIconView = NSImageView()
    private let appIconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let badgeLabel = NSTextField(labelWithString: "")
    private var trackingArea: NSTrackingArea?

    init(isGroup: Bool) {
        self.isGroup = isGroup
        self.stackCards = isGroup ? [NSImageView(), NSImageView()] : []
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 0

        for card in stackCards {
            card.wantsLayer = true
            card.layer?.cornerRadius = 8
            card.layer?.masksToBounds = true
            card.layer?.backgroundColor =
                NSColor.white.withAlphaComponent(0.10).cgColor
            card.layer?.borderWidth = 1
            card.layer?.borderColor =
                NSColor.white.withAlphaComponent(0.16).cgColor
            card.imageScaling = .scaleProportionallyUpOrDown
            addSubview(card)
        }

        thumbnailBackdrop.wantsLayer = true
        thumbnailBackdrop.layer?.cornerRadius = 8
        thumbnailBackdrop.layer?.backgroundColor =
            NSColor.black.withAlphaComponent(0.28).cgColor
        thumbnailBackdrop.layer?.borderWidth = 1
        thumbnailBackdrop.layer?.borderColor =
            NSColor.white.withAlphaComponent(0.12).cgColor
        addSubview(thumbnailBackdrop)

        thumbnailView.imageScaling = .scaleProportionallyUpOrDown
        thumbnailView.wantsLayer = true
        thumbnailView.layer?.cornerRadius = 8
        thumbnailView.layer?.masksToBounds = true
        thumbnailView.isHidden = true
        addSubview(thumbnailView)

        fallbackIconView.imageScaling = .scaleProportionallyUpOrDown
        addSubview(fallbackIconView)

        appIconView.imageScaling = .scaleProportionallyUpOrDown
        addSubview(appIconView)

        titleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.cell?.usesSingleLineMode = true
        addSubview(titleLabel)

        subtitleLabel.font = .systemFont(ofSize: 10.5)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.maximumNumberOfLines = 1
        subtitleLabel.cell?.usesSingleLineMode = true
        addSubview(subtitleLabel)

        badgeLabel.font = .systemFont(ofSize: 10, weight: .semibold)
        badgeLabel.textColor = .white
        badgeLabel.alignment = .center
        badgeLabel.wantsLayer = true
        badgeLabel.layer?.cornerRadius = 6
        badgeLabel.layer?.masksToBounds = true
        badgeLabel.layer?.backgroundColor =
            NSColor.black.withAlphaComponent(0.55).cgColor
        badgeLabel.isHidden = true
        addSubview(badgeLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("AltTabCellView is created in code only")
    }

    /// Fixed card size for this showing. Constraints are created
    /// once and their constants updated on reuse, instead of adding
    /// a fresh pair every showing.
    func setSize(width: CGFloat, height: CGFloat) {
        if let widthConstraint, let heightConstraint {
            widthConstraint.constant = width
            heightConstraint.constant = height
        } else {
            let widthConstraint = widthAnchor.constraint(equalToConstant: width)
            let heightConstraint = heightAnchor.constraint(equalToConstant: height)
            widthConstraint.isActive = true
            heightConstraint.isActive = true
            self.widthConstraint = widthConstraint
            self.heightConstraint = heightConstraint
        }
    }

    func configure(title: String, subtitle: String, icon: NSImage?, badgeText: String?) {
        // Reset any state a previous showing left on a pooled cell:
        // thumbnails, selection, and click/hover handlers (the
        // controller installs fresh handlers after configuring).
        onClick = nil
        onHover = nil
        thumbnailView.image = nil
        thumbnailView.isHidden = true
        fallbackIconView.isHidden = false
        for card in stackCards { card.image = nil }
        setSelected(false)
        titleLabel.stringValue = title
        subtitleLabel.stringValue = subtitle
        appIconView.image = icon
        fallbackIconView.image = icon
        if let badgeText {
            badgeLabel.stringValue = badgeText
            badgeLabel.isHidden = false
        } else {
            badgeLabel.isHidden = true
        }
        needsLayout = true
    }

    /// `nil` (no Screen Recording permission, minimized window, …)
    /// keeps the app-icon fallback.
    func setThumbnail(_ image: NSImage?) {
        guard let image else { return }
        thumbnailView.image = image
        thumbnailView.isHidden = false
        fallbackIconView.isHidden = true
    }

    func setStackThumbnail(_ image: NSImage?) {
        guard let image, let topCard = stackCards.last else { return }
        topCard.image = image
    }

    func setSelected(_ selected: Bool) {
        // No-op when unchanged, so restyling never allocates colors
        // for cells whose state did not move.
        guard selected != selectedState else { return }
        selectedState = selected
        if selected {
            layer?.backgroundColor =
                NSColor.controlAccentColor.withAlphaComponent(0.32).cgColor
            layer?.borderWidth = 2
            layer?.borderColor = NSColor.controlAccentColor.cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            layer?.borderWidth = 0
            layer?.borderColor = nil
        }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let padding: CGFloat = 8
        let width = bounds.width
        let height = bounds.height

        // Label block at the bottom: subtitle row, then icon + title.
        subtitleLabel.frame = NSRect(
            x: padding, y: padding,
            width: width - padding * 2, height: 14)
        appIconView.frame = NSRect(x: padding, y: padding + 15, width: 16, height: 16)
        titleLabel.frame = NSRect(
            x: padding + 21, y: padding + 14,
            width: width - padding * 2 - 21, height: 17)

        // Thumbnail area fills the rest. Group cards shrink it a
        // little so the stacked cards peek out at the top-right.
        var thumbFrame = NSRect(
            x: padding, y: padding + 38,
            width: width - padding * 2,
            height: height - padding * 2 - 38)
        if isGroup {
            thumbFrame.size.width -= 7
            thumbFrame.size.height -= 7
            for (offset, card) in stackCards.enumerated() {
                let shift = CGFloat(offset + 1) * 3.5
                card.frame = thumbFrame.offsetBy(dx: shift, dy: shift)
            }
        }
        thumbnailBackdrop.frame = thumbFrame
        thumbnailView.frame = thumbFrame

        let fallbackSize: CGFloat = 52
        fallbackIconView.frame = NSRect(
            x: thumbFrame.midX - fallbackSize / 2,
            y: thumbFrame.midY - fallbackSize / 2,
            width: fallbackSize, height: fallbackSize)

        if !badgeLabel.isHidden {
            badgeLabel.sizeToFit()
            let badgeWidth = badgeLabel.frame.width + 12
            let badgeHeight: CGFloat = 18
            badgeLabel.frame = NSRect(
                x: thumbFrame.maxX - badgeWidth - 6,
                y: thumbFrame.maxY - badgeHeight - 6,
                width: badgeWidth, height: badgeHeight)
        }
    }

    // MARK: Mouse

    /// The panel is non-activating; accept the first click so a
    /// single click selects and commits.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    override func mouseEntered(with event: NSEvent) {
        onHover?()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }
}
