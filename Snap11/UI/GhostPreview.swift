import AppKit
import Foundation
import QuartzCore

// MARK: - Ghost preview (Windows 11 drag-snap ghost)
//
// The translucent rounded-rectangle outline Windows 11 shows while you
// drag a window against a screen edge/corner, previewing the frame the
// window will occupy if you release. Driven by DragSnapController
// (and by Snap Layouts flyout hover): `show(frame:)` when the cursor
// enters a snap zone, `hide()` when it leaves or the drag ends.
//
// Performance shape (v1.0.4 jank fix): the panel and its content view
// are created once, in `init`, and reused for the app's lifetime.
// Only the *first appearance* animates (a 120 ms fade-in) and only
// disappearance animates (a 120 ms fade-out). Frame changes while the
// ghost is on screen are applied instantly — no animator, no fade
// restart — so moving between zones tracks the cursor instead of
// gliding behind it, and a `show(frame:)` with the frame already on
// screen is a pure no-op (no layout, no redraw). DragSnapController
// additionally guards target changes on its side, so this is the
// second of two guards.
//
// The panel is purely decorative: borderless, non-activating, ignores
// the mouse, floats above normal windows, and joins all Spaces
// (including over full-screen apps) so it is visible wherever the drag
// happens. It never becomes key or main and never takes focus from the
// window being dragged.
//
// All frames are AppKit global coordinates (bottom-left origin), per
// the shared contract in Snap11/Core/Contracts.swift.

@MainActor
final class GhostPreviewController {

    static let shared = GhostPreviewController()

    /// Duration of the fade-in / fade-out, in seconds. Frame changes
    /// while visible are not animated at all (see header).
    private static let fadeDuration: TimeInterval = 0.12

    private let panel: GhostPanel
    private let ghostView: GhostView

    /// Explicit visibility state, so `show`/`hide` can tell "already
    /// there" apart from "animation in flight" without reading
    /// `alphaValue` back mid-animation (whose value during an
    /// animator-driven fade is not a reliable state signal).
    private enum State {
        case hidden
        case fadingIn
        case visible
        case fadingOut
    }
    private var state: State = .hidden

    /// The frame most recently shown; `nil` while hidden. Compared
    /// exactly: callers compute ghost frames deterministically from
    /// cached screen geometry, so an unchanged zone yields a
    /// bit-identical frame.
    private var currentFrame: CGRect?

    /// Bumped whenever an animation with a completion handler starts
    /// or is cancelled, so a stale completion (e.g. a fade-out that a
    /// later `show(frame:)` superseded) cannot order out a panel
    /// that is back on screen.
    private var generation = 0

    private init() {
        ghostView = GhostView(frame: .zero)
        ghostView.autoresizingMask = [.width, .height]

        panel = GhostPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.contentView = ghostView
        panel.isFloatingPanel = true
        panel.level = .floating
        // Visible on every Space and over full-screen apps; excluded
        // from Cmd+` window cycling. `.stationary` is deliberately not
        // set: the ghost belongs to the drag, wherever it goes.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        // We animate alpha ourselves; AppKit's built-in window
        // animation would fight the instant frame changes.
        panel.animationBehavior = .none
        panel.alphaValue = 0
    }

    /// Shows the ghost at `frame` (AppKit coordinates).
    ///
    /// - Hidden: placed exactly at `frame`, then faded in. Animating
    ///   the frame from wherever the panel last was would make the
    ///   ghost fly across the screen at the start of every drag.
    /// - Already on screen (fading in or fully visible) with the same
    ///   frame: no-op — no layout, no redraw, fade-in undisturbed.
    /// - Already on screen with a different frame: the frame is set
    ///   instantly; any fade-in in progress keeps running.
    /// - Fading out: the fade-out is cancelled and full opacity is
    ///   restored instantly at the new frame.
    func show(frame: CGRect) {
        switch state {
        case .hidden:
            generation += 1
            let generationAtShow = generation
            currentFrame = frame
            panel.setFrame(frame, display: false)
            // Re-resolve the accent colour / appearance on each fresh
            // appearance; while visible, redraws happen only on size
            // change (below).
            ghostView.needsDisplay = true
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            state = .fadingIn
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = Self.fadeDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }, completionHandler: { [weak self] in
                // Completion handlers run on the main queue; the class
                // is MainActor-isolated, so assume that isolation
                // explicitly.
                MainActor.assumeIsolated {
                    guard let self, self.generation == generationAtShow,
                          self.state == .fadingIn
                    else { return }
                    self.state = .visible
                }
            })

        case .fadingIn, .visible:
            guard currentFrame != frame else { return }
            let sizeChanged = currentFrame?.size != frame.size
            currentFrame = frame
            // Instant move, no animator. `display: false` plus an
            // explicit needsDisplay on size change lets AppKit
            // coalesce the redraw into its normal display pass
            // instead of forcing a synchronous redraw in the drag
            // path; an origin-only move needs no redraw at all.
            panel.setFrame(frame, display: false)
            if sizeChanged {
                ghostView.needsDisplay = true
            }

        case .fadingOut:
            // Cancel the fade-out's completion and snap back to full
            // opacity. A zero-duration animator group replaces the
            // in-flight alpha animation; setting `alphaValue`
            // directly could be overridden by that animation.
            generation += 1
            currentFrame = frame
            state = .visible
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                panel.animator().alphaValue = 1
                panel.animator().setFrame(frame, display: false)
            }
            ghostView.needsDisplay = true
        }
    }

    /// Fades the ghost out and removes it from screen. No-op if
    /// already hidden or already fading out, so callers may call it
    /// unconditionally (mouse-down, mouse-up, stop).
    func hide() {
        switch state {
        case .hidden, .fadingOut:
            return
        case .fadingIn, .visible:
            generation += 1
            let generationAtHide = generation
            state = .fadingOut
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = Self.fadeDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.generation == generationAtHide,
                          self.state == .fadingOut
                    else { return }
                    self.panel.orderOut(nil)
                    self.panel.alphaValue = 0
                    self.currentFrame = nil
                    self.state = .hidden
                }
            })
        }
    }
}

// MARK: - Panel

/// Borderless panel that can never become key/main, so showing the
/// ghost cannot steal focus from the app whose window is being dragged.
private final class GhostPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Drawing

/// Draws the Windows 11 ghost: a semi-transparent accent fill with a
/// stronger accent border and rounded corners. Drawn in `draw(_:)`
/// (rather than layer colors) so the accent color is re-resolved on
/// every display, tracking light/dark mode and accent-color changes.
/// Redraws are requested only on fresh appearance and on size change
/// (see `show(frame:)`), never per drag event.
private final class GhostView: NSView {

    private static let cornerRadius: CGFloat = 8
    private static let borderWidth: CGFloat = 2

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        // Inset by half the border width so the stroke is fully inside
        // the panel and lines up with the frame the window will get.
        let rect = bounds.insetBy(dx: Self.borderWidth / 2, dy: Self.borderWidth / 2)
        guard rect.width > 0, rect.height > 0 else { return }

        let path = NSBezierPath(
            roundedRect: rect,
            xRadius: Self.cornerRadius,
            yRadius: Self.cornerRadius
        )
        NSColor.controlAccentColor.withAlphaComponent(0.20).setFill()
        path.fill()
        NSColor.controlAccentColor.withAlphaComponent(0.65).setStroke()
        path.lineWidth = Self.borderWidth
        path.stroke()
    }
}
