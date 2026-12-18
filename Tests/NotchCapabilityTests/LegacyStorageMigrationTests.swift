import XCTest
@testable import NotchCapabilities

/// STO-03: history moves from the inherited `Notch/` folder into
/// `NotchFlow/`. Every case runs on temporary folders, never on the real
/// Application Support.
final class LegacyStorageMigrationTests: XCTestCase {
    private var root: URL!
    private var legacy: URL { root.appendingPathComponent("Notch", isDirectory: true) }
    private var current: URL { root.appendingPathComponent("NotchFlow", isDirectory: true) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LegacyStorageMigrationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ text: String, _ relative: String, in folder: URL) throws {
        let url = folder.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func read(_ relative: String, in folder: URL) -> String? {
        (try? Data(contentsOf: folder.appendingPathComponent(relative))).map { String(decoding: $0, as: UTF8.self) }
    }

    private func seedLegacy() throws {
        try write("[old history]", "history.json", in: legacy)
        try write("jpeg", "HistoryImages/A.jpg", in: legacy)
        try write("log", "AgentRunLogs/T.out.jsonl", in: legacy)
    }

    func testOnlyTheOldFolderExists_everythingIsCopiedAndTheOldFolderIsLeftAlone() throws {
        try seedLegacy()

        let result = LegacyStorageMigration.migrate(from: legacy, to: current)

        XCTAssertEqual(result.directory, current)
        XCTAssertEqual(result.outcome, .migrated(["history.json", "HistoryImages", "AgentRunLogs"]))
        XCTAssertEqual(read("history.json", in: current), "[old history]")
        XCTAssertEqual(read("HistoryImages/A.jpg", in: current), "jpeg")
        XCTAssertEqual(read("AgentRunLogs/T.out.jsonl", in: current), "log")
        // Copied, not moved: another app may still use the old folder.
        XCTAssertEqual(read("history.json", in: legacy), "[old history]")
        XCTAssertEqual(read("HistoryImages/A.jpg", in: legacy), "jpeg")
        // No staging names left behind.
        let names = try FileManager.default.contentsOfDirectory(atPath: current.path)
        XCTAssertFalse(names.contains { $0.hasSuffix(".migrating") })
    }

    func testOnlyTheNewFolderExists_nothingHappens() throws {
        try write("[new history]", "history.json", in: current)

        let result = LegacyStorageMigration.migrate(from: legacy, to: current)

        XCTAssertEqual(result.directory, current)
        XCTAssertEqual(result.outcome, .nothingToMigrate)
        XCTAssertEqual(read("history.json", in: current), "[new history]")
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testNeitherFolderExists_theNewFolderIsUsed() {
        let result = LegacyStorageMigration.migrate(from: legacy, to: current)
        XCTAssertEqual(result.directory, current)
        XCTAssertEqual(result.outcome, .nothingToMigrate)
    }

    func testBothExist_theNewCopyWinsAndOnlyMissingItemsAreCopied() throws {
        try seedLegacy()
        try write("[new history]", "history.json", in: current)
        try write("new jpeg", "HistoryImages/B.jpg", in: current)

        let result = LegacyStorageMigration.migrate(from: legacy, to: current)

        XCTAssertEqual(result.directory, current)
        XCTAssertEqual(result.outcome, .migrated(["AgentRunLogs"]))
        XCTAssertEqual(read("history.json", in: current), "[new history]", "never overwritten")
        XCTAssertNil(read("HistoryImages/A.jpg", in: current), "a folder present in the new place is not merged")
        XCTAssertEqual(read("HistoryImages/B.jpg", in: current), "new jpeg")
        XCTAssertEqual(read("AgentRunLogs/T.out.jsonl", in: current), "log")
        XCTAssertEqual(read("history.json", in: legacy), "[old history]")
    }

    func testBothExistAndEverythingIsAlreadyThere_nothingHappens() throws {
        try seedLegacy()
        _ = LegacyStorageMigration.migrate(from: legacy, to: current)
        try write("[newer history]", "history.json", in: current)

        let second = LegacyStorageMigration.migrate(from: legacy, to: current)

        XCTAssertEqual(second.outcome, .nothingToMigrate, "a second launch must not copy again")
        XCTAssertEqual(read("history.json", in: current), "[newer history]")
    }

    func testACopyThatFails_keepsTheOldFolderInUseAndRollsBackPartialCopies() throws {
        try seedLegacy()
        struct DiskFull: Error {}

        let result = LegacyStorageMigration.migrate(from: legacy, to: current) { source, destination in
            // history.json copies fine, the images do not.
            guard source.lastPathComponent != "HistoryImages" else { throw DiskFull() }
            try FileManager.default.copyItem(at: source, to: destination)
        }

        XCTAssertEqual(result.directory, legacy, "nothing may be read from a half-migrated folder")
        guard case .failed = result.outcome else { return XCTFail("expected a failure, got \(result.outcome)") }
        XCTAssertNil(read("history.json", in: current), "the copy made in this attempt is rolled back")
        XCTAssertFalse(FileManager.default.fileExists(atPath: current.appendingPathComponent("HistoryImages").path))
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: current.path)) ?? []
        XCTAssertEqual(leftovers, [], "no staging files are left behind")
        XCTAssertEqual(read("history.json", in: legacy), "[old history]")
        XCTAssertEqual(read("HistoryImages/A.jpg", in: legacy), "jpeg")

        // The next launch, with a working disk, finishes the job.
        let retry = LegacyStorageMigration.migrate(from: legacy, to: current)
        XCTAssertEqual(retry.directory, current)
        XCTAssertEqual(read("HistoryImages/A.jpg", in: current), "jpeg")
    }
}
