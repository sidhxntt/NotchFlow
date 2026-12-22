import Foundation

/// One Claude Code `PreToolUse` hook payload, decoded into exactly the fields the
/// notch card needs to ask an honest question.
///
/// Claude Code has no long-lived approval channel like Codex's app-server. Its
/// permission extension point is a **hook**: for every matched tool call the CLI
/// spawns a short-lived command, hands it this JSON on stdin, and takes the
/// command's stdout as the decision. `ClaudeHookBridge` runs the socket that the
/// hook process talks to; everything in this file is the pure part — JSON in,
/// approval model out — so it can be tested without a socket.
///
/// Shape verified against Claude Code 2.1.226:
/// ```json
/// { "session_id": "…", "transcript_path": "…", "cwd": "/private/tmp/x",
///   "prompt_id": "…", "permission_mode": "acceptEdits",
///   "hook_event_name": "PreToolUse", "tool_name": "Bash",
///   "tool_input": { "command": "echo hi", "description": "Echo" },
///   "tool_use_id": "toolu_01…" }
/// ```
/// Which hook asked. `PreToolUse` fires for every matched tool call of a
/// NotchFlow-launched run (the app-owned `--settings` file). `PermissionRequest`
/// fires only when Claude Code is about to show its own permission dialog — in
/// any session, including one started in Terminal — and covers every tool,
/// MCP tools included. The two take different answers (`ClaudeHookResponse`).
public enum ClaudeHookEvent: String, Sendable {
    case preToolUse = "PreToolUse"
    case permissionRequest = "PermissionRequest"
}

public struct ClaudeHookRequest: Equatable, Sendable {
    public let event: ClaudeHookEvent
    /// The per-session queue key — Claude's `session_id`, the analog of a Codex
    /// `threadId`.
    public let sessionID: String
    /// Identifies this one tool call; the id the decision is routed back on.
    public let toolUseID: String
    public let toolName: String
    /// Claude places sub-agent transcripts below the owning root session's
    /// directory. Retaining this path lets a child permission join that root's
    /// one safe FIFO approval row instead of appearing as a separate agent.
    public let transcriptPath: String?
    public let cwd: String?
    /// `tool_input.command` — Bash only.
    public let command: String?
    /// `tool_input.description` — Bash's own one-line summary, when present.
    public let commandDescription: String?
    /// `tool_input.file_path` / `notebook_path` — the edit/write tools.
    public let filePath: String?
    /// `tool_input.url` — WebFetch.
    public let url: String?
    /// `tool_input.query` — WebSearch.
    public let query: String?
    /// Set by NotchFlow's own hook script for a run the app launched in auto
    /// mode. Such a request has no terminal prompt to fall back to.
    public let launchedByNotchFlow: Bool
    /// The session's `permission_mode` when the hook fired (`default`,
    /// `acceptEdits`, `plan`, `auto`, `dontAsk`, `bypassPermissions`).
    public let permissionMode: String?

    /// A `PreToolUse` from a session that decides its own approvals (auto
    /// mode, or a mode that never asks), with "Respect auto mode" on. NotchFlow
    /// answers it with nothing, so Claude carries on with its own decision.
    /// NotchFlow-launched runs never match: their gate runs in `acceptEdits`.
    public func defersToClaude(respectsAutoMode: Bool) -> Bool {
        respectsAutoMode && event == .preToolUse && !launchedByNotchFlow
            && AgentAutoModePolicy.claudeDecidesItself(permissionMode)
    }

    public init(event: ClaudeHookEvent = .preToolUse,
                sessionID: String, toolUseID: String, toolName: String,
                transcriptPath: String? = nil,
                cwd: String? = nil, command: String? = nil,
                commandDescription: String? = nil, filePath: String? = nil,
                url: String? = nil, query: String? = nil,
                launchedByNotchFlow: Bool = false, permissionMode: String? = nil) {
        self.event = event
        self.launchedByNotchFlow = launchedByNotchFlow
        self.permissionMode = permissionMode
        self.sessionID = sessionID
        self.toolUseID = toolUseID
        self.toolName = toolName
        self.transcriptPath = transcriptPath
        self.cwd = cwd
        self.command = command
        self.commandDescription = commandDescription
        self.filePath = filePath
        self.url = url
        self.query = query
    }

    /// Decode one hook payload. Returns nil for anything that isn't a usable
    /// `PreToolUse` request — a payload with no session or no tool_use_id cannot
    /// be queued OR answered, so there is nothing honest to show for it.
    public static func decode(_ data: Data) -> ClaudeHookRequest? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return decode(object)
    }

    public static func decode(_ object: [String: Any]) -> ClaudeHookRequest? {
        // Only PreToolUse and PermissionRequest ask a question. Any other event
        // reaching the socket is a misconfiguration, and answering it with a
        // permission decision would be nonsense. No event name is the original
        // app-owned PreToolUse hook.
        let event: ClaudeHookEvent
        if let name = nonEmpty(object["hook_event_name"]) {
            guard let known = ClaudeHookEvent(rawValue: name) else { return nil }
            event = known
        } else {
            event = .preToolUse
        }
        guard let sessionID = nonEmpty(object["session_id"])
                ?? nonEmpty(object["sessionId"])
                ?? nonEmpty(object["thread_id"])
                ?? nonEmpty(object["threadId"]),
              let toolName = nonEmpty(object["tool_name"])
        else { return nil }
        // A PreToolUse decision is routed back on the tool call's id, so one
        // without it cannot be answered. A PermissionRequest is answered on its
        // own connection and does not always carry the id: give it a unique one
        // so the queue (which dedupes on id) keeps every prompt.
        let toolUseID: String
        if let id = nonEmpty(object["tool_use_id"]) ?? nonEmpty(object["toolUseId"]) {
            toolUseID = id
        } else if event == .permissionRequest {
            toolUseID = "permission-\(UUID().uuidString)"
        } else {
            return nil
        }

        let input = object["tool_input"] as? [String: Any] ?? [:]
        return ClaudeHookRequest(
            event: event,
            sessionID: sessionID,
            toolUseID: toolUseID,
            toolName: toolName,
            transcriptPath: nonEmpty(object["transcript_path"]),
            cwd: nonEmpty(object["cwd"]),
            command: nonEmpty(input["command"]),
            commandDescription: nonEmpty(input["description"]),
            filePath: nonEmpty(input["file_path"]) ?? nonEmpty(input["notebook_path"]),
            url: nonEmpty(input["url"]),
            query: nonEmpty(input["query"]),
            launchedByNotchFlow: object["notchflow_launched"] as? Bool == true,
            permissionMode: nonEmpty(object["permission_mode"])
        )
    }

    /// A child transcript is stored at `<root-id>/subagents/<child>.jsonl`.
    /// A root transcript (or an unfamiliar future path) stays independent —
    /// merging uncertain sessions would be less safe than showing an extra row.
    public var rootSessionID: String {
        guard let transcriptPath, !transcriptPath.isEmpty else { return sessionID }
        let transcript = URL(fileURLWithPath: transcriptPath)
        let subagentsDirectory = transcript.deletingLastPathComponent()
        guard subagentsDirectory.lastPathComponent == "subagents" else { return sessionID }
        let rootID = subagentsDirectory.deletingLastPathComponent().lastPathComponent
        return rootID.isEmpty ? sessionID : rootID
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The card's headline. For Bash this is the command **verbatim** (whitespace
    /// collapsed so a heredoc doesn't blow the one-line row out) — the user is
    /// being asked to authorize that exact string, so a paraphrase would be a
    /// lie. For the file tools it is the verb plus the file's own name; the full
    /// path rides `detail` underneath.
    public var title: String {
        if let command, !command.isEmpty { return Self.collapseWhitespace(command) }
        if let filePath {
            let name = (filePath as NSString).lastPathComponent
            switch toolName {
            case "Write":        return "Write \(name)"
            case "Edit":         return "Edit \(name)"
            case "NotebookEdit": return "Edit notebook \(name)"
            default:             return "\(toolName) \(name)"
            }
        }
        if let url, !url.isEmpty { return "Fetch \(url)" }
        if let query, !query.isEmpty { return "Search \(query)" }
        // MCP tools arrive as `mcp__<server>__<tool>`; say which server is
        // asking and for what, e.g. "computer-use: left click".
        if toolName.hasPrefix("mcp__") {
            let parts = toolName.dropFirst(5).components(separatedBy: "__")
            if parts.count >= 2, !parts[0].isEmpty {
                let tool = parts.dropFirst().joined(separator: "__").replacingOccurrences(of: "_", with: " ")
                return "\(parts[0]): \(tool)"
            }
        }
        return "Run \(toolName)"
    }

    /// The orange sub-line: the model's own description of a command, or the full
    /// path an edit targets, falling back to where the session is working.
    public var detail: String? {
        if command != nil { return commandDescription ?? cwd }
        if let filePath { return filePath }
        if url != nil { return cwd }
        if query != nil { return cwd }
        return commandDescription ?? cwd
    }

    /// The queue entry for this request. `id` defaults to the `tool_use_id`, which
    /// is unique per tool call; `idOverride` exists only for the pathological case
    /// where one is somehow already pending (see `ClaudeHookBridge`), because the
    /// queue dedupes on id and a silently-dropped request would hang its hook.
    public func approval(idOverride: String? = nil) -> AgentApproval {
        AgentApproval(id: idOverride ?? toolUseID,
                      threadID: sessionID,
                      itemID: toolUseID,
                      title: title,
                      detail: detail,
                      workingDirectory: cwd,
                      source: .claude,
                      sessionGroupID: rootSessionID,
                      requestText: command ?? filePath ?? url ?? query)
    }

    private static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// The two answers a `PreToolUse` hook may give. Verified against Claude Code
/// 2.1.226: `deny` blocks the call ("Command blocked. Host denied: <reason>"),
/// `allow` runs it without any further prompt.
public enum ClaudeHookDecision: String, Sendable {
    case allow
    case deny
}

/// Builds the single line of stdout the hook process prints as its decision.
public enum ClaudeHookResponse {
    /// The exact contract Claude Code reads back:
    /// `{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":…,"permissionDecisionReason":…}}`
    /// The reason is surfaced to the model verbatim, so it says who decided.
    public static func line(_ decision: ClaudeHookDecision, reason: String) -> String {
        let payload: [String: Any] = [
            "hookSpecificOutput": [
                "hookEventName": "PreToolUse",
                "permissionDecision": decision.rawValue,
                "permissionDecisionReason": reason
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            // Unreachable for this fixed shape, but a hook that prints nothing
            // fails OPEN rather than wedging the run — the same posture as the
            // hook script's own error paths.
            return ""
        }
        return json
    }

    public static func line(for decision: ClaudeHookDecision) -> String {
        line(decision, reason: decision == .allow
             ? "Approved by the user in NotchFlow."
             : "Denied by the user in NotchFlow.")
    }

    /// The answer in the shape the asking hook expects. `PermissionRequest`
    /// answers the dialog Claude Code was about to show:
    /// `{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}`
    /// — a deny carries a message the model sees.
    public static func line(for decision: ClaudeHookDecision, event: ClaudeHookEvent) -> String {
        guard event == .permissionRequest else { return line(for: decision) }
        var verdict: [String: Any] = ["behavior": decision.rawValue]
        if decision == .deny { verdict["message"] = "Denied by the user in NotchFlow." }
        let payload: [String: Any] = [
            "hookSpecificOutput": [
                "hookEventName": "PermissionRequest",
                "decision": verdict
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return "" }
        return json
    }
}
