import Foundation
import Testing
@testable import NotchCapabilities

// A Claude session that launches background agents ends its own turn at once
// (the transcript records `stop_hook_summary` / `turn_duration` and the Stop
// hook fires), while the agents keep working in `subagents/*.jsonl`. The notch
// read that as Done for the whole time they ran. These cover the rules that
// keep such a session Working until its delegated agents finish.

private func answeredTurn() -> AgentTranscriptReading {
    AgentTranscriptReading(activity: .working, terminal: .completed)
}

private func midTurn() -> AgentTranscriptReading {
    AgentTranscriptReading(activity: .working, terminal: nil)
}

private func abortedTurn() -> AgentTranscriptReading {
    AgentTranscriptReading(activity: .working, terminal: .interrupted)
}

/// The shape Claude Code writes beside each child transcript
/// (`agent-<id>.meta.json`). `finished` appears only once the agent is done.
private func meta(finished: Bool?) -> [String: Any] {
    var value: [String: Any] = ["agentType": "general-purpose", "requestShape": "background",
                                "description": "Close known gaps", "spawnDepth": 1]
    if let finished { value["finished"] = finished }
    return value
}

@Test func finishedMetaSettlesAChildEvenMidTurn() {
    #expect(!ClaudeSubagentActivity.isWorking(meta: meta(finished: true), reading: midTurn(), inactiveFor: 1))
}

@Test func unfinishedChildMidTurnIsWorking() {
    #expect(ClaudeSubagentActivity.isWorking(meta: meta(finished: nil), reading: midTurn(), inactiveFor: 1))
}

@Test func unfinishedChildWaitingQuietlyOnItsOwnBackgroundWorkIsWorking() {
    // Its transcript went quiet past the stall bound (a long `act` run), or it
    // answered and is waiting on a job of its own. The meta still says running.
    #expect(ClaudeSubagentActivity.isWorking(meta: meta(finished: nil), reading: midTurn(), inactiveFor: 20 * 60))
    #expect(ClaudeSubagentActivity.isWorking(meta: meta(finished: nil), reading: answeredTurn(), inactiveFor: 20 * 60))
}

@Test func unfinishedChildSilentForOverAnHourIsNotWorking() {
    // A CLI killed mid-run never writes `finished`; it must not hold the row open.
    #expect(!ClaudeSubagentActivity.isWorking(meta: meta(finished: nil), reading: midTurn(),
                                              inactiveFor: ClaudeSubagentActivity.quietBackgroundLimit + 1))
}

@Test func abortedChildIsNotWorking() {
    #expect(!ClaudeSubagentActivity.isWorking(meta: meta(finished: nil), reading: abortedTurn(), inactiveFor: 1))
}

@Test func childWithoutMetaFallsBackToItsTranscript() {
    #expect(ClaudeSubagentActivity.isWorking(meta: nil, reading: midTurn(), inactiveFor: 1))
    #expect(!ClaudeSubagentActivity.isWorking(meta: nil, reading: answeredTurn(), inactiveFor: 1))
    // Stalled with no meta to vouch for it: the transcript's stall rule decides.
    #expect(!ClaudeSubagentActivity.isWorking(meta: nil, reading: midTurn(),
                                              inactiveFor: AgentSessionTerminal.defaultStalledAfter + 1))
}

@Test func completedTurnWithActiveSubagentsReadsWorking() {
    #expect(AgentSessionStatus.done.holdingOpen(activeSubagents: 2) == .working)
    #expect(AgentSessionStatus.done.holdingOpen(activeSubagents: 0) == .done)
}

@Test func onlyAnOrdinaryCompletionIsHeldOpen() {
    // A closed session and a finished plan keep their own presentation; states
    // that already say something live are left exactly as they are.
    for status: AgentSessionStatus in [.interrupted, .planReady, .planning, .needsYou, .question, .working] {
        #expect(status.holdingOpen(activeSubagents: 3) == status)
    }
}

@Test func stopHookDoneMarkerDoesNotSettleASessionWithActiveSubagents() {
    var state = AgentSessionState(id: "s1", source: .claude, status: .working, subagentCount: 1)
    state.apply(status: .done)
    #expect(state.status == .working)
}

@Test func stopHookDoneMarkerSettlesASessionWithNoSubagents() {
    var state = AgentSessionState(id: "s1", source: .claude, status: .working, subagentCount: 0)
    state.apply(status: .done)
    #expect(state.status == .done)
}

// MARK: - Workflows

/// A Workflow agent's meta: foreground, in a run, and never `finished`.
private func workflowMeta() -> [String: Any] {
    ["agentType": "workflow-subagent", "requestShape": "foreground",
     "inWorkflowRun": true, "workflowPhase": "Build"]
}

@Test func workflowAgentThatAnsweredLeavesTheBadgeAtOnce() {
    // Its meta never says finished; trusting the meta would count it for an hour.
    #expect(!ClaudeSubagentActivity.isWorking(meta: workflowMeta(), reading: answeredTurn(), inactiveFor: 5))
}

@Test func workflowAgentMidTurnCountsOnlyWhileItsRunIsLive() {
    #expect(ClaudeSubagentActivity.isWorking(meta: workflowMeta(), reading: midTurn(), inactiveFor: 5))
    #expect(!ClaudeSubagentActivity.isWorking(meta: workflowMeta(), reading: midTurn(), inactiveFor: 5,
                                              workflowRunEnded: true))
}

@Test func aWorkflowRunHoldsItsSessionOpenUntilItsRecordIsWritten() {
    #expect(ClaudeSubagentActivity.workflowRunHoldsOpen(recordExists: false, newestAgentWriteAge: 20 * 60))
    #expect(!ClaudeSubagentActivity.workflowRunHoldsOpen(recordExists: true, newestAgentWriteAge: 1))
    #expect(!ClaudeSubagentActivity.workflowRunHoldsOpen(
        recordExists: false, newestAgentWriteAge: ClaudeSubagentActivity.quietBackgroundLimit + 1))
}

@Test func workflowRunIDComesFromTheAgentsFolder() {
    let root = URL(fileURLWithPath: "/p/-proj/abc")
    let agent = root.appendingPathComponent("subagents/workflows/wf_8ca1d40a-976/agent-a4e3.jsonl")
    #expect(ClaudeSubagentActivity.workflowRunID(forTranscript: agent) == "wf_8ca1d40a-976")
    let plain = root.appendingPathComponent("subagents/agent-a4bc.jsonl")
    #expect(ClaudeSubagentActivity.workflowRunID(forTranscript: plain) == nil)
}

@Test func stopHookDoneMarkerDoesNotSettleASessionWithARunningWorkflow() {
    var state = AgentSessionState(id: "s1", source: .claude, status: .working, runningWorkflows: 1)
    state.apply(status: .done)
    #expect(state.status == .working)
}
