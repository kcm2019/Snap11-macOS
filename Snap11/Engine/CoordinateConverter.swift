import AppKit

/// The ONLY place in Snap11 where coordinates are flipped between
/// AppKit global space (bottom-left origin, y grows up) and
/// Accessibility (AX) space (top-left origin of the primary display,
/// y grows down).
///
/// All internal frames in Snap11 are AppKit global coordinates.
/// Anything crossing the AX boundary must go through here.
///
/// The flip is anchored on the primary display (`NSScreen.screens.first`,
/// whose AppKit frame origin is (0, 0)); AX coordinates are likewise
/// relative to the primary display's top-left corner, including for
/// windows on secondary displays (which may have negative AX y, or
/// AppKit y below/above the primary, depending on arrangement).
enum CoordinateConverter {

    /// Height of the primary display, the pivot for the y-flip.
    /// Falls back to 0 if no screen is attached (headless), in which
    /// case conversions degrade to a plain negation rather than crash.
    private static var primaryScreenHeight: CGFloat {
        NSScreen.screens.first?.frame.height ?? 0
    }

    // MARK: - Frames

    /// AppKit frame (bottom-left origin) -> AX frame (top-left origin).
    static func axFrame(fromAppKit frame: CGRect) -> CGRect {
        CGRect(
            x: frame.origin.x,
            y: primaryScreenHeight - frame.origin.y - frame.height,
            width: frame.width,
            height: frame.height
        )
    }

    /// AX frame (top-left origin) -> AppKit frame (bottom-left origin).
    /// Exact inverse of `axFrame(fromAppKit:)`.
    static func appKitFrame(fromAX frame: CGRect) -> CGRect {
        CGRect(
            x: frame.origin.x,
            y: primaryScreenHeight - frame.origin.y - frame.height,
            width: frame.width,
            height: frame.height
        )
    }

    // MARK: - Points

    /// AppKit point (bottom-left origin) -> AX point (top-left origin).
    static func axPoint(fromAppKit point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: primaryScreenHeight - point.y)
    }

    /// AX point (top-left origin) -> AppKit point (bottom-left origin).
    /// Exact inverse of `axPoint(fromAppKit:)`.
    static func appKitPoint(fromAX point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: primaryScreenHeight - point.y)
    }
}
