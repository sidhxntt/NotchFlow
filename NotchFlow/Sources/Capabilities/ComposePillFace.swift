import Foundation

/// Which face the prompt's destination pill shows.
///
/// An armed agent compose owns the line: Enter starts an agent run, so the pill
/// must say Agent and name the engine. It used to keep showing the Ask or
/// Capture face it would return to, which made agent mode read "Ask" (or
/// "Capture Codex", once the engine suffix was appended to Capture).
public enum ComposePillFace: Equatable, Sendable {
    case ask
    case capture
    case agent(engine: String)

    /// - Parameters:
    ///   - agentArmed: whether the agent compose is active.
    ///   - engine: the armed engine's display name.
    ///   - captureDestination: whether the Ask/Capture destination is a note or
    ///     reminder. Ignored while an agent is armed.
    public static func resolve(agentArmed: Bool, engine: String,
                               captureDestination: Bool) -> ComposePillFace {
        if agentArmed { return .agent(engine: engine) }
        return captureDestination ? .capture : .ask
    }
}
