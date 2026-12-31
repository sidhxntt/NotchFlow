import Foundation

/// Where a finished conversion lands, and what may be replaced to put it there.
///
/// An engine always writes a hidden file in the output folder. Only a complete
/// result is renamed into place, so a failed or cancelled run never touches an
/// earlier good output, and a half-written file is never seen under a real
/// name.
///
/// A file already sitting at the wanted name is replaced only if it is this
/// same conversion's own earlier result, unchanged since. That is recorded in
/// an extended attribute on each output. Anything else (another source with the
/// same name, a file the user put there, a result they edited) is left alone
/// and the new file takes the next free name.
enum ConversionOutput {
    static let attributeName = "app.notchflow.conversion"

    struct Origin: Codable, Equatable {
        let source: String
        let action: String
        let size: Int64
        let modified: Int
    }

    // MARK: Hidden working file

    private static let workingMark = ".notchflow-partial."

    static func workingFile(for expected: URL) -> URL {
        let token = UUID().uuidString.prefix(8)
        return expected.deletingLastPathComponent()
            .appendingPathComponent(".\(token)\(workingMark)\(expected.pathExtension)")
    }

    /// Clears working files a crash left in a folder, where nobody would ever
    /// see them. Only old ones, in case another copy of NotchFlow is at work.
    static func removeAbandonedFiles(in folder: URL, now: Date = Date()) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        where name.hasPrefix(".") && name.contains(workingMark) {
            let url = folder.appendingPathComponent(name)
            guard let state = fileState(url), now.timeIntervalSince1970 - Double(state.modified) > 6 * 3600 else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: Placement

    /// The names a result may take, in order: the expected one, then the
    /// source's extension as a suffix (`a.md` and `a.docx` both becoming
    /// `a.pdf`), then a counter.
    static func candidates(for expected: URL, input: URL) -> [URL] {
        let folder = expected.deletingLastPathComponent()
        let stem = expected.deletingPathExtension().lastPathComponent
        let suffix = input.pathExtension.lowercased()
        var names = [stem]
        if !suffix.isEmpty { names.append("\(stem)-\(suffix)") }
        names += (1...999).map { "\(stem)-\($0)" }
        return names.map { folder.appendingPathComponent($0).appendingPathExtension(expected.pathExtension) }
    }

    /// Renames a complete working file into place and returns where it went.
    static func place(_ working: URL, expected: URL, input: URL, actionID: String) throws -> URL {
        stamp(working, input: input, actionID: actionID)
        for candidate in candidates(for: expected, input: input) {
            if try moveExclusively(working, to: candidate) { return candidate }
            guard isOwnEarlierResult(candidate, input: input, actionID: actionID) else { continue }
            guard rename(working.path, candidate.path) == 0 else { throw posixError() }
            return candidate
        }
        throw ConversionError.failed("Too many files with this name in the output folder")
    }

    /// Whether `url` was written by this conversion of this file and has not
    /// been changed by anyone since.
    static func isOwnEarlierResult(_ url: URL, input: URL, actionID: String) -> Bool {
        var data = Data(count: 4096)
        let length = data.withUnsafeMutableBytes {
            getxattr(url.path, attributeName, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }
        guard length > 0, let state = fileState(url),
              let origin = try? JSONDecoder().decode(Origin.self, from: data.prefix(length)) else { return false }
        return origin == Origin(source: input.standardizedFileURL.path, action: actionID,
                                size: state.size, modified: state.modified)
    }

    private static func stamp(_ url: URL, input: URL, actionID: String) {
        guard let state = fileState(url),
              let data = try? JSONEncoder().encode(Origin(source: input.standardizedFileURL.path, action: actionID,
                                                          size: state.size, modified: state.modified)) else { return }
        // A volume without extended attributes just loses the "replace my own
        // earlier result" nicety; the next run then takes a new name.
        _ = data.withUnsafeBytes { setxattr(url.path, attributeName, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
    }

    private static func fileState(_ url: URL) -> (size: Int64, modified: Int)? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return (Int64(info.st_size), info.st_mtimespec.tv_sec)
    }

    /// Moves without replacing anything. False when the name is taken.
    private static func moveExclusively(_ source: URL, to destination: URL) throws -> Bool {
        if renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return true }
        switch errno {
        case EEXIST: return false
        case ENOTSUP, EINVAL:
            // Volumes without an exclusive rename (some network shares). The
            // lock keeps two conversions from claiming one name at once.
            return try fallbackLock.withLock {
                var info = stat()
                if lstat(destination.path, &info) == 0 { return false }
                guard rename(source.path, destination.path) == 0 else { throw posixError() }
                return true
            }
        default: throw posixError()
        }
    }

    private static let fallbackLock = NSLock()

    static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}

/// The output folders conversions are writing into right now.
///
/// A folder a run created is removed again if the run leaves nothing in it.
/// Several rows can share one folder, so that waits for the last of them.
final class ConversionFolders: @unchecked Sendable {
    static let shared = ConversionFolders()

    private let lock = NSLock()
    private var users: [String: (count: Int, created: Bool)] = [:]

    func enter(_ folder: URL) throws {
        try lock.withLock {
            var entry = users[folder.path] ?? (0, false)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory) {
                guard isDirectory.boolValue else {
                    throw ConversionError.failed("A file named “\(folder.lastPathComponent)” is in the way of the output folder")
                }
                if entry.count == 0 { ConversionOutput.removeAbandonedFiles(in: folder) }
            } else {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                entry.created = true
            }
            entry.count += 1
            users[folder.path] = entry
        }
    }

    func leave(_ folder: URL) {
        lock.withLock {
            guard var entry = users[folder.path] else { return }
            entry.count -= 1
            guard entry.count <= 0 else { users[folder.path] = entry; return }
            users[folder.path] = nil
            // `rmdir` refuses a folder with anything in it, which is the check.
            if entry.created { rmdir(folder.path) }
        }
    }

    /// The app is quitting: every job has been told to stop and its working
    /// file deleted, so drop the empty folders without waiting for the queue.
    func removeEmptyFolders() {
        lock.withLock {
            for (path, entry) in users where entry.created { rmdir(path) }
        }
    }
}
