import XCTest
@testable import NotchCapabilities

/// Display and input rows from the edge-case pass.
final class PanelInputEdgeCaseTests: XCTestCase {
    // MARK: DSP-01 clicks around the island reach the app below

    private let island = CGRect(x: 500, y: 860, width: 200, height: 40)

    func testPointerOverTheIslandTakesTheMouse() {
        XCTAssertTrue(PanelPointerPolicy.acceptsMouse(
            pointer: CGPoint(x: 600, y: 880), interactiveRects: [island],
            slop: 8, buttonHeld: false, currentlyAccepting: false))
    }

    func testPointerJustOutsideWithinSlopTakesTheMouse() {
        XCTAssertTrue(PanelPointerPolicy.acceptsMouse(
            pointer: CGPoint(x: 600, y: 840), interactiveRects: [island],
            slop: PanelPointerPolicy.restingSlop, buttonHeld: false, currentlyAccepting: false))
    }

    func testTransparentCanvasLetsClicksThrough() {
        // Inside the 760 by 640 canvas, well clear of the island.
        XCTAssertFalse(PanelPointerPolicy.acceptsMouse(
            pointer: CGPoint(x: 330, y: 700), interactiveRects: [island],
            slop: PanelPointerPolicy.openSlop, buttonHeld: false, currentlyAccepting: true))
    }

    func testADragThatStartedOnTheIslandKeepsItsWindowUntilRelease() {
        XCTAssertTrue(PanelPointerPolicy.acceptsMouse(
            pointer: CGPoint(x: 100, y: 100), interactiveRects: [island],
            slop: 8, buttonHeld: true, currentlyAccepting: true))
        // A drag from another app does not grab the panel on its way past.
        XCTAssertFalse(PanelPointerPolicy.acceptsMouse(
            pointer: CGPoint(x: 100, y: 100), interactiveRects: [island],
            slop: 8, buttonHeld: true, currentlyAccepting: false))
    }

    func testUnknownGeometryKeepsTheOldBehaviour() {
        XCTAssertTrue(PanelPointerPolicy.acceptsMouse(
            pointer: .zero, interactiveRects: [], slop: 8, buttonHeld: false, currentlyAccepting: false))
    }

    // MARK: INP-05 Hindi and Hinglish

    func testHinglishTimeWordsBecomeEnglishForTheDateDetector() {
        XCTAssertEqual(HinglishDatePhrase.normalize("kal subah 9 baje doctor ko call karna"),
                       "tomorrow 9 am doctor ko call karna")
        XCTAssertEqual(HinglishDatePhrase.normalize("aaj shaam 7 baje gym"), "today 7 pm gym")
        XCTAssertEqual(HinglishDatePhrase.normalize("कल सुबह 9 बजे दवाई"), "tomorrow 9 am दवाई")
        XCTAssertEqual(HinglishDatePhrase.normalize("parso 10:30 baje meeting"),
                       "the day after tomorrow 10:30 meeting")
        XCTAssertNil(HinglishDatePhrase.normalize("call mom tomorrow at 6pm"))
    }

    func testRaatTwelveIsMidnightAndEarlyNightHoursAreAM() {
        XCTAssertEqual(HinglishDatePhrase.normalize("raat 12 baje dawai"), "12 am dawai")
        XCTAssertEqual(HinglishDatePhrase.normalize("raat 2 baje alarm"), "2 am alarm")
        XCTAssertEqual(HinglishDatePhrase.normalize("kal raat 12 baje dawai"), "tomorrow midnight dawai")
        XCTAssertEqual(HinglishDatePhrase.normalize("aaj raat 9 baje call"), "today 9 pm call")
    }

    func testHinglishWordsWithPunctuationAttachedStillCount() {
        XCTAssertEqual(HinglishDatePhrase.normalize("kal, doctor ko call"), "tomorrow doctor ko call")
        XCTAssertEqual(HinglishDatePhrase.normalize("dawai kal subah 9 baje."), "dawai tomorrow 9 am")
        XCTAssertEqual(HinglishDatePhrase.normalize("parso 10:30 baje, meeting"),
                       "the day after tomorrow 10:30 meeting")
    }

    func testMidnightPhrasingResolvesToTheMidnightThatEndsTheDay() throws {
        let detector = try NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue)
        let phrase = try XCTUnwrap(HinglishDatePhrase.normalize("aaj raat 12 baje dawai"))
        let date = try XCTUnwrap(detector.matches(in: phrase, range: NSRange(phrase.startIndex..., in: phrase))
            .compactMap(\.date).first)
        let calendar = Calendar.current
        let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: .now)))
        XCTAssertEqual(date, tomorrow, "tonight at 12 is the start of tomorrow, not noon")
    }

    func testNormalizedHinglishIsReadAsTomorrowAtNine() throws {
        let phrase = try XCTUnwrap(HinglishDatePhrase.normalize("kal subah 9 baje doctor ko call karna"))
        let detector = try NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue)
        let date = try XCTUnwrap(detector.matches(in: phrase, range: NSRange(phrase.startIndex..., in: phrase))
            .compactMap(\.date).first)
        let calendar = Calendar.current
        let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: Date()))
        XCTAssertTrue(calendar.isDate(date, inSameDayAs: tomorrow))
        XCTAssertEqual(calendar.component(.hour, from: date), 9)
    }

    func testTheEnglishClassifierSkipsLinesItCannotRead() {
        XCTAssertTrue(IntentLanguageGate.readsAsEnglish("remind me to call the dentist tomorrow"))
        XCTAssertTrue(IntentLanguageGate.readsAsEnglish("café notes for Zoë"))
        XCTAssertTrue(IntentLanguageGate.readsAsEnglish("12 + 30"))
        XCTAssertFalse(IntentLanguageGate.readsAsEnglish("कल सुबह डॉक्टर को फोन करना है"))
        XCTAssertFalse(IntentLanguageGate.readsAsEnglish("kal subah doctor ko call karna hai"))
        XCTAssertFalse(IntentLanguageGate.readsAsEnglish("明日の朝に歯医者に電話する"))
    }
}
