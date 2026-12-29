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

    /// The same answer from a transcript's raw bytes, without parsing it. Text
    /// quoted inside a message has its quotes escaped, so it cannot match.
    public static func isBackgroundClaude(transcript data: Data) -> Bool {
        let key = Data(#""entrypoint":""#.utf8)
        guard let found = data.range(of: key) else { return false }
        return isBackgroundClaude(entrypoint: String(decoding: data[found.upperBound...].prefix(16), as: UTF8.self))
    }

    /// Whether a Claude session is one the user is working in.
    ///
    /// The recorded entrypoint is the direct evidence, so it decides alone when
    /// there is one: every plugin worker is `sdk-…`, whatever folder it is in,
    /// and a `cli` session is a person even in a temporary folder. Requiring
    /// the user's own folder as well hid a session opened by hand in another
    /// session's scratchpad. Only a transcript with no entrypoint falls back to
    /// judging by its folder.
    public static func isUserClaude(entrypoint: String?, cwd: String?,
                                    home: String = NSHomeDirectory()) -> Bool {
        guard let cwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty else { return false }
        guard let entrypoint, !entrypoint.isEmpty else { return isUserFolder(cwd, home: home) }
        return !isBackgroundClaude(entrypoint: entrypoint)
    }

    /// The Claude session whose scratchpad a folder is in.
    public struct ScratchpadOwner: Equatable, Sendable {
        /// Its folder under `~/.claude/projects`.
        public let projectFolder: String
        public let sessionID: String

        public init(projectFolder: String, sessionID: String) {
            self.projectFolder = projectFolder
            self.sessionID = sessionID
        }
    }

    /// Claude Code gives each session a scratchpad at
    /// `<tmp>/claude-<uid>/<project folder>/<session id>/scratchpad`. A session
    /// running in there is work on the owner's project, and the path names the
    /// owner's transcript, which records where that project is. (The project
    /// folder name alone cannot be turned back into a path: it writes `/`,
    /// spaces and `-` all as `-`.)
    public static func scratchpadOwner(of path: String?) -> ScratchpadOwner? {
        guard let path else { return nil }
        let parts = path.split(separator: "/").map(String.init)
        guard let index = parts.firstIndex(of: "scratchpad"), index >= 3,
              parts[index - 3].hasPrefix("claude-"),
              UUID(uuidString: parts[index - 1]) != nil else { return nil }
        return .init(projectFolder: parts[index - 2], sessionID: parts[index - 1])
    }

    /// Codex records it in the rollout's `session_meta`: `codex exec` runs are
    /// `source: "exec"` (originator `codex_exec`), and a Codex serving another
    /// tool over MCP is `source: "mcp"`. The TUI (`cli`), the IDE and desktop
    /// app (`vscode`) are a person. Sub-agents are judged by their parent.
    public static func isBackgroundCodex(source: Any?, originator: String?) -> Bool {
        if let source = (source as? String)?.lowercased(), ["exec", "mcp"].contains(source) { return true }
        return originator?.lowercased() == "codex_exec"
    }

    /// A Codex session NotchFlow itself started through the app-server, which
    /// names its client "NotchFlow" (written as the rollout's `originator`,
    /// with `source: "vscode"`). Its task card is the run's place in the Agent
    /// tab; opening a finished run removes that card on purpose, and the
    /// scanned copy of the same rollout used to take its place.
    public static func isNotchFlowCodex(originator: String?) -> Bool {
        originator?.lowercased() == "notchflow"
    }

    /// Whether a Codex rollout's usage belongs in Stats' token figure.
    ///
    /// The roster's rule, with one exemption that applies to usage only:
    /// NotchFlow starts its own Codex agents with `codex exec`, so their
    /// rollouts say `source: "exec"` like any script's. Those runs are the
    /// user's work, and the rollout is the one place their usage is recorded
    /// (the run's stream reports session totals, which a resumed round would
    /// count again), so a session NotchFlow launched, or a sub-agent of one,
    /// is counted while still staying out of the activity roster.
    public static func countsCodexUsage(background: Bool, launchedByNotchFlow: Bool,
                                        cwd: String?, home: String = NSHomeDirectory()) -> Bool {
        (!background || launchedByNotchFlow) && isUserFolder(cwd, home: home)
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
