import Foundation
import AppKit

/// Compatibility listener for Codex sessions started in Terminal.
///
/// Codex has no per-launch `--settings` equivalent the way Claude Code does
/// (see `ClaudeHookBridge`), so there is no way to reach a session the user
/// starts unassisted in their own terminal except through Codex's one shared,
/// user-owned `~/.codex/hooks.json`. `startIfNeeded` installs and self-heals
/// NotchFlow's own entries there — additively, never touching another tool's
/// hooks — so a fresh install and a corrupted file both end up wired without
/// a manual step. NotchFlow speaks the private Unix-socket protocol that
/// script talks while the app is running. Each hook process remains blocked
/// until the user chooses in the Agent tab.
///
/// Trust is the one piece this cannot do for the user: Codex requires an
/// explicit `/hooks` acceptance the first time a hook's content changes, and
/// there is no supported API to grant that on the user's behalf (see
/// https://github.com/openai/codex/issues/21615, open as of 2026-09-02).
/// Silently writing to Codex's own trust cache would mean forging a security
/// consent Codex deliberately keeps explicit, so this bridge does not attempt
/// it — only the wiring is automatic; trusting it is still the user's call,
/// once, the first time.
@MainActor
final class CodexTerminalHookBridge: ObservableObject {
    static let shared = CodexTerminalHookBridge()

    enum Decision { case approve, deny }

    @Published private(set) var sessionQueues: [AgentApprovalSessionQueue] = []
    @Published private(set) var isAvailable = false
    @Published private(set) var lastError: String?
    @Published private(set) var hookConfigurationMessage: String?
    @Published private(set) var canRepairHookConfiguration = false
    /// The user's answer to "may NotchFlow add its hooks to ~/.claude and
    /// ~/.codex?". Nil until asked (see `TerminalHookConsent`).
    @Published private(set) var terminalHookConsent: TerminalHookConsent?
    /// What the last Add or Remove did, for Settings to show.
    @Published private(set) var terminalHookStatus: String?
    /// Whether NotchFlow's entries are in `~/.claude/settings.json` or
    /// `~/.codex/hooks.json` right now, read from the files rather than from
    /// the stored consent: a consent of "allowed" says nothing about whether
    /// the write worked, and an entry can be removed by hand. Settings offers
    /// Remove only when this is true (`refreshTerminalHooksPresence`).
    @Published private(set) var terminalHooksPresent = false

    /// The Agent tab asks only when there is something to wire: at least one of
    /// the two CLIs' folders exists and the question is still open.
    var needsTerminalHookConsent: Bool {
        terminalHookConsent == nil && Self.terminalCLIFolderExists
    }

    private var queue = AgentApprovalQueue()
    private var connections: [String: HookConnection] = [:]
    private var listenFD: Int32 = -1
    private var hierarchyObservation: UUID?
    private var hookConfigurationURL: URL?

    private static var socketPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NotchFlow/notch.sock").path
    }

    private static var currentClaudeHookScriptPath: String? {
        AppSupportPaths.appDirectory?
            // The script `ClaudeHookBridge` actually writes. This used to name
            // `claude-hook.py`, a file nothing generates any more — so "Repair"
            // would have pointed a stale entry at a script that does not exist.
            .appendingPathComponent("ClaudeHook/notchflow-approval-hook.py").path
    }

    private static var globalHookConfigurationURLs: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            home.appendingPathComponent(".claude/settings.json"),
            home.appendingPathComponent(".codex/hooks.json")
        ]
    }

    private static var codexHookScriptURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/notchflow-codex-hook.py")
    }

    private static var codexHooksConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/hooks.json")
    }

    private static var claudeLifecycleHookScriptURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/notchflow/notchflow-hook.py")
    }

    var hasPendingApprovals: Bool { !sessionQueues.isEmpty }

    private init() {
        terminalHookConsent = TerminalHookConsent.stored()
        terminalHooksPresent = Self.notchFlowEntriesPresent
        hierarchyObservation = AgentSessionActivityStore.shared.observeCodexHierarchy { [weak self] hierarchy in
            self?.queue.regroup(using: hierarchy)
            self?.publishQueue()
        }
    }

    func startIfNeeded() {
        guard LicenseService.shared.state.allowsProductServices else { return }
        guard listenFD < 0 else { return }
        // Nothing in the user's own CLI configuration is written before they
        // say yes (APR-08); without it, Terminal sessions keep their own prompts.
        terminalHookConsent = Self.resolveTerminalHookConsent()
        if terminalHookConsent == .allowed { Self.ensureGlobalHookInstalled() }
        refreshTerminalHooksPresence()
        do {
            listenFD = try Self.bindListener(at: Self.socketPath)
        } catch {
            lastError = error.localizedDescription
            return
        }
        let fd = listenFD
        let listener = Thread { [self] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 {
                    if errno == EINTR { continue }
                    return
                }
                let connection = HookConnection(fd: client)
                let worker = Thread { Self.serve(connection, bridge: self) }
                worker.name = "com.notchflow.codex-terminal-approval"
                worker.start()
            }
        }
        listener.name = "com.notchflow.codex-terminal-approvals"
        listener.start()
        isAvailable = true
        lastError = nil
    }

    func shutdownForLicenseBlock() {
        if listenFD >= 0 {
            shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
            listenFD = -1
        }
        unlink(Self.socketPath)
        connections.values.forEach { $0.close() }
        connections.removeAll()
        queue = AgentApprovalQueue()
        publishQueue()
        isAvailable = false
    }

    /// User-owned global hook configs can contain several tools. Inspect them at
    /// launch, but do not write one until the user explicitly chooses Repair.
    func inspectGlobalHookConfiguration() {
        guard let expectedScriptPath = Self.currentClaudeHookScriptPath else { return }
        hookConfigurationMessage = nil
        canRepairHookConfiguration = false
        hookConfigurationURL = nil

        for url in Self.globalHookConfigurationURLs {
            guard let data = try? Data(contentsOf: url),
                  let configuration = try? JSONSerialization.jsonObject(with: data),
                  !HookConfigurationRepair.staleClaudeCommands(in: configuration,
                                                               expectedScriptPath: expectedScriptPath).isEmpty
            else { continue }

            let repaired = HookConfigurationRepair.repairingStaleClaudeCommands(
                in: configuration, expectedScriptPath: expectedScriptPath)
            hookConfigurationURL = url
            canRepairHookConfiguration = repaired.replacements > 0
            let displayPath = url.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path,
                                                             with: "~")
            hookConfigurationMessage = repaired.replacements > 0
                ? "\(displayPath) points to an old NotchFlow approval hook. Repair it to restore approvals."
                : "\(displayPath) contains an unfamiliar NotchFlow hook command. Review it before using approvals."
            return
        }
    }

    func repairGlobalHookConfiguration() {
        guard let url = hookConfigurationURL,
              let expectedScriptPath = Self.currentClaudeHookScriptPath,
              let data = try? Data(contentsOf: url),
              let configuration = try? JSONSerialization.jsonObject(with: data)
        else { return }

        let repaired = HookConfigurationRepair.repairingStaleClaudeCommands(
            in: configuration, expectedScriptPath: expectedScriptPath)
        guard repaired.replacements > 0,
              JSONSerialization.isValidJSONObject(repaired.value)
        else { inspectGlobalHookConfiguration(); return }
        do {
            let backupURL = url.deletingPathExtension().appendingPathExtension("notchflow-backup.json")
            try data.write(to: backupURL, options: .atomic)
            let serialized = try JSONSerialization.data(withJSONObject: repaired.value,
                                                        options: [.prettyPrinted, .sortedKeys])
            try serialized.write(to: url, options: .atomic)
            inspectGlobalHookConfiguration()
        } catch {
            lastError = "Could not repair the global hook config: \(error.localizedDescription)"
        }
    }

    func revealGlobalHookConfiguration() {
        guard let url = hookConfigurationURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - Consent, add and remove

    private static var terminalCLIFolderExists: Bool {
        [".claude", ".codex"].contains(where: cliFolderExists)
    }

    /// Whether `~/<name>` exists as a folder: the sign that CLI is installed.
    private static func cliFolderExists(_ name: String) -> Bool {
        var isDirectory: ObjCBool = false
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(name).path
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// Whether either global hook file carries a NotchFlow entry.
    private static var notchFlowEntriesPresent: Bool {
        globalHookConfigurationURLs.contains { url in
            guard let data = try? Data(contentsOf: url.resolvingSymlinksInPath()),
                  let configuration = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return false }
            return NotchFlowHookEntries.contains(in: configuration)
        }
    }

    /// Re-read both hook files. Called after every Add or Remove and when
    /// Settings shows the row, so a hand edit is reflected too.
    func refreshTerminalHooksPresence() {
        let present = Self.notchFlowEntriesPresent
        if present != terminalHooksPresent { terminalHooksPresent = present }
    }

    /// The consent to act on, recording the one inferred case: hooks that an
    /// earlier version already installed count as allowed, so updating does
    /// not quietly turn off approvals someone relies on.
    static func resolveTerminalHookConsent() -> TerminalHookConsent? {
        let stored = TerminalHookConsent.stored()
        if let stored { return stored }
        let present = notchFlowEntriesPresent
        let effective = TerminalHookConsent.effective(stored: nil, notchFlowEntriesPresent: present)
        if effective == .allowed { TerminalHookConsent.store(.allowed) }
        return effective
    }

    /// The user said yes: wire both CLIs now rather than at the next launch.
    /// The status says what was actually written, never just that it was tried.
    func allowTerminalHooks() {
        TerminalHookConsent.store(.allowed)
        terminalHookConsent = .allowed
        let codex = Self.ensureGlobalHookInstalled()
        let claude = ClaudeHookBridge.shared.installGlobalPermissionHookIfAllowed()
        inspectGlobalHookConfiguration()
        refreshTerminalHooksPresence()
        terminalHookStatus = Self.addStatus(codex: codex, claudeWritten: claude)
    }

    /// The Settings line after Add, built from what each write reported.
    private static func addStatus(codex: GlobalHookInstall, claudeWritten: Bool) -> String {
        if codex == .needsPython {
            return "Needs the Xcode Command Line Tools (python3). Run xcode-select --install, then add them again."
        }
        let hasClaude = cliFolderExists(".claude")
        let hasCodex = cliFolderExists(".codex")
        guard hasClaude || hasCodex else {
            return "Nothing to add: neither ~/.claude nor ~/.codex exists."
        }
        let codexWritten = codex == .written
        let trust = "Codex asks you to trust them with /hooks once."
        var line: String
        switch (claudeWritten, codexWritten) {
        case (true, true):   line = "Added for Claude Code and Codex. " + trust
        case (true, false):  line = "Added for Claude Code."
        case (false, true):  line = "Added for Codex. " + trust
        case (false, false): line = "Nothing was added."
        }
        var failed: [String] = []
        if hasClaude && !claudeWritten { failed.append("~/.claude/settings.json") }
        if hasCodex && !codexWritten { failed.append("~/.codex/hooks.json") }
        if !failed.isEmpty {
            line += " Could not update \(failed.joined(separator: " or ")); it was left as it was."
        }
        return line
    }

    /// "Not now": remembered, so the question is not asked on every launch.
    /// Settings can still add the hooks later.
    func declineTerminalHooks() {
        TerminalHookConsent.store(.declined)
        terminalHookConsent = .declined
    }

    /// Removes NotchFlow's entries from `~/.claude/settings.json` and
    /// `~/.codex/hooks.json`, and the hook scripts it wrote beside them, without
    /// touching any other entry (`NotchFlowHookEntries`). Also records the
    /// answer as declined so the next launch does not put them back.
    ///
    /// This is the uninstall route (APR-07): dragging the app to the Trash runs
    /// no code, so the hooks would otherwise stay behind. A file that does not
    /// parse is left exactly as it is and named in the status, never rewritten.
    func removeTerminalHooks() {
        TerminalHookConsent.store(.declined)
        terminalHookConsent = .declined

        let fileManager = FileManager.default
        let home = fileManager.homeDirectoryForCurrentUser.path
        var removed = 0
        var unreadable: [String] = []
        for url in Self.globalHookConfigurationURLs {
            // Edit a dotfiles link's target, never replace the link itself.
            let target = url.resolvingSymlinksInPath()
            guard fileManager.fileExists(atPath: target.path) else { continue }
            let displayPath = url.path.replacingOccurrences(of: home, with: "~")
            guard let data = try? Data(contentsOf: target),
                  let configuration = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                unreadable.append(displayPath)
                continue
            }
            let result = NotchFlowHookEntries.removing(from: configuration)
            guard result.removed > 0 else { continue }
            do {
                let updated = try JSONSerialization.data(
                    withJSONObject: result.value,
                    options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
                try updated.write(to: target, options: .atomic)
                removed += result.removed
            } catch {
                unreadable.append(displayPath)
            }
        }

        for script in [Self.codexHookScriptURL, Self.claudeLifecycleHookScriptURL] {
            try? fileManager.removeItem(at: script)
        }
        // The folder NotchFlow made for its Claude script, only if now empty.
        let claudeScriptFolder = Self.claudeLifecycleHookScriptURL.deletingLastPathComponent()
        if (try? fileManager.contentsOfDirectory(atPath: claudeScriptFolder.path))?.isEmpty == true {
            try? fileManager.removeItem(at: claudeScriptFolder)
        }

        inspectGlobalHookConfiguration()
        refreshTerminalHooksPresence()
        if !unreadable.isEmpty {
            terminalHookStatus = "Could not read \(unreadable.joined(separator: " and ")), so it was left unchanged."
        } else if removed == 0 {
            terminalHookStatus = "No NotchFlow hooks were found."
        } else {
            terminalHookStatus = "Removed NotchFlow's hooks. Other hooks were left as they were."
        }
    }

    /// Writes the hook script and wires `~/.codex/hooks.json` so this
    /// machine's Codex terminal sessions reach the socket above without any
    /// separate installer. Runs on every `startIfNeeded`, so it also repairs
    /// a file an old or incompatible entry already broke.
    ///
    /// Additive and defensive by construction:
    ///  - Another tool's entries, under this event or any other, are never
    ///    touched — only a hook-group already running this exact script and
    ///    subcommand is treated as "already installed".
    ///  - Every `null` value under `hooks` is dropped, whatever key it is
    ///    under. `null` is valid JSON but not a valid hook value; Codex's own
    ///    config parser rejects the WHOLE file over one such key (`invalid
    ///    type: null`, reproduced 2026-09-02), so a single dead entry from
    ///    however it got there — a previous NotchFlow version, a hand edit —
    ///    silently zeroed out every hook, including ones nothing here owns.
    ///  - A parse failure on the existing file is treated the same as no
    ///    file: this rebuilds a valid one rather than leaving Codex unable to
    ///    load any hook at all. The unreadable original is copied aside first
    ///    (`hooks.notchflow-backup.json`), so nothing the user wrote is lost.
    ///  - Only called once the user has allowed it (`TerminalHookConsent`), and
    ///    each CLI is wired only when its own folder already exists: NotchFlow
    ///    does not create `~/.codex` or `~/.claude` for a CLI that is not there.
    ///
    /// Returns what happened to the Codex side, so Settings can say so. The
    /// Claude `PermissionRequest` entry is `ClaudeHookBridge`'s, which reports
    /// its own write.
    @discardableResult
    static func ensureGlobalHookInstalled() -> GlobalHookInstall {
        let fileManager = FileManager.default
        let home = fileManager.homeDirectoryForCurrentUser
        func folderExists(_ name: String) -> Bool {
            var isDirectory: ObjCBool = false
            return fileManager.fileExists(atPath: home.appendingPathComponent(name).path,
                                          isDirectory: &isDirectory) && isDirectory.boolValue
        }
        // Every hook here runs `/usr/bin/python3`; without developer tools that
        // is the stub that opens an install dialog each time (APR-12).
        guard PythonRuntime.isAvailable else { return .needsPython }
        if folderExists(".claude") {
            try? writeManagedHook(claudeLifecycleHookScriptContents, to: claudeLifecycleHookScriptURL)
        }
        guard folderExists(".codex") else { return .noCodexFolder }
        let scriptURL = codexHookScriptURL
        // A dotfiles link is edited at its target, not replaced by a plain file.
        let configURL = codexHooksConfigURL.resolvingSymlinksInPath()
        do {
            try writeManagedHook(hookScriptContents, to: scriptURL)
        } catch { return .failed }

        var configuration: [String: Any] = [:]
        if let data = try? Data(contentsOf: configURL) {
            if let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                configuration = parsed
            } else {
                let backup = configURL.deletingLastPathComponent()
                    .appendingPathComponent("hooks.notchflow-backup.json")
                if !fileManager.fileExists(atPath: backup.path) {
                    try? data.write(to: backup, options: .atomic)
                }
            }
        }

        var hooks = configuration["hooks"] as? [String: Any] ?? [:]
        hooks = hooks.filter { !($0.value is NSNull) }

        let scriptPath = scriptURL.path
        hooks["PermissionRequest"] = ensuring(
            command: "\"/usr/bin/python3\" \"\(scriptPath)\" gate", timeout: 1800, matcher: "*",
            in: hooks["PermissionRequest"])
        hooks["Stop"] = ensuring(
            command: "\"/usr/bin/python3\" \"\(scriptPath)\" clear", timeout: nil, matcher: nil,
            in: hooks["Stop"])
        hooks["UserPromptSubmit"] = ensuring(
            command: "\"/usr/bin/python3\" \"\(scriptPath)\" clear", timeout: nil, matcher: nil,
            in: hooks["UserPromptSubmit"])

        configuration["hooks"] = hooks
        guard JSONSerialization.isValidJSONObject(configuration),
              let data = try? JSONSerialization.data(withJSONObject: configuration,
                                                      options: [.prettyPrinted, .sortedKeys])
        else { return .failed }
        do {
            try data.write(to: configURL, options: .atomic)
            return .written
        } catch {
            return .failed
        }
    }

    /// What `ensureGlobalHookInstalled` did to `~/.codex/hooks.json`.
    enum GlobalHookInstall: Equatable {
        /// The entries are in the file (just written, or already there).
        case written
        /// No `~/.codex` folder, so Codex was left alone.
        case noCodexFolder
        /// `/usr/bin/python3` is only the install stub; nothing was written.
        case needsPython
        /// The script or the config could not be written.
        case failed
    }

    private static func writeManagedHook(_ contents: String, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let existing = try? String(contentsOf: url, encoding: .utf8)
        guard existing != contents else { return }
        try contents.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    /// Appends a hook group running `command` to `existing` (one event's
    /// array of hook groups) unless a group already runs this exact command —
    /// so any other tool's group under the same event, and a NotchFlow group
    /// already present, both survive untouched.
    private static func ensuring(command: String, timeout: Int?, matcher: String?,
                                 in existing: Any?) -> [Any] {
        var groups = existing as? [Any] ?? []
        let alreadyPresent = groups.contains { group in
            guard let group = group as? [String: Any],
                  let innerHooks = group["hooks"] as? [Any] else { return false }
            return innerHooks.contains { ($0 as? [String: Any])?["command"] as? String == command }
        }
        guard !alreadyPresent else { return groups }

        var hook: [String: Any] = ["type": "command", "command": command]
        if let timeout { hook["timeout"] = timeout }
        var group: [String: Any] = ["hooks": [hook]]
        if let matcher { group["matcher"] = matcher }
        groups.append(group)
        return groups
    }

    /// The hook process itself — unchanged from the version this app's
    /// predecessor installed by hand. Fails OPEN on purpose:
    /// if NotchFlow is not listening, or nobody answers in time, this prints
    /// nothing and Codex falls back to its own approval prompt.
    private static let hookScriptContents = """
    #!/usr/bin/env python3
    # NotchFlow Codex bridge — DO NOT EDIT (managed by NotchFlow).
    # notchflow-codex-hook v2  (forward justification/escalation + apply_patch files
    # so the notch can say what's being approved and why; v2 also reports who
    # reviews this session's approvals, so auto-review can keep deciding)
    import sys, os, json, socket

    def sock_path():
        p = os.environ.get("NOTCHFLOW_SOCKET")
        if p:
            return p
        return os.path.expanduser("~/Library/Application Support/NotchFlow/notch.sock")

    def send(msg, wait, timeout):
        try:
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.settimeout(3.0)
            s.connect(sock_path())
        except Exception:
            return None
        try:
            s.sendall((json.dumps(msg) + "\\n").encode("utf-8"))
            if not wait:
                return None
            s.settimeout(timeout)
            buf = b""
            while b"\\n" not in buf:
                chunk = s.recv(4096)
                if not chunk:
                    return None
                buf += chunk
            return json.loads(buf.split(b"\\n", 1)[0].decode("utf-8"))
        except Exception:
            return None
        finally:
            try: s.close()
            except Exception: pass

    def reviewer_from_transcript(path):
        # The newest turn_context in the session's rollout names who reviews
        # its approvals ("user", "auto_review", "guardian_subagent"). Codex
        # writes one per turn, so this follows an /approvals change.
        if not path:
            return ""
        for window in (256 * 1024, 4 * 1024 * 1024):
            try:
                with open(path, "rb") as f:
                    f.seek(0, 2)
                    size = f.tell()
                    f.seek(max(0, size - window))
                    tail = f.read().decode("utf-8", "replace")
            except Exception:
                return ""
            for line in reversed(tail.splitlines()):
                if '"turn_context"' not in line:
                    continue
                try:
                    rec = json.loads(line)
                except Exception:
                    continue
                if rec.get("type") == "turn_context":
                    payload = rec.get("payload") or {}
                    return str(payload.get("approvals_reviewer") or "")
            if size <= window:
                break
        return ""

    def reviewer_from_config():
        # Fallback when the payload has no transcript: the top-level
        # approvals_reviewer in config.toml (before any [table]).
        home = os.environ.get("CODEX_HOME") or os.path.expanduser("~/.codex")
        try:
            with open(os.path.join(home, "config.toml"), "r", encoding="utf-8") as f:
                for raw in f:
                    line = raw.strip()
                    if line.startswith("["):
                        break
                    if line.startswith("approvals_reviewer") and "=" in line:
                        value = line.split("=", 1)[1].split("#", 1)[0].strip()
                        return value.strip('"').strip("'")
        except Exception:
            pass
        return ""

    def main():
        action = sys.argv[1] if len(sys.argv) > 1 else "clear"
        try:
            d = json.load(sys.stdin)
        except Exception:
            d = {}
        # Codex has emitted both session_id and thread_id across terminal and
        # app-server-adjacent hook payloads. Treat them as the same queue key.
        sid = d.get("session_id") or d.get("thread_id") or d.get("threadId") or ""
        if not sid:
            return
        tool = d.get("tool_name") or ""
        ti = d.get("tool_input") or {}
        if not isinstance(ti, dict):
            ti = {}
        cmd = ti.get("command")
        if isinstance(cmd, list):  # Codex sends argv arrays, e.g. ["bash","-lc","…"]
            parts = [str(x) for x in cmd]
            if len(parts) >= 3 and parts[1] in ("-lc", "-c"):
                cmd = parts[-1]    # the shell wrapper adds nothing — show the script
            else:
                cmd = " ".join(parts)
        # apply_patch approvals carry the change, not a command — surface the
        # files touched so the row isn't blank.
        patch = ti.get("changes") or ti.get("files") or ti.get("patch")
        if not cmd and patch:
            if isinstance(patch, dict):
                cmd = "patch: " + ", ".join(os.path.basename(str(p)) for p in list(patch.keys())[:4])
            elif isinstance(patch, list):
                cmd = "patch: " + ", ".join(os.path.basename(str(p)) for p in patch[:4])
        detail = cmd or ti.get("file_path") or ti.get("path") or ti.get("description") or ""
        # Why Codex is asking: its own user-facing justification for escalating,
        # and whether it wants to run outside the sandbox.
        reason = ti.get("justification") or ""
        escalated = ti.get("sandbox_permissions") == "require_escalated"
        base = {"v": 1, "source": "codex", "session_id": sid,
                "cwd": d.get("cwd", ""), "tool_name": tool, "detail": detail,
                "reason": reason, "escalated": escalated}

        if action == "clear":
            send({**base, "action": "clear"}, False, 0)
            return
        if action != "gate":
            return

        reviewer = reviewer_from_transcript(d.get("transcript_path")) or reviewer_from_config()
        # NotchFlow may close without an answer when the session's own reviewer
        # should decide; no output then leaves it to Codex.
        resp = send({**base, "action": "gate", "reviewer": reviewer}, True, 1795)
        if not resp:
            return  # fail open / timeout → Codex's own prompt
        behavior = resp.get("behavior", "")
        # Codex's PermissionRequest decision: an allow needs no updatedInput (unlike
        # Claude Code); a deny carries a message. Passthrough/unknown → no output.
        if behavior == "allow":
            dec = {"behavior": "allow"}
        elif behavior == "deny":
            dec = {"behavior": "deny", "message": "Denied from NotchFlow"}
        else:
            return
        print(json.dumps({"continue": True, "hookSpecificOutput": {
            "hookEventName": "PermissionRequest", "decision": dec}}))

    try:
        main()
    except Exception:
        pass
    """

    /// The lifecycle bridge for Claude Code sessions started in a terminal. It
    /// emits the same lightweight marker protocol that the socket listener
    /// already accepts, while leaving actual permission decisions to the
    /// NotchFlow approval hook configured for gated tools.
    private static let claudeLifecycleHookScriptContents = """
    #!/usr/bin/env python3
    # NotchFlow Claude lifecycle bridge — DO NOT EDIT (managed by NotchFlow).
    import json, os, socket, sys

    def sock_path():
        return os.environ.get("NOTCHFLOW_SOCKET") or os.path.expanduser(
            "~/Library/Application Support/NotchFlow/notch.sock")

    def send(message):
        client = None
        try:
            client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            client.settimeout(3.0)
            client.connect(sock_path())
            client.sendall((json.dumps(message) + "\\n").encode("utf-8"))
        except Exception:
            pass
        finally:
            try:
                if client: client.close()
            except Exception: pass

    def main():
        action = sys.argv[1] if len(sys.argv) > 1 else "clear"
        try: payload = json.load(sys.stdin)
        except Exception: payload = {}
        session_id = payload.get("session_id") or ""
        if not session_id: return
        tool = payload.get("tool_name") or ""
        tool_input = payload.get("tool_input") or {}
        if not isinstance(tool_input, dict): tool_input = {}
        detail = (tool_input.get("command") or tool_input.get("file_path")
                  or tool_input.get("path") or tool_input.get("description") or "")
        message = {"v": 1, "source": "claude", "session_id": session_id,
                   "cwd": payload.get("cwd", ""), "tool_name": tool,
                   "detail": detail, "reason": ""}
        if action in ("clear", "start", "busy", "busydone", "done"):
            send({**message, "action": action})
        elif action == "idle":
            send({**message, "action": "marker", "kind": "idle"})
        elif action == "ask":
            kind = "plan" if tool == "ExitPlanMode" else "question"
            marker = {**message, "action": "marker", "kind": kind}
            if kind == "question":
                questions = tool_input.get("questions")
                first = questions[0] if isinstance(questions, list) and questions and isinstance(questions[0], dict) else {}
                if isinstance(first.get("question"), str) and first["question"].strip():
                    marker["detail"] = first["question"].strip()[:500]
                options = first.get("options")
                if isinstance(options, list):
                    marker["options"] = [option["label"].strip()[:120] for option in options
                                         if isinstance(option, dict) and isinstance(option.get("label"), str)
                                         and option["label"].strip()][:8]
                if isinstance(questions, list) and len(questions) > 1:
                    marker["more_questions"] = len(questions) - 1
            send(marker)

    main()
    """

    func decide(_ decision: Decision, for approval: AgentApproval) {
        guard let connection = connections.removeValue(forKey: approval.id) else {
            queue.resolve(id: approval.id)
            publishQueue()
            return
        }
        let mapped: CodexTerminalHookDecision = decision == .approve ? .approve : .deny
        if !connection.send(line: CodexTerminalHookResponse.line(for: mapped)) {
            lastError = "Could not send the Codex decision"
        }
        AgentSessionActivityStore.shared.resolveApproval(approval)
        queue.resolve(id: approval.id)
        publishQueue()
    }

    private nonisolated static func serve(_ connection: HookConnection,
                                          bridge: CodexTerminalHookBridge) {
        defer { connection.close() }
        guard let line = connection.readLine() else { return }
        if let marker = AgentSessionMarker.decode(line) {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { AgentSessionActivityStore.shared.recordExternal(marker: marker) }
            }
            return
        }
        guard let request = CodexTerminalHookRequest.decode(line) else { return }
        // Respect auto mode: the session hands approvals to Codex's reviewer
        // (auto-review). Closing without an answer makes the hook print nothing,
        // and Codex's reviewer decides as it would without NotchFlow. A hook
        // that answered would override that reviewer.
        if request.defersToCodexReviewer(respectsAutoMode: AgentAutoModePolicy.respectsAutoMode) { return }
        // Away from the Mac, or on it over SSH: answer nothing, and the hook
        // falls back to the terminal's own prompt now rather than after its
        // thirty-minute wait (APR-11, `TerminalApprovalRouting`).
        if TerminalPresence.handsBack(connection) { return }
        let identity = TerminalConnectionIdentity()
        DispatchQueue.main.async {
            MainActor.assumeIsolated { bridge.enqueue(request, connection: connection, identity: identity) }
        }
        connection.waitForPeerClose()
        DispatchQueue.main.async {
            MainActor.assumeIsolated { bridge.withdraw(identity: identity) }
        }
    }

    private func enqueue(_ request: CodexTerminalHookRequest, connection: HookConnection,
                         identity: TerminalConnectionIdentity) {
        let approval = AgentSessionActivityStore.shared.groupedForPresentation(request.approval)
        let id = approval.id
        identity.approvalID = id
        connections[id] = connection
        queue.enqueue(approval)
        AgentSessionActivityStore.shared.recordApproval(approval)
        publishQueue()
        playApprovalPing()
    }

    /// Every card here belongs to a terminal session; see
    /// `ClaudeHookBridge.handBackTerminalRequests`.
    func handBackTerminalRequests() {
        let ids = Array(connections.keys)
        for id in ids {
            connections.removeValue(forKey: id)?.handBack()
            queue.resolve(id: id)
        }
        if !ids.isEmpty { publishQueue() }
    }

    /// The hook process ended without an answer — a cancelled or killed run. The
    /// session settles as Session closed. An *answered* approval never comes
    /// through here: that run continues, so `decide` keeps its working marker.
    private func withdraw(identity: TerminalConnectionIdentity) {
        guard let id = identity.approvalID,
              let approval = queue.sessionQueues.lazy.flatMap(\.approvals).first(where: { $0.id == id }),
              connections.removeValue(forKey: id) != nil else { return }
        queue.resolve(id: id)
        AgentSessionActivityStore.shared.record(marker: .transportEnded(for: approval))
        publishQueue()
    }

    private func publishQueue() {
        sessionQueues = queue.sessionQueues
        AgentApprovalAttention.shared.observe(owner: "terminal", queues: sessionQueues)
    }

    private func playApprovalPing() {
        AgentApprovalAttention.shared.playRequestSound()
    }

    private enum SocketError: LocalizedError {
        case activeNotchFlow
        case failed(String, Int32)

        var errorDescription: String? {
            switch self {
            case .activeNotchFlow: return "NotchFlow is already handling Terminal Codex approvals"
            case let .failed(call, code): return "\(call) failed (\(String(cString: strerror(code))))"
            }
        }
    }

    private static func bindListener(at path: String) throws -> Int32 {
        // A listening socket belongs to a running NotchFlow instance. A stale
        // socket is removed below so a relaunch can restore terminal approvals.
        let parent = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: path) {
            let probe = socket(AF_UNIX, SOCK_STREAM, 0)
            if probe >= 0 {
                var address = try socketAddress(path)
                let connected = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
                Darwin.close(probe)
                if connected == 0 { throw SocketError.activeNotchFlow }
            }
            unlink(path)
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.failed("socket", errno) }
        var address = try socketAddress(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else { let code = errno; Darwin.close(fd); throw SocketError.failed("bind", code) }
        chmod(path, 0o600)
        guard listen(fd, 16) == 0 else { let code = errno; Darwin.close(fd); unlink(path); throw SocketError.failed("listen", code) }
        return fd
    }

    private static func socketAddress(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw SocketError.failed("socket path", ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return address
    }
}

private final class TerminalConnectionIdentity: @unchecked Sendable {
    var approvalID: String?
}
