import Foundation

/// The catalog of snap layouts offered by Snap11's snap-assist UI.
///
/// The first six layouts mirror the six layouts Windows 11 shows in its
/// snap-layout flyout (in the same order). A seventh layout, stacked rows,
/// is added for portrait displays, where Windows 11 itself switches to
/// row-based layouts.
///
/// All zone rects are normalized to the unit square in **AppKit
/// orientation**: the origin is the bottom-left corner, so a zone in the
/// top half of the screen has `y == 0.5` and a zone in the bottom half has
/// `y == 0`. (This is the opposite of the top-left origin used by
/// Windows/Quartz, so "top" zones are the ones with the larger `y`.)
///
/// Zone identifiers are stable strings, unique within their layout, so the
/// UI can key hover/selection state and accessibility labels off them.
/// They are not guaranteed unique across layouts (e.g. `main-left` appears
/// in both the two-thirds and the main-plus-stacked layouts).
enum LayoutCatalog {

    // MARK: - Individual layouts

    /// 1. Two equal halves.
    static let halves = SnapLayout(
        id: "halves",
        name: "Two halves",
        zones: [
            SnapZone(id: "half-left", normalizedRect: CGRect(x: 0, y: 0, width: 0.5, height: 1)),
            SnapZone(id: "half-right", normalizedRect: CGRect(x: 0.5, y: 0, width: 0.5, height: 1)),
        ]
    )

    /// 2. A wide main window plus a narrow side window. Windows 11 labels
    /// this roughly 70/30; its actual split is two-thirds / one-third,
    /// which is what we use.
    static let twoThirds = SnapLayout(
        id: "two-thirds",
        name: "Main and side",
        zones: [
            SnapZone(id: "main-left", normalizedRect: CGRect(x: 0, y: 0, width: 2.0 / 3.0, height: 1)),
            SnapZone(id: "side-right", normalizedRect: CGRect(x: 2.0 / 3.0, y: 0, width: 1.0 / 3.0, height: 1)),
        ]
    )

    /// 3. Three equal columns.
    static let threeColumns = SnapLayout(
        id: "three-columns",
        name: "Three columns",
        zones: [
            SnapZone(id: "column-left", normalizedRect: CGRect(x: 0, y: 0, width: 1.0 / 3.0, height: 1)),
            SnapZone(id: "column-center", normalizedRect: CGRect(x: 1.0 / 3.0, y: 0, width: 1.0 / 3.0, height: 1)),
            SnapZone(id: "column-right", normalizedRect: CGRect(x: 2.0 / 3.0, y: 0, width: 1.0 / 3.0, height: 1)),
        ]
    )

    /// 4. A half-width main window on the left with two stacked windows on
    /// the right. Note the AppKit orientation: `top-right` has `y == 0.5`.
    static let mainPlusStacked = SnapLayout(
        id: "main-plus-stacked",
        name: "Main and stacked",
        zones: [
            SnapZone(id: "main-left", normalizedRect: CGRect(x: 0, y: 0, width: 0.5, height: 1)),
            SnapZone(id: "top-right", normalizedRect: CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)),
            SnapZone(id: "bottom-right", normalizedRect: CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5)),
        ]
    )

    /// 5. A 2x2 grid of quarters.
    static let quarters = SnapLayout(
        id: "quarters",
        name: "Four quarters",
        zones: [
            SnapZone(id: "top-left", normalizedRect: CGRect(x: 0, y: 0.5, width: 0.5, height: 0.5)),
            SnapZone(id: "top-right", normalizedRect: CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)),
            SnapZone(id: "bottom-left", normalizedRect: CGRect(x: 0, y: 0, width: 0.5, height: 0.5)),
            SnapZone(id: "bottom-right", normalizedRect: CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5)),
        ]
    )

    /// 6. Three columns in a 25 / 50 / 25 split, with the wide column in
    /// the center.
    static let centerWide = SnapLayout(
        id: "center-wide",
        name: "Wide center",
        zones: [
            SnapZone(id: "column-25-left", normalizedRect: CGRect(x: 0, y: 0, width: 0.25, height: 1)),
            SnapZone(id: "column-50-center", normalizedRect: CGRect(x: 0.25, y: 0, width: 0.5, height: 1)),
            SnapZone(id: "column-25-right", normalizedRect: CGRect(x: 0.75, y: 0, width: 0.25, height: 1)),
        ]
    )

    /// 7. Two full-width rows stacked vertically. Not one of Windows 11's
    /// six landscape layouts; it exists for portrait displays, where
    /// side-by-side columns become too narrow to be useful. `row-top` has
    /// `y == 0.5` in AppKit orientation.
    static let stackedRows = SnapLayout(
        id: "stacked-rows",
        name: "Stacked rows",
        zones: [
            SnapZone(id: "row-top", normalizedRect: CGRect(x: 0, y: 0.5, width: 1, height: 0.5)),
            SnapZone(id: "row-bottom", normalizedRect: CGRect(x: 0, y: 0, width: 1, height: 0.5)),
        ]
    )

    // MARK: - Catalog

    /// Every layout, in Windows 11 flyout order, with the portrait
    /// stacked-rows layout appended last.
    static var all: [SnapLayout] {
        [halves, twoThirds, threeColumns, mainPlusStacked, quarters, centerWide, stackedRows]
    }

    /// Layouts ordered for a display with the given aspect ratio
    /// (`width / height` of the visible frame).
    ///
    /// Ordering choices, by aspect. Every landscape-ish aspect
    /// (>= 0.9) returns exactly the six Windows 11 layouts — stacked
    /// rows is a portrait-only layout and never appears there, so the
    /// flyout matches Windows 11's six miniatures (and its 1-6
    /// number keys cover every layout shown):
    /// - **Ultrawide (aspect >= 2.0, e.g. 21:9 and wider):** column
    ///   layouts first — three equal columns, then 25/50/25, then
    ///   two-thirds — because the extra width is best spent on more
    ///   side-by-side windows.
    /// - **Landscape (1.2 <= aspect < 2.0, e.g. 16:9, 16:10):** the
    ///   canonical Windows 11 order.
    /// - **Squarish (0.9 <= aspect < 1.2):** halves and quarters first,
    ///   and the three-column layouts demoted to the end since their
    ///   columns get narrow.
    /// - **Portrait (aspect < 0.9):** stacked rows first, then
    ///   quarters and halves, with the column layouts last. This may
    ///   exceed six layouts; the flyout's number keys cover the
    ///   first six and the rest stay reachable by mouse/arrows.
    ///
    /// A non-positive or non-finite aspect falls back to the canonical
    /// landscape order.
    static func layouts(forAspect aspect: CGFloat) -> [SnapLayout] {
        guard aspect.isFinite, aspect > 0 else {
            // Canonical landscape order (the six Windows 11 layouts).
            return [halves, twoThirds, threeColumns, mainPlusStacked, quarters, centerWide]
        }
        switch aspect {
        case 2.0...:
            // Ultrawide: columns first, no stacked rows.
            return [threeColumns, centerWide, twoThirds, halves, mainPlusStacked, quarters]
        case 1.2..<2.0:
            // Standard landscape: exactly the six Windows 11 layouts.
            return [halves, twoThirds, threeColumns, mainPlusStacked, quarters, centerWide]
        case 0.9..<1.2:
            // Squarish: halves/quarters lead, columns demoted; still
            // exactly the six Windows 11 layouts (no stacked rows).
            return [halves, quarters, mainPlusStacked, twoThirds, threeColumns, centerWide]
        default:
            // Portrait: stacked rows first, column layouts last.
            return [stackedRows, quarters, halves, mainPlusStacked,
                    twoThirds, threeColumns, centerWide]
        }
    }
}
