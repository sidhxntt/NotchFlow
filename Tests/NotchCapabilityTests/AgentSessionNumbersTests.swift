import XCTest
@testable import NotchCapabilities

/// UAT-14: a row's session number stays with it as the list changes.
final class AgentSessionNumbersTests: XCTestCase {
    func testANewRowAboveDoesNotRenumberTheOthers() {
        var book = AgentSessionNumbers()
        XCTAssertEqual(book.numbers(for: ["brain"])["brain"], 1)

        let after = book.numbers(for: ["new-run", "brain"])
        XCTAssertEqual(after["brain"], 1, "NotchBrain keeps Session 1")
        XCTAssertEqual(after["new-run"], 2)
    }

    func testAGoneRowFreesItsNumberForTheNextOne() {
        var book = AgentSessionNumbers()
        _ = book.numbers(for: ["a", "b", "c"])
        let after = book.numbers(for: ["a", "c", "d"])
        XCTAssertEqual(after["a"], 1)
        XCTAssertEqual(after["c"], 3)
        XCTAssertEqual(after["d"], 2, "the smallest free number")
        XCTAssertNil(after["b"])
    }
}
