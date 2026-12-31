import XCTest
@testable import NotchCapabilities

final class TerminalHookRemovalTests: XCTestCase {
    private let claudeCommand = "if [ -f '/Users/a/Library/Application Support/NotchFlow/ClaudeHook/notchflow-approval-hook.py' ]; then /usr/bin/python3 '/Users/a/Library/Application Support/NotchFlow/ClaudeHook/notchflow-approval-hook.py' permission; fi"
    private let codexGate = "\"/usr/bin/python3\" \"/Users/a/.codex/notchflow-codex-hook.py\" gate"
    private let codexClear = "\"/usr/bin/python3\" \"/Users/a/.codex/notchflow-codex-hook.py\" clear"

    private func group(_ commands: [String], matcher: String? = nil) -> [String: Any] {
        var group: [String: Any] = ["hooks": commands.map { ["type": "command", "command": $0] }]
        if let matcher { group["matcher"] = matcher }
        return group
    }

    func testRemovesOnlyNotchFlowEntriesAndKeepsEverythingElse() throws {
        let configuration: [String: Any] = [
            "model": "opus",
            "permissions": ["allow": ["Bash(ls:*)"]],
            "hooks": [
                "PermissionRequest": [group([claudeCommand], matcher: "*"),
                                      group(["/usr/local/bin/other-tool approve"], matcher: "Bash")],
                "PostToolUse": [group(["prettier --write"])]
            ]
        ]
        let result = NotchFlowHookEntries.removing(from: configuration)
        XCTAssertEqual(result.removed, 1)
        XCTAssertEqual(result.value["model"] as? String, "opus")
        XCTAssertNotNil(result.value["permissions"])
        let hooks = try XCTUnwrap(result.value["hooks"] as? [String: Any])
        let permission = try XCTUnwrap(hooks["PermissionRequest"] as? [[String: Any]])
        XCTAssertEqual(permission.count, 1)
        XCTAssertEqual(permission[0]["matcher"] as? String, "Bash")
        XCTAssertNotNil(hooks["PostToolUse"])
        XCTAssertFalse(NotchFlowHookEntries.contains(in: result.value))
    }

    func testASharedGroupKeepsTheOtherToolsHook() throws {
        let configuration: [String: Any] = [
            "hooks": ["Stop": [group([codexClear, "say done"])]]
        ]
        let result = NotchFlowHookEntries.removing(from: configuration)
        XCTAssertEqual(result.removed, 1)
        let stop = try XCTUnwrap((result.value["hooks"] as? [String: Any])?["Stop"] as? [[String: Any]])
        let commands = (stop[0]["hooks"] as? [[String: Any]])?.compactMap { $0["command"] as? String }
        XCTAssertEqual(commands, ["say done"])
    }

    func testEmptiedEventsAndHooksKeyAreDropped() {
        let configuration: [String: Any] = [
            "hooks": [
                "PermissionRequest": [group([codexGate], matcher: "*")],
                "Stop": [group([codexClear])],
                "UserPromptSubmit": [group([codexClear])]
            ]
        ]
        let result = NotchFlowHookEntries.removing(from: configuration)
        XCTAssertEqual(result.removed, 3)
        XCTAssertNil(result.value["hooks"])
    }

    func testAnEventThatWasAlreadyEmptyIsLeftAlone() throws {
        let configuration: [String: Any] = [
            "hooks": ["Notification": [], "Stop": [group([codexClear])]]
        ]
        let result = NotchFlowHookEntries.removing(from: configuration)
        let hooks = try XCTUnwrap(result.value["hooks"] as? [String: Any])
        XCTAssertNotNil(hooks["Notification"], "not NotchFlow's to remove")
        XCTAssertNil(hooks["Stop"])
    }

    func testNothingToRemoveReturnsTheInput() {
        let configuration: [String: Any] = ["hooks": ["Stop": [group(["say done"])]]]
        let result = NotchFlowHookEntries.removing(from: configuration)
        XCTAssertEqual(result.removed, 0)
        XCTAssertTrue(NSDictionary(dictionary: result.value).isEqual(to: configuration))
    }

    func testRecognisesEveryScriptNotchFlowHasWritten() {
        XCTAssertTrue(NotchFlowHookEntries.isNotchFlowCommand(claudeCommand))
        XCTAssertTrue(NotchFlowHookEntries.isNotchFlowCommand(codexGate))
        XCTAssertTrue(NotchFlowHookEntries.isNotchFlowCommand("python3 ~/.claude/notchflow/notchflow-hook.py busy"))
        XCTAssertTrue(NotchFlowHookEntries.isNotchFlowCommand("python3 '/Users/a/Library/Application Support/NotchFlow/claude-hook.py'"))
        XCTAssertFalse(NotchFlowHookEntries.isNotchFlowCommand("python3 ~/bin/claude-hook.py"))
        XCTAssertFalse(NotchFlowHookEntries.isNotchFlowCommand("prettier --write"))
    }
}

final class TerminalApprovalRoutingTests: XCTestCase {
    private func lookup(_ table: [Int32: (String, Int32)]) -> (Int32) -> (name: String, parent: Int32)? {
        { pid in table[pid].map { (name: $0.0, parent: $0.1) } }
    }

    func testAHookUnderAnSSHLoginIsRemote() {
        let table: [Int32: (String, Int32)] = [
            500: ("python3", 400), 400: ("claude", 300), 300: ("zsh", 200),
            200: ("sshd-session", 100), 100: ("sshd", 1)
        ]
        XCTAssertTrue(TerminalApprovalRouting.hasRemoteLoginAncestor(pid: 500, lookup: lookup(table)))
    }

    func testAHookInALocalTerminalIsNotRemote() {
        let table: [Int32: (String, Int32)] = [
            500: ("python3", 400), 400: ("claude", 300), 300: ("zsh", 250),
            250: ("login", 200), 200: ("Terminal", 1)
        ]
        XCTAssertFalse(TerminalApprovalRouting.hasRemoteLoginAncestor(pid: 500, lookup: lookup(table)))
    }

    func testAnUnreadableOrLoopingTreeStops() {
        XCTAssertFalse(TerminalApprovalRouting.hasRemoteLoginAncestor(pid: 500, lookup: { _ in nil }))
        let loop: [Int32: (String, Int32)] = [500: ("a", 400), 400: ("b", 500)]
        XCTAssertFalse(TerminalApprovalRouting.hasRemoteLoginAncestor(pid: 500, lookup: lookup(loop)))
    }

    func testMoshCounts() {
        XCTAssertTrue(TerminalApprovalRouting.isRemoteLoginProcess(named: "mosh-server"))
        XCTAssertFalse(TerminalApprovalRouting.isRemoteLoginProcess(named: "sshfs"))
    }

    func testAwayOrRemoteHandsBack() {
        XCTAssertFalse(TerminalApprovalRouting.handsBackToTerminal(screenLocked: false, onConsole: true, remote: false))
        XCTAssertTrue(TerminalApprovalRouting.handsBackToTerminal(screenLocked: true, onConsole: true, remote: false))
        XCTAssertTrue(TerminalApprovalRouting.handsBackToTerminal(screenLocked: false, onConsole: false, remote: false))
        XCTAssertTrue(TerminalApprovalRouting.handsBackToTerminal(screenLocked: false, onConsole: true, remote: true))
    }
}

final class TerminalHookConsentTests: XCTestCase {
    func testAStoredAnswerWins() {
        XCTAssertEqual(TerminalHookConsent.effective(stored: .declined, notchFlowEntriesPresent: true), .declined)
        XCTAssertEqual(TerminalHookConsent.effective(stored: .allowed, notchFlowEntriesPresent: false), .allowed)
    }

    func testHooksFromAnEarlierVersionCountAsAllowed() {
        XCTAssertEqual(TerminalHookConsent.effective(stored: nil, notchFlowEntriesPresent: true), .allowed)
    }

    func testAFreshMacIsNotAnswered() {
        XCTAssertNil(TerminalHookConsent.effective(stored: nil, notchFlowEntriesPresent: false))
    }

    func testStoreRoundTrips() throws {
        let suite = "TerminalHookConsentTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertNil(TerminalHookConsent.stored(in: defaults))
        TerminalHookConsent.store(.declined, in: defaults)
        XCTAssertEqual(TerminalHookConsent.stored(in: defaults), .declined)
        TerminalHookConsent.store(nil, in: defaults)
        XCTAssertNil(TerminalHookConsent.stored(in: defaults))
    }
}
