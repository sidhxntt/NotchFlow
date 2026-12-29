import Foundation

/// What one scan of a CLI transcript concluded about a session: the activity it
/// was last seen doing, and whether that turn has since settled.
///
/// The two halves stay separate because they answer different questions and are
/// discovered by different evidence. `activity` is "plan mode or ordinary work",
/// read from mode transitions; `terminal` is "did this turn end, and how", read
/// from the tail of the log. `AgentSessionStatus.resolved(terminal:)` folds them
/// into the single status the Agent tab and the folded notch present.
public struct AgentTranscriptReading: Equatable, Sendable {
    public let activity: AgentSessionStatus
    public let terminal: AgentSessionTerminal?

    public init(activity: AgentSessionStatus, terminal: AgentSessionTerminal?) {
        self.activity = activity
        self.terminal = terminal
    }

    public var status: AgentSessionStatus { activity.resolved(terminal: terminal) }

    /// Reapply the clock to facts parsed from an unchanged transcript. An
    /// unfinished turn can age into an interruption without the JSONL bytes
    /// changing, so a file cache must never cache `status` alone.
    public func resolved(inactiveFor idle: TimeInterval) -> AgentSessionStatus {
        activity.resolved(terminal: terminal ?? AgentSessionTerminal.inferred(
            completed: false, aborted: false, inactiveFor: idle
        ))
    }
}

/// Reads session status out of a Claude Code JSONL transcript.
///
/// Split out of the scanner and kept free of Foundation file APIs so every rule
/// below is exercised by unit tests against real recorded transcript shapes —
/// the previous inline version silently matched nothing and left every Claude
/// session reading "Working" forever.
public enum ClaudeTranscriptStatus {

    /// Only these entry kinds say anything about whether a turn is still under
    /// way. A Claude transcript interleaves a lot of bookkeeping — `attachment`,
    /// `ai-title`, `last-prompt`, `mode`, `permission-mode`,
    /// `file-history-snapshot`, `queue-operation` — and those records keep being
    /// appended *after* a turn has finished. Judging the turn by the literal
    /// last line therefore never sees the completion marker.
    private enum TurnSignal: Equatable {
        /// An assistant message that ended with a tool call: the tool result is
        /// still outstanding, so the turn is mid-flight.
        case assistantAwaitingTool
        /// An assistant message with no pending tool call — the model's answer.
        case assistantAnswer
        /// A prompt or a tool result. Either way the model owes a reply.
        case userTurn
        /// The user pressed escape. Recorded as a user message with this exact
        /// text, so it is only meaningful while it is the newest signal.
        case userInterrupted
        /// `system` / `turn_duration` or `stop_hook_summary`.
        case turnEnded
    }

    private static let interruptionMarker = "[Request interrupted by user]"

    /// Wrappers the CLI puts around its own chrome, which it records as `user`
    /// entries even though the user never said them and the model is never asked
    /// to reply.
    ///
    /// This matters because running a purely local slash command — `/model`,
    /// `/clear` — appends `<command-name>` and `<local-command-stdout>` records
    /// and touches the file. Read as prompts, they left an idle session claiming
    /// to be Working: the model appeared to owe an answer to something that was
    /// never a question.
    private static let localCommandWrappers = [
        "<local-command-stdout>", "<local-command-stderr>", "<local-command-caveat>",
        "<command-name>", "<command-message>", "<command-args>"
    ]

    public static func reading(in data: Data, inactiveFor idle: TimeInterval = 0) -> AgentTranscriptReading {
        reading(in: entries(in: data), inactiveFor: idle)
    }

    public static func reading(in entries: [[String: Any]],
                               inactiveFor idle: TimeInterval = 0) -> AgentTranscriptReading {
        AgentTranscriptReading(activity: activity(in: entries),
                               terminal: terminal(in: entries, inactiveFor: idle))
    }

    /// The session id, taken from the newest entry that carries one. Not every
    /// record does — `file-history-snapshot` in particular has none, and it is
    /// frequently the very last line — so reading only the last entry drops the
    /// whole session from the roster.
    public static func sessionID(in entries: [[String: Any]]) -> String? {
        entries.reversed().lazy.compactMap { nonEmpty($0["sessionId"]) ?? nonEmpty($0["session_id"]) }.first
    }

    /// The model actually serving the session. `<synthetic>` is Claude Code's
    /// placeholder on locally generated messages and is not a model the user
    /// would recognise, so it never becomes the label.
    public static func modelName(in entries: [[String: Any]]) -> String? {
        entries.reversed().lazy.compactMap { item -> String? in
            let name = nonEmpty(item["model"])
                ?? (item["message"] as? [String: Any]).flatMap { nonEmpty($0["model"]) }
            guard let name, !name.hasPrefix("<") else { return nil }
            return name
        }.first
    }

    /// The session's current permission mode, from the newest
    /// `{"type":"permission-mode","permissionMode":…}` record. Claude Code
    /// writes one at the start of every turn and on every Shift+Tab change, so
    /// the newest one is the mode the session is in now.
    public static func permissionMode(in entries: [[String: Any]]) -> String? {
        for item in entries.reversed() where item["type"] as? String == "permission-mode" {
            if let mode = nonEmpty(item["permissionMode"]) ?? nonEmpty(item["permission_mode"]) {
                return mode
            }
        }
        return nil
    }

    /// The plan the session is presenting, from the newest `ExitPlanMode` call.
    ///
    /// The marker hook cannot supply this — it reads `command`/`file_path`/
    /// `description` off the tool input, and `ExitPlanMode` has none of those —
    /// so the transcript is the only source. It also means the plan shows for
    /// externally started sessions, which no hook covers.
    ///
    /// Codex has no equivalent: its plan mode leaves only a `collaboration_mode`
    /// flag, and `thread_goal_updated.objective` is the user's own prompt rather
    /// than anything the agent proposed.
    public static func planSummary(in entries: [[String: Any]]) -> String? {
        for item in entries.reversed() {
            guard item["type"] as? String == "assistant",
                  let message = item["message"] as? [String: Any],
                  let content = message["content"] as? [[String: Any]] else { continue }
            for block in content.reversed()
            where block["type"] as? String == "tool_use" && block["name"] as? String == "ExitPlanMode" {
                guard let input = block["input"] as? [String: Any],
                      let plan = input["plan"] as? String else { continue }
                return condense(plan)
            }
        }
        return nil
    }

    /// A plan is multi-line markdown and the card has two lines. Strip the
    /// syntax that carries no meaning once the structure is gone — headings,
    /// bullets, numbering — and flow the remaining prose into one sentence-like
    /// line, so the row shows the plan's substance rather than a lone "## Plan".
    static func condense(_ plan: String, limit: Int = 220) -> String? {
        let flowed = plan
            .split(separator: "\n")
            .map { line -> String in
                var text = line.trimmingCharacters(in: .whitespaces)
                while let first = text.first, "#>-*•".contains(first) {
                    text = String(text.dropFirst()).trimmingCharacters(in: .whitespaces)
                }
                // A leading "1." / "2)" is list syntax in exactly the same way.
                if let dot = text.firstIndex(where: { $0 == "." || $0 == ")" }),
                   text[text.startIndex..<dot].allSatisfy(\.isNumber),
                   dot > text.startIndex {
                    text = String(text[text.index(after: dot)...]).trimmingCharacters(in: .whitespaces)
                }
                return text
            }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")

        guard !flowed.isEmpty else { return nil }
        guard flowed.count > limit else { return flowed }
        return String(flowed.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// Plan mode, from the transitions Claude Code actually records.
    ///
    /// Claude has no `enter_plan_mode` tool: entering plan mode is a
    /// `{"type":"permission-mode","permissionMode":"plan"}` record, and leaving
    /// it is the next `permission-mode` record naming a different mode. The
    /// `ExitPlanMode` **tool call** (PascalCase — there is no `exit_plan_mode`)
    /// is the other way a plan finishes, when the user accepts the plan.
    private static func activity(in entries: [[String: Any]]) -> AgentSessionStatus {
        var planning = false
        var state: AgentSessionStatus = .working

        for item in entries {
            switch item["type"] as? String {
            case "permission-mode":
                let mode = nonEmpty(item["permissionMode"]) ?? nonEmpty(item["permission_mode"])
                if mode == "plan" {
                    planning = true
                    state = .planning
                } else if planning {
                    // Plan mode switched off: a finished plan, which keeps its
                    // own completed presentation (a yellow check) rather than
                    // collapsing into an ordinary green completion.
                    planning = false
                    state = .planReady
                }
            case "assistant":
                guard toolNames(in: item).contains("ExitPlanMode") else { continue }
                planning = false
                state = .planReady
            default:
                continue
            }
        }
        return state
    }

    /// Whether the newest turn has settled. Read from the last entry that says
    /// anything about the turn, ignoring the bookkeeping records appended after
    /// it.
    private static func terminal(in entries: [[String: Any]],
                                 inactiveFor idle: TimeInterval) -> AgentSessionTerminal? {
        guard let signal = entries.reversed().lazy.compactMap(turnSignal).first else { return nil }
        return AgentSessionTerminal.inferred(
            completed: signal == .turnEnded || signal == .assistantAnswer,
            aborted: signal == .userInterrupted,
            inactiveFor: idle)
    }

    private static func turnSignal(_ item: [String: Any]) -> TurnSignal? {
        switch item["type"] as? String {
        case "assistant":
            return toolNames(in: item).isEmpty ? .assistantAnswer : .assistantAwaitingTool
        case "user":
            // Injected context and the CLI's own chrome say nothing about whether
            // a turn is under way, so they are not signals at all — skipping them
            // lets the real signal underneath decide.
            if item["isMeta"] as? Bool == true { return nil }
            if isLocalCommandChrome(item) { return nil }
            return containsInterruption(item) ? .userInterrupted : .userTurn
        case "system":
            let subtype = item["subtype"] as? String
            return ["turn_duration", "stop_hook_summary"].contains(subtype ?? "") ? .turnEnded : nil
        default:
            return nil
        }
    }

    private static func isLocalCommandChrome(_ item: [String: Any]) -> Bool {
        guard let message = item["message"] as? [String: Any],
              let text = message["content"] as? String else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return localCommandWrappers.contains { trimmed.hasPrefix($0) }
    }

    private static func toolNames(in item: [String: Any]) -> [String] {
        guard let message = item["message"] as? [String: Any],
              let content = message["content"] as? [[String: Any]] else { return [] }
        return content.compactMap { block in
            block["type"] as? String == "tool_use" ? block["name"] as? String : nil
        }
    }

    private static func containsInterruption(_ item: [String: Any]) -> Bool {
        guard let message = item["message"] as? [String: Any] else { return false }
        if let text = message["content"] as? String { return text.contains(interruptionMarker) }
        guard let content = message["content"] as? [[String: Any]] else { return false }
        return content.contains { block in
            (block["text"] as? String)?.contains(interruptionMarker) == true
        }
    }

    public static func entries(in data: Data) -> [[String: Any]] {
        String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let value = value as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

}

/// Whether one Claude child agent (`<root>/subagents/agent-<id>.jsonl`) is
/// still doing work its root session delegated.
///
/// Claude Code writes `agent-<id>.meta.json` beside each child and adds
/// `"finished": true` to it once the agent is done. That is a better witness
/// than the child's transcript: a background agent waiting on a long command,
/// or on a background job of its own, goes quiet for many minutes, and the
/// transcript stall rule would call it closed while it is still running.
public enum ClaudeSubagentActivity {

    /// How long an unfinished child may stay silent and still count. A CLI
    /// killed mid-run never writes `finished`, so its children must not hold
    /// the root session open past this.
    public static let quietBackgroundLimit: TimeInterval = 60 * 60

    public static func isWorking(meta: [String: Any]?, reading: AgentTranscriptReading,
                                 inactiveFor idle: TimeInterval, workflowRunEnded: Bool = false) -> Bool {
        // A Workflow's agents never get `finished`; their run's own record is
        // what ends them (`workflowRunHoldsOpen`). A live run is counted from
        // its journal (`ClaudeWorkflowJournal`); this is the answer for a run
        // that has none, where the transcript decides.
        if isWorkflowAgent(meta) {
            return !workflowRunEnded && !reading.resolved(inactiveFor: idle).isSettled
        }
        if meta?["finished"] as? Bool == true { return false }
        // The user pressed escape inside the child: it is not coming back.
        if reading.terminal == .interrupted { return false }
        if !reading.resolved(inactiveFor: idle).isSettled { return true }
        // The transcript reads settled (answered, or quiet past the stall
        // bound), but the meta says the agent has not finished.
        return meta != nil && idle < quietBackgroundLimit
    }

    /// The meta file Claude Code keeps beside a child transcript.
    public static func metaURL(forTranscript url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("meta.json")
    }

    /// The id in an agent's transcript name (`agent-<id>.jsonl`). Nil for the
    /// other file that shares the folder, a Workflow run's `journal.jsonl`,
    /// which would otherwise be counted as one more working agent each time an
    /// agent starts or ends.
    public static func agentID(forTranscript url: URL) -> String? {
        let name = url.deletingPathExtension().lastPathComponent
        return name.hasPrefix("agent-") ? String(name.dropFirst("agent-".count)) : nil
    }

    public static func isWorkflowAgent(_ meta: [String: Any]?) -> Bool {
        meta?["inWorkflowRun"] as? Bool == true
    }

    /// A Workflow run in progress keeps its root session Working even while
    /// none of its agents is writing (between phases, or every agent inside one
    /// long command). Claude Code writes the run's record,
    /// `<root>/workflows/wf_<id>.json`, only when the run ends — completed,
    /// failed or killed — and its agents' transcripts live in
    /// `<root>/subagents/workflows/wf_<id>/`. A run whose record never came
    /// (the CLI was killed) stops counting after `quietBackgroundLimit`.
    public static func workflowRunHoldsOpen(recordExists: Bool, newestAgentWriteAge: TimeInterval?) -> Bool {
        guard !recordExists, let age = newestAgentWriteAge else { return false }
        return age < quietBackgroundLimit
    }

    /// The run a workflow agent's transcript belongs to: the `wf_<id>` folder
    /// it sits in under `subagents/workflows/`.
    public static func workflowRunID(forTranscript url: URL) -> String? {
        let run = url.deletingLastPathComponent()
        guard run.deletingLastPathComponent().lastPathComponent == "workflows",
              run.lastPathComponent.hasPrefix("wf_") else { return nil }
        return run.lastPathComponent
    }
}

/// A Claude Workflow run's own log, `subagents/workflows/wf_<id>/journal.jsonl`:
/// one `started` record per agent (with its phase), then a `result` or `failed`
/// record when that agent ends.
public struct ClaudeWorkflowJournal: Equatable, Sendable {
    private var started: [(id: String, phase: String?)] = []
    private var ended = Set<String>()

    public init() {}

    public init(data: Data) {
        var seen = Set<String>()
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            guard let item = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let id = item["agentId"] as? String else { continue }
            switch item["type"] as? String {
            case "started":
                if seen.insert(id).inserted { started.append((id, item["phase"] as? String)) }
            case "result", "failed":
                ended.insert(id)
            default: break
            }
        }
    }

    public struct Phase: Equatable, Sendable {
        public let title: String?
        public let running: Int
        public let ended: Int
        public var started: Int { running + ended }
    }

    /// Agents started and not yet ended, across the whole run.
    public var runningCount: Int { started.count { !ended.contains($0.id) } }

    /// The phases with an agent running, in the order they began. A script can
    /// overlap phases, so there may be several. Between phases, when nothing is
    /// running, the last one to start an agent.
    public var activePhases: [Phase] {
        var order: [String?] = []
        var counts: [String?: (running: Int, ended: Int)] = [:]
        for agent in started {
            if counts[agent.phase] == nil { order.append(agent.phase); counts[agent.phase] = (0, 0) }
            if ended.contains(agent.id) { counts[agent.phase]!.ended += 1 } else { counts[agent.phase]!.running += 1 }
        }
        let phases = order.map { Phase(title: $0, running: counts[$0]!.running, ended: counts[$0]!.ended) }
        let active = phases.filter { $0.running > 0 }
        if !active.isEmpty { return active }
        guard let last = started.last?.phase else { return Array(phases.suffix(1)) }
        return phases.filter { $0.title == last }
    }

    public static func == (a: Self, b: Self) -> Bool {
        a.ended == b.ended && a.started.elementsEqual(b.started) { $0.id == $1.id && $0.phase == $1.phase }
    }
}

/// One Workflow run in progress, as the session's row describes it.
public struct ClaudeWorkflowRun: Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    /// One line per active phase, counting that phase's agents only:
    /// "Step 2/3 Build · 4 running · 6/10 done".
    public let phaseLines: [String]
    /// This run's share of the session's sub-agent badge. The phase lines count
    /// the same agents, so the two always agree.
    public let runningAgents: Int

    public init(id: String, name: String?, plannedPhases: [String] = [], journal: ClaudeWorkflowJournal) {
        self.id = id
        self.name = name ?? "Workflow"
        runningAgents = journal.runningCount
        phaseLines = journal.activePhases.map { phase in
            var parts: [String] = []
            if let title = phase.title, !title.isEmpty {
                // A script may start a phase its plan does not list.
                parts.append(plannedPhases.firstIndex(of: title)
                    .map { "Step \($0 + 1)/\(plannedPhases.count) \(title)" } ?? title)
            }
            if phase.running > 0 { parts.append("\(phase.running) running") }
            parts.append("\(phase.ended)/\(phase.started) done")
            return parts.joined(separator: " · ")
        }
    }

    public var summary: String { ([name] + phaseLines).joined(separator: ", ") }

    /// The phase titles a script's `meta` declares, in order. `meta` must be a
    /// plain literal, so its `phases` array can be read without running it.
    public static func plannedPhases(inScript script: String) -> [String] {
        guard let start = script.range(of: #"\bphases\s*:\s*\["#, options: .regularExpression) else { return [] }
        var titles: [String] = []
        var quote: Character?
        var escaped = false
        var text = ""
        var key = ""
        var depth = 1
        for character in script[start.upperBound...] {
            if let open = quote {
                if escaped { text.append(character); escaped = false }
                else if character == "\\" { escaped = true }
                else if character == open {
                    quote = nil
                    if key.hasSuffix("title:") { titles.append(text) }
                    key = ""
                } else { text.append(character) }
                continue
            }
            switch character {
            case "'", "\"", "`": quote = character; text = ""
            case "[": depth += 1
            case "]":
                depth -= 1
                if depth == 0 { return titles }
            case _ where character.isWhitespace: break
            default: key.append(character)
            }
        }
        return []
    }

    /// Claude Code saves a run's script as `workflows/scripts/<name>-wf_<id>.js`.
    public static func name(runID: String, scriptFiles: [String]) -> String? {
        let suffix = "-\(runID).js"
        return scriptFiles.first { $0.hasSuffix(suffix) && $0.count > suffix.count }
            .map { String($0.dropLast(suffix.count)) }
    }
}

/// Reads turn-terminal events out of a Codex rollout transcript.
///
/// Codex nests both events one level down, inside an `event_msg` envelope:
/// `{"type":"event_msg","payload":{"type":"turn_aborted", …}}`. Matching them on
/// the envelope's own `type` — as the scanner previously did for `turn_aborted`
/// — never fires, so a cancelled Codex turn could not reach the Closed state.
/// Who a Codex rollout belongs to: its own id, and its parent when it is a
/// spawned sub-agent rather than a session the user started.
public struct CodexSessionIdentity: Equatable, Sendable {
    public let id: String
    public let parentID: String?
    public let isSubagent: Bool
    /// An auto-review (guardian) thread Codex spawns to judge one approval:
    /// a child for grouping approvals, but not work the user delegated, so it
    /// does not count toward the session's sub-agent badge.
    public let isApprovalReviewer: Bool

    public init(id: String, parentID: String?, isSubagent: Bool, isApprovalReviewer: Bool = false) {
        self.id = id
        self.parentID = parentID
        self.isSubagent = isSubagent
        self.isApprovalReviewer = isApprovalReviewer
    }
}

public enum CodexTranscriptStatus {

    /// Who reviews this session's approval requests, from the newest
    /// `turn_context` record (`user`, `auto_review` or `guardian_subagent`).
    /// Codex writes one per turn, so a mid-session `/approvals` change shows up
    /// on the next turn.
    public static func approvalsReviewer(in entries: [[String: Any]]) -> String? {
        for item in entries.reversed() where item["type"] as? String == "turn_context" {
            if let payload = item["payload"] as? [String: Any],
               let reviewer = nonEmpty(payload["approvals_reviewer"]) {
                return reviewer
            }
        }
        return nil
    }

    /// The newest goal update is authoritative. Codex writes a full goal object
    /// each time its lifecycle changes, so there is no need to infer completion
    /// from an unrelated turn terminal event.
    public static func goal(in entries: [[String: Any]]) -> AgentGoal? {
        for item in entries.reversed() {
            guard item["type"] as? String == "event_msg",
                  let payload = item["payload"] as? [String: Any],
                  payload["type"] as? String == "thread_goal_updated",
                  let value = payload["goal"] as? [String: Any],
                  let rawStatus = nonEmpty(value["status"]),
                  let status = AgentGoalStatus(runtimeValue: rawStatus)
            else { continue }
            return AgentGoal(status: status, objective: nonEmpty(value["objective"]))
        }
        return nil
    }

    /// Reads a rollout's identity out of its `session_meta` payload.
    ///
    /// Two traps here, both of which the scanner previously fell into and both
    /// of which fail silently rather than loudly.
    ///
    /// **`source` is not a flag.** On a sub-agent rollout it is a nested object,
    /// `{"subagent": {"thread_spawn": {"parent_thread_id": …, "depth": 1, …}}}`,
    /// and on a user-started one it is the bare string `"cli"`, `"vscode"` or
    /// `"exec"`. Reading it as `Bool` therefore matched nothing at all — 0 of 192
    /// real rollouts — which left the session hierarchy permanently empty: no
    /// sub-agent badge ever appeared, and a child's approval never joined its
    /// parent's row. `thread_source` is the direct answer where present.
    ///
    /// **`session_id` is not the rollout's own id.** On a sub-agent it holds the
    /// *parent's* id, while `id` holds the child's. Preferring `session_id`
    /// therefore gave every concurrent sibling the same identifier, which
    /// collides in the roster's `ForEach`. `id` is the session's own in both
    /// shapes, so it is the one to trust.
    public static func identity(in meta: [String: Any]) -> CodexSessionIdentity? {
        guard let id = nonEmpty(meta["id"]) ?? nonEmpty(meta["session_id"]) else { return nil }

        let spawn = (meta["source"] as? [String: Any])?["subagent"] as? [String: Any]
        let isSubagent = nonEmpty(meta["thread_source"]) == "subagent" || spawn != nil

        // The top-level link is present on every real child, but the same value
        // is repeated inside the spawn record; read both so a rollout that
        // carries only the nested form still joins its parent.
        let parentID = nonEmpty(meta["parent_thread_id"])
            ?? (spawn?["thread_spawn"] as? [String: Any]).flatMap { nonEmpty($0["parent_thread_id"]) }
            ?? (isSubagent ? nonEmpty(meta["session_id"]).flatMap { $0 == id ? nil : $0 } : nil)

        // Auto-review writes `source: {"subagent": {"other": "guardian"}}` and
        // `thread_source: "guardian_review"`.
        let isReviewer = nonEmpty(meta["thread_source"]) == "guardian_review"
            || nonEmpty(spawn?["other"]) == "guardian"

        return CodexSessionIdentity(id: id, parentID: parentID, isSubagent: isSubagent,
                                    isApprovalReviewer: isReviewer)
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let value = value as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Only the newest turn counts. A rollout keeps every previous turn's
    /// `task_complete`, so scanning the whole tail would report a freshly
    /// started turn as already finished.
    public static func activeTurn(in entries: [[String: Any]]) -> [[String: Any]] {
        guard let start = entries.lastIndex(where: { $0["type"] as? String == "turn_context" })
        else { return entries }
        return Array(entries[start...])
    }

    /// The two turn-terminal facts a rollout records, separated from the clock.
    ///
    /// Kept apart because they are cacheable and the clock is not: these come
    /// from the file's bytes and only change when it is rewritten, whereas
    /// whether a turn has *stalled* depends on how long ago that was. A scanner
    /// that re-reads a large rollout every half second only to re-derive the
    /// same two booleans is doing all of the work and none of the thinking.
    ///
    /// A `task_complete` carrying an `error` (`usage_limit_exceeded`, say) is a
    /// turn that failed, not one that finished: it reads Closed, never a green
    /// Done.
    public static func signals(in entries: [[String: Any]]) -> (completed: Bool, aborted: Bool) {
        let turn = activeTurn(in: entries)
        let completions = turn.filter { event($0, is: "task_complete") }
        let failed = completions.contains { failedCompletion($0) }
        return (completed: completions.contains { !failedCompletion($0) },
                aborted: failed || turn.contains { event($0, is: "turn_aborted") })
    }

    private static func failedCompletion(_ item: [String: Any]) -> Bool {
        guard let payload = item["payload"] as? [String: Any], let error = payload["error"] else { return false }
        return !(error is NSNull)
    }

    /// The session is waiting on the user's answer: the newest turn called
    /// `request_user_input` and no `function_call_output` with that `call_id`
    /// has come back. Codex persists neither the request event nor a hook for
    /// it, so this is the only witness.
    public static func awaitsAnswer(in entries: [[String: Any]]) -> Bool {
        var pending = Set<String>()
        for item in activeTurn(in: entries) where item["type"] as? String == "response_item" {
            guard let payload = item["payload"] as? [String: Any],
                  let callID = nonEmpty(payload["call_id"]) else { continue }
            switch payload["type"] as? String {
            case "function_call" where payload["name"] as? String == "request_user_input":
                pending.insert(callID)
            case "function_call_output":
                pending.remove(callID)
            default:
                continue
            }
        }
        return !pending.isEmpty
    }

    /// Whether the newest turn runs with no approvals at all
    /// (`approval_policy: never`, which `--yolo` and full-auto `exec` use).
    public static func neverAsks(in entries: [[String: Any]]) -> Bool {
        for item in entries.reversed() where item["type"] as? String == "turn_context" {
            guard let payload = item["payload"] as? [String: Any] else { continue }
            return payload["approval_policy"] as? String == "never"
        }
        return false
    }

    public static func terminal(in entries: [[String: Any]],
                                inactiveFor idle: TimeInterval = 0) -> AgentSessionTerminal? {
        let found = signals(in: entries)
        return AgentSessionTerminal.inferred(completed: found.completed,
                                             aborted: found.aborted,
                                             inactiveFor: idle)
    }

    /// Plan mode, from the newest two distinct `collaboration_mode` values.
    public static func activity(in entries: [[String: Any]]) -> AgentSessionStatus {
        let modes = entries.compactMap { item -> String? in
            guard item["type"] as? String == "turn_context",
                  let payload = item["payload"] as? [String: Any],
                  let collaboration = payload["collaboration_mode"] as? [String: Any] else { return nil }
            return collaboration["mode"] as? String
        }
        if awaitsAnswer(in: entries) { return .question }
        if modes.last == "plan" { return .planning }
        if modes.last != nil, modes.dropLast().last == "plan" { return .planReady }
        return .working
    }

    public static func reading(in entries: [[String: Any]],
                               inactiveFor idle: TimeInterval = 0) -> AgentTranscriptReading {
        AgentTranscriptReading(activity: activity(in: entries),
                               terminal: terminal(in: entries, inactiveFor: idle))
    }

    private static func event(_ item: [String: Any], is kind: String) -> Bool {
        guard item["type"] as? String == "event_msg",
              let payload = item["payload"] as? [String: Any] else { return false }
        return payload["type"] as? String == kind
    }
}
