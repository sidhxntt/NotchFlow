import Foundation

/// Where NotchFlow keeps its own files under Application Support.
///
/// One place that names the directory, so the File Tray's copies of dropped
/// files, the local diagnostics log and the fitted intent heads can't drift onto
/// three different paths.
public enum AppSupportPaths {
    public static let directoryName = "NotchFlow"

    /// `~/Library/Application Support/NotchFlow`. Nil only when Application
    /// Support itself cannot be resolved. Callers create what they need — this
    /// hands back a location, not a guarantee that anything exists yet.
    public static var appDirectory: URL? {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    /// The File Tray's own subdirectory.
    public static var fileTrayDirectory: URL? {
        appDirectory?.appendingPathComponent("FileTray", isDirectory: true)
    }

    /// Where `IntentEngine` caches its fitted classifier heads.
    public static var intentHeadsDirectory: URL? {
        appDirectory?.appendingPathComponent("IntentHeads", isDirectory: true)
    }
}

/// A tiny append-only JSONL journal. Token events are valuable only while they
/// are recent, but a growing `[Event]` encoded back into UserDefaults on every
/// import makes a cold start pay for the whole archive repeatedly. A newline is
/// the commit boundary: a crash can leave one incomplete last record, never
/// invalidate the durable records before it.
public struct TokenLedger: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func records() throws -> [Data] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        // Only newline-terminated records are committed. A partial trailing
        // write is deliberately ignored and will be replaced by later appends.
        var lines = data.split(separator: UInt8(0x0A), omittingEmptySubsequences: true)
        if data.last != 0x0A, !lines.isEmpty {
            lines.removeLast()
        }
        return lines.map { Data($0) }
    }

    public func append(_ record: Data) throws {
        try append([record])
    }

    /// Several records in one write and one flush: a backfill adds thousands.
    public func append(_ records: [Data]) throws {
        guard !records.isEmpty else { return }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        // One write, so a record and its commit newline land together.
        var data = Data()
        for record in records {
            data.append(record)
            data.append(0x0A)
        }
        handle.write(data)
        try handle.synchronize()
    }

    public func replace(with records: [Data]) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var data = Data()
        for record in records {
            data.append(record)
            data.append(0x0A)
        }
        try data.write(to: url, options: .atomic)
    }
}


/// Moves NotchFlow's history out of the folder it inherited.
///
/// History, its images and the agent run logs were kept in
/// `~/Library/Application Support/Notch/`, the folder name of the upstream app
/// NotchFlow grew from, while every other NotchFlow file lives in
/// `Application Support/NotchFlow/`. Another app built on the same upstream
/// would read and write the same files (STO-03). This copies them into
/// NotchFlow's own folder once.
///
/// The rules, each pinned by `LegacyStorageMigrationTests`:
/// - Copy, never move. The old folder may belong to that other app, so it is
///   left exactly as it was.
/// - An item already present in the new folder wins and is never overwritten;
///   only items missing there are copied.
/// - Each item is copied under a temporary name and renamed into place, so a
///   crash mid-copy never leaves a half-copied archive under the real name.
/// - All or nothing: if any copy fails, the copies made in this attempt are
///   removed and the app keeps using the old folder for this launch. Nothing
///   is lost, and the next launch tries again from the old folder, which is
///   still the only up-to-date copy.
public enum LegacyStorageMigration {
    /// The items that lived in the old folder.
    public static let items = ["history.json", "HistoryImages", "AgentRunLogs"]

    public enum Outcome: Equatable, Sendable {
        /// Nothing in the old folder needed copying.
        case nothingToMigrate
        /// These items were copied into the new folder.
        case migrated([String])
        /// A copy failed; the old folder stays in use. Carries the reason.
        case failed(String)
    }

    public struct Result: Equatable, Sendable {
        /// The folder history, images and run logs are read from and written
        /// to for this launch.
        public let directory: URL
        public let outcome: Outcome
    }

    /// Copies what is missing from `legacy` into `current` and says which
    /// folder to use. `copy` is injectable so a failing copy can be tested.
    public static func migrate(
        from legacy: URL,
        to current: URL,
        items: [String] = items,
        fileManager: FileManager = .default,
        copy: (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }
    ) -> Result {
        let pending = items.filter { name in
            fileManager.fileExists(atPath: legacy.appendingPathComponent(name).path)
                && !fileManager.fileExists(atPath: current.appendingPathComponent(name).path)
        }
        guard !pending.isEmpty else { return Result(directory: current, outcome: .nothingToMigrate) }

        var copied: [URL] = []
        do {
            try fileManager.createDirectory(at: current, withIntermediateDirectories: true)
            for name in pending {
                let source = legacy.appendingPathComponent(name)
                let destination = current.appendingPathComponent(name)
                let staging = current.appendingPathComponent(".\(name).migrating")
                try? fileManager.removeItem(at: staging)
                do {
                    try copy(source, staging)
                    try fileManager.moveItem(at: staging, to: destination)
                } catch {
                    try? fileManager.removeItem(at: staging)
                    throw error
                }
                copied.append(destination)
            }
        } catch {
            for destination in copied { try? fileManager.removeItem(at: destination) }
            return Result(directory: legacy, outcome: .failed(error.localizedDescription))
        }
        return Result(directory: current, outcome: .migrated(pending))
    }
}

extension AppSupportPaths {
    /// `~/Library/Application Support/Notch`, where history lived before.
    public static var legacyHistoryDirectory: URL? {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Notch", isDirectory: true)
    }

    /// The folder that holds `history.json`, `HistoryImages` and
    /// `AgentRunLogs` for this launch. Resolved once, on first use, by copying
    /// anything still only in the legacy folder into NotchFlow's own; if that
    /// copy fails the legacy folder is used instead, so nothing is lost.
    /// Swift initialises a static `let` exactly once even under concurrent
    /// first access, so the migration cannot run twice.
    public static let historyDirectory: URL = {
        let current = appDirectory
            ?? FileManager.default.temporaryDirectory.appendingPathComponent(directoryName, isDirectory: true)
        guard let legacy = legacyHistoryDirectory else { return current }
        return LegacyStorageMigration.migrate(from: legacy, to: current).directory
    }()
}
