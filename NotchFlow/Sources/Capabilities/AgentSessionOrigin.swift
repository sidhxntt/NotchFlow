import Foundation

/// Whether a Claude or Codex session is a person working in one of their own
/// folders, or something running in the background.
///
/// Background runs vastly outnumber real sessions on a machine with plugins:
/// claude-mem alone started over 2,000 headless Claude runs here in a month,
/// each in `~/.claude-mem/observer-sessions/-123`. They showed up in AI
/// activity as a project called "-123" with five "sessions", and their context
/// stood in for the user's own. Only sessions someone is working in belong
/// there.
///
/// Mirrors CleanmyAgent's rule (`SessionRecord.isInteractive`,
/// `ClaudeProcessDetector.isSDKChild`), plus the folder test.
public enum AgentSessionOrigin {

    /// Claude records how it was started on every transcript line. `sdk-…`
    /// (`sdk-cli` for `claude -p`, `sdk-ts` / `sdk-py` for an Agent SDK app)
    /// is a plugin's worker or a script; `cli`, `claude-vscode`,
    /// `claude-desktop` and the like are a person.
    public static func isBackgroundClaude(entrypoint: String?) -> Bool {
        (entrypoint ?? "").lowercased().hasPrefix("sdk")
    }

    /// Codex records it in the rollout's `session_meta`: `codex exec` runs are
    /// `source: "exec"` (originator `codex_exec`), and a Codex serving another
    /// tool over MCP is `source: "mcp"`. The TUI (`cli`), the IDE and desktop
    /// app (`vscode`) are a person. Sub-agents are judged by their parent.
    public static func isBackgroundCodex(source: Any?, originator: String?) -> Bool {
        if let source = (source as? String)?.lowercased(), ["exec", "mcp"].contains(source) { return true }
        return originator?.lowercased() == "codex_exec"
    }

    /// A folder on the user's machine they would call their own: not inside a
    /// hidden folder in their home (`~/.claude-mem`, `~/.codex`, `~/.cache`…,
    /// where tools keep their own working directories), and not a temporary
    /// directory. A session with no folder at all is not in one.
    public static func isUserFolder(_ path: String?,
                                    home: String = NSHomeDirectory()) -> Bool {
        guard let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return false }
        let path = (raw as NSString).standardizingPath
        let temporary = ["/tmp", "/private/tmp", "/var/folders", "/private/var/folders",
                         (NSTemporaryDirectory() as NSString).standardizingPath]
        if temporary.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return false }
        let home = (home as NSString).standardizingPath
        if path.hasPrefix(home + "/") {
            let first = path.dropFirst(home.count + 1).split(separator: "/").first ?? ""
            if first.hasPrefix(".") { return false }
        }
        return true
    }
}
