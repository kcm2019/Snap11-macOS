import XCTest
@testable import Snap11

/// Pure-geometry tests for `LayoutCatalog` and `SnapGeometry`. These need
/// no running app, no accessibility permission, and no display: every
/// input is a value type.
///
/// Note: wiring this file into a test target (and making the app target
/// `@testable`-importable as `Snap11`) is the project setup's job; this
/// file only assumes that wiring exists.
final class GeometryTests: XCTestCase {

    private let accuracy: CGFloat = 0.000_001

    // MARK: - Layout catalog invariants

    func testEveryLayoutTilesTheUnitSquareWithoutOverlap() {
        for layout in LayoutCatalog.all {
            var totalArea: CGFloat = 0
            for zone in layout.zones {
                let rect = zone.normalizedRect
                // Every zone lies inside the unit square.
                XCTAssertGreaterThanOrEqual(rect.minX, -accuracy, "\(layout.id)/\(zone.id)")
                XCTAssertGreaterThanOrEqual(rect.minY, -accuracy, "\(layout.id)/\(zone.id)")
                XCTAssertLessThanOrEqual(rect.maxX, 1 + accuracy, "\(layout.id)/\(zone.id)")
                XCTAssertLessThanOrEqual(rect.maxY, 1 + accuracy, "\(layout.id)/\(zone.id)")
                XCTAssertGreaterThan(rect.width, 0, "\(layout.id)/\(zone.id)")
                XCTAssertGreaterThan(rect.height, 0, "\(layout.id)/\(zone.id)")
                totalArea += rect.width * rect.height
            }
            // Areas sum to the whole square: no gaps.
            XCTAssertEqual(totalArea, 1, accuracy: accuracy, layout.id)

            // No two zones overlap (with full coverage, that also proves
            // the tiling is exact).
            for i in layout.zones.indices {
                for j in layout.zones.indices where j > i {
                    let overlap = layout.zones[i].normalizedRect
                        .intersection(layout.zones[j].normalizedRect)
                    let overlapArea = overlap.isNull ? 0 : overlap.width * overlap.height
                    XCTAssertEqual(
                        overlapArea, 0, accuracy: accuracy,
                        "\(layout.id): \(layout.zones[i].id) overlaps \(layout.zones[j].id)"
                    )
                }
            }
        }
    }

    func testCatalogContainsWindows11SixPlusStackedRows() {
        XCTAssertEqual(
            LayoutCatalog.all.map(\.id),
            ["halves", "two-thirds", "three-columns", "main-plus-stacked",
             "quarters", "center-wide", "stacked-rows"]
        )
    }

    func testZoneIDsAreUniqueWithinEachLayout() {
        for layout in LayoutCatalog.all {
            let ids = layout.zones.map(\.id)
            XCTAssertEqual(Set(ids).count, ids.count, layout.id)
        }
    }

    func testTopZonesHaveYOfOneHalfInAppKitOrientation() {
        // AppKit origin is bottom-left: top zones start at y == 0.5,
        // bottom zones at y == 0. Getting this backwards would flip
        // every layout vertically.
        let quarters = LayoutCatalog.quarters.zones
        let topLeft = quarters.first { $0.id == "top-left" }
        let bottomLeft = quarters.first { $0.id == "bottom-left" }
        XCTAssertEqual(topLeft?.normalizedRect.minY ?? -1, 0.5, accuracy: accuracy)
        XCTAssertEqual(bottomLeft?.normalizedRect.minY ?? -1, 0, accuracy: accuracy)

        let rows = LayoutCatalog.stackedRows.zones
        XCTAssertEqual(rows.first { $0.id == "row-top" }?.normalizedRect.minY ?? -1, 0.5, accuracy: accuracy)
        XCTAssertEqual(rows.first { $0.id == "row-bottom" }?.normalizedRect.minY ?? -1, 0, accuracy: accuracy)
    }

    func testTwoThirdsSplitIsTwoThirdsOneThird() {
        let zones = LayoutCatalog.twoThirds.zones
        XCTAssertEqual(zones[0].normalizedRect.width, 2.0 / 3.0, accuracy: accuracy)
        XCTAssertEqual(zones[1].normalizedRect.width, 1.0 / 3.0, accuracy: accuracy)
        XCTAssertEqual(zones[1].normalizedRect.minX, 2.0 / 3.0, accuracy: accuracy)
    }

    func testCenterWideSplitIs25_50_25() {
        let widths = LayoutCatalog.centerWide.zones.map(\.normalizedRect.width)
        XCTAssertEqual(widths.count, 3)
        XCTAssertEqual(widths[0], 0.25, accuracy: accuracy)
        XCTAssertEqual(widths[1], 0.5, accuracy: accuracy)
        XCTAssertEqual(widths[2], 0.25, accuracy: accuracy)
    }

    // MARK: - Aspect-based ordering

    func testUltrawidePutsColumnsFirstAndDropsStackedRows() {
        let layouts = LayoutCatalog.layouts(forAspect: 21.0 / 9.0)
        XCTAssertEqual(layouts.first?.id, "three-columns")
        XCTAssertFalse(layouts.contains { $0.id == "stacked-rows" })
    }

    func testStandardLandscapeUsesWindows11Order() {
        let layouts = LayoutCatalog.layouts(forAspect: 16.0 / 9.0)
        // Exactly the six Windows 11 layouts; stacked-rows is
        // portrait-only.
        XCTAssertEqual(layouts.map(\.id),
                       ["halves", "two-thirds", "three-columns",
                        "main-plus-stacked", "quarters", "center-wide"])
        XCTAssertEqual(layouts.first?.id, "halves")
    }

    func testPortraitPutsStackedRowsFirstAndDemotesColumns() {
        let layouts = LayoutCatalog.layouts(forAspect: 9.0 / 16.0)
        XCTAssertEqual(layouts.first?.id, "stacked-rows")
        // Column layouts are still offered, just last.
        XCTAssertEqual(layouts.suffix(3).map(\.id),
                       ["two-thirds", "three-columns", "center-wide"])
    }

    func testInvalidAspectFallsBackToCanonicalOrder() {
        let landscape = ["halves", "two-thirds", "three-columns",
                         "main-plus-stacked", "quarters", "center-wide"]
        XCTAssertEqual(
            LayoutCatalog.layouts(forAspect: 0).map(\.id), landscape)
        XCTAssertEqual(
            LayoutCatalog.layouts(forAspect: .nan).map(\.id), landscape)
    }

    // MARK: - Gap math

    func testZeroGapTilesExactly() {
        let visible = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let left = SnapGeometry.halfFrame(.left, in: visible, gap: 0)
        let right = SnapGeometry.halfFrame(.right, in: visible, gap: 0)
        XCTAssertEqual(left, CGRect(x: 0, y: 0, width: 500, height: 800))
        XCTAssertEqual(right, CGRect(x: 500, y: 0, width: 500, height: 800))
        // Adjacent edges touch: no gap, no overlap.
        XCTAssertEqual(left.maxX, right.minX, accuracy: accuracy)
    }

    func testGapIsExactAtEdgeAndBetweenWindows() {
        // Rule: visible frame inset by gap/2, zone inset by gap/2, so
        // both the screen-edge gap and the inter-window gap equal `gap`.
        let visible = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let gap: CGFloat = 8
        let left = SnapGeometry.halfFrame(.left, in: visible, gap: gap)
        let right = SnapGeometry.halfFrame(.right, in: visible, gap: gap)

        // Edge gaps.
        XCTAssertEqual(left.minX - visible.minX, gap, accuracy: accuracy)
        XCTAssertEqual(visible.maxX - right.maxX, gap, accuracy: accuracy)
        XCTAssertEqual(left.minY - visible.minY, gap, accuracy: accuracy)
        XCTAssertEqual(visible.maxY - left.maxY, gap, accuracy: accuracy)
        // Interior gap between the two halves.
        XCTAssertEqual(right.minX - left.maxX, gap, accuracy: accuracy)
        // The halves stay equal in size.
        XCTAssertEqual(left.width, right.width, accuracy: accuracy)
        XCTAssertEqual(left.height, right.height, accuracy: accuracy)
    }

    func testGapAppliesToStackedZonesVertically() {
        let visible = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let gap: CGFloat = 10
        let top = SnapGeometry.quarterFrame(horizontal: .left, vertical: .up, in: visible, gap: gap)
        let bottom = SnapGeometry.quarterFrame(horizontal: .left, vertical: .down, in: visible, gap: gap)
        XCTAssertEqual(top.minY - bottom.maxY, gap, accuracy: accuracy)
        XCTAssertEqual(visible.maxY - top.maxY, gap, accuracy: accuracy)
        XCTAssertEqual(bottom.minY - visible.minY, gap, accuracy: accuracy)
    }

    func testNegativeGapBehavesAsZero() {
        let visible = CGRect(x: 0, y: 0, width: 1000, height: 800)
        XCTAssertEqual(
            SnapGeometry.halfFrame(.left, in: visible, gap: -20),
            SnapGeometry.halfFrame(.left, in: visible, gap: 0)
        )
    }

    func testOversizedGapNeverProducesNegativeSize() {
        let visible = CGRect(x: 0, y: 0, width: 100, height: 80)
        let frame = SnapGeometry.halfFrame(.left, in: visible, gap: 10_000)
        XCTAssertGreaterThanOrEqual(frame.width, 0)
        XCTAssertGreaterThanOrEqual(frame.height, 0)
    }

    // MARK: - Half / quarter / maximized frames

    func testHalfFramesInOffsetVisibleFrame() {
        // Non-zero origin, as on a secondary display or above the Dock.
        let visible = CGRect(x: 100, y: 50, width: 1000, height: 800)
        XCTAssertEqual(
            SnapGeometry.halfFrame(.left, in: visible, gap: 0),
            CGRect(x: 100, y: 50, width: 500, height: 800)
        )
        XCTAssertEqual(
            SnapGeometry.halfFrame(.right, in: visible, gap: 0),
            CGRect(x: 600, y: 50, width: 500, height: 800)
        )
        // .up is the top half: larger y in AppKit coordinates.
        XCTAssertEqual(
            SnapGeometry.halfFrame(.up, in: visible, gap: 0),
            CGRect(x: 100, y: 450, width: 1000, height: 400)
        )
        XCTAssertEqual(
            SnapGeometry.halfFrame(.down, in: visible, gap: 0),
            CGRect(x: 100, y: 50, width: 1000, height: 400)
        )
    }

    func testQuarterFrames() {
        let visible = CGRect(x: 100, y: 50, width: 1000, height: 800)
        XCTAssertEqual(
            SnapGeometry.quarterFrame(horizontal: .left, vertical: .up, in: visible, gap: 0),
            CGRect(x: 100, y: 450, width: 500, height: 400)
        )
        XCTAssertEqual(
            SnapGeometry.quarterFrame(horizontal: .right, vertical: .up, in: visible, gap: 0),
            CGRect(x: 600, y: 450, width: 500, height: 400)
        )
        XCTAssertEqual(
            SnapGeometry.quarterFrame(horizontal: .left, vertical: .down, in: visible, gap: 0),
            CGRect(x: 100, y: 50, width: 500, height: 400)
        )
        XCTAssertEqual(
            SnapGeometry.quarterFrame(horizontal: .right, vertical: .down, in: visible, gap: 0),
            CGRect(x: 600, y: 50, width: 500, height: 400)
        )
    }

    func testZoneFrameMatchesHalfAndQuarterHelpers() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let gap: CGFloat = 8
        let halfLeft = LayoutCatalog.halves.zones[0]
        XCTAssertEqual(
            SnapGeometry.frame(for: halfLeft, in: visible, gap: gap),
            SnapGeometry.halfFrame(.left, in: visible, gap: gap)
        )
        let topRight = LayoutCatalog.quarters.zones.first { $0.id == "top-right" }!
        XCTAssertEqual(
            SnapGeometry.frame(for: topRight, in: visible, gap: gap),
            SnapGeometry.quarterFrame(horizontal: .right, vertical: .up, in: visible, gap: gap)
        )
    }

    func testMaximizedFrame() {
        let visible = CGRect(x: 0, y: 25, width: 1512, height: 944)
        XCTAssertEqual(
            SnapGeometry.maximizedFrame(in: visible, gap: 0),
            visible
        )
        XCTAssertEqual(
            SnapGeometry.maximizedFrame(in: visible, gap: 8),
            visible.insetBy(dx: 8, dy: 8)
        )
        // Consistent with a full-square zone through the general path.
        let full = SnapZone(id: "full", normalizedRect: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertEqual(
            SnapGeometry.frame(for: full, in: visible, gap: 8),
            SnapGeometry.maximizedFrame(in: visible, gap: 8)
        )
    }
}
