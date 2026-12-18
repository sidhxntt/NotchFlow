import Foundation

/// The intentional pause before hover opens the notch. Keeping this policy free
/// of AppKit lets its user-facing distinctions stay covered by unit tests.
public enum HoverDwellPolicy {
    public enum Level: String, CaseIterable, Sendable {
        case click
        case low
        case balanced
        case instant
    }

    /// `nil` means this level does not open from hover at all. A positive delay
    /// requires the pointer to dwell on the resting notch; zero opens at once.
    public static func openingDelay(for level: Level) -> TimeInterval? {
        switch level {
        case .click:    nil
        case .low:      0.5
        case .balanced: 0.25
        case .instant:  0
        }
    }
}

/// Which panels take the mouse (DSP-01).
///
/// Each display's panel is a 760 by 640 transparent window over the top centre
/// of the screen, where browser tabs, toolbars and menu bar items live. AppKit
/// passes a click through a pixel only when it is fully transparent, and the
/// island's soft shadow and glow are not, so a window that always took the
/// mouse swallowed clicks meant for the app below. The panel takes the mouse
/// only while the pointer is over the visible island, padded by `slop`, and
/// lets everything else fall through.
public enum PanelPointerPolicy {
    /// Padding while the island is resting: the pointer crosses it on the way in,
    /// so the window is already taking the mouse when the hover reaches the notch.
    public static let restingSlop: CGFloat = 24
    /// Padding while the island is open: small, so clicks just outside the glass
    /// reach the app below, yet wide enough that leaving the glass is seen.
    public static let openSlop: CGFloat = 8

    /// - Parameters:
    ///   - pointer: the pointer in screen coordinates.
    ///   - interactiveRects: what the island draws on this display, in screen
    ///     coordinates. Empty means the geometry is not known yet, and the
    ///     panel keeps taking the mouse as it always did.
    ///   - buttonHeld: a mouse button is down right now.
    ///   - currentlyAccepting: the panel takes the mouse right now.
    public static func acceptsMouse(pointer: CGPoint,
                                    interactiveRects: [CGRect],
                                    slop: CGFloat,
                                    buttonHeld: Bool,
                                    currentlyAccepting: Bool) -> Bool {
        guard !interactiveRects.isEmpty else { return true }
        if interactiveRects.contains(where: { $0.insetBy(dx: -slop, dy: -slop).contains(pointer) }) {
            return true
        }
        // A press that began on the island keeps its window until the button is
        // released, so a drag out of it (tear-off, a text selection) is never
        // cut off halfway.
        return buttonHeld && currentlyAccepting
    }
}
