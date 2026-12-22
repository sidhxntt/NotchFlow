import Foundation

/// A notification emitted by Codex's JSON-RPC app server.
///
/// Notifications intentionally have no JSON-RPC `id`; approvals are requests
/// and therefore do. Keeping the distinction explicit prevents a request-id
/// guard from accidentally dropping task progress and completion updates.
public struct CodexAppServerNotification: Equatable, Sendable {
    public let method: String
    public let threadID: String?
    public let delta: String?
    public let turnStatus: String?
    /// The item a delta belongs to (`item/agentMessage/delta` carries it). Two
    /// different ids in a row mean two separate messages, not one long one.
    public var itemID: String? = nil
    /// `turn.error.message` on a failed or interrupted `turn/completed`: the
    /// server's own reason, which the task card shows instead of a generic one.
    public var turnErrorMessage: String? = nil
    /// `turn.id` on `turn/started` / `turn/completed`. Tells an interrupted
    /// turn's late completion apart from the turn that replaced it.
    public var turnID: String? = nil

    public static func decode(_ data: Data) -> CodexAppServerNotification? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return decode(object)
    }

    public static func decode(_ object: [String: Any]) -> CodexAppServerNotification? {
        guard object["id"] == nil,
              let method = object["method"] as? String,
              let params = object["params"] as? [String: Any]
        else { return nil }

        let threadID = params["threadId"] as? String
        let delta = params["delta"] as? String
        let turn = params["turn"] as? [String: Any]
        let turnStatus = turn?["status"] as? String
        let errorMessage = ((turn?["error"] as? [String: Any])?["message"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return CodexAppServerNotification(method: method, threadID: threadID,
                                          delta: delta, turnStatus: turnStatus,
                                          itemID: params["itemId"] as? String,
                                          turnErrorMessage: errorMessage?.isEmpty == false
                                            ? errorMessage : nil,
                                          turnID: turn?["id"] as? String)
    }
}

/// What NotchFlow does with a request the app-server sends it (a JSON-RPC
/// message with both `method` and `id`). Every such request needs an answer:
/// one left unanswered stalls its turn until the 30-minute limit, with no card
/// on screen to say why.
public enum CodexAppServerServerRequest: Equatable, Sendable {
    /// `item/commandExecution/requestApproval`.
    case commandApproval
    /// `item/fileChange/requestApproval` or `item/permissions/requestApproval`.
    case genericApproval
    /// `mcpServer/elicitation/request` that is Codex asking whether an MCP or
    /// app tool may run (`_meta.codex_approval_kind == "mcp_tool_call"`): a card
    /// here, answered `{"action": "accept" | "decline"}`.
    case mcpToolApproval(threadID: String, title: String, detail: String?)
    /// Any other elicitation (a form to fill, a URL to open, a device check):
    /// the notch cannot show it, so it is declined at once and the tool call
    /// fails instead of hanging.
    case declineElicitation
    /// Any other request (`item/tool/requestUserInput`, `item/tool/call`, the
    /// legacy v1 approvals, token refresh, attestation): answered at once with
    /// a JSON-RPC "method not found" error.
    case unsupported

    public static func classify(method: String, params: [String: Any]) -> CodexAppServerServerRequest {
        switch method {
        case "item/commandExecution/requestApproval":
            return .commandApproval
        case "item/fileChange/requestApproval", "item/permissions/requestApproval":
            return .genericApproval
        case "mcpServer/elicitation/request":
            let meta = params["_meta"] as? [String: Any]
            guard meta?["codex_approval_kind"] as? String == "mcp_tool_call",
                  params["mode"] as? String == "form",
                  let threadID = trimmed(params["threadId"])
            else { return .declineElicitation }
            let server = trimmed(params["serverName"])
            let connector = trimmed(meta?["connector_name"])
            let tool = trimmed(meta?["tool_title"]) ?? trimmed(meta?["tool_name"])
            let source = connector ?? server
            let title = trimmed(params["message"])
                ?? "Run \(tool ?? "a tool") from \(source ?? "an MCP server")?"
            let detail = [source.map { "MCP: \($0)" }, tool].compactMap { $0 }
                .joined(separator: " · ")
            return .mcpToolApproval(threadID: threadID, title: title,
                                    detail: detail.isEmpty ? nil : detail)
        default:
            return .unsupported
        }
    }

    /// The JSON-RPC result for an MCP tool approval. Accept runs the tool once:
    /// no `_meta` persist choice, so nothing is remembered for later calls.
    public static func elicitationResult(approved: Bool) -> [String: Any] {
        approved ? ["action": "accept", "content": [String: Any]()] : ["action": "decline"]
    }

    private static func trimmed(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }
}

/// One `item/started` or `item/completed` notification from the app-server,
/// reduced to what the task's work trail shows. Field names follow the
/// app-server's generated schema (`codex app-server generate-ts`, v2
/// `ThreadItem`): items are flat objects tagged by `type`, in camelCase, which
/// is NOT the snake_case `codex exec --json` dialect the process path parses.
public struct CodexAppServerItem: Equatable, Sendable {
    public enum Phase: Equatable, Sendable { case started, completed }

    public struct FileChange: Equatable, Sendable {
        public let path: String
        /// `add`, `delete` or `update` (the schema's `PatchChangeKind.type`).
        public let kind: String
        public init(path: String, kind: String) {
            self.path = path
            self.kind = kind
        }
    }

    public enum Kind: Equatable, Sendable {
        case agentMessage(text: String)
        case command(command: String, output: String?, exitCode: Int?, status: String?)
        case fileChange(changes: [FileChange], status: String?)
        case webSearch(query: String)
        case reasoning(text: String)
        case toolCall(name: String, status: String?)
        /// Any other item type (user message, plan, compaction, …): nothing to
        /// draw, but still decoded so the caller can tell it apart from junk.
        case other(type: String)
    }

    public let phase: Phase
    public let threadID: String
    public let itemID: String
    public let kind: Kind

    public init(phase: Phase, threadID: String, itemID: String, kind: Kind) {
        self.phase = phase
        self.threadID = threadID
        self.itemID = itemID
        self.kind = kind
    }

    public static func decode(_ data: Data) -> CodexAppServerItem? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return decode(object)
    }

    public static func decode(_ object: [String: Any]) -> CodexAppServerItem? {
        guard object["id"] == nil,
              let method = object["method"] as? String,
              let params = object["params"] as? [String: Any],
              let threadID = params["threadId"] as? String,
              let item = params["item"] as? [String: Any],
              let itemID = item["id"] as? String,
              let type = item["type"] as? String
        else { return nil }
        let phase: Phase
        switch method {
        case "item/started": phase = .started
        case "item/completed": phase = .completed
        default: return nil
        }

        let kind: Kind
        switch type {
        case "agentMessage":
            kind = .agentMessage(text: item["text"] as? String ?? "")
        case "commandExecution":
            kind = .command(command: item["command"] as? String ?? "",
                            output: item["aggregatedOutput"] as? String,
                            exitCode: item["exitCode"] as? Int,
                            status: item["status"] as? String)
        case "fileChange":
            let changes = (item["changes"] as? [[String: Any]] ?? []).compactMap {
                change -> FileChange? in
                guard let path = change["path"] as? String, !path.isEmpty else { return nil }
                let kind = (change["kind"] as? [String: Any])?["type"] as? String ?? "update"
                return FileChange(path: path, kind: kind)
            }
            kind = .fileChange(changes: changes, status: item["status"] as? String)
        case "webSearch":
            kind = .webSearch(query: item["query"] as? String ?? "")
        case "reasoning":
            let summary = (item["summary"] as? [String] ?? []).joined(separator: "\n")
            kind = .reasoning(text: summary)
        case "mcpToolCall":
            let server = item["server"] as? String ?? ""
            let tool = item["tool"] as? String ?? ""
            kind = .toolCall(name: server.isEmpty ? tool : "\(server).\(tool)",
                             status: item["status"] as? String)
        case "dynamicToolCall":
            kind = .toolCall(name: item["tool"] as? String ?? "",
                             status: item["status"] as? String)
        default:
            kind = .other(type: type)
        }
        return CodexAppServerItem(phase: phase, threadID: threadID, itemID: itemID, kind: kind)
    }
}

/// How the text of one app-server turn is put together from its message
/// deltas. Codex can send several agent messages in one turn (a progress note,
/// then the report); the deltas carry only the text, so without this they ran
/// together with no break ("…the tests.Done: …"). A delta for a new item id
/// starts a new paragraph.
public struct CodexAppServerTurnText: Equatable, Sendable {
    public private(set) var text = ""
    private var lastItemID: String?

    public init() {}

    public mutating func append(_ delta: String, itemID: String?) {
        guard !delta.isEmpty else { return }
        if let itemID, let lastItemID, itemID != lastItemID, !text.isEmpty {
            if !text.hasSuffix("\n\n") {
                text += text.hasSuffix("\n") ? "\n" : "\n\n"
            }
        }
        if let itemID { lastItemID = itemID }
        text += delta
    }
}
