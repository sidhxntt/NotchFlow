import CoreServices
import Foundation

/// Makes schema drift visible without treating a machine with no CLI history as
/// an error. Parsers deliberately skip unknown JSONL safely; this is the point
/// where that safe skip becomes actionable rather than silently empty UI.
public enum AgentTranscriptDiscovery {
    public static func message(transcriptsFound: Int, recognizedSessions: Int) -> String? {
        guard transcriptsFound > 0, recognizedSessions == 0 else { return nil }
        return "Found \(transcriptsFound) agent transcript\(transcriptsFound == 1 ? "" : "s"), but could not recognise their session data. Update your agent CLI or check diagnostics."
    }
}

/// Finds the CLI transcripts worth reading, by when they were last **written**.
///
/// ## Why this is not a directory-name calculation
///
/// Codex stores rollouts under `~/.codex/sessions/YYYY/MM/DD/`, sharded by the
/// day the session was *created*. The scanner used to exploit that: it derived a
/// span of day-folders from its freshness window and opened only those, which is
/// cheap and looks obviously correct.
///
/// It is not correct, because the two dates are unrelated. A session created on
/// the 12th and still running on the 31st lives in the folder for the 12th while
/// its file is being written to right now. A one-day freshness window opens
/// today and yesterday, so that session was invisible — not late, not stale,
/// *never seen* — no matter how active it was. Observed exactly that: a live
/// Codex session in `…/Products/rudder`, rollout mtime current to the second,
/// filed under `2026/08/12` and absent from the roster for nineteen days.
///
/// The freshness question is "when was this last written", so the answer has to
/// come from the file's modification date. Walking the tree and asking each file
/// is the only way to get that, and it is what the Claude side already does.
public enum AgentTranscriptFiles {
    public struct Entry: Equatable, Sendable {
        public let url: URL
        /// The filesystem's stable version marker. It is intentionally kept
        /// separate from `modifiedAt`: the latter may be clamped to `now` for
        /// freshness, and is therefore not safe to use as a parse-cache key.
        public let fileModifiedAt: Date
        public let modifiedAt: Date

        public init(url: URL, modifiedAt: Date, fileModifiedAt: Date? = nil) {
            self.url = url
            self.fileModifiedAt = fileModifiedAt ?? modifiedAt
            self.modifiedAt = modifiedAt
        }
    }

    private struct CacheKey: Equatable {
        let modifiedAt: Date
        let size: Int
    }

    private final class TimestampCache: @unchecked Sendable {
        private var values: [String: (key: CacheKey, timestamp: Date?)] = [:]
        private let lock = NSLock()

        func timestamp(for url: URL, key: CacheKey, loader: () -> Date?) -> Date? {
            lock.lock()
            if let cached = values[url.path], cached.key == key {
                lock.unlock()
                return cached.timestamp
            }
            lock.unlock()

            let timestamp = loader()
            lock.lock()
            values[url.path] = (key, timestamp)
            lock.unlock()
            return timestamp
        }
    }

    private static let timestamps = TimestampCache()
    /// The newest record is nearly always in the last few kilobytes; the longer
    /// tail is for a transcript that ends in one very long record.
    private static let timestampTails = [8 * 1024, 64 * 1024]

    /// Every `.jsonl` under `root`, at any depth, with an effective activity
    /// timestamp at or after `since`. The effective timestamp is the newest
    /// parseable record timestamp where one exists, otherwise the filesystem
    /// mtime. This matters for synced histories: mtime belongs to the source
    /// filesystem, whereas the JSONL record is evidence of when the agent last
    /// wrote. Future values are clamped so clock skew cannot keep a dead session
    /// fresh forever.
    ///
    /// - Parameter matching: an extra filter on the URL, for callers that want
    ///   only a filename prefix or want to exclude a subtree.
    public static func recent(in root: URL, since: Date, now: Date = Date(),
                              matching predicate: (URL) -> Bool = { _ in true }) -> [Entry] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        else { return [] }

        var results: [Entry] = []
        for case let url as URL in walker {
            guard url.pathExtension == "jsonl", predicate(url),
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  let fileModifiedAt = values.contentModificationDate
            else { continue }
            let size = values.fileSize ?? 0
            let timestamp = timestamps.timestamp(for: url, key: .init(modifiedAt: fileModifiedAt, size: size)) {
                newestTimestamp(in: url)
            }
            let modifiedAt = effectiveTimestamp(fileModifiedAt: fileModifiedAt, recordTimestamp: timestamp, now: now)
            guard modifiedAt >= since else { continue }
            results.append(Entry(url: url, modifiedAt: modifiedAt, fileModifiedAt: fileModifiedAt))
        }
        return results.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    /// Reads up to `limit` bytes of a transcript: its start, or with `tail` its
    /// end (the whole file when it is smaller than that).
    ///
    /// The scanner's own copy of this seeked to the end to learn the size and
    /// only moved back when the file was larger than `limit`. A smaller file was
    /// then read from its end and came back empty, so every short session read
    /// as no completion and no context: a finished two-second Codex run showed
    /// "Working, 0 / 200k" and turned "Closed" at the stall time.
    public static func read(_ url: URL, limit: Int, tail: Bool) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        if tail, let size = try? handle.seekToEnd() {
            try? handle.seek(toOffset: size > UInt64(limit) ? size - UInt64(limit) : 0)
        }
        return try? handle.read(upToCount: limit) ?? Data()
    }

    fileprivate static func effectiveTimestamp(fileModifiedAt: Date, recordTimestamp: Date?, now: Date) -> Date {
        let mtime = min(fileModifiedAt, now)
        guard let recordTimestamp else { return mtime }
        return min(max(mtime, recordTimestamp), now)
    }

    fileprivate static func newestTimestamp(in url: URL) -> Date? {
        for limit in timestampTails {
            guard let data = read(url, limit: limit, tail: true) else { return nil }
            if let timestamp = newestTimestamp(in: data) { return timestamp }
            if data.count < limit { return nil }
        }
        return nil
    }

    private static func newestTimestamp(in data: Data) -> Date? {
        String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .reversed()
            .lazy
            .compactMap { line in
                guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return nil }
                return parseTimestamp(object["timestamp"]) ?? parseTimestamp((object["payload"] as? [String: Any])?["timestamp"])
            }
            .first
    }

    private static func parseTimestamp(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}

/// The transcripts under one folder, kept current from file-system events.
///
/// The roster looks every two seconds. Walking the tree each time meant asking
/// the disk about every transcript the CLIs ever wrote (4,900 on one machine,
/// most of them months old) to learn that a handful had changed, which alone
/// kept a core 15% busy around the clock. This walks once and afterwards only
/// looks at files macOS reports as changed.
public final class AgentTranscriptIndex: @unchecked Sendable {
    private struct File {
        let fileModifiedAt: Date
        let size: Int
        let recordTimestamp: Date?
    }

    /// A full walk still runs this often, in case an event was ever missed.
    private static let fullWalkInterval: TimeInterval = 15 * 60

    private let root: URL
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.notchflow.transcript-index", qos: .utility)
    private var files: [String: File] = [:]
    private var changed = Set<String>()
    private var needsWalk = true
    private var walkedAt = Date.distantPast
    private var stream: FSEventStreamRef?

    public init(root: URL) {
        // Events name real paths, so the index is kept in those too.
        self.root = root.resolvingSymlinksInPath()
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    /// The same answer as `AgentTranscriptFiles.recent`, newest first.
    public func recent(since: Date, now: Date = Date()) -> [AgentTranscriptFiles.Entry] {
        lock.lock(); defer { lock.unlock() }
        update(now: now)
        return files.compactMap { path, file -> AgentTranscriptFiles.Entry? in
            let modifiedAt = AgentTranscriptFiles.effectiveTimestamp(
                fileModifiedAt: file.fileModifiedAt, recordTimestamp: file.recordTimestamp, now: now)
            guard modifiedAt >= since else { return nil }
            return .init(url: URL(fileURLWithPath: path, isDirectory: false),
                         modifiedAt: modifiedAt, fileModifiedAt: file.fileModifiedAt)
        }.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    /// Called with `lock` held.
    private func update(now: Date) {
        // Watching starts before the walk, so a write during it is not missed.
        if stream == nil { startWatching() }
        if stream == nil || needsWalk || abs(now.timeIntervalSince(walkedAt)) > Self.fullWalkInterval {
            walk()
            walkedAt = now
            needsWalk = false
            changed.removeAll()
            return
        }
        for path in changed { files[path] = read(path, known: files[path]) }
        changed.removeAll()
    }

    private func walk() {
        var found: [String: File] = [:]
        let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles])
        while let url = autoreleasepool(invoking: { walker?.nextObject() as? URL }) {
            guard url.pathExtension == "jsonl" else { continue }
            autoreleasepool { found[url.path] = read(url.path, known: files[url.path]) }
        }
        files = found
    }

    private func read(_ path: String, known: File?) -> File? {
        let url = URL(fileURLWithPath: path, isDirectory: false)
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true, let modifiedAt = values.contentModificationDate else { return nil }
        let size = values.fileSize ?? 0
        if let known, known.fileModifiedAt == modifiedAt, known.size == size { return known }
        return File(fileModifiedAt: modifiedAt, size: size,
                    recordTimestamp: AgentTranscriptFiles.newestTimestamp(in: url))
    }

    private func startWatching() {
        // Watching a folder that does not exist yet would miss its creation;
        // until the CLI makes it, each scan's walk finds nothing at no cost.
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        var context = FSEventStreamContext()
        context.info = Unmanaged.passUnretained(self).toOpaque()
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info, let paths = unsafeBitCast(paths, to: NSArray.self) as? [String] else { return }
            Unmanaged<AgentTranscriptIndex>.fromOpaque(info).takeUnretainedValue()
                .note(paths, flags: Array(UnsafeBufferPointer(start: flags, count: count)))
        }
        guard let created = FSEventStreamCreate(
            nil, callback, &context, [root.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagWatchRoot)) else { return }
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            return
        }
        stream = created
        needsWalk = true
    }

    private func note(_ paths: [String], flags: [FSEventStreamEventFlags]) {
        let lost = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged)
        let movedFolder = FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed)
        let isFolder = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)
        lock.lock(); defer { lock.unlock() }
        for (path, flag) in zip(paths, flags) {
            // A folder moved in or out brings files no event names.
            if flag & lost != 0 || (flag & isFolder != 0 && flag & movedFolder != 0) {
                needsWalk = true
            } else if path.hasSuffix(".jsonl"), !path.dropFirst(root.path.count).contains("/.") {
                changed.insert(path)
            }
        }
    }
}
