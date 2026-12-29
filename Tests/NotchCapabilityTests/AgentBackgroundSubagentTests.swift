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
    var state = AgentSessionState(id: "s1", source: .claude, status: .working,
                                  workflows: [.init(id: "wf_1", name: nil, journal: .init())])
    state.apply(status: .done)
    #expect(state.status == .working)
}

/// The records Claude Code writes to `subagents/workflows/wf_<id>/journal.jsonl`,
/// keys shortened and results dropped.
private let journalLines = """
{"type":"launched"}
{"type":"started","key":"v2:1","agentId":"a1","label":"m1:foundation","phase":"Foundation"}
{"type":"result","key":"v2:1","agentId":"a1","result":{"status":"complete"}}
{"type":"started","key":"v2:2","agentId":"a2","label":"m2:batch","phase":"Build"}
{"type":"started","key":"v2:3","agentId":"a3","label":"m3:simulator","phase":"Build"}
{"type":"failed","key":"v2:2","agentId":"a2"}
"""

@Test func workflowPhaseCountsOnlyItsOwnAgents() {
    let journal = ClaudeWorkflowJournal(data: Data(journalLines.utf8))
    #expect(journal.runningCount == 1)
    // Foundation's finished agent is not in Build's count; a failed one has ended.
    #expect(journal.activePhases == [.init(title: "Build", running: 1, ended: 1)])
}

@Test func aStepRunningTenAgentsShowsTen() {
    var lines = [#"{"type":"started","agentId":"f1","phase":"Foundation"}"#,
                 #"{"type":"result","agentId":"f1"}"#]
    lines += (1...10).map { #"{"type":"started","agentId":"b\#($0)","phase":"Build"}"# }
    let plan = ["Foundation", "Build", "Integrate"]
    func run() -> ClaudeWorkflowRun {
        .init(id: "wf_1", name: "ship", plannedPhases: plan,
              journal: .init(data: Data(lines.joined(separator: "\n").utf8)))
    }
    #expect(run().phaseLines == ["Step 2/3 Build · 10 running · 0/10 done"])
    #expect(run().runningAgents == 10)
    lines += (1...4).map { #"{"type":"result","agentId":"b\#($0)"}"# }
    #expect(run().phaseLines == ["Step 2/3 Build · 6 running · 4/10 done"])
    #expect(run().runningAgents == 6)
    lines += (5...10).map { #"{"type":"result","agentId":"b\#($0)"}"# }
    #expect(run().phaseLines == ["Step 2/3 Build · 10/10 done"]) // between steps
    #expect(run().runningAgents == 0)
}

@Test func overlappingPhasesEachGetTheirOwnLine() {
    let lines = journalLines + "\n" + #"{"type":"started","agentId":"r1","phase":"Review"}"#
    let run = ClaudeWorkflowRun(id: "wf_1", name: "ship", plannedPhases: ["Foundation", "Build"],
                                journal: .init(data: Data(lines.utf8)))
    // Review is not in the plan, so it has no step number.
    #expect(run.phaseLines == ["Step 2/2 Build · 1 running · 1/2 done", "Review · 1 running · 0/1 done"])
    #expect(run.runningAgents == 2)
}

@Test func aRunWithNoAgentsYetIsJustItsName() {
    #expect(ClaudeWorkflowRun(id: "wf_1", name: nil, journal: .init()).summary == "Workflow")
}

@Test func plannedPhasesAreReadFromTheScriptsMeta() {
    let script = """
    export const meta = {
      name: 'ship', description: 'a [draft] plan',
      phases: [
        { title: 'Foundation', detail: 'title: not this [one]' },
        { title: "Bob's build" },
        { detail: 'x', title: 'Fix \\'em' },
      ],
    }
    const x = [{ title: 'Other' }]
    """
    #expect(ClaudeWorkflowRun.plannedPhases(inScript: script) == ["Foundation", "Bob's build", "Fix 'em"])
    #expect(ClaudeWorkflowRun.plannedPhases(inScript: "export const meta = { name: 'x' }") == [])
}

@Test func workflowNameComesFromItsSavedScript() {
    let files = ["other-wf_111-aaa.js", "build-all-milestones-wf_385c82c4-ef1.js"]
    #expect(ClaudeWorkflowRun.name(runID: "wf_385c82c4-ef1", scriptFiles: files) == "build-all-milestones")
    #expect(ClaudeWorkflowRun.name(runID: "wf_999", scriptFiles: files) == nil)
}

@Test func theWorkflowJournalIsNotAnAgent() {
    let run = URL(fileURLWithPath: "/p/-proj/abc/subagents/workflows/wf_1")
    #expect(ClaudeSubagentActivity.agentID(forTranscript: run.appendingPathComponent("journal.jsonl")) == nil)
    #expect(ClaudeSubagentActivity.agentID(forTranscript: run.appendingPathComponent("agent-a4e3.jsonl")) == "a4e3")
}
