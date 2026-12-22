import Foundation
import AppKit

@MainActor
extension AgentTaskManager {
    /// Kick off an agent run on `engine`. Runs in parallel with anything
    /// already working — each submit is its own process. No-op only when the
    /// engine's binary/sign-in is missing (the entry button is gated on
    /// availability, so this is belt-and-braces). `model` / `effort` are the
    /// armed row's explicit picks; nil leaves the CLI on its own config.
    /// `imagesJPEG` are the pasted images riding the task (already downsampled +
    /// JPEG-encoded off-main): codex attaches them natively (one `-i <file>` per
    /// image); claude has no image flag, so the prompt goes in as a stream-json
    /// user message carrying base64 vision blocks instead of plain stdin text.
    @discardableResult
    func start(folder: URL, prompt: String, engine: AgentEngine,
               model: String? = nil, effort: AgentEffort? = nil,
               imagesJPEG: [Data] = []) -> UUID? {
        guard LicenseService.shared.state.allowsProductServices else { return nil }
        guard NotchCapabilityStore.shared.agenticModeEnabled else { return nil }
        guard let binary = Self.binary(for: engine) else {
            // The entry button is availability-gated, so a missing binary or
            // sign-in here means the user pressed ⏎ and nothing happened —
            // worth a breadcrumb (metadata only, never the prompt).
            DiagnosticsLog.shared.record(provider: "Agent/\(engine.displayName)",
                                         kind: "agent-binary-missing")
            return nil
        }

        let t = AgentTask(engine: engine, modelID: model, folder: folder,
                          prompt: prompt, startedAt: Date(),
                          armedModel: model, armedEffort: effort)
        tasks.append(t)
        // The app-server turn carries text only. A round with pasted images
        // goes through `codex exec`, whose `-i` flag is the image transport.
        if engine == .codex, imagesJPEG.isEmpty {
            launchCodexAppServer(taskID: t.id, folder: folder, prompt: prompt,
                                 model: model, effort: effort)
            return t.id
        }
        if engine == .codex { processBackedCodexTasks.insert(t.id) }
        launch(taskID: t.id, binary: binary, engine: engine, folder: folder,
               prompt: prompt, model: model, effort: effort,
               imagesJPEG: imagesJPEG, resumeSession: nil)
        return t.id
    }

    /// Codex turns launched by NotchFlow use the app-server rather than a
    /// detached `codex exec` process. The app-server owns the approval callbacks,
    /// so the Agent tab can make a per-session decision without a Terminal jump.
    private func launchCodexAppServer(taskID: UUID, folder: URL, prompt: String,
                                      model: String?, effort: AgentEffort?) {
        beginAppServerRound(taskID: taskID, prompt: prompt, promptMarkerID: nil)
        if let missing = Self.missingFolderReason(folder) {
            finishAppServerRound(taskID: taskID, outcome: .failure, reason: missing)
            return
        }
        CodexAppServerBridge.shared.startTurn(
            folder: folder, prompt: prompt, model: model, effort: effort,
            onThreadStarted: { [weak self] threadID in
                // False tells the bridge not to start the turn: the task was
                // stopped or dismissed while the thread was still opening.
                guard let self, let i = self.taskIndex(taskID),
                      self.tasks[i].isRunning else { return false }
                self.tasks[i].sessionID = threadID
                // Stats counts the thread's tokens from its rollout, whatever
                // `source` Codex files it under (`countsCodexUsage`).
                TokenMeter.shared.noteNotchFlowCodexSession(threadID)
                self.tasks[i].activity = "Thinking"
                // The marker now names the thread, so a run the app dies during
                // files as interrupted with a session the Recent row can resume.
                self.refreshInFlight(self.tasks[i])
                return true
            },
            onText: { [weak self] delta, itemID in
                self?.applyAppServerText(delta, itemID: itemID, taskID: taskID)
            },
            onItem: { [weak self] item in
                self?.applyAppServerItem(item, taskID: taskID)
            },
            onFinished: { [weak self] success, reason in
                self?.finishAppServerRound(taskID: taskID,
                                           outcome: success ? .success : .failure,
                                           reason: reason)
            })
    }

    /// Open the bookkeeping for one app-server round: its trail slice, its
    /// watchdog, and its in-flight marker.
    ///
    /// The marker is what lets a quit or crash mid-turn leave a Recent row. The
    /// turn itself cannot be re-adopted (the app-server is a child on pipes and
    /// dies with the app), so recovery files the round as interrupted, with the
    /// thread id as the session to resume.
    private func beginAppServerRound(taskID: UUID, prompt: String, promptMarkerID: UUID?) {
        appServerRounds[taskID]?.watchdog?.cancel()
        let start = taskIndex(taskID).map { tasks[$0].log.count } ?? 0
        let round = AppServerRound(prompt: prompt, logStartIndex: start,
                                   promptMarkerID: promptMarkerID)
        appServerRounds[taskID] = round
        // The process path's 30-minute ceiling, for turns that have no process
        // to signal: interrupt the turn and file it as failed with that reason.
        round.watchdog = Task { @MainActor [weak self, weak round] in
            try? await Task.sleep(nanoseconds: UInt64(Self.timeout * 1_000_000_000))
            guard !Task.isCancelled, let self, let round,
                  self.appServerRounds[taskID] === round else { return }
            self.stopAppServerTurn(taskID: taskID, outcome: .failure,
                                   reason: Self.timeoutReason)
        }
        if let task = tasks.first(where: { $0.id == taskID }) { refreshInFlight(task) }
        ensureStallWatch()
    }

    /// One message delta. Deltas of separate agent messages are joined with a
    /// paragraph break rather than run together.
    private func applyAppServerText(_ delta: String, itemID: String?, taskID: UUID) {
        guard let round = appServerRounds[taskID], let i = taskIndex(taskID),
              tasks[i].isRunning else { return }
        round.text.append(delta, itemID: itemID)
        round.lastOutputAt = Date()
        tasks[i].result = round.text.text
        tasks[i].activity = "Responding"
    }

    /// One `item/started` / `item/completed`: the same work-trail rows and
    /// changed-files count the `codex exec` parser produces, through the same
    /// `applyProgress` every other engine uses.
    private func applyAppServerItem(_ item: CodexAppServerItem, taskID: UUID) {
        guard let round = appServerRounds[taskID] else { return }
        var progress = AgentProgress()
        let completed = item.phase == .completed
        /// The entry this item opened, opening it now if `started` never came.
        func entry(_ title: String) -> UUID {
            if let id = round.openEntries[item.itemID] { return id }
            let new = AgentLogEntry(id: UUID(), title: String(title.prefix(200)), mono: true)
            round.openEntries[item.itemID] = new.id
            progress.entries.append(new)
            return new.id
        }
        switch item.kind {
        case .command(let command, let output, _, let status):
            guard !command.isEmpty else { return }
            progress.activity = "$ " + String(command.prefix(80))
            let id = entry("$ " + command)
            if completed {
                round.openEntries[item.itemID] = nil
                progress.completedEntries.append(id)
                let out = (output ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if status == "declined" {
                    progress.details.append((id, "Not approved", true))
                } else if !out.isEmpty {
                    progress.details.append((id, String(out.suffix(2000)), status == "failed"))
                }
            }
        case .fileChange(let changes, let status):
            for change in changes {
                let name = (change.path as NSString).lastPathComponent
                let verb: String
                switch change.kind {
                case "add": verb = "Creating "
                case "delete": verb = "Deleting "
                default: verb = "Editing "
                }
                progress.activity = verb + name
                // Only an applied change counts toward "N files changed"; a
                // declined or failed patch left the file as it was.
                if completed, status != "declined", status != "failed" {
                    progress.changedFiles.append(name)
                    progress.entries.append(AgentLogEntry(id: UUID(), title: verb + name,
                                                          mono: true))
                }
            }
        case .webSearch(let query):
            guard !query.isEmpty else { return }
            progress.activity = "Searching " + String(query.prefix(60))
            let id = entry("Searching " + query)
            if completed {
                round.openEntries[item.itemID] = nil
                progress.completedEntries.append(id)
            }
        case .toolCall(let name, _):
            guard !name.isEmpty else { return }
            progress.activity = String(name.prefix(80))
            let id = entry(name)
            if completed {
                round.openEntries[item.itemID] = nil
                progress.completedEntries.append(id)
            }
        case .reasoning(let text):
            progress.activity = L("agent.thinking")
            if completed, !text.isEmpty {
                progress.entries.append(AgentLogEntry(id: UUID(), title: text, mono: false,
                                                      kind: .thinking))
            }
        case .agentMessage(let text):
            // The streamed deltas already fill the card's text; the finished
            // message also joins the trail as narration, as on the exec path.
            guard completed, !text.isEmpty else { return }
            progress.entries.append(AgentLogEntry(id: UUID(), title: text, mono: false))
        case .other:
            return
        }
        applyProgress(progress, for: taskID)
    }

    /// File the app-server round in flight on `taskID`: the app-server twin of
    /// `settle`. Every way such a round ends comes through here: the turn
    /// completing, the server refusing it or exiting, Stop, the watchdog, and a
    /// licence or Agentic-mode shutdown.
    func finishAppServerRound(taskID: UUID, outcome: Outcome, reason: String? = nil) {
        guard let i = taskIndex(taskID), tasks[i].isRunning else { return }
        let round = appServerRounds.removeValue(forKey: taskID)
        round?.watchdog?.cancel()
        var task = tasks[i]
        let turnPrompt = round?.prompt ?? task.prompt
        task.finishedAt = Date()
        task.activity = nil
        task.outcome = outcome
        task.activePermissionTool = nil
        task.activePermissionEntryID = nil
        task.activePermissionStartedAt = nil
        task.pendingPermissionTool = nil
        task.failureReason = outcome == .failure
            ? Self.withPrivacyHint(reason ?? "Codex ended before completing this turn.",
                                   stderr: "", folder: task.folder)
            : nil
        let body = task.result.trimmingCharacters(in: .whitespacesAndNewlines)
        let answer: String
        switch outcome {
        case .success:
            answer = body.isEmpty
                ? L("agent.done", task.engine.displayName,
                    NotchModel.formatAgentElapsed(task.elapsed))
                : body
        case .cancelled:
            answer = body.isEmpty ? L("agent.cancelled") : L("agent.cancelled") + "\n" + body
        case .failure:
            // Labelled first, so a round that printed something and then failed
            // (or hit the limit) never reads as a finished job.
            let head = L("agent.failed", task.engine.displayName)
                + (task.failureReason.map { "\n" + $0 } ?? "")
            answer = body.isEmpty ? head : head + "\n\n" + body
        }
        // Same marker and trail handling as `settle`: the follow-up marker is
        // a live placeholder only, and the round's own rows ride its exchange.
        var roundStart = round?.logStartIndex ?? task.log.count
        if let markerID = round?.promptMarkerID {
            if let markerIndex = task.log.firstIndex(where: { $0.id == markerID }) {
                task.log.remove(at: markerIndex)
                if markerIndex < roundStart { roundStart -= 1 }
            }
            for exchangeIndex in task.exchanges.indices {
                task.exchanges[exchangeIndex].log.removeAll { $0.id == markerID }
            }
        }
        let roundLog = roundStart < task.log.count ? Array(task.log[roundStart...]) : []
        task.exchanges.append(AgentExchange(prompt: turnPrompt, answer: answer, log: roundLog))
        tasks[i] = task
        onSettled?(task)
        guard outcome != .cancelled else {
            // The user said stop, so nothing queued behind this turn restarts it.
            pendingFollowUps[taskID] = nil
            return
        }
        NotificationService.shared.postAgentFinished(engineName: task.engine.displayName,
                                                      prompt: turnPrompt,
                                                      failureReason: task.failureReason,
                                                      success: outcome == .success,
                                                      threadID: task.id)
        // Follow-ups typed while this turn ran: dispatch the oldest now, the
        // same way `settle` does for the process-backed engines.
        if var queue = pendingFollowUps[taskID], !queue.isEmpty {
            let next = queue.removeFirst()
            pendingFollowUps[taskID] = queue.isEmpty ? nil : queue
            if let i = taskIndex(taskID) {
                beginFollowUpRound(index: i, prompt: next.prompt,
                                   imagesJPEG: next.imagesJPEG, appendMarker: false,
                                   existingMarkerID: next.markerID)
            }
        }
    }

    /// Continue a settled task in the same CLI session — the multi-turn path.
    /// Spawns a fresh process with the engine's resume flag pointed at the
    /// session the first round persisted; the same task revives as running and
    /// its work trail carries on. A follow-up sent while the task is still
    /// running is never dropped: it queues, and `settle` dispatches it as the
    /// next round the moment the current one ends. `imagesJPEG` are images
    /// pasted into the follow-up field — they ride the round exactly like
    /// round one's (codex `exec resume -i`; claude's stream-json vision blocks
    /// work the same under `--resume`).
    func followUp(taskID: UUID, prompt: String, imagesJPEG: [Data] = []) {
        guard LicenseService.shared.state.allowsProductServices else {
            // The card is still on screen while running rounds finish after a
            // license block; say why the line went nowhere instead of eating it.
            if LicenseBlockGraceStatus.shared.isActive, let i = taskIndex(taskID) {
                tasks[i].log.append(AgentLogEntry(
                    id: UUID(), title: L("agent.followUp.refusedForLicense", prompt), mono: false))
            }
            return
        }
        guard NotchCapabilityStore.shared.agenticModeEnabled else { return }
        guard let i = taskIndex(taskID) else {
            DiagnosticsLog.shared.record(provider: "Agent", kind: "agent-followup-dropped")
            return
        }
        if tasks[i].isRunning {
            // Mid-round: the CLI can't take a new instruction while a round is
            // in flight, so the line queues for the next one. Its marker joins
            // the trail right away, so the user sees the instruction landed.
            let markerID = UUID()
            pendingFollowUps[taskID, default: []].append(
                QueuedFollowUp(prompt: prompt, imagesJPEG: imagesJPEG,
                               markerID: markerID))
            tasks[i].log.append(AgentLogEntry(id: markerID, title: "› " + prompt,
                                              mono: false))
            return
        }
        beginFollowUpRound(index: i, prompt: prompt, imagesJPEG: imagesJPEG,
                           appendMarker: true, existingMarkerID: nil)
    }

    /// The spawn half of `followUp`: revive the settled task as running and
    /// launch the round against its persisted session. `appendMarker` is false
    /// on a queued dispatch — that line's marker already joined the trail at
    /// queue time. No-op (with breadcrumb) when the task never got far enough
    /// to report a session id — nothing to resume, ever — in which case any
    /// queued lines are cleared too, since no future settle will dispatch them.
    func beginFollowUpRound(index i: Int, prompt: String,
                                    imagesJPEG: [Data], appendMarker: Bool,
                                    existingMarkerID: UUID?) {
        guard LicenseService.shared.state.allowsProductServices else {
            pendingFollowUps[tasks[i].id] = nil
            return
        }
        var t = tasks[i]
        guard let session = t.sessionID, let binary = Self.binary(for: t.engine) else {
            // Round one never reported a session id, or the engine's
            // binary/sign-in vanished since. Breadcrumb, metadata only.
            DiagnosticsLog.shared.record(provider: "Agent/\(t.engine.displayName)",
                                         kind: t.sessionID == nil
                                            ? "agent-followup-dropped" : "agent-binary-missing")
            pendingFollowUps[t.id] = nil
            return
        }

        t.outcome = nil
        t.finishedAt = nil
        t.startedAt = Date()
        t.result = ""
        t.failureReason = nil
        t.activity = nil
        // The follow-up joins the work trail where it happened, so the
        // transcript reads as one conversation.
        let markerID: UUID?
        if appendMarker {
            let id = UUID()
            t.log.append(AgentLogEntry(id: id, title: "› " + prompt, mono: false))
            markerID = id
        } else {
            markerID = existingMarkerID
        }
        tasks[i] = t
        // A task whose rounds run as `codex exec` processes stays on that path,
        // and a follow-up that carries images moves the task onto it.
        if t.engine == .codex, imagesJPEG.isEmpty, !processBackedCodexTasks.contains(t.id) {
            launchCodexAppServerContinuation(taskID: t.id, threadID: session,
                                              prompt: prompt, effort: t.armedEffort,
                                              promptMarkerID: markerID)
            return
        }
        if t.engine == .codex { processBackedCodexTasks.insert(t.id) }
        launch(taskID: t.id, binary: binary, engine: t.engine, folder: t.folder,
               prompt: prompt, model: t.armedModel, effort: t.armedEffort,
               imagesJPEG: imagesJPEG, resumeSession: session,
               promptMarkerID: markerID)
    }

    private func launchCodexAppServerContinuation(taskID: UUID, threadID: String,
                                                   prompt: String, effort: AgentEffort?,
                                                   promptMarkerID: UUID?) {
        beginAppServerRound(taskID: taskID, prompt: prompt, promptMarkerID: promptMarkerID)
        if let folder = tasks.first(where: { $0.id == taskID })?.folder,
           let missing = Self.missingFolderReason(folder) {
            finishAppServerRound(taskID: taskID, outcome: .failure, reason: missing)
            return
        }
        CodexAppServerBridge.shared.continueTurn(
            threadID: threadID, prompt: prompt, effort: effort,
            onText: { [weak self] delta, itemID in
                self?.applyAppServerText(delta, itemID: itemID, taskID: taskID)
            },
            onItem: { [weak self] item in
                self?.applyAppServerItem(item, taskID: taskID)
            },
            onFinished: { [weak self] success, reason in
                self?.finishAppServerRound(taskID: taskID,
                                           outcome: success ? .success : .failure,
                                           reason: reason)
            })
    }

    /// Pick an interrupted run back up in-app — the GUI half of `resumeCommand`.
    /// The app died mid-run; the CLI's session survived on disk, so this rebuilds
    /// the task around it and re-issues the round that never finished. `taskID` is
    /// the id of the Recent row the run left behind, so the row it settles back
    /// into REPLACES that one (same id → `recordAgentHistory` overwrites in place)
    /// rather than forking a second copy of the same conversation.
    ///
    /// No model/effort flags: the armed picks didn't survive the quit, and a
    /// resumed session already carries its own model — passing none leaves the
    /// engine on exactly what it was running. No-op if that task is somehow live.
    func resume(taskID: UUID, engine: AgentEngine, folder: URL, headline: String,
                session: String, priorRounds: [AgentExchange], prompt: String,
                imagesJPEG: [Data] = []) {
        guard LicenseService.shared.state.allowsProductServices else { return }
        guard taskIndex(taskID) == nil, let binary = Self.binary(for: engine) else {
            // The row's resume button is gated on the engine being installed, so
            // landing here means the tap silently did nothing. Breadcrumb only.
            DiagnosticsLog.shared.record(provider: "Agent/\(engine.displayName)",
                                         kind: "agent-resume-dropped")
            return
        }
        var t = AgentTask(id: taskID, engine: engine, folder: folder,
                          prompt: headline, startedAt: Date())
        t.sessionID = session
        t.exchanges = priorRounds
        // The re-issued round opens the trail where the interruption cut it off.
        let markerID = UUID()
        t.log.append(AgentLogEntry(id: markerID, title: "› " + prompt, mono: false))
        tasks.append(t)
        if engine == .codex { processBackedCodexTasks.insert(taskID) }
        launch(taskID: taskID, binary: binary, engine: engine, folder: folder,
               prompt: prompt, model: nil, effort: nil,
               imagesJPEG: imagesJPEG, resumeSession: session,
               promptMarkerID: markerID)
    }

    /// The engine's resolved binary, gated on its sign-in — nil means "can't run".
    static func binary(for engine: AgentEngine) -> String? {
        switch engine {
        case .codex:  return CodexCLIService.authExists() ? CodexCLIService.resolveBinary() : nil
        case .claude: return ClaudeCLIService.authExists() ? ClaudeCLIService.resolveBinary() : nil
        case .grok:   return GrokCLIService.authExists() ? GrokCLIService.resolveBinary() : nil
        case .commandCode:
            return CommandCodeCLIService.authExists() ? CommandCodeCLIService.resolveBinary() : nil
        case .pi:
            // Resolve FIRST, then check the sign-in — the opposite order of its
            // siblings, and load-bearing: pi's `authExists` reads the catalog, and
            // the catalog is filled BY the resolution (`pi --list-models` is both
            // probes in one spawn). Asking first on a cold cache would answer "not
            // signed in" for a perfectly signed-in install.
            guard let binary = PiCLIService.resolveBinary() else { return nil }
            return PiCLIService.authExists() ? binary : nil
        }
    }

    /// The event parser for an engine's JSONL dialect.
    static func makeParser(for engine: AgentEngine) -> AgentEventParser {
        switch engine {
        case .codex:  return CodexAgentStreamState()
        case .claude: return ClaudeAgentStreamState()
        case .grok:   return GrokAgentStreamState()
        case .commandCode: return CommandCodeAgentStreamState()
        case .pi:     return PiAgentStreamState()
        }
    }

    /// The user-facing "couldn't start the CLI" reason for an engine.
    static func spawnFailureReason(_ engine: AgentEngine, _ detail: String) -> String? {
        switch engine {
        case .codex:  return CodexError.spawnFailed(detail).errorDescription
        case .claude: return ClaudeCodeError.spawnFailed(detail).errorDescription
        case .grok:   return GrokError.spawnFailed(detail).errorDescription
        case .commandCode: return CommandCodeError.spawnFailed(detail).errorDescription
        case .pi:     return PiError.spawnFailed(detail).errorDescription
        }
    }

    /// Stop one running task. The termination handler files it as cancelled.
    ///
    /// Returns whether this call is the one that requested the stop — false
    /// when the task isn't running, or a stop is already on its way (the
    /// process takes a beat to die, so a second press lands while the run
    /// still reads as live). Callers that give Esc a stepped meaning use that
    /// to hand the *next* press on to whatever comes after stopping.
    @discardableResult
    func cancel(taskID: UUID) -> Bool {
        // A Codex turn on the shared app-server has no process of its own to signal.
        if runs[taskID] == nil { return cancelAppServerTurn(taskID: taskID) }
        guard let run = runs[taskID],
              tasks.first(where: { $0.id == taskID })?.isRunning == true,
              !run.cancelRequested else { return false }
        run.cancelRequested = true
        if let p = run.process {
            p.terminate()
        } else if let pid = run.pid {
            // A re-attached run has no Process handle — signal the pid
            // directly; its exit watch files the cancel.
            kill(pid, SIGTERM)
        }
        return true
    }

    /// Stop a Codex turn that runs on the shared app-server: ask the server to
    /// interrupt it (best effort), then settle the task as cancelled here so the
    /// card never depends on the server answering.
    private func cancelAppServerTurn(taskID: UUID) -> Bool {
        stopAppServerTurn(taskID: taskID, outcome: .cancelled, reason: nil)
    }

    /// End a Codex app-server turn from this side — Stop, or the watchdog. The
    /// interrupt is best effort; the task settles here either way, so the card
    /// never depends on the server answering.
    @discardableResult
    func stopAppServerTurn(taskID: UUID, outcome: Outcome, reason: String?) -> Bool {
        guard let i = taskIndex(taskID), tasks[i].isRunning,
              tasks[i].engine == .codex, runs[taskID] == nil else { return false }
        if let threadID = tasks[i].sessionID {
            CodexAppServerBridge.shared.interruptTurn(threadID: threadID)
            CodexAppServerBridge.shared.abandonTurn(threadID: threadID)
            CodexAppServerBridge.shared.dropApprovals(threadID: threadID)
        }
        finishAppServerRound(taskID: taskID, outcome: outcome, reason: reason)
        return true
    }

    /// Cancel all app-owned work when product entitlement is lost. CLI process
    /// runs settle through their normal termination handlers; app-server turns
    /// have no `RunState`, so they are settled synchronously before the shared
    /// app-server process is stopped. Queued follow-ups are discarded first so
    /// no completion race can launch another round.
    func suspendForLicenseBlock() {
        suspendAgentRuntime()
    }

    /// The first step of a license block while rounds are still running (see
    /// `LicenseBlockGrace`): the running rounds may finish, but a line queued
    /// behind one would start a new round, so it is dropped now. Its marker
    /// stays in the trail with a note, so the instruction is not silently lost.
    func dropQueuedFollowUpsForLicenseBlock() {
        for (taskID, queued) in pendingFollowUps where !queued.isEmpty {
            guard let i = taskIndex(taskID) else { continue }
            tasks[i].log.append(AgentLogEntry(id: UUID(), title: L("agent.followUp.droppedForLicense"),
                                              mono: false))
        }
        pendingFollowUps.removeAll()
    }

    /// Agentic mode is a complete opt-out from app-owned agents and approval
    /// routing. Existing terminal hooks fail open once their socket closes, so
    /// the terminal resumes its own manual approval prompt.
    func suspendForAgenticModeDisabled() {
        suspendAgentRuntime()
    }

    private func suspendAgentRuntime() {
        pendingFollowUps.removeAll()
        externalMonitorTimer?.invalidate()
        externalMonitorTimer = nil
        externalTrackedTools.removeAll()
        externalApprovals = []

        let processTaskIDs = Array(runs.keys)
        for id in processTaskIDs { cancel(taskID: id) }

        let appServerTaskIDs = tasks.filter {
            $0.isRunning && runs[$0.id] == nil
        }.map(\.id)
        for id in appServerTaskIDs {
            finishAppServerRound(taskID: id, outcome: .cancelled)
        }
        CodexAppServerBridge.shared.shutdownForLicenseBlock()
        ClaudeHookBridge.shared.shutdownForLicenseBlock()
        CodexTerminalHookBridge.shared.shutdownForLicenseBlock()
    }

    /// Stop the round in flight and hand the agent a new instruction straight
    /// away — the "no, do this instead" of a terminal's Esc. The CLI has no way
    /// to take a mid-round instruction (headless, no TTY, stdin already closed),
    /// so this is the honest equivalent: kill the process, keep everything it
    /// reported, and re-open the SAME session with the new prompt the moment it
    /// settles. `whileRunning` is why this exists at all — queueing (`followUp`)
    /// makes the user wait out work they've already decided is wrong.
    ///
    /// Falls back to queueing when there's no session to resume yet (the round
    /// died before its id landed): stopping there would end the task outright.
    /// Returns whether the round was actually interrupted.
    @discardableResult
    func interrupt(taskID: UUID, prompt: String, imagesJPEG: [Data] = []) -> Bool {
        guard LicenseService.shared.state.allowsProductServices else { return false }
        guard let i = taskIndex(taskID), tasks[i].isRunning,
              let run = runs[taskID], tasks[i].sessionID != nil else {
            followUp(taskID: taskID, prompt: prompt, imagesJPEG: imagesJPEG)
            return false
        }
        run.interruptPrompt = prompt
        run.interruptImages = imagesJPEG
        cancel(taskID: taskID)
        return true
    }

    /// Dismiss one finished task's card. Never clears a running task. Any
    /// follow-ups still queued go with it — their task can no longer settle.
    func dismissFinished(taskID: UUID) {
        guard let i = taskIndex(taskID), !tasks[i].isRunning else { return }
        tasks.remove(at: i)
        pendingFollowUps[taskID] = nil
        processBackedCodexTasks.remove(taskID)
    }

    /// Clear only successfully completed work from the roster. Failed,
    /// cancelled, and still-running tasks remain available for inspection.
    func dismissCompleted() {
        let completedIDs = tasks.compactMap { task in
            task.outcome == .success ? task.id : nil
        }
        for id in completedIDs { dismissFinished(taskID: id) }
    }

    /// Reveal a task's folder in Finder — the finished card's "Open Folder".
    func openFolder(taskID: UUID) {
        guard let folder = tasks.first(where: { $0.id == taskID })?.folder else { return }
        NSWorkspace.shared.open(folder)
    }

    /// AppleScript that opens Terminal in `path`. The path is single-quoted for
    /// the shell first, so `$(...)`, backticks and `$VAR` in a folder name stay
    /// inert, and only then escaped for the AppleScript string that carries it.
    static func terminalCdScript(for path: String) -> String {
        let shellQuoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let scriptEscaped = shellQuoted
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "tell application \"Terminal\"\nactivate\ndo script \"cd \(scriptEscaped)\"\nend tell"
    }

    /// NotchFlow intentionally sends permission handling back to the terminal
    /// rather than attempting to answer an agent's approval request itself.
    /// Open Terminal in the run's working directory so the relevant session is
    /// immediately discoverable without changing the run's approval state.
    func openTerminalForPermission(taskID: UUID) {
        guard let task = tasks.first(where: { $0.id == taskID }) else { return }
        openTerminal(in: task.folder)
    }

    /// Focus the terminal that is waiting for this external session's answer:
    /// the user's own terminal app when one is running (iTerm2, Ghostty, Warp
    /// or Terminal). If none is open, start one in the session's working
    /// folder. No approval is ever sent by NotchFlow.
    func openTerminalForExternalApproval(_ approval: ExternalApproval) {
        for bundleID in Self.knownTerminals {
            if let running = NSRunningApplication.runningApplications(
                withBundleIdentifier: bundleID).first {
                running.activate(options: [.activateIgnoringOtherApps])
                return
            }
        }
        openTerminal(in: approval.folder)
    }

    /// Terminal apps that open a new window in a folder handed to them (the
    /// `open -a <app> <folder>` behaviour), in the order they are preferred.
    /// A user who runs iTerm2, Ghostty or Warp gets that app, not Terminal.app.
    /// Editor-integrated terminals cannot be targeted from outside the editor.
    static let knownTerminals = [
        "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
        "com.apple.Terminal"
    ]

    /// Open a terminal window in `folder`: in a third-party terminal that is
    /// running (the clearest sign it is the one the user works in), else in
    /// Terminal.app via its scripting interface. Falls back to Terminal.app if
    /// the chosen app refuses the folder.
    func openTerminal(in folder: URL) {
        let preferred = Self.knownTerminals.dropLast().first { bundleID in
            !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
        }
        if let preferred,
           let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: preferred) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.open([folder], withApplicationAt: appURL,
                                    configuration: configuration) { _, error in
                guard error != nil else { return }
                Task { @MainActor in Self.openTerminalApp(in: folder) }
            }
            return
        }
        Self.openTerminalApp(in: folder)
    }

    private static func openTerminalApp(in folder: URL) {
        let source = terminalCdScript(for: folder.path)
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        if error != nil, let terminal = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: "com.apple.Terminal") {
            NSWorkspace.shared.open(terminal)
        }
    }
}
