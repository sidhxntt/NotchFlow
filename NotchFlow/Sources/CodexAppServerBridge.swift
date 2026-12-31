import Foundation
import AppKit

/// Owns the Codex app-server connection used by NotchFlow-launched Codex turns.
/// App-server delivers approval callbacks to its owning client connection, which
/// lets this bridge make a user-selected decision directly from the notch.
@MainActor
final class CodexAppServerBridge: ObservableObject {
    static let shared = CodexAppServerBridge()

    enum Decision { case approve, deny }

    @Published private(set) var sessionQueues: [CodexApprovalSessionQueue] = []
    @Published private(set) var isAvailable = false
    @Published private(set) var lastError: String? = nil

    private var queue = CodexApprovalQueue()
    private var process: Process?
    private var input: FileHandle?
    private var outputBuffer = Data()
    private var nextRequestID = 1
    /// JSON-RPC preserves the original id's type; retain it rather than inventing
    /// an unsafe terminal/PTY route for a decision.
    private var callbackIDs: [String: Any] = [:]
    /// Which app-server method raised each approval. The three approval methods
    /// do NOT share a response shape, so the decision cannot be written without
    /// knowing which one is being answered.
    private var approvalMethods: [String: String] = [:]
    /// For `item/permissions/requestApproval` only: the profile Codex asked for,
    /// echoed back verbatim on approve so the grant is exactly what was shown —
    /// never broader.
    private var requestedPermissions: [String: [String: Any]] = [:]
    private var responseHandlers: [Int: ([String: Any]) -> Void] = [:]
    /// Message deltas per thread, with the item id they belong to, so the task
    /// can tell one long message from two separate ones.
    private var textHandlers: [String: (_ delta: String, _ itemID: String?) -> Void] = [:]
    /// `item/started` / `item/completed` per thread: the work trail.
    private var itemHandlers: [String: (CodexAppServerItem) -> Void] = [:]
    /// Turn completion per thread: success, and the reason when it failed.
    private var completionHandlers: [String: (_ success: Bool, _ reason: String?) -> Void] = [:]
    /// The turn currently running on each thread, from the `turn/start`
    /// response. `turn/interrupt` needs it to stop that turn.
    private var activeTurnIDs: [String: String] = [:]
    /// Threads the user stopped before their turn id arrived. The interrupt is
    /// sent as soon as the `turn/start` response or `turn/started` supplies it.
    private var pendingInterrupts: Set<String> = []
    /// Threads this app-server process started or resumed. A process that was
    /// restarted (a crash, Agentic mode off and on) has not loaded the threads
    /// of settled tasks, and `turn/start` on one fails with "thread not found"
    /// until `thread/resume` loads it.
    private var loadedThreads: Set<String> = []
    /// Threads whose `thread/resume` is in flight. Stopping the task removes
    /// the thread, so the resume does not go on to start a turn.
    private var resumingThreads: Set<String> = []
    /// The turn interrupted on each thread, until its `turn/completed` arrives.
    /// A new turn on that thread waits for it (`turnsAwaitingInterrupt`): the
    /// interrupted turn's late completion must not settle the new one.
    private var interruptedTurns: [String: String] = [:]
    /// A turn sent while its thread's previous turn was still being
    /// interrupted, started once that turn has completed.
    private var turnsAwaitingInterrupt: [String: (start: () -> Void, fail: (String?) -> Void)] = [:]
    private var hierarchyObservation: UUID?

    var hasPendingApprovals: Bool { !sessionQueues.isEmpty }

    private init() {
        hierarchyObservation = AgentSessionActivityStore.shared.observeCodexHierarchy { [weak self] hierarchy in
            self?.queue.regroup(using: hierarchy)
            self?.publishQueue()
        }
    }

    /// Starts a durable app-server once. Reused turns retain the same approval
    /// callback transport, allowing multiple Codex threads to queue independently.
    func startIfNeeded() {
        guard LicenseService.shared.state.allowsProductServices else { return }
        guard process == nil else { return }
        guard let binary = CodexCLIService.resolveBinary() else {
            lastError = "Codex is not available"
            return
        }
        let child = ShellEnvironment.makeProcess(binary, ["app-server", "--stdio"])
        let stdin = Pipe(), stdout = Pipe()
        child.standardInput = stdin
        child.standardOutput = stdout
        // Nothing reads the app-server's stderr. A pipe nobody drains fills at
        // about 64 KB and then blocks the child, which hangs every Codex task.
        child.standardError = FileHandle.nullDevice
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            // Empty data is end of file: the app-server exited. Left installed,
            // the handler fires again at once with no data, forever, and spins a
            // CPU core until NotchFlow quits.
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            Task { @MainActor in self?.ingest(data) }
        }
        child.terminationHandler = { [weak self] _ in
            Task { @MainActor in self?.didTerminate() }
        }
        do {
            try child.run()
            process = child
            input = stdin.fileHandleForWriting
            isAvailable = true
            lastError = nil
            sendRequest(method: "initialize", params: [
                "clientInfo": ["name": "NotchFlow", "title": "NotchFlow", "version": "1.0"],
                "capabilities": ["experimentalApi": true, "requestAttestation": false]
            ]) { _ in }
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Starts a Codex thread whose approvals are deliberately reviewed by this
    /// app. External Terminal sessions are never impersonated or auto-approved.
    func startTurn(folder: URL, prompt: String, model: String? = nil,
                   effort: AgentEffort? = nil,
                   onThreadStarted: @escaping (String) -> Bool = { _ in true },
                   onText: @escaping (String, String?) -> Void = { _, _ in },
                   onItem: @escaping (CodexAppServerItem) -> Void = { _ in },
                   onFinished: @escaping (Bool, String?) -> Void = { _, _ in }) {
        guard LicenseService.shared.state.allowsProductServices else {
            onFinished(false, nil)
            return
        }
        startIfNeeded()
        guard process != nil else { onFinished(false, lastError); return }
        var threadParams = Self.threadPolicy(folder: folder)
        if let model { threadParams["model"] = model }
        let requested = sendRequest(method: "thread/start", params: threadParams) { [weak self] result in
            guard let response = result["result"] as? [String: Any],
                  let thread = response["thread"] as? [String: Any],
                  let id = thread["id"] as? String else {
                self?.lastError = "Codex could not start a task"
                onFinished(false, Self.errorMessage(in: result))
                return
            }
            self?.loadedThreads.insert(id)
            // False means the task was stopped while the thread was opening:
            // do not start a turn nobody is waiting for.
            guard onThreadStarted(id) else { return }
            self?.sendTurn(threadID: id, prompt: prompt, effort: effort,
                           onText: onText, onItem: onItem, onFinished: onFinished)
        }
        if !requested { onFinished(false, lastError) }
    }

    /// The thread settings every NotchFlow Codex thread runs under, on
    /// `thread/start` and again on `thread/resume`.
    private static func threadPolicy(folder: URL?) -> [String: Any] {
        var params: [String: Any] = [
            "approvalPolicy": "on-request",
            // Respect auto mode (`AgentAutoModePolicy`): Codex's own reviewer
            // agent (auto-review) decides approvals instead of the notch. Off:
            // every approval is a card here. Read once per thread, so a change
            // applies from the next task.
            "approvalsReviewer": AgentAutoModePolicy.respectsAutoMode ? "auto_review" : "user",
            // Explicit, not inherited: without it the user's own config.toml
            // decides, and a `danger-full-access` default there would hand a
            // NotchFlow task the whole disk. `workspace-write` is what the
            // `codex exec` path passes too (`-s workspace-write`): edits inside
            // the folder, network off, anything else goes through an approval.
            // Field name and values from the app-server schema
            // (`ThreadStartParams.sandbox: SandboxMode`).
            "sandbox": "workspace-write"
        ]
        if let folder { params["cwd"] = folder.path }
        return params
    }

    /// Continue a task's thread. It deliberately preserves its callback
    /// transport, so a second or third task round still routes every requested
    /// permission to the Agent tab. A thread this process has not loaded (the
    /// app-server was restarted since the task's last round) is resumed first,
    /// under the same settings it started with.
    func continueTurn(threadID: String, folder: URL? = nil, prompt: String,
                      effort: AgentEffort? = nil,
                      onText: @escaping (String, String?) -> Void,
                      onItem: @escaping (CodexAppServerItem) -> Void = { _ in },
                      onFinished: @escaping (Bool, String?) -> Void) {
        guard LicenseService.shared.state.allowsProductServices else {
            onFinished(false, nil)
            return
        }
        startIfNeeded()
        guard process != nil else { onFinished(false, lastError); return }
        guard !loadedThreads.contains(threadID) else {
            sendTurn(threadID: threadID, prompt: prompt, effort: effort,
                     onText: onText, onItem: onItem, onFinished: onFinished)
            return
        }
        var params = Self.threadPolicy(folder: folder)
        params["threadId"] = threadID
        params["excludeTurns"] = true
        resumingThreads.insert(threadID)
        let requested = sendRequest(method: "thread/resume", params: params) { [weak self] result in
            guard let self else { return }
            // Removed by Stop while the resume was in flight: start nothing.
            guard self.resumingThreads.remove(threadID) != nil else { return }
            guard result["result"] is [String: Any] else {
                onFinished(false, Self.errorMessage(in: result))
                return
            }
            self.loadedThreads.insert(threadID)
            self.sendTurn(threadID: threadID, prompt: prompt, effort: effort,
                          onText: onText, onItem: onItem, onFinished: onFinished)
        }
        if !requested {
            resumingThreads.remove(threadID)
            onFinished(false, lastError)
        }
    }

    private func sendTurn(threadID: String, prompt: String, effort: AgentEffort?,
                          onText: @escaping (String, String?) -> Void,
                          onItem: @escaping (CodexAppServerItem) -> Void,
                          onFinished: @escaping (Bool, String?) -> Void) {
        // The thread's previous turn is still being interrupted (an interrupt
        // from the notch, or Stop then a quick follow-up): start this one when
        // that turn has completed, so its completion cannot settle this turn.
        if interruptedTurns[threadID] != nil || pendingInterrupts.contains(threadID) {
            turnsAwaitingInterrupt[threadID] = (
                start: { [weak self] in
                    self?.sendTurn(threadID: threadID, prompt: prompt, effort: effort,
                                   onText: onText, onItem: onItem, onFinished: onFinished)
                },
                fail: { reason in onFinished(false, reason) })
            return
        }
        textHandlers[threadID] = onText
        itemHandlers[threadID] = onItem
        completionHandlers[threadID] = onFinished
        var turn: [String: Any] = [
            "threadId": threadID,
            "input": [["type": "text", "text": prompt, "text_elements": []]]
        ]
        if let effort { turn["effort"] = effort.rawValue }
        let sent = sendRequest(method: "turn/start", params: turn) { [weak self] response in
            if let result = response["result"] as? [String: Any],
               let started = result["turn"] as? [String: Any],
               let turnID = started["id"] as? String {
                self?.recordTurn(threadID: threadID, turnID: turnID)
            } else if response["error"] != nil {
                guard let self else { return }
                // Stopped before its id arrived: there is no turn to wait for,
                // so a turn sent after the stop can start now.
                if self.pendingInterrupts.remove(threadID) != nil {
                    self.releaseInterruptedThread(threadID)
                }
                // The server refused the turn (retired model, expired sign-in):
                // settle it instead of leaving the task running forever.
                self.textHandlers.removeValue(forKey: threadID)
                self.itemHandlers.removeValue(forKey: threadID)
                self.completionHandlers.removeValue(forKey: threadID)?(
                    false, Self.errorMessage(in: response))
            }
        }
        if !sent {
            textHandlers.removeValue(forKey: threadID)
            itemHandlers.removeValue(forKey: threadID)
            completionHandlers.removeValue(forKey: threadID)?(false, lastError)
        }
    }

    /// The JSON-RPC error's own message, so a refused request reaches the task
    /// card as the server worded it ("model not found", "not signed in").
    private static func errorMessage(in response: [String: Any]) -> String? {
        let message = ((response["error"] as? [String: Any])?["message"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return message?.isEmpty == false ? message : nil
    }

    /// Ask the app-server to stop the turn running on `threadID`. Best effort:
    /// the caller settles the task locally either way.
    @discardableResult
    func interruptTurn(threadID: String) -> Bool {
        // A resume or a turn still waiting to start has nothing running yet:
        // dropping it is the whole stop.
        if resumingThreads.remove(threadID) != nil { return true }
        if turnsAwaitingInterrupt.removeValue(forKey: threadID) != nil { return true }
        guard let turnID = activeTurnIDs[threadID] else {
            // Stopped before the turn id arrived: interrupt as soon as it does,
            // or the turn keeps running on the server with nobody watching it.
            pendingInterrupts.insert(threadID)
            return true
        }
        return sendInterrupt(threadID: threadID, turnID: turnID)
    }

    /// Whether `threadID` has a turn running whose id is known, which is what
    /// stopping it and starting another in its place needs (`AgentTaskManager.interrupt`).
    func hasActiveTurn(threadID: String) -> Bool {
        activeTurnIDs[threadID] != nil
    }

    private func recordTurn(threadID: String, turnID: String) {
        // A late `turn/started` for a turn already interrupted.
        if interruptedTurns[threadID] == turnID { return }
        if pendingInterrupts.remove(threadID) != nil {
            sendInterrupt(threadID: threadID, turnID: turnID)
            return
        }
        activeTurnIDs[threadID] = turnID
    }

    @discardableResult
    private func sendInterrupt(threadID: String, turnID: String) -> Bool {
        interruptedTurns[threadID] = turnID
        let sent = sendRequest(method: "turn/interrupt",
                               params: ["threadId": threadID, "turnId": turnID]) { _ in }
        guard sent else {
            releaseInterruptedThread(threadID)
            return false
        }
        // The interrupted turn reports `turn/completed`; if that never comes,
        // a turn waiting behind it starts anyway after a short wait.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard let self, self.interruptedTurns[threadID] == turnID else { return }
            self.releaseInterruptedThread(threadID)
        }
        return true
    }

    /// The interrupted turn on `threadID` is over: start the turn waiting on it.
    private func releaseInterruptedThread(_ threadID: String) {
        interruptedTurns.removeValue(forKey: threadID)
        turnsAwaitingInterrupt.removeValue(forKey: threadID)?.start()
    }

    /// Withdraw the approval cards of a thread the user stopped, so a card can
    /// no longer be answered for a task that has already settled. Cards from
    /// the task's sub-agents carry their own thread id and are grouped under
    /// the root, so they go too.
    func dropApprovals(threadID: String) {
        let stale = queue.sessionQueues.flatMap(\.approvals).filter {
            $0.threadID == threadID || $0.sessionGroupID == threadID
        }
        guard !stale.isEmpty else { return }
        for approval in stale {
            callbackIDs.removeValue(forKey: approval.id)
            approvalMethods.removeValue(forKey: approval.id)
            requestedPermissions.removeValue(forKey: approval.id)
            AgentSessionActivityStore.shared.resolveApproval(approval)
            queue.resolve(id: approval.id)
        }
        publishQueue()
    }

    /// Stop listening to a thread the app has already settled locally, so a
    /// late delta or completion cannot touch the finished task.
    func abandonTurn(threadID: String) {
        textHandlers.removeValue(forKey: threadID)
        itemHandlers.removeValue(forKey: threadID)
        completionHandlers.removeValue(forKey: threadID)
        activeTurnIDs.removeValue(forKey: threadID)
    }

    func decide(_ decision: Decision, for approval: CodexApproval) {
        guard let rawID = callbackIDs[approval.id] else { return }
        let method = approvalMethods[approval.id] ?? "item/commandExecution/requestApproval"
        // Resolve locally only after the JSON-RPC response is successfully placed
        // on the app-server's stdin. This advances only this thread's FIFO queue.
        guard write(["jsonrpc": "2.0", "id": rawID,
                     "result": result(for: decision, method: method, approvalID: approval.id)]) else {
            lastError = "Could not send Codex decision"
            return
        }
        callbackIDs.removeValue(forKey: approval.id)
        approvalMethods.removeValue(forKey: approval.id)
        requestedPermissions.removeValue(forKey: approval.id)
        AgentSessionActivityStore.shared.resolveApproval(approval)
        queue.resolve(id: approval.id)
        publishQueue()
    }

    /// The response body for one decision.
    ///
    /// The three approval methods look alike from the outside and answer
    /// differently. Command and file-change approvals take a `decision` string;
    /// a **permissions** request takes no decision at all — its schema requires a
    /// `permissions` profile, and sending `{"decision": …}` there is simply
    /// invalid, which is what this used to do.
    private func result(for decision: Decision, method: String, approvalID: String) -> [String: Any] {
        if method == "mcpServer/elicitation/request" {
            return CodexAppServerServerRequest.elicitationResult(approved: decision == .approve)
        }
        guard method == "item/permissions/requestApproval" else {
            return ["decision": decision == .approve ? "accept" : "decline"]
        }

        // Approve grants exactly the profile Codex displayed and nothing more,
        // scoped to this turn rather than the session: the button said "approve
        // this", not "approve these for the rest of the conversation".
        //
        // Deny is still a well-formed grant — the field is required — carrying no
        // filesystem and no network access. That is how this protocol spells
        // "you may not have it" for a permissions request.
        let granted: [String: Any] = decision == .approve
            ? (requestedPermissions[approvalID] ?? [:])
            : ["fileSystem": NSNull(), "network": NSNull()]
        return ["permissions": granted, "scope": "turn"]
    }

    @discardableResult
    private func sendRequest(method: String, params: [String: Any],
                             completion: @escaping ([String: Any]) -> Void) -> Bool {
        let id = nextRequestID
        nextRequestID += 1
        responseHandlers[id] = completion
        guard write(["jsonrpc": "2.0", "id": id, "method": method, "params": params]) else {
            responseHandlers.removeValue(forKey: id)
            lastError = "Could not communicate with Codex"
            return false
        }
        return true
    }

    private func write(_ object: [String: Any]) -> Bool {
        guard let input, let data = try? JSONSerialization.data(withJSONObject: object) else { return false }
        var line = data
        line.append(0x0A)
        do { try input.write(contentsOf: line); return true } catch { return false }
    }

    private func ingest(_ data: Data) {
        outputBuffer.append(data)
        while let newline = outputBuffer.firstIndex(of: 0x0A) {
            let line = outputBuffer.prefix(upTo: newline)
            outputBuffer.removeSubrange(...newline)
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            handle(object)
        }
    }

    private func handle(_ object: [String: Any]) {
        if object["method"] == nil, let id = object["id"] as? Int,
           let completion = responseHandlers.removeValue(forKey: id) {
            completion(object)
            return
        }

        // Normal app-server notifications do not carry a request id. They are
        // task output and completion, not approval callbacks, and must not be
        // filtered out by the callback-id path below.
        if let notification = CodexAppServerNotification.decode(object) {
            switch notification.method {
            case "item/agentMessage/delta":
                if let threadID = notification.threadID, let delta = notification.delta {
                    textHandlers[threadID]?(delta, notification.itemID)
                }
            case "item/started", "item/completed":
                // Commands, file changes, searches and reasoning: the work trail
                // and the changed-files count the process path already had.
                if let item = CodexAppServerItem.decode(object) {
                    itemHandlers[item.threadID]?(item)
                }
            case "turn/completed":
                if let threadID = notification.threadID {
                    // The interrupted turn ending: its task was settled when it
                    // was stopped, and a turn may be waiting to start after it.
                    if let interrupted = interruptedTurns[threadID],
                       notification.turnID == nil || notification.turnID == interrupted {
                        releaseInterruptedThread(threadID)
                        break
                    }
                    // A late completion of some earlier turn, not the one running.
                    if let turnID = notification.turnID, let active = activeTurnIDs[threadID],
                       turnID != active {
                        break
                    }
                    // Clear this turn's handlers BEFORE completing it: the completion can
                    // start a queued follow-up on the same thread, and its handlers must
                    // not be the ones removed here.
                    textHandlers.removeValue(forKey: threadID)
                    itemHandlers.removeValue(forKey: threadID)
                    activeTurnIDs.removeValue(forKey: threadID)
                    pendingInterrupts.remove(threadID)
                    completionHandlers.removeValue(forKey: threadID)?(
                        notification.turnStatus == "completed", notification.turnErrorMessage)
                }
            case "turn/started":
                // A second source for the turn id, in case the `turn/start` response
                // arrives late or carries none.
                if let threadID = notification.threadID,
                   let turn = (object["params"] as? [String: Any])?["turn"] as? [String: Any],
                   let turnID = turn["id"] as? String {
                    recordTurn(threadID: threadID, turnID: turnID)
                }
            default:
                break
            }
            return
        }

        guard let method = object["method"] as? String,
              let rawID = object["id"] else { return }
        let params = object["params"] as? [String: Any] ?? [:]
        // Every request gets an answer: one left unanswered stalls its turn,
        // with no card on screen, until the 30-minute limit.
        switch CodexAppServerServerRequest.classify(method: method, params: params) {
        case .commandApproval:
            enqueueCommandApproval(rawID: rawID, params: params)
        case .genericApproval:
            enqueueGenericApproval(rawID: rawID, params: params, method: method)
        case let .mcpToolApproval(threadID, title, detail):
            enqueueMcpToolApproval(rawID: rawID, threadID: threadID, title: title, detail: detail)
        case .declineElicitation:
            _ = write(["jsonrpc": "2.0", "id": rawID,
                       "result": CodexAppServerServerRequest.elicitationResult(approved: false)])
        case .unsupported:
            _ = write(["jsonrpc": "2.0", "id": rawID,
                       "error": ["code": -32601, "message": "NotchFlow does not handle \(method)"]])
        }
    }

    /// Codex asking whether an MCP or app tool may run. Without an answer the
    /// turn waits; this makes it an approval card like a command's.
    private func enqueueMcpToolApproval(rawID: Any, threadID: String, title: String, detail: String?) {
        let id = rpcKey(rawID)
        callbackIDs[id] = rawID
        approvalMethods[id] = "mcpServer/elicitation/request"
        let approval = groupedForPresentation(
            CodexApproval(id: id, threadID: threadID, itemID: "elicitation-\(id)",
                          title: title, detail: detail))
        queue.enqueue(approval)
        AgentSessionActivityStore.shared.recordApproval(approval)
        publishQueue()
        playApprovalPing()
    }

    private func enqueueCommandApproval(rawID: Any, params: [String: Any]) {
        guard let threadID = params["threadId"] as? String,
              let itemID = params["itemId"] as? String else { return }
        let id = rpcKey(rawID)
        let command = (params["command"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = params["reason"] as? String
        let title = command?.isEmpty == false ? command! : "Run command"
        callbackIDs[id] = rawID
        approvalMethods[id] = "item/commandExecution/requestApproval"
        let approval = groupedForPresentation(
            CodexApproval(id: id, threadID: threadID, itemID: itemID,
                          title: title, detail: reason,
                          requestText: command?.isEmpty == false ? command : nil))
        queue.enqueue(approval)
        AgentSessionActivityStore.shared.recordApproval(approval)
        publishQueue()
        playApprovalPing()
    }

    private func enqueueGenericApproval(rawID: Any, params: [String: Any], method: String) {
        guard let threadID = params["threadId"] as? String,
              let itemID = params["itemId"] as? String else { return }
        let id = rpcKey(rawID)
        let title = method.contains("fileChange") ? "Apply file changes" : "Grant requested permission"
        callbackIDs[id] = rawID
        approvalMethods[id] = method
        if method == "item/permissions/requestApproval" {
            requestedPermissions[id] = params["permissions"] as? [String: Any] ?? [:]
        }
        let approval = groupedForPresentation(
            CodexApproval(id: id, threadID: threadID, itemID: itemID,
                          title: title, detail: params["reason"] as? String))
        queue.enqueue(approval)
        AgentSessionActivityStore.shared.recordApproval(approval)
        publishQueue()
        playApprovalPing()
    }

    private func publishQueue() {
        sessionQueues = queue.sessionQueues
        AgentApprovalAttention.shared.observe(owner: "codex-app-server", queues: sessionQueues)
    }
    private func rpcKey(_ id: Any) -> String { String(describing: id) }

    private func groupedForPresentation(_ approval: CodexApproval) -> CodexApproval {
        approval.grouped(under: AgentSessionActivityStore.shared.rootSessionID(
            for: approval.source, sessionID: approval.threadID))
    }

    private func playApprovalPing() {
        AgentApprovalAttention.shared.playRequestSound()
    }

    /// The app-server can own several concurrent turns outside
    /// `AgentTaskManager.runs`; terminating the shared process is the only
    /// atomic way to ensure none survives a blocked entitlement transition.
    func shutdownForLicenseBlock() {
        let child = process
        try? input?.close()
        child?.terminate()
        didTerminate()
    }

    private func didTerminate() {
        process = nil
        input = nil
        isAvailable = false
        outputBuffer = Data()
        callbackIDs = [:]
        approvalMethods = [:]
        requestedPermissions = [:]
        // Snapshot the waiters, clear ALL state, and only then call them. A
        // settled task can start a queued follow-up, which restarts the server
        // and registers fresh handlers; those must not be wiped by this teardown.
        let unanswered = Array(responseHandlers.values)
        let orphaned = Array(completionHandlers.values)
        responseHandlers = [:]
        textHandlers = [:]
        itemHandlers = [:]
        completionHandlers = [:]
        activeTurnIDs = [:]
        pendingInterrupts = []
        // `resumingThreads` is left alone: each resume in flight is answered
        // below with an error and removes its own entry as it settles its task.
        loadedThreads = []
        interruptedTurns = [:]
        let waiting = Array(turnsAwaitingInterrupt.values)
        turnsAwaitingInterrupt = [:]
        queue = CodexApprovalQueue()
        publishQueue()
        // Requests still waiting for a response get an error object, so a caller
        // waiting to open a thread can settle its task.
        unanswered.forEach { $0(["error": ["message": "The Codex app-server exited."]]) }
        // Turns still waiting on the server will never complete now: settle them
        // as failed rather than leaving their tasks "running" forever.
        orphaned.forEach { $0(false, "The Codex app-server stopped before the turn finished.") }
        waiting.forEach { $0.fail("The Codex app-server stopped before the turn started.") }
    }
}
