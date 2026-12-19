# Snap11

A native Swift macOS 14+ menu-bar utility that replicates Windows 11
windowing: Snap Layouts, Snap Assist, drag-to-edge snapping, keyboard
snapping, an Alt+Tab-style switcher, and FancyZones-style custom zones —
built on the Accessibility API (AX), a global event tap, and
ScreenCaptureKit thumbnails.

Bundle ID `com.snap11.app`. No Dock icon (`LSUIElement`); everything lives
in the menu bar.

> **Status:** v1.0.2+ builds and runs on macOS (first verified
> Dec 19, 2026). Development happens without a local Swift/Xcode
> toolchain in the authoring environment, so each version is
> compile-verified on a Mac build — send Xcode errors back and they
> get fixed against the real compiler messages.

## Features, mapped to Windows 11

| Windows 11 | Snap11 |
| --- | --- |
| Snap Layouts flyout (hover the maximize button) | Hover a window's green button → layout flyout (halves, thirds, quarters, 2/3+1/3, …) → click a zone to snap |
| Snap Assist (pick what fills the rest) | After snapping, a picker offers other windows for the remaining zones, with live thumbnails |
| Drag to edge/corner to snap | Drag a window to a screen edge/corner; a ghost preview shows the target frame, release to snap |
| Win + arrow keys | Cmd+Opt + arrows (see keyboard table below) |
| Win + Z (Snap Layouts menu) | Cmd+Opt + Z opens the layouts flyout for the focused window |
| Alt + Tab switcher | Hold Option + Tab switcher with window thumbnails |
| Shared-edge resize (drag the seam between snapped windows) | Dragging the shared edge of two snapped windows resizes both |
| FancyZones (PowerToys) | Custom zone layouts you can apply to windows |
| Window thumbnails in Snap Assist / switcher | ScreenCaptureKit window thumbnails (app icons without Screen Recording permission) |
| Settings + first-run setup | Settings window and an onboarding flow for permissions |
| Launch at login | Optional, via `SMAppService` (ServiceManagement) |

Exact shortcut bindings and zone sets are defined in the sources
(`HotkeyManager`, `LayoutCatalog`) and adjustable in Settings where exposed;
the table below is the intended default mapping.

## Building

Requires macOS 14+ and Xcode 15+ (Swift 5.9).

### Option A — Xcode

1. Open `Snap11.xcodeproj`.
2. Select the **Snap11** scheme (shared scheme is included).
3. Run (⌘R).

No Apple Developer team is needed: the project uses manual ad-hoc signing
(`CODE_SIGN_IDENTITY = "-"`), hardened runtime off, and is not sandboxed
(see *Permissions* for why). If Xcode complains about signing, check
Signing & Capabilities shows "Sign to Run Locally" / ad-hoc — do not add a
team or enable the App Sandbox; sandboxing breaks the Accessibility and
event-tap features.

### Option B — command line

```sh
./build.sh
open build/Snap11.app
```

`build.sh` runs a Release `xcodebuild`, copies `Snap11.app` to `./build/`,
and prints run + permission instructions.

### Fallbacks, if the project file misbehaves

- `python3 generate_project.py` — regenerates
  `Snap11.xcodeproj/project.pbxproj` and the shared scheme from scratch
  (deterministic UUIDs). Use this if Xcode refuses to open the project, or
  after adding/removing source files (edit the file lists at the top of the
  script first).
- `swift build` / `swift test` — `Package.swift` fallback. Produces a bare
  executable, **not** an `.app`: no `LSUIElement` (Dock icon appears), no
  bundle identity, and TCC permissions attach to your terminal instead of
  Snap11. Fine for a compile check; not for real use.

### Tests

`Snap11Tests` (unit-test bundle, `@testable import Snap11`, geometry tests
in `Tests/Snap11Tests/GeometryTests.swift`) is wired into the project and
the scheme's Test action: ⌘U in Xcode, or `swift test` via the package
fallback. Testability is enabled in the Debug configuration.

## Permissions

### Accessibility — required

Window moving/resizing, drag-to-edge detection, and global hotkeys all go
through the Accessibility API and a global event tap. Without this grant,
Snap11 can do essentially nothing.

**System Settings → Privacy & Security → Accessibility** → enable
**Snap11**. If it isn't listed, click **+** and add `Snap11.app`. No
relaunch needed after granting: onboarding polls for the grant, and
Snap11 itself polls while untrusted and restarts its controllers (event
tap included) as soon as Accessibility is granted.

### Screen Recording — optional

Only for live window thumbnails (Snap Assist, Alt+Tab switcher) via
ScreenCaptureKit. Without it, those pickers fall back to app icons; all
snapping still works.

**System Settings → Privacy & Security → Screen Recording** → enable
**Snap11**. Unlike Accessibility, this grant may still need a quit and
relaunch before thumbnails start working — macOS applies Screen
Recording to a process at launch. macOS may also prompt on first capture.

### Why not sandboxed / hardened runtime off

Moving other apps' windows via AX and installing a global event tap are
incompatible with the App Sandbox, so `Snap11.entitlements` explicitly sets
`com.apple.security.app-sandbox` to `false`. Hardened runtime is off to
keep ad-hoc local builds simple. Both choices are fine for personal use;
notarized distribution would need a real signing identity, hardened
runtime on, and a re-think of the feature set (the sandbox alone rules out
most of it — this app cannot ship on the Mac App Store as designed).

> **Rebuilds and TCC:** ad-hoc signing means every rebuild has a new code
> signature, so macOS may treat the rebuilt app as a different app and the
> Accessibility / Screen Recording grants may need to be removed and
> re-added (toggle off/on, or remove with **−** and re-add). This is the
> single most common "it stopped working after I rebuilt" cause.

## Recommended macOS settings

macOS 15 (Sequoia) and later ship native window tiling that fights Snap11
for the same gestures. To let Snap11 own snapping:

**System Settings → Desktop & Dock → Windows** (wording varies by macOS
version):

- **Drag windows to screen edges to tile** — OFF (otherwise macOS and
  Snap11 both react to edge drags).
- **Drag windows to menu bar to fill screen** — OFF (conflicts with
  drag-to-top maximize).
- **Hold ⌥ key while dragging windows to tile** — OFF (same reason).
- **Tiled windows have margins** — irrelevant once the above are off;
  Snap11 applies its own gap setting.

Also note:

- **Green-button hover menu:** macOS shows its own tiling menu when you
  hover the green maximize button — the same hover Snap11 uses for the
  Snap Layouts flyout. There is no public setting to disable Apple's menu
  outright; expect both to appear until/unless the flyout's hover timing
  wins. This is a known conflict, not a bug in your setup.
- **Stage Manager:** Snap11 can move windows while Stage Manager is on,
  but Stage Manager re-groups and repositions windows on its own schedule,
  so snapped layouts won't stay put. Recommended OFF
  (**System Settings → Desktop & Dock → Stage Manager**).
- **Mission Control / Spaces shortcuts:** if you remap Mission Control
  shortcuts to Cmd+Opt combos, they will collide with Snap11's Win-key
  mapping below. Keep Spaces on Ctrl+arrows (the default).
- **Displays have separate Spaces** (**Desktop & Dock → Mission
  Control**): either setting works, but snapping is computed per display;
  with separate Spaces each display keeps its own layout, which is the
  closer match to Windows behavior.

## Keyboard mapping

Windows' Win key has no Mac equivalent, so **Cmd+Opt acts as the Win key**.
Option+Tab stands in for Alt+Tab (Cmd+Tab is not replaceable — see limits).

| Windows 11 | Snap11 | Action |
| --- | --- | --- |
| Win + ← / → | Cmd+Opt + ← / → | Snap focused window to left / right half (repeat to cycle widths where supported) |
| Win + ↑ | Cmd+Opt + ↑ | Maximize |
| Win + ↓ | Cmd+Opt + ↓ | Restore / minimize |
| Win + Alt + ↑ / ↓ | Cmd+Opt+Ctrl + ↑ / ↓ | Snap focused window to top / bottom half |
| Win + Shift + ↑ / ↓ | Cmd+Opt+Shift + ↑ / ↓ | Stretch focused window to full height / restore vertical size |
| Win + Z | Cmd+Opt + Z | Open Snap Layouts flyout for focused window |
| Win + Shift + ← / → | Cmd+Opt+Shift + ← / → | Move focused window to the adjacent monitor |
| Win + Home | Cmd+Opt + Home | Minimize all other windows |
| Win + D | Cmd+Opt + D | Show desktop (minimize all / restore that set) |
| Win + M / Win + Shift + M | Cmd+Opt + M / Cmd+Opt+Shift + M | Minimize all windows / restore all minimized |
| Alt + Tab | Opt + Tab | Window switcher (hold Opt, Tab / Shift+Tab to move, release to switch) |
| Win + Tab | Cmd+Opt + Tab | Task View equivalent: opens the window switcher (no virtual-desktop overview — Mission Control is system-owned) |

If a binding doesn't fire, check for collisions first: other window
managers (Rectangle, Magnet, BetterTouchTool, Raycast window commands),
macOS's own tiling shortcuts, and app-specific Cmd+Opt shortcuts in the
focused app.

## Honest limits

These are platform walls, not TODOs:

- **Accessibility API is best-effort.** AX lets Snap11 *ask* another app to
  move/resize its window. Apps can refuse, clamp to a minimum size, round
  to character grids (terminals), or ignore position changes entirely
  (some Electron/Java/custom-drawn apps). Snap11 cannot force a frame the
  way Windows' window manager can.
- **No public Spaces API.** There is no supported way to enumerate Spaces,
  move a window to a specific Space, or get a reliable "all windows on all
  Spaces" list. Snap11 works with the current Space per display; windows
  on other Spaces are invisible to Snap Assist and the switcher.
- **Cmd+Tab cannot be replaced.** The system app switcher is not
  interceptable by a normal app, which is why the switcher lives on
  Opt+Tab.
- **No true window animations.** Windows animates windows into snapped
  positions from inside the compositor. AX frame changes are instant (or
  however the target app chooses to redraw); Snap11 can animate its own
  ghost preview, not other apps' windows.
- **Green-button hover is shared.** Apple's own tiling menu appears on the
  same hover as the Snap Layouts flyout, and there is no API or setting to
  suppress it.
- **Full-screen and Stage Manager windows** live outside the normal window
  layer; Snap11 does not snap full-screen windows, and Stage Manager will
  fight snapped layouts (see recommended settings).
- **Thumbnails need Screen Recording** and are snapshots, not live video;
  minimized windows and windows on other Spaces may thumbnail as stale,
  blank, or not at all.
- **Permissions are per-build** under ad-hoc signing (see the TCC note
  above). A stable identity would require a paid developer certificate.

## Troubleshooting

**Hotkeys / drag-to-edge do nothing, menu bar icon is there.**
Almost always Accessibility. Check System Settings → Privacy & Security →
Accessibility shows Snap11 enabled. Granting it should take effect
without a relaunch — Snap11 polls while untrusted and restarts its
controllers on grant. If it is enabled but still dead after a rebuild,
the grant is probably attached to the previous build's signature: remove
it with **−**, re-add the current `Snap11.app`, and re-enable (the poll
picks the fresh grant up; a quit and relaunch is only a last resort if
it still doesn't respond). The global event tap silently fails without
the grant — macOS does not surface an error to the app.

**A specific app won't snap / snaps to the wrong size.**
That app is resisting AX frame changes (minimum size, grid rounding, or
ignoring position). Try another app to confirm Snap11 itself works; if only
one app misbehaves, it's that app's AX behavior, not your permissions.

**Thumbnails are app icons / blank.**
Screen Recording isn't granted (or was granted to a previous build).
Re-grant as above, then quit and relaunch — Screen Recording, unlike
Accessibility, may only apply to a fresh process. Snapping does not
depend on this.

**Both Apple's tiling menu and the Snap11 flyout appear.**
Expected on macOS 15+; see *Recommended macOS settings*. Turning off
native drag-to-edge tiling removes the drag conflicts but not the
green-button menu.

**Window snaps, then jumps back.**
Stage Manager is on, the app re-asserts its own frame, or another window
manager is also running. Disable Stage Manager, quit other window
managers, retest.

**Xcode won't open the project / scheme missing.**
Run `python3 generate_project.py` and reopen. Still broken? `swift build`
checks compilation without the project; report the Xcode error verbatim.

**Build errors on first compile.**
Expected possibility — this code has never met a compiler. Send the full
error list (file, line, message) back rather than fixing ad hoc, so fixes
land in the sources consistently.

## Project layout

```
Snap11.xcodeproj/          Xcode project + shared Snap11 scheme
Snap11/
  Core/                    Contracts, settings, layout catalog, geometry, snap manager
  Engine/                  AX window engine, coordinates, permissions, thumbnails,
                           drag-snap, hotkeys, shared-edge resize
  UI/                      Layouts flyout, hover trigger, Snap Assist, ghost preview,
                           Alt+Tab switcher, settings, onboarding, menu bar, FancyZones
  App/                     @main app + app delegate
  Info.plist               LSUIElement menu-bar app, macOS 14 minimum
  Snap11.entitlements      Non-sandboxed (see Permissions)
Tests/Snap11Tests/         Geometry unit tests (@testable import Snap11)
build.sh                   Release build → ./build/Snap11.app
generate_project.py        Regenerates the Xcode project + scheme
Package.swift              SwiftPM fallback (compile check / swift test)
```

## Changelog

- **v1.2.0 — Dec 19, 2026.** Completed the Windows 11 keyboard
  set: Win+Alt+Up/Down top/bottom-half snap (Cmd+Opt+Ctrl+arrows,
  Control standing in for Alt since Option is spent in the Win
  mapping), Win+Shift+Up/Down stretch/restore vertically
  (Cmd+Opt+Shift+arrows), and Win+Tab Task View (Cmd+Opt+Tab opens
  the window switcher). Settings > Keyboard now shows the Windows
  equivalent under every shortcut. Bundle ID changed from a
  personal identifier to `com.snap11.app` for the public repo —
  macOS treats this as a new app, so Accessibility (and Screen
  Recording, if used) must be re-granted once, and Launch at
  Login re-enabled.

- **v1.1.2 — Dec 19, 2026.** Fixed Settings not opening from the
  menu bar. The menu sent SwiftUI's `showSettingsWindow:` up the
  responder chain, but an accessory app with no app menu and no
  key window has nobody in the chain to receive it. AppDelegate
  now owns the Settings window directly (retained, frame
  autosaved, section preserved across opens), opened via the
  `Snap11ShowSettings` notification — same pattern as Setup
  Assistant.
- **v1.1.1 — Dec 19, 2026.** Setup assistant gained a
  "Launch Snap11 at login" toggle (same `SMAppService.mainApp`
  registration as Settings → General, applied immediately, with
  requires-approval state and an Open Login Items shortcut;
  status kept live by the existing 1s setup poll). Setup window
  height 600 → 700 to fit the new row.
- **v1.1.0 — Dec 19, 2026.** Performance/fluidity round (lower-powered Macs, jank,
  snap-on-release should feel immediate).
  Hot paths no longer pay full AX enumerations: snap apply went
  from 2 full walks (~410 AX copies at 15 apps/25 windows) to 0
  walks + 5 copies, setFrame 3 sets → 2 (+corrective only on
  clamp); drag mouse-down/up walk-free (stale-while-revalidate
  title-bar hit test, snapshot capped at 30s, deferred refresh),
  drag events latest-point-wins coalesced with no Task backlog,
  ghost frame updates instant while visible (zone-to-zone glide
  removed — deliberate); Snap Assist 1 enumeration per present/
  advancing pick (final pick 0); thumbnails capped at 4 concurrent,
  backing-scale-sized, cancellable, cells pooled; hover monitor
  coalesced, AX refresh geometry-gated (far = 0.5×/s — a just-opened
  window's flyout can take up to ~2s + dwell to arm); shared-edge
  idle drags are a lock+flag check, applied steps coalesced with
  synchronous final geometry; Alt+Tab open 1 walk, cycle O(1),
  commit 0 walks; hotkey tap rejects ordinary typing with one set
  lookup, actions deferred off the tap; menu open no longer walks
  (prune deferred post-close); idle timers stop/back off (AX poll
  stops once trusted, onboarding poll visibility-gated). Checker
  PASS-WITH-FIXES, all 4 majors applied. Not compile-verified —
  awaiting an on-device build verdict.
- **v1.0.4 — Dec 19, 2026.** Cancelling Snap Assist now returns
  focus to the window you just snapped. Root cause: Assist
  frame-matched the filled zone to discover its occupant, and a
  window underneath sharing roughly that frame was recorded after
  the snapped window — v1.0.3's raise-on-finish then activated
  that underneath app. Focus return is now explicit (last explicit
  pick, else the just-snapped window), the snapped window is
  seeded by ID before any frame-matching, the flyout passes the
  focused window's ID on the keyboard path, and raise also sets
  the app's AX focused window.
- **v1.0.3 — Dec 19, 2026.** First on-device fixes (it builds and
  runs): (1) snapped windows now come to the front — `SnapManager`
  raises after every snap, `WindowEngine.raise` activates the app
  before/after AXRaise with a second pass 150 ms later, and Snap
  Assist re-raises the last pick after its panel closes, so assist
  selections no longer stay buried under other windows;
  (2) flyout hover offset fixed — `.contentShape`/`.onHover`/
  `.onTapGesture` moved before `.position`, whose full-miniature
  hit area was highlighting the last-drawn zone instead of the one
  under the cursor (same fix in the FancyZones editor).
- **v1.0.2 — Dec 19, 2026.** Second-build fix: `kAXSheetSubrole` does
  not exist in the SDK — sheets are identified by role
  (`kAXSheetRole`) in `WindowEngine.swift`. All other `kAX*` constants
  in the codebase audited and confirmed real. Still not
  compile-verified — awaiting rebuild on a Mac.
- **v1.0.1 — Dec 19, 2026.** Fixes from the first-build error report:
  `HotkeyManager.Modifiers` now declares the explicit `init(rawValue:)`
  its `OptionSet` conformance requires, and the missing `import Combine`
  was added to `OnboardingView.swift`, `SettingsView.swift`,
  `FancyZones.swift`, and `SnapLayoutsFlyout.swift`. Still not
  compile-verified — awaiting rebuild on a Mac.

## References

- ScreenCaptureKit: https://developer.apple.com/documentation/screencapturekit
- ServiceManagement (`SMAppService`, launch at login):
  https://developer.apple.com/documentation/servicemanagement
