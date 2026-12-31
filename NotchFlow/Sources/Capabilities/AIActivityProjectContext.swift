import Foundation

/// One live session's context reading, as the AI activity monitor sees it.
public struct AIActivityContextCandidate: Equatable, Sendable {
    /// The usage page this session belongs to ("Claude", "Codex").
    public let provider: String
    /// The CLI's own session id, when known. Used to count each session once.
    public let sessionID: String?
    public let used: Int?
    public let window: Int?
    /// When the session last wrote anything. The newest one is the reading shown.
    public let lastActivityAt: Date?

    public init(provider: String, sessionID: String?, used: Int?, window: Int?, lastActivityAt: Date?) {
        self.provider = provider; self.sessionID = sessionID
        self.used = used; self.window = window; self.lastActivityAt = lastActivityAt
    }
}

/// What the Usage card says about one project's context.
public struct AIActivityContextReading: Equatable, Sendable {
    public let used: Int
    public let window: Int
    /// How many live sessions of this provider the project has. Above one, the
    /// reading is the most recently active session's, and the card says so.
    public let liveSessions: Int

    public var remaining: Int { max(0, window - used) }
    public var percentUsed: Int { Int((Double(used) / Double(max(1, window)) * 100).rounded()) }
}

/// Folds a project's live sessions into the numbers the Usage card shows.
///
/// Context belongs to one session, never to a project: two sessions in the
/// same folder each hold their own window. The card used to show whichever
/// session happened to be folded in last — from either provider — beside a
/// session count that counted a live session twice when it also had recorded
/// usage. This picks one honest reading instead: the newest session of the
/// selected provider, with how many others there are.
public enum AIActivityProjectContext {

    public static func reading(provider: String,
                               among candidates: [AIActivityContextCandidate]) -> AIActivityContextReading? {
        let own = candidates.filter { $0.provider == provider }
        let measured = own.filter { ($0.used ?? 0) > 0 }
        guard let newest = measured.max(by: { ($0.lastActivityAt ?? .distantPast) < ($1.lastActivityAt ?? .distantPast) }),
              let used = newest.used else { return nil }
        // Never a window smaller than what the session holds.
        let window = max(used, newest.window ?? used)
        return .init(used: used, window: window, liveSessions: own.count)
    }

    /// Sessions seen in recorded usage plus live ones, each counted once.
    public static func sessionCount(recorded: Set<String>, live: [AIActivityContextCandidate]) -> Int {
        var seen = Set(recorded.map(canonicalSessionID))
        var anonymous = 0
        for session in live {
            guard let id = session.sessionID.map(canonicalSessionID), !id.isEmpty else {
                anonymous += 1
                continue
            }
            seen.insert(id)
        }
        return seen.count + anonymous
    }

    /// Codex usage is recorded under the rollout's file name
    /// (`rollout-2026-12-22T10-00-00-<uuid>`) while its live session is known
    /// by the bare uuid; both reduce to the uuid so one session counts once.
    public static func canonicalSessionID(_ id: String) -> String {
        let lowered = id.lowercased()
        guard lowered.hasPrefix("rollout-"), lowered.count > 36 else { return lowered }
        let tail = String(lowered.suffix(36))
        return UUID(uuidString: tail) != nil ? tail : lowered
    }
}
