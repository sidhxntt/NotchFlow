import Foundation
import AppKit

/// Routes Claude Code's tool-permission prompts into the notch, the way
/// `CodexAppServerBridge` does for Codex — same card, same per-session FIFO
/// queue, same red-rimmed island.
///
/// ## Why this looks nothing like the Codex bridge inside
///
/// Codex hands the app one long-lived JSON-RPC connection and delivers approval
/// callbacks on it, so the bridge just answers a request id. Claude Code has no
/// such channel. Its permission extension point is a **`PreToolUse` hook**: for
/// every matched tool call the CLI spawns a short-lived command, writes the
/// request as JSON on that command's stdin, and takes the command's stdout as
/// the decision. (`--permission-prompt-tool` exists but is undocumented and its
/// contract could not be confirmed; the hook contract was verified in both
/// directions against Claude Code 2.1.226.)
///
/// So the piece that has to block until the user clicks is a *different
/// process*, and something has to carry the question into this app and the
/// answer back out. That is this class:
///
/// 1. It generates, under Application Support, a tiny dependency-free Python
///    hook script and an **app-owned** settings JSON that points at it. The
///    generated file is passed explicitly with `--settings`, so its
///    `PreToolUse` gate is active only for NotchFlow-launched runs, exactly
///    like the Codex bridge only covers NotchFlow-launched Codex turns.
///    Separately, and only after the user agrees (`TerminalHookConsent`), one
///    `PermissionRequest` entry is added to `~/.claude/settings.json` so
///    sessions started in Terminal reach the notch too
///    (`ensureGlobalPermissionHook`); Settings can remove it again.
/// 2. It listens on a Unix domain socket beside those files. The hook process
///    connects, writes its stdin JSON as one line, and blocks on a read.
/// 3. The request becomes an `AgentApproval` in the shared queue. When the user
///    picks Approve or Deny, the decision line is written back on that same
///    connection; the hook prints it and exits.
///
/// A Unix socket (rather than a file/directory drop box, a pipe or a local TCP
/// port) because it is the only option here that is simultaneously
/// filesystem-permissioned to this user, connection-oriented — so "the run was
/// cancelled" arrives as an EOF and the stale card withdraws itself — and
/// exposes nothing on the network.
///
/// ## Fail OPEN, deliberately
///
/// If NotchFlow is not running, the socket is missing, or the user never answers
/// within the bounded wait, the hook prints **nothing** and exits 0. Claude Code
/// then falls back to its own normal permission behaviour for that call.
///
/// That choice is not "less safe than denying" — it is *exactly the behaviour
/// the run would have had if this feature did not exist*, which is the only
/// honest default for a decoration on top of the CLI's own permission system.
/// Failing closed would let a quit app silently sabotage a long agent run the
/// user started deliberately, and hanging forever would wedge the CLI with no
/// way out and no UI to explain it. Verified: with no socket present, the run
/// proceeds under its own `--permission-mode`.
@MainActor
final class ClaudeHookBridge: ObservableObject {
    static let shared = ClaudeHookBridge()

    enum Decision { case approve, deny }

    @Published private(set) var sessionQueues: [AgentApprovalSessionQueue] = []
    @Published private(set) var isAvailable = false
    @Published private(set) var lastError: String? = nil

    private var queue = AgentApprovalQueue()
    /// The open hook connection waiting on each approval's decision.
    private var connections: [String: HookConnection] = [:]
    /// Which hook asked for each pending approval — the answer's shape differs.
    private var events: [String: ClaudeHookEvent] = [:]
    /// Pending `PermissionRequest` cards that came from a run NotchFlow
    /// launched in auto mode. They have no terminal to hand back to.
    private var launchedPermissionIDs = Set<String>()
    private var listenFD: Int32 = -1
    private var listenerThread: Thread?

    /// How long the hook process waits for a decision before giving up and
    /// failing open. Long enough that a user who wandered off for a coffee still
    /// finds a live card; short enough that a forgotten prompt cannot pin a hook
    /// process (and the agent run behind it) forever.
    static let decisionTimeout: TimeInterval = 300

    /// The tools gated by the hook. Deliberately only the ones that execute,
    /// mutate, or leave the machine (network): a card for every in-project
    /// `Read`/`Glob`/`Grep` would be unusable, and unusable prompts are how
    /// people learn to click Approve without reading. `WebFetch`/`WebSearch`
    /// reach the network on the user's behalf, which is exactly the class of
    /// action this bridge exists to surface — leaving them ungated meant a
    /// NotchFlow-launched Claude run could fetch/search without ever asking.
    /// `Read` is gated too, but only actually surfaces a card for a path
    /// outside the session's working directory (see `enqueue`) — the same
    /// case Claude's own permission system singles out (a pasted image lands
    /// in a temp directory, not the project), so that prompt now reaches the
    /// notch instead of the terminal, while an ordinary in-project read stays
    /// silent. Verified that `matcher` takes a regex in 2.1.226, so one entry
    /// covers all seven.
    static let gatedTools = ["Bash", "Edit", "Write", "NotebookEdit", "WebFetch", "WebSearch", "Read"]

    var hasPendingApprovals: Bool { !sessionQueues.isEmpty }

    private init() {}

    // MARK: - Paths

    private static var hookDirectory: URL? {
        AppSupportPaths.appDirectory?.appendingPathComponent("ClaudeHook", isDirectory: true)
    }

    /// The socket lives directly under the app directory (not the hook
    /// subdirectory) purely to keep the path short: `sockaddr_un.sun_path` is
    /// 104 bytes on macOS, and a long home directory eats into that.
    private static var socketURL: URL? {
        AppSupportPaths.appDirectory?.appendingPathComponent("claude-approvals.sock")
    }

    private static var scriptURL: URL? {
        hookDirectory?.appendingPathComponent("notchflow-approval-hook.py")
    }

    private static var settingsURL: URL? {
        hookDirectory?.appendingPathComponent("settings.json")
    }

    /// The settings for a NotchFlow-launched run in Claude's auto mode: no
    /// `PreToolUse` gate (auto mode's own classifier reviews each call), only
    /// a `PermissionRequest` hook for the calls auto mode would still ask
    /// about, plus the goal lifecycle markers.
    private static var autoSettingsURL: URL? {
        hookDirectory?.appendingPathComponent("settings-auto.json")
    }

    // MARK: - Lifecycle

    /// Generates the hook artifacts and starts listening. Idempotent — safe to
    /// call from app launch and again from every spawn.
    func startIfNeeded() {
        guard LicenseService.shared.state.allowsProductServices else { return }
        guard listenFD < 0 else { return }
        guard let socketURL = Self.socketURL, let scriptURL = Self.scriptURL,
              let settingsURL = Self.settingsURL, let autoSettingsURL = Self.autoSettingsURL,
              let hookDirectory = Self.hookDirectory else {
            lastError = "Application Support is unavailable"
            return
        }
        do {
            try FileManager.default.createDirectory(at: hookDirectory,
                                                    withIntermediateDirectories: true)
            try Self.writeScript(to: scriptURL, socketPath: socketURL.path)
            try Self.writeSettings(to: settingsURL, scriptPath: scriptURL.path)
            try Self.writeSettings(to: autoSettingsURL, scriptPath: scriptURL.path, autoMode: true)
            // The user's own settings file is edited only with their consent,
            // and never pointed at a Python that would open an install dialog.
            if CodexTerminalHookBridge.resolveTerminalHookConsent() == .allowed,
               PythonRuntime.isAvailable {
                Self.ensureGlobalPermissionHook(scriptPath: scriptURL.path)
            }
            listenFD = try Self.bindListener(at: socketURL.path)
        } catch {
            lastError = error.localizedDescription
            return
        }

        let fd = listenFD
        // A thread per connection rather than a dispatch source: each one spends
        // its life parked in a blocking `read`, which is exactly what a GCD queue
        // must never be used for. There is one per *pending approval card*, so
        // the count is bounded by what a human can be looking at.
        let thread = Thread { [self] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 {
                    if errno == EINTR { continue }
                    break   // listener closed
                }
                let connection = HookConnection(fd: client)
                let worker = Thread { Self.serve(connection, bridge: self) }
                worker.name = "com.notchflow.claude-approval"
                worker.stackSize = 256 * 1024
                worker.start()
            }
        }
        thread.name = "com.notchflow.claude-approvals"
        thread.start()
        listenerThread = thread
        isAvailable = true
        lastError = nil
    }

    func shutdownForLicenseBlock() {
        if listenFD >= 0 {
            shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
            listenFD = -1
        }
        if let socketURL = Self.socketURL { unlink(socketURL.path) }
        connections.values.forEach { $0.close() }
        connections.removeAll()
        events.removeAll()
        launchedPermissionIDs.removeAll()
        queue = AgentApprovalQueue()
        publishQueue()
        listenerThread = nil
        isAvailable = false
    }

    /// The flags a NotchFlow-launched `claude` invocation needs for its tool
    /// calls to reach the notch. Empty when the listener could not start, with
    /// the reason in `lastError`; the launcher then refuses the run (APR-09),
    /// because a run whose tools are pre-authorized must not start ungated.
    ///
    /// `autoMode` picks the settings for a run started in Claude's auto mode
    /// (see `autoSettingsURL`).
    func launchArguments(autoMode: Bool = false) -> [String] {
        startIfNeeded()
        // Without the Command Line Tools `/usr/bin/python3` is a stub that opens
        // an install dialog and exits, so every gated call would show the dialog
        // and then run unasked (APR-12). Refuse the gate, which refuses the run.
        guard PythonRuntime.isAvailable else {
            lastError = "Python 3 is not available. Install the Xcode Command Line Tools (xcode-select --install)"
            return []
        }
        guard isAvailable, let settings = autoMode ? Self.autoSettingsURL : Self.settingsURL,
              FileManager.default.fileExists(atPath: settings.path) else { return [] }
        return ["--settings", settings.path]
    }

    /// Adds the Terminal `PermissionRequest` entry right after the user agrees,
    /// rather than at the next launch. Returns whether the entry is in
    /// `~/.claude/settings.json` afterwards.
    @discardableResult
    func installGlobalPermissionHookIfAllowed() -> Bool {
        guard TerminalHookConsent.stored() == .allowed, PythonRuntime.isAvailable,
              let scriptURL = Self.scriptURL else { return false }
        return Self.ensureGlobalPermissionHook(scriptPath: scriptURL.path)
    }

    // MARK: - Decisions

    /// Answer the head of one session's queue. Resolving here advances only that
    /// session; every other Claude session's queue is untouched.
    func decide(_ decision: Decision, for approval: AgentApproval) {
        let event = events.removeValue(forKey: approval.id) ?? .preToolUse
        launchedPermissionIDs.remove(approval.id)
        guard let connection = connections.removeValue(forKey: approval.id) else {
            // No live hook to answer (it timed out and failed open, or the run
            // was killed). Drop the card rather than leave a button that lies.
            queue.resolve(id: approval.id)
            publishQueue()
            return
        }
        let line = ClaudeHookResponse.line(for: decision == .approve ? .allow : .deny, event: event)
        if !connection.send(line: line) {
            lastError = "Could not send the Claude decision"
        }
        AgentSessionActivityStore.shared.resolveApproval(approval)
        queue.resolve(id: approval.id)
        publishQueue()
    }

    // MARK: - Connection handling

    /// Runs on the connection's own thread: read the request, hand it to the
    /// queue, then stay parked on the socket so a cancelled run (which closes it)
    /// withdraws its card instead of leaving a dead prompt on screen.
    private nonisolated static func serve(_ connection: HookConnection,
                                          bridge: ClaudeHookBridge) {
        defer { connection.close() }
        guard let line = connection.readLine() else { return }
        if let marker = AgentSessionMarker.decode(line) {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { AgentSessionActivityStore.shared.recordExternal(marker: marker) }
            }
            return
        }
        guard let request = ClaudeHookRequest.decode(line) else { return }
        // Respect auto mode. A `PreToolUse` gate in the user's settings (an
        // older NotchFlow wrote one; `ensureGlobalPermissionHook` now removes
        // it, but a running session keeps the hooks it started with) would
        // otherwise turn every call of an auto-mode session into a card. An
        // empty answer makes the hook print nothing, and Claude decides.
        if request.defersToClaude(respectsAutoMode: AgentAutoModePolicy.respectsAutoMode) {
            _ = connection.send(line: "")
            return
        }
        // A Terminal session's prompt (PermissionRequest) goes straight back to
        // that terminal when the user is away or not at this Mac (APR-11):
        // closing without an answer makes the hook print nothing, and Claude
        // Code shows its own prompt at once instead of after five minutes.
        // A run NotchFlow launched in auto mode has no terminal to hand back to.
        if request.event == .permissionRequest, !request.launchedByNotchFlow,
           TerminalPresence.handsBack(connection) { return }
        let identity = ConnectionIdentity()
        // `DispatchQueue.main.async`, not `Task { @MainActor }`: these two hops
        // MUST arrive in this order, and only the queue guarantees that. A
        // withdraw that overtook its own enqueue would strand the card.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                bridge.enqueue(request, connection: connection, identity: identity)
            }
        }
        // Blocks until the hook process exits — which it does right after it
        // reads the decision, and also if the whole run is cancelled.
        connection.waitForPeerClose()
        DispatchQueue.main.async {
            MainActor.assumeIsolated { bridge.withdraw(identity: identity) }
        }
    }

    private func enqueue(_ request: ClaudeHookRequest, connection: HookConnection,
                         identity: ConnectionIdentity) {
        // A `Read` inside the session's own working directory is the ordinary
        // case (source files, the project's own assets) — carding it would be
        // the alert-fatigue noise `gatedTools`' doc comment warns about. Only a
        // `Read` reaching outside the project (a pasted image lands in a temp
        // directory, never the project) is worth a card; answer everything
        // else immediately, same as if the hook were not watching `Read` at all.
        // PreToolUse only: a PermissionRequest is Claude Code itself asking the
        // user, so it is never answered on their behalf.
        if request.event == .preToolUse,
           request.toolName == "Read", Self.isWithinWorkingDirectory(request) {
            _ = connection.send(line: ClaudeHookResponse.line(for: .allow))
            return
        }
        // `tool_use_id` is unique per tool call, so this is normally just it. The
        // fallback covers the pathological repeat: the queue dedupes on id, and a
        // silently dropped request would park its hook until the timeout.
        let id = queue.contains(id: request.toolUseID)
            ? "\(request.toolUseID)#\(UUID().uuidString.prefix(8))"
            : request.toolUseID
        let approval = request.approval(idOverride: id)
        identity.approvalID = id
        connections[id] = connection
        events[id] = request.event
        if request.launchedByNotchFlow { launchedPermissionIDs.insert(id) }
        queue.enqueue(approval)
        AgentSessionActivityStore.shared.recordApproval(approval)
        publishQueue()
        playApprovalPing()
    }

    /// The hook process went away without a decision (timed out and failed open,
    /// or the run was cancelled). Its card is no longer answerable, so it goes —
    /// and the session it belonged to settles as Session closed rather than
    /// keeping the "needs you" marker this approval put there.
    ///
    /// Only this path records that. An answered approval is the opposite of a
    /// transport ending: the run carries straight on, so `decide` leaves the
    /// working marker `resolveApproval` restores.
    private func withdraw(identity: ConnectionIdentity) {
        guard let id = identity.approvalID,
              let approval = pendingApproval(id: id),
              connections.removeValue(forKey: id) != nil else {
            return   // already decided — the normal path
        }
        events.removeValue(forKey: id)
        launchedPermissionIDs.remove(id)
        queue.resolve(id: id)
        AgentSessionActivityStore.shared.record(marker: .transportEnded(for: approval))
        publishQueue()
    }

    /// Returns every pending Terminal (`PermissionRequest`) card to its own
    /// terminal prompt: the screen was locked or the user switched away while
    /// they waited, so no one is going to click them here. The hook sees the
    /// connection end without an answer and Claude Code asks in the terminal.
    /// Cards for runs NotchFlow launched stay: they have no terminal to ask in.
    func handBackTerminalRequests() {
        let ids = events.filter { $0.value == .permissionRequest && !launchedPermissionIDs.contains($0.key) }
            .map(\.key)
        for id in ids {
            guard let connection = connections.removeValue(forKey: id) else { continue }
            events.removeValue(forKey: id)
            connection.handBack()
            queue.resolve(id: id)
        }
        if !ids.isEmpty { publishQueue() }
    }

    /// Whether a `Read`'s target sits inside the session's own working
    /// directory. Missing data (no path, no cwd) is treated as "outside" —
    /// there is nothing to silently clear, so it takes the card path instead
    /// of guessing.
    private static func isWithinWorkingDirectory(_ request: ClaudeHookRequest) -> Bool {
        guard let filePath = request.filePath, let cwd = request.cwd else { return false }
        // Resolve links before comparing: a link inside the project that points
        // at ~/.ssh must not ride the in-project fast path.
        guard let path = resolvedPath(filePath), let directory = resolvedPath(cwd) else { return false }
        // Environment files hold secrets even when they sit inside the project.
        // Lowercased: the default APFS volume is case-insensitive, so `.ENV` is `.env`.
        if (path as NSString).lastPathComponent.lowercased().hasPrefix(".env") { return false }
        return path == directory || path.hasPrefix(directory + "/")
    }

    /// The real path of `raw`, for a file that may not exist yet (a Write).
    /// The deepest part that exists is resolved with `realpath`, so a project
    /// under a linked folder, or `/tmp` against `/private/tmp`, compares equal,
    /// and the missing remainder is appended unchanged. Nil for a dangling link:
    /// `proj/x -> ~/.ssh/new` must never count as inside the project.
    private static func resolvedPath(_ raw: String) -> String? {
        var existing = (raw as NSString).standardizingPath
        var missing: [String] = []
        // attributesOfItem does not follow a final link, so a dangling link stops here.
        while (try? FileManager.default.attributesOfItem(atPath: existing)) == nil {
            let parent = (existing as NSString).deletingLastPathComponent
            if parent == existing || parent.isEmpty { break }
            missing.insert((existing as NSString).lastPathComponent, at: 0)
            existing = parent
        }
        guard let real = realpath(existing, nil) else { return nil }
        defer { free(real) }
        return missing.reduce(String(cString: real)) { ($0 as NSString).appendingPathComponent($1) }
    }

    private func pendingApproval(id: String) -> AgentApproval? {
        queue.sessionQueues.lazy.flatMap(\.approvals).first { $0.id == id }
    }

    private func publishQueue() {
        sessionQueues = queue.sessionQueues
        AgentApprovalAttention.shared.observe(owner: "claude", queues: sessionQueues)
    }

    private func playApprovalPing() {
        AgentApprovalAttention.shared.playRequestSound()
    }

    // MARK: - Generated artifacts

    /// The hook command itself.
    ///
    /// Python 3 rather than `nc -U`: `/usr/bin/python3` ships with macOS, and
    /// netcat's behaviour with bidirectional stdio varies by build (it likes to
    /// exit on stdin EOF, which is precisely when this needs to keep reading).
    /// Every failure path here returns without printing — see "fail open".
    private static func writeScript(to url: URL, socketPath: String) throws {
        let script = """
        #!/usr/bin/env python3
        # Generated by NotchFlow. Do not edit — it is rewritten on every launch.
        #
        # Claude Code approval and goal-lifecycle hook. PreToolUse asks the
        # running NotchFlow app for a decision; lifecycle invocations only send
        # a marker and exit successfully.
        #
        # If NotchFlow is not listening at all, this prints nothing and exits 0,
        # which leaves Claude Code's own permission behaviour in charge: a quit app
        # must not break a run the user deliberately started. A request that WAS
        # delivered and then never answered is different. For the runs NotchFlow
        # launched it is denied, because their tools are pre-authorized and silence
        # would otherwise run the command (see `unanswered`).
        import json
        import socket
        import sys

        SOCKET_PATH = \(pythonLiteral(socketPath))
        TIMEOUT_SECONDS = \(Int(decisionTimeout))

        def send_marker(payload, kind):
            marker = {"source": "claude", "session_id": payload.get("session_id", ""),
                      "cwd": payload.get("cwd", ""), "detail": payload.get("task_subject")
                          or payload.get("task_description") or "", "action": "marker", "kind": kind}
            if not marker["session_id"]:
                return
            client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            client.settimeout(3)
            try:
                client.connect(SOCKET_PATH)
                client.sendall((json.dumps(marker, separators=(",", ":")) + "\\n").encode("utf-8"))
            except Exception:
                pass
            finally:
                try:
                    client.close()
                except Exception:
                    pass

        DENY_UNANSWERED = json.dumps({"hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": "NotchFlow showed this request and got no answer, so it was not approved."}},
            separators=(",", ":"))

        def unanswered(action):
            # Silence is a "no" for the runs NotchFlow launched: their tools are
            # pre-authorized, so printing nothing here would let the command run.
            # Terminal sessions ("permission") keep Claude Code's own prompt instead.
            if action == "approval":
                sys.stdout.write(DENY_UNANSWERED + "\\n")

        def main():
            raw = sys.stdin.read()
            try:
                payload = json.loads(raw)
            except Exception:
                return
            action = sys.argv[1] if len(sys.argv) > 1 else "approval"
            if action in ("goal_set", "goal_completed"):
                send_marker(payload, action)
                return
            if action == "launched":
                # A NotchFlow-launched run in auto mode: the app shows the card
                # and never hands it back to a terminal (there is none).
                payload["notchflow_launched"] = True
            client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            client.settimeout(TIMEOUT_SECONDS)
            sent = False
            try:
                client.connect(SOCKET_PATH)
                # One compact line in: the app reads up to the newline, and JSON
                # escaping guarantees the payload contains no raw newline itself.
                client.sendall((json.dumps(payload, separators=(",", ":")) + "\\n").encode("utf-8"))
                sent = True
                buffer = b""
                while b"\\n" not in buffer:
                    chunk = client.recv(4096)
                    if not chunk:
                        unanswered(action)
                        return          # app went away mid-decision
                    buffer += chunk
                decision = buffer.split(b"\\n", 1)[0].decode("utf-8").strip()
            except Exception:
                if sent:
                    unanswered(action)  # asked, and nobody answered in time
                return                  # no socket or refused: fail open
            finally:
                try:
                    client.close()
                except Exception:
                    pass
            if decision:
                sys.stdout.write(decision + "\\n")

        main()

        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    /// The app-owned settings file. Passed with `--settings`, which Claude Code
    /// merges *on top of* the user's own configuration rather than replacing it —
    /// so this adds the hook without touching `~/.claude/settings.json`.
    ///
    /// `timeout` is explicit and generous: the hook is waiting on a human, and
    /// the default hook timeout is far shorter than that. It is set a little
    /// above the script's own wait so the script always gets to fail open itself
    /// rather than being killed mid-read.
    ///
    /// With `autoMode`, the `PreToolUse` gate is left out: Claude's auto-mode
    /// classifier reviews every call, and a hook answering first would take
    /// that decision over. Only a `PermissionRequest` hook stays, for the calls
    /// auto mode would still ask a person about; a headless run cannot ask,
    /// so those reach the notch and silence there is a deny.
    private static func writeSettings(to url: URL, scriptPath: String, autoMode: Bool = false) throws {
        let command = "/usr/bin/python3 \(shellSingleQuoted(scriptPath))"
        var hooks: [String: Any] = [
            "TaskCreated": [["hooks": [[
                "type": "command", "command": command + " goal_set"
            ]]]],
            "TaskCompleted": [["hooks": [[
                "type": "command", "command": command + " goal_completed"
            ]]]]
        ]
        if autoMode {
            hooks["PermissionRequest"] = [[
                "matcher": "*",
                "hooks": [[
                    "type": "command",
                    "command": command + " launched",
                    "timeout": Int(decisionTimeout) + 10
                ]]
            ]]
        } else {
            hooks["PreToolUse"] = [[
                "matcher": gatedTools.joined(separator: "|"),
                "hooks": [[
                    "type": "command",
                    "command": command,
                    "timeout": Int(decisionTimeout) + 10
                ]]
            ]]
        }
        let settings: [String: Any] = ["hooks": hooks]
        let data = try JSONSerialization.data(
            withJSONObject: settings,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: url, options: .atomic)
    }

    /// Routes permission prompts from **every** Claude Code session — including
    /// one started by hand in Terminal — to the notch.
    ///
    /// The app-owned `--settings` file only reaches runs NotchFlow launches, and
    /// its `PreToolUse` gate covers a fixed tool list; anything else (an MCP
    /// tool asking to drive the computer, a session started in a terminal)
    /// still prompted in the terminal. Claude Code's `PermissionRequest` hook
    /// fires exactly when it is about to show its own dialog, for any tool, so
    /// one entry in the user's `~/.claude/settings.json` covers all of it —
    /// the same wiring `CodexTerminalHookBridge` keeps in `~/.codex/hooks.json`.
    ///
    /// Additive and careful with a file the user owns:
    ///  - every other key, event and hook is kept as it is;
    ///  - nothing is written when the entry is already there, when Claude Code
    ///    is not installed (`~/.claude` absent), or when the existing file does
    ///    not parse — a settings file we cannot read is never replaced;
    ///  - the first modification keeps a copy beside it
    ///    (`settings.notchflow-backup.json`);
    ///  - an older NotchFlow `PermissionRequest` entry (a moved script path) is
    ///    replaced rather than left to fail;
    ///  - an older NotchFlow global `PreToolUse` gate is removed: it took every
    ///    call of every Terminal session, auto mode included
    ///    (`NotchFlowHookEntries.removingLegacyClaudePreToolUseGate`);
    ///  - the lifecycle entries (`NotchFlowHookEntries.claudeLifecycleHooks`)
    ///    are added beside it, so a Terminal session's question, plan, idle and
    ///    done reach the notch. They only report; none of them decides anything.
    /// Fail-open still holds: with NotchFlow quit or Agentic mode off, the
    /// socket is gone, the script prints nothing, and Claude shows its own prompt.
    /// Returns whether the entry is in the file afterwards (already there, or
    /// written now).
    @discardableResult
    private static func ensureGlobalPermissionHook(scriptPath: String) -> Bool {
        let fileManager = FileManager.default
        let claudeDirectory = fileManager.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: claudeDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return false }
        // Follow a dotfiles symlink so the atomic write replaces the real file.
        let url = claudeDirectory.appendingPathComponent("settings.json").resolvingSymlinksInPath()

        var configuration: [String: Any] = [:]
        var original: Data?
        if fileManager.fileExists(atPath: url.path) {
            guard let data = try? Data(contentsOf: url),
                  let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return false }
            configuration = parsed
            original = data
        }

        let legacy = NotchFlowHookEntries.removingLegacyClaudePreToolUseGate(from: configuration)
        configuration = legacy.value

        // The lifecycle markers (question, plan, idle, done) for Terminal
        // sessions. `CodexTerminalHookBridge.ensureGlobalHookInstalled` writes
        // the script they run; each command is a no-op until it exists.
        let lifecycleScript = claudeDirectory.appendingPathComponent("notchflow/notchflow-hook.py").path
        let lifecycle = NotchFlowHookEntries.ensuringClaudeLifecycleHooks(
            in: configuration, scriptPath: lifecycleScript)
        configuration = lifecycle.value

        // Guarded by a file test: if NotchFlow and its support folder are removed,
        // a bare `python3 <missing file>` exits 2, which Claude Code reads as a
        // blocking hook error. The guard makes a missing script a silent no-op.
        // `xcode-select -p` fails when no developer tools are installed, which
        // is exactly when `/usr/bin/python3` would open an install dialog on
        // every prompt (APR-12); then the hook does nothing and Claude asks in
        // the terminal as it would without NotchFlow.
        let quotedScript = shellSingleQuoted(scriptPath)
        let command = "if [ -f \(quotedScript) ] && /usr/bin/xcode-select -p >/dev/null 2>&1; then /usr/bin/python3 \(quotedScript) permission; fi"
        var hooks = configuration["hooks"] as? [String: Any] ?? [:]
        var groups = hooks["PermissionRequest"] as? [Any] ?? []
        func commands(_ group: Any) -> [String] {
            ((group as? [String: Any])?["hooks"] as? [Any] ?? [])
                .compactMap { ($0 as? [String: Any])?["command"] as? String }
        }
        let permissionHookPresent = groups.contains(where: { commands($0).contains(command) })
        if permissionHookPresent && legacy.removed == 0 && lifecycle.added == 0 { return true }
        if !permissionHookPresent {
            // Our own entry from a previous script location — superseded, not kept.
            groups.removeAll { group in
                commands(group).contains { $0.contains("NotchFlow/ClaudeHook/") && $0.contains(" permission") }
            }
            groups.append([
                "matcher": "*",
                "hooks": [[
                    "type": "command",
                    "command": command,
                    "timeout": Int(decisionTimeout) + 10
                ]]
            ])
            hooks["PermissionRequest"] = groups
            configuration["hooks"] = hooks
        }

        guard JSONSerialization.isValidJSONObject(configuration),
              let data = try? JSONSerialization.data(
                withJSONObject: configuration,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return false }
        if let original {
            let backup = url.deletingLastPathComponent().appendingPathComponent("settings.notchflow-backup.json")
            if !fileManager.fileExists(atPath: backup.path) {
                try? original.write(to: backup, options: .atomic)
            }
        }
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    /// A Python string literal. JSON string syntax is a subset of Python's, so
    /// the encoder does the escaping — but `.withoutEscapingSlashes` is
    /// load-bearing, not cosmetic: JSON's optional `\/` is NOT a Python escape,
    /// and Python leaves an unrecognized escape in the string verbatim, so a
    /// path would come out as `\/Users\/…` and never connect.
    private static func pythonLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value],
                                                     options: [.withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else { return "\"\"" }
        return String(text.dropFirst().dropLast())   // strip the array brackets
    }

    /// The hook `command` is run through a shell, and the path contains
    /// "Application Support".
    private static func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Socket

    enum SocketError: LocalizedError {
        case pathTooLong(Int)
        case failed(String, Int32)

        var errorDescription: String? {
            switch self {
            case .pathTooLong(let limit):
                return "The approval socket path is longer than \(limit) bytes"
            case .failed(let call, let code):
                return "\(call) failed (\(String(cString: strerror(code))))"
            }
        }
    }

    private static func bindListener(at path: String) throws -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let bytes = Array(path.utf8)
        guard bytes.count < capacity else { throw SocketError.pathTooLong(capacity - 1) }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.failed("socket", errno) }

        // A socket file survives a crash and would make bind fail with EADDRINUSE
        // forever. Nothing else owns this name, so removing it is safe.
        unlink(path)

        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            close(fd)
            throw SocketError.failed("bind", code)
        }
        // Only this user may put an approval card on this user's screen.
        chmod(path, 0o600)
        guard listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            unlink(path)
            throw SocketError.failed("listen", code)
        }
        return fd
    }
}

/// A stable handle on one connection's place in the queue, so the connection's
/// thread can withdraw the right card on EOF without reaching into main-actor
/// state. Written once on the main actor, read once on the main actor.
private final class ConnectionIdentity: @unchecked Sendable {
    var approvalID: String?
}

/// One accepted hook connection.
///
/// The fd is closed by exactly one owner — the connection's own thread, after it
/// observes EOF. `send` therefore never closes: it writes the decision and shuts
/// down the write side, which is what gives the reader its EOF. Any other split
/// risks the main actor closing an fd number the kernel has already handed to a
/// different socket.
final class HookConnection: @unchecked Sendable {
    private let lock = NSLock()
    private let fd: Int32
    private var closed = false

    init(fd: Int32) { self.fd = fd }

    /// Read one newline-terminated line. Blocking; nil on EOF or error.
    func readLine(limit: Int = 64 << 20) -> Data? {
        var buffer = Data()
        var byte = [UInt8](repeating: 0, count: 4096)
        while buffer.count < limit {
            let n = read(fd, &byte, byte.count)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { return nil }
            buffer.append(contentsOf: byte[0..<n])
            if let newline = buffer.firstIndex(of: 0x0A) {
                return buffer.prefix(upTo: newline)
            }
        }
        return nil
    }

    /// Blocks until the peer closes the connection.
    func waitForPeerClose() {
        var scratch = [UInt8](repeating: 0, count: 256)
        while true {
            let n = read(fd, &scratch, scratch.count)
            if n == 0 { return }
            if n < 0 && errno != EINTR { return }
        }
    }

    /// Write the decision line and signal end-of-stream, so the hook's read
    /// returns immediately instead of waiting out its timeout.
    func send(line: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return false }
        let payload = Array((line + "\n").utf8)
        var offset = 0
        while offset < payload.count {
            let n = payload.withUnsafeBytes { raw -> Int in
                write(fd, raw.baseAddress!.advanced(by: offset), payload.count - offset)
            }
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                shutdown(fd, SHUT_RDWR)
                return false
            }
            offset += n
        }
        shutdown(fd, SHUT_WR)
        return true
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        Darwin.close(fd)
    }

    /// End the conversation without an answer, so the hook falls back to the
    /// CLI's own prompt. Shuts the socket down rather than closing it: the
    /// connection's own thread still owns the fd (see the type comment).
    func handBack() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        shutdown(fd, SHUT_RDWR)
    }

    /// The process on the other end (the hook), from the kernel.
    func peerProcessID() -> pid_t? {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return nil }
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid > 0 else { return nil }
        return pid
    }
}

/// Whether anyone can see and answer a Terminal approval on this Mac right
/// now. See `TerminalApprovalRouting` for the rules; this is the part that asks
/// the system.
enum TerminalPresence {
    /// True when the request on `connection` should go back to its terminal.
    /// Safe off the main thread: it reads the session dictionary and walks the
    /// hook's process ancestry with `sysctl`, nothing else.
    static func handsBack(_ connection: HookConnection) -> Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
        let screenLocked = (session["CGSSessionScreenIsLocked"] as? Bool) ?? false
        // Missing key: assume on console rather than refuse every card.
        let onConsole = (session["kCGSSessionOnConsoleKey"] as? Bool) ?? true
        let remote = connection.peerProcessID().map {
            TerminalApprovalRouting.hasRemoteLoginAncestor(pid: $0, lookup: processInfo)
        } ?? false
        return TerminalApprovalRouting.handsBackToTerminal(screenLocked: screenLocked,
                                                           onConsole: onConsole, remote: remote)
    }

    private static func processInfo(_ pid: Int32) -> (name: String, parent: Int32)? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let name = withUnsafeBytes(of: info.kp_proc.p_comm) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return (name, info.kp_eproc.e_ppid)
    }
}

/// Whether `/usr/bin/python3` is a real interpreter rather than the stub that
/// opens the "install the command line developer tools" dialog. The hooks are
/// Python, so without it NotchFlow must not point anything at them.
@MainActor
enum PythonRuntime {
    private static var confirmed = false

    /// Rechecked until it is true once, so installing the tools while the app
    /// runs is picked up without a relaunch.
    static var isAvailable: Bool {
        if confirmed { return true }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        process.arguments = ["-p"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return false }
        let directory = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        confirmed = FileManager.default.isExecutableFile(atPath: directory + "/usr/bin/python3")
        return confirmed
    }
}

/// The approval surface's shared input and sound state, fed by all three
/// transports (Codex app-server, Terminal hooks, Claude hook).
///
/// Shared because the hazards are about the screen, not one transport: a Codex
/// card arriving above the Claude cards moves them under the pointer just as
/// much as the next Claude card does, and three transports pinging for the same
/// burst of sub-agent requests is still one burst. See `ApprovalInputGate` and
/// `ApprovalSoundLimiter` for the rules.
@MainActor
final class AgentApprovalAttention {
    static let shared = AgentApprovalAttention()

    private var gate = ApprovalInputGate()
    private var sound = ApprovalSoundLimiter()
    private var awayObservers: [NSObjectProtocol] = []

    private init() {
        // Terminal cards waiting when the user locks the screen or switches to
        // another login go back to their terminals (APR-11). Registered here,
        // which the first card to arrive brings into being.
        let handBack: @Sendable (Notification) -> Void = { _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    ClaudeHookBridge.shared.handBackTerminalRequests()
                    CodexTerminalHookBridge.shared.handBackTerminalRequests()
                }
            }
        }
        awayObservers.append(DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: nil, using: handBack))
        awayObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: nil, using: handBack))
    }

    /// Monotonic: a wall-clock change must neither unlock the buttons early nor
    /// leave them dead until the clock catches up.
    private var now: Date { Date(timeIntervalSinceReferenceDate: ProcessInfo.processInfo.systemUptime) }

    /// Called by each bridge whenever it publishes its queue.
    func observe(owner: String, queues: [AgentApprovalSessionQueue]) {
        gate.observe(owner: owner, visibleIDs: queues.map(\.current.id), now: now)
    }

    /// The cards were just put on screen (the panel opened, or the Agent tab
    /// was selected), so whatever the pointer was doing was not aimed at them.
    func surfaceAppeared() {
        gate.surfaceAppeared(now: now)
    }

    /// Whether an Approve or Deny press right now is allowed to decide.
    func acceptsInput() -> Bool {
        gate.acceptsInput(now: now)
    }

    /// The one approval sound, behind the user's setting and the rate limit.
    func playRequestSound() {
        guard sound.shouldPlay(enabled: ApprovalSoundPolicy.isEnabled, now: now) else { return }
        NSSound(named: NSSound.Name("Ping"))?.play()
    }
}
