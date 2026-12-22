import CoreLocation
import EventKit
import XCTest
@testable import NotchCapabilities

/// A first open of Utilities used to raise the Calendar and Location dialogs
/// together. The pane now asks for one per appearance: Calendar first.
final class UtilityPromptOrderTests: XCTestCase {
    func testLocationWaitsWhileCalendarIsAboutToAsk() {
        XCTAssertTrue(UtilityCapabilityService.defersWeatherPrompt(
            calendarStatus: .notDetermined, fullAccessUpgradeAsked: false, locationStatus: .notDetermined))
        XCTAssertTrue(UtilityCapabilityService.defersWeatherPrompt(
            calendarStatus: .writeOnly, fullAccessUpgradeAsked: false, locationStatus: .notDetermined),
                      "the one-time full-access upgrade is a dialog too")
    }

    func testLocationIsAskedOnceCalendarIsAnswered() {
        for status in [EKAuthorizationStatus.fullAccess, .denied, .restricted] {
            XCTAssertFalse(UtilityCapabilityService.defersWeatherPrompt(
                calendarStatus: status, fullAccessUpgradeAsked: false, locationStatus: .notDetermined))
        }
        XCTAssertFalse(UtilityCapabilityService.defersWeatherPrompt(
            calendarStatus: .writeOnly, fullAccessUpgradeAsked: true, locationStatus: .notDetermined),
                       "the upgrade is asked once per launch, so it will not ask again")
    }

    func testWeatherNeverWaitsWhenLocationIsAlreadyAnswered() {
        for location in [CLAuthorizationStatus.authorizedAlways, .denied, .restricted] {
            XCTAssertFalse(UtilityCapabilityService.defersWeatherPrompt(
                calendarStatus: .notDetermined, fullAccessUpgradeAsked: false, locationStatus: location))
        }
    }
}
