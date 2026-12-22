import XCTest
@testable import NotchCapabilities

/// UAT-05: ⌘⇧I only opens a picker whose control is on screen.
final class PickerShortcutTargetTests: XCTestCase {
    func testAgentModeOpensTheAgentCard() {
        XCTAssertEqual(PickerShortcutTarget.resolve(composeRowVisible: true, agentComposeActive: true,
                                                    askDestination: true), .agentPicker)
    }

    func testAskOpensTheAskChipMenu() {
        XCTAssertEqual(PickerShortcutTarget.resolve(composeRowVisible: true, agentComposeActive: false,
                                                    askDestination: true), .askModelMenu)
    }

    func testCaptureAndAnswersFallBackToTheBodyMenu() {
        XCTAssertEqual(PickerShortcutTarget.resolve(composeRowVisible: true, agentComposeActive: false,
                                                    askDestination: false), .modelMenu,
                       "Capture hides the Ask chip")
        XCTAssertEqual(PickerShortcutTarget.resolve(composeRowVisible: false, agentComposeActive: true,
                                                    askDestination: true), .modelMenu,
                       "an answer has no compose row")
    }
}
