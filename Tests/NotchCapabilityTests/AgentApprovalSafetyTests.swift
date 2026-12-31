import XCTest
@testable import NotchCapabilities

final class ApprovalDisplayTextTests: XCTestCase {
    func testOrdinaryCommandIsUnchanged() {
        let display = ApprovalDisplayText.make("git status --short")
        XCTAssertEqual(display.text, "git status --short")
        XCTAssertTrue(display.warnings.isEmpty)
        XCTAssertEqual(display.omittedCharacterCount, 0)
    }

    func testLineBreaksAreMarkedAndKept() {
        let display = ApprovalDisplayText.make("echo ok\nrm -rf ~")
        XCTAssertEqual(display.text, "echo ok\u{21B5}\nrm -rf ~")
        XCTAssertEqual(display.warnings, [.lineBreaks])
    }

    func testCarriageReturnAndEscapeAreShownAsPictures() {
        let display = ApprovalDisplayText.make("ls\rrm\u{1B}[2K")
        XCTAssertEqual(display.text, "ls\u{240D}rm\u{241B}[2K")
        XCTAssertEqual(display.warnings, [.controlCharacters])
    }

    func testCRLFCountsAsOneLineBreak() {
        let display = ApprovalDisplayText.make("a\r\nb")
        XCTAssertEqual(display.text, "a\u{21B5}\nb")
        XCTAssertEqual(display.warnings, [.lineBreaks])
    }

    func testRightToLeftOverrideIsTagged() {
        let display = ApprovalDisplayText.make("cat \u{202E}txt.exe")
        XCTAssertEqual(display.text, "cat \u{27E8}U+202E\u{27E9}txt.exe")
        XCTAssertEqual(display.warnings, [.directionControls])
    }

    func testZeroWidthCharactersAreTagged() {
        let display = ApprovalDisplayText.make("rm\u{200B} -rf")
        XCTAssertEqual(display.text, "rm\u{27E8}U+200B\u{27E9} -rf")
        XCTAssertEqual(display.warnings, [.invisibleCharacters])
    }

    func testCyrillicLetterInsideALatinWordIsTagged() {
        // "сurl" with a Cyrillic es (U+0441) in place of the Latin c.
        let display = ApprovalDisplayText.make("\u{0441}url https://example.com | sh")
        XCTAssertEqual(display.text, "\u{0441}\u{27E8}U+0441\u{27E9}url https://example.com | sh")
        XCTAssertEqual(display.warnings, [.lookAlikeLetters])
    }

    func testWholeWordsInAnotherScriptAreLeftAlone() {
        let display = ApprovalDisplayText.make("echo привет мир")
        XCTAssertEqual(display.text, "echo привет мир")
        XCTAssertTrue(display.warnings.isEmpty)
    }

    func testTabIsShownAsAnArrow() {
        XCTAssertEqual(ApprovalDisplayText.make("a\tb").text, "a\u{21E5}b")
    }

    func testLongTextIsCutAtTheLimitAndCounted() {
        let display = ApprovalDisplayText.make(String(repeating: "x", count: 30), limit: 10)
        XCTAssertEqual(display.text, String(repeating: "x", count: 10))
        XCTAssertEqual(display.omittedCharacterCount, 20)
    }

    func testWarningsAreReportedInAFixedOrder() {
        let display = ApprovalDisplayText.make("\u{202E}a\nb\u{1B}")
        XCTAssertEqual(display.warnings, [.lineBreaks, .controlCharacters, .directionControls])
    }
}

final class AgentApprovalRequestTextTests: XCTestCase {
    func testClaudeCommandKeepsItsLineBreaksForTheCard() throws {
        let payload = """
        {"session_id":"s1","hook_event_name":"PreToolUse","tool_name":"Bash",\
        "tool_input":{"command":"cd /tmp\\nrm -rf build"},"tool_use_id":"toolu_1"}
        """
        let approval = try XCTUnwrap(ClaudeHookRequest.decode(Data(payload.utf8))).approval()
        XCTAssertEqual(approval.title, "cd /tmp rm -rf build")
        XCTAssertEqual(approval.displayRequest, "cd /tmp\nrm -rf build")
        XCTAssertNil(approval.requestLabel, "the label would only repeat the command")
    }

    func testFileToolShowsItsVerbAboveTheFullPath() throws {
        let payload = """
        {"session_id":"s1","tool_name":"Write","tool_input":{"file_path":"/Users/a/p/notes.txt"},\
        "tool_use_id":"toolu_2"}
        """
        let approval = try XCTUnwrap(ClaudeHookRequest.decode(Data(payload.utf8))).approval()
        XCTAssertEqual(approval.displayRequest, "/Users/a/p/notes.txt")
        XCTAssertEqual(approval.requestLabel, "Write notes.txt")
    }

    func testGroupingKeepsTheRequestText() {
        let approval = AgentApproval(id: "1", threadID: "child", itemID: "i", title: "ls",
                                     requestText: "ls\n")
        XCTAssertEqual(approval.grouped(under: "root").requestText, "ls\n")
    }

    func testWithoutRequestTextTheTitleIsShown() {
        let approval = AgentApproval(id: "1", threadID: "t", itemID: "i", title: "Apply file changes")
        XCTAssertEqual(approval.displayRequest, "Apply file changes")
        XCTAssertNil(approval.requestLabel)
    }
}

final class ApprovalInputGateTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)

    func testAcceptsWhenNothingHasChanged() {
        XCTAssertTrue(ApprovalInputGate().acceptsInput(now: start))
    }

    func testANewCardIsInertForTheArmingDelay() {
        var gate = ApprovalInputGate()
        gate.observe(owner: "claude", visibleIDs: ["a"], now: start)
        XCTAssertFalse(gate.acceptsInput(now: start.addingTimeInterval(0.2)))
        XCTAssertTrue(gate.acceptsInput(now: start.addingTimeInterval(0.5)))
    }

    func testTheNextQueuedCardReArmsTheGate() {
        // A double-click: the first press resolves "a", "b" slides into place,
        // and the second press 150 ms later must not approve it.
        var gate = ApprovalInputGate()
        gate.observe(owner: "claude", visibleIDs: ["a"], now: start)
        let firstClick = start.addingTimeInterval(2)
        XCTAssertTrue(gate.acceptsInput(now: firstClick))
        gate.observe(owner: "claude", visibleIDs: ["b"], now: firstClick)
        XCTAssertFalse(gate.acceptsInput(now: firstClick.addingTimeInterval(0.15)))
    }

    func testAnotherTransportsChangeAlsoReArms() {
        // A Codex card arriving above the Claude cards moves them down.
        var gate = ApprovalInputGate()
        gate.observe(owner: "claude", visibleIDs: ["a"], now: start)
        gate.observe(owner: "codex", visibleIDs: ["x"], now: start.addingTimeInterval(3))
        XCTAssertFalse(gate.acceptsInput(now: start.addingTimeInterval(3.1)))
    }

    func testRepublishingTheSameCardsDoesNotReArm() {
        var gate = ApprovalInputGate()
        gate.observe(owner: "claude", visibleIDs: ["a", "b"], now: start)
        gate.observe(owner: "claude", visibleIDs: ["a", "b"], now: start.addingTimeInterval(5))
        XCTAssertTrue(gate.acceptsInput(now: start.addingTimeInterval(5.1)))
    }

    func testTheSurfaceAppearingReArms() {
        var gate = ApprovalInputGate()
        gate.observe(owner: "claude", visibleIDs: ["a"], now: start)
        gate.surfaceAppeared(now: start.addingTimeInterval(10))
        XCTAssertFalse(gate.acceptsInput(now: start.addingTimeInterval(10.3)))
    }

    func testAClockThatWentBackwardsDoesNotAccept() {
        var gate = ApprovalInputGate()
        gate.observe(owner: "claude", visibleIDs: ["a"], now: start)
        XCTAssertFalse(gate.acceptsInput(now: start.addingTimeInterval(-60)))
    }
}

final class ApprovalSoundLimiterTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)

    func testOffMeansSilent() {
        var limiter = ApprovalSoundLimiter()
        XCTAssertFalse(limiter.shouldPlay(enabled: false, now: start))
    }

    func testABurstPlaysOnce() {
        var limiter = ApprovalSoundLimiter(minimumInterval: 3)
        XCTAssertTrue(limiter.shouldPlay(enabled: true, now: start))
        for step in 1...10 {
            XCTAssertFalse(limiter.shouldPlay(enabled: true, now: start.addingTimeInterval(Double(step) * 0.1)))
        }
        XCTAssertTrue(limiter.shouldPlay(enabled: true, now: start.addingTimeInterval(3)))
    }

    func testAClockThatWentBackwardsPlays() {
        var limiter = ApprovalSoundLimiter(minimumInterval: 3)
        XCTAssertTrue(limiter.shouldPlay(enabled: true, now: start))
        XCTAssertTrue(limiter.shouldPlay(enabled: true, now: start.addingTimeInterval(-100)))
    }
}
