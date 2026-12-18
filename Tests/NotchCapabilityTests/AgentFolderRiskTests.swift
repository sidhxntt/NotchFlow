import XCTest
@testable import NotchCapabilities

final class AgentFolderRiskTests: XCTestCase {
    private let home = URL(fileURLWithPath: "/Users/tester")

    func testOrdinaryProjectFolderIsNotFlagged() {
        let project = URL(fileURLWithPath: "/Users/tester/Code/notchflow")
        XCTAssertEqual(AgentFolderRisk.assess(project, home: home), .none)
        let onDesktop = URL(fileURLWithPath: "/Users/tester/Desktop/Code/Products/app")
        XCTAssertEqual(AgentFolderRisk.assess(onDesktop, home: home), .none)
    }

    func testHomeRootAndSystemFoldersAreFlagged() {
        for path in ["/", "/Users/tester", "/Users", "/System", "/Applications", "/Volumes"] {
            let risk = AgentFolderRisk.assess(URL(fileURLWithPath: path), home: home)
            XCTAssertNotEqual(risk, .none, "\(path) should need confirmation")
        }
    }

    func testWholeUserFoldersAndLibraryAreFlagged() {
        for path in ["/Users/tester/Desktop", "/Users/tester/Documents",
                     "/Users/tester/Downloads", "/Users/tester/Library",
                     "/Users/tester/Library/Application Support/NotchFlow"] {
            let risk = AgentFolderRisk.assess(URL(fileURLWithPath: path), home: home)
            XCTAssertNotEqual(risk, .none, "\(path) should need confirmation")
        }
    }

    func testVolumeRootIsFlaggedButAFolderOnItIsNot() {
        XCTAssertNotEqual(AgentFolderRisk.assess(URL(fileURLWithPath: "/Volumes/Work"), home: home), .none)
        XCTAssertEqual(AgentFolderRisk.assess(URL(fileURLWithPath: "/Volumes/Work/repo"), home: home), .none)
    }

    func testTrailingSlashAndDotSegmentsAreNormalised() {
        XCTAssertNotEqual(AgentFolderRisk.assess(URL(fileURLWithPath: "/Users/tester/"), home: home), .none)
        XCTAssertNotEqual(
            AgentFolderRisk.assess(URL(fileURLWithPath: "/Users/tester/Code/.."), home: home), .none)
    }
}
