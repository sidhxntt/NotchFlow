import XCTest
@testable import NotchCapabilities

/// UTL-07: the Pomodoro across sleep, a relaunch, midnight and a time-zone change.
@MainActor
final class FocusTimerCatchUpTests: XCTestCase {
    private func makeDefaults(_ name: String) -> UserDefaults {
        let defaults = UserDefaults(suiteName: "FocusTimerCatchUpTests.\(name)")!
        defaults.removePersistentDomain(forName: "FocusTimerCatchUpTests.\(name)")
        return defaults
    }

    private func calendar(_ zone: String) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: zone)!
        return c
    }

    /// Slept through focus AND break: one refresh settles the whole session.
    func testSleepingThroughBothPhasesFinishesTheSessionAtOnce() {
        let start = Date(timeIntervalSinceReferenceDate: 20_000_000)
        let store = FocusTimerStore(defaults: makeDefaults(#function), now: start)
        store.start(at: start)

        store.refresh(at: start.addingTimeInterval(3 * 3600))

        XCTAssertEqual(store.phase, .ready)
        XCTAssertFalse(store.isRunning)
        XCTAssertEqual(store.completedDayCount, 1)
        XCTAssertNil(store.transition, "a boundary hours ago is not announced")
    }

    /// Before Start, and after a session ends, the readout shows the focus
    /// block that Start would run, not 00:00.
    func testAReadyTimerReadsTheChosenFocusDuration() {
        let start = Date(timeIntervalSinceReferenceDate: 20_000_000)
        let store = FocusTimerStore(defaults: makeDefaults(#function), now: start)
        store.focusMinutes = 50
        XCTAssertEqual(store.remaining(at: start), 50 * 60)

        store.start(at: start)
        XCTAssertEqual(store.remaining(at: start.addingTimeInterval(60)), 49 * 60)

        store.refresh(at: start.addingTimeInterval(3 * 3600))
        XCTAssertEqual(store.phase, .ready)
        XCTAssertEqual(store.remaining(at: start.addingTimeInterval(3 * 3600)), 50 * 60)
    }

    /// UAT-02: the card's countdown never reads past the block, even against a
    /// clock older than the Start, and Pause and Resume show the same second.
    func testTheCountdownNeverExceedsTheBlockAndHoldsAcrossPause() {
        let start = Date(timeIntervalSinceReferenceDate: 20_000_000)
        let store = FocusTimerStore(defaults: makeDefaults(#function), now: start)
        store.focusMinutes = 60
        store.start(at: start)

        XCTAssertEqual(store.displaySeconds(at: start), 3600)
        XCTAssertEqual(store.displaySeconds(at: start.addingTimeInterval(-3)), 3600,
                       "a stale clock must not read 60:03")
        XCTAssertEqual(store.displaySeconds(at: start.addingTimeInterval(0.2)), 3600)
        XCTAssertEqual(store.displaySeconds(at: start.addingTimeInterval(1.2)), 3599)

        let pausedAt = start.addingTimeInterval(4.4)
        store.pause(at: pausedAt)
        let paused = store.displaySeconds(at: pausedAt.addingTimeInterval(30))
        XCTAssertEqual(paused, 3596)

        let resumedAt = pausedAt.addingTimeInterval(60)
        store.resume(at: resumedAt)
        XCTAssertEqual(store.displaySeconds(at: resumedAt), paused)
        XCTAssertEqual(store.displaySeconds(at: resumedAt.addingTimeInterval(-5)), 3600,
                       "clamped to the block even for a clock from before Resume")
    }

    /// UAT-13: one day is singular.
    func testTheStreakLineIsSingularForOneDay() {
        XCTAssertEqual(FocusTimerStore.streakText(days: 1), "1 focused day")
        XCTAssertEqual(FocusTimerStore.streakText(days: 0), "0 focused days")
        XCTAssertEqual(FocusTimerStore.streakText(days: 3), "3 focused days")
    }

    /// The same after a relaunch: the restored store reconciles in its init.
    func testARelaunchAfterTheBreakEndedRestoresAFinishedSession() {
        let defaults = makeDefaults(#function)
        let start = Date(timeIntervalSinceReferenceDate: 20_000_000)
        FocusTimerStore(defaults: defaults, now: start).start(at: start)

        let restored = FocusTimerStore(defaults: defaults, now: start.addingTimeInterval(31 * 60))

        XCTAssertEqual(restored.phase, .ready)
        XCTAssertEqual(restored.completedDayCount, 1)
    }

    /// Focus that started before midnight and ended after it counts for the day it
    /// ended on, even when the app only noticed hours later.
    func testFocusEndingAfterMidnightCountsForTheNewDay() {
        let cal = calendar("Asia/Kolkata")
        let start = cal.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 23, minute: 50))!
        let store = FocusTimerStore(defaults: makeDefaults(#function), calendar: cal, now: start)
        store.start(at: start)

        store.refresh(at: start.addingTimeInterval(8 * 3600))

        let nextDay = cal.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 12))!
        XCTAssertTrue(store.isCompleted(on: nextDay))
        XCTAssertFalse(store.isCompleted(on: start))
    }

    /// Flying west must not slide every finished day back by one.
    func testATimeZoneChangeKeepsEachDayOnItsDate() {
        let india = calendar("Asia/Kolkata")
        let defaults = makeDefaults(#function)
        let store = FocusTimerStore(defaults: defaults, calendar: india)
        let dec18 = india.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 10))!
        store.recordFocusCompletion(on: dec18)

        store.adoptTimeZone(TimeZone(identifier: "America/Los_Angeles")!)

        let la = calendar("America/Los_Angeles")
        let dec18InLA = la.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 12))!
        XCTAssertTrue(store.isCompleted(on: dec18InLA))
        XCTAssertEqual(store.sessions(on: dec18InLA), 1)
        XCTAssertEqual(store.currentStreak(at: dec18InLA), 1)
    }

    /// A store written in one zone and read in another keeps the calendar date.
    func testSavedDaysReloadOnTheirDateInANewZone() {
        let defaults = makeDefaults(#function)
        let india = calendar("Asia/Kolkata")
        let dec18 = india.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 10))!
        FocusTimerStore(defaults: defaults, calendar: india).recordFocusCompletion(on: dec18)

        let la = calendar("America/Los_Angeles")
        let reloaded = FocusTimerStore(defaults: defaults, calendar: la)

        let dec18InLA = la.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 12))!
        let dec17InLA = la.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 12))!
        XCTAssertTrue(reloaded.isCompleted(on: dec18InLA))
        XCTAssertFalse(reloaded.isCompleted(on: dec17InLA))
    }
}
