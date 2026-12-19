# Snap11 — Architecture

Companion to `AGENTS.md` (rules and invariants) and `SPEC.md` (the original
build specification with acceptance checklist). This file describes how the
code is actually organized today; update it in the same change as any
structural move.

## Shape

Single app target, no third-party dependencies, no private APIs. SwiftUI
for Settings/onboarding surfaces, AppKit for everything else. All
components code against `Snap11/Core/Contracts.swift` and
`Snap11/Core/AppSettings.swift`; there are no module imports between files.

```
Snap11/
  App/      Snap11App (entry, Settings scene only), AppDelegate
  Core/     Contracts, AppSettings, LayoutCatalog, SnapGeometry, SnapManager
  Engine/   WindowEngine, HotkeyManager, DragSnapController,
            SharedEdgeResize, ThumbnailProvider, AccessibilityPermission,
            CoordinateConverter
  UI/       MenuBarController, SettingsView, OnboardingView,
            SnapLayoutsFlyout, SnapAssist, AltTabSwitcher, FancyZones,
            HoverTrigger, GhostPreview
Tests/Snap11Tests/   Geometry unit tests
```

## Data flow

- **Input** arrives four ways: the `CGEventTap` in `HotkeyManager`
  (global hotkeys + Option+Tab trigger; matched chords are consumed so
  they never reach the front app, actions deferred off the tap callback),
  mouse monitors in `DragSnapController` / `HoverTrigger` /
  `SharedEdgeResize`, the menu bar (`MenuBarController`, rebuilt on open
  from cached state — never enumerates windows), and SwiftUI Settings
  writing to `AppSettings`.
- **State** lives in `SnapManager` (snapped frames, arrow-key cycle
  states, snap groups, minimized sets) and `WindowEngine` (AX element
  cache, restore frames, window snapshot). `AppSettings` is the only
  persisted state (UserDefaults); window identity (`WindowID` = pid +
  AX element hash) is session-only, so groups never persist.
- **Output** is AX frame sets through `WindowEngine.setFrame`, plus
  non-activating overlay panels (flyout, Assist, switcher, ghost) that
  never steal focus from the window being snapped.
- **Reconcile**: `AppDelegate` observes `AppSettings` toggles and
  Accessibility trust; controllers start/stop live, and a trust grant
  restarts anything that failed to install its tap/observers.

## Load-bearing conventions

- **Coordinates**: every internal frame is AppKit global (bottom-left
  origin, y up). Snap targets are computed inside `NSScreen.visibleFrame`.
  Normalized zone rects share the bottom-left origin, so a top half is
  `(0, 0.5, 1, 0.5)`. AX/CoreGraphics top-left conversion lives only in
  `WindowEngine` / `CoordinateConverter` — nowhere else flips y.
- **Restore frames**: remembered before the first snap of a sequence;
  re-snapping keeps the original. Drag-away unsnap preserves the restore
  frame; explicit restore clears it.
- **Performance**: hot paths (snap apply, drag, menu open, hotkey tap)
  perform zero full AX enumerations. Window snapshots are
  stale-while-revalidate with a 30 s cap; thumbnails are capped at 4
  concurrent ScreenCaptureKit captures. See AGENTS.md invariant 7.
- **Settings window** is AppDelegate-owned (notification-opened), not the
  SwiftUI Settings scene — see AGENTS.md invariant 4.
