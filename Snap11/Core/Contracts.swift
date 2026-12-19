import AppKit
import Combine
import Foundation

// MARK: - Shared contracts
//
// These types are the single source of truth shared by every Snap11
// component. Snap11 is a single app target (Swift 5.9, macOS 14+); there
// are no module imports between files.
//
// Coordinate convention: every frame stored in these types is in AppKit
// global coordinates (bottom-left origin). Conversion to/from the
// Accessibility (AX) top-left coordinate space lives only in
// WindowEngine / CoordinateConverter — no other file converts coordinates.

/// Stable-enough identity for a window belonging to another application.
///
/// `elementHash` is the hash of the underlying `AXUIElement`
/// (`CFHash(element)`), captured by WindowEngine. It is only meaningful
/// for the lifetime of that window in the current session: it must not be
/// persisted across launches or treated as a system-wide window number.
struct WindowID: Hashable, Codable {
    let pid: Int32
    let elementHash: Int
}

/// A snapshot of one window belonging to another application.
///
/// `frame` is in AppKit global coordinates (bottom-left origin).
struct WindowInfo: Identifiable, Hashable {
    var id: WindowID
    var pid: Int32
    var appName: String
    var bundleID: String?
    var title: String
    var frame: CGRect
    var isMinimized: Bool
    var isFullscreen: Bool
    var isFocused: Bool
}

/// One cell of a snap layout.
///
/// `normalizedRect` is expressed in unit coordinates (each component in
/// `0...1`) relative to a screen's `visibleFrame`, using the same
/// bottom-left origin as AppKit: `y == 0` is the bottom edge of the
/// visible frame and `y + height == 1` is its top edge.
struct SnapZone: Identifiable, Hashable {
    let id: String
    let normalizedRect: CGRect
}

/// A named arrangement of snap zones (e.g. two halves, three columns).
struct SnapLayout: Identifiable, Hashable {
    let id: String
    let name: String
    let zones: [SnapZone]
}

/// A cardinal direction, used by keyboard snapping and edge detection.
enum SnapDirection {
    case left, right, up, down
}

/// A set of windows snapped together into one layout (Windows 11
/// "Snap Group"). Groups are session state only: `WindowID` values are
/// not stable across launches, so groups are not persisted.
struct SnapGroup: Identifiable, Hashable {
    let id: UUID
    var layoutID: String
    var layoutName: String
    var members: [WindowID]
    var memberTitles: [String]
    /// The frame each member occupied when the group was recorded
    /// (AppKit coordinates), so raising the group can re-apply the
    /// arrangement. Defaults to empty for groups recorded without
    /// frame information; raising such a group only unminimizes and
    /// raises its members. `CGRect` and `WindowID` are both
    /// `Hashable`, so the synthesized `Hashable` conformance holds.
    var memberFrames: [WindowID: CGRect] = [:]
    var createdAt: Date
}

/// A user-remappable keyboard shortcut.
///
/// `keyCode` is a Carbon virtual key code (e.g. `kVK_LeftArrow`).
/// `modifierRawValue` is the raw value of the Carbon modifier mask
/// (`cmdKey`, `optionKey`, `shiftKey`, `controlKey` combined), stored as
/// a plain integer so the binding can be persisted as JSON.
struct HotkeyBinding: Codable, Hashable {
    var keyCode: UInt16
    var modifierRawValue: UInt
}

// MARK: - Notifications

extension Notification.Name {
    /// Posted after a single window has been snapped into a zone.
    /// `userInfo` carries `SnapUserInfoKeys.layoutID`,
    /// `SnapUserInfoKeys.zoneID`, and `SnapUserInfoKeys.windowID`.
    static let snapDidComplete = Notification.Name("Snap11.snapDidComplete")

    /// Posted after every zone of a layout has been filled, completing a
    /// snap group. `userInfo` carries `SnapUserInfoKeys.layoutID` and,
    /// when a specific window completed the group,
    /// `SnapUserInfoKeys.windowID`.
    static let snapGroupCompleted = Notification.Name("Snap11.snapGroupCompleted")
}

/// Keys for the `userInfo` dictionaries of Snap11 notifications.
enum SnapUserInfoKeys {
    /// `String` — the `SnapLayout.id` involved.
    static let layoutID = "layoutID"
    /// `String` — the `SnapZone.id` involved.
    static let zoneID = "zoneID"
    /// `WindowID` — the window involved.
    static let windowID = "windowID"
}
