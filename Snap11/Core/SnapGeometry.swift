import Foundation

/// Pure geometry for turning normalized snap zones into concrete window
/// frames. All frames are in AppKit coordinates (origin bottom-left,
/// `y` increasing upward), matching `NSScreen.visibleFrame` and
/// `NSWindow.frame`.
///
/// ## Gap semantics
///
/// `gap` is the full spacing, in points, desired **between adjacent
/// snapped windows** and **between a snapped window and the screen edge**
/// (Windows 11 uses roughly 8). The rule implemented here:
///
/// 1. Inset the visible frame by `gap / 2` on every side, giving a
///    container.
/// 2. Map the zone's normalized rect into that container.
/// 3. Inset the resulting rect by `gap / 2` on every side.
///
/// The two half-insets add up at the screen edge, so the edge gap is
/// exactly `gap`. Between two adjacent zones, each contributes its own
/// `gap / 2` inset, so the interior gap is also exactly `gap`. With
/// `gap == 0` zones tile the visible frame exactly, edge to edge.
///
/// A negative gap is treated as zero. An oversized gap is clamped so it
/// can never produce a negative-size frame.
enum SnapGeometry {

    /// The frame for `zone` within `visibleFrame`, applying the gap rule
    /// described above.
    static func frame(for zone: SnapZone, in visibleFrame: CGRect, gap: CGFloat) -> CGRect {
        let gap = max(0, gap)
        let container = inset(visibleFrame, by: gap / 2)

        let normalized = zone.normalizedRect
        let zoneRect = CGRect(
            x: container.minX + normalized.minX * container.width,
            y: container.minY + normalized.minY * container.height,
            width: normalized.width * container.width,
            height: normalized.height * container.height
        )
        return inset(zoneRect, by: gap / 2)
    }

    /// A half-screen frame. `.left` / `.right` give the left / right half;
    /// `.up` gives the **top** half and `.down` the **bottom** half
    /// (AppKit `y` increases upward, so the top half starts at the
    /// vertical midpoint).
    static func halfFrame(_ direction: SnapDirection, in visibleFrame: CGRect, gap: CGFloat) -> CGRect {
        let normalized: CGRect
        switch direction {
        case .left:
            normalized = CGRect(x: 0, y: 0, width: 0.5, height: 1)
        case .right:
            normalized = CGRect(x: 0.5, y: 0, width: 0.5, height: 1)
        case .up:
            normalized = CGRect(x: 0, y: 0.5, width: 1, height: 0.5)
        case .down:
            normalized = CGRect(x: 0, y: 0, width: 1, height: 0.5)
        }
        return frame(
            for: SnapZone(id: "half-\(direction)", normalizedRect: normalized),
            in: visibleFrame,
            gap: gap
        )
    }

    /// A quarter-screen frame. `horizontal` is expected to be `.left` or
    /// `.right` and `vertical` `.up` (top) or `.down` (bottom). Any other
    /// combination degrades gracefully rather than trapping: a horizontal
    /// value other than `.right` is treated as `.left`, and a vertical
    /// value other than `.up` is treated as `.down`.
    static func quarterFrame(
        horizontal: SnapDirection,
        vertical: SnapDirection,
        in visibleFrame: CGRect,
        gap: CGFloat
    ) -> CGRect {
        let x: CGFloat = horizontal == .right ? 0.5 : 0
        let y: CGFloat = vertical == .up ? 0.5 : 0
        let normalized = CGRect(x: x, y: y, width: 0.5, height: 0.5)
        return frame(
            for: SnapZone(id: "quarter", normalizedRect: normalized),
            in: visibleFrame,
            gap: gap
        )
    }

    /// The maximized frame: the whole visible frame, inset by the full
    /// `gap` on every side so the edge spacing matches snapped windows.
    /// This is exactly what `frame(for:)` returns for a zone covering the
    /// entire unit square. With `gap == 0` it is the visible frame itself.
    static func maximizedFrame(in visibleFrame: CGRect, gap: CGFloat) -> CGRect {
        inset(visibleFrame, by: max(0, gap))
    }

    /// `rect.insetBy(dx:dy:)` with the inset clamped to half the rect's
    /// size on each axis, so the result never has negative dimensions
    /// even for an absurdly large gap.
    private static func inset(_ rect: CGRect, by amount: CGFloat) -> CGRect {
        let dx = min(amount, rect.width / 2)
        let dy = min(amount, rect.height / 2)
        return rect.insetBy(dx: dx, dy: dy)
    }
}
