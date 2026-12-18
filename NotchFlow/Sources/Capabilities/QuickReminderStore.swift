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
    public typealias Writer = (String, Date?, @escaping @MainActor (Bool) -> Void) -> Void

    @Published public var draft: String { didSet { persist() } }
    @Published public var schedule: QuickReminderSchedule { didSet { persist() } }
    @Published public private(set) var saveState: QuickReminderSaveState = .idle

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
        writer(text, due) { [weak self] success in
            guard let self else { return }
            if success {
                draft = ""
                schedule = .whenTyped
                defaults.removeObject(forKey: draftKey)
                saveState = .saved
            } else {
                saveState = .failed
            }
        }
    }

    /// Typing again after an outcome clears the badge, so the row never reads
    /// "Saved" over a line that has not been saved.
    public func draftChanged() {
        guard saveState == .saved || saveState == .failed else { return }
        saveState = .idle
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

    public static func normalize(_ text: String) -> String? {
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let lowered = tokens.map { $0.lowercased() }
        guard lowered.contains(where: { days[$0] != nil || periods[$0] != nil || oclock.contains($0) })
        else { return nil }

        let meridiem = lowered.compactMap { periods[$0] }.first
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
                if let meridiem {
                    out.append("\(tokens[index]) \(meridiem)")
                } else {
                    out.append(word.contains(":") ? tokens[index] : "\(hour) o'clock")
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
