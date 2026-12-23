import Foundation
import Testing
@testable import NotchCapabilities

// Modes and turn outcomes the notch used to misreport. Every Codex shape below
// was checked against rollouts recorded by Codex 0.179.0.

private func turn(mode: String = "default", policy: String = "on-request") -> [String: Any] {
    ["type": "turn_context", "payload": ["collaboration_mode": ["mode": mode], "approval_policy": policy]]
}

private func event(_ payload: [String: Any]) -> [String: Any] {
    ["type": "event_msg", "payload": payload]
}

private func questionCall(_ id: String) -> [String: Any] {
    ["type": "response_item", "payload": ["type": "function_call", "name": "request_user_input",
                                          "call_id": id, "arguments": "{}"]]
}

private func callOutput(_ id: String) -> [String: Any] {
    ["type": "response_item", "payload": ["type": "function_call_output", "call_id": id, "output": "Yes"]]
}

// MARK: - Plans being carried out

@Test func codexImplementingAnAcceptedPlanReadsWorkingNotDone() {
    let entries = [turn(mode: "plan"), event(["type": "task_complete"]),
                   turn(mode: "default"), event(["type": "task_started"])]
    #expect(CodexTranscriptStatus.reading(in: entries).status == .working)
}

@Test func claudeImplementingAnAcceptedPlanReadsWorkingNotDone() {
    let entries: [[String: Any]] = [
        ["type": "permission-mode", "sessionId": "s1", "permissionMode": "plan"],
        ["type": "assistant", "sessionId": "s1", "message": ["content": [
            ["type": "tool_use", "name": "ExitPlanMode", "id": "t1"]]]],
        ["type": "user", "sessionId": "s1", "message": ["content": [
            ["type": "tool_result", "tool_use_id": "t1"]]]],
        ["type": "assistant", "sessionId": "s1", "message": ["content": [
            ["type": "tool_use", "name": "Edit", "id": "t2"]]]]
    ]
    #expect(ClaudeTranscriptStatus.reading(in: entries).status == .working)
}

@Test func aFinishedPlanTurnStillShowsItsPlanCheck() {
    #expect(AgentSessionStatus.planReady.resolved(terminal: .completed) == .planReady)
}

// MARK: - Failed turns

@Test func codexTurnThatHitItsUsageLimitReadsClosedNotDone() {
    let entries = [turn(), event(["type": "task_started"]),
                   event(["type": "task_complete", "last_agent_message": NSNull(),
                          "error": ["message": "You've hit your usage limit.",
                                    "codex_error_info": "usage_limit_exceeded"]])]
    let signals = CodexTranscriptStatus.signals(in: entries)
    #expect(!signals.completed)
    #expect(signals.aborted)
    #expect(CodexTranscriptStatus.reading(in: entries).status == .interrupted)
}

@Test func codexCompletionWithANullErrorIsAnOrdinaryDone() {
    let entries = [turn(), event(["type": "task_complete", "error": NSNull()])]
    #expect(CodexTranscriptStatus.reading(in: entries).status == .done)
}

// MARK: - Goals

@Test func codexGoalStoppedAtALimitReadsBlockedNotTheOlderGoal() {
    let goal: (String) -> [String: Any] = { status in
        event(["type": "thread_goal_updated", "goal": ["objective": "Ship", "status": status]])
    }
    #expect(CodexTranscriptStatus.goal(in: [goal("active"), goal("usageLimited")])?.status == .blocked)
    #expect(CodexTranscriptStatus.goal(in: [goal("active"), goal("budgetLimited")])?.status == .blocked)
}

// MARK: - Questions

@Test func codexUnansweredQuestionReadsQuestion() {
    let entries = [turn(mode: "plan"), event(["type": "task_started"]), questionCall("call_1")]
    #expect(CodexTranscriptStatus.awaitsAnswer(in: entries))
    #expect(CodexTranscriptStatus.reading(in: entries).status == .question)
}

@Test func codexAnsweredQuestionGoesBackToItsMode() {
    let entries = [turn(mode: "plan"), questionCall("call_1"), callOutput("call_1")]
    #expect(!CodexTranscriptStatus.awaitsAnswer(in: entries))
    #expect(CodexTranscriptStatus.reading(in: entries).status == .planning)
}

@Test func aQuestionFromAnEarlierTurnIsNotPending() {
    let entries = [turn(), questionCall("call_1"), event(["type": "turn_aborted"]), turn()]
    #expect(!CodexTranscriptStatus.awaitsAnswer(in: entries))
}

// MARK: - Approval policy

@Test func codexNeverPolicyIsReadFromTheNewestTurn() {
    #expect(CodexTranscriptStatus.neverAsks(in: [turn(policy: "on-request"), turn(policy: "never")]))
    #expect(!CodexTranscriptStatus.neverAsks(in: [turn(policy: "never"), turn(policy: "on-request")]))
    #expect(!CodexTranscriptStatus.neverAsks(in: [["type": "turn_context",
                                                  "payload": ["approval_policy": ["granular": [:]]]]]))
}
