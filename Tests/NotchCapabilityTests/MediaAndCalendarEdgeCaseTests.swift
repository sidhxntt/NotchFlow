import XCTest
@testable import NotchCapabilities

/// The browser/system now-playing stream only emits on a change, so a playing
/// session's position has to run on from the payload's timestamp.
final class MediaRemotePositionTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func payload(_ json: String) throws -> MediaRemotePayload {
        try JSONDecoder().decode(MediaRemotePayload.self, from: Data(json.utf8))
    }

    private var t0Micros: Int { Int(t0.timeIntervalSince1970 * 1_000_000) }

    func testPlayingStreamPayloadAdvancesFromItsTimestamp() throws {
        let p = try payload("""
        {"title":"Video","durationMicros":300000000,"elapsedTimeMicros":3000000,
         "timestampEpochMicros":\(t0Micros),"playing":true,"playbackRate":1}
        """)
        XCTAssertEqual(p.position(at: t0.addingTimeInterval(10)), 13, accuracy: 0.001)
        XCTAssertEqual(p.mediaState(previous: .inactive, now: t0.addingTimeInterval(10)).position, 13, accuracy: 0.001)
    }

    func testPlaybackRateScalesTheAdvance() throws {
        let p = try payload("""
        {"title":"Video","elapsedTimeMicros":3000000,"timestampEpochMicros":\(t0Micros),"playbackRate":2}
        """)
        XCTAssertEqual(p.position(at: t0.addingTimeInterval(10)), 23, accuracy: 0.001)
    }

    func testPausedPayloadKeepsItsReportedPosition() throws {
        let p = try payload("""
        {"title":"Video","elapsedTimeMicros":3000000,"timestampEpochMicros":\(t0Micros),"playing":false,"playbackRate":0}
        """)
        XCTAssertEqual(p.position(at: t0.addingTimeInterval(10)), 3, accuracy: 0.001)
    }

    func testPayloadWithoutTimestampKeepsItsReportedPosition() throws {
        let p = try payload("""
        {"title":"Video","elapsedTime":42,"playing":true}
        """)
        XCTAssertEqual(p.position(at: t0), 42)
    }

    func testAdvancedPositionIsClampedToTheDuration() throws {
        let p = try payload("""
        {"title":"Video","durationMicros":20000000,"elapsedTimeMicros":15000000,
         "timestampEpochMicros":\(t0Micros),"playing":true}
        """)
        XCTAssertEqual(p.mediaState(previous: .inactive, now: t0.addingTimeInterval(60)).position, 20)
    }
}

final class CalendarAgendaDayTests: XCTestCase {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private func date(_ day: Int, _ hour: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour))!
    }

    /// A trip that began on Monday must not pull Wednesday's card back to Monday.
    func testOngoingMultiDayEventListsToday() {
        let now = date(23, 10)
        let day = CalendarAgendaDay.day(firstEventStart: date(21, 0), now: now, calendar: calendar)
        XCTAssertEqual(day, date(23, 0))
        // The trip itself still overlaps today...
        XCTAssertTrue(CalendarAgendaDay.event(start: date(21, 0), end: date(26, 0),
                                              overlapsDayStartingAt: day, calendar: calendar))
        // ...and so does today's meeting, which keying on Monday hid.
        XCTAssertTrue(CalendarAgendaDay.event(start: date(23, 14), end: date(23, 15),
                                              overlapsDayStartingAt: day, calendar: calendar))
        XCTAssertFalse(CalendarAgendaDay.event(start: date(24, 9), end: date(24, 10),
                                               overlapsDayStartingAt: day, calendar: calendar))
    }

    func testOvernightEventFromLastNightBelongsToToday() {
        let now = date(23, 1)
        let day = CalendarAgendaDay.day(firstEventStart: date(22, 22), now: now, calendar: calendar)
        XCTAssertEqual(day, date(23, 0))
        XCTAssertTrue(CalendarAgendaDay.event(start: date(22, 22), end: date(23, 2),
                                              overlapsDayStartingAt: day, calendar: calendar))
    }

    func testEmptyTodayFallsForwardToTheNextEventsDay() {
        let day = CalendarAgendaDay.day(firstEventStart: date(25, 9), now: date(23, 10), calendar: calendar)
        XCTAssertEqual(day, date(25, 0))
    }

    func testEventEndingAtMidnightDoesNotSpillIntoTheNextDay() {
        XCTAssertFalse(CalendarAgendaDay.event(start: date(22, 0), end: date(23, 0),
                                               overlapsDayStartingAt: date(23, 0), calendar: calendar))
    }
}
