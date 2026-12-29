import Foundation
import Testing
@testable import NotchCapabilities

// Every fixture below is the shape recorded by a real CLI, checked against the
// transcripts on disk. The rules these cover all previously matched nothing,
// which is why both agents reported "Working" indefinitely.

// MARK: - Claude

private func claudeEntries(_ objects: [[String: Any]]) -> [[String: Any]] { objects }

private func assistant(text: String = "ok", tools: [String] = []) -> [String: Any] {
    var content: [[String: Any]] = [["type": "text", "text": text]]
    content += tools.map { ["type": "tool_use", "name": $0, "id": "toolu_\($0)"] }
    return ["type": "assistant", "sessionId": "s1", "message": ["role": "assistant", "content": content]]
}

private func userPrompt(_ text: String) -> [String: Any] {
    ["type": "user", "sessionId": "s1", "message": ["role": "user", "content": [["type": "text", "text": text]]]]
}

private func toolResult() -> [String: Any] {
    ["type": "user", "sessionId": "s1",
     "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "toolu_Bash"]]]]
}

private func permissionMode(_ mode: String) -> [String: Any] {
    ["type": "permission-mode", "sessionId": "s1", "permissionMode": mode]
}

private func turnEnded() -> [String: Any] {
    ["type": "system", "subtype": "turn_duration", "sessionId": "s1"]
}

/// The bookkeeping Claude Code appends *after* a turn settles. `file-history-snapshot`
/// notably carries no session id at all.
private func trailingNoise() -> [[String: Any]] {
    [["type": "attachment", "sessionId": "s1"],
     ["type": "file-history-snapshot"],
     ["type": "last-prompt", "sessionId": "s1"],
     ["type": "ai-title", "sessionId": "s1"],
     ["type": "mode", "sessionId": "s1", "mode": "normal"]]
}

@Test("a Claude session id survives trailing records that carry none")
func claudeSessionIDIgnoresIdlessTrailingRecords() {
    let entries = claudeEntries([userPrompt("hi"), assistant()] + trailingNoise())

    #expect(ClaudeTranscriptStatus.sessionID(in: entries) == "s1")
}

@Test("a finished Claude turn reads as done even under trailing bookkeeping")
func claudeTurnEndIsFoundBehindTrailingRecords() {
    let entries = claudeEntries([userPrompt("hi"), assistant(tools: ["Bash"]), toolResult(),
                                 assistant(), turnEnded()] + trailingNoise())

    #expect(ClaudeTranscriptStatus.reading(in: entries).status == .done)
}

@Test("a Claude turn whose last answer carries no tool call is done")
func claudeFinalAnswerCompletesTheTurn() {
    let entries = claudeEntries([userPrompt("hi"), assistant()] + trailingNoise())

    #expect(ClaudeTranscriptStatus.reading(in: entries).status == .done)
}

@Test("a Claude turn waiting on a tool result is still working")
func claudePendingToolKeepsWorking() {
    let entries = claudeEntries([userPrompt("hi"), assistant(tools: ["Bash"])])

    #expect(ClaudeTranscriptStatus.reading(in: entries).status == .working)
}

@Test("a new Claude prompt after a finished turn is working again")
func claudeNewPromptReopensTheTurn() {
    let entries = claudeEntries([assistant(), turnEnded(), userPrompt("and now this")])

    #expect(ClaudeTranscriptStatus.reading(in: entries).status == .working)
}

@Test("Claude plan mode reads as Planning")
func claudePlanModeIsPlanning() {
    let entries = claudeEntries([userPrompt("plan it"), permissionMode("plan"),
                                 assistant(tools: ["Read"])])

    #expect(ClaudeTranscriptStatus.reading(in: entries).status == .planning)
}

@Test("leaving Claude plan mode reads as a completed plan, not an ordinary completion")
func claudeLeavingPlanModeIsPlanReady() {
    let entries = claudeEntries([permissionMode("plan"), assistant(tools: ["Read"]),
                                 permissionMode("acceptEdits"), assistant(), turnEnded()])

    let status = ClaudeTranscriptStatus.reading(in: entries).status
    #expect(status == .planReady)
    #expect(status.previewTone == .amber)
}

@Test("Claude's ExitPlanMode tool completes a plan")
func claudeExitPlanModeToolIsPlanReady() {
    // PascalCase. There is no `exit_plan_mode`, which is what the scanner used
    // to look for — so an accepted plan never showed its yellow check.
    let entries = claudeEntries([permissionMode("plan"), assistant(tools: ["ExitPlanMode"])])

    #expect(ClaudeTranscriptStatus.reading(in: entries).activity == .planReady)
}

@Test("an escaped Claude turn reads as a closed session")
func claudeInterruptionIsAClosedSession() {
    let entries = claudeEntries([userPrompt("go"), assistant(tools: ["Bash"]),
                                 userPrompt("[Request interrupted by user]")] + trailingNoise())

    let status = ClaudeTranscriptStatus.reading(in: entries).status
    #expect(status == .interrupted)
    #expect(status.previewLabel == "Closed")
}

@Test("an ordinary Claude turn is never mistaken for an interruption")
func claudeOrdinaryPromptIsNotAnInterruption() {
    let entries = claudeEntries([assistant(), userPrompt("carry on")])

    #expect(ClaudeTranscriptStatus.reading(in: entries).terminal == nil)
}

@Test("Claude's synthetic placeholder never becomes the displayed model")
func claudeSyntheticModelIsSkipped() {
    let entries: [[String: Any]] = [
        ["type": "assistant", "message": ["model": "claude-opus-5"]],
        ["type": "assistant", "message": ["model": "<synthetic>"]]
    ]

    #expect(ClaudeTranscriptStatus.modelName(in: entries) == "claude-opus-5")
}

@Test("a Claude transcript is parsed straight from its JSONL bytes")
func claudeReadingParsesRawJSONL() {
    let lines = [userPrompt("hi"), assistant(), turnEnded()]
        .compactMap { try? JSONSerialization.data(withJSONObject: $0) }
        .map { String(decoding: $0, as: UTF8.self) }
    let data = Data(lines.joined(separator: "\n").utf8)

    #expect(ClaudeTranscriptStatus.reading(in: data).status == .done)
}

// MARK: - Codex

private func codexEvent(_ kind: String) -> [String: Any] {
    ["type": "event_msg", "payload": ["type": kind]]
}

private func codexTurn(mode: String = "default") -> [String: Any] {
    ["type": "turn_context", "payload": ["collaboration_mode": ["mode": mode]]]
}

private func codexGoal(_ status: String) -> [String: Any] {
    ["type": "event_msg", "payload": [
        "type": "thread_goal_updated",
        "threadId": "root-1",
        "goal": ["threadId": "root-1", "objective": "Ship the goal preview", "status": status]
    ]]
}

@Test("an aborted Codex turn reads as a closed session")
func codexAbortedTurnIsAClosedSession() {
    // `turn_aborted` lives inside the `event_msg` envelope. Matching it on the
    // envelope's own `type` — as the scanner did — never fired, so a cancelled
    // Codex run could not reach this state.
    let entries = [codexTurn(), codexEvent("task_started"), codexEvent("turn_aborted")]

    #expect(CodexTranscriptStatus.terminal(in: entries) == .interrupted)
    #expect(CodexTranscriptStatus.reading(in: entries).status == .interrupted)
}

@Test("a completed Codex turn reads as done")
func codexCompletedTurnIsDone() {
    let entries = [codexTurn(), codexEvent("task_started"), codexEvent("task_complete")]

    #expect(CodexTranscriptStatus.reading(in: entries).status == .done)
}

@Test("an earlier Codex turn's completion never settles the newest turn")
func codexOnlyTheNewestTurnCounts() {
    let entries = [codexTurn(), codexEvent("task_complete"),
                   codexTurn(), codexEvent("task_started")]

    #expect(CodexTranscriptStatus.terminal(in: entries) == nil)
    #expect(CodexTranscriptStatus.reading(in: entries).status == .working)
}

@Test("Codex plan mode reads as Planning, and leaving it as a completed plan")
func codexPlanModeTransitions() {
    let planning = [codexTurn(mode: "plan"), codexEvent("task_started")]
    #expect(CodexTranscriptStatus.reading(in: planning).status == .planning)

    let left = [codexTurn(mode: "plan"), codexTurn(mode: "default"), codexEvent("task_complete")]
    #expect(CodexTranscriptStatus.reading(in: left).status == .planReady)
}

@Test("an abort outranks a completion in the same Codex turn")
func codexAbortOutranksCompletion() {
    let entries = [codexTurn(), codexEvent("task_complete"), codexEvent("turn_aborted")]

    #expect(CodexTranscriptStatus.terminal(in: entries) == .interrupted)
}

@Test("the newest Codex goal event reports an active goal")
func codexGoalSetIsObserved() {
    let goal = CodexTranscriptStatus.goal(in: [codexGoal("completed"), codexGoal("active")])

    #expect(goal?.status == .active)
    #expect(goal?.objective == "Ship the goal preview")
}

@Test("a completed Codex goal is distinguished from an ordinary completed turn")
func codexGoalCompletionIsObserved() {
    let goal = CodexTranscriptStatus.goal(in: [codexTurn(), codexEvent("task_complete"), codexGoal("complete")])

    #expect(goal?.status == .completed)
}

// MARK: - Activity aggregation

@Test("a provider's context meter reports one session's window, never their sum")
func activityContextWindowIsNotSummed() {
    let sessions = [
        AIActivityProviderSession(id: "a", providerID: "claude", provider: "Claude", model: "Opus",
                                  status: "Working", contextUsed: 40_000, contextWindow: 200_000),
        AIActivityProviderSession(id: "b", providerID: "claude", provider: "Claude", model: "Opus",
                                  status: "Working", contextUsed: 150_000, contextWindow: 200_000)
    ]

    let summary = AIActivityProviderAggregation.summaries(for: sessions)[0]

    #expect(summary.contextWindow == 200_000)
    #expect(summary.contextUsed == 150_000)
    #expect(summary.sessionCount == 2)
}

@Test("a provider with no reported context leaves its meter empty")
func activityContextIsAbsentWithoutReadings() {
    let sessions = [
        AIActivityProviderSession(id: "a", providerID: "claude", provider: "Claude",
                                  model: "Opus", status: "Working")
    ]

    let summary = AIActivityProviderAggregation.summaries(for: sessions)[0]

    #expect(summary.contextUsed == nil)
    #expect(summary.contextWindow == nil)
}

// MARK: - Context window

@Test("an unstated Claude window starts at the standard tier")
func claudeWindowDefaultsToTheStandardTier() {
    #expect(AgentModelContextWindow.window(for: "claude-opus-5", source: .claude,
                                           observedUsed: 40_000) == 200_000)
}

@Test("occupancy past the standard tier promotes the Claude window, never pins the meter at 100%")
func claudeWindowPromotesOnObservedUsage() {
    // The reading from the reported screenshot: a session holding just over
    // 200k on a long-context tier used to render "200k / 200k · 100%" in red.
    let window = AgentModelContextWindow.window(for: "claude-opus-5", source: .claude,
                                                observedUsed: 214_000)

    #expect(window == 1_000_000)

    let state = AgentSessionState(id: "s", source: .claude, status: .working,
                                  contextUsed: 214_000, contextWindow: window)
    #expect(state.contextPercentageLabel == "21%")
    #expect(state.contextTone == .green)
}

@Test("a model id that names its own long-context tier is believed up front")
func modelIDDeclaringItsTierIsBelieved() {
    #expect(AgentModelContextWindow.window(for: "claude-opus-5[1m]", source: .claude,
                                           observedUsed: 10_000) == 1_000_000)
}

@Test("a window the CLI reported outranks the assumed tier")
func reportedWindowWins() {
    #expect(AgentModelContextWindow.window(reported: 258_400, model: "gpt-5.6-terra",
                                           source: .codex, observedUsed: 21_000) == 258_400)
}

@Test("even a reported window is promoted when the session outgrows it")
func reportedWindowIsStillAFloor() {
    #expect(AgentModelContextWindow.window(reported: 200_000, model: "gpt-5.6-terra",
                                           source: .codex, observedUsed: 300_000) == 400_000)
}

@Test("usage beyond every known tier reports itself rather than a full meter")
func usageBeyondEveryTierReportsItself() {
    let window = AgentModelContextWindow.window(for: "claude-opus-5", source: .claude,
                                                observedUsed: 1_400_000)

    #expect(window == 1_400_000)
}

@Test("a session with no reported window never renders as full")
func missingWindowNeverRendersFull() {
    let state = AgentSessionState(id: "s", source: .claude, status: .working,
                                  contextUsed: 900_000, contextWindow: nil)

    #expect(state.contextLimit == 900_000)
    #expect(state.contextProgress == 1)

    let small = AgentSessionState(id: "s", source: .claude, status: .working,
                                  contextUsed: 20_000, contextWindow: nil)
    #expect(small.contextLimit == 200_000)
    #expect(small.contextPercentageLabel == "10%")
}

// MARK: - Plan summary

private func exitPlanMode(_ plan: String) -> [String: Any] {
    ["type": "assistant", "sessionId": "s1",
     "message": ["role": "assistant",
                 "content": [["type": "tool_use", "name": "ExitPlanMode",
                              "id": "toolu_plan", "input": ["plan": plan]]]]]
}

@Test("a presented plan is read from the ExitPlanMode call")
func planSummaryComesFromExitPlanMode() {
    let entries = claudeEntries([permissionMode("plan"),
                                 exitPlanMode("## Plan\n\n1. Fix the scanner\n2. Add tests")])

    #expect(ClaudeTranscriptStatus.planSummary(in: entries) == "Plan Fix the scanner Add tests")
}

@Test("the newest plan wins when a session replanned")
func newestPlanWins() {
    let entries = claudeEntries([exitPlanMode("First attempt"),
                                 userPrompt("try again"),
                                 exitPlanMode("Second attempt")])

    #expect(ClaudeTranscriptStatus.planSummary(in: entries) == "Second attempt")
}

@Test("a transcript with no plan reports none")
func noPlanReportsNil() {
    #expect(ClaudeTranscriptStatus.planSummary(in: claudeEntries([userPrompt("hi"), assistant()])) == nil)
}

@Test("a long plan is capped rather than flooding the row")
func longPlanIsCapped() {
    let plan = String(repeating: "step and more detail ", count: 60)
    let summary = ClaudeTranscriptStatus.planSummary(in: claudeEntries([exitPlanMode(plan)]))

    #expect(summary?.count == 221)          // 220 + the ellipsis
    #expect(summary?.hasSuffix("…") == true)
}

@Test("a plan that is only markdown scaffolding reports none")
func emptyScaffoldingPlanReportsNil() {
    #expect(ClaudeTranscriptStatus.condense("###\n\n- \n\n* ") == nil)
}

@Test("a session carries its plan summary onto the card")
func sessionStateCarriesThePlanSummary() {
    let state = AgentSessionState(id: "s", source: .claude, status: .planReady,
                                  planSummary: "Fix the scanner")

    #expect(state.planSummary == "Fix the scanner")
}

// MARK: - Codex session identity

/// The real shape of a spawned sub-agent's `session_meta` payload: `source` is a
/// nested object rather than a flag, and `session_id` holds the PARENT's id
/// while `id` holds this rollout's own.
private func codexSubagentMeta() -> [String: Any] {
    ["session_id": "parent-019ff608",
     "id": "child-01a01058",
     "parent_thread_id": "parent-019ff608",
     "thread_source": "subagent",
     "source": ["subagent": ["thread_spawn": ["parent_thread_id": "parent-019ff608",
                                              "depth": 1,
                                              "agent_nickname": "Dirac"]]]]
}

private func codexRootMeta(source: String = "cli") -> [String: Any] {
    ["session_id": "root-019ff608", "id": "root-019ff608",
     "thread_source": "user", "source": source]
}

@Test("a spawned Codex sub-agent is recognised as a child")
func codexSubagentIsRecognised() {
    // `source.subagent` is a dictionary, so reading it as a Bool — which the
    // scanner used to do — matched none of the 192 real rollouts on disk.
    let identity = CodexTranscriptStatus.identity(in: codexSubagentMeta())

    #expect(identity?.isSubagent == true)
    #expect(identity?.parentID == "parent-019ff608")
}

@Test("an auto-review guardian thread is a child but not a delegated sub-agent")
func codexGuardianIsAnApprovalReviewer() {
    // As written by Codex 0.179.0 auto-review (seen in local rollouts).
    let identity = CodexTranscriptStatus.identity(in: [
        "id": "01a29d27-5fe3", "session_id": "01a29d27-5078",
        "parent_thread_id": "01a29d27-5078", "thread_source": "guardian_review",
        "source": ["subagent": ["other": "guardian"]]
    ])
    #expect(identity?.isSubagent == true)
    #expect(identity?.parentID == "01a29d27-5078")
    #expect(identity?.isApprovalReviewer == true)
    #expect(CodexTranscriptStatus.identity(in: codexSubagentMeta())?.isApprovalReviewer == false)
}

@Test("a Codex sub-agent keeps its own id, not its parent's")
func codexSubagentKeepsItsOwnID() {
    // Preferring `session_id` gave every concurrent sibling the parent's id,
    // which collides as a ForEach key in the roster.
    #expect(CodexTranscriptStatus.identity(in: codexSubagentMeta())?.id == "child-01a01058")
}

@Test("a user-started Codex session is not a child, whatever its source string")
func codexRootIsNotAChild() {
    for source in ["cli", "vscode", "exec"] {
        let identity = CodexTranscriptStatus.identity(in: codexRootMeta(source: source))
        #expect(identity?.isSubagent == false)
        #expect(identity?.parentID == nil)
        #expect(identity?.id == "root-019ff608")
    }
}

@Test("a sub-agent with only the nested parent link still joins its parent")
func codexNestedParentLinkIsEnough() {
    var meta = codexSubagentMeta()
    meta.removeValue(forKey: "parent_thread_id")
    meta.removeValue(forKey: "thread_source")

    let identity = CodexTranscriptStatus.identity(in: meta)
    #expect(identity?.isSubagent == true)
    #expect(identity?.parentID == "parent-019ff608")
}

@Test("a rollout with no identity at all is skipped")
func codexMetaWithoutAnIDIsSkipped() {
    #expect(CodexTranscriptStatus.identity(in: ["source": "cli"]) == nil)
}

@Test("a recognised hierarchy counts sub-agents against their root")
func codexHierarchyCountsSubagents() {
    // The end-to-end consequence: with `isSubagent` always false the hierarchy
    // stayed empty, so the badge never appeared and approvals never grouped.
    let children = [codexSubagentMeta()].compactMap { CodexTranscriptStatus.identity(in: $0) }
    let hierarchy = CodexSessionHierarchy(parentBySessionID: Dictionary(
        uniqueKeysWithValues: children.compactMap { identity in
            identity.parentID.map { (identity.id, $0) }
        }))

    #expect(hierarchy.subagentCount(for: "parent-019ff608") == 1)
    #expect(hierarchy.rootSessionID(for: "child-01a01058") == "parent-019ff608")
}

// MARK: - An open session is not a working session

private func localCommand(_ text: String) -> [String: Any] {
    ["type": "user", "sessionId": "s1", "message": ["role": "user", "content": text]]
}

@Test("running a local slash command leaves an idle session settled, not Working")
func localCommandOutputIsNotAPrompt() {
    // `/model` appends these two records and touches the file. Read as prompts,
    // they made an idle session look like it owed an answer to something that
    // was never a question.
    let entries = claudeEntries([
        userPrompt("do the thing"), assistant(), turnEnded(),
        localCommand("<command-name>/model</command-name><command-message>model</command-message>"),
        localCommand("<local-command-stdout>Set model to Opus 5</local-command-stdout>")
    ])

    #expect(ClaudeTranscriptStatus.reading(in: entries).status == .done)
}

@Test("injected meta context is not a prompt either")
func injectedMetaIsNotAPrompt() {
    var meta = userPrompt("<system-reminder>background context</system-reminder>")
    meta["isMeta"] = true
    let entries = claudeEntries([assistant(), turnEnded(), meta])

    #expect(ClaudeTranscriptStatus.reading(in: entries).status == .done)
}

@Test("a real prompt after a local command still reads as Working")
func aRealPromptAfterChromeStillWorks() {
    let entries = claudeEntries([
        assistant(), turnEnded(),
        localCommand("<local-command-stdout>Set model to Opus 5</local-command-stdout>"),
        userPrompt("now do this")
    ])

    #expect(ClaudeTranscriptStatus.reading(in: entries).status == .working)
}

@Test("a turn that has gone silent past the stall window is no longer Working")
func aStalledTurnStopsClaimingToWork() {
    // Measured across 21,957 real mid-turn gaps: p99 is 125s. Silence past 180s
    // is a turn that died, not slow work.
    let entries = claudeEntries([userPrompt("go"), assistant(tools: ["Bash"])])

    #expect(ClaudeTranscriptStatus.reading(in: entries, inactiveFor: 5).status == .working)
    #expect(ClaudeTranscriptStatus.reading(in: entries, inactiveFor: 120).status == .working)
    #expect(ClaudeTranscriptStatus.reading(in: entries, inactiveFor: 181).status == .interrupted)
}

@Test("silence never overrides a turn that explicitly finished")
func silenceDoesNotRewriteAFinishedTurn() {
    let entries = claudeEntries([userPrompt("go"), assistant(), turnEnded()])

    #expect(ClaudeTranscriptStatus.reading(in: entries, inactiveFor: 9_000).status == .done)
}

@Test("a parsed Claude reading can be reused while its silence clock advances")
func cachedClaudeReadingStillExpires() {
    let reading = ClaudeTranscriptStatus.reading(in: claudeEntries([
        userPrompt("go"), assistant(tools: ["Bash"])
    ]))

    #expect(reading.resolved(inactiveFor: 5) == .working)
    #expect(reading.resolved(inactiveFor: 181) == .interrupted)
}

@Test("a stalled Codex turn stops claiming to work too")
func codexStalledTurnStopsClaimingToWork() {
    let entries = [codexTurn(), codexEvent("task_started")]

    #expect(CodexTranscriptStatus.reading(in: entries, inactiveFor: 60).status == .working)
    #expect(CodexTranscriptStatus.reading(in: entries, inactiveFor: 181).status == .interrupted)

    let finished = [codexTurn(), codexEvent("task_complete")]
    #expect(CodexTranscriptStatus.reading(in: finished, inactiveFor: 9_000).status == .done)
}

@Test("the stall window sits above real work and below the roster's own cutoff")
func stallWindowIsBoundedOnBothSides() {
    // Above the measured p99 mid-turn gap (125s) so slow work is not libelled,
    // and below the scanner's five-minute file window so the rule can still act.
    #expect(AgentSessionTerminal.stalledAfter > 125)
    #expect(AgentSessionTerminal.stalledAfter < 300)
}

// MARK: - Sub-agents are counted in the present tense

@Test("only sub-agents still running count toward the badge")
func onlyLiveSubagentsAreCounted() {
    let hierarchy = CodexSessionHierarchy(parentBySessionID: [
        "child-a": "root", "child-b": "root", "child-c": "root"
    ])

    // All six finished an hour ago: the badge must not say "3".
    #expect(hierarchy.activeSubagentCount(for: "root", activeIDs: []) == 0)
    #expect(hierarchy.activeSubagentCount(for: "root", activeIDs: ["child-b"]) == 1)
    #expect(hierarchy.activeSubagentCount(for: "root", activeIDs: ["child-a", "child-c"]) == 2)
    // The hierarchy itself still knows all three, so a finished child's approval
    // continues to route to its parent.
    #expect(hierarchy.subagentCount(for: "root") == 3)
}

@Test("a settled session yields no badge at all")
func settledSessionsHaveNoBadge() {
    for status in [AgentSessionStatus.done, .planReady, .interrupted] {
        #expect(status.isSettled)
    }
    for status in [AgentSessionStatus.working, .planning, .needsYou, .question] {
        #expect(!status.isSettled)
    }
    #expect(AgentSessionState(id: "s", source: .codex, status: .working,
                              subagentCount: 0).subagentBadge == nil)
}

@Test("a window another session of the same model proved applies to a fresh one")
func provenWindowAppliesToFreshSessions() {
    // Seen on the owner's Mac: Opus sessions at 349k, 366k and 705k with
    // `"model": "opus"` (no [1m]), while a fresh one at 90k read "/ 200,000".
    #expect(AgentModelContextWindow.provenTier(source: .claude, used: 349_047) == 1_000_000)
    #expect(AgentModelContextWindow.window(for: "claude-opus-5-5", source: .claude,
                                           observedUsed: 90_921, proven: 1_000_000) == 1_000_000)
}

@Test("usage inside the standard tier proves nothing")
func standardUsageProvesNothing() {
    #expect(AgentModelContextWindow.provenTier(source: .claude, used: 150_000) == nil)
    #expect(AgentModelContextWindow.provenTier(source: .claude, used: nil) == nil)
}

// MARK: - AI activity project context

@Test("a project's context is its newest live session of the selected provider")
func projectContextIsNewestSessionOfProvider() {
    let now = Date()
    let candidates: [AIActivityContextCandidate] = [
        .init(provider: "Claude", sessionID: "a", used: 13_000, window: 200_000, lastActivityAt: now.addingTimeInterval(-90)),
        .init(provider: "Claude", sessionID: "b", used: 36_000, window: 200_000, lastActivityAt: now.addingTimeInterval(-10)),
        .init(provider: "Codex", sessionID: "c", used: 90_000, window: 272_000, lastActivityAt: now)
    ]
    let reading = AIActivityProjectContext.reading(provider: "Claude", among: candidates)
    #expect(reading == .init(used: 36_000, window: 200_000, liveSessions: 2))
    #expect(reading?.remaining == 164_000)
    #expect(reading?.percentUsed == 18)
    #expect(AIActivityProjectContext.reading(provider: "Codex", among: candidates)?.used == 90_000)
    #expect(AIActivityProjectContext.reading(provider: "Chat", among: candidates) == nil)
}

@Test("a live session that also has recorded usage counts once")
func liveAndRecordedSessionsCountOnce() {
    let live: [AIActivityContextCandidate] = [
        .init(provider: "Claude", sessionID: "S1", used: 1, window: nil, lastActivityAt: nil),
        .init(provider: "Codex", sessionID: "0199a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a5b", used: 1, window: nil, lastActivityAt: nil),
        .init(provider: "Claude", sessionID: nil, used: nil, window: nil, lastActivityAt: nil)
    ]
    let recorded: Set<String> = ["s1", "s2", "rollout-2026-12-22T10-00-00-0199a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a5b"]
    #expect(AIActivityProjectContext.sessionCount(recorded: recorded, live: live) == 4)
}

// MARK: - Session origin

@Test("Claude sessions started through the SDK are background runs")
func claudeSDKEntrypointsAreBackground() {
    #expect(AgentSessionOrigin.isBackgroundClaude(entrypoint: "sdk-cli"))
    #expect(AgentSessionOrigin.isBackgroundClaude(entrypoint: "sdk-ts"))
    #expect(!AgentSessionOrigin.isBackgroundClaude(entrypoint: "cli"))
    #expect(!AgentSessionOrigin.isBackgroundClaude(entrypoint: "claude-vscode"))
    #expect(!AgentSessionOrigin.isBackgroundClaude(entrypoint: "claude-desktop"))
    #expect(!AgentSessionOrigin.isBackgroundClaude(entrypoint: nil))
}

@Test("codex exec and MCP-served Codex are background runs; TUI, IDE and app are not")
func codexExecAndMCPAreBackground() {
    #expect(AgentSessionOrigin.isBackgroundCodex(source: "exec", originator: "codex_exec"))
    #expect(AgentSessionOrigin.isBackgroundCodex(source: "mcp", originator: "codex_mcp"))
    #expect(AgentSessionOrigin.isBackgroundCodex(source: nil, originator: "codex_exec"))
    #expect(!AgentSessionOrigin.isBackgroundCodex(source: "cli", originator: "codex-tui"))
    #expect(!AgentSessionOrigin.isBackgroundCodex(source: "vscode", originator: "Codex Desktop"))
    #expect(!AgentSessionOrigin.isBackgroundCodex(source: ["subagent": ["other": "guardian"]], originator: "codex-tui"))
}

@Test("only the user's own folders count, never tool data or temp folders")
func onlyUserFoldersCount() {
    let home = "/Users/someone"
    #expect(AgentSessionOrigin.isUserFolder("/Users/someone/Desktop/Code/App", home: home))
    #expect(AgentSessionOrigin.isUserFolder("/Users/someone", home: home))
    #expect(AgentSessionOrigin.isUserFolder("/Volumes/Work/repo", home: home))
    #expect(!AgentSessionOrigin.isUserFolder("/Users/someone/.claude-mem/observer-sessions/-123", home: home))
    #expect(!AgentSessionOrigin.isUserFolder("/Users/someone/.codex", home: home))
    #expect(!AgentSessionOrigin.isUserFolder("/private/tmp/claude-501/x/scratchpad", home: home))
    #expect(!AgentSessionOrigin.isUserFolder("/var/folders/x1/abc/T/run", home: home))
    #expect(!AgentSessionOrigin.isUserFolder(nil, home: home))
    #expect(!AgentSessionOrigin.isUserFolder("  ", home: home))
}

@Test("a Claude session someone started counts wherever it runs")
func interactiveClaudeCountsInAnyFolder() {
    let home = "/Users/someone"
    let scratch = "/private/tmp/claude-501/-Users-someone-App/9460d1f3-6a6d-43e2-ae03-98283132c5e3/scratchpad/trial"
    let hidden = "/Users/someone/.claude-mem/observer-sessions/-123"
    #expect(AgentSessionOrigin.isUserClaude(entrypoint: "cli", cwd: scratch, home: home))
    #expect(AgentSessionOrigin.isUserClaude(entrypoint: "cli", cwd: "/Users/someone/.dotfiles", home: home))
    #expect(!AgentSessionOrigin.isUserClaude(entrypoint: "sdk-cli", cwd: scratch, home: home))
    #expect(!AgentSessionOrigin.isUserClaude(entrypoint: "sdk-cli", cwd: hidden, home: home))
    #expect(!AgentSessionOrigin.isUserClaude(entrypoint: "sdk-cli", cwd: "/Users/someone/App", home: home))
    // No record of who started it: the folder decides, as before.
    #expect(!AgentSessionOrigin.isUserClaude(entrypoint: nil, cwd: hidden, home: home))
    #expect(!AgentSessionOrigin.isUserClaude(entrypoint: nil, cwd: scratch, home: home))
    #expect(AgentSessionOrigin.isUserClaude(entrypoint: nil, cwd: "/Users/someone/App", home: home))
    #expect(!AgentSessionOrigin.isUserClaude(entrypoint: "cli", cwd: nil, home: home))
}

@Test("a folder in a Claude session's scratchpad names the session that owns it")
func scratchpadNamesItsOwner() {
    let id = "9460d1f3-6a6d-43e2-ae03-98283132c5e3"
    #expect(AgentSessionOrigin.scratchpadOwner(of: "/private/tmp/claude-501/-Users-someone-App/\(id)/scratchpad/trial/api")
            == .init(projectFolder: "-Users-someone-App", sessionID: id))
    #expect(AgentSessionOrigin.scratchpadOwner(of: "/tmp/claude-501/-Users-someone-App/\(id)/scratchpad")
            == .init(projectFolder: "-Users-someone-App", sessionID: id))
    #expect(AgentSessionOrigin.scratchpadOwner(of: "/private/tmp/claude-501/-Users-someone-App/\(id)/tasks") == nil)
    #expect(AgentSessionOrigin.scratchpadOwner(of: "/private/tmp/claude-501/-Users-someone-App/notes/scratchpad") == nil)
    #expect(AgentSessionOrigin.scratchpadOwner(of: "/Users/someone/scratchpad/App") == nil)
}

// MARK: - UAT-03: a short NotchFlow Codex run

/// The records a two-second `run pwd` task wrote through Codex 0.179's
/// app-server, with private text removed. The file is far below the scanner's
/// 1 MB tail window, which is the case that used to read back empty.
private func shortCodexRollout() -> String {
    let usage: [String: Any] = ["input_tokens": 15521, "cached_input_tokens": 15390,
                                "cache_write_input_tokens": 98, "output_tokens": 16,
                                "reasoning_output_tokens": 0, "total_tokens": 15537]
    let records: [[String: Any]] = [
        ["timestamp": "2026-12-22T12:52:14.080Z", "type": "session_meta",
         "payload": ["id": "01a29dcf-3767-7a91-b7a3-7cd65f083ae2",
                     "session_id": "01a29dcf-3767-7a91-b7a3-7cd65f083ae2",
                     "cwd": "/Users/someone/Desktop/Project", "originator": "NotchFlow",
                     "source": "vscode", "cli_version": "0.179.0"]],
        ["timestamp": "2026-12-22T12:52:14.082Z", "type": "event_msg",
         "payload": ["type": "task_started"]],
        ["timestamp": "2026-12-22T12:52:15.012Z", "type": "turn_context",
         "payload": ["cwd": "/Users/someone/Desktop/Project", "approvals_reviewer": "auto_review"]],
        ["timestamp": "2026-12-22T12:52:18.134Z", "type": "token_usage_record",
         "payload": ["model": "gpt-5.6-luna", "usage": usage]],
        ["timestamp": "2026-12-22T12:52:18.135Z", "type": "event_msg",
         "payload": ["type": "token_count",
                     "info": ["last_token_usage": usage, "total_token_usage": usage,
                              "model_context_window": 258400]]],
        ["timestamp": "2026-12-22T12:52:18.887Z", "type": "event_msg",
         "payload": ["type": "task_complete", "last_agent_message": "/Users/someone/Desktop/Project",
                     "duration_ms": 4811]],
    ]
    return records.map { String(decoding: try! JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        .joined(separator: "\n") + "\n"
}

@Test("a rollout smaller than the tail window is read whole, so a finished run reads Done with its context")
func shortRolloutTailReadsWhole() throws {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("uat03-\(UUID().uuidString).jsonl")
    try shortCodexRollout().write(to: url, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: url) }

    let tail = try #require(AgentTranscriptFiles.read(url, limit: 1024 * 1024, tail: true))
    let entries = String(decoding: tail, as: UTF8.self).split(separator: "\n")
        .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    #expect(entries.count == 6)
    let signals = CodexTranscriptStatus.signals(in: entries)
    #expect(signals.completed)
    #expect(!signals.aborted)
    let context = try #require(CodexTranscriptContext.latest(in: tail))
    #expect(context.used == 15537)
    #expect(context.window == 258400)
}

@Test("a rollout larger than the tail window reads only its last bytes")
func longRolloutTailReadsTheEnd() throws {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("uat03-long-\(UUID().uuidString).jsonl")
    try (String(repeating: "x", count: 100) + "END").write(to: url, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: url) }
    let tail = try #require(AgentTranscriptFiles.read(url, limit: 3, tail: true))
    #expect(String(decoding: tail, as: UTF8.self) == "END")
}

@Test("Codex runs NotchFlow started are recognised by their originator")
func notchFlowCodexRunsAreRecognised() {
    #expect(AgentSessionOrigin.isNotchFlowCodex(originator: "NotchFlow"))
    #expect(!AgentSessionOrigin.isNotchFlowCodex(originator: "codex-tui"))
    #expect(!AgentSessionOrigin.isNotchFlowCodex(originator: "Codex Desktop"))
    #expect(!AgentSessionOrigin.isNotchFlowCodex(originator: nil))
}
