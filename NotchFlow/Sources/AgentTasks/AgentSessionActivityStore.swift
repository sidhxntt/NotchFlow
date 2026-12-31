import Foundation
import AppKit

// MARK: - External Codex / Claude session observation

/// Reads the recent, user-owned JSONL records that Codex and Claude Code write.
/// Approval bridges own the approve/deny connection; this store simply supplies
/// an independent live status, context meter, and sub-agent count per session.
@MainActor
final class AgentSessionActivityStore: ObservableObject {
    static let shared = AgentSessionActivityStore()
    @Published private(set) var sessions: [AgentSessionState] = []
    @Published private(set) var discoveryMessage: String?
    /// The folded notch is only an announcement surface. It shows the newest
    /// non-permission state briefly, then releases the hardware notch while the
    /// persistent session card remains available in the Agent tab.
    @Published private(set) var preview: AgentSessionPreview?

    private struct Marker { let value: AgentSessionMarker; let receivedAt: Date }
    private struct ExternalSessionSnapshot {
        let sessions: [AgentSessionState]
        let codexHierarchy: CodexSessionHierarchy
        let discoveryMessage: String?
    }
    private var markers: [String: Marker] = [:]
    /// Socket markers for a session nothing else has shown yet, held until a
    /// transcript scan finds that session (see `recordExternal`).
    private var heldMarkers: [String: Marker] = [:]
    private static let heldMarkerLifetime: TimeInterval = 60
    /// Terminal rows explicitly cleared from the roster. The source transcript
    /// is never touched; a future active state for the same id can still return.
    private var dismissedCompletedSessionKeys = Set<String>()
    /// Last background scan. Markers can immediately decorate this cached data
    /// without sending filesystem work through the main UI actor.
    private var scannedSessions: [AgentSessionState] = []
    /// When the scan behind `scannedSessions` began reading. A marker older than
    /// this has already been accounted for by the transcript, so it is spent —
    /// see `AgentSessionStatus.isTranscriptObservable`.
    private var scannedAt = Date.distantPast
    /// Shared with the approval bridges so child callbacks can be presented under
    /// their root session without ever changing the callback's own thread ID.
    private var codexHierarchy = CodexSessionHierarchy()
    private var codexHierarchyObservers: [UUID: (CodexSessionHierarchy) -> Void] = [:]
    private var scanInFlight = false
    private var usageImportInFlight = false
    private var lastCodexUsageImportAt: Date?
    private var refreshTimer: Timer?
    private var previewExpiryTimer: Timer?
    private static let codexUsageImportInterval: TimeInterval = 5 * 60
    private static let markerLifetime: TimeInterval = 30 * 60

    private init() {
        refresh()
        // Permission bridges are push-driven and retain their own fast poll.
        // Transcript discovery is deliberately slower: a two-second cadence is
        // still live enough for a roster, without asking the filesystem to walk
        // every Claude root and child directory twice per second forever.
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func record(marker: AgentSessionMarker) {
        guard var normalized = normalized(marker) else { return }
        let markerKey = key(normalized.source, normalized.sessionID)
        if normalized.goal == nil, let retainedGoal = markers[markerKey]?.value.goal {
            normalized = normalized.retaining(goal: retainedGoal)
        }
        if !isTerminal(normalized.status) {
            dismissedCompletedSessionKeys.remove(key(normalized.source, normalized.sessionID))
        }
        markers[markerKey] = Marker(value: normalized, receivedAt: Date())
        rebuild(from: scannedSessions, at: Date())
        refresh()
    }

    /// A marker that arrived on a hook socket.
    ///
    /// The sockets are protected only by file mode, so any process running as
    /// this user can write to them (APR-17). A marker may therefore change the
    /// state of a session NotchFlow already knows — one its transcript scan
    /// found, or one with a pending approval — but it cannot invent a session:
    /// a marker for an unknown id is held, and applied only if a scan finds
    /// that session's transcript within a minute. A real CLI writes its
    /// transcript as it starts, so a genuine first marker is only delayed to the
    /// next scan; a forged "Goal completed" for a made-up session never shows.
    func recordExternal(marker: AgentSessionMarker) {
        guard let normalized = normalized(marker) else { return }
        let markerKey = key(normalized.source, normalized.sessionID)
        // A NotchFlow-launched run is known too: its transcript is never in the
        // scan (`claude -p` writes an sdk-cli one, which the scan leaves out),
        // so without this its goal markers were held and then thrown away.
        let known = markers[markerKey] != nil
            || scannedSessions.contains { key($0.source, $0.id) == markerKey }
            || AgentTaskManager.shared.tasks.contains {
                $0.isRunning && $0.sessionID == normalized.sessionID
            }
        guard known else {
            heldMarkers[markerKey] = Marker(value: marker, receivedAt: Date())
            return
        }
        record(marker: marker)
    }

    /// Drops every marker for `sessionID`: a NotchFlow task card was dismissed.
    /// Its approvals and goals left markers that no transcript scan will ever
    /// settle (launched runs are not in the scan), so they would otherwise
    /// stand as a "Working" row with no project for the markers' 30 minutes
    /// once the card that hid them is gone.
    func forgetMarkers(sessionID: String) {
        let stale = markers.filter { $0.value.value.sessionID == sessionID }.map(\.key)
            + heldMarkers.filter { $0.value.value.sessionID == sessionID }.map(\.key)
        guard !stale.isEmpty else { return }
        for id in stale {
            markers.removeValue(forKey: id)
            heldMarkers.removeValue(forKey: id)
        }
        rebuild(from: scannedSessions, at: Date())
    }

    /// Applies held markers whose session the latest scan found, and forgets
    /// the ones that waited too long.
    private func releaseHeldMarkers(at now: Date) {
        guard !heldMarkers.isEmpty else { return }
        let scannedKeys = Set(scannedSessions.map { key($0.source, $0.id) })
        for (heldKey, held) in heldMarkers {
            if scannedKeys.contains(heldKey) {
                heldMarkers.removeValue(forKey: heldKey)
                record(marker: held.value)
            } else if now.timeIntervalSince(held.receivedAt) > Self.heldMarkerLifetime {
                heldMarkers.removeValue(forKey: heldKey)
            }
        }
    }

    /// Remove only terminal session cards. Active Working, Planning, permission,
    /// and question states are deliberately excluded from this operation.
    func clearCompletedSessions() {
        let completed = sessions.filter { isTerminal($0.status) }
        guard !completed.isEmpty else { return }
        for session in completed {
            let id = key(session.source, session.id)
            dismissedCompletedSessionKeys.insert(id)
            markers.removeValue(forKey: id)
        }
        if let preview, isTerminal(preview.session.status) { self.preview = nil }
        rebuild(from: scannedSessions, at: Date())
    }

    /// The presentation owner for a Codex callback. Unknown sessions remain
    /// independent until the scanner discovers their session metadata.
    func rootSessionID(for source: AgentApprovalSource, sessionID: String) -> String {
        guard source == .codex else { return sessionID }
        return codexHierarchy.rootSessionID(for: sessionID)
    }

    /// Keeps direct terminal permissions on the same visible root as a resumed
    /// transcript, while retaining the original thread ID for the callback.
    func groupedForPresentation(_ approval: AgentApproval) -> AgentApproval {
        let hierarchyRoot = rootSessionID(for: approval.source, sessionID: approval.threadID)
        let hierarchyGrouped = approval.grouped(under: hierarchyRoot)
        return hierarchyGrouped.grouped(under: AgentSessionWorkspaceMatcher.rootID(
            for: hierarchyGrouped,
            among: scannedSessions
        ))
    }

    /// Child session metadata lands asynchronously. Bridges subscribe so already
    /// visible approvals collapse into the parent row as soon as it is known.
    func observeCodexHierarchy(_ observer: @escaping (CodexSessionHierarchy) -> Void) -> UUID {
        let id = UUID()
        codexHierarchyObservers[id] = observer
        return id
    }

    func recordApproval(_ approval: AgentApproval) {
        record(marker: .init(sessionID: approval.sessionGroupID, source: approval.source,
                             status: .needsYou, detail: approval.detail))
    }

    func resolveApproval(_ approval: AgentApproval) {
        let rootID = approval.sessionGroupID
        let id = key(approval.source, rootID)
        guard markers[id]?.value.status == .needsYou else { return }
        record(marker: .init(sessionID: rootID, source: approval.source, status: .working))
    }

    /// Extra context for the non-actionable status cards. Questions and plan
    /// notices are deliberately informational: only a permission request owns
    /// an approval callback and can show controls in the Notch.
    func marker(for state: AgentSessionState) -> AgentSessionMarker? {
        markers[key(state.source, state.id)]?.value
    }

    private func refresh() {
        let now = Date()
        markers = markers.filter {
            let age = now.timeIntervalSince($0.value.receivedAt)
            return age >= 0 && age < Self.markerLifetime
        }
        guard !scanInFlight else {
            rebuild(from: scannedSessions, at: now)
            return
        }
        // Generic mode promises no AI activity (SET-03). The roster is only
        // drawn in Agentic mode, so the two-second walk of every agent CLI's
        // transcript folders, and the Codex usage import, wait until it is on.
        guard NotchCapabilityStore.shared.agenticModeEnabled else {
            rebuild(from: scannedSessions, at: now)
            return
        }
        scanInFlight = true
        let importIsDue = lastCodexUsageImportAt.map {
            now.timeIntervalSince($0) >= Self.codexUsageImportInterval
        } ?? true
        let shouldImportCodexUsage = importIsDue && !usageImportInFlight
        if shouldImportCodexUsage {
            lastCodexUsageImportAt = now
            usageImportInFlight = true
        }
        Task.detached(priority: .utility) { [weak self] in
            let snapshot = autoreleasepool { Self.scanExternalSessions(now: now) }
            await MainActor.run {
                guard let self else { return }
                self.scanInFlight = false
                self.scannedSessions = snapshot.sessions
                // `now`, not the completion time: a marker that arrived while
                // the scan was reading may describe an event written after the
                // file was read, so it must still count as fresher than it.
                self.scannedAt = now
                self.updateCodexHierarchy(snapshot.codexHierarchy)
                self.discoveryMessage = snapshot.discoveryMessage
                self.rebuild(from: snapshot.sessions, at: Date())
                self.releaseHeldMarkers(at: Date())
            }
            // Initial session discovery is latency-sensitive; the token history
            // is not. Publish the small, current roster before starting the
            // eight-day backfill, then keep that backfill out of the UI path.
            if shouldImportCodexUsage {
                await Self.importRecentCodexUsage(now: now)
                await Self.importClaudeWork(now: now)
                await Self.importCodexWork(now: now)
                Self.finishWorkImport(now: now)
                await MainActor.run { self?.usageImportInFlight = false }
            }
        }
    }

    private func rebuild(from scanned: [AgentSessionState], at now: Date) {
        normalizeStoredMarkers()
        var all = scanned
        var indexes = Dictionary(uniqueKeysWithValues: all.enumerated().map { (key($0.element.source, $0.element.id), $0.offset) })
        for (id, marker) in markers {
            if let index = indexes[id] {
                // A marker is a push about something the scan has not seen yet.
                // Once a later scan has read the transcript, the transcript is
                // the better witness for anything it can observe for itself, so
                // a spent marker is dropped instead of being re-applied on every
                // 0.5s rebuild — which is what pinned quiet sessions to Working
                // for the marker's full 30-minute lifetime.
                //
                // A pending permission or question is never in the transcript,
                // so those markers are exempt and hold until they are resolved.
                if marker.value.goal == nil,
                   marker.value.status.isTranscriptObservable, marker.receivedAt < scannedAt {
                    continue
                }
                if let goal = marker.value.goal { all[index].goal = goal }
                else { all[index].apply(status: marker.value.status) }
            } else {
                // A session the scan has not read yet (just after launch, or a
                // transcript still being created) still has a folder: the hook
                // that sent the marker reported its cwd. Without it the row
                // reads "External session" until the next scan.
                let directory = marker.value.workingDirectory
                all.append(.init(id: marker.value.sessionID, source: marker.value.source,
                                 status: marker.value.status,
                                 projectName: Self.projectName(for: directory),
                                 workingDirectory: directory, goal: marker.value.goal))
                indexes[id] = all.count - 1
            }
        }
        all.removeAll { session in
            let id = key(session.source, session.id)
            guard dismissedCompletedSessionKeys.contains(id) else { return false }
            // A revived session must always return; only its prior terminal
            // incarnation remains hidden after the user clears it.
            if isTerminal(session.status) { return true }
            dismissedCompletedSessionKeys.remove(id)
            return false
        }
        let next = all.sorted {
            rank($0.status) == rank($1.status) ? $0.id < $1.id : rank($0.status) > rank($1.status)
        }
        // A preview is only valid while its session remains in the live roster.
        // Once a CLI closes/ages out and the scanner drops that session, keeping
        // the old preview would make the folded UI report stale "Working" state.
        if let preview,
           !next.contains(where: { $0.id == preview.session.id && $0.source == preview.session.source }) {
            self.preview = nil
            previewExpiryTimer?.invalidate()
            previewExpiryTimer = nil
        }
        announceChangedStatus(in: next, at: now)
        // The scanner is intentionally quiet when no actual state changed. This
        // avoids rebuilding the entire glass panel every refresh tick.
        if next != sessions { sessions = next }
    }

    private func announceChangedStatus(in next: [AgentSessionState], at now: Date) {
        let prior = Dictionary(uniqueKeysWithValues: sessions.map { (key($0.source, $0.id), $0) })
        guard let changed = next.first(where: {
            let previous = prior[key($0.source, $0.id)]
            if $0.goal != previous?.goal, $0.goal?.status.previewLabel != nil { return true }
            return $0.status != .needsYou && previous?.status != $0.status
        }) else { return }
        let previous = prior[key(changed.source, changed.id)]
        let announcement: AgentSessionPreviewAnnouncement
        if changed.goal != previous?.goal, let goal = changed.goal,
           goal.status.previewLabel != nil {
            announcement = .goal(goal.status)
        } else {
            announcement = .session(changed.status)
        }
        preview = AgentSessionPreview(session: changed, announcement: announcement, shownAt: now)
        previewExpiryTimer?.invalidate()
        previewExpiryTimer = Timer.scheduledTimer(withTimeInterval: AgentSessionPreview.duration,
                                                   repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, let preview = self.preview,
                      !preview.isVisible(at: Date()) else { return }
                self.preview = nil
            }
        }
    }

    private func rank(_ status: AgentSessionStatus) -> Int {
        switch status { case .needsYou: 4; case .question: 3; case .planning, .planReady: 2; case .working: 1; case .done, .interrupted: 0 }
    }
    private func isTerminal(_ status: AgentSessionStatus) -> Bool {
        status.isClearable
    }
    private func key(_ source: AgentApprovalSource, _ id: String) -> String { "\(source.rawValue):\(id)" }

    private func normalized(_ marker: AgentSessionMarker) -> AgentSessionMarker? {
        let hierarchyRoot = rootSessionID(for: marker.source, sessionID: marker.sessionID)
        // A child is allowed to lift live activity and a permission request
        // into the root's shared card. Its own terminal event is different:
        // completing (or closing) one delegated task says nothing about the
        // root's turn. The Codex hierarchy catches raw hook markers, while the
        // explicit flag preserves the same rule for grouped Claude approvals.
        if !marker.maySettleRootSession(hierarchyRoot: hierarchyRoot) { return nil }
        let presentationID: String
        if let workingDirectory = marker.workingDirectory {
            let probe = AgentApproval(id: "marker:\(marker.sessionID)", threadID: hierarchyRoot,
                                      itemID: "marker", title: "", workingDirectory: workingDirectory,
                                      source: marker.source, sessionGroupID: hierarchyRoot)
            presentationID = AgentSessionWorkspaceMatcher.rootID(for: probe, among: scannedSessions)
        } else {
            presentationID = hierarchyRoot
        }
        return AgentSessionMarker(sessionID: presentationID, source: marker.source, status: marker.status,
                                  isSubagent: marker.isSubagent,
                                  detail: marker.detail, options: marker.options,
                                  workingDirectory: marker.workingDirectory, goal: marker.goal)
    }

    private func normalizeStoredMarkers() {
        var rekeyed: [String: Marker] = [:]
        for marker in markers.values {
            guard let next = normalized(marker.value) else { continue }
            let nextKey = key(next.source, next.sessionID)
            if let existing = rekeyed[nextKey], existing.receivedAt >= marker.receivedAt { continue }
            rekeyed[nextKey] = Marker(value: next, receivedAt: marker.receivedAt)
        }
        markers = rekeyed
    }

    private func updateCodexHierarchy(_ next: CodexSessionHierarchy) {
        let merged = codexHierarchy.merging(next)
        guard merged != codexHierarchy else { return }
        codexHierarchy = merged
        normalizeStoredMarkers()
        codexHierarchyObservers.values.forEach { $0(merged) }
    }

    private nonisolated static func scanExternalSessions(now: Date) -> ExternalSessionSnapshot {
        let codex = codexSessions(now: now)
        let claude = claudeSessions(now: now)
        let sessions = codex.sessions + claude.sessions
        return .init(sessions: sessions, codexHierarchy: codex.hierarchy,
                     discoveryMessage: AgentTranscriptDiscovery.message(
                        transcriptsFound: codex.transcriptsFound + claude.transcriptsFound,
                        recognizedSessions: sessions.count
                     ))
    }

    /// Codex stores provider-reported counters in its local JSONL transcripts.
    /// They are cumulative per session, so `CodexTranscriptUsage` converts them
    /// to timestamped deltas before they enter the local ledger.
    private nonisolated static func importRecentCodexUsage(now: Date) async {
        // The meter's own cutoff, so an event this offers is one it still keeps.
        let oldest = TokenUsageHorizon.oldestCountable(now: now)
        for file in recentCodexFiles(since: oldest, now: now).sorted(by: { $0.modifiedAt > $1.modifiedAt }) {
            let url = file.url
            // Two bounds, both load-bearing on a long-lived session.
            //
            // A rollout left running for weeks reaches hundreds of megabytes,
            // and this used to read every one of them whole, every five
            // minutes, re-deriving thousands of events the ledger had already
            // stored and re-encoding each one. Reading a bounded tail is enough:
            // `incrementalEvents` works from differences between consecutive
            // counter records, so it only needs the recent ones, and the first
            // record in the window is spent establishing the baseline.
            guard importedCodexUsage(url, modifiedAt: file.fileModifiedAt) == false,
                  let data = read(url, limit: 4 * 1024 * 1024, tail: true) else { continue }
            // The second bound is time: an actively-written file always looks
            // changed, so the mtime check above can never skip it. Only events
            // newer than the newest one already taken from this file are worth
            // offering to the ledger.
            let sessionID = url.deletingPathExtension().lastPathComponent
            // The persisted through-date, or — when it is missing (first run
            // after an update, or the defaults write was lost) — the newest
            // event the meter already counted from this session under any
            // identifier, so a changed identifier scheme can't count it again.
            let alreadyImportedThrough = max(
                importedCodexUsageThrough(url),
                TokenMeter.shared.newestCountedDate(identifierPrefix: "codex:\(sessionID):") ?? .distantPast)
                // `session_meta` is the rollout's first line, which a tail read
                // of a long rollout does not reach; the facts read the head.
                let facts = codexFacts(url, modifiedAt: file.fileModifiedAt)
                // Only sessions someone worked in, in a folder of their own —
                // which includes the `codex exec` agents NotchFlow launched
                // itself, though the roster leaves those out (see
                // `AgentSessionOrigin.countsCodexUsage`).
                if let facts {
                    let launched = TokenMeter.shared.isNotchFlowCodexSession(facts.identity.id)
                        || TokenMeter.shared.isNotchFlowCodexSession(facts.identity.parentID)
                    guard AgentSessionOrigin.countsCodexUsage(background: facts.background,
                                                              launchedByNotchFlow: launched,
                                                              cwd: facts.cwd) else { continue }
                }
                let project = projectKey(for: facts?.cwd) ?? lines(data).first(where: { $0["type"] as? String == "session_meta" })
                    .flatMap { $0["payload"] as? [String: Any] }
                    .flatMap { projectKey(for: string($0["cwd"])) }
                if let context = CodexTranscriptContext.latest(in: data) {
                    TokenMeter.shared.recordContext(provider: "Codex", project: project, used: context.used,
                                                    window: context.window, at: file.modifiedAt)
                }
                var newest = alreadyImportedThrough
                for event in CodexTranscriptUsage.incrementalEvents(in: data, identifierPrefix: "codex:\(sessionID)")
                where event.timestamp >= oldest && event.timestamp <= now
                    && event.timestamp > alreadyImportedThrough {
                    TokenMeter.shared.record(input: event.input, output: event.output,
                                         provider: "Codex", recordedAt: event.timestamp,
                                         identifier: event.id, project: project)
                    newest = max(newest, event.timestamp)
            }
            noteCodexUsageImported(url, through: newest)
            // A fresh install can have hundreds of old rollouts. Cooperatively
            // yielding alone immediately resumes on the same idle core; this
            // small cadence leaves room for the resting notch and input work
            // while a durable backfill continues in the background.
            try? await Task.sleep(for: .milliseconds(250))
            await Task.yield()
        }
    }

    /// Counts every Claude transcript, the subagents' included: each subagent
    /// has a file of its own, and on a machine that uses them they are most of
    /// what is spent.
    ///
    /// One read feeds both the token meter and Stats' agent work. How far it
    /// got is kept with the agent work, so a launch continues where the last
    /// one stopped.
    private nonisolated static func importClaudeWork(now: Date) async {
        let oldest = TokenUsageHorizon.oldestCountable(now: now)
        // All of them, however old: the first pass is Stats' history.
        for file in claudeTranscripts.recent(since: .distantPast, now: now)
        // A Workflow's journal repeats its agents' results, not their usage.
        where file.url.lastPathComponent != "journal.jsonl" {
            // An unchanged transcript has nothing new to offer, and a machine
            // with plugins has thousands of them.
            guard let source = pendingWorkSource(file, now: now, make: claudeWorkSource) else { continue }
            autoreleasepool { importClaudeWork(file, source: source, oldest: oldest) }
            await pauseImport()
        }
    }

    private nonisolated static func importClaudeWork(_ file: AgentTranscriptFiles.Entry,
                                                     source: AgentWorkArchive.Source, oldest: Date) {
        var source = source
        let prefix = "claude:\(source.sessionID)"
        // The meter keeps "No project" as no project at all.
        let project = source.project == AIActivityProject.externalSessions ? nil : source.project
        if !source.isSubagent, let project {
            TokenMeter.shared.assign(project: project, toEventsWithPrefix: prefix + ":")
        }
        var events: [AgentWorkEvent] = []
        guard let offset = ClaudeTranscriptReader.read(file.url, from: source.offset, settled: source.settled,
                                                       consume: { events += $0 }) else { return }
        // Up to this moment, not the pass's start: reading continues past these
        // events next time, so one dropped here is never offered again.
        let readAt = Date()
        TokenMeter.shared.record(events.compactMap { event in
            guard case .usage(let id, let counts) = event.kind,
                  event.date >= oldest, event.date <= readAt else { return nil }
            return .init(id: "\(prefix):\(id)", timestamp: event.date, input: counts.input, output: counts.output)
        }, provider: "Claude", project: project)
        source.offset = offset
        AgentWorkStore.shared.update { $0.add(events, from: file.url.path, source: source) }
    }

    /// Codex's side of Stats' agent work. Its tokens reach the meter through
    /// `importRecentCodexUsage`.
    private nonisolated static func importCodexWork(now: Date) async {
        for file in recentCodexFiles(since: .distantPast, now: now) {
            guard var source = pendingWorkSource(file, now: now, make: codexWorkSource) else { continue }
            autoreleasepool {
                var context = source.codex ?? .init()
                var events: [AgentWorkEvent] = []
                guard let offset = CodexTranscriptReader.read(file.url, from: source.offset, context: &context,
                                                              consume: { events += $0 }) else { return }
                source.offset = offset
                source.codex = context
                AgentWorkStore.shared.update { $0.add(events, from: file.url.path, source: source) }
            }
            await pauseImport()
        }
    }

    /// Ends a pass: forgets transcripts that are gone, and saves.
    private nonisolated static func finishWorkImport(now: Date) {
        let known = Set((claudeTranscripts.recent(since: .distantPast, now: now)
            + recentCodexFiles(since: .distantPast, now: now)).map(\.url.path))
        // An empty listing is a folder that could not be read, not a machine
        // whose every session was deleted.
        let exists: (String) -> Bool = { known.isEmpty || known.contains($0) }
        let today = Calendar.current.startOfDay(for: now)
        let (total, isMissingSome) = AgentWorkStore.shared.read { archive in
            (archive.totalTokens, archive.sources.keys.contains { !exists($0) })
        }
        // Only when there is something to do: a change rewrites the file.
        if isMissingSome || today != workTidiedOn {
            AgentWorkStore.shared.update { $0.tidy(existing: exists, now: now) }
            workTidiedOn = today
        }
        TokenMeter.shared.raiseTotal(toAtLeast: total)
        AgentWorkStore.shared.save(finishedPass: true)
    }

    /// Between transcripts. A first pass can have gigabytes to read, so it
    /// leaves room for the resting notch, and saves as it goes.
    private nonisolated static func pauseImport() async {
        workReadsSinceSave += 1
        if workReadsSinceSave >= 40 {
            workReadsSinceSave = 0
            AgentWorkStore.shared.save()
        }
        try? await Task.sleep(for: .milliseconds(250))
    }

    /// Touched only by the one import pass that can run at a time.
    private nonisolated(unsafe) static var workReadsSinceSave = 0
    private nonisolated(unsafe) static var workTidiedOn: Date?

    /// Where to continue reading `file`, or nil when it holds nothing new or is
    /// not a session someone worked in. A transcript read while its last
    /// message was still open is read once more after it settles, though the
    /// file has not changed since.
    private nonisolated static func pendingWorkSource(
        _ file: AgentTranscriptFiles.Entry, now: Date,
        make: (AgentTranscriptFiles.Entry) -> WorkSourceAnswer
    ) -> AgentWorkArchive.Source? {
        let path = file.url.path
        let settled = now.timeIntervalSince(file.fileModifiedAt) >= ClaudeTranscriptReader.settledAfter
        let (known, background) = AgentWorkStore.shared.read { ($0.sources[path], $0.isBackground(path)) }
        guard !background else { return nil }
        if var known {
            // The archive's dates have been through JSON, which can cost the
            // last digit.
            if abs(known.modifiedAt.timeIntervalSince(file.fileModifiedAt)) < 0.001, known.settled || !settled { return nil }
            known.modifiedAt = file.fileModifiedAt
            known.settled = settled
            return known
        }
        switch make(file) {
        case .source(var source):
            source.settled = settled
            return source
        case .background:
            AgentWorkStore.shared.update { $0.noteBackground(path) }
            return nil
        case .unknown:
            return nil
        }
    }

    private enum WorkSourceAnswer {
        case source(AgentWorkArchive.Source)
        /// A plugin's or script's run, for good.
        case background
        /// Too new to say.
        case unknown
    }

    /// Whose work a Claude transcript holds. Its start says so, and that never
    /// changes.
    private nonisolated static func claudeWorkSource(_ file: AgentTranscriptFiles.Entry) -> WorkSourceAnswer {
        let url = file.url
        guard let data = read(url, limit: 1024 * 1024, tail: false) else { return .unknown }
        let subagents = url.path.range(of: "/subagents/")
        let root = subagents.map { URL(fileURLWithPath: String(url.path[..<$0.lowerBound]) + ".jsonl") }
        // Shown per project, and only for sessions someone worked in: a
        // plugin's background runs are not the user's projects. NotchFlow's own
        // agents run the same way, and are.
        let fileSession = (root ?? url).deletingPathExtension().lastPathComponent
        let launched = TokenMeter.shared.isNotchFlowClaudeSession(fileSession)
        if !launched, AgentSessionOrigin.isBackgroundClaude(transcript: data) { return .background }
        let entries = lines(data)
        guard let cwd = claudeLaunchFolder(url, entries: entries) else { return .unknown }
        guard launched || AgentSessionOrigin.isUserClaude(
            entrypoint: entries.lazy.compactMap { string($0["entrypoint"]) }.first, cwd: cwd) else { return .background }
        // A subagent is its session's work, in its session's project, even in
        // a worktree or scratchpad of its own.
        let rootFolder = root.flatMap { root in
            read(root, limit: 1024 * 1024, tail: false).flatMap { claudeLaunchFolder(root, entries: lines($0)) }
        }
        let sessionID = entries.lazy.compactMap { string($0["sessionId"]) ?? string($0["session_id"]) }.first ?? fileSession
        return .source(.init(modifiedAt: file.fileModifiedAt, sessionID: sessionID,
                             project: AIActivityProject.display(projectKey(for: rootFolder ?? cwd)),
                             agent: "Claude", isSubagent: root != nil))
    }

    private nonisolated static func codexWorkSource(_ file: AgentTranscriptFiles.Entry) -> WorkSourceAnswer {
        guard let facts = codexFacts(file.url, modifiedAt: file.fileModifiedAt) else { return .unknown }
        let launched = TokenMeter.shared.isNotchFlowCodexSession(facts.identity.id)
            || TokenMeter.shared.isNotchFlowCodexSession(facts.identity.parentID)
        guard AgentSessionOrigin.countsCodexUsage(background: facts.background, launchedByNotchFlow: launched,
                                                  cwd: facts.cwd) else { return .background }
        return .source(.init(modifiedAt: file.fileModifiedAt, sessionID: facts.identity.id,
                             project: AIActivityProject.display(projectKey(for: facts.cwd)),
                             agent: "Codex", isSubagent: facts.identity.parentID != nil))
    }

    private struct CodexRecord {
        let id: String; let parent: String?; let child: Bool
        /// An auto-review thread: kept in the hierarchy, left out of the badge.
        var reviewer = false
        /// The turn facts the status came from, so it can be re-resolved once
        /// the session's live children are known.
        var activity: AgentSessionStatus = .working
        var completed = false
        var aborted = false
        let state: AgentSessionState
    }
    private struct CodexSessionSnapshot {
        let sessions: [AgentSessionState]
        let hierarchy: CodexSessionHierarchy
        let transcriptsFound: Int
    }
    private nonisolated static func codexSessions(now: Date) -> CodexSessionSnapshot {
        let files = recentCodexFiles(since: now.addingTimeInterval(-AgentSessionObservation.activeFileWindow), now: now)
            .filter { $0.url.lastPathComponent.hasPrefix("rollout-") }
            .sorted { $0.modifiedAt > $1.modifiedAt }
        let records = files.compactMap { parseCodex($0.url, modifiedAt: $0.modifiedAt,
                                                    cacheModifiedAt: $0.fileModifiedAt, now: now) }
        let hierarchy = CodexSessionHierarchy(parentBySessionID: Dictionary(
            uniqueKeysWithValues: records.compactMap { record in
                guard record.child, let parent = record.parent else { return nil }
                return (record.id, parent)
            }))
        let activeChildIDs = Set(records.lazy
            .filter { $0.child && !$0.reviewer && !$0.state.status.isSettled }
            .map(\.id))
        let sessions = records.filter { !$0.child }.map { record -> AgentSessionState in
            var state = record.state
            state.subagentCount = hierarchy.activeSubagentCount(for: record.id,
                                                                activeIDs: activeChildIDs)
            // Children still working: the parent waiting on them (`wait_agent`
            // is often silent for minutes) is not stalled, and a turn that
            // ended while they run is not done.
            if state.subagentCount > 0 {
                state.status = record.activity
                    .resolved(terminal: AgentSessionTerminal.inferred(
                        completed: record.completed, aborted: record.aborted, inactiveFor: 0))
                    .holdingOpen(activeSubagents: state.subagentCount)
            }
            return state
        }
        return .init(sessions: sessions, hierarchy: hierarchy, transcriptsFound: files.count)
    }

    /// Everything about a rollout that comes from its bytes, and therefore only
    /// changes when the file does.
    private struct CodexFileFacts {
        let identity: CodexSessionIdentity
        let activity: AgentSessionStatus
        let completed: Bool
        let aborted: Bool
        let used: Int?
        let window: Int?
        let model: String?
        let cwd: String?
        let goal: AgentGoal?
        let autoApprovals: Bool
        /// A `codex exec` or MCP-served run, not a person in a session.
        let background: Bool
        /// Started by NotchFlow's own app-server client; its task card stands
        /// for it, so the roster leaves it out. Usage still counts it.
        let launchedByNotchFlow: Bool
    }

    /// Parsed rollouts, keyed by path and invalidated by size and modification
    /// date.
    ///
    /// The roster rescans twice a second, and a long-lived Codex session's
    /// rollout grows without bound — one session left running for nineteen days
    /// accounted for most of 322 MB across six live files here. Re-reading and
    /// re-parsing that on every tick pinned a core at 110% to re-derive bytes
    /// that had not changed. A file whose size and mtime both match what we last
    /// saw cannot have new content, so the parse is reused and only the clock is
    /// re-applied.
    private nonisolated(unsafe) static var codexFactsCache: [String: (stamp: String, facts: CodexFileFacts)] = [:]
    private nonisolated static let codexFactsLock = NSLock()

    /// Whether this rollout has already been imported at exactly this
    /// modification date. Records the date as a side effect, so a caller that
    /// gets `false` is the one that must do the reading.
    private nonisolated(unsafe) static var importedCodexUsageAt: [String: Date] = [:]

    private nonisolated static func importedCodexUsage(_ url: URL, modifiedAt: Date) -> Bool {
        codexFactsLock.lock(); defer { codexFactsLock.unlock() }
        if importedCodexUsageAt[url.path] == modifiedAt { return true }
        importedCodexUsageAt[url.path] = modifiedAt
        return false
    }

    /// The newest event timestamp already taken from this rollout. Everything at
    /// or before it is in the ledger under an identifier the ledger would only
    /// deduplicate, so re-offering it is pure cost.
    ///
    /// Persisted: kept in memory only, every relaunch re-read each rollout's
    /// tail and re-offered every event in it, leaving the identifiers as the
    /// only thing between those events and the total. Entries are dropped once
    /// their date is past the identifier retention window, when nothing that
    /// old can be offered anyway.
    private nonisolated(unsafe) static var importedCodexUsageThroughDate: [String: Date] = {
        let stored = UserDefaults.standard.dictionary(forKey: codexImportedThroughKey) as? [String: Double] ?? [:]
        return stored.mapValues { Date(timeIntervalSince1970: $0) }
    }()
    private nonisolated static let codexImportedThroughKey = "stats.tokens.codexImportedThrough.v1"

    private nonisolated static func importedCodexUsageThrough(_ url: URL) -> Date {
        codexFactsLock.lock(); defer { codexFactsLock.unlock() }
        return importedCodexUsageThroughDate[url.path] ?? .distantPast
    }

    private nonisolated static func noteCodexUsageImported(_ url: URL, through date: Date) {
        codexFactsLock.lock()
        guard importedCodexUsageThroughDate[url.path] != date else {
            codexFactsLock.unlock()
            return
        }
        importedCodexUsageThroughDate[url.path] = date
        let oldest = Date().addingTimeInterval(-TokenUsageHorizon.identifierRetention)
        importedCodexUsageThroughDate = importedCodexUsageThroughDate.filter { $0.value >= oldest }
        let stored = importedCodexUsageThroughDate.mapValues(\.timeIntervalSince1970)
        codexFactsLock.unlock()
        UserDefaults.standard.set(stored, forKey: codexImportedThroughKey)
    }

    private nonisolated static func codexFacts(_ url: URL, modifiedAt: Date) -> CodexFileFacts? {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
        let stamp = "\(modifiedAt.timeIntervalSince1970):\(size)"

        codexFactsLock.lock()
        let cached = codexFactsCache[url.path]
        codexFactsLock.unlock()
        if let cached, cached.stamp == stamp { return cached.facts }

        guard let head = read(url, limit: 256 * 1024, tail: false),
              let meta = lines(head).first(where: { $0["type"] as? String == "session_meta" })?["payload"] as? [String: Any],
              let identity = CodexTranscriptStatus.identity(in: meta) else { return nil }
        let tailData = read(url, limit: 1024 * 1024, tail: true) ?? Data()
        let tailEntries = lines(tailData)
        let context = CodexTranscriptContext.latest(in: tailData)
        // Both plan mode and the turn-terminal events are read by
        // `CodexTranscriptStatus`, which scopes completion to the newest turn
        // (a rollout keeps every earlier turn's `task_complete`) and matches
        // `turn_aborted` inside its `event_msg` envelope, where Codex actually
        // writes it.
        let signals = CodexTranscriptStatus.signals(in: tailEntries)
        let facts = CodexFileFacts(
            identity: identity,
            activity: CodexTranscriptStatus.activity(in: tailEntries),
            completed: signals.completed,
            aborted: signals.aborted,
            used: context?.used,
            window: context?.window ?? number(meta["context_window"]),
            model: string(meta["model"]) ?? tailEntries.reversed().compactMap { item in
                guard let payload = item["payload"] as? [String: Any] else { return nil }
                return string(payload["model"])
            }.first,
            cwd: string(meta["cwd"]),
            goal: CodexTranscriptStatus.goal(in: tailEntries),
            autoApprovals: AgentAutoModePolicy.isCodexAutoReview(
                CodexTranscriptStatus.approvalsReviewer(in: tailEntries))
                || CodexTranscriptStatus.neverAsks(in: tailEntries),
            background: AgentSessionOrigin.isBackgroundCodex(source: meta["source"],
                                                             originator: string(meta["originator"])),
            launchedByNotchFlow: AgentSessionOrigin.isNotchFlowCodex(originator: string(meta["originator"])))

        codexFactsLock.lock()
        codexFactsCache[url.path] = (stamp, facts)
        codexFactsLock.unlock()
        return facts
    }

    private nonisolated static func parseCodex(_ url: URL, modifiedAt: Date,
                                                cacheModifiedAt: Date, now: Date) -> CodexRecord? {
        guard let facts = codexFacts(url, modifiedAt: cacheModifiedAt) else { return nil }
        // Only sessions someone is working in, in a folder of their own, and
        // not NotchFlow's own runs, which have their task card. A sub-agent is
        // kept here for the hierarchy and judged by its parent.
        guard facts.identity.isSubagent
                || (!facts.background && !facts.launchedByNotchFlow
                    && AgentSessionOrigin.isUserFolder(facts.cwd)) else { return nil }
        let identity = facts.identity
        let id = identity.id
        let used = facts.used
        let window = facts.window
        let model = facts.model
        // Only this part depends on the clock, so it is recomputed every tick
        // even on a cache hit: a turn that was working ten seconds ago may have
        // stalled since without the file changing at all.
        // An open question is waiting on the user, not stalled: it never ages
        // into Closed.
        let idle = facts.activity == .question ? 0 : max(0, now.timeIntervalSince(modifiedAt))
        let resolvedStatus = facts.activity.resolved(terminal: AgentSessionTerminal.inferred(
            completed: facts.completed, aborted: facts.aborted, inactiveFor: idle))
        return .init(id: id, parent: identity.parentID, child: identity.isSubagent,
                     reviewer: identity.isApprovalReviewer,
                     activity: facts.activity, completed: facts.completed, aborted: facts.aborted,
                     state: .init(id: id, source: .codex, status: resolvedStatus,
                                  contextUsed: used,
                                  contextWindow: used.map { _ in
                                      AgentModelContextWindow.window(
                                          reported: window,
                                          model: model, source: .codex, observedUsed: used)
                                  },
                                  projectName: projectName(for: facts.cwd), modelName: model,
                                  workingDirectory: facts.cwd, goal: facts.goal,
                                  autoApprovals: facts.autoApprovals,
                                  lastActivityAt: modifiedAt))
    }

    /// Everything in a Claude transcript derived from bytes rather than time.
    /// Keeping the parsed reading, rather than its final status, is important:
    /// an unchanged unfinished transcript can still become stalled.
    private struct ClaudeFileFacts {
        let id: String?
        let used: Int?
        let reading: AgentTranscriptReading
        let workingDirectory: String?
        let launchDirectory: String?
        let model: String?
        let planSummary: String?
        let autoApprovals: Bool
        /// How the session was started (`cli`, `claude-vscode`, `sdk-cli`…).
        let entrypoint: String?

        /// A session someone is working in, not a plugin's worker or a script.
        var isUserSession: Bool {
            AgentSessionOrigin.isUserClaude(entrypoint: entrypoint, cwd: workingDirectory)
        }
    }

    private nonisolated(unsafe) static var claudeFactsCache: [String: (stamp: String, facts: ClaudeFileFacts, lastUsed: Date)] = [:]
    private nonisolated static let claudeFactsLock = NSLock()
    private nonisolated static let claudeFactsCacheCapacity = 512
    private nonisolated static let claudeFactsUnusedLifetime: TimeInterval = 60

    /// Transcripts of plugin runs, which are never shown. How a session was
    /// started does not change, so once recognised a file is not read again;
    /// a busy plugin writes to hundreds of them.
    private nonisolated(unsafe) static var backgroundClaudeTranscripts = Set<String>()

    private nonisolated static func withoutBackgroundRuns(_ files: [AgentTranscriptFiles.Entry]) -> [AgentTranscriptFiles.Entry] {
        claudeFactsLock.lock()
        let background = backgroundClaudeTranscripts
        claudeFactsLock.unlock()
        return files.filter { !background.contains($0.url.path) }
    }

    private nonisolated static func claudeFacts(_ url: URL, modifiedAt: Date) -> ClaudeFileFacts? {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
        let stamp = "\(modifiedAt.timeIntervalSince1970):\(size)"

        claudeFactsLock.lock()
        if let cached = claudeFactsCache[url.path], cached.stamp == stamp {
            claudeFactsCache[url.path] = (cached.stamp, cached.facts, Date())
            claudeFactsLock.unlock()
            return cached.facts
        }
        claudeFactsLock.unlock()

        guard let data = read(url, limit: 160 * 1024, tail: true) else { return nil }
        if AgentSessionOrigin.isBackgroundClaude(transcript: data) {
            claudeFactsLock.lock()
            backgroundClaudeTranscripts.insert(url.path)
            claudeFactsLock.unlock()
            return nil
        }
        let entries = lines(data)
        var used: Int?
        for item in entries.reversed() {
            guard item["type"] as? String == "assistant",
                  let usage = (item["message"] as? [String: Any])?["usage"] as? [String: Any]
            else { continue }
            used = (number(usage["input_tokens"]) ?? 0)
                + (number(usage["cache_read_input_tokens"]) ?? 0)
                + (number(usage["cache_creation_input_tokens"]) ?? 0)
            break
        }
        let facts = ClaudeFileFacts(
            id: ClaudeTranscriptStatus.sessionID(in: entries),
            used: used,
            reading: ClaudeTranscriptStatus.reading(in: entries),
            workingDirectory: entries.reversed().compactMap { string($0["cwd"]) }.first,
            launchDirectory: claudeLaunchFolder(url, entries: entries),
            model: ClaudeTranscriptStatus.modelName(in: entries),
            planSummary: ClaudeTranscriptStatus.planSummary(in: entries),
            autoApprovals: AgentAutoModePolicy.isClaudeAuto(ClaudeTranscriptStatus.permissionMode(in: entries)),
            entrypoint: entries.reversed().compactMap { string($0["entrypoint"]) }.first
        )
        claudeFactsLock.lock()
        claudeFactsCache[url.path] = (stamp, facts, Date())
        if claudeFactsCache.count > claudeFactsCacheCapacity {
            // Only what recent scans no longer ask for. A plugin can leave more
            // than `capacity` transcripts in the window, and evicting ones the
            // next scan needs made every scan read and parse all of them again.
            let cutoff = Date().addingTimeInterval(-claudeFactsUnusedLifetime)
            claudeFactsCache = claudeFactsCache.filter { $0.value.lastUsed >= cutoff }
        }
        claudeFactsLock.unlock()
        return facts
    }

    private nonisolated(unsafe) static var claudeLaunchFolders: [String: String] = [:]

    /// The folder a Claude session was started in (`AIActivityProject.launchFolder`),
    /// found from the entries already read, else from the start of the file for
    /// a session that has since moved elsewhere. Remembered per transcript,
    /// because it never changes. Falls back to the newest recorded folder.
    private nonisolated static func claudeLaunchFolder(_ url: URL, entries: [[String: Any]]) -> String? {
        claudeFactsLock.lock()
        let known = claudeLaunchFolders[url.path]
        claudeFactsLock.unlock()
        if let known { return known }
        let claudeFolder = url.deletingLastPathComponent().lastPathComponent
        func match(_ entries: [[String: Any]]) -> String? {
            entries.lazy.compactMap { string($0["cwd"]) }
                .compactMap { AIActivityProject.launchFolder(claudeFolder: claudeFolder, from: $0) }.first
        }
        // Child transcripts sit in a `subagents` folder that names no project.
        guard !url.path.contains("/subagents/") else { return entries.reversed().compactMap { string($0["cwd"]) }.first }
        var found = match(entries)
        if found == nil, let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            found = (try? handle.read(upToCount: 1024 * 1024)).flatMap { match(lines($0)) }
        }
        guard let found else { return entries.reversed().compactMap { string($0["cwd"]) }.first }
        claudeFactsLock.lock()
        claudeLaunchFolders[url.path] = found
        claudeFactsLock.unlock()
        return found
    }

    private nonisolated(unsafe) static var workflowJournalCache: [String: (modifiedAt: Date, journal: ClaudeWorkflowJournal)] = [:]

    /// A live run's journal, parsed again only when the file changes: it holds
    /// every agent's full result, and the roster rescans every two seconds.
    private nonisolated static func workflowJournal(_ url: URL, modifiedAt: Date) -> ClaudeWorkflowJournal? {
        claudeFactsLock.lock()
        let cached = workflowJournalCache[url.path]
        claudeFactsLock.unlock()
        if let cached, cached.modifiedAt == modifiedAt { return cached.journal }
        guard let data = try? Data(contentsOf: url) else { return nil }
        let journal = ClaudeWorkflowJournal(data: data)
        claudeFactsLock.lock()
        workflowJournalCache[url.path] = (modifiedAt, journal)
        claudeFactsLock.unlock()
        return journal
    }

    private nonisolated(unsafe) static var workflowPhasesCache: [String: [String]] = [:]

    /// The steps a run's saved script declares. Read once: the copy saved for a
    /// run is what that run started from.
    private nonisolated static func workflowPhases(_ script: URL) -> [String] {
        claudeFactsLock.lock()
        let cached = workflowPhasesCache[script.path]
        claudeFactsLock.unlock()
        if let cached { return cached }
        guard let text = try? String(contentsOf: script, encoding: .utf8) else { return [] }
        let phases = ClaudeWorkflowRun.plannedPhases(inScript: text)
        claudeFactsLock.lock()
        workflowPhasesCache[script.path] = phases
        claudeFactsLock.unlock()
        return phases
    }

    private struct ClaudeSessionSnapshot {
        let sessions: [AgentSessionState]
        let transcriptsFound: Int
    }

    private nonisolated static func claudeSessions(now: Date) -> ClaudeSessionSnapshot {
        let recent = claudeTranscripts.recent(
            since: now.addingTimeInterval(-AgentSessionObservation.activeFileWindow), now: now)
        // A child transcript is anywhere under `<root session>/subagents/`.
        var files: [AgentTranscriptFiles.Entry] = []
        var children: [String: [AgentTranscriptFiles.Entry]] = [:]
        for file in recent {
            if let range = file.url.path.range(of: "/subagents/") {
                children[String(file.url.path[..<range.lowerBound]), default: []].append(file)
            } else {
                files.append(file)
            }
        }
        files = withoutBackgroundRuns(files)
        let configuredModel = claudeConfiguredModel()
        let proven = claudeProvenWindows(files: files, now: now)
        let sessions = files.compactMap { parseClaude($0.url, modifiedAt: $0.modifiedAt,
                                                              cacheModifiedAt: $0.fileModifiedAt, now: now,
                                                              childFiles: children[$0.url.deletingPathExtension().path] ?? [],
                                                              configuredModel: configuredModel,
                                                              provenWindows: proven) }
        return .init(sessions: sessions, transcriptsFound: withoutBackgroundRuns(files).count)
    }

    /// The long-context tier each Claude model has proven on this machine.
    ///
    /// A Claude transcript never records its window, and the `[1m]` opt-in is
    /// not always in settings: a plan can run Opus on 1M by default. The one
    /// hard evidence is occupancy — a session holding 350k is not on a 200k
    /// window — and it holds for every session of that same model, so a fresh
    /// session at 40k reads against 1M rather than "40k / 200k · 20%".
    ///
    /// Remembered for a while so a restart doesn't drop back to 200k until a
    /// session crosses it again; re-proven by every scan that sees one.
    private nonisolated static let provenWindowsKey = "agent.claude.provenContextWindows"
    private nonisolated static let provenWindowLifetime: TimeInterval = 14 * 24 * 60 * 60

    private nonisolated static func claudeProvenWindows(files: [AgentTranscriptFiles.Entry], now: Date) -> [String: Int] {
        let defaults = UserDefaults.standard
        let saved = (defaults.dictionary(forKey: provenWindowsKey) as? [String: [String: Double]]) ?? [:]
        var stored = saved
        stored = stored.filter { now.timeIntervalSince1970 - ($0.value["at"] ?? 0) < provenWindowLifetime }
        for file in files {
            guard let facts = claudeFacts(file.url, modifiedAt: file.fileModifiedAt),
                  let model = facts.model?.lowercased(),
                  let tier = AgentModelContextWindow.provenTier(source: .claude, used: facts.used)
            else { continue }
            let known = Int(stored[model]?["window"] ?? 0)
            stored[model] = ["window": Double(max(known, tier)), "at": now.timeIntervalSince1970]
        }
        // Saved when something was learned, or hourly to keep it from expiring,
        // rather than on every scan.
        let isCurrent = saved.count == stored.count && stored.allSatisfy { model, value in
            saved[model]?["window"] == value["window"] && (value["at"] ?? 0) - (saved[model]?["at"] ?? 0) < 60 * 60
        }
        if !isCurrent { defaults.set(stored, forKey: provenWindowsKey) }
        return stored.compactMapValues { $0["window"].map(Int.init) }
    }

    /// The `model` the user set in Claude Code's settings, e.g. `opus[1m]`.
    /// The transcript records only the API id (`claude-opus-…`), never the
    /// `[1m]` that opts a session into the 1M context window, so this is the
    /// one place that choice can be read back from.
    private nonisolated static func claudeConfiguredModel() -> String? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/settings.json", isDirectory: false)
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return string(object["model"])
    }

    /// The model id whose window applies: the configured one when it declares
    /// a larger window *and* names the same family the session is running
    /// (a session switched to another model with `/model` keeps its own).
    nonisolated static func claudeWindowModel(transcript model: String?, configured: String?) -> String? {
        guard let configured, configured.lowercased().contains("[1m]") else { return model }
        let family = configured.lowercased().replacingOccurrences(of: "[1m]", with: "")
            .split(separator: "-").first.map(String.init) ?? ""
        guard let model else { return configured }
        let id = model.lowercased()
        return family.isEmpty || id.contains(family) || family == "claude" ? configured : model
    }

    private nonisolated static func parseClaude(_ url: URL, modifiedAt: Date,
                                                 cacheModifiedAt: Date, now: Date,
                                                 childFiles: [AgentTranscriptFiles.Entry],
                                                 configuredModel: String?,
                                                 provenWindows: [String: Int] = [:]) -> AgentSessionState? {
        // The newest entry carrying a session id, not literally the last line:
        // `file-history-snapshot` (and other bookkeeping records) have none and
        // are routinely appended last, which used to drop the session entirely.
        guard let facts = claudeFacts(url, modifiedAt: cacheModifiedAt), let id = facts.id,
              facts.isUserSession else { return nil }
        let used = facts.used
        // Claude keeps each root transcript beside a directory named after that
        // session; its child transcripts live inside that directory's `subagents`.
        // The badge counts only children that are *still working*: the directory
        // keeps every child the session ever ran, so counting the folder reported
        // sub-agents in the past tense — "6" long after all six had finished.
        let subdir = url.deletingLastPathComponent()
            .appendingPathComponent(url.deletingPathExtension().lastPathComponent, isDirectory: true)
            .appendingPathComponent("subagents", isDirectory: true)
        // "Still working" is read from the child's meta file first: a background
        // agent waiting on a long command looks stalled to the transcript rule.
        // Workflow agents sit one level deeper, in `subagents/workflows/wf_<id>/`,
        // and end with their run's record in `<root>/workflows/wf_<id>.json`.
        let runRecords = subdir.deletingLastPathComponent().appendingPathComponent("workflows", isDirectory: true)
        // `childFiles` includes each run's journal, whose writes are activity
        // too; only the `agent-` files are counted as agents below.
        var runEnded: [String: Bool] = [:]
        var journals: [String: ClaudeWorkflowJournal] = [:]
        var newestRunWrite: [String: Date] = [:]
        for child in childFiles {
            guard let run = ClaudeSubagentActivity.workflowRunID(forTranscript: child.url) else { continue }
            if runEnded[run] == nil {
                runEnded[run] = FileManager.default.fileExists(
                    atPath: runRecords.appendingPathComponent(run + ".json").path)
            }
            newestRunWrite[run] = max(newestRunWrite[run] ?? .distantPast, child.modifiedAt)
            if runEnded[run] == false, child.url.lastPathComponent == "journal.jsonl" {
                journals[run] = workflowJournal(child.url, modifiedAt: child.fileModifiedAt)
            }
        }
        let ownChildren = childFiles.count { child in
            guard ClaudeSubagentActivity.agentID(forTranscript: child.url) != nil else { return false }
            let run = ClaudeSubagentActivity.workflowRunID(forTranscript: child.url)
            // Counted from the journal below, with the run's own line.
            if let run, journals[run] != nil { return false }
            guard let childFacts = claudeFacts(child.url, modifiedAt: child.fileModifiedAt) else { return false }
            let meta = (try? Data(contentsOf: ClaudeSubagentActivity.metaURL(forTranscript: child.url)))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            return ClaudeSubagentActivity.isWorking(
                meta: meta, reading: childFacts.reading,
                inactiveFor: max(0, now.timeIntervalSince(child.modifiedAt)),
                workflowRunEnded: run.flatMap { runEnded[$0] } ?? false)
        }
        let liveRuns = newestRunWrite.filter { run, newest in
            ClaudeSubagentActivity.workflowRunHoldsOpen(
                recordExists: runEnded[run] ?? false,
                newestAgentWriteAge: max(0, now.timeIntervalSince(newest)))
        }.keys.sorted()
        let scriptsFolder = runRecords.appendingPathComponent("scripts", isDirectory: true)
        let scripts = liveRuns.isEmpty ? [] : (try? FileManager.default.contentsOfDirectory(
            atPath: scriptsFolder.path)) ?? []
        let workflows = liveRuns.map { run in
            let name = ClaudeWorkflowRun.name(runID: run, scriptFiles: scripts)
            return ClaudeWorkflowRun(
                id: run, name: name,
                plannedPhases: name.map { workflowPhases(scriptsFolder.appendingPathComponent("\($0)-\(run).js")) } ?? [],
                journal: journals[run] ?? .init())
        }
        let children = ownChildren + workflows.reduce(0) { $0 + $1.runningAgents }
        // Launching background agents or a Workflow ends the root turn at once,
        // so its own transcript reads Done while they run. Hold it open until
        // they finish.
        // While delegated work is live, the root's own silence is waiting, not
        // a stall (a foreground agent call can run for many minutes).
        let delegated = children + workflows.count
        let resolvedStatus = facts.reading
            .resolved(inactiveFor: delegated > 0 ? 0 : max(0, now.timeIntervalSince(modifiedAt)))
            .holdingOpen(activeSubagents: delegated)
        let workingDirectory = facts.workingDirectory
        let model = facts.model
        // A Claude transcript never records its window, so it is derived from
        // the model id and the session's own occupancy rather than assumed.
        let window = used.map { _ in
            AgentModelContextWindow.window(for: claudeWindowModel(transcript: model, configured: configuredModel),
                                           source: .claude, observedUsed: used,
                                           proven: model.flatMap { provenWindows[$0.lowercased()] })
        }
        return .init(id: id, source: .claude, status: resolvedStatus,
                     contextUsed: used, contextWindow: window, subagentCount: children,
                     workflows: workflows,
                     projectName: projectName(for: facts.launchDirectory), modelName: model,
                     workingDirectory: workingDirectory, launchDirectory: facts.launchDirectory,
                     planSummary: facts.planSummary,
                     autoApprovals: facts.autoApprovals,
                     lastActivityAt: modifiedAt)
    }

    /// Codex shards transcripts by calendar date. Looking in just those recent
    /// folders avoids repeatedly traversing the user's entire CLI history.
    /// Codex rollouts, by when they were last written.
    ///
    /// Delegates to `AgentTranscriptFiles` rather than computing which
    /// `YYYY/MM/DD` folders to open: a session created weeks ago and still
    /// running lives in an old folder with a current mtime, and the folder-span
    /// version could never see it. See that type for the full account.
    private nonisolated static func recentCodexFiles(since: Date, now: Date) -> [AgentTranscriptFiles.Entry] {
        codexTranscripts.recent(since: since, now: now)
    }

    private nonisolated static let codexTranscripts = AgentTranscriptIndex(
        root: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/sessions", isDirectory: true))
    private nonisolated static let claudeTranscripts = AgentTranscriptIndex(
        root: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects", isDirectory: true))

    private nonisolated static func read(_ url: URL, limit: Int, tail: Bool) -> Data? {
        AgentTranscriptFiles.read(url, limit: limit, tail: tail)
    }
    private nonisolated static func lines(_ data: Data) -> [[String: Any]] { String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } }
    private nonisolated static func string(_ value: Any?) -> String? { guard let value = value as? String else { return nil }; let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines); return trimmed.isEmpty ? nil : trimmed }
    /// The roster's short project label: the folder name of the project key,
    /// so a session in a git worktree reads as the repository it belongs to.
    private nonisolated static func projectName(for workingDirectory: String?) -> String? {
        guard let key = projectKey(for: workingDirectory) else { return nil }
        let name = (key as NSString).lastPathComponent
        return name.isEmpty || name == "/" ? nil : name
    }

    /// What usage and the AI activity monitor group a session under: its full
    /// working directory (OBS-04, two folders with one name stay apart), or the
    /// main repository when that directory is a linked git worktree (OBS-05).
    /// The worktree's own `.git` file names its repository; once the worktree
    /// is deleted, `AIActivityProject.key` still recognises the usual layouts.
    ///
    /// A session opened in another Claude session's scratchpad belongs to that
    /// session's project, wherever its transcript says that is.
    nonisolated static func projectKey(for workingDirectory: String?) -> String? {
        let raw = scratchpadProject(for: workingDirectory ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let path = (raw as NSString).standardizingPath
        guard path != "/" else { return nil }
        if let contents = try? String(contentsOfFile: path + "/.git", encoding: .utf8),
           let repository = AIActivityProject.repositoryRoot(fromGitFile: contents, worktree: path) {
            return repository
        }
        return AIActivityProject.key(forWorkingDirectory: path)
    }

    private nonisolated(unsafe) static var scratchpadProjects: [String: String] = [:]

    /// The folder of the session that owns the scratchpad `path` is in, or
    /// `path` itself when it is in none or the owner's transcript is gone.
    /// Remembered per owner: it is asked on every scan and every redraw of the
    /// AI activity view.
    private nonisolated static func scratchpadProject(for path: String) -> String {
        var folder = path
        // A scratchpad session can itself have a scratchpad.
        for _ in 0..<4 {
            guard let owner = AgentSessionOrigin.scratchpadOwner(of: folder) else { break }
            claudeFactsLock.lock()
            let known = scratchpadProjects[owner.sessionID]
            claudeFactsLock.unlock()
            if let known { folder = known; continue }
            let transcript = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".claude/projects", isDirectory: true)
                .appendingPathComponent(owner.projectFolder, isDirectory: true)
                .appendingPathComponent(owner.sessionID + ".jsonl")
            guard let data = read(transcript, limit: 160 * 1024, tail: true),
                  let cwd = claudeLaunchFolder(transcript, entries: lines(data)) else { break }
            claudeFactsLock.lock()
            scratchpadProjects[owner.sessionID] = cwd
            claudeFactsLock.unlock()
            folder = cwd
        }
        return folder
    }

    private nonisolated static func number(_ value: Any?) -> Int? { if let value = value as? Int { return value }; return (value as? NSNumber)?.intValue }
}
