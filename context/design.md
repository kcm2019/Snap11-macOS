# Snap11 — Design

Companion to `AGENTS.md` and `context/architecture.md`. This file records
the product/design decisions a future change should stay consistent with.

## Product intent

Replicate the Windows 11 windowing experience on macOS as faithfully as
public APIs allow, and say plainly where they don't (README "Honest
limits"). Where Windows behavior has no Mac equivalent, map it to the
closest native idiom rather than inventing a new one:

- Win key → **Cmd+Opt** (every default shortcut; remappable).
- Alt+Tab → **Option+Tab**; Win+Tab → Cmd+Opt+Tab opens the same switcher.
- Win+Alt+arrows → Cmd+Opt+**Ctrl**+arrows (Option is spent in the Win
  mapping, Control stands in for Alt).
- Maximize-button hover → dwell near the green traffic-light button
  (macOS owns the button itself).
- FancyZones is a PowerToys stretch, labeled as beyond Win11 wherever it
  surfaces. The Win11 taskbar is out of scope (private APIs).

## Interaction principles

- **Instant over animated on hot paths.** The ghost preview tracks the
  cursor/zone instantly while visible and only fades on appear/disappear;
  snap-on-release applies immediately. Fluidity work (v1.1.0) deliberately
  traded glide for latency on lower-powered Macs.
- **Overlays never steal focus.** Flyout, Snap Assist, switcher, and ghost
  are non-activating panels; the window being snapped keeps focus, and
  cancelling any picker returns focus to it explicitly.
- **Keyboard-first parity.** Every mouse snap has a keyboard path, and
  Settings > Keyboard shows the Windows equivalent under each binding so
  the mapping is discoverable without reading the README.
- **Gap model**: one configurable gap (default 8 px, range 0–32); the
  screen-edge margin equals the inter-window gap, so snapped windows form
  a uniform grid.
- **Permissions honesty**: Accessibility is required and onboarding walks
  through granting it with live detection; Screen Recording is optional
  with an icon fallback, never a hard wall. Launch at login is offered in
  both Settings and the setup assistant, applied immediately on toggle.

## Visual language

- Snap Layouts flyout: acrylic-blur panel, layout miniatures with zone
  hover highlight and ghost preview of the target frame.
- Menu-bar-only presence (`LSUIElement`, no Dock icon); Settings is a
  standard SwiftUI sidebar form, retained across opens with autosaved
  frame and preserved section.
- Thumbnails are live ScreenCaptureKit captures where permitted; app
  icons otherwise. Artwork is shown whole, never stretched.
