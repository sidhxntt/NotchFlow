import XCTest
@testable import NotchCapabilities

/// SET-02: the Dock icon and the menu-bar icon can each be hidden, but never
/// both, so there is always a durable way back into the app.
final class AppEntryRoutePolicyTests: XCTestCase {
    func testAtLeastOneIconMustStay() {
        XCTAssertTrue(AppEntryRoutePolicy.keepsDurableRoute(dockIconShown: true, menuBarIconShown: true))
        XCTAssertTrue(AppEntryRoutePolicy.keepsDurableRoute(dockIconShown: true, menuBarIconShown: false))
        XCTAssertTrue(AppEntryRoutePolicy.keepsDurableRoute(dockIconShown: false, menuBarIconShown: true))
        XCTAssertFalse(AppEntryRoutePolicy.keepsDurableRoute(dockIconShown: false, menuBarIconShown: false))
    }

    func testTheLastIconCannotBeHidden() {
        XCTAssertFalse(AppEntryRoutePolicy.canHideMenuBarIcon(dockIconShown: false))
        XCTAssertTrue(AppEntryRoutePolicy.canHideMenuBarIcon(dockIconShown: true))
        XCTAssertFalse(AppEntryRoutePolicy.canHideDockIcon(menuBarIconShown: false))
        XCTAssertTrue(AppEntryRoutePolicy.canHideDockIcon(menuBarIconShown: true))
    }
}
