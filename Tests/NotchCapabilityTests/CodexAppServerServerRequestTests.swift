import XCTest
@testable import NotchCapabilities

/// Request shapes follow `codex app-server generate-json-schema` (codex
/// 0.179.0): `McpServerElicitationRequestParams` and `ServerRequest`.
final class CodexAppServerServerRequestTests: XCTestCase {
    private func params(_ json: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]) ?? [:]
    }

    func testMcpToolCallElicitationBecomesAnApprovalCard() {
        let route = CodexAppServerServerRequest.classify(
            method: "mcpServer/elicitation/request",
            params: params("""
            {"threadId":"t1","turnId":"u1","serverName":"github","mode":"form",
             "message":"Allow GitHub to create a branch?",
             "requestedSchema":{"type":"object","properties":{}},
             "_meta":{"codex_approval_kind":"mcp_tool_call","connector_name":"GitHub",
                      "tool_title":"Create branch"}}
            """))
        XCTAssertEqual(route, .mcpToolApproval(threadID: "t1",
                                               title: "Allow GitHub to create a branch?",
                                               detail: "MCP: GitHub · Create branch"))
    }

    func testMcpToolApprovalWithoutMessageStillReadsAsAQuestion() {
        let route = CodexAppServerServerRequest.classify(
            method: "mcpServer/elicitation/request",
            params: params("""
            {"threadId":"t1","serverName":"docs","mode":"form","message":"  ",
             "requestedSchema":{"type":"object","properties":{}},
             "_meta":{"codex_approval_kind":"mcp_tool_call"}}
            """))
        XCTAssertEqual(route, .mcpToolApproval(threadID: "t1",
                                               title: "Run a tool from docs?",
                                               detail: "MCP: docs"))
    }

    func testOtherElicitationsAreDeclinedNotLeftWaiting() {
        let form = params("""
        {"threadId":"t1","serverName":"x","mode":"form","message":"Your name?",
         "requestedSchema":{"type":"object","properties":{"name":{"type":"string"}}}}
        """)
        let url = params("""
        {"threadId":"t1","serverName":"x","mode":"url","message":"Sign in",
         "url":"https://example.com","elicitationId":"e1"}
        """)
        XCTAssertEqual(CodexAppServerServerRequest.classify(
            method: "mcpServer/elicitation/request", params: form), .declineElicitation)
        XCTAssertEqual(CodexAppServerServerRequest.classify(
            method: "mcpServer/elicitation/request", params: url), .declineElicitation)
    }

    func testKnownApprovalsAndUnhandledRequests() {
        XCTAssertEqual(CodexAppServerServerRequest.classify(
            method: "item/commandExecution/requestApproval", params: [:]), .commandApproval)
        XCTAssertEqual(CodexAppServerServerRequest.classify(
            method: "item/fileChange/requestApproval", params: [:]), .genericApproval)
        XCTAssertEqual(CodexAppServerServerRequest.classify(
            method: "item/permissions/requestApproval", params: [:]), .genericApproval)
        for method in ["item/tool/requestUserInput", "item/tool/call", "applyPatchApproval",
                       "execCommandApproval", "account/chatgptAuthTokens/refresh"] {
            XCTAssertEqual(CodexAppServerServerRequest.classify(method: method, params: [:]),
                           .unsupported, method)
        }
    }

    func testElicitationResultShapes() {
        let accept = CodexAppServerServerRequest.elicitationResult(approved: true)
        XCTAssertEqual(accept["action"] as? String, "accept")
        XCTAssertNotNil(accept["content"] as? [String: Any])
        XCTAssertNil(accept["_meta"], "accept runs once; nothing is persisted")
        let decline = CodexAppServerServerRequest.elicitationResult(approved: false)
        XCTAssertEqual(decline["action"] as? String, "decline")
        XCTAssertTrue(JSONSerialization.isValidJSONObject(accept))
    }

    func testTurnCompletedCarriesItsTurnID() {
        let notification = CodexAppServerNotification.decode(Data("""
        {"method":"turn/completed","params":{"threadId":"t1",
         "turn":{"id":"turn-7","status":"interrupted","items":[]}}}
        """.utf8))
        XCTAssertEqual(notification?.turnID, "turn-7")
        XCTAssertEqual(notification?.turnStatus, "interrupted")
    }
}
