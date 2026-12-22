import XCTest
@testable import NotchCapabilities

final class ClaudeLifecycleHookTests: XCTestCase {
    private let script = "/Users/a/.claude/notchflow/notchflow-hook.py"

    private func commands(_ configuration: [String: Any], _ event: String) -> [String] {
        let groups = (configuration["hooks"] as? [String: Any])?[event] as? [[String: Any]] ?? []
        return groups.flatMap { ($0["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String } }
    }

    func testFreshSettingsGetEveryLifecycleEntry() throws {
        let result = NotchFlowHookEntries.ensuringClaudeLifecycleHooks(
            in: ["model": "opus"], scriptPath: script)
        XCTAssertEqual(result.added, 5)
        XCTAssertEqual(result.value["model"] as? String, "opus")
        let hooks = try XCTUnwrap(result.value["hooks"] as? [String: Any])
        let pre = try XCTUnwrap(hooks["PreToolUse"] as? [[String: Any]])
        XCTAssertEqual(pre.first?["matcher"] as? String, "AskUserQuestion|ExitPlanMode")
        XCTAssertEqual(commands(result.value, "PreToolUse"),
                       [NotchFlowHookEntries.claudeLifecycleCommand(scriptPath: script, action: "ask")])
        XCTAssertEqual(commands(result.value, "PostToolUse"),
                       [NotchFlowHookEntries.claudeLifecycleCommand(scriptPath: script, action: "busydone")])
        let notification = try XCTUnwrap(hooks["Notification"] as? [[String: Any]])
        XCTAssertEqual(notification.first?["matcher"] as? String, "idle_prompt")
        XCTAssertNil((hooks["Stop"] as? [[String: Any]])?.first?["matcher"])
        XCTAssertTrue(commands(result.value, "UserPromptSubmit").first?.hasSuffix(" start; fi") == true)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(result.value))
        XCTAssertTrue(NotchFlowHookEntries.contains(in: result.value))
    }

    func testSecondPassAddsNothing() {
        let once = NotchFlowHookEntries.ensuringClaudeLifecycleHooks(in: [:], scriptPath: script)
        let twice = NotchFlowHookEntries.ensuringClaudeLifecycleHooks(in: once.value, scriptPath: script)
        XCTAssertEqual(twice.added, 0)
    }

    func testAnEarlierHandInstallIsNotDuplicated() {
        let old = "\"/usr/bin/python3\" \"\(script)\""
        func group(_ action: String, _ matcher: String? = nil) -> [String: Any] {
            var group: [String: Any] = ["hooks": [["type": "command", "command": "\(old) \(action)"]]]
            if let matcher { group["matcher"] = matcher }
            return group
        }
        let configuration: [String: Any] = ["hooks": [
            "PreToolUse": [group("ask", "AskUserQuestion|ExitPlanMode"), group("busy", "*")],
            "PostToolUse": [group("clear", "AskUserQuestion|ExitPlanMode"), group("busydone", "*")],
            "Notification": [group("idle", "idle_prompt")],
            "Stop": [group("done")],
            "UserPromptSubmit": [group("start")]
        ]]
        let result = NotchFlowHookEntries.ensuringClaudeLifecycleHooks(in: configuration, scriptPath: script)
        XCTAssertEqual(result.added, 0)
    }

    func testBusydoneDoesNotCountAsDoneAndOtherToolsStay() {
        let configuration: [String: Any] = ["hooks": [
            "Stop": [["hooks": [["type": "command", "command": "\"/usr/bin/python3\" \"\(script)\" busydone"],
                                ["type": "command", "command": "say finished"]]]]
        ]]
        let result = NotchFlowHookEntries.ensuringClaudeLifecycleHooks(in: configuration, scriptPath: script)
        XCTAssertEqual(result.added, 5)
        let stop = commands(result.value, "Stop")
        XCTAssertEqual(stop.count, 3)
        XCTAssertTrue(stop.contains("say finished"))
    }

    func testRemoveTakesTheLifecycleEntriesOutAgain() {
        let added = NotchFlowHookEntries.ensuringClaudeLifecycleHooks(
            in: ["hooks": ["Stop": [["hooks": [["type": "command", "command": "say finished"]]]]]],
            scriptPath: script)
        let removed = NotchFlowHookEntries.removing(from: added.value)
        XCTAssertEqual(removed.removed, 5)
        XCTAssertFalse(NotchFlowHookEntries.contains(in: removed.value))
        XCTAssertEqual(commands(removed.value, "Stop"), ["say finished"])
    }

    func testCommandQuotesAPathWithAQuote() {
        let command = NotchFlowHookEntries.claudeLifecycleCommand(scriptPath: "/Users/o'neil/x/notchflow-hook.py",
                                                                  action: "idle")
        XCTAssertTrue(command.contains("'/Users/o'\\''neil/x/notchflow-hook.py'"))
        XCTAssertTrue(command.hasSuffix(" idle; fi"))
    }
}
