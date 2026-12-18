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

    func testCloudSyncedFoldersOutsideLibraryAreFlagged() {
        let cases: [(String, String)] = [
            ("/Users/tester/Dropbox", "Dropbox"),
            ("/Users/tester/Dropbox/Code/app", "Dropbox"),
            ("/Users/tester/Dropbox (Contoso)/repo", "Dropbox"),
            ("/Users/tester/Google Drive/My Drive/site", "Google Drive"),
            ("/Users/tester/OneDrive/repo", "OneDrive"),
            ("/Users/tester/OneDrive - Contoso/repo", "OneDrive"),
            ("/Users/tester/Box/repo", "Box"),
            ("/Users/tester/Box Sync", "Box"),
            ("/Volumes/GoogleDrive/My Drive/repo", "Google Drive"),
        ]
        for (path, service) in cases {
            XCTAssertEqual(AgentFolderRisk.assess(URL(fileURLWithPath: path), home: home),
                           .cloudSynced(service), path)
        }
    }

    func testCloudStorageInsideLibraryNamesTheService() {
        let cases: [(String, String)] = [
            ("/Users/tester/Library/CloudStorage/Dropbox/repo", "Dropbox"),
            ("/Users/tester/Library/CloudStorage/GoogleDrive-me@example.com/My Drive/x", "Google Drive"),
            ("/Users/tester/Library/CloudStorage/OneDrive-Personal/repo", "OneDrive"),
            ("/Users/tester/Library/CloudStorage/Box-Box/repo", "Box"),
            ("/Users/tester/Library/CloudStorage/pCloudDrive/repo", "cloud storage"),
            ("/Users/tester/Library/Mobile Documents/com~apple~CloudDocs/repo", "iCloud Drive"),
        ]
        for (path, service) in cases {
            XCTAssertEqual(AgentFolderRisk.assess(URL(fileURLWithPath: path), home: home),
                           .cloudSynced(service), path)
        }
    }

    func testLookalikeFolderNamesAreNotCloudSynced() {
        for path in ["/Users/tester/Code/Dropbox", "/Users/tester/Boxes/repo",
                     "/Users/tester/DropboxTools", "/Users/tester/Code/OneDrive/repo"] {
            XCTAssertEqual(AgentFolderRisk.assess(URL(fileURLWithPath: path), home: home),
                           .none, path)
        }
    }

    func testOverlappingFoldersAreTheSameOrNested() {
        let repo = URL(fileURLWithPath: "/Users/tester/Code/app")
        XCTAssertTrue(AgentFolderRisk.overlaps(repo, URL(fileURLWithPath: "/Users/tester/Code/app/")))
        XCTAssertTrue(AgentFolderRisk.overlaps(repo, URL(fileURLWithPath: "/Users/tester/Code/app/web")))
        XCTAssertTrue(AgentFolderRisk.overlaps(URL(fileURLWithPath: "/Users/tester/Code"), repo))
        XCTAssertFalse(AgentFolderRisk.overlaps(repo, URL(fileURLWithPath: "/Users/tester/Code/app-two")))
        XCTAssertFalse(AgentFolderRisk.overlaps(repo, URL(fileURLWithPath: "/Users/tester/Code/other")))
        XCTAssertTrue(AgentFolderRisk.overlaps(URL(fileURLWithPath: "/"), repo))
    }

    func testPrivacyHintOnlyForProtectedFolders() {
        let denied = "Error: EPERM: operation not permitted, scandir '/Users/tester/Desktop/app'"
        XCTAssertNotNil(AgentFailureHint.privacyHint(
            reason: denied, folder: URL(fileURLWithPath: "/Users/tester/Desktop/app"), home: home))
        XCTAssertNotNil(AgentFailureHint.privacyHint(
            reason: "ls: .: Operation not permitted",
            folder: URL(fileURLWithPath: "/Volumes/Work/repo"), home: home))
        XCTAssertNotNil(AgentFailureHint.privacyHint(
            reason: "Operation not permitted",
            folder: URL(fileURLWithPath: "/Users/tester/Library/Mobile Documents/com~apple~CloudDocs/x"),
            home: home))
        // Same words from an engine sandbox in an ordinary folder: no hint.
        XCTAssertNil(AgentFailureHint.privacyHint(
            reason: "Operation not permitted",
            folder: URL(fileURLWithPath: "/Users/tester/Code/app"), home: home))
        // A protected folder failing for another reason: no hint.
        XCTAssertNil(AgentFailureHint.privacyHint(
            reason: "Model not found",
            folder: URL(fileURLWithPath: "/Users/tester/Documents/app"), home: home))
        // A lookalike name is not the protected folder.
        XCTAssertFalse(AgentFailureHint.isPrivacyProtected(
            URL(fileURLWithPath: "/Users/tester/Desktops/app"), home: home))
    }

    func testStderrReasonSkipsArgumentParserBoilerplate() {
        let clap = """
        error: unexpected argument '--no-memory' found

          tip: to pass '--no-memory' as a value, use '-- --no-memory'

        Usage: grok [OPTIONS]

        For more information, try '--help'.
        """
        XCTAssertEqual(AgentFailureHint.stderrReason(clap),
                       "error: unexpected argument '--no-memory' found")
        XCTAssertEqual(AgentFailureHint.stderrReason("error: unknown option '--yolo'\n"),
                       "error: unknown option '--yolo'")
        XCTAssertEqual(AgentFailureHint.stderrReason("warming up\nAuthentication required"),
                       "Authentication required")
        XCTAssertEqual(AgentFailureHint.stderrReason("\n  \n"), "")
        XCTAssertEqual(AgentFailureHint.stderrReason("Usage: pi [options]"), "Usage: pi [options]")
    }
}
