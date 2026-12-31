import Foundation

/// The protocol spoken by the already-installed `notchflow-codex-hook.py` hook for
/// interactive Terminal Codex sessions. Its response is intentionally a small
/// object, not JSON-RPC: the hook prints it directly to Codex's stdout.
public struct CodexTerminalHookRequest: Equatable, Sendable {
    public let approval: AgentApproval
    /// Who reviews this session's approvals, as the hook read it from the
    /// session's rollout (`user`, `auto_review`, `guardian_subagent`). Nil from
    /// a v1 hook or when it could not tell.
    public var reviewer: String? = nil

    /// Whether this request should go back to Codex unanswered so its own
    /// reviewer decides (see `AgentAutoModePolicy`).
    public func defersToCodexReviewer(respectsAutoMode: Bool) -> Bool {
        approval.source == .codex
            && AgentAutoModePolicy.defersToCodexReviewer(reviewer, respectsAutoMode: respectsAutoMode)
    }

    public static func decode(_ data: Data) -> CodexTerminalHookRequest? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let source = object["source"] as? String,
              ["codex", "claude"].contains(source),
              object["action"] as? String == "gate",
              let sessionID = nonEmpty(object["session_id"])
                ?? nonEmpty(object["thread_id"])
                ?? nonEmpty(object["threadId"])
        else { return nil }

        let detail = nonEmpty(object["detail"])
        let tool = nonEmpty(object["tool_name"]) ?? "tool"
        return CodexTerminalHookRequest(
            approval: AgentApproval(
                id: "terminal-codex:\(sessionID):\(UUID().uuidString)",
                threadID: sessionID,
                itemID: tool,
                title: detail ?? "Run \(tool)",
                detail: nonEmpty(object["reason"]) ?? nonEmpty(object["cwd"]),
                workingDirectory: nonEmpty(object["cwd"]),
                // NotchFlow's installed Claude hook speaks this same socket
                // protocol. Treating it as unknown made the listener close its
                // connection immediately, which fails the hook open before a
                // user could ever see a card.
                source: source == "claude" ? .claude : .codex,
                requestText: detail),
            reviewer: nonEmpty(object["reviewer"]))
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let value = value as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

public enum CodexTerminalHookDecision: Sendable { case approve, deny }

public enum CodexTerminalHookResponse {
    public static func line(for decision: CodexTerminalHookDecision) -> String {
        switch decision {
        case .approve:
            return "{\"behavior\":\"allow\"}"
        case .deny:
            return "{\"behavior\":\"deny\",\"message\":\"Denied by the user in NotchFlow.\"}"
        }
    }
}

/// Finds the part of a user-owned Claude configuration that the app can repair
/// without disturbing any other hooks. Only an explicitly quoted, stale
/// NotchFlow hook path is changed; unfamiliar command shapes remain visible for
/// manual review instead of being guessed at.
public enum HookConfigurationRepair {
    public static func staleClaudeCommands(in value: Any, expectedScriptPath: String) -> [String] {
        commandStrings(in: value).filter {
            $0.contains("NotchFlow") && $0.contains("claude-hook.py") && !$0.contains(expectedScriptPath)
        }
    }

    public static func repairingStaleClaudeCommands(in value: Any,
                                                     expectedScriptPath: String) -> (value: Any, replacements: Int) {
        switch value {
        case let dictionary as [String: Any]:
            var replacements = 0
            var repaired: [String: Any] = [:]
            for (key, child) in dictionary {
                if key == "command", let command = child as? String,
                   let updated = replacingQuotedClaudeHookPath(in: command,
                                                               expectedScriptPath: expectedScriptPath) {
                    repaired[key] = updated
                    replacements += 1
                } else {
                    let childResult = repairingStaleClaudeCommands(in: child,
                                                                    expectedScriptPath: expectedScriptPath)
                    repaired[key] = childResult.value
                    replacements += childResult.replacements
                }
            }
            return (repaired, replacements)
        case let array as [Any]:
            var replacements = 0
            let repaired = array.map { child -> Any in
                let childResult = repairingStaleClaudeCommands(in: child,
                                                                expectedScriptPath: expectedScriptPath)
                replacements += childResult.replacements
                return childResult.value
            }
            return (repaired, replacements)
        default:
            return (value, 0)
        }
    }

    private static func commandStrings(in value: Any) -> [String] {
        switch value {
        case let dictionary as [String: Any]:
            return dictionary.flatMap { key, child in
                if key == "command", let command = child as? String { return [command] }
                return commandStrings(in: child)
            }
        case let array as [Any]:
            return array.flatMap(commandStrings(in:))
        default:
            return []
        }
    }

    /// A user config may chain any shell syntax around a hook. Quoting is the
    /// unambiguous boundary macOS paths with spaces need; without it the app
    /// deliberately leaves the command alone and asks the user to review it.
    private static func replacingQuotedClaudeHookPath(in command: String,
                                                       expectedScriptPath: String) -> String? {
        guard command.contains("NotchFlow"), command.contains("claude-hook.py"),
              !command.contains(expectedScriptPath),
              let notchFlow = command.range(of: "NotchFlow"),
              let hook = command.range(of: "claude-hook.py", range: notchFlow.lowerBound..<command.endIndex),
              let quoteStart = command[..<notchFlow.lowerBound].lastIndex(where: { $0 == "'" || $0 == "\"" })
        else { return nil }

        let quote = command[quoteStart]
        let afterHook = hook.upperBound..<command.endIndex
        guard let quoteEnd = command.range(of: String(quote), range: afterHook)?.lowerBound else { return nil }

        var repaired = command
        repaired.replaceSubrange(quoteStart...quoteEnd, with: "\(quote)\(expectedScriptPath)\(quote)")
        return repaired
    }
}

/// Whether a permission request from a session started in a terminal should be
/// handed straight back to that terminal's own prompt instead of becoming a
/// card nobody is there to see.
///
/// The global hooks send every Terminal prompt to the notch first, and the
/// terminal shows its own prompt only after the hook gives up — up to five
/// minutes for Claude Code, thirty for Codex. That is right for someone at the
/// Mac and wrong for:
///  - a session run over SSH (or mosh): the person is at another machine and
///    is waiting at the terminal for a prompt that does not come;
///  - a locked screen, or a login session that is not the one on the console
///    (fast user switching): no one can see or click the card.
/// In those cases the request is not queued, and the hook falls back at once.
/// Sessions NotchFlow launched itself are not covered: they have no terminal
/// to fall back to, so their card waits for the user to come back.
public enum TerminalApprovalRouting {
    /// Process names that mean "this terminal belongs to a remote login".
    /// `sshd-session` is what newer OpenSSH forks per connection; `p_comm` is
    /// truncated to 16 bytes, which still fits every name here.
    public static func isRemoteLoginProcess(named name: String) -> Bool {
        name == "sshd" || name.hasPrefix("sshd-") || name == "mosh-server"
    }

    /// Walks from `pid` up through its parents. `lookup` returns a process's
    /// name and parent, or nil when it cannot be read; the walk stops there,
    /// at launchd (pid 1), on a loop, or after 64 steps.
    public static func hasRemoteLoginAncestor(pid: Int32,
                                              lookup: (Int32) -> (name: String, parent: Int32)?) -> Bool {
        var current = pid
        var visited = Set<Int32>()
        for _ in 0..<64 {
            guard current > 1, visited.insert(current).inserted,
                  let process = lookup(current) else { return false }
            if isRemoteLoginProcess(named: process.name) { return true }
            current = process.parent
        }
        return false
    }

    public static func handsBackToTerminal(screenLocked: Bool, onConsole: Bool, remote: Bool) -> Bool {
        screenLocked || !onConsole || remote
    }
}

/// Whether the user agreed to let NotchFlow add its hooks to the Claude Code
/// and Codex configuration files in their home folder (`~/.claude/settings.json`,
/// `~/.codex/hooks.json`). Nil means not asked yet: nothing is written to
/// either file until the answer is `.allowed`.
public enum TerminalHookConsent: String, Sendable {
    case allowed
    case declined

    private static let key = "terminalHooksConsent"

    public static func stored(in defaults: UserDefaults = .standard) -> TerminalHookConsent? {
        defaults.string(forKey: key).flatMap(TerminalHookConsent.init(rawValue:))
    }

    public static func store(_ value: TerminalHookConsent?, in defaults: UserDefaults = .standard) {
        if let value { defaults.set(value.rawValue, forKey: key) } else { defaults.removeObject(forKey: key) }
    }

    /// The answer to act on. A Mac where an earlier version already wired the
    /// hooks (before this question existed) counts as allowed, so an update
    /// does not silently switch off approvals the user is relying on; every
    /// other unanswered case stays unanswered.
    public static func effective(stored: TerminalHookConsent?,
                                 notchFlowEntriesPresent: Bool) -> TerminalHookConsent? {
        if let stored { return stored }
        return notchFlowEntriesPresent ? .allowed : nil
    }
}

/// Finds and removes NotchFlow's own entries in a user-owned hook
/// configuration (`~/.claude/settings.json` or `~/.codex/hooks.json`) and
/// nothing else.
///
/// An entry is NotchFlow's when its command runs one of the scripts NotchFlow
/// writes, by file name. Another tool's hook, in the same event or the same
/// group, is kept exactly as it is; a group or event is dropped only when
/// removing NotchFlow's hooks left it empty, and every other key in the file
/// is untouched.
public enum NotchFlowHookEntries {
    /// Every script name a NotchFlow version has wired into these files.
    static let scriptNames = [
        "notchflow-approval-hook.py",   // Claude PermissionRequest (current)
        "notchflow-codex-hook.py",      // Codex gate / clear
        "notchflow-hook.py"             // Claude lifecycle bridge
    ]

    public static func isNotchFlowCommand(_ command: String) -> Bool {
        if scriptNames.contains(where: command.contains) { return true }
        // The first Claude hook was `…/NotchFlow/claude-hook.py`.
        return command.contains("NotchFlow") && command.contains("claude-hook.py")
    }

    /// The Claude Code events the lifecycle bridge (`notchflow-hook.py`) needs
    /// in `~/.claude/settings.json` for a Terminal session to show a question
    /// (with its options), a plan, idle and finished in the notch. None of them
    /// decides anything: the script only reports and prints nothing.
    public static let claudeLifecycleHooks: [(event: String, matcher: String?, action: String)] = [
        ("PreToolUse", "AskUserQuestion|ExitPlanMode", "ask"),
        ("PostToolUse", "AskUserQuestion|ExitPlanMode", "busydone"),
        ("Notification", "idle_prompt", "idle"),
        ("Stop", nil, "done"),
        ("UserPromptSubmit", nil, "start")
    ]

    /// One lifecycle hook command. Guarded like the approval hook: a missing
    /// script (NotchFlow removed) or a Python that is only the install stub
    /// makes it a silent no-op instead of an error or an install dialog.
    public static func claudeLifecycleCommand(scriptPath: String, action: String) -> String {
        let quoted = "'" + scriptPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "if [ -f \(quoted) ] && /usr/bin/xcode-select -p >/dev/null 2>&1; then /usr/bin/python3 \(quoted) \(action); fi"
    }

    /// Adds every `claudeLifecycleHooks` entry the configuration lacks, after
    /// any hooks already under that event. An event that already runs the
    /// lifecycle script with the same action, in whatever form an earlier
    /// version or a hand install wrote it, is left alone, so nothing fires twice.
    public static func ensuringClaudeLifecycleHooks(
        in configuration: [String: Any], scriptPath: String
    ) -> (value: [String: Any], added: Int) {
        var hooks = configuration["hooks"] as? [String: Any] ?? [:]
        var added = 0
        for spec in claudeLifecycleHooks {
            var groups = hooks[spec.event] as? [Any] ?? []
            let present = groups.contains { group in
                ((group as? [String: Any])?["hooks"] as? [Any] ?? []).contains { hook in
                    ((hook as? [String: Any])?["command"] as? String)
                        .map { runsLifecycleScript($0, action: spec.action) } ?? false
                }
            }
            guard !present else { continue }
            var group: [String: Any] = ["hooks": [[
                "type": "command",
                "command": claudeLifecycleCommand(scriptPath: scriptPath, action: spec.action)
            ]]]
            if let matcher = spec.matcher { group["matcher"] = matcher }
            groups.append(group)
            hooks[spec.event] = groups
            added += 1
        }
        guard added > 0 else { return (configuration, 0) }
        var result = configuration
        result["hooks"] = hooks
        return (result, added)
    }

    /// Whether `command` runs the lifecycle script with `action` as its last
    /// argument (`… notchflow-hook.py" idle`, or the guarded `… idle; fi`).
    static func runsLifecycleScript(_ command: String, action: String) -> Bool {
        guard command.contains("notchflow-hook.py") else { return false }
        var text = command.trimmingCharacters(in: .whitespaces)
        if text.hasSuffix("; fi") { text = String(text.dropLast(4)) }
        return text.trimmingCharacters(in: .whitespaces).hasSuffix(" " + action)
    }

    /// Removes the global `PreToolUse` approval gate an earlier NotchFlow wrote
    /// into `~/.claude/settings.json`. It sent every Bash/Edit/Write call of
    /// every Terminal session to the notch, whatever the session's mode, so
    /// Claude's auto mode never got to decide, and an unanswered card was a
    /// deny. Terminal sessions reach the notch through `PermissionRequest`
    /// now, which fires only when Claude itself would ask. NotchFlow-launched
    /// runs keep their gate in the app-owned `--settings` file, untouched here.
    /// Only `PreToolUse` hooks running the approval script are removed; the
    /// lifecycle (`notchflow-hook.py`) and every other tool's hooks stay.
    public static func removingLegacyClaudePreToolUseGate(
        from configuration: [String: Any]
    ) -> (value: [String: Any], removed: Int) {
        guard var hooks = configuration["hooks"] as? [String: Any],
              let groups = hooks["PreToolUse"] as? [Any] else { return (configuration, 0) }
        var removed = 0
        var keptGroups: [Any] = []
        for group in groups {
            guard var dictionary = group as? [String: Any],
                  let inner = dictionary["hooks"] as? [Any] else {
                keptGroups.append(group)
                continue
            }
            let keptHooks = inner.filter { hook in
                guard let command = (hook as? [String: Any])?["command"] as? String else { return true }
                return !command.contains("notchflow-approval-hook.py")
            }
            removed += inner.count - keptHooks.count
            if keptHooks.isEmpty { continue }
            dictionary["hooks"] = keptHooks
            keptGroups.append(dictionary)
        }
        guard removed > 0 else { return (configuration, 0) }
        hooks["PreToolUse"] = keptGroups.isEmpty ? nil : keptGroups
        var result = configuration
        result["hooks"] = hooks
        return (result, removed)
    }

    /// Whether the configuration holds at least one NotchFlow hook.
    public static func contains(in configuration: [String: Any]) -> Bool {
        guard let hooks = configuration["hooks"] as? [String: Any] else { return false }
        return hooks.values.contains { event in
            (event as? [Any] ?? []).contains { group in
                ((group as? [String: Any])?["hooks"] as? [Any] ?? []).contains { hook in
                    ((hook as? [String: Any])?["command"] as? String).map(isNotchFlowCommand) ?? false
                }
            }
        }
    }

    /// The configuration without NotchFlow's hooks, and how many were removed.
    /// With nothing to remove the input comes back unchanged.
    public static func removing(from configuration: [String: Any]) -> (value: [String: Any], removed: Int) {
        guard var hooks = configuration["hooks"] as? [String: Any] else { return (configuration, 0) }
        var removed = 0
        for (event, value) in hooks {
            guard let groups = value as? [Any] else { continue }
            var keptGroups: [Any] = []
            var eventChanged = false
            for group in groups {
                guard var dictionary = group as? [String: Any],
                      let inner = dictionary["hooks"] as? [Any] else {
                    keptGroups.append(group)
                    continue
                }
                let keptHooks = inner.filter { hook in
                    guard let command = (hook as? [String: Any])?["command"] as? String else { return true }
                    return !isNotchFlowCommand(command)
                }
                let dropped = inner.count - keptHooks.count
                guard dropped > 0 else {
                    keptGroups.append(group)
                    continue
                }
                removed += dropped
                eventChanged = true
                if keptHooks.isEmpty { continue }   // the group held only NotchFlow hooks
                dictionary["hooks"] = keptHooks
                keptGroups.append(dictionary)
            }
            guard eventChanged else { continue }
            hooks[event] = keptGroups.isEmpty ? nil : keptGroups
        }
        guard removed > 0 else { return (configuration, 0) }
        var result = configuration
        result["hooks"] = hooks.isEmpty ? nil : hooks
        return (result, removed)
    }
}
