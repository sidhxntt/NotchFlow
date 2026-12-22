import EventKit
import Foundation

/// Why a reminder write failed, so the idle view can show the right recovery
/// hint (grant Reminders access vs. a generic retry) instead of a raw
/// EventKit message.
enum RemindersError: LocalizedError {
    /// TCC denied Reminders access (or the user clicked "Don't Allow").
    case permissionDenied
    /// No default list to file into (no Reminders account configured).
    case noList
    /// Anything else, carrying the EventKit message for debugging.
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return L("reminders.error.permission")
        case .noList:
            return L("reminders.error.noList")
        case .saveFailed(let msg):
            return msg
        }
    }
}

/// Files time-bound lines into Apple's Reminders app via EventKit.
///
/// This is the second half of the note branch's split: the intent engine only
/// decides ask-vs-note (a *semantic* read); whether a note is a **reminder** is
/// a *structural* read — does the line name a future point in time? — answered
/// deterministically by `futureDate(in:)` below. The date that decides the
/// routing is the same date filed as the reminder's due date, so the "Remind"
/// hint and the alarm that fires later can never disagree.
///
/// Unlike `NotesService` there's no AppleScript here: EventKit talks to the
/// reminders store directly. `requestFullAccessToReminders` is natively async
/// (its callback arrives off-main after the one-time TCC prompt), so the
/// main-thread deadlock dance the Notes path needs doesn't apply.
enum RemindersService {
    /// The live EventKit connection. NOT a `static let`: an `EKEventStore` caches
    /// the TCC grant it was created under for its whole lifetime, so if the user
    /// revokes Reminders access in System Settings and re-grants it, a store made
    /// before the revoke keeps reporting the *old* state — `requestFullAccess…`
    /// returns `granted: false` forever and the app loops the user back to
    /// Settings until relaunch. `currentStore()` rebuilds the instance whenever the
    /// system authorization status no longer matches the one the cached store was
    /// born under, so a fresh connection picks up the new grant without a restart.
    private static var _store = EKEventStore()
    /// The authorization status at the moment `_store` was created. A mismatch
    /// against the live status means a revoke/regrant happened out from under us.
    private static var _storeStatus = EKEventStore.authorizationStatus(for: .reminder)
    /// Guards the lazy rebuild — `createReminder` can be called from the main
    /// thread while a prior request's callback runs on EventKit's queue.
    private static let storeLock = NSLock()

    /// The store to use for this operation, rebuilt if Reminders authorization has
    /// changed since the cached one was created. Always call this instead of
    /// touching `_store` directly so a revoke→regrant is picked up live.
    private static func currentStore() -> EKEventStore {
        storeLock.lock()
        defer { storeLock.unlock() }
        let status = EKEventStore.authorizationStatus(for: .reminder)
        if status != _storeStatus {
            _store = EKEventStore()
            _storeStatus = status
        }
        return _store
    }

    // MARK: - Date detection (what makes a note a reminder)

    /// System date parser for natural English phrasing such as "tomorrow 3pm"
    /// and "friday".
    /// Created once; matching a one-line string costs well under a millisecond,
    /// so callers can run it synchronously per keystroke.
    private static let detector =
        try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue)

    /// The first *future* moment named in `text`, or `nil` when there isn't one.
    /// Past references ("met john last tuesday") return dates behind now and are
    /// filtered out — remembering the past is a note, not a reminder.
    ///
    /// Hindi and Hinglish time words ("kal subah 9 baje") are read through their
    /// English phrasing first (`HinglishDatePhrase`); the detector is English
    /// only and would otherwise find no date, or a bare number, in them.
    ///
    /// Three corrections around the detector (CAP-05, rules in `ReminderPhrase`):
    /// "in 90 minutes" is read by hand, since the detector finds nothing there; a
    /// bare time already gone today ("at 9am" typed at 10) means tomorrow rather
    /// than "not a reminder"; and "every <weekday>" moves the first alarm onto
    /// that weekday, keeping the time the line named.
    static func futureDate(in text: String) -> Date? {
        guard !text.isEmpty else { return nil }
        if let english = HinglishDatePhrase.normalize(text),
           let date = detectedFutureDate(in: english) {
            return date
        }
        return detectedFutureDate(in: text)
    }

    private static func detectedFutureDate(in text: String) -> Date? {
        let now = Date()
        if let offset = ReminderPhrase.relativeOffset(in: text) {
            return now.addingTimeInterval(offset)
        }
        guard let detector else { return nil }
        var found: Date?
        for match in detector.matches(in: text, options: [], range: NSRange(text.startIndex..., in: text)) {
            guard let date = match.date else { continue }
            if date > now { found = date; break }
            let phrase = (text as NSString).substring(with: match.range)
            if let rolled = ReminderPhrase.rolledForward(date, phrase: phrase, now: now) {
                found = rolled
                break
            }
        }
        guard let due = found else { return nil }
        if let weekday = ReminderPhrase.recurringWeekday(in: text) {
            return ReminderPhrase.anchor(due, toWeekday: weekday)
        }
        return due
    }

    // MARK: - Recurrence detection

    /// The repeat pattern named in `text`, or `nil` for a one-shot line. This is
    /// the keyword companion to `futureDate(in:)`: NSDataDetector finds *when* the
    /// first fire is, this finds *whether it repeats*. Plain lowercased substring
    /// checks (no regex — avoids escaping pitfalls) over the phrasings the app's
    /// users actually type. A `.weekly(nil)` means "repeats weekly but no
    /// specific weekday was named" — `write` resolves that to the due date's own
    /// weekday (so "remind me weekly" typed on a Thursday repeats on Thursdays).
    /// Weekday-specific patterns are checked BEFORE the generic weekly fallback.
    enum RecurrenceKind: Equatable {
        case daily
        case weekly(EKWeekday?)
        case monthly
    }

    static func recurrenceKind(in text: String) -> RecurrenceKind? {
        let s = text.lowercased()
        func has(_ needles: [String]) -> Bool { needles.contains { s.contains($0) } }

        // Monthly is checked first so it never gets shadowed by a stray
        // "week" or "day" substring elsewhere in the line.
        if has(["every month", "each month", "monthly"]) {
            return .monthly
        }

        // Specific weekday must precede the generic weekly check. Whole words and
        // every short form ("every fri", "each thurs"), not just "every mon".
        if let weekday = ReminderPhrase.recurringWeekday(in: text),
           let day = EKWeekday(rawValue: weekday) {
            return .weekly(day)
        }

        // Generic weekly (no day named) — resolved against the due date in `write`.
        if has(["every week", "each week", "weekly"]) {
            return .weekly(nil)
        }

        // Daily.
        if has(["every day", "each day", "everyday", "daily", "every morning",
                "every night", "every evening"]) {
            return .daily
        }

        return nil
    }

    /// A *synthetic* base date for a recurrence phrase that names no concrete time
    /// — "remind me every Monday", "monthly rent". Called by NotchModel
    /// ONLY as a fallback when `futureDate(in:)` returns nil, so that dateless
    /// recurring lines still produce a non-nil `detectedDue` and therefore route to
    /// Reminders instead of falling into the Notes branch. Returns nil when there's
    /// no recurrence keyword at all (so `futureDate` stays the sole authority for
    /// ordinary lines). All synthetic times anchor to 9am, the least-surprising
    /// default for "every X" with no clock time.
    static func recurrenceDate(in text: String) -> Date? {
        guard let kind = recurrenceKind(in: text) else { return nil }
        let cal = Calendar.current
        let now = Date()
        let synthesized: Date?
        switch kind {
        case .daily:
            // Tomorrow at 9am.
            let tomorrow = cal.date(byAdding: .day, value: 1, to: now) ?? now
            synthesized = cal.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow)
        case .weekly(let day):
            if let day {
                // Next occurrence of that weekday at 9am.
                let comps = DateComponents(hour: 9, minute: 0,
                                           weekday: calendarWeekday(from: day))
                synthesized = cal.nextDate(after: now, matching: comps,
                                           matchingPolicy: .nextTime)
            } else {
                // No specific day → tomorrow 9am (weekday derived from this in `write`).
                let tomorrow = cal.date(byAdding: .day, value: 1, to: now) ?? now
                synthesized = cal.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow)
            }
        case .monthly:
            // First of next month at 9am.
            if let nextMonth = cal.date(byAdding: .month, value: 1, to: now) {
                var c = cal.dateComponents([.year, .month], from: nextMonth)
                c.day = 1; c.hour = 9; c.minute = 0; c.second = 0
                synthesized = cal.date(from: c)
            } else {
                synthesized = nil
            }
        }
        // Unlike `futureDate`, these dates are *synthesized* (not detected from the
        // text), so they normally land in the future by construction — but a DST
        // shift or a skewed system clock can push the computed instant into the past.
        // EventKit would silently accept a past due date and the reminder would never
        // fire (XII-97), so guard the same way `futureDate` does: only return a date
        // still ahead of now.
        guard let synthesized, synthesized > now else { return nil }
        return synthesized
    }

    /// EKWeekday (Sunday = 1 ... Saturday = 7) → Calendar's `.weekday` int, which
    /// uses the same 1...7 Sunday-first convention. Kept explicit so the mapping is
    /// obvious at the call site rather than relying on the raw values lining up.
    private static func calendarWeekday(from day: EKWeekday) -> Int { day.rawValue }

    /// Inverse of `calendarWeekday(from:)`: Calendar's `.weekday` int (1...7,
    /// Sunday-first) → EKWeekday, used to derive a bare "weekly" line's repeat day
    /// from its due date. Falls back to Sunday for an out-of-range value (can't
    /// happen for a real date, but keeps the initializer total).
    private static func ekWeekday(from calendarWeekday: Int) -> EKWeekday {
        EKWeekday(rawValue: calendarWeekday) ?? .sunday
    }

    // MARK: - Write

    /// Create a reminder from `text`, then call `completion` back **on the main
    /// thread** with the outcome. The first call shows the one-time TCC
    /// "access Reminders" prompt; everything after the prompt runs on EventKit's
    /// own queue, so this never blocks the caller.
    ///
    /// `due` is optional on purpose: a Tab override can force a line with no
    /// parseable time into Reminders — it files as a dateless reminder (shows in
    /// the list, just no alarm).
    /// On success the value is a deep link to the saved reminder
    /// (`x-apple-reminderkit://REMCDReminder/<externalID>`), so the record row can
    /// jump back to it; `nil` when EventKit gave back no external identifier
    /// (treated as a soft success — the reminder exists, we just can't link it).
    static func createReminder(_ text: String, due: Date?,
                               completion: @escaping @MainActor (Result<String?, RemindersError>) -> Void) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            Task { @MainActor in completion(.success(nil)) }
            return
        }
        // Resolve the store up front so the access request and the subsequent
        // write share one connection — the grant the prompt produces lands on the
        // same store `write` saves through.
        let store = currentStore()
        store.requestFullAccessToReminders { granted, _ in
            let result: Result<String?, RemindersError> =
                granted ? write(trimmed, due: due, store: store) : .failure(.permissionDenied)
            Task { @MainActor in completion(result) }
        }
    }

    /// Deep link that opens a specific reminder in Reminders.app, built from its
    /// `calendarItemExternalIdentifier` (the iCloud/server UUID, stable for
    /// iCloud-backed lists — the common case). The `REMCDReminder/` path segment
    /// is what makes Reminders navigate to the item rather than just opening to
    /// its default view. The scheme is undocumented but has worked from macOS
    /// Monterey through Tahoe; `openCapture` falls back to opening the app if it
    /// ever stops resolving.
    static func deepLink(externalID: String) -> String {
        "x-apple-reminderkit://REMCDReminder/\(externalID)"
    }

    /// The actual EventKit save. Runs on whatever queue the access callback
    /// arrives on; the store is thread-safe. Takes the `store` explicitly (rather
    /// than reading `currentStore()` again) so it writes through the exact
    /// connection the access was granted on — a concurrent revoke/regrant can't
    /// swap the store out between the grant and the save.
    private static func write(_ text: String, due: Date?,
                              store: EKEventStore) -> Result<String?, RemindersError> {
        // NotchFlow has no list picker: reminders go to the system default list.
        // That list can be one EventKit cannot write to (a read-only shared or
        // Exchange list, or none after the default was deleted), so fall back to
        // the first list that accepts new reminders before giving up (CAP-08).
        let writableDefault = store.defaultCalendarForNewReminders()
            .flatMap { $0.allowsContentModifications ? $0 : nil }
        guard let list = writableDefault
                ?? store.calendars(for: .reminder).first(where: \.allowsContentModifications)
        else {
            return .failure(.noList)
        }
        let reminder = EKReminder(eventStore: store)
        reminder.calendar = list
        // Reminders titles are single-line: first line becomes the title, any
        // further lines ride along in the notes field rather than being lost.
        let parts = text.split(separator: "\n", maxSplits: 1,
                               omittingEmptySubsequences: false)
        reminder.title = String(parts[0])
        if parts.count > 1 {
            let rest = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty { reminder.notes = rest }
        }
        if let due {
            reminder.dueDateComponents = Calendar.current.dateComponents(
                [.year, .month, .day, .hour, .minute], from: due)
            // The due date alone shows in the list but doesn't ring; the alarm is
            // what actually notifies at that moment.
            reminder.addAlarm(EKAlarm(absoluteDate: due))

            // If the line names a repeat ("every Monday", "monthly"), attach
            // the matching recurrence rule so the reminder actually repeats instead
            // of firing once and vanishing. Only when there IS a due date — a
            // dateless reminder with infinite recurrence reads as broken in the
            // Reminders app, so a Tab-forced dateless line stays one-shot.
            if let kind = recurrenceKind(in: text) {
                let rule: EKRecurrenceRule
                switch kind {
                case .daily:
                    rule = EKRecurrenceRule(recurrenceWith: .daily, interval: 1, end: nil)
                case .weekly(let day):
                    // A named weekday repeats on that day; a bare "weekly" repeats on
                    // the due date's own weekday (least surprise).
                    let weekday = day ?? ekWeekday(from:
                        Calendar.current.component(.weekday, from: due))
                    rule = EKRecurrenceRule(
                        recurrenceWith: .weekly, interval: 1,
                        daysOfTheWeek: [EKRecurrenceDayOfWeek(weekday)],
                        daysOfTheMonth: nil, monthsOfTheYear: nil,
                        weeksOfTheYear: nil, daysOfTheYear: nil,
                        setPositions: nil, end: nil)
                case .monthly:
                    rule = EKRecurrenceRule(recurrenceWith: .monthly, interval: 1, end: nil)
                }
                reminder.addRecurrenceRule(rule)
            }
        }
        do {
            try store.save(reminder, commit: true)
            // `calendarItemExternalIdentifier` is only populated after the commit
            // succeeds; read it now to build the row's jump-back link. Empty/absent
            // → nil link (soft success: the reminder saved, it just won't deep-link).
            let link: String?
            if let externalID = reminder.calendarItemExternalIdentifier, !externalID.isEmpty {
                link = deepLink(externalID: externalID)
            } else {
                link = nil
            }
            return .success(link)
        } catch {
            return .failure(.saveFailed(error.localizedDescription))
        }
    }
}
