import Foundation

/// Which picker ⌘⇧I opens.
///
/// It used to open the agent's model and effort card whenever an agent CLI was
/// installed, but that card hangs off the agent compose chip, which is only on
/// screen in agent mode. Everywhere else the flag was set with no card to show,
/// so nothing opened and the raised flag also kept the notch from folding.
/// Each target here has its control on screen when it is chosen.
public enum PickerShortcutTarget: Equatable, Sendable {
    /// The agent compose chip's model and effort card.
    case agentPicker
    /// The Ask model chip's recent-models menu.
    case askModelMenu
    /// The cross-provider model menu, hung from the notch body itself, so it
    /// can always be shown.
    case modelMenu

    /// - Parameters:
    ///   - composeRowVisible: the idle prompt's pill row is on screen (the Chat
    ///     tab, idle, Recent folded, not a Shortcuts prompt).
    ///   - agentComposeActive: the agent compose is armed.
    ///   - askDestination: the destination is Ask, not a note or reminder.
    public static func resolve(composeRowVisible: Bool, agentComposeActive: Bool,
                               askDestination: Bool) -> PickerShortcutTarget {
        guard composeRowVisible else { return .modelMenu }
        if agentComposeActive { return .agentPicker }
        return askDestination ? .askModelMenu : .modelMenu
    }
}
