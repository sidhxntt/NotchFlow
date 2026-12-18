import XCTest
@testable import NotchCapabilities

/// CAP-05: the reminder phrasings worked out by hand around `NSDataDetector`.
final class ReminderPhraseTests: XCTestCase {
    private var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        return c
    }()

    private func date(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi))!
    }

    func testRelativeOffsets() {
        XCTAssertEqual(ReminderPhrase.relativeOffset(in: "check oven in 90 minutes"), 90 * 60)
        XCTAssertEqual(ReminderPhrase.relativeOffset(in: "call back in 2 hours"), 7200)
        XCTAssertEqual(ReminderPhrase.relativeOffset(in: "In 1 hr stretch"), 3600)
        XCTAssertEqual(ReminderPhrase.relativeOffset(in: "renew in 3 days"), 3 * 86_400)
        XCTAssertEqual(ReminderPhrase.relativeOffset(in: "in 15 mins"), 900)
        XCTAssertNil(ReminderPhrase.relativeOffset(in: "put it in 2 boxes"))
        XCTAssertNil(ReminderPhrase.relativeOffset(in: "in 0 minutes"))
    }

    func testEveryWeekdayInAnySpelling() {
        XCTAssertEqual(ReminderPhrase.recurringWeekday(in: "gym every mon"), 2)
        XCTAssertEqual(ReminderPhrase.recurringWeekday(in: "pay rent every Monday"), 2)
        XCTAssertEqual(ReminderPhrase.recurringWeekday(in: "standup every tue 10am"), 3)
        XCTAssertEqual(ReminderPhrase.recurringWeekday(in: "every tues"), 3)
        XCTAssertEqual(ReminderPhrase.recurringWeekday(in: "every wednesday"), 4)
        XCTAssertEqual(ReminderPhrase.recurringWeekday(in: "each thurs"), 5)
        XCTAssertEqual(ReminderPhrase.recurringWeekday(in: "every thursday"), 5)
        XCTAssertEqual(ReminderPhrase.recurringWeekday(in: "bins every fri"), 6)
        XCTAssertEqual(ReminderPhrase.recurringWeekday(in: "every saturdays"), 7)
        XCTAssertEqual(ReminderPhrase.recurringWeekday(in: "every sun 8pm"), 1)
    }

    func testWeekdayNeedsAWholeWord() {
        XCTAssertNil(ReminderPhrase.recurringWeekday(in: "every month"))
        XCTAssertNil(ReminderPhrase.recurringWeekday(in: "every sunrise"))
        XCTAssertNil(ReminderPhrase.recurringWeekday(in: "monday standup"))
        XCTAssertNil(ReminderPhrase.recurringWeekday(in: "every day"))
    }

    func testTimeOnlyPhrases() {
        for phrase in ["9am", "at 9am", "9:30 pm", "noon", "at midnight", "15:00", "9 a.m.", "around 7pm"] {
            XCTAssertTrue(ReminderPhrase.isTimeOnly(phrase), phrase)
        }
        for phrase in ["today at 9am", "tomorrow 3pm", "friday", "next friday at 9", "Dec 25"] {
            XCTAssertFalse(ReminderPhrase.isTimeOnly(phrase), phrase)
        }
    }

    /// "at 9" typed at 10: tomorrow 9, not dropped to a note.
    func testAPassedTimeTodayRollsToTomorrow() {
        let now = date(2026, 12, 18, 10)
        let nineToday = date(2026, 12, 18, 9)
        XCTAssertEqual(ReminderPhrase.rolledForward(nineToday, phrase: "at 9am", now: now, calendar: calendar),
                       date(2026, 12, 19, 9))
        // A day was named: past stays past (a note about the past is a note).
        XCTAssertNil(ReminderPhrase.rolledForward(nineToday, phrase: "today at 9am", now: now, calendar: calendar))
        // Yesterday is never "the next 9am".
        XCTAssertNil(ReminderPhrase.rolledForward(date(2026, 12, 17, 9), phrase: "9am", now: now, calendar: calendar))
    }

    /// "gym every mon 6pm" typed on a Friday lands on Monday 6pm.
    func testAWeeklyReminderStartsOnItsWeekday() {
        let fridaySix = date(2026, 12, 18, 18)
        XCTAssertEqual(ReminderPhrase.anchor(fridaySix, toWeekday: 2, calendar: calendar), date(2026, 12, 21, 18))
        // Already on that weekday: unchanged.
        XCTAssertEqual(ReminderPhrase.anchor(fridaySix, toWeekday: 6, calendar: calendar), fridaySix)
    }

    /// Clocks change: an anchor across the US spring-forward keeps the wall time.
    func testAnchoringAcrossADaylightSavingChangeKeepsTheWallClock() {
        var us = Calendar(identifier: .gregorian)
        us.timeZone = TimeZone(identifier: "America/New_York")!
        // Friday 6 Mar 2026, 09:00; DST starts Sunday 8 Mar.
        let friday = us.date(from: DateComponents(year: 2026, month: 3, day: 6, hour: 9))!
        let monday = ReminderPhrase.anchor(friday, toWeekday: 2, calendar: us)
        XCTAssertEqual(us.component(.weekday, from: monday), 2)
        XCTAssertEqual(us.component(.hour, from: monday), 9)
        XCTAssertEqual(us.component(.day, from: monday), 9)
    }
}
