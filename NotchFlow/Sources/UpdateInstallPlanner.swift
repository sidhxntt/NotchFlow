import Foundation

struct UpdateInstallPreflight {
    var isWritable: (URL) -> Bool
    var isReadOnlyVolume: (URL) -> Bool

    static let live = UpdateInstallPreflight(
        isWritable: { FileManager.default.isWritableFile(atPath: $0.path) },
        isReadOnlyVolume: {
            (try? $0.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? true
        }
    )
}

enum UpdateInstallError: Error, LocalizedError {
    case destinationMissing
    case crossVolumeCandidate
    case replacementFailed(Error)
    case rollbackFailed(replacement: Error, rollback: Error)

    var errorDescription: String? {
        switch self {
        case .destinationMissing: return "The running app could not be found at its install location."
        case .crossVolumeCandidate: return "The update was not staged on the installed app's volume."
        case .replacementFailed(let error): return "The update could not replace the installed app: \(error.localizedDescription)"
        case .rollbackFailed(let replacement, let rollback):
            return "The update failed (\(replacement.localizedDescription)) and the previous app could not be restored (\(rollback.localizedDescription))."
        }
    }
}

/// Chooses between an in-place, same-volume update and the safe manual-DMG
/// route. It also owns the narrow replacement transaction so verification is
/// always completed before the installed bundle is moved.
struct UpdateInstallPlanner {
    enum ManualReason: Equatable, Sendable {
        case mountedVolume
        case translocated
        case readOnlyVolume
        case notWritable
    }

    enum Outcome: Equatable, Sendable {
        case automatic(destination: URL, stagingParent: URL)
        case manualDMG(URL, ManualReason)
    }

    static func plan(
        runningBundleURL: URL,
        manualDMGURL: URL,
        preflight: UpdateInstallPreflight = .live
    ) -> Outcome {
        let destination = runningBundleURL.standardizedFileURL
        let components = destination.pathComponents

        if components.contains("AppTranslocation") {
            return .manualDMG(manualDMGURL, .translocated)
        }
        if components.count > 1, components[1] == "Volumes" {
            return .manualDMG(manualDMGURL, .mountedVolume)
        }

        let parent = destination.deletingLastPathComponent()
        if preflight.isReadOnlyVolume(parent) {
            return .manualDMG(manualDMGURL, .readOnlyVolume)
        }
        guard preflight.isWritable(parent), preflight.isWritable(destination) else {
            return .manualDMG(manualDMGURL, .notWritable)
        }
        return .automatic(destination: destination, stagingParent: parent)
    }

    static func makeStagingDirectory(
        in stagingParent: URL,
        fileManager: FileManager = .default
    ) throws -> URL {
        let directory = stagingParent.appendingPathComponent(
            "\(stagingPrefix)\(UUID().uuidString)",
            isDirectory: true
        )
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    static let stagingPrefix = ".NotchFlow-update-"
    static let backupPrefix = ".NotchFlow-previous-"
    static let installedName = "NotchFlow.app"

    /// Puts the verified `candidate` at `destination`.
    ///
    /// Where the volume supports it (APFS), the two are exchanged in one atomic
    /// `renamex_np(RENAME_SWAP)`: there is no moment without an app at
    /// `destination`, so a crash or power loss mid-update leaves the old app or
    /// the new one, never neither. The previous app ends up at `candidate`'s
    /// path in the staging folder and is removed with it (or by the next
    /// launch's `sweepLeftovers`).
    ///
    /// A volume without an atomic exchange falls back to backup-then-move with
    /// rollback. A crash between those two moves leaves only the hidden backup;
    /// `sweepLeftovers` puts it back if that backup is ever launched.
    static func replaceInstalledBundle(
        with candidate: URL,
        at destination: URL,
        fileManager: FileManager = .default,
        exchange: (URL, URL) -> Bool = atomicallyExchange,
        verifier: (URL) throws -> Void
    ) throws {
        // This call must remain the first operation that can fail based on the
        // candidate. In particular, do not move/remove the destination first.
        try verifier(candidate)

        guard fileManager.fileExists(atPath: destination.path) else {
            throw UpdateInstallError.destinationMissing
        }
        guard try volumeIdentifier(for: candidate) == volumeIdentifier(for: destination.deletingLastPathComponent()) else {
            throw UpdateInstallError.crossVolumeCandidate
        }

        if exchange(candidate, destination) {
            // `candidate` now holds the previous app.
            try? fileManager.removeItem(at: candidate)
            return
        }

        let backup = destination.deletingLastPathComponent().appendingPathComponent(
            "\(backupPrefix)\(UUID().uuidString).app",
            isDirectory: true
        )
        try fileManager.moveItem(at: destination, to: backup)
        do {
            try fileManager.moveItem(at: candidate, to: destination)
        } catch let replacement {
            do {
                if fileManager.fileExists(atPath: destination.path) {
                    try fileManager.removeItem(at: destination)
                }
                try fileManager.moveItem(at: backup, to: destination)
            } catch let rollback {
                throw UpdateInstallError.rollbackFailed(replacement: replacement, rollback: rollback)
            }
            throw UpdateInstallError.replacementFailed(replacement)
        }
        try? fileManager.removeItem(at: backup)
    }

    /// Swaps two paths on the same volume in one step. False when the file
    /// system cannot (HFS+ and some network volumes return `ENOTSUP`) or the
    /// call fails for any other reason; nothing has moved in that case.
    static func atomicallyExchange(_ first: URL, _ second: URL) -> Bool {
        first.withUnsafeFileSystemRepresentation { firstPath in
            second.withUnsafeFileSystemRepresentation { secondPath in
                guard let firstPath, let secondPath else { return false }
                return renamex_np(firstPath, secondPath, UInt32(RENAME_SWAP)) == 0
            }
        }
    }

    /// What one launch-time sweep did.
    struct SweepResult: Equatable {
        var removed: [URL] = []
        var restored: URL?
    }

    /// Cleans up after interrupted updates, once per launch, in the folder that
    /// holds the running app: staging folders (`.NotchFlow-update-...`) and
    /// backups (`.NotchFlow-previous-....app`) left by a crash, a power loss or a
    /// failed removal.
    ///
    /// - Only entries older than `minimumAge` are removed, so an update that
    ///   another account is running in the same Applications folder right now
    ///   keeps its files. A backup is removed only while `NotchFlow.app` exists
    ///   beside it.
    /// - When the running app *is* a backup (launched by bundle identifier after
    ///   a crash between the fallback path's two moves) and nothing occupies
    ///   `NotchFlow.app`, it moves itself back there instead.
    @discardableResult
    static func sweepLeftovers(
        besideRunningBundle runningBundleURL: URL,
        fileManager: FileManager = .default,
        now: Date = Date(),
        minimumAge: TimeInterval = 60 * 60
    ) -> SweepResult {
        var result = SweepResult()
        let running = runningBundleURL.standardizedFileURL
        let parent = running.deletingLastPathComponent()
        let installed = parent.appendingPathComponent(installedName, isDirectory: true)

        if running.lastPathComponent.hasPrefix(backupPrefix),
           !fileManager.fileExists(atPath: installed.path),
           (try? fileManager.moveItem(at: running, to: installed)) != nil {
            result.restored = installed
        }

        guard let entries = try? fileManager.contentsOfDirectory(
            at: parent,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: []
        ) else { return result }

        // A backup keeps its old modification date when it is renamed, so age
        // alone cannot tell a stale one from one that is mid-update. Only a
        // backup with an installed app beside it is redundant; without one it
        // may be the only copy left, and it stays.
        let hasInstalledApp = fileManager.fileExists(atPath: installed.path)
        for entry in entries {
            let name = entry.lastPathComponent
            let isStaging = name.hasPrefix(stagingPrefix)
            let isBackup = name.hasPrefix(backupPrefix) && name.hasSuffix(".app") && hasInstalledApp
            guard isStaging || isBackup,
                  entry.standardizedFileURL != running,
                  let modified = try? entry.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate,
                  now.timeIntervalSince(modified) >= minimumAge,
                  (try? fileManager.removeItem(at: entry)) != nil
            else { continue }
            result.removed.append(entry)
        }
        return result
    }

    private static func volumeIdentifier(for url: URL) throws -> AnyHashable {
        let values = try url.resourceValues(forKeys: [.volumeIdentifierKey])
        guard let identifier = values.volumeIdentifier as? AnyHashable else {
            throw UpdateInstallError.crossVolumeCandidate
        }
        return identifier
    }
}
