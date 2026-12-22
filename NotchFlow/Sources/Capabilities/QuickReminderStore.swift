import Combine
import Foundation

public enum QuickReminderSaveState: Equatable, Sendable {
    case idle
    case saving
    case saved
    case failed
}

/// When a quick reminder should fire. Deliberately a handful of presets rather
/// than a date picker: the whole surface is one line of text and one menu.
public enum QuickReminderSchedule: String, CaseIterable, Codable, Identifiable, Sendable {
    /// Whatever moment the typed line names ("call mom tomorrow 6pm"). Falls
    /// back to no date when the line names nothing.
    case whenTyped
    case inOneHour
    case thisEvening
    case tomorrowMorning
    case noDate

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .whenTyped: "When typed"
        case .inOneHour: "In an hour"
        case .thisEvening: "This evening"
        case .tomorrowMorning: "Tomorrow 9 AM"
        case .noDate: "No date"
        }
    }

    /// Evening means 8 PM; if that has already passed, the next one.
    public static let eveningHour = 20
    public static let morningHour = 9

    /// `parsed` is the date read out of the reminder's own text by the caller —
    /// only `.whenTyped` uses it, so the presets stay pure date arithmetic.
    public func fireDate(from now: Date, calendar: Calendar = .current, parsed: Date? = nil) -> Date? {
        switch self {
        case .noDate:
            return nil
        case .whenTyped:
            return parsed
        case .inOneHour:
            return now.addingTimeInterval(3_600)
        case .thisEvening:
            let evening = calendar.date(bySettingHour: Self.eveningHour, minute: 0, second: 0, of: now)
            guard let evening else { return nil }
            if evening > now { return evening }
            return calendar.date(byAdding: .day, value: 1, to: evening)
        case .tomorrowMorning:
            guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: now) else { return nil }
            return calendar.date(bySettingHour: Self.morningHour, minute: 0, second: 0, of: tomorrow)
        }
    }
}

/// The quick-reminder surface's state: one line of text, one schedule, and the
/// outcome of the last save. Unlike `QuickNoteStore` nothing is written on a
/// timer — a reminder fires an alarm, so it is only ever saved when the user
/// says so. The draft and the schedule are persisted, because the panel folds
/// the moment the pointer leaves and a half-typed reminder must survive that.
@MainActor
public final class QuickReminderStore: ObservableObject {
    /// `(text, due, completion)`. The app layer supplies the EventKit write; the
    /// store stays free of it so it can be driven straight from tests.
    public typealias Writer = (String, Date?, @escaping @MainActor (QuickSaveOutcome) -> Void) -> Void

    @Published public var draft: String { didSet { persist() } }
    @Published public var schedule: QuickReminderSchedule { didSet { persist() } }
    @Published public private(set) var saveState: QuickReminderSaveState = .idle
    /// Why the last save failed, when the writer could say. Nil otherwise.
    @Published public private(set) var failureReason: String?

    private let defaults: UserDefaults
    private let draftKey = "notchflow.quickReminder.draft.v1"
    private let scheduleKey = "notchflow.quickReminder.schedule.v1"
    private let writer: Writer

    public init(defaults: UserDefaults = .standard, writer: @escaping Writer) {
        self.defaults = defaults
        self.writer = writer
        draft = defaults.string(forKey: draftKey) ?? ""
        schedule = defaults.string(forKey: scheduleKey)
            .flatMap(QuickReminderSchedule.init(rawValue:)) ?? .whenTyped
    }

    public var canSave: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && saveState != .saving
    }

    /// `parsed` is the date the caller read out of `draft` (the app layer owns
    /// the natural-language parser). Only consulted for `.whenTyped`.
    public func save(now: Date = .now, calendar: Calendar = .current, parsed: Date? = nil) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, saveState != .saving else { return }
        let due = schedule.fireDate(from: now, calendar: calendar, parsed: parsed)
        saveState = .saving
        failureReason = nil
        writer(text, due) { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .saved:
                // Only clear the line that was saved; anything typed while the
                // write was out stays for its own Save.
                if draft.trimmingCharacters(in: .whitespacesAndNewlines) == text {
                    draft = ""
                    schedule = .whenTyped
                    defaults.removeObject(forKey: draftKey)
                }
                saveState = .saved
            case .failed(let reason):
                failureReason = reason
                saveState = .failed
            }
        }
    }

    /// Typing again after an outcome clears the badge, so the row never reads
    /// "Saved" over a line that has not been saved.
    ///
    /// An empty field is not typing: a successful save clears the draft itself,
    /// and the view reports that change too. Treating it as a keystroke reset
    /// "Saved" to idle before it was ever seen (UAT-09).
    public func draftChanged() {
        guard saveState == .saved || saveState == .failed, !draft.isEmpty else { return }
        saveState = .idle
        failureReason = nil
    }

    private func persist() {
        if draft.isEmpty {
            defaults.removeObject(forKey: draftKey)
        } else {
            defaults.set(draft, forKey: draftKey)
        }
        defaults.set(schedule.rawValue, forKey: scheduleKey)
    }
}

// MARK: - Hindi and Hinglish input (INP-05)

/// Rewrites the Hindi and Hinglish time words people type in a reminder into
/// the English phrasing `NSDataDetector` understands, so "kal subah 9 baje
/// doctor ko call karna" is due tomorrow at 9 am instead of having no date.
/// Only the copy handed to the detector changes; the reminder keeps the line as
/// typed. Returns nil when the line has none of these words, so English lines
/// reach the detector untouched.
public enum HinglishDatePhrase {
    /// Day words. In a reminder "kal" can only mean tomorrow.
    private static let days: [String: String] = [
        "kal": "tomorrow", "aaj": "today",
        "parso": "the day after tomorrow", "parson": "the day after tomorrow",
        "कल": "tomorrow", "आज": "today", "परसों": "the day after tomorrow",
    ]
    /// Parts of the day, as the meridiem they give an hour next to them.
    private static let periods: [String: String] = [
        "subah": "am", "savere": "am", "सुबह": "am",
        "dopahar": "pm", "dopehar": "pm", "दोपहर": "pm",
        "shaam": "pm", "sham": "pm", "शाम": "pm",
        "raat": "pm", "रात": "pm",
    ]
    /// "baje" is "o'clock": the number before it is the hour.
    private static let oclock: Set<String> = ["baje", "bje", "बजे"]

    /// Night words: an hour of 12 or 1–4 next to one is after midnight, not
    /// afternoon ("raat 12 baje" is midnight, "raat 2 baje" is 2 am).
    private static let nightWords: Set<String> = ["raat", "रात"]

    public static func normalize(_ text: String) -> String? {
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        // Punctuation stuck to a word ("kal," or "baje.") must not hide it.
        let lowered = tokens.map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
        guard lowered.contains(where: { days[$0] != nil || periods[$0] != nil || oclock.contains($0) })
        else { return nil }

        let period = lowered.first { periods[$0] != nil }
        let meridiem = period.flatMap { periods[$0] }
        let atNight = period.map(nightWords.contains) ?? false
        let namesDay = lowered.contains { days[$0] != nil }
        var out: [String] = []
        for (index, word) in lowered.enumerated() {
            if let day = days[word] {
                out.append(day)
            } else if periods[word] != nil || oclock.contains(word) {
                // Folded into the hour; alone they give the detector nothing.
                continue
            } else if index + 1 < lowered.count, oclock.contains(lowered[index + 1]),
                      let hour = Int(word.split(separator: ":").first.map(String.init) ?? word),
                      (1...12).contains(hour) {
                // "9 baje" → "9 am", or "9 pm" after shaam or raat; "9:30" keeps
                // its minutes.
                if atNight, hour == 12, !word.contains(":"), namesDay {
                    // "kal raat 12 baje": the midnight that ends that day. The
                    // detector reads "tomorrow midnight" that way, and "tomorrow
                    // 12 am" as the midnight that starts it.
                    out.append("midnight")
                } else if atNight, hour == 12 || hour <= 4 {
                    out.append("\(word) am")
                } else if let meridiem {
                    out.append("\(word) \(meridiem)")
                } else {
                    out.append(word.contains(":") ? word : "\(hour) o'clock")
                }
            } else {
                out.append(tokens[index])
            }
        }
        return out.joined(separator: " ")
    }
}

/// Whether the on-device intent classifier can read a line at all. It embeds
/// English only, so Hindi in Devanagari, Hinglish, Japanese and the like get a
/// confident-looking but meaningless score. A line that fails this check gets
/// no intent, which the app treats as Ask: no note or reminder hint is raised
/// for it and nothing is filed on a guess.
public enum IntentLanguageGate {
    /// Common Hindi words written in Latin letters. Two in one line make it a
    /// Hinglish line; one alone could be an English word or a name.
    private static let hinglishWords: Set<String> = [
        "hai", "hain", "ko", "ka", "ki", "ke", "karna", "karo", "kal", "aaj",
        "baje", "mujhe", "mera", "meri", "yaad", "dilana", "subah", "shaam", "raat",
        "kya", "kaise", "kyun", "nahi", "nahin", "aur", "bhi", "se", "mein", "tha",
        "thi", "hoga", "wala", "wali", "liye", "abhi", "parso", "dopahar",
    ]

    public static func readsAsEnglish(_ text: String) -> Bool {
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        guard !letters.isEmpty else { return true }
        // Latin, Latin-1 and Latin Extended letters only; any other script is
        // one the English model has no real tokens for.
        let latin = letters.filter { $0.value < 0x0250 || (0x1E00...0x1EFF).contains($0.value) }
        if Double(latin.count) / Double(letters.count) < 0.8 { return false }
        let words = text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        return words.filter { hinglishWords.contains($0) }.count < 2
    }
}

/// The reminder phrasings `NSDataDetector` gets wrong or misses, worked out by
/// hand so a typed line lands on the moment a person means (CAP-05). Pure and
/// calendar-injected, so each rule is pinned by a unit test; `RemindersService`
/// applies them around the detector.
public enum ReminderPhrase {

    /// "in 90 minutes", "in 2 hours", "in 1 hr", "in 3 days" — the detector
    /// returns nothing for these. The offset from now, or nil.
    public static func relativeOffset(in text: String) -> TimeInterval? {
        let pattern = #"\bin\s+(\d{1,4})\s*(minutes?|mins?|hours?|hrs?|days?)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let amountRange = Range(match.range(at: 1), in: text),
              let unitRange = Range(match.range(at: 2), in: text),
              let amount = Double(text[amountRange]), amount > 0
        else { return nil }
        let unit = text[unitRange].lowercased()
        if unit.hasPrefix("m") { return amount * 60 }
        if unit.hasPrefix("h") { return amount * 3600 }
        return amount * 86_400
    }

    /// The weekday a repeat names — "every mon", "each Friday", "every thurs" —
    /// as a `Calendar` weekday (1 = Sunday … 7 = Saturday), or nil. Whole words
    /// only, so "every month" is never Monday, and every day takes its short forms
    /// (only "every mon" used to, which filed "every fri" as a one-off).
    public static func recurringWeekday(in text: String) -> Int? {
        let pattern = #"\b(?:every|each)\s+(sun|mon|tue|tues|wed|weds|thu|thur|thurs|fri|sat)(?:day|nesday|rsday|urday|sday)?s?\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let stemRange = Range(match.range(at: 1), in: text)
        else { return nil }
        switch text[stemRange].lowercased() {
        case "sun": return 1
        case "mon": return 2
        case "tue", "tues": return 3
        case "wed", "weds": return 4
        case "thu", "thur", "thurs": return 5
        case "fri": return 6
        case "sat": return 7
        default: return nil
        }
    }

    /// Whether a detected phrase names only a time of day ("9am", "at 9:30",
    /// "noon", "15:00") and no day. Such a time already gone today means the
    /// next one — tomorrow — not "drop the reminder and file a note".
    public static func isTimeOnly(_ phrase: String) -> Bool {
        let words = phrase.lowercased()
            .components(separatedBy: CharacterSet.letters.inverted)
            .filter { !$0.isEmpty }
        let timeWords: Set<String> = ["at", "am", "pm", "a", "p", "m", "noon", "midnight",
                                      "o", "clock", "by", "around", "about", "h"]
        return words.allSatisfy { timeWords.contains($0) }
    }

    /// A time-only phrase that resolved to earlier today, moved to the same
    /// time tomorrow; nil when the phrase named a day or the date is not today.
    public static func rolledForward(_ date: Date, phrase: String, now: Date,
                                     calendar: Calendar = .current) -> Date? {
        guard date <= now, isTimeOnly(phrase),
              calendar.isDate(date, inSameDayAs: now),
              let next = calendar.date(byAdding: .day, value: 1, to: date),
              next > now
        else { return nil }
        return next
    }

    /// "gym every mon 6pm" typed on a Friday: the detector reads "6pm" as
    /// today, but the first reminder belongs on the next Monday at 6pm. Keeps the
    /// time of `due` and moves it to the first `weekday` at or after it.
    public static func anchor(_ due: Date, toWeekday weekday: Int,
                              calendar: Calendar = .current) -> Date {
        guard calendar.component(.weekday, from: due) != weekday else { return due }
        let time = calendar.dateComponents([.hour, .minute, .second], from: due)
        var match = DateComponents()
        match.weekday = weekday
        match.hour = time.hour
        match.minute = time.minute
        match.second = time.second
        return calendar.nextDate(after: due, matching: match, matchingPolicy: .nextTime) ?? due
    }
}

/// The glyph typed first in the prompt that switched the line to Capture.
public enum CaptureTriggerGlyph {
    /// Colon forms only switch the mode; a quotation mark opens a quote and
    /// belongs to what is filed.
    private static let colons: Set<String> = [":", "：", "﹕", "︓"]

    /// `line` without the leading colon that switched it to Capture, so ":buy
    /// milk" is filed as "buy milk". Unchanged when `trigger` is nil, a quote,
    /// not what the line starts with, or the whole line.
    public static func strippingSwitch(from line: String, trigger: String?) -> String {
        guard let trigger, colons.contains(trigger), line.hasPrefix(trigger) else { return line }
        let rest = String(line.dropFirst(trigger.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.isEmpty ? line : rest
    }
}
