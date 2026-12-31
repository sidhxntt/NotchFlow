import Foundation

public final class ShelfPersistenceService: @unchecked Sendable {
    public static let shared = ShelfPersistenceService(defaults: .standard)
    public static let ephemeral = ShelfPersistenceService(defaults: nil)
    private let defaults: UserDefaults?
    private let key = "notchflow.file-tray.items"

    public init(defaults: UserDefaults?) {
        self.defaults = defaults
    }

    public func load() -> [NotchShelfItem] {
        guard let data = defaults?.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([NotchShelfItem].self, from: data)) ?? []
    }

    /// False when something is stored but no longer decodes. `load()` then
    /// returns an empty tray, and nothing may treat that as "the tray is
    /// empty" when deciding what to delete.
    public var storedItemsAreReadable: Bool {
        guard let data = defaults?.data(forKey: key) else { return true }
        return (try? JSONDecoder().decode([NotchShelfItem].self, from: data)) != nil
    }

    public func save(_ items: [NotchShelfItem]) {
        guard let defaults, let data = try? JSONEncoder().encode(items) else { return }
        defaults.set(data, forKey: key)
    }
}
