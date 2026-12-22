import XCTest
@testable import NotchCapabilities

/// "Respect auto mode": NotchFlow reads which mode each session is in and
/// leaves the decision to the CLI's own reviewer when it is set to decide.
final class AgentAutoModeTests: XCTestCase {
    private func entries(_ lines: [String]) -> [[String: Any]] {
        lines.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }

    // MARK: Claude transcripts

    func testClaudePermissionModeIsTheNewestRecord() {
        let transcript = entries([
            #"{"type":"permission-mode","permissionMode":"default","sessionId":"s"}"#,
            #"{"type":"user","sessionId":"s"}"#,
            #"{"type":"permission-mode","permissionMode":"auto","sessionId":"s"}"#,
            #"{"type":"assistant","sessionId":"s"}"#
        ])
        XCTAssertEqual(ClaudeTranscriptStatus.permissionMode(in: transcript), "auto")
        XCTAssertTrue(AgentAutoModePolicy.isClaudeAuto(ClaudeTranscriptStatus.permissionMode(in: transcript)))
    }

    func testClaudeShiftTabOutOfAutoIsNotAuto() {
        let transcript = entries([
            #"{"type":"permission-mode","permissionMode":"auto","sessionId":"s"}"#,
            #"{"type":"permission-mode","permissionMode":"acceptEdits","sessionId":"s"}"#
        ])
        XCTAssertFalse(AgentAutoModePolicy.isClaudeAuto(ClaudeTranscriptStatus.permissionMode(in: transcript)))
    }

    func testClaudeTranscriptWithoutModeRecord() {
        XCTAssertNil(ClaudeTranscriptStatus.permissionMode(in: entries([#"{"type":"user","sessionId":"s"}"#])))
    }

    // MARK: Codex transcripts

    func testCodexReviewerIsTheNewestTurnContext() {
        let rollout = entries([
            #"{"type":"turn_context","payload":{"approval_policy":"on-request","approvals_reviewer":"user"}}"#,
            #"{"type":"event_msg","payload":{"type":"task_complete"}}"#,
            #"{"type":"turn_context","payload":{"approval_policy":"on-request","approvals_reviewer":"auto_review"}}"#
        ])
        XCTAssertEqual(CodexTranscriptStatus.approvalsReviewer(in: rollout), "auto_review")
    }

    func testCodexAutoReviewValues() {
        XCTAssertTrue(AgentAutoModePolicy.isCodexAutoReview("auto_review"))
        XCTAssertTrue(AgentAutoModePolicy.isCodexAutoReview("guardian_subagent"))
        XCTAssertFalse(AgentAutoModePolicy.isCodexAutoReview("user"))
        XCTAssertFalse(AgentAutoModePolicy.isCodexAutoReview(nil))
    }

    // MARK: Terminal Codex hook

    private func codexRequest(reviewer: String?) throws -> CodexTerminalHookRequest {
        var object: [String: Any] = ["v": 1, "source": "codex", "session_id": "t1", "cwd": "/w",
                                     "tool_name": "Bash", "detail": "rm -rf build", "action": "gate"]
        if let reviewer { object["reviewer"] = reviewer }
        return try XCTUnwrap(CodexTerminalHookRequest.decode(JSONSerialization.data(withJSONObject: object)))
    }

    func testAutoReviewSessionDefersToCodexWhenRespected() throws {
        let request = try codexRequest(reviewer: "auto_review")
        XCTAssertEqual(request.reviewer, "auto_review")
        XCTAssertTrue(request.defersToCodexReviewer(respectsAutoMode: true))
        XCTAssertFalse(request.defersToCodexReviewer(respectsAutoMode: false))
    }

    func testUserReviewedSessionStillAsksInTheNotch() throws {
        XCTAssertFalse(try codexRequest(reviewer: "user").defersToCodexReviewer(respectsAutoMode: true))
    }

    func testOlderHookWithoutReviewerStillAsksInTheNotch() throws {
        let request = try codexRequest(reviewer: nil)
        XCTAssertNil(request.reviewer)
        XCTAssertFalse(request.defersToCodexReviewer(respectsAutoMode: true))
    }

    // MARK: Claude hook payload

    func testLaunchedPermissionRequestIsMarked() throws {
        let launched = try XCTUnwrap(ClaudeHookRequest.decode(Data(#"""
        {"session_id":"s","hook_event_name":"PermissionRequest","tool_name":"Bash",
         "permission_mode":"auto","notchflow_launched":true}
        """#.utf8)))
        XCTAssertTrue(launched.launchedByNotchFlow)
        let terminal = try XCTUnwrap(ClaudeHookRequest.decode(Data(
            #"{"session_id":"s","hook_event_name":"PermissionRequest","tool_name":"Bash"}"#.utf8)))
        XCTAssertFalse(terminal.launchedByNotchFlow)
    }

    // MARK: Session card

    func testSessionStateCarriesAutoApprovals() {
        XCTAssertFalse(AgentSessionState(id: "s", source: .claude, status: .working).autoApprovals)
        XCTAssertTrue(AgentSessionState(id: "s", source: .codex, status: .working, autoApprovals: true).autoApprovals)
    }
    // MARK: Claude PreToolUse pass-through

    private func preToolUse(mode: String?, launched: Bool = false) throws -> ClaudeHookRequest {
        var object: [String: Any] = ["session_id": "s", "hook_event_name": "PreToolUse",
                                     "tool_name": "Bash", "tool_use_id": "t",
                                     "tool_input": ["command": "ls"]]
        if let mode { object["permission_mode"] = mode }
        if launched { object["notchflow_launched"] = true }
        return try XCTUnwrap(ClaudeHookRequest.decode(object))
    }

    func testAutoModePreToolUseIsLeftToClaude() throws {
        XCTAssertTrue(try preToolUse(mode: "auto").defersToClaude(respectsAutoMode: true))
        XCTAssertTrue(try preToolUse(mode: "dontAsk").defersToClaude(respectsAutoMode: true))
        XCTAssertTrue(try preToolUse(mode: "bypassPermissions").defersToClaude(respectsAutoMode: true))
    }

    func testAskingModesStillGateInTheNotch() throws {
        XCTAssertFalse(try preToolUse(mode: "default").defersToClaude(respectsAutoMode: true))
        XCTAssertFalse(try preToolUse(mode: "acceptEdits").defersToClaude(respectsAutoMode: true))
        XCTAssertFalse(try preToolUse(mode: nil).defersToClaude(respectsAutoMode: true))
    }

    func testPassThroughNeedsTheSettingAndAPreToolUse() throws {
        XCTAssertFalse(try preToolUse(mode: "auto").defersToClaude(respectsAutoMode: false))
        let permission = try XCTUnwrap(ClaudeHookRequest.decode(
            ["session_id": "s", "hook_event_name": "PermissionRequest", "tool_name": "Bash",
             "permission_mode": "auto"] as [String: Any]))
        XCTAssertFalse(permission.defersToClaude(respectsAutoMode: true))
    }

    // MARK: Legacy global PreToolUse gate

    func testLegacyPreToolUseGateIsRemovedAndEverythingElseKept() {
        let gate = "/usr/bin/python3 \"/Users/me/Library/Application Support/NotchFlow/ClaudeHook/notchflow-approval-hook.py\""
        let configuration: [String: Any] = [
            "model": "opus",
            "hooks": [
                "PreToolUse": [
                    ["matcher": "*", "hooks": [["type": "command", "command": "python3 ~/.claude/notchflow/notchflow-hook.py busy"]]],
                    ["matcher": "Bash|Edit|Write|NotebookEdit", "hooks": [["type": "command", "command": gate]]],
                    ["matcher": "Bash", "hooks": [["type": "command", "command": "other-tool check"],
                                                  ["type": "command", "command": gate]]]
                ],
                "PermissionRequest": [["matcher": "*", "hooks": [["type": "command", "command": gate + " permission"]]]]
            ]
        ]
        let result = NotchFlowHookEntries.removingLegacyClaudePreToolUseGate(from: configuration)
        XCTAssertEqual(result.removed, 2)
        XCTAssertEqual(result.value["model"] as? String, "opus")
        let hooks = result.value["hooks"] as? [String: Any] ?? [:]
        let pre = hooks["PreToolUse"] as? [[String: Any]] ?? []
        let commands = pre.flatMap { ($0["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String } }
        XCTAssertEqual(commands, ["python3 ~/.claude/notchflow/notchflow-hook.py busy", "other-tool check"])
        XCTAssertEqual((hooks["PermissionRequest"] as? [Any])?.count, 1)
    }

    func testNoLegacyGateLeavesConfigurationAlone() {
        let configuration: [String: Any] = ["hooks": ["Stop": [["hooks": [["type": "command", "command": "x"]]]]]]
        XCTAssertEqual(NotchFlowHookEntries.removingLegacyClaudePreToolUseGate(from: configuration).removed, 0)
    }
}
