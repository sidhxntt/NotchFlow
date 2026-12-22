import Foundation

/// The "Session N" numbers on the Agent tab's rows.
///
/// The number used to be the row's position, so "NotchBrain · Session 1"
/// became "Session 2" the moment a new run started above it. Each row now
/// keeps the number it was first given for as long as it is on the tab; a new
/// row takes the smallest number not in use, so numbers stay small.
public struct AgentSessionNumbers: Equatable, Sendable {
    private var assigned: [String: Int] = [:]

    public init() {}

    /// Numbers for the rows on screen, in their display order. Rows no longer
    /// listed give their numbers up.
    public mutating func numbers(for keys: [String]) -> [String: Int] {
        let present = Set(keys)
        assigned = assigned.filter { present.contains($0.key) }
        var used = Set(assigned.values)
        var next = 1
        for key in keys where assigned[key] == nil {
            while used.contains(next) { next += 1 }
            assigned[key] = next
            used.insert(next)
        }
        return assigned
    }
}
