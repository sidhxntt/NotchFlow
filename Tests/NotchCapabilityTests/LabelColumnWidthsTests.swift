import XCTest
@testable import NotchCapabilities

/// UAT-08: one Settings page's label column never sizes another's.
final class LabelColumnWidthsTests: XCTestCase {
    func testEachPageKeepsItsOwnColumn() {
        var reported = LabelColumnWidths(["Agent": 90])
        reported.merge(LabelColumnWidths(["Agent": 110]))
        reported.merge(LabelColumnWidths(["Media": 150]))
        let stored = LabelColumnWidths().adopting(reported)

        XCTAssertEqual(stored.width(for: "Agent"), 110, "the page's widest label")
        XCTAssertEqual(stored.width(for: "Media"), 150, "not Agent's shorter column")
        XCTAssertNil(stored.width(for: "Global"), "unmeasured pages use their own widths")
    }

    func testAMeasurementFromTheOutgoingPageLeavesTheNewPageAlone() {
        let stored = LabelColumnWidths(["Media": 150]).adopting(LabelColumnWidths(["Agent": 90]))
        XCTAssertEqual(stored.width(for: "Media"), 150)
        XCTAssertEqual(stored.width(for: "Agent"), 90)
    }

    func testAShorterRemeasurementReplacesTheOldWidth() {
        let stored = LabelColumnWidths(["Media": 150]).adopting(LabelColumnWidths(["Media": 120]))
        XCTAssertEqual(stored.width(for: "Media"), 120)
    }
}
