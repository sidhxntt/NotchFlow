import XCTest
@testable import NotchCapabilities

/// Payloads are shaped after `codex app-server generate-ts` (codex 0.167.0):
/// `ItemStartedNotification` / `ItemCompletedNotification` carry
/// `{item, threadId, turnId}`, and `ThreadItem` is a flat object tagged by `type`.
final class CodexAppServerItemTests: XCTestCase {
    private func decode(_ json: String) -> CodexAppServerItem? {
        CodexAppServerItem.decode(Data(json.utf8))
    }

    func testCommandExecutionCompletedCarriesOutputAndExitCode() {
        let item = decode("""
        {"jsonrpc":"2.0","method":"item/completed","params":{"threadId":"t1","turnId":"u1",
         "item":{"type":"commandExecution","id":"c1","command":"swift test","cwd":"/repo",
                 "processId":null,"source":"agent","status":"completed","commandActions":[],
                 "aggregatedOutput":"All tests passed","exitCode":0,"durationMs":12,
                 "pluginId":null,"scriptPath":null}}}
        """)
        XCTAssertEqual(item, CodexAppServerItem(
            phase: .completed, threadID: "t1", itemID: "c1",
            kind: .command(command: "swift test", output: "All tests passed",
                           exitCode: 0, status: "completed")))
    }

    func testFileChangeReadsPathsAndKinds() {
        let item = decode("""
        {"method":"item/started","params":{"threadId":"t1","turnId":"u1",
         "item":{"type":"fileChange","id":"f1","status":"inProgress","changes":[
            {"path":"/repo/a.swift","kind":{"type":"update","move_path":null},"diff":""},
            {"path":"/repo/b.swift","kind":{"type":"add"},"diff":""},
            {"path":"","kind":{"type":"delete"},"diff":""}]}}}
        """)
        XCTAssertEqual(item?.phase, .started)
        XCTAssertEqual(item?.kind, .fileChange(changes: [
            .init(path: "/repo/a.swift", kind: "update"),
            .init(path: "/repo/b.swift", kind: "add"),
        ], status: "inProgress"))
    }

    func testReasoningSummaryAndUnknownTypes() {
        let reasoning = decode("""
        {"method":"item/completed","params":{"threadId":"t1","turnId":"u1",
         "item":{"type":"reasoning","id":"r1","summary":["Look at tests","Then fix"],"content":[]}}}
        """)
        XCTAssertEqual(reasoning?.kind, .reasoning(text: "Look at tests\nThen fix"))
        let other = decode("""
        {"method":"item/completed","params":{"threadId":"t1","turnId":"u1",
         "item":{"type":"contextCompaction","id":"x1"}}}
        """)
        XCTAssertEqual(other?.kind, .other(type: "contextCompaction"))
    }

    func testRequestsAndOtherMethodsAreNotItems() {
        XCTAssertNil(decode("""
        {"id":7,"method":"item/completed","params":{"threadId":"t1","item":{"type":"agentMessage","id":"m1","text":"x"}}}
        """))
        XCTAssertNil(decode("""
        {"method":"item/agentMessage/delta","params":{"threadId":"t1","itemId":"m1","delta":"x"}}
        """))
    }

    func testDeltaNotificationCarriesItsItemID() {
        let note = CodexAppServerNotification.decode(Data("""
        {"method":"item/agentMessage/delta","params":{"threadId":"t1","turnId":"u1","itemId":"m2","delta":"Hi"}}
        """.utf8))
        XCTAssertEqual(note?.itemID, "m2")
        XCTAssertEqual(note?.delta, "Hi")
    }

    func testFailedTurnCarriesTheServerReason() {
        let note = CodexAppServerNotification.decode(Data("""
        {"method":"turn/completed","params":{"threadId":"t1","turn":{"id":"u1","status":"failed",
         "error":{"message":"  The model gpt-x does not exist  ","codexErrorInfo":null,"additionalDetails":null}}}}
        """.utf8))
        XCTAssertEqual(note?.turnStatus, "failed")
        XCTAssertEqual(note?.turnErrorMessage, "The model gpt-x does not exist")
    }

    func testSeparateMessagesGetAParagraphBreak() {
        var text = CodexAppServerTurnText()
        text.append("Running the ", itemID: "m1")
        text.append("tests.", itemID: "m1")
        text.append("Done: all green.", itemID: "m2")
        XCTAssertEqual(text.text, "Running the tests.\n\nDone: all green.")
        text.append("\n", itemID: "m2")
        text.append("Next", itemID: "m3")
        XCTAssertEqual(text.text, "Running the tests.\n\nDone: all green.\n\nNext")
    }
}
