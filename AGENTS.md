# AGENTS.md — Snap11

Context for AI agents (and humans) working on this repo. Keep this file
current: when a change alters architecture, invariants, or version state,
update it in the same commit. Deeper context lives in `context/`
(`architecture.md`, `design.md`) — maintain those alongside this file.

## What this is

Snap11 is a native Swift macOS 14+ menu-bar utility replicating Windows 11
windowing: Snap Layouts flyout, Snap Assist, Snap Groups, drag-to-edge
snapping with ghost preview and drag-away restore, Aero Shake, keyboard
snapping, an Option+Tab switcher, shared-edge resize, and FancyZones-style
custom zones (PowerToys stretch, labeled as beyond Win11). The Win11 taskbar
was deliberately dropped — a Dock replacement needs private APIs.

- Bundle ID `com.snap11.app`, menu-bar accessory app (`LSUIElement`),
  non-sandboxed, ad-hoc signed, no provisioning profile (no expiry).
- Accessibility permission is required; Screen Recording is optional
  (Snap Assist / switcher thumbnails, icon fallback without it).
- Recommended user setup: disable macOS native drag-to-edge tiling, the
  green-button tiling menu, and Stage Manager (exact settings in README).

## Build and verify

- Open `Snap11.xcodeproj` in Xcode and Run, or `./build.sh` →
  `build/Snap11.app`. Fallbacks: `generate_project.py` regenerates the
  project (byte-idempotent — rerun it after adding/removing files), and
  `Package.swift` for SwiftPM compile checks / `swift test`.
- Geometry unit tests live in `Tests/Snap11Tests/`.
- **Authoring environment caveat:** much of this code was written on a
  Linux VM with no Swift/Xcode toolchain. Changes from that environment
  are statically audited only, never compile-verified. State proven vs.
  untested plainly; never claim a build compiles when it has not been
  compiled. On-device verdicts come from a Mac build.

## Architecture

- `Snap11/App/` — `Snap11App` (SwiftUI entry; only a `Settings` scene,
  present because an `App` needs a scene) and `AppDelegate` (lifecycle,
  controller reconcile on settings toggles, onboarding + Settings windows,
  Accessibility trust polling with backoff).
- `Snap11/Core/` — `Contracts` (shared types), `AppSettings`
  (UserDefaults-backed, `@Published`), `LayoutCatalog`, `SnapGeometry`
  (pure frame math, unit-tested), `SnapManager` (snap state machine,
  groups, arrow-key cycling, monitor moves, minimize/show-desktop).
- `Snap11/Engine/` — `WindowEngine` (AX window enumeration/cache, frame
  set/raise, restore frames), `HotkeyManager` (CGEventTap global hotkeys
  + Option+Tab trigger), `DragSnapController`, `SharedEdgeResize`,
  `ThumbnailProvider` (ScreenCaptureKit, max 4 concurrent),
  `AccessibilityPermission`, `CoordinateConverter` (AX ↔ AppKit flips).
- `Snap11/UI/` — SwiftUI Settings/onboarding, menu bar controller, Snap
  Layouts flyout, Snap Assist picker, Alt+Tab switcher, FancyZones
  editor/picker, hover trigger, ghost preview.

## Keyboard scheme

Cmd+Opt stands in for the Win key (all bindings remappable in
Settings > Keyboard, which shows the Windows equivalent per action).
Defaults: arrows snap/cycle (half ↔ quarter ↔ restore ↔ maximize/
minimize), Ctrl+arrows top/bottom half (Win+Alt+arrows; Control stands in
for Alt because Option is spent in the Win mapping), Shift+arrows move
monitor (left/right) and stretch/restore vertically (up/down), Z layouts,
Tab Task View (opens the switcher; Option+Tab is Alt+Tab), Home minimize
others, D show desktop, M / Shift+M minimize/restore all. Hotkeys pass
through while Snap11 Settings is frontmost so the recorder can capture
them. Win+Ctrl+arrows (virtual desktops) has no public macOS API and is
not implemented.

## Invariants — do not regress

These encode on-device bug fixes; each has a comment at the site.

1. **Raise after snap.** `SnapManager.apply` raises the snapped window;
   `WindowEngine.raise` activates the app before/after AXRaise with a
   second pass 150 ms later and sets the app's AX focused window. Snap
   Assist re-raises the last pick after its panel closes. (Picks used to
   stay buried under other windows.)
2. **Snap Assist focus return is explicit**: last explicit pick, else the
   just-snapped window (`lastPickedID ?? excludedID`) — never a
   frame-matched occupant. The snapped window is seeded by ID before any
   frame-matching and its zone excluded from occupant discovery. The
   flyout passes the focused window's ID on the keyboard path.
   (Cancelling Assist used to activate the app underneath.)
3. **Flyout hover modifier order**: `.contentShape` / `.onHover` /
   `.onTapGesture` attach **before** `.position` in the layout miniatures
   (and the FancyZones editor). After `.position`, each tile's hit area
   becomes the whole miniature and hover highlights the wrong zone.
4. **Settings window is AppDelegate-owned**, opened via the
   `Snap11ShowSettings` notification. Do not go back to sending SwiftUI's
   `showSettingsWindow:` up the responder chain — an accessory app with
   no app menu and no key window has nobody to receive it.
5. **`HotkeyManager.Modifiers`** (OptionSet) declares an explicit
   `init(rawValue:)`; custom inits in the struct body otherwise suppress
   the memberwise initializer and break the build.
6. **Combine imports**: views using `Timer.publish().autoconnect()` or
   publishers need `import Combine` (OnboardingView, SettingsView,
   FancyZones, SnapLayoutsFlyout).
7. **Performance budget** (v1.1.0): the snap path performs zero full AX
   enumerations; drag mouse-down/up are walk-free (stale-while-revalidate
   snapshot, capped 30 s); drag events coalesce latest-point-wins with
   release processed first; the ghost preview tracks instantly while
   visible (no glide — deliberate); menu open never enumerates (pruning
   is deferred post-close); idle means zero timers/observers when trusted.
   AX messaging timeout stays 0.5 s — lowering it causes retry walks.
   Do not reintroduce full walks on hot paths.

## Known macOS walls (documented, not TODOs)

AX is the only sanctioned way to move other apps' windows — some apps
resist resize or enforce minimum sizes; fullscreen-Space windows cannot
tile. Green-button hover is owned by macOS (the flyout is a dwell-near-it
approximation). Spaces create/switch/close has no public API. Other apps'
minimize animations cannot be restyled. Cmd+Tab cannot be replaced
(Option+Tab instead). Title-bar drag detection is a top-28pt heuristic.
Shared-edge resize fights the app's own resize (mid-drag flicker
possible). Thumbnail window matching is heuristic (pid + title + frame).

## Versioning and releases

- Bump `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` in all three
  places: `Snap11.xcodeproj/project.pbxproj` (4 configs),
  `generate_project.py`, and the SettingsView version fallback. Add a
  README changelog entry in the same change.
- Ad-hoc rebuilds churn TCC grants: if features go inert after a rebuild,
  re-grant Accessibility. A bundle-ID change is a new app to macOS —
  permissions and Launch at Login must be redone once.
- Current version: **v1.2.0** (Dec 19, 2026) — completed the Windows 11
  keyboard set (top/bottom half, stretch/restore vertical, Task View),
  Windows equivalents shown in Settings > Keyboard, bundle ID changed to
  `com.snap11.app`, personal identifiers scrubbed for the public repo,
  this AGENTS.md added. Awaiting on-device build verdict.
