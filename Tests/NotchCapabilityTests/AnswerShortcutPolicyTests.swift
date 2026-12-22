import XCTest
@testable import NotchCapabilities

/// UAT-04: ⌘R and ⌘C after an answer, while the follow-up field has the cursor.
final class AnswerShortcutPolicyTests: XCTestCase {
    func testRegenerateWorksWhileTheFieldHasTheCursor() {
        XCTAssertTrue(AnswerShortcutPolicy.answerHandles(.regenerate, fieldFocused: true,
                                                         fieldEmpty: true, fieldHasSelection: false))
        XCTAssertTrue(AnswerShortcutPolicy.answerHandles(.regenerate, fieldFocused: true,
                                                         fieldEmpty: false, fieldHasSelection: true))
    }

    func testCopyTakesTheAnswerOnlyFromAnEmptyField() {
        XCTAssertTrue(AnswerShortcutPolicy.answerHandles(.copyAnswer, fieldFocused: true,
                                                         fieldEmpty: true, fieldHasSelection: false))
        XCTAssertFalse(AnswerShortcutPolicy.answerHandles(.copyAnswer, fieldFocused: true,
                                                          fieldEmpty: false, fieldHasSelection: true),
                       "selected text copies the selection")
        XCTAssertFalse(AnswerShortcutPolicy.answerHandles(.copyAnswer, fieldFocused: true,
                                                          fieldEmpty: false, fieldHasSelection: false))
    }

    func testWithoutTheCursorBothKeysBelongToTheAnswer() {
        XCTAssertTrue(AnswerShortcutPolicy.answerHandles(.copyAnswer, fieldFocused: false,
                                                         fieldEmpty: false, fieldHasSelection: false))
        XCTAssertTrue(AnswerShortcutPolicy.answerHandles(.regenerate, fieldFocused: false,
                                                         fieldEmpty: false, fieldHasSelection: false))
    }
}
