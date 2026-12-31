import Foundation

// The pure bookkeeping behind Settings → Stats' Tokens figure: when a usage
// event is still countable, how a counted event is remembered once it has left
// the short event window, how a Claude stream's per-block snapshots collapse to
// one reading per message, and how the figure is spelled compactly. The meter
// itself (`TokenMeter`, app target) is the only writer; these types keep the
// rules it follows testable.

/// The two windows the meter and the transcript importers must agree on.
public enum TokenUsageHorizon {
    /// How far back the transcript importers offer events, and how far back
    /// the meter accepts an identified event. One constant, so neither side
    /// can drift onto a cutoff the other does not use.
    public static let countableWindow: TimeInterval = 8 * 24 * 60 * 60

    /// How long a counted identifier is remembered after its event's date.
    /// Longer than `countableWindow` on purpose: an identifier must outlive
    /// the last moment its event could be offered again, or a re-offer after
    /// pruning would add the same tokens a second time.
    public static let identifierRetention: TimeInterval = 10 * 24 * 60 * 60

    /// The oldest event date that may still be counted at `now`.
    public static func oldestCountable(now: Date) -> Date {
        now.addingTimeInterval(-countableWindow)
    }

    /// Whether an identified event dated `eventDate` can be counted at `now`
    /// with a guarantee that it is counted once. An event older than the
    /// window could be offered again after its identifier is forgotten.
    public static func acceptsIdentified(eventDate: Date, now: Date) -> Bool {
        eventDate >= oldestCountable(now: now)
    }
}

/// Every identifier the meter has already counted, with its event's date.
///
/// Kept apart from the event list on purpose: the events are cut to eight
/// days and a fixed count, and an importer that re-offers an event whose
/// record was cut would otherwise count it again — the lifetime total crept
/// up every five minutes after the first prune.
public struct CountedUsageIdentifiers: Equatable, Sendable {
    /// More than a heavy week of Claude messages (subagents included) and Codex
    /// counter updates together. Only the oldest are dropped past it.
    public static let capacity = 120_000

    private struct Record: Codable {
        let i: String
        let d: Double
    }

    public private(set) var dates: [String: Date] = [:]

    public init() {}

    /// Decodes journal records written by `record(identifier:date:)`. A
    /// record that does not decode is skipped, never fatal.
    public init(records: [Data]) {
        let decoder = JSONDecoder()
        for data in records {
            guard let record = try? decoder.decode(Record.self, from: data) else { continue }
            let date = Date(timeIntervalSince1970: record.d)
            dates[record.i] = max(dates[record.i] ?? date, date)
        }
    }

    public var count: Int { dates.count }

    public func contains(_ identifier: String) -> Bool { dates[identifier] != nil }

    /// Remembers `identifier`. Returns false when it was already counted.
    @discardableResult
    public mutating func insert(_ identifier: String, eventDate: Date) -> Bool {
        guard dates[identifier] == nil else { return false }
        dates[identifier] = eventDate
        return true
    }

    /// Forgets identifiers whose event is past the retention window, then
    /// the oldest beyond `capacity`. Returns whether anything was dropped.
    @discardableResult
    public mutating func prune(now: Date, capacity: Int = CountedUsageIdentifiers.capacity) -> Bool {
        let before = dates.count
        let oldest = now.addingTimeInterval(-TokenUsageHorizon.identifierRetention)
        dates = dates.filter { $0.value >= oldest }
        if dates.count > capacity {
            let keep = dates.sorted { $0.value > $1.value }.prefix(capacity)
            dates = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        return dates.count != before
    }

    /// The newest event date among identifiers that start with `prefix` —
    /// what a transcript importer has already counted from one session.
    public func newestDate(withPrefix prefix: String) -> Date? {
        dates.lazy.filter { $0.key.hasPrefix(prefix) }.map(\.value).max()
    }

    /// One journal line for `identifier`.
    public static func record(identifier: String, date: Date) -> Data? {
        try? JSONEncoder().encode(Record(i: identifier, d: date.timeIntervalSince1970))
    }

    /// Every remembered identifier as journal lines, for a compaction.
    public func records() -> [Data] {
        dates.compactMap { Self.record(identifier: $0.key, date: $0.value) }
    }
}

/// The Codex threads NotchFlow itself started with `codex exec`.
///
/// Codex marks every `exec` run as `source: "exec"`, which the activity
/// roster rightly treats as background work. NotchFlow's own agent runs are
/// `exec` runs too, but they are the user's work and their tokens belong in
/// Stats. The registry is how the usage importer tells the two apart without
/// changing what the roster shows.
public struct LaunchedSessionRegistry: Equatable, Sendable, Codable {
    /// A thread re-registers every time a follow-up resumes it, so this only
    /// has to outlive the importer's window by a margin.
    public static let retention: TimeInterval = 30 * 24 * 60 * 60

    public private(set) var lastSeen: [String: Date] = [:]

    public init() {}

    public mutating func register(_ id: String, at date: Date) {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastSeen[trimmed] = date
    }

    public func contains(_ id: String?) -> Bool {
        guard let id else { return false }
        return lastSeen[id] != nil
    }

    public mutating func prune(now: Date) {
        let oldest = now.addingTimeInterval(-Self.retention)
        lastSeen = lastSeen.filter { $0.value >= oldest }
    }
}

/// Collapses a Claude Code stream's usage to one reading per API message.
///
/// Claude Code emits one `assistant` event per content block, and every one
/// of them repeats the message's `usage`; summing them counted a message with
/// a thought, a paragraph and a tool call three times. The output count also
/// grows across those snapshots (and `message_delta` closes it), so a
/// message's reading is settled only when the next message starts or the
/// stream ends, with the largest value seen for each side.
public struct ClaudeStreamUsageTally: Sendable {
    public struct Reading: Equatable, Sendable {
        public let messageID: String
        public let input: Int
        public let output: Int

        public init(messageID: String, input: Int, output: Int) {
            self.messageID = messageID
            self.input = input
            self.output = output
        }
    }

    private var current: (id: String, input: Int, output: Int)?
    private var settled = Set<String>()

    public init() {}

    /// A whole-message snapshot: an `assistant` event's `message`, or a
    /// `message_start`'s. Returns the previous message's reading when this one
    /// is a different message.
    public mutating func observe(messageID: String, usage: [String: Any]) -> Reading? {
        guard !settled.contains(messageID) else { return nil }
        let input = Self.input(usage)
        let output = Self.number(usage["output_tokens"])
        if var current, current.id == messageID {
            current.input = max(current.input, input)
            current.output = max(current.output, output)
            self.current = current
            return nil
        }
        let finished = flush()
        current = (messageID, input, output)
        return finished
    }

    /// A `message_delta`: the closing counts of the message `message_start`
    /// opened (`messageID`), which the delta itself does not name. Ignored
    /// unless that message is the open one, so a delta can never be credited
    /// to a different message.
    public mutating func observeDelta(messageID: String?, usage: [String: Any]) {
        guard var current, let messageID, current.id == messageID else { return }
        current.output = max(current.output, Self.number(usage["output_tokens"]))
        let input = Self.input(usage)
        if input > 0 { current.input = max(current.input, input) }
        self.current = current
    }

    /// Settles the open message, if any.
    public mutating func flush() -> Reading? {
        guard let open = current else { return nil }
        current = nil
        settled.insert(open.id)
        guard open.input + open.output > 0 else { return nil }
        return Reading(messageID: open.id, input: open.input, output: open.output)
    }

    /// Anthropic bills cache reads and writes in addition to `input_tokens`.
    public static func input(_ usage: [String: Any]) -> Int {
        number(usage["input_tokens"]) + number(usage["cache_read_input_tokens"])
            + number(usage["cache_creation_input_tokens"])
    }

    private static func number(_ value: Any?) -> Int {
        if let value = value as? Int { return max(0, value) }
        return max(0, (value as? NSNumber)?.intValue ?? 0)
    }
}

/// Reads the usage in a Claude transcript of any size, a piece at a time, and
/// picks up where the last read stopped.
///
/// Only the last 4 MB used to be read. A busy session writes more than that
/// between two reads, and a transcript of 100 MB is ordinary, so everything
/// before the tail was never counted.
public enum ClaudeUsageReader {
    /// A transcript untouched for this long has no message still being written.
    public static let settledAfter: TimeInterval = 10 * 60

    /// Hands the usage recorded from byte `offset` on to `consume`, in batches,
    /// and returns the offset to continue from next time.
    ///
    /// A message is written as several lines whose output count grows, and the
    /// meter counts an identifier once. So the newest message is held back, and
    /// read again next time, until another follows it or the file is `settled`.
    /// Returns nil when the file cannot be read.
    public static func read(_ url: URL, from offset: UInt64, settled: Bool, identifierPrefix: String,
                            chunkSize: Int = 4 * 1024 * 1024,
                            consume: ([CodexTranscriptUsageEvent]) -> Void) -> UInt64? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        // Shorter than where the last read stopped: a different file now.
        let start = offset <= size ? offset : 0
        guard (try? handle.seek(toOffset: start)) != nil else { return nil }

        var pending = Data()
        /// Where `pending` begins in the file.
        var position = start
        var open: (id: String, offset: UInt64, lines: Data)?
        var batch: [CodexTranscriptUsageEvent] = []

        func close() {
            guard let message = open else { return }
            batch += ClaudeTranscriptUsage.events(in: message.lines, identifierPrefix: identifierPrefix)
            open = nil
        }
        func take(_ line: UnsafeRawBufferPointer, at lineOffset: UInt64) {
            guard let id = messageID(line) else { return }
            if open?.id != id {
                close()
                open = (id, lineOffset, Data())
            }
            open?.lines.append(contentsOf: line)
            open?.lines.append(0x0A)
        }

        while true {
            let more = autoreleasepool { () -> Bool in
                guard let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty else { return false }
                // Only the new bytes can hold a newline: `pending` is one
                // unfinished line.
                var searchFrom = pending.count
                pending.append(chunk)
                var lineStart = 0
                pending.withUnsafeBytes { bytes in
                    guard let base = bytes.baseAddress else { return }
                    while searchFrom < bytes.count,
                          let found = memchr(base + searchFrom, 0x0A, bytes.count - searchFrom) {
                        let newline = UnsafeRawPointer(found) - base
                        take(UnsafeRawBufferPointer(rebasing: bytes[lineStart..<newline]),
                             at: position + UInt64(lineStart))
                        lineStart = newline + 1
                        searchFrom = lineStart
                    }
                }
                pending = pending.subdata(in: lineStart..<pending.count)
                position += UInt64(lineStart)
                return true
            }
            if !batch.isEmpty {
                consume(batch)
                batch = []
            }
            if !more { break }
        }

        // A last line with no newline is still being written, unless the file
        // is settled. It is read again either way; a repeat is counted once.
        if settled {
            pending.withUnsafeBytes { if !$0.isEmpty { take($0, at: position) } }
            close()
            if !batch.isEmpty { consume(batch) }
            return position
        }
        return open?.offset ?? position
    }

    private static let usageKey = Array(#""usage""#.utf8)

    /// The message a transcript line reports usage for, or nil for every other
    /// line. The byte search first: most of a transcript is tool output.
    private static func messageID(_ line: UnsafeRawBufferPointer) -> String? {
        guard let base = line.baseAddress, memmem(base, line.count, usageKey, usageKey.count) != nil,
              let item = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
              item["type"] as? String == "assistant",
              let message = item["message"] as? [String: Any],
              message["usage"] is [String: Any] else { return nil }
        return (message["id"] as? String) ?? (item["uuid"] as? String)
    }
}

/// The token tile's K/M/B spelling.
public enum CompactCount {
    /// Three significant digits with a K/M/B/T suffix, or nil below 10,000,
    /// where the caller prints grouped digits instead. The value is rounded
    /// before the suffix is chosen, so 999,950 reads "1.00M", never "1000K".
    public static func string(_ value: Int, decimalSeparator: String = ".") -> String? {
        let magnitude = value.magnitude
        guard magnitude >= 10_000 else { return nil }
        let tiers: [(scale: Double, suffix: String)] = [(1e3, "K"), (1e6, "M"), (1e9, "B"), (1e12, "T")]
        var tier = magnitude >= 1_000_000_000_000 ? 3
            : magnitude >= 1_000_000_000 ? 2
            : magnitude >= 1_000_000 ? 1 : 0
        var rounded = 0.0
        while true {
            let scaled = Double(magnitude) / tiers[tier].scale
            rounded = round(scaled, digits: decimals(for: scaled))
            if rounded >= 1000, tier + 1 < tiers.count {
                tier += 1
                continue
            }
            break
        }
        // Rounding can carry into the next decade (9.995 → 10.0); the digits
        // shown follow the rounded value, so it stays three significant ones.
        let text = String(format: "%.\(decimals(for: rounded))f", rounded)
            .replacingOccurrences(of: ".", with: decimalSeparator)
        return (value < 0 ? "-" : "") + text + tiers[tier].suffix
    }

    private static func decimals(for value: Double) -> Int {
        value < 10 ? 2 : (value < 100 ? 1 : 0)
    }

    private static func round(_ value: Double, digits: Int) -> Double {
        let factor = pow(10, Double(digits))
        return (value * factor).rounded() / factor
    }
}

/// When each counted message of an archived thread happened.
public enum ThreadMessageTimeline {
    public struct Turn: Equatable, Sendable {
        public let createdAt: Date?
        public let isError: Bool

        public init(createdAt: Date?, isError: Bool) {
            self.createdAt = createdAt
            self.isError = isError
        }
    }

    /// One date per message Stats counts. A turn carries its own time when
    /// it has one; older saved turns fall back to the row's time. A failure
    /// line written in place of an answer is not a message anyone exchanged,
    /// so it is not counted. A legacy row without turns is its `q`/`a` pair —
    /// or just the question, when that pair is a failure.
    public static func messageDates(turns: [Turn]?, rowDate: Date, failed: Bool) -> [Date] {
        guard let turns else { return failed ? [rowDate] : [rowDate, rowDate] }
        return turns.filter { !$0.isError }.map { $0.createdAt ?? rowDate }
    }
}
