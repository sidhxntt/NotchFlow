import XCTest
@testable import NotchCapabilities

/// UAT-01: an armed agent compose must never show the Ask or Capture face.
final class ComposePillFaceTests: XCTestCase {
    func testAgentModeShowsAgentWhicheverModeItCameFrom() {
        XCTAssertEqual(ComposePillFace.resolve(agentArmed: true, engine: "Codex",
                                               captureDestination: false),
                       .agent(engine: "Codex"))
        XCTAssertEqual(ComposePillFace.resolve(agentArmed: true, engine: "Claude",
                                               captureDestination: true),
                       .agent(engine: "Claude"))
    }

    func testAskAndCaptureAreUnchangedWithoutAnAgent() {
        XCTAssertEqual(ComposePillFace.resolve(agentArmed: false, engine: "Codex",
                                               captureDestination: false), .ask)
        XCTAssertEqual(ComposePillFace.resolve(agentArmed: false, engine: "Codex",
                                               captureDestination: true), .capture)
    }
}
