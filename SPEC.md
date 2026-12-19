# Snap11 — Specification

Snap11 is a native Swift macOS 14+ menu-bar utility that replicates the
Windows 11 windowing experience: Snap Layouts, Snap Assist, Snap Groups,
drag-to-edge snapping with a ghost preview, Aero Shake, keyboard snapping,
an Option+Tab window switcher, and shared-edge resizing of snapped windows.
It also ships one stretch module beyond Windows 11: PowerToys
FancyZones-style custom zones (§3).

- **Platform:** macOS 14+, Swift 5.9, single app target, no third-party
  dependencies, no private APIs.
- **Form factor:** menu-bar app (`LSUIElement` / accessory activation
  policy, no Dock icon). A settings window and a first-run onboarding
  window are the only conventional windows; everything else is a
  non-activating overlay panel.
- **Verification status:** nothing in this spec has been verified on a real
  Mac yet. Every behaviour below is a build target, not a tested fact; the
  "Done when" checklist at the end is the acceptance test.

---

## 1. Shared contracts

All components code against `Snap11/Core/Contracts.swift` and
`Snap11/Core/AppSettings.swift`. There are no module imports between files;
everything lives in the one app target.

- `WindowID` — `pid` + `elementHash` (hash of the `AXUIElement`). Session
  identity only; never persisted.
- `WindowInfo` — snapshot of another app's window (app name, bundle ID,
  title, frame, minimized/fullscreen/focused flags).
- `SnapZone` / `SnapLayout` — a zone is a normalized rect (unit
  coordinates, bottom-left origin, relative to a screen's `visibleFrame`);
  a layout is a named list of zones.
- `SnapDirection` — `left / right / up / down`.
- `SnapGroup` — windows snapped together into one layout (session state).
- `HotkeyBinding` — Carbon virtual key code + Carbon modifier mask raw
  value, `Codable` for JSON persistence.
- Notifications: `.snapDidComplete` and `.snapGroupCompleted`, with
  `userInfo` keys in `SnapUserInfoKeys` (`layoutID`, `zoneID`, `windowID`).
- `AppSettings.shared` (`@MainActor`, `ObservableObject`) — `gapPixels`
  (default 8), feature toggles `dragSnapEnabled`, `shakeEnabled`,
  `snapAssistEnabled`, `snapLayoutsHoverEnabled`, `altTabEnabled`,
  `sharedEdgeEnabled` (all default `true`), `excludedBundleIDs`,
  `hotkeyOverrides`, and `isExcluded(bundleID:)`. All values persist to
  `UserDefaults` on change and load at init.

### Coordinate convention (load-bearing)

- **Every internal frame is in AppKit global coordinates**: origin at the
  bottom-left of the primary display, y increasing upward. This includes
  `WindowInfo.frame`, overlay panel frames, and computed snap targets.
- **Snap targets are computed inside `NSScreen.visibleFrame`** (so the menu
  bar and Dock are respected), never the full `frame`.
- Normalized zone rects use the same bottom-left origin: `y == 0` is the
  bottom of the visible frame, `y + height == 1` is the top. A "top half"
  zone is therefore `(0, 0.5, 1, 0.5)`, not `(0, 0, 1, 0.5)`.
- **AX conversion lives in exactly one place** — `WindowEngine` /
  `CoordinateConverter`. The Accessibility API (and Core Graphics) use a
  top-left origin at the top-left of the primary display, y increasing
  downward. The conversion is:

  ```
  axRect.origin.x = appKitRect.origin.x
  axRect.origin.y = primaryScreen.frame.maxY - appKitRect.maxY
  ```

  (and the identical formula in reverse; sizes are unchanged). No other
  file may perform this conversion or handle AX coordinates.
- **Gap rule (as implemented in `SnapGeometry`):** the visible frame is
  inset by `gapPixels / 2`, the zone's normalized rect is mapped into
  that container, and the result is inset by another `gapPixels / 2`.
  The two half-insets add up at a screen edge, so the **edge margin is
  the full `gapPixels`**, and adjacent snapped windows are likewise
  `gapPixels` apart (each contributes its own half). A maximized window
  is the visible frame inset by the full `gapPixels` on every side, so
  its edge margin matches. `gapPixels == 0` tiles flush.

---

## 2. Architecture

```
Snap11/
  Core/
    Contracts.swift        shared types + notification names (this spec §1)
    AppSettings.swift      persisted settings (UserDefaults)
  Engine/                  the only AX client
    CoordinateConverter    AppKit <-> AX coordinate conversion (only here)
    WindowEngine           enumerate / move / resize / minimize / raise
                           other apps' windows via AXUIElement
    (plus permission checks, shared-edge resize, input monitoring:
     global hotkeys via a CGEventTap (needed for Option+Tab
     and modifier-release detection), global mouse
     monitoring for drag / shake / hover / shared-edge drags)
  Core/ (cont.)            layout catalog, snap math, group bookkeeping
  UI/                      ghost preview, Snap Layouts flyout, Snap Assist,
                           Option+Tab switcher (all non-activating
                           overlays), menu-bar item + menu, settings
                           window, onboarding
```

Data flow:

1. `WindowEngine` enumerates windows (`AXUIElementCreateApplication` per
   running app, `kAXWindowsAttribute`) and vends `WindowInfo` snapshots in
   AppKit coordinates. It is the only component that touches `AXUIElement`
   or AX coordinates.
2. Input components detect intent (hotkey, drag-to-edge, hover dwell,
   shake, shared-edge drag) and ask the snap layer for a target frame.
3. The snap layer maps a `SnapLayout`/`SnapZone` + screen + gap to an
   AppKit frame and asks `WindowEngine` to apply it (set
   `kAXPositionAttribute` / `kAXSizeAttribute`, in that order, then re-read
   the actual frame — apps may clamp; see Limits).
4. On success, `.snapDidComplete` is posted. Snap Groups form through
   the Snap Assist flow (§4/§5): when Assist ends — layout completed or
   dismissed — a group is recorded if at least two windows were placed,
   and `.snapGroupCompleted` is posted. With Snap Assist disabled, no
   group is recorded. The switcher observes these.
5. Excluded apps (`AppSettings.isExcluded(bundleID:)`) are filtered at
   enumeration time: never moved, never offered in Assist/switcher.
   Snap11's own windows are always excluded. Minimized and fullscreen
   windows are never snap targets (see Limits).

Permissions: Accessibility is required for everything (moving other apps'
windows, global mouse monitoring of drags). Screen Recording is optional
and only affects Snap Assist / switcher thumbnails (§4, §7). The
onboarding window polls permission state; `AppDelegate` also polls while
the app is untrusted and restarts the controllers when Accessibility is
granted, so granting it does not require a relaunch (§9).

---

## 3. Snap Layouts flyout

Windows 11 shows layout choices when hovering the maximize button. Snap11
shows the same flyout from three triggers (see Limits for why the green
button itself cannot be taken over):

- **Hover dwell:** with `snapLayoutsHoverEnabled`, dwelling the pointer
  over a window's green traffic-light button (~450 ms, pointer roughly
  stationary, detected via global mouse-moved monitoring + the focused
  window's frame) opens the flyout next to that window. Moving away
  dismisses it.
- **Hotkey:** `Cmd+Opt+Z` opens the flyout for the focused window,
  centered on its screen (remappable, §6).
- **Drag:** dragging a window to the top-center of the screen shows the
  flyout as a drop target strip (Windows 11 behaviour); hovering a zone
  shows the ghost preview, releasing snaps.

The flyout is a non-activating panel that does not steal focus. It shows
miniature diagrams of the six layouts; hovering a zone highlights it and
shows the ghost preview at full size on the target screen; clicking a zone
snaps the current window into it, then triggers Snap Assist (§4) for the
remaining zones. `Esc`, clicking elsewhere, or moving the pointer away
(for the hover trigger) dismisses it.

### The six layouts

Zone rects are normalized, bottom-left origin (§1). IDs are stable strings.

| Layout ID | Name | Zones (id: x, y, w, h) |
|---|---|---|
| `halves` | Two halves | `half-left`: 0, 0, 0.5, 1 · `half-right`: 0.5, 0, 0.5, 1 |
| `two-thirds` | Main and side | `main-left`: 0, 0, ⅔, 1 · `side-right`: ⅔, 0, ⅓, 1 |
| `three-columns` | Three columns | `column-left`: 0, 0, ⅓, 1 · `column-center`: ⅓, 0, ⅓, 1 · `column-right`: ⅔, 0, ⅓, 1 |
| `main-plus-stacked` | Main and stacked | `main-left`: 0, 0, 0.5, 1 · `top-right`: 0.5, 0.5, 0.5, 0.5 · `bottom-right`: 0.5, 0, 0.5, 0.5 |
| `quarters` | Four quarters | `top-left`: 0, 0.5, 0.5, 0.5 · `top-right`: 0.5, 0.5, 0.5, 0.5 · `bottom-left`: 0, 0, 0.5, 0.5 · `bottom-right`: 0.5, 0, 0.5, 0.5 |
| `center-wide` | Wide center | `column-25-left`: 0, 0, 0.25, 1 · `column-50-center`: 0.25, 0, 0.5, 1 · `column-25-right`: 0.75, 0, 0.25, 1 |

These six, in this order, are the Windows 11 flyout layouts. Zone IDs are
unique within their layout, not necessarily across layouts (e.g.
`main-left` appears twice above), so a zone is always identified by the
(layout ID, zone ID) pair — which is why both notifications carry both.
A seventh layout, `stacked-rows` (two full-width rows: `row-top`
0, 0.5, 1, 0.5 · `row-bottom` 0, 0, 1, 0.5), exists for portrait displays,
where Windows 11 likewise switches to row-based layouts; the flyout may
promote or omit it based on the target screen's aspect ratio.
Mirrored variants (e.g. stack on the left) are reachable by snapping the
first window into the mirrored zone of the same layout from the keyboard /
drag paths; the flyout shows the six canonical diagrams above.

### Stretch module: FancyZones-style custom zones (beyond Windows 11)

Snap11 also ships a FancyZones module. FancyZones is a Microsoft
PowerToys feature, **not** stock Windows 11: where Snap Layouts offers
fixed layouts, FancyZones lets the user draw their own zones. It is
reached from the menu-bar menu — **Custom Zones…** (pick a saved custom
zone for a window) and **Zone Editor…** (draw/edit custom zone layouts,
persisted across launches) — and applying a custom zone honours the same
gap rule (§1). This is a deliberate stretch beyond the Windows 11
behaviour replicated elsewhere in this spec. A Windows 11 taskbar strip
was considered and **dropped**: replacing/supplementing the Dock is out
of scope, and Snap Groups in the menu/switcher (§5, §7) cover the
"return to my window set" use case a taskbar would serve, so no taskbar
is implemented.

---

## 4. Snap Assist

After a window is snapped into a layout that still has empty zones (and
`snapAssistEnabled` is on), Snap Assist presents the remaining zones on
that screen, each showing thumbnails of candidate windows (other visible,
non-minimized, non-fullscreen, non-excluded windows, most-recently-used
first). Clicking a thumbnail snaps that window into the zone and advances
to the next empty zone. However Assist ends — the last zone filled,
`Esc`, clicking outside the zones, or running out of candidates — the
windows placed so far are recorded as a Snap Group (§5) provided at
least two were placed (the originally snapped window plus at least one
Assist pick); a partial group is recorded on dismissal, not only on
completion, and a lone snapped window records nothing. Dismissing leaves
the already-snapped windows where they are. Snap Groups form only
through this flow: with `snapAssistEnabled` off, Assist never presents
and **no group is recorded**, even if the user manually fills a layout.

- Thumbnails come from window capture (ScreenCaptureKit / `CGWindowList`
  image capture). That requires the Screen Recording permission. Without
  it, Assist falls back to app icon + window title cards — fully
  functional, just not photographic. Snap11 must not nag for Screen
  Recording; it is offered once in onboarding/settings as optional.
- Assist never offers the window that was just snapped, minimized windows,
  fullscreen windows, or excluded apps.

## 5. Snap Groups

Snap Groups form through the Snap Assist flow (§4), not by detecting a
filled layout after the fact. When Assist ends — every zone filled, or
dismissed part-way — the participating windows form a `SnapGroup`
(layout ID/name, member `WindowID`s and titles, creation time) provided
at least two windows were placed; a partial group (≥2 placed) is
recorded on dismissal. With Snap Assist disabled in Settings, no group
is recorded at all. Groups are session state only — `WindowID` is not
stable across launches, so groups are not persisted, and a group
dissolves when any member window closes.

- The menu-bar menu lists current groups by layout name + member titles.
  Choosing a group restores it: un-minimizes members, raises them, and
  re-applies their zone frames (in case they were moved).
- Groups also appear as a single entry in the Option+Tab switcher (§7);
  selecting it restores the whole group, mirroring Windows 11 taskbar
  group behaviour.
- `.snapGroupCompleted` is posted when a group forms.

## 6. Drag snap, ghost preview, Aero Shake

With `dragSnapEnabled`, Snap11 watches global mouse events
(`NSEvent.addGlobalMonitorForEvents`) for window drags: mouse-down near
the top edge of a window (title-bar region) followed by movement that
actually moves that window (verified by re-reading its frame — this
distinguishes window drags from text selection, scrollbar drags, etc.).

- **Edge/corner snap:** while dragging, pushing the pointer into a screen
  edge or corner arms a snap target — left/right edge: that half; corner:
  that quarter; top edge: maximize to the visible frame (not native
  fullscreen). A translucent **ghost preview** panel (non-activating,
  click-through, `ignoresMouseEvents`) shows the exact target frame
  (including gap). Releasing the mouse applies the snap and triggers Snap
  Assist for the complementary zone(s); moving away from the edge disarms
  it. Top-center drag shows the layouts strip instead (§3).
- Snap applies to the screen the pointer is on (multi-display aware),
  within that screen's `visibleFrame`.
- The window's pre-snap frame is remembered (per window, session only) so
  keyboard "restore" (§6 table) and dragging a snapped window away can
  return it to its previous size, as in Windows.

**Aero Shake** (with `shakeEnabled`): while dragging a window by its title
bar, rapid horizontal direction reversals (several reversals within a
short window, above a minimum travel distance — thresholds tuned to avoid
false positives from normal dragging) minimize every other visible window
on that screen. Shaking again (or shaking the same window again)
restores the minimized set. Minimizing is via AX
(`kAXMinimizedAttribute`); the animation is macOS's own (see Limits).

## 7. Keyboard snapping and Option+Tab switcher

Windows uses `Win+Arrow`. The Mac equivalent is `Cmd+Opt+Arrow`
(remappable per action via `hotkeyOverrides`; defaults below). Hotkeys are
intercepted with a session `CGEventTap` so they are consumed rather than
also delivered to the front app (a tap is required anyway for
Option+Tab + Option-release detection). Note `Cmd+Opt+Left/Right` is tab
switching in some browsers — that conflict is exactly why every binding is
remappable in Settings. While Snap11 itself is frontmost (Settings /
onboarding), hotkeys pass through so the Settings recorder can capture
currently-bound combos.

| Shortcut | Action |
|---|---|
| `Cmd+Opt+Left` / `Right` | Move between columns (implemented ladder in `SnapManager.CycleState`): unsnapped/custom/maximized or the opposite half → that side's half; opposite-side quarter → same-row quarter on this side (e.g. top-right → top-left); **same-side quarter → that side's half (e.g. Left from top-left quarter → left half)**; top/bottom half → that row's quarter on this side; from the same-side half, restore the pre-snap frame |
| `Cmd+Opt+Up` | Walk up the vertical ladder: bottom quarter → its side's half; half → its top quarter; **top/bottom half, top quarter, unsnapped, or custom → maximized** (visible frame, gap-inset); maximized stays maximized |
| `Cmd+Opt+Down` | Walk down the vertical ladder: maximized → restore pre-snap frame; top quarter → its side's half; half → its bottom quarter; **top/bottom half, bottom quarter, or custom → restore**; unsnapped → minimize |
| `Cmd+Opt+Z` | Open Snap Layouts flyout for the focused window |
| `Cmd+Opt+Shift+Left` / `Right` | Move focused window to adjacent monitor (proportional frame mapping) |
| `Cmd+Opt+Home` | Minimize all other windows |
| `Cmd+Opt+D` | Show desktop (minimize all / restore that set) |
| `Cmd+Opt+M` / `Cmd+Opt+Shift+M` | Minimize all / restore all minimized |
| `Option+Tab` / `Option+Shift+Tab` | Window switcher forward / reverse (below) |

Snapping a minimized or fullscreen window is a no-op (see Limits);
snapping an excluded app is a no-op.

**Option+Tab switcher** (with `altTabEnabled`): holding Option and
pressing Tab shows a centered overlay of window thumbnails (icon + title
fallback without Screen Recording, as in §4), most-recently-used order,
with snap groups as single entries (§5). Tab / Shift+Tab (or arrow keys)
move the selection; releasing Option activates the selected window/group;
`Esc` cancels. This is deliberately **Option**+Tab: Cmd+Tab cannot be
fully replaced (see Limits).

## 8. Shared-edge resize

With `sharedEdgeEnabled`, when two snapped windows share an edge (their
frames abut within the gap, on the same screen, from the same layout),
dragging that shared edge resizes both windows together, preserving the
gap — the Windows 11 behaviour. Implementation: global mouse monitoring
detects a mouse-down in the narrow band along a shared edge (the gap band
plus a few points either side, excluding corners/title bars where the
app's own resize handles live); during the drag, both windows' frames are
updated via AX, throttled to display refresh, clamped so neither window
goes below a sane minimum or leaves the visible frame. If an app refuses
the requested size (minimum size, aspect lock), the pair stops at the
closest achievable split rather than fighting the app (see Limits).

## 9. Settings and onboarding

**Menu bar:** status item with a menu: open Snap Layouts for focused
window, Custom Zones… / Zone Editor… (FancyZones stretch module, §3),
Show Desktop / Minimize All / Restore All, current snap groups (§5),
Settings…, onboarding/permission status, Quit. The menu reflects permission state (e.g. a warning item when
Accessibility is not granted, linking to the right System Settings pane).

**Settings window** (SwiftUI, bound to `AppSettings.shared`):

- Gap slider (`gapPixels`, 0–32) with live value.
- Toggles for each feature flag in `AppSettings`.
- Excluded apps: list of bundle IDs with add (app picker) / remove.
- Hotkeys: each action shows its binding (default or override from
  `hotkeyOverrides`); recording a new shortcut stores a `HotkeyBinding`;
  reset-to-default clears the override.
- Launch at login toggle (`SMAppService.mainApp`, macOS 13+).
- Permission status rows for Accessibility (required) and Screen
  Recording (optional, thumbnails only), each with an "Open System
  Settings" button.

**Onboarding** (first run, and re-openable from the menu): explains what
Snap11 does, requests Accessibility
(`AXIsProcessTrustedWithOptions` with the prompt option, plus a button to
the Accessibility pane in System Settings → Privacy & Security), offers
Screen Recording as optional, and — important — walks the user through
disabling macOS's own tiling so the two systems don't fight: System
Settings → Desktop & Dock → turn off "Drag windows to screen edges to
tile" (and optionally "Tiled windows have margins") on macOS Sequoia+.
Snap11 detects the Accessibility grant live, without a relaunch: the
onboarding window polls permission state (once a second) while it is
open, and `AppDelegate` polls `AXIsProcessTrusted()` while the app is
untrusted and restarts the controllers when the grant lands, so features
enable themselves even if onboarding was closed first. If the grant is
later revoked, features disable themselves and the menu shows the
warning state instead of failing silently or crashing. (Screen Recording
is different: macOS may still require a relaunch before thumbnails start
working — see README.)

---

## 10. Limits (honest)

- **AX is the only sanctioned way to move other apps' windows.** There is
  no public API to position another app's window; the Accessibility API
  (`AXUIElement`, `kAXPositionAttribute`, `kAXSizeAttribute`) is it. It
  requires the user's Accessibility grant, and Snap11 does nothing useful
  without it. No private APIs are used, so this stays notarizable in
  principle — but AX behaviour varies by app and macOS release.
- **Some apps resist.** Apps can enforce minimum sizes, aspect-ratio locks,
  or simply ignore/adjust AX position and size requests (some Electron,
  Java, game, and custom-drawn apps are repeat offenders). Snap11 re-reads
  the frame after applying and treats the actual frame as truth; a window
  that refuses to fit its zone will overlap or leave a gap, and shared-edge
  resize stops at the closest achievable split. This cannot be fixed from
  outside the app.
- **Fullscreen Spaces can't tile.** A window in native fullscreen owns its
  own Space; it cannot be snapped, and other windows cannot be snapped
  "next to" it. Snap11 ignores fullscreen windows as targets and
  candidates. The same applies, practically, to windows on other Spaces:
  Snap11 operates on the current Space's visible windows.
- **The green button belongs to macOS.** Hovering the green traffic-light
  button is owned by macOS — since Sequoia it shows Apple's own tiling
  menu — and there is no supported way to replace or suppress that menu
  from another app. So the Snap Layouts flyout is triggered by hover
  *dwell* detection (best-effort; Apple's menu may also appear), the
  `Cmd+Opt+Z` hotkey, and top-center drag. Recommended setup, covered in
  onboarding: disable native tiling (Desktop & Dock → "Drag windows to
  screen edges to tile" off) so macOS and Snap11 don't both respond to
  the same drag.
- **Spaces can't be managed.** Creating, switching, or closing Spaces has
  no public API (the `CGSSpace` family is private). Snap11 does not
  implement Spaces management — no virtual-desktop switching, no moving
  windows between Spaces — and this is documented here rather than
  attempted with private APIs.
- **Other apps' animations can't be restyled.** Minimize/restore (Aero
  Shake, keyboard minimize) uses each window's own macOS animation (genie
  / scale, per the user's Dock setting). Snap11 cannot substitute a
  Windows-style animation, and AX moves are instant — there is no
  supported way to animate another app's window smoothly, so snaps are
  immediate jumps (the ghost preview is the visual affordance).
- **Cmd+Tab can't be fully replaced.** The system app switcher owns
  Cmd+Tab; a third-party app cannot reliably intercept and suppress it
  (and doing so via event taps is fragile and permission-heavy). Snap11
  therefore provides **Option+Tab** and leaves Cmd+Tab alone.
- **Thumbnails need Screen Recording.** Without that permission, Snap
  Assist and the switcher show app icon + title cards instead of window
  thumbnails. Window titles themselves come from AX and need only
  Accessibility.
- **Window identity is session-scoped.** `WindowID.elementHash` identifies
  an `AXUIElement` for the current session only. Snap groups, pre-snap
  frames, and MRU order are therefore in-memory only and reset on relaunch.
- **Drag/shake/hover detection is heuristic.** Title-bar drags, shake
  gestures, and green-button dwell are inferred from global mouse events
  plus frame changes; unusual apps (custom title bars, drag-anywhere
  windows) and fast mouse work can cause misses or rare false positives.
  Every heuristic feature has its own Settings toggle.
- **Nothing is on-device verified.** This spec and the code written
  against it have not yet been run on a real Mac. AX quirks, multi-display
  coordinate behaviour, Sequoia tiling interactions, and permission flows
  all need the manual pass in the checklist below before any behaviour is
  claimed to work.

---

## 11. Done when

Build / static:

- [ ] Single app target builds clean on macOS 14+ / Swift 5.9 with no
      warnings treated as errors left unaddressed; no private-API symbols.
- [ ] `Contracts.swift` / `AppSettings.swift` match §1 exactly; all other
      files code against them without local redefinitions.
- [ ] AX coordinate conversion exists only in
      `WindowEngine`/`CoordinateConverter` (grep proves it).

On-device (manual, real Mac — none of this is verified yet):

- [ ] First launch: onboarding requests Accessibility and polls for the
      grant; `AppDelegate` polling while untrusted restarts controllers on
      grant, enabling features without relaunch; revoking it shows the
      menu warning state.
- [ ] Flyout opens via hover dwell, `Cmd+Opt+Z`, and top-center drag;
      all six layouts snap the focused window to the exact zone frame
      (gap included) on the correct screen.
- [ ] Snap Assist appears after a partial-layout snap, fills remaining
      zones from thumbnails (and from icon+title cards without Screen
      Recording), and `Esc` dismisses without disturbing snapped windows.
- [ ] Completing a layout via Snap Assist creates a snap group, and
      dismissing Assist with ≥2 windows placed records a partial group
      (with Snap Assist disabled, no group is recorded); restoring it from the
      menu and from Option+Tab un-minimizes, raises, and re-frames all
      members; closing a member dissolves the group.
- [ ] Dragging to each edge/corner shows the ghost at the exact target
      frame and snaps on release; dragging a snapped window away restores
      its pre-snap size.
- [ ] Aero Shake minimizes all other windows; shaking again restores them;
      ordinary fast dragging does not trigger it.
- [ ] Every keyboard shortcut in the §7 table works, including cycling,
      maximize/restore, quarters, and remapped bindings surviving relaunch
      (via `hotkeyOverrides` persistence).
- [ ] Option+Tab / Option+Shift+Tab switcher: MRU order, groups as single
      entries, release-to-activate, `Esc` cancels; Cmd+Tab untouched.
- [ ] Shared-edge drag resizes both snapped windows preserving the gap,
      and stops cleanly at an app's minimum size.
- [ ] Settings persist across relaunch (gap, toggles, exclusions, hotkey
      overrides); excluded apps are never moved or offered; each feature
      toggle fully disables its feature.
- [ ] Multi-display: snapping, ghost, flyout, and Assist all target the
      screen under the pointer/window, respecting each `visibleFrame`
      (menu bar, Dock position).
- [ ] With native Sequoia tiling disabled per onboarding, drags trigger
      Snap11 only; the green-button limitation behaves as documented in
      §10 (Apple's menu may still appear on hover).
- [ ] Fullscreen windows, minimized windows, and Snap11's own windows are
      never snapped or offered as candidates.

## Performance notes (v1.1.0)

- A full `allWindows()` AX enumeration is a cold-path operation only:
  Assist present/advancing pick (1 each), switcher open (1), shake,
  minimize/restore-all, group raise, prune (post-menu-close), deferred
  drag-snapshot refresh (≤1/4s, off input paths), and engine failure
  retries on stale/dead elements. Snap apply, drag down/move/up,
  hover move, hotkey events, shared-edge drag, switcher cycle/commit,
  and menu open are walk-free.
- Cheap window reads: `cachedWindow(for:)` (no AX, may be stale — not
  an existence proof), `freshFrame(for:)` (2 copies, cached element),
  `noteFrame(_:for:)` (cache coherence after Snap11 moves a window),
  `snapshotIfAny()` (last enumeration or empty, never walks).
- Event paths coalesce latest-point-wins (drag, hover, shared-edge);
  release/commit/final geometry always lands synchronously, never
  queued behind stale events. Idle: no repeating timers once
  Accessibility is trusted; onboarding poll is visibility-gated.
- Known tradeoffs: ghost no longer glides between zones (instant
  tracking); hover flyout arming on a just-opened window can take up
  to ~2s + 450ms dwell; first title-bar grab after >30s idle pays one
  enumeration; a hung app can still block the main thread up to the
  0.5s AX messaging timeout per copy/set (lowering it would turn
  timeouts into failure-retry walks).
