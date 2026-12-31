import Foundation

/// The odometer behind Settings → Stats' **Tokens** figure.
///
/// One rule, and everything else follows from it: **this counts only what a
/// provider actually reported.** No estimate from character counts, no "about
/// four characters to a token" — a request whose response carries a `usage`
/// block adds its numbers here, and a request that reports nothing adds nothing.
/// A figure the user can't verify is worth having only if it's the real one.
///
/// The consequence is that the meter starts at zero on the version that
/// introduced it: nothing on disk from before then recorded a `usage` block, and
/// inventing one retroactively is exactly the estimate this refuses to make. The
/// tile's ⓘ says so, naming the version and the day counting began.
///
/// Unlike the rest of the pane, this is *not* derived from the archive — it's a
/// running total in `UserDefaults`, because the tokens a request spent are not a
/// property of the row it left behind (a title generation leaves no row; a
/// resumed agent run leaves one row for many calls). It only ever moves forward,
/// including across a Clear: the archive's Clear removes *rows*, and the tokens
/// those requests actually cost were still spent. An odometer, not a tally of
/// what's currently on disk.
final class TokenMeter: @unchecked Sendable {
    static let shared = TokenMeter()

    /// What the pane needs to draw the tile and write its note.
    struct Reading: Equatable {
        var total: Int
        /// When the first token was counted, and the app version it was counted
        /// on — the "counting started here" the ⓘ names. `nil` until the first
        /// request reports usage.
        var since: Date?
        var sinceVersion: String?
    }

    /// A short, provider-scoped record of values the CLI or API actually
    /// reported. This deliberately stores consumption, never an inferred plan
    /// limit: the monitor can say what happened in a local time window without
    /// pretending it knows a subscription's remaining allowance.
    struct UsageWindow: Equatable {
        var input: Int
        var output: Int
        var startsAt: Date
        var endsAt: Date

        var total: Int { input + output }
    }

    enum LocalWindow: Sendable {
        case fiveHours
        case week
    }

    private struct UsageEvent: Codable {
        let identifier: String?
        var project: String?
        let date: Date
        let provider: String
        let input: Int
        let output: Int
    }

    struct ProjectActivity: Identifiable, Equatable {
        let id: String
        let project: String
        let providers: [String]
        let sessionCount: Int
        let contextUsed: Int?
        let contextWindow: Int?
        /// The session ids behind `sessionCount`, so live sessions that also
        /// have recorded usage are not counted a second time.
        var sessionIDs: Set<String> = []
    }

    private struct ContextEvent: Codable {
        let date: Date
        let project: String?
        let used: Int
        let window: Int?
    }

    private let lock = NSLock()
    /// Serializes writes to the identifier journal. Taken before `lock` is
    /// released, so the journal is written in the order the set changed.
    private let identifierIOLock = NSLock()
    private let defaults: UserDefaults
    private let ledger: TokenLedger?
    private var total: Int
    private var since: Date?
    private var sinceVersion: String?
    private var events: [UsageEvent]
    private var latestContextByProvider: [String: ContextEvent]
    /// Every identifier already counted — kept for longer than `events`, so an
    /// importer re-offering an event after it was pruned from the window can't
    /// add it to the lifetime total again (see `CountedUsageIdentifiers`).
    private var counted: CountedUsageIdentifiers
    private let identifierJournal: TokenLedger?
    private var lastIdentifierPrune = Date()
    /// Identifiers of stored events that have no project yet — the only ones
    /// a re-offer can still add something to.
    private var projectless: Set<String>
    /// Codex threads NotchFlow's own agents started (see
    /// `LaunchedSessionRegistry`).
    private var launchedCodex: LaunchedSessionRegistry

    private enum Key {
        static let total = "stats.tokens.total"
        static let since = "stats.tokens.since"
        static let sinceVersion = "stats.tokens.sinceVersion"
        static let events = "stats.tokens.events.v1"
        static let providerContexts = "stats.tokens.providerContexts.v1"
        static let launchedCodex = "stats.tokens.notchFlowCodexThreads.v1"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        total = defaults.integer(forKey: Key.total)
        since = defaults.object(forKey: Key.since) as? Date
        sinceVersion = defaults.string(forKey: Key.sinceVersion)
        let legacyEvents = (defaults.data(forKey: Key.events)).flatMap {
            try? JSONDecoder().decode([UsageEvent].self, from: $0)
        } ?? []
        ledger = AppSupportPaths.appDirectory.map {
            TokenLedger(url: $0.appendingPathComponent("TokenEvents.jsonl", isDirectory: false))
        }
        let journalEvents = ledger.flatMap { journal in
            try? journal.records().compactMap { try? JSONDecoder().decode(UsageEvent.self, from: $0) }
        } ?? []
        let loadedEvents = journalEvents.isEmpty ? legacyEvents : journalEvents
        events = loadedEvents
        // Migration is intentionally after both decodes have succeeded. The
        // legacy blob remains the recovery copy if Application Support cannot
        // be created or its first atomic write fails.
        if !legacyEvents.isEmpty, journalEvents.isEmpty, let ledger,
           let records = try? legacyEvents.map({ try JSONEncoder().encode($0) }),
           (try? ledger.replace(with: records)) != nil {
            defaults.removeObject(forKey: Key.events)
        }
        latestContextByProvider = (defaults.data(forKey: Key.providerContexts)).flatMap {
            try? JSONDecoder().decode([String: ContextEvent].self, from: $0)
        } ?? [:]
        launchedCodex = (defaults.data(forKey: Key.launchedCodex)).flatMap {
            try? JSONDecoder().decode(LaunchedSessionRegistry.self, from: $0)
        } ?? LaunchedSessionRegistry()

        identifierJournal = AppSupportPaths.appDirectory.map {
            TokenLedger(url: $0.appendingPathComponent("TokenIdentifiers.jsonl", isDirectory: false))
        }
        var counted = CountedUsageIdentifiers(records: (try? identifierJournal?.records()) ?? [])
        // Seeded from the events too: an install that counted before this
        // journal existed has its last eight days' identifiers only there.
        var seeded = false
        for event in loadedEvents {
            if let identifier = event.identifier, counted.insert(identifier, eventDate: event.date) { seeded = true }
        }
        let pruned = counted.prune(now: Date())
        self.counted = counted
        projectless = Set(loadedEvents.lazy.filter { $0.project == nil }.compactMap(\.identifier))
        if seeded || pruned { try? identifierJournal?.replace(with: counted.records()) }
    }

    /// The newest event date counted under an identifier starting with
    /// `identifierPrefix` — how far a transcript importer already got with
    /// one session, whatever identifier scheme it used at the time.
    func newestCountedDate(identifierPrefix: String) -> Date? {
        lock.lock(); defer { lock.unlock() }
        return counted.newestDate(withPrefix: identifierPrefix)
    }

    /// Notes a Codex thread NotchFlow's own agent started, so the transcript
    /// importer counts its usage even though Codex marks it `exec`.
    func noteNotchFlowCodexSession(_ threadID: String) {
        lock.lock()
        launchedCodex.register(threadID, at: Date())
        launchedCodex.prune(now: Date())
        let saved = launchedCodex
        lock.unlock()
        if let encoded = try? JSONEncoder().encode(saved) { defaults.set(encoded, forKey: Key.launchedCodex) }
    }

    func isNotchFlowCodexSession(_ threadID: String?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return launchedCodex.contains(threadID)
    }

    /// The same, for Claude: NotchFlow's agents run headless, exactly like the
    /// plugin workers Stats leaves out.
    func noteNotchFlowClaudeSession(_ sessionID: String) {
        let key = "claude:" + sessionID
        lock.lock()
        let known = launchedCodex.contains(key)
        lock.unlock()
        if !known { noteNotchFlowCodexSession(key) }
    }

    func isNotchFlowClaudeSession(_ sessionID: String) -> Bool { isNotchFlowCodexSession("claude:" + sessionID) }

    /// Add one request's reported usage.
    ///
    /// `input` is everything the model read — prompt plus, on providers that
    /// bill them separately, cache reads and cache writes; the caller folds
    /// those in, because only it knows its provider's spelling. Both sides are
    /// summed into one figure: the tile says "tokens", and a user asking how
    /// much they've run through the notch means the whole exchange, not one
    /// direction of it.
    ///
    /// Safe to call from any thread — every provider reports from whatever queue
    /// its stream is being parsed on.
    func record(input: Int, output: Int, provider: String = "Chat",
                recordedAt: Date = Date(), identifier: String? = nil, project: String? = nil) {
        add([.init(input: input, output: output, provider: provider, recordedAt: recordedAt,
                   identifier: identifier, project: project)])
    }

    /// Adds a batch read from one session's transcript, with one write to disk
    /// for all of it.
    func record(_ events: [CodexTranscriptUsageEvent], provider: String, project: String?) {
        add(events.map {
            .init(input: $0.input, output: $0.output, provider: provider, recordedAt: $0.timestamp,
                  identifier: $0.id, project: project)
        })
    }

    private struct Report {
        let input: Int
        let output: Int
        let provider: String
        let recordedAt: Date
        let identifier: String?
        let project: String?
    }

    /// The most events kept. A heavy eight days with subagents is about 16,000.
    private static let eventCapacity = 60_000

    private func add(_ reports: [Report]) {
        let reports = reports.filter { max(0, $0.input) + max(0, $0.output) > 0 }
        guard !reports.isEmpty else { return }
        let now = Date()
        var added: [UsageEvent] = []
        var newIdentifiers: [Data] = []
        var changedProject = false
        lock.lock()
        for report in reports {
            if let identifier = report.identifier {
                // An identified event is one an importer may offer again. Past the
                // window its identifier could already be forgotten by the time it
                // is, so it is not counted at all rather than possibly twice.
                guard TokenUsageHorizon.acceptsIdentified(eventDate: report.recordedAt, now: now) else { continue }
                if counted.contains(identifier) {
                    // The transcript importer intentionally re-offers known events
                    // so a changed tail can fill any gap. A duplicate that adds no
                    // data is not a persistence event: rewriting the complete
                    // journal for each one turned an initial history import into
                    // sustained 100% CPU.
                    if report.project != nil, projectless.remove(identifier) != nil,
                       let index = events.firstIndex(where: { $0.identifier == identifier }),
                       events[index].project == nil {
                        events[index].project = report.project
                        changedProject = true
                    }
                    continue
                }
                counted.insert(identifier, eventDate: report.recordedAt)
                if report.project == nil { projectless.insert(identifier) }
                if let record = CountedUsageIdentifiers.record(identifier: identifier, date: report.recordedAt) {
                    newIdentifiers.append(record)
                }
            }
            let event = UsageEvent(identifier: report.identifier, project: report.project, date: report.recordedAt,
                                   provider: report.provider,
                                   input: max(0, report.input), output: max(0, report.output))
            total += event.input + event.output
            events.append(event)
            added.append(event)
        }
        guard !added.isEmpty else {
            let savedEvents = events
            lock.unlock()
            if changedProject { persist(events: savedEvents) }
            return
        }
        let stampNeeded = since == nil
        if stampNeeded {
            since = Date()
            sinceVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        }
        // A seven-day monitor needs one extra day of slack around a calendar
        // boundary — the same cutoff the importers offer from. The cap also
        // prevents an unusually chatty session from turning the journal into
        // an unbounded event archive. Neither cut forgets what was counted:
        // that is `counted`'s job, on its own longer window.
        let oldest = TokenUsageHorizon.oldestCountable(now: now)
        let before = events.count
        events.removeAll { $0.date < oldest }
        if events.count > Self.eventCapacity {
            // By date, not position: a backfill appends old events last. A tenth
            // of slack, so a full list is not rewritten for every new event.
            events.sort { $0.date < $1.date }
            events.removeFirst(events.count - Self.eventCapacity * 9 / 10)
        }
        let rewrite = events.count != before || changedProject
        let (newTotal, stamp, version, savedEvents) = (total, since, sinceVersion, events)

        // The identifier journal: one appended line per new identifier, and an
        // hourly rewrite once some have aged out.
        var identifierSnapshot: [Data]?
        if now.timeIntervalSince(lastIdentifierPrune) > 60 * 60 {
            lastIdentifierPrune = now
            if counted.prune(now: now) { identifierSnapshot = counted.records() }
        }
        identifierIOLock.lock()
        lock.unlock()
        if let identifierSnapshot {
            try? identifierJournal?.replace(with: identifierSnapshot)
        } else {
            try? identifierJournal?.append(newIdentifiers)
        }
        identifierIOLock.unlock()

        defaults.set(newTotal, forKey: Key.total)
        if stampNeeded {
            defaults.set(stamp, forKey: Key.since)
            defaults.set(version, forKey: Key.sinceVersion)
        }
        persist(appending: added, snapshot: savedEvents, compacted: rewrite)
    }

    /// Moves the lifetime total up to `known`, the tokens Stats' agent work holds
    /// on its own. The logs it was first read from go back further than this
    /// meter's eight days, so "all time" could be less than the last 30 days.
    /// Never adds the two together: much of both is the same usage.
    func raiseTotal(toAtLeast known: Int) {
        lock.lock()
        guard known > total else { lock.unlock(); return }
        total = known
        let stamp = since ?? Date()
        since = stamp
        lock.unlock()
        defaults.set(known, forKey: Key.total)
        defaults.set(stamp, forKey: Key.since)
    }

    /// Files every stored event of one session under `project`. An importer
    /// calls it with the folder the session was started in, which moves events
    /// recorded under a subfolder the session had stepped into at the time.
    func assign(project: String, toEventsWithPrefix prefix: String) {
        lock.lock()
        var changed = false
        for index in events.indices where events[index].project != project {
            guard let identifier = events[index].identifier, identifier.hasPrefix(prefix) else { continue }
            events[index].project = project
            projectless.remove(identifier)
            changed = true
        }
        let savedEvents = events
        lock.unlock()
        if changed { persist(events: savedEvents) }
    }

    var reading: Reading {
        lock.lock(); defer { lock.unlock() }
        return Reading(total: total, since: since, sinceVersion: sinceVersion)
    }

    /// Real local consumption for a provider over the trailing five hours or
    /// seven days. Rolling, not bucketed: the vendors' own limit windows start
    /// from activity this app can't see, so a fixed bucket's "resets at" would
    /// be a number that only looked like theirs.
    func usage(provider: String, window: LocalWindow, now: Date = Date(), project: String? = nil) -> UsageWindow {
        let span: TimeInterval
        switch window {
        case .fiveHours: span = 5 * 60 * 60
        case .week: span = 7 * 24 * 60 * 60
        }
        let bounds = (now.addingTimeInterval(-span), now.addingTimeInterval(1))
        lock.lock(); defer { lock.unlock() }
        let source = provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let keys = pathKeys()
        let matching = events.filter { event in
            event.provider.lowercased() == source
                && project.map { AIActivityProject.canonical(event.project, among: keys) == $0 } ?? true
                && event.date >= bounds.0 && event.date < bounds.1
        }
        return UsageWindow(input: matching.reduce(0) { $0 + $1.input },
                           output: matching.reduce(0) { $0 + $1.output },
                           startsAt: bounds.0, endsAt: bounds.1)
    }

    func usage(project: String, window: LocalWindow, now: Date = Date()) -> UsageWindow {
        let calendar = Calendar.autoupdatingCurrent
        let start: Date
        let end: Date
        switch window {
        case .fiveHours:
            let day = calendar.startOfDay(for: now)
            start = calendar.date(byAdding: .hour, value: calendar.component(.hour, from: now) / 5 * 5, to: day) ?? day
            end = calendar.date(byAdding: .hour, value: 5, to: start) ?? now
        case .week:
            start = calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? calendar.startOfDay(for: now)
            end = calendar.date(byAdding: .day, value: 7, to: start) ?? now
        }
        lock.lock(); defer { lock.unlock() }
        let keys = pathKeys()
        let matching = events.filter {
            AIActivityProject.canonical($0.project, among: keys) == project && $0.date >= start && $0.date < end
        }
        return .init(input: matching.reduce(0) { $0 + $1.input }, output: matching.reduce(0) { $0 + $1.output }, startsAt: start, endsAt: end)
    }

    /// Every project recorded as a full path. Called with `lock` held. Used to
    /// fold entries recorded under a bare folder name (before OBS-04) into the
    /// one path with that name (`AIActivityProject.canonical`).
    private func pathKeys() -> Set<String> {
        Set((events.map(\.project) + latestContextByProvider.values.map(\.project))
            .compactMap { $0 }.filter { $0.contains("/") })
    }

    func projectActivities() -> [ProjectActivity] {
        lock.lock(); defer { lock.unlock() }
        let keys = pathKeys()
        let grouped = Dictionary(grouping: events) { AIActivityProject.canonical($0.project, among: keys) }
        return grouped.map { project, entries in
            let sessions = Set(entries.compactMap { event -> String? in
                guard let id = event.identifier else { return nil }
                let parts = id.split(separator: ":")
                return parts.count >= 3 ? parts.dropFirst().dropLast().joined(separator: ":") : nil
            })
            let context = latestContextByProvider.values
                .filter { AIActivityProject.canonical($0.project, among: keys) == project }
                .max { $0.date < $1.date }
            return .init(id: project, project: project,
                         providers: Array(Set(entries.map(\.provider))).sorted(), sessionCount: sessions.count,
                         contextUsed: context?.used, contextWindow: context?.window, sessionIDs: sessions)
        }.sorted { $0.project.localizedCaseInsensitiveCompare($1.project) == .orderedAscending }
    }

    func recordContext(provider: String, project: String? = nil, used: Int, window: Int?, at date: Date = Date()) {
        guard used > 0 else { return }
        let normalized = provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        lock.lock()
        let key = normalized + "|" + (project ?? "External sessions")
        if let existing = latestContextByProvider[key], existing.date > date {
            lock.unlock()
            return
        }
        latestContextByProvider[key] = .init(date: date, project: project, used: used, window: window)
        let saved = latestContextByProvider
        lock.unlock()
        if let encoded = try? JSONEncoder().encode(saved) {
            defaults.set(encoded, forKey: Key.providerContexts)
        }
    }

    private func persist(appending added: [UsageEvent], snapshot: [UsageEvent], compacted: Bool) {
        guard let ledger else {
            persist(events: snapshot)
            return
        }
        if compacted {
            persist(events: snapshot)
            return
        }
        guard let encoded = try? added.map({ try JSONEncoder().encode($0) }),
              (try? ledger.append(encoded)) != nil else {
            // A full defaults snapshot is less efficient, but it is safer than
            // accepting a reported token count that disappears on restart.
            persist(events: snapshot)
            return
        }
        defaults.removeObject(forKey: Key.events)
    }

    private func persist(events: [UsageEvent]) {
        guard let ledger else {
            if let encoded = try? JSONEncoder().encode(events) { defaults.set(encoded, forKey: Key.events) }
            return
        }
        guard let records = try? events.map({ try JSONEncoder().encode($0) }),
              (try? ledger.replace(with: records)) != nil else {
            if let encoded = try? JSONEncoder().encode(events) { defaults.set(encoded, forKey: Key.events) }
            return
        }
        defaults.removeObject(forKey: Key.events)
    }
}
