import XCTest
@testable import NotchCapabilities

final class AIActivityProjectKeyTests: XCTestCase {
    func testTwoFoldersWithOneNameGetDistinctLabels() {
        let keys = ["/Users/a/work/app", "/Users/a/personal/app", "/Users/a/site"]
        XCTAssertEqual(AIActivityProject.label(for: keys[0], among: keys), "work/app")
        XCTAssertEqual(AIActivityProject.label(for: keys[1], among: keys), "personal/app")
        XCTAssertEqual(AIActivityProject.label(for: keys[2], among: keys), "site")
    }

    func testABareLegacyNameFoldsIntoItsOnePath() {
        let keys: Set<String> = ["/Users/a/work/app", "/Users/a/site"]
        XCTAssertEqual(AIActivityProject.canonical("app", among: keys), "/Users/a/work/app")
        XCTAssertEqual(AIActivityProject.canonical(nil, among: keys), AIActivityProject.externalSessions)
    }

    func testAnAmbiguousLegacyNameStaysOnItsOwn() {
        let keys: Set<String> = ["/Users/a/work/app", "/Users/a/personal/app"]
        XCTAssertEqual(AIActivityProject.canonical("app", among: keys), "app")
    }

    func testWorktreeFoldersGroupUnderTheirRepository() {
        XCTAssertEqual(AIActivityProject.key(forWorkingDirectory: "/Users/a/NotchFlow/.claude/worktrees/agent-1"),
                       "/Users/a/NotchFlow")
        XCTAssertEqual(AIActivityProject.key(forWorkingDirectory: "/Users/a/NotchFlow/.worktrees/fix-x/src"),
                       "/Users/a/NotchFlow")
        XCTAssertEqual(AIActivityProject.key(forWorkingDirectory: "/Users/a/NotchFlow"), "/Users/a/NotchFlow")
    }

    func testAWorktreeGitFileNamesItsRepository() {
        XCTAssertEqual(AIActivityProject.repositoryRoot(fromGitFile: "gitdir: /Users/a/repo/.git/worktrees/feature\n",
                                                        worktree: "/Users/a/elsewhere/feature"),
                       "/Users/a/repo")
        XCTAssertEqual(AIActivityProject.repositoryRoot(fromGitFile: "gitdir: ../repo/.git/worktrees/feature",
                                                        worktree: "/Users/a/feature"),
                       "/Users/a/repo")
        XCTAssertNil(AIActivityProject.repositoryRoot(fromGitFile: "gitdir: /Users/a/repo/.git/modules/sub",
                                                      worktree: "/Users/a/repo/sub"))
    }
}
