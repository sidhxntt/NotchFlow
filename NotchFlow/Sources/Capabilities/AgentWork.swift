import CryptoKit
import Foundation

// What Settings → Stats says about the agents' own work: how long they worked,
// on which project, with which model, for how many tokens and lines.
//
// All of it is read from the session logs Claude Code and Codex already write.
// Those logs do not last (Claude Code deletes its own after about a month), so
// the readings are kept in one small file of NotchFlow's and add up from there.
//
// The pipeline, each step pure and tested on its own:
//   transcript bytes → `AgentWorkEvent`s   (`ClaudeTranscriptReader`, `CodexTranscriptReader`)
//   events → stretches of work             (`AgentWorkLane`)
//   stretches, tokens and edits → figures  (`AgentWorkArchive`)

// MARK: - Events

public struct AgentTokenCounts: Codable, Equatable, Sendable {
    /// Read for the first time, including what was written to the cache.
    public var fresh: Int
    /// Re-read from the cache. Most of any long session, and billed at a
    /// fraction of the price, so it is never folded into `fresh`.
    public var cached: Int
    public var output: Int

    public init(fresh: Int = 0, cached: Int = 0, output: Int = 0) {
        self.fresh = max(0, fresh); self.cached = max(0, cached); self.output = max(0, output)
    }

    public var input: Int { fresh + cached }
    public var total: Int { fresh + cached + output }

    public static func += (lhs: inout Self, rhs: Self) {
        lhs.fresh += rhs.fresh; lhs.cached += rhs.cached; lhs.output += rhs.output
    }
}

/// How long the silence after an event can last and still be work.
public enum AgentWorkWait: String, Codable, Sendable {
    /// Thinking or writing.
    case agent
    /// A tool is running. A build or test run is often silent for longer than
    /// a pause is, and Claude Code stops a command after ten minutes.
    case tool
    /// The agent asked something. It is the person who is silent.
    case user

    public var limit: TimeInterval {
        switch self {
        case .agent: 5 * 60
        case .tool: 10 * 60
        case .user: 0
        }
    }
}

/// One thing a transcript says happened.
public struct AgentWorkEvent: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case activity(AgentWorkWait)
        /// `id` names the provider's message, so it is counted once.
        case usage(id: String, AgentTokenCounts)
        case edit(path: String, added: Int, removed: Int)
    }

    public let date: Date
    /// The model at work, when this line names it.
    public let model: String?
    public let kind: Kind

    public init(date: Date, model: String? = nil, kind: Kind) {
        self.date = date; self.model = model; self.kind = kind
    }
}

// MARK: - Reading transcripts

/// The whole lines of a transcript of any size, a piece at a time.
enum TranscriptLines {
    /// Calls `line` with each complete line from byte `offset` on, and where it
    /// starts, and `pause` after each piece. Returns where the unfinished last
    /// line begins and its bytes, or nil when the file cannot be read.
    static func scan(_ url: URL, from offset: UInt64, chunkSize: Int,
                     line: (UnsafeRawBufferPointer, UInt64) -> Void,
                     pause: () -> Void) -> (end: UInt64, rest: Data)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        // Shorter than where the last read stopped: a different file now.
        var position = offset <= size ? offset : 0
        guard (try? handle.seek(toOffset: position)) != nil else { return nil }
        var pending = Data()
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
                        line(UnsafeRawBufferPointer(rebasing: bytes[lineStart..<newline]),
                             position + UInt64(lineStart))
                        lineStart = newline + 1
                        searchFrom = lineStart
                    }
                }
                pending = pending.subdata(in: lineStart..<pending.count)
                position += UInt64(lineStart)
                return true
            }
            pause()
            if !more { return (position, pending) }
        }
    }

    static func contains(_ line: UnsafeRawBufferPointer, _ key: [UInt8], within limit: Int = .max) -> Bool {
        guard let base = line.baseAddress else { return false }
        return memmem(base, min(line.count, limit), key, key.count) != nil
    }

    static func object(_ line: UnsafeRawBufferPointer) -> [String: Any]? {
        guard let base = line.baseAddress else { return nil }
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: line.count, deallocator: .none)
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func number(_ value: Any?) -> Int {
        max(0, (value as? Int) ?? (value as? NSNumber)?.intValue ?? 0)
    }

    /// Transcript timestamps, `2026-08-30T08:00:00.000Z`. Read by hand: the
    /// system formatter took most of the time of a first pass over the logs.
    static func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        let bytes = Array(text.utf8)
        func digits(_ from: Int, _ count: Int) -> Int? {
            var value = 0
            for byte in bytes[from..<(from + count)] {
                guard (48...57).contains(byte) else { return nil }
                value = value * 10 + Int(byte - 48)
            }
            return value
        }
        guard bytes.count >= 20, bytes.last == UInt8(ascii: "Z"),
              bytes[4] == UInt8(ascii: "-"), bytes[10] == UInt8(ascii: "T"), bytes[13] == UInt8(ascii: ":"),
              let year = digits(0, 4), let month = digits(5, 2), let day = digits(8, 2),
              let hour = digits(11, 2), let minute = digits(14, 2), let second = digits(17, 2),
              (1...12).contains(month), (1...31).contains(day) else {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
        }
        var fraction = 0.0
        if bytes[19] == UInt8(ascii: "."), bytes.count > 21, let part = digits(20, bytes.count - 21) {
            fraction = Double(part) / pow(10, Double(bytes.count - 21))
        }
        // Days since 1970 in the Gregorian calendar, counting years from March.
        let shifted = month <= 2 ? year - 1 : year
        let era = shifted / 400, yearOfEra = shifted - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let days = era * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719_468
        return Date(timeIntervalSince1970: Double(days * 86_400 + hour * 3_600 + minute * 60 + second) + fraction)
    }
}

/// Reads a Claude Code transcript from where the last read stopped.
///
/// The whole of it: only the last 4 MB used to be read, and a transcript of
/// 100 MB is ordinary, so everything before the tail was never counted.
public enum ClaudeTranscriptReader {
    /// A transcript untouched for this long has no message still being written.
    public static let settledAfter: TimeInterval = 10 * 60

    /// Hands what was recorded from byte `offset` on to `consume`, in batches,
    /// and returns the offset to continue from next time.
    ///
    /// A message is written as several lines that all repeat its usage, with an
    /// output count that grows, and it is counted once, at its largest. So the
    /// newest message is held back, with everything after it, and read again
    /// next time, until another follows it or the file is `settled`.
    /// Returns nil when the file cannot be read.
    public static func read(_ url: URL, from offset: UInt64, settled: Bool,
                            chunkSize: Int = 4 * 1024 * 1024,
                            consume: ([AgentWorkEvent]) -> Void) -> UInt64? {
        var batch: [AgentWorkEvent] = []
        var open: OpenMessage?

        func close() {
            guard let message = open else { return }
            if message.usage.total > 0 {
                batch.append(.init(date: message.date, model: message.model,
                                   kind: .usage(id: message.id, message.usage)))
            }
            batch += message.events
            open = nil
        }
        func take(_ line: UnsafeRawBufferPointer, at lineOffset: UInt64) {
            guard TranscriptLines.contains(line, assistantKey) || TranscriptLines.contains(line, userKey),
                  let item = TranscriptLines.object(line),
                  let type = item["type"] as? String, type == "assistant" || type == "user",
                  let date = TranscriptLines.date(item["timestamp"] as? String) else { return }
            let message = item["message"] as? [String: Any]
            // Claude Code writes its own notices as a model of this name.
            let model = (message?["model"] as? String).flatMap { $0 == "<synthetic>" ? nil : $0 }
            if type == "assistant", let usage = message?["usage"] as? [String: Any],
               let id = (message?["id"] as? String) ?? (item["uuid"] as? String) {
                if open?.id != id {
                    close()
                    open = OpenMessage(id: id, offset: lineOffset, date: date, model: model)
                }
                open?.observe(usage)
            }
            var events = [AgentWorkEvent(date: date, model: model, kind: .activity(wait(in: message, type: type)))]
            if type == "user", let edit = edit(item["toolUseResult"]) {
                events.append(.init(date: date, kind: edit))
            }
            if open != nil { open?.events += events } else { batch += events }
        }

        guard let (end, rest) = TranscriptLines.scan(url, from: offset, chunkSize: chunkSize, line: take, pause: {
            if !batch.isEmpty { consume(batch) }
            batch = []
        }) else { return nil }
        // A last line with no newline is still being written; it is read once
        // it is whole.
        _ = rest
        guard settled else { return open?.offset ?? end }
        close()
        if !batch.isEmpty { consume(batch) }
        return end
    }

    private static let assistantKey = Array(#""type":"assistant""#.utf8)
    private static let userKey = Array(#""type":"user""#.utf8)

    private struct OpenMessage {
        let id: String
        let offset: UInt64
        let date: Date
        let model: String?
        var usage = AgentTokenCounts()
        var events: [AgentWorkEvent] = []

        mutating func observe(_ reported: [String: Any]) {
            let number = TranscriptLines.number
            usage.fresh = max(usage.fresh, number(reported["input_tokens"]) + number(reported["cache_creation_input_tokens"]))
            usage.cached = max(usage.cached, number(reported["cache_read_input_tokens"]))
            usage.output = max(usage.output, number(reported["output_tokens"]))
        }
    }

    private static func wait(in message: [String: Any]?, type: String) -> AgentWorkWait {
        guard type == "assistant", let content = message?["content"] as? [[String: Any]],
              let tool = content.last(where: { $0["type"] as? String == "tool_use" })?["name"] as? String
        else { return .agent }
        return tool == "AskUserQuestion" || tool == "ExitPlanMode" ? .user : .tool
    }

    /// What an Edit or Write says it changed.
    private static func edit(_ result: Any?) -> AgentWorkEvent.Kind? {
        guard let result = result as? [String: Any], let path = result["filePath"] as? String,
              let hunks = result["structuredPatch"] as? [[String: Any]] else { return nil }
        var added = 0, removed = 0
        for line in hunks.flatMap({ $0["lines"] as? [String] ?? [] }) {
            if line.hasPrefix("+") { added += 1 } else if line.hasPrefix("-") { removed += 1 }
        }
        // A new file has no patch, only its contents.
        if hunks.isEmpty, result["type"] as? String == "create", let content = result["content"] as? String {
            added = content.split(separator: "\n", omittingEmptySubsequences: false).count
            if content.isEmpty || content.hasSuffix("\n") { added -= 1 }
        }
        return added + removed > 0 ? .edit(path: path, added: added, removed: removed) : nil
    }
}

/// Reads a Codex rollout from where the last read stopped.
public enum CodexTranscriptReader {
    /// What a later read needs from an earlier one. Codex reports running
    /// totals, so each reading is measured from the one before it.
    public struct Context: Codable, Equatable, Sendable {
        var input: Int?
        var cached = 0
        var output = 0
        var model: String?

        public init() {}
    }

    /// `ClaudeTranscriptReader.read`, for Codex. Nothing is held back: every
    /// line stands on its own.
    public static func read(_ url: URL, from offset: UInt64, context: inout Context,
                            chunkSize: Int = 4 * 1024 * 1024,
                            consume: ([AgentWorkEvent]) -> Void) -> UInt64? {
        var batch: [AgentWorkEvent] = []
        var current = context
        let result = TranscriptLines.scan(url, from: offset, chunkSize: chunkSize, line: { line, _ in
            batch += events(in: line, context: &current)
        }, pause: {
            if !batch.isEmpty { consume(batch) }
            batch = []
        })
        guard let result else { return nil }
        context = current
        return result.end
    }

    private static let stampKey = Array(#"{"timestamp":""#.utf8)
    private static let patchKey = Array("*** Begin Patch".utf8)
    /// A record names its type near its start, so the search stops there.
    private static let headLength = 240
    private static func key(_ type: String) -> [UInt8] { Array("\"type\":\"\(type)\"".utf8) }
    private static let tokenCount = key("token_count"), turnContext = key("turn_context")
    private static let functionCall = key("function_call"), customCall = key("custom_tool_call")
    /// Bookkeeping, not work: written when a session is opened or its settings change.
    private static let ignored = ["session_meta", "world_state", "thread_settings_applied", "token_usage_record"].map(key)

    private static func events(in line: UnsafeRawBufferPointer, context: inout Context) -> [AgentWorkEvent] {
        func has(_ key: [UInt8]) -> Bool { TranscriptLines.contains(line, key, within: headLength) }
        guard !ignored.contains(where: has), let date = date(of: line) else { return [] }
        if has(turnContext) {
            let payload = TranscriptLines.object(line)?["payload"] as? [String: Any]
            if let model = payload?["model"] as? String, !model.isEmpty { context.model = model }
            return [.init(date: date, model: context.model, kind: .activity(.agent))]
        }
        if has(tokenCount) {
            return usage(line, at: date, context: &context).map { [$0] } ?? []
        }
        guard has(functionCall) || has(customCall) else {
            return [.init(date: date, model: context.model, kind: .activity(.agent))]
        }
        var events = [AgentWorkEvent(date: date, model: context.model, kind: .activity(.tool))]
        if TranscriptLines.contains(line, patchKey),
           let payload = TranscriptLines.object(line)?["payload"] as? [String: Any],
           let input = (payload["input"] as? String) ?? (payload["arguments"] as? String) {
            events += edits(inToolInput: input).map { .init(date: date, model: context.model, kind: $0) }
        }
        return events
    }

    private static func date(of line: UnsafeRawBufferPointer) -> Date? {
        if line.count > stampKey.count + 24, line.prefix(stampKey.count).elementsEqual(stampKey) {
            let rest = line[stampKey.count..<min(line.count, stampKey.count + 40)]
            if let end = rest.firstIndex(of: UInt8(ascii: "\"")) {
                return TranscriptLines.date(String(decoding: rest[rest.startIndex..<end], as: UTF8.self))
            }
        }
        return TranscriptLines.date(TranscriptLines.object(line)?["timestamp"] as? String)
    }

    private static func usage(_ line: UnsafeRawBufferPointer, at date: Date, context: inout Context) -> AgentWorkEvent? {
        guard let payload = TranscriptLines.object(line)?["payload"] as? [String: Any],
              let info = payload["info"] as? [String: Any],
              let totals = info["total_token_usage"] as? [String: Any] else { return nil }
        let number = TranscriptLines.number
        let input = number(totals["input_tokens"]), cached = number(totals["cached_input_tokens"])
        let output = number(totals["output_tokens"])
        defer { context.input = input; context.cached = cached; context.output = output }
        var before = (input: context.input ?? 0, cached: context.cached, output: context.output)
        if context.input == nil {
            // A session that opens with totals of its own carried them over from
            // another; only its first request's own usage starts from zero.
            let last = info["last_token_usage"] as? [String: Any]
            guard number(last?["input_tokens"]) == input, number(last?["output_tokens"]) == output else { return nil }
        } else if input < before.input || output < before.output {
            // The counters restarted: everything they report is new.
            before = (0, 0, 0)
        }
        // Codex counts cached input inside its input.
        let newCached = max(0, cached - before.cached)
        let counts = AgentTokenCounts(fresh: input - before.input - newCached, cached: newCached,
                                      output: output - before.output)
        guard counts.total > 0 else { return nil }
        // The record's own time and totals, so it is the same event however
        // much of the file a read covered.
        let millis = Int64((date.timeIntervalSince1970 * 1000).rounded())
        return .init(date: date, model: context.model, kind: .usage(id: "\(millis)-\(input)-\(output)", counts))
    }

    /// The files a tool call patches. Codex sends the patch as text, inside a
    /// JSON argument or a line of script, where its newlines may be written as
    /// `\n`.
    static func edits(inToolInput input: String) -> [AgentWorkEvent.Kind] {
        var edits: [AgentWorkEvent.Kind] = []
        for piece in input.components(separatedBy: "*** Begin Patch").dropFirst() {
            var patch = piece.components(separatedBy: "*** End Patch")[0]
            if patch.hasPrefix("\\n") { patch = patch.replacingOccurrences(of: "\\n", with: "\n") }
            var path: String?
            var added = 0, removed = 0
            func close() {
                if let path, added + removed > 0 { edits.append(.edit(path: path, added: added, removed: removed)) }
                (path, added, removed) = (nil, 0, 0)
            }
            for line in patch.split(separator: "\n") {
                if line.hasPrefix("*** ") {
                    for verb in ["*** Update File: ", "*** Add File: ", "*** Delete File: "] where line.hasPrefix(verb) {
                        close()
                        path = line.dropFirst(verb.count).trimmingCharacters(in: .whitespaces)
                    }
                } else if line.hasPrefix("+") { added += 1 } else if line.hasPrefix("-") { removed += 1 }
            }
            close()
        }
        return edits
    }
}

// MARK: - Stretches of work

/// A stretch of uninterrupted work by one agent.
public struct AgentWorkStretch: Codable, Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var model: String?
}

/// Joins one transcript's events into stretches. Each transcript is one agent,
/// so subagents that run side by side are lanes of their own.
public struct AgentWorkLane: Codable, Equatable, Sendable {
    public private(set) var current: AgentWorkStretch?
    private var wait: AgentWorkWait = .agent

    public init() {}

    /// Adds an event. Returns the stretch it ended, if it ended one: the
    /// silence before it was too long, or another model took over.
    public mutating func note(_ date: Date, model: String?, wait: AgentWorkWait) -> AgentWorkStretch? {
        let time = date.timeIntervalSince1970
        defer { self.wait = wait }
        guard var stretch = current else {
            current = .init(start: time, end: time, model: model)
            return nil
        }
        // Parallel tool results can be written slightly out of order.
        guard time >= stretch.end else { return nil }
        guard time - stretch.end <= self.wait.limit else {
            current = .init(start: time, end: time, model: model ?? stretch.model)
            return stretch
        }
        stretch.end = time
        if stretch.model == nil { stretch.model = model }
        if let model, model != stretch.model {
            current = .init(start: time, end: time, model: model)
            return stretch
        }
        current = stretch
        return nil
    }

    /// Ends the open stretch: its transcript is gone.
    public mutating func close() -> AgentWorkStretch? {
        defer { current = nil }
        return current
    }
}

// MARK: - The archive

/// What Stats remembers of the agents' work, and the figures drawn from it.
///
/// The last `detailDays` are kept as they were read, so any range inside them
/// can be summed honestly: two agents at work in the same minute are one minute
/// on the clock, which totals per project or per day cannot reproduce. Older
/// days are folded into one record each, which is all the day grid needs.
public struct AgentWorkArchive: Codable, Sendable {
    public static let detailDays = 45

    /// How far one transcript has been read, and whose work it is.
    public struct Source: Codable, Equatable, Sendable {
        public var offset: UInt64 = 0
        public var modifiedAt: Date
        public var settled = false
        public let sessionID: String
        public let project: String
        public let agent: String
        public var isSubagent = false
        public var codex: CodexTranscriptReader.Context?
        public internal(set) var lane = AgentWorkLane()

        public init(modifiedAt: Date, sessionID: String, project: String, agent: String, isSubagent: Bool = false) {
            self.modifiedAt = modifiedAt; self.sessionID = sessionID
            self.project = project; self.agent = agent; self.isSubagent = isSubagent
        }
    }

    struct Stretch: Codable, Equatable, Sendable {
        var start: Double
        var end: Double
        let project: String
        let agent: String
        let model: String
    }

    struct Tokens: Codable, Sendable {
        let day: String, project: String, agent: String, model: String
        var counts: AgentTokenCounts
    }

    struct Edits: Codable, Sendable {
        /// A digest of the path: only how many different files there were is
        /// shown, so their names are not kept.
        let day: String, project: String, agent: String, file: String
        var added: Int, removed: Int
    }

    /// One folded day.
    struct Day: Codable, Sendable {
        var clock: Double
        var tokens: AgentTokenCounts
        /// Clock time in each hour of the day.
        var hours: [Double]
    }

    public private(set) var sources: [String: Source] = [:]
    /// Digests of transcripts that are a plugin's background runs, which stay
    /// uncounted. There are thousands, and each would otherwise be opened again
    /// at every launch to learn the same thing.
    public private(set) var background: Set<String> = []
    private var stretches: [Stretch] = []
    private var tokens: [String: Tokens] = [:]
    private var edits: [String: Edits] = [:]
    private var folded: [String: Day] = [:]

    public init() {}

    public var isEmpty: Bool {
        folded.isEmpty && tokens.isEmpty && stretches.isEmpty && !sources.values.contains { $0.lane.current != nil }
    }

    /// Every token kept, however old.
    public var totalTokens: Int {
        folded.values.reduce(0) { $0 + $1.tokens.total } + tokens.values.reduce(0) { $0 + $1.counts.total }
    }

    // MARK: Adding

    public static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public func isBackground(_ path: String) -> Bool { background.contains(Self.digest(path)) }
    public mutating func noteBackground(_ path: String) { background.insert(Self.digest(path)) }

    /// Files a read of the transcript at `path`: its events, and how far
    /// `source` says the read got.
    public mutating func add(_ events: [AgentWorkEvent], from path: String, source: Source,
                             calendar: Calendar = .current) {
        var source = source
        source.lane = sources[path]?.lane ?? source.lane
        var days = DayKeys(calendar: calendar)
        for event in events {
            let model = event.model ?? source.lane.current?.model ?? ""
            switch event.kind {
            case .activity(let wait):
                if let ended = source.lane.note(event.date, model: event.model, wait: wait) { keep(ended, of: source) }
            case .usage(_, let counts):
                let day = days.key(event.date)
                let key = [day, source.project, source.agent, model].joined(separator: "\u{1F}")
                tokens[key, default: .init(day: day, project: source.project, agent: source.agent,
                                           model: model, counts: .init())].counts += counts
            case .edit(let file, let added, let removed):
                // Scratch files, plans and memories are not lines of anyone's project.
                guard file.hasPrefix("/") == false
                        || AgentSessionOrigin.isUserFolder((file as NSString).deletingLastPathComponent) else { continue }
                let day = days.key(event.date), digest = Self.digest(file)
                let key = [day, source.project, source.agent, digest].joined(separator: "\u{1F}")
                edits[key, default: .init(day: day, project: source.project, agent: source.agent,
                                          file: digest, added: 0, removed: 0)].added += added
                edits[key]?.removed += removed
            }
        }
        sources[path] = source
    }

    private mutating func keep(_ stretch: AgentWorkStretch, of source: Source) {
        guard stretch.end > stretch.start else { return }
        stretches.append(.init(start: stretch.start, end: stretch.end, project: source.project,
                               agent: source.agent, model: stretch.model ?? ""))
    }

    /// Forgets transcripts that no longer exist (their work stays) and folds
    /// the days that are past the detail window.
    public mutating func tidy(existing: (String) -> Bool, now: Date = Date(), calendar: Calendar = .current) {
        for (path, var source) in sources where !existing(path) {
            if let ended = source.lane.close() { keep(ended, of: source) }
            sources[path] = nil
        }
        guard let cutoff = calendar.date(byAdding: .day, value: -Self.detailDays, to: calendar.startOfDay(for: now))
        else { return }
        // A lane idle since before the cutoff has ended its stretch.
        for path in Array(sources.keys) {
            guard let current = sources[path]?.lane.current, current.end < cutoff.timeIntervalSince1970,
                  var source = sources[path] else { continue }
            if let ended = source.lane.close() { keep(ended, of: source) }
            sources[path] = source
        }
        fold(before: cutoff, calendar: calendar)
    }

    private mutating func fold(before cutoff: Date, calendar: Calendar) {
        let limit = cutoff.timeIntervalSince1970
        let cutoffDay = DayKeys(calendar: calendar).format(cutoff)
        var old: [Stretch] = [], recent: [Stretch] = []
        for stretch in stretches {
            if stretch.start < limit {
                var before = stretch
                before.end = min(stretch.end, limit)
                old.append(before)
            }
            if stretch.end > limit {
                var after = stretch
                after.start = max(stretch.start, limit)
                recent.append(after)
            }
        }
        let oldTokens = tokens.filter { $0.value.day < cutoffDay }
        guard !old.isEmpty || !oldTokens.isEmpty || edits.contains(where: { $0.value.day < cutoffDay }) else { return }
        stretches = recent
        for (day, hours) in Self.hours(of: old, calendar: calendar) {
            var record = folded[day] ?? .init(clock: 0, tokens: .init(), hours: Array(repeating: 0, count: 24))
            // A day already folded can only be added to, never past its length.
            for hour in 0..<24 { record.hours[hour] = min(3_600, record.hours[hour] + hours[hour]) }
            record.clock = record.hours.reduce(0, +)
            folded[day] = record
        }
        for (key, usage) in oldTokens {
            folded[usage.day, default: .init(clock: 0, tokens: .init(), hours: Array(repeating: 0, count: 24))]
                .tokens += usage.counts
            tokens[key] = nil
        }
        edits = edits.filter { $0.value.day >= cutoffDay }
    }

    // MARK: Reading

    /// Everything finished plus every lane still open.
    private var allStretches: [Stretch] {
        stretches + sources.values.compactMap { source in
            source.lane.current.flatMap {
                $0.end > $0.start ? Stretch(start: $0.start, end: $0.end, project: source.project,
                                            agent: source.agent, model: $0.model ?? "") : nil
            }
        }
    }

    /// Clock time per day and per hour of the day, over everything kept.
    public func days(calendar: Calendar = .current) -> [Date: AgentWorkDay] {
        let keys = DayKeys(calendar: calendar)
        var result: [Date: AgentWorkDay] = [:]
        for (key, day) in folded where day.clock > 0 {
            if let date = keys.date(key) { result[date] = .init(hours: day.hours) }
        }
        for (key, hours) in Self.hours(of: allStretches, calendar: calendar) {
            if let date = keys.date(key) { result[date] = .init(hours: hours) }
        }
        return result
    }

    public func summary(_ range: AgentWorkRange, now: Date = Date(), calendar: Calendar = .current) -> AgentWorkSummary {
        let today = calendar.startOfDay(for: now)
        let first = calendar.date(byAdding: .day, value: 1 - range.days, to: today) ?? today
        let start = first.timeIntervalSince1970, end = now.timeIntervalSince1970
        let shown = allStretches.compactMap { stretch -> Stretch? in
            var stretch = stretch
            stretch.start = max(stretch.start, start)
            stretch.end = min(stretch.end, end)
            return stretch.end > stretch.start ? stretch : nil
        }
        let firstKey = DayKeys(calendar: calendar).format(first)
        let usage = tokens.values.filter { $0.day >= firstKey }
        let changes = edits.values.filter { $0.day >= firstKey }

        var summary = AgentWorkSummary()
        summary.clock = Self.clock(shown)
        summary.agentTime = shown.reduce(0) { $0 + $1.end - $1.start }
        for item in usage { summary.tokens += item.counts }
        summary.linesAdded = changes.reduce(0) { $0 + $1.added }
        summary.linesRemoved = changes.reduce(0) { $0 + $1.removed }
        summary.files = Set(changes.map(\.file)).count
        summary.projects = Self.shares(shown, usage, by: \.project, \.project)
        summary.agents = Self.shares(shown, usage, by: \.agent, \.agent)
        summary.models = Self.shares(shown, usage, by: \.model, \.model).filter { !$0.name.isEmpty }

        // One bar per hour for a day, one per day for longer.
        var edges = [first]
        let step: Calendar.Component = range == .today ? .hour : .day
        while let last = edges.last, edges.count <= 32,
              let next = calendar.date(byAdding: step, value: 1, to: last),
              last < (calendar.date(byAdding: .day, value: 1, to: today) ?? today) { edges.append(next) }
        summary.bars = zip(edges, edges.dropFirst()).map { from, to in
            let lower = from.timeIntervalSince1970, upper = to.timeIntervalSince1970
            let inside = shown.compactMap { stretch -> Stretch? in
                var stretch = stretch
                stretch.start = max(stretch.start, lower)
                stretch.end = min(stretch.end, upper)
                return stretch.end > stretch.start ? stretch : nil
            }
            return .init(start: from, clock: Self.clock(inside))
        }
        return summary
    }

    /// Time during which at least one of `stretches` was running.
    static func clock(_ stretches: [Stretch]) -> Double {
        var total = 0.0, reached = -Double.infinity
        for stretch in stretches.sorted(by: { $0.start < $1.start }) where stretch.end > reached {
            total += stretch.end - max(stretch.start, reached)
            reached = stretch.end
        }
        return total
    }

    private static func shares(_ stretches: [Stretch], _ usage: [Tokens],
                               by stretchKey: KeyPath<Stretch, String>,
                               _ usageKey: KeyPath<Tokens, String>) -> [AgentWorkSummary.Share] {
        let time = Dictionary(grouping: stretches) { $0[keyPath: stretchKey] }
        let tokens = Dictionary(grouping: usage) { $0[keyPath: usageKey] }
        return Set(time.keys).union(tokens.keys).map { name in
            .init(name: name, clock: clock(time[name] ?? []),
                  tokens: (tokens[name] ?? []).reduce(0) { $0 + $1.counts.total })
        }.sorted { ($0.clock, $0.tokens, $1.name) > ($1.clock, $1.tokens, $0.name) }
    }

    /// Clock time in every hour that `stretches` touch, by local day.
    private static func hours(of stretches: [Stretch], calendar: Calendar) -> [String: [Double]] {
        var keys = DayKeys(calendar: calendar)
        var result: [String: [Double]] = [:]
        // Overlaps are merged first, so each second is counted once.
        var merged: [(start: Double, end: Double)] = []
        for stretch in stretches.sorted(by: { $0.start < $1.start }) {
            if let last = merged.last, stretch.start <= last.end {
                merged[merged.count - 1].end = max(last.end, stretch.end)
            } else {
                merged.append((stretch.start, stretch.end))
            }
        }
        for span in merged {
            var from = span.start
            while from < span.end {
                let date = Date(timeIntervalSince1970: from)
                let hourEnd = calendar.dateInterval(of: .hour, for: date)?.end.timeIntervalSince1970 ?? from + 3_600
                let to = min(span.end, max(hourEnd, from + 1))
                let hour = calendar.component(.hour, from: date)
                result[keys.key(date), default: Array(repeating: 0, count: 24)][hour] += to - from
                from = to
            }
        }
        return result
    }

    /// Local days as `2026-12-31`, which sort as text.
    private struct DayKeys {
        let calendar: Calendar
        private var cached: (interval: DateInterval, key: String)?

        init(calendar: Calendar) { self.calendar = calendar }

        mutating func key(_ date: Date) -> String {
            if let cached, date >= cached.interval.start, date < cached.interval.end { return cached.key }
            let key = format(date)
            if let interval = calendar.dateInterval(of: .day, for: date) { cached = (interval, key) }
            return key
        }

        func format(_ date: Date) -> String {
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        }

        func date(_ key: String) -> Date? {
            let parts = key.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3 else { return nil }
            return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
                .map(calendar.startOfDay(for:))
        }
    }
}

public enum AgentWorkRange: CaseIterable, Sendable {
    case today, week, month

    /// Calendar days, today included.
    public var days: Int {
        switch self {
        case .today: 1
        case .week: 7
        case .month: 30
        }
    }
}

public struct AgentWorkDay: Equatable, Sendable {
    /// Seconds worked in each hour of the day.
    public let hours: [Double]
    public var clock: Double { hours.reduce(0, +) }

    public init(hours: [Double]) { self.hours = hours }
}

public struct AgentWorkSummary: Equatable, Sendable {
    public struct Share: Equatable, Sendable {
        public let name: String
        public let clock: Double
        public let tokens: Int
    }
    public struct Bar: Equatable, Sendable {
        public let start: Date
        public let clock: Double
    }

    /// Time on the clock: agents working side by side count once.
    public var clock = 0.0
    /// The same time added up over every agent.
    public var agentTime = 0.0
    public var tokens = AgentTokenCounts()
    public var linesAdded = 0
    public var linesRemoved = 0
    public var files = 0
    public var projects: [Share] = []
    public var agents: [Share] = []
    public var models: [Share] = []
    public var bars: [Bar] = []

    public init() {}
}

// MARK: - The file

/// The archive on disk and in memory. Read and written off the main thread.
public final class AgentWorkStore: @unchecked Sendable {
    public static let shared = AgentWorkStore(
        url: AppSupportPaths.appDirectory?.appendingPathComponent("AgentWork.json", isDirectory: false))
    /// Posted, from any thread, when a pass over the transcripts has saved.
    public static let didChange = Notification.Name("NotchFlowAgentWorkDidChange")

    private let url: URL?
    private let lock = NSLock()
    private var archive: AgentWorkArchive?
    private var changed = false
    private var finishedPass = false

    public init(url: URL?) { self.url = url }

    /// Whether the transcripts have been read to the end since launch. Until
    /// then a first install is still working through a month of them.
    public var hasFinishedPass: Bool { lock.lock(); defer { lock.unlock() }; return finishedPass }

    public func snapshot() -> AgentWorkArchive { read { $0 } }

    public func read<T>(_ body: (AgentWorkArchive) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(loaded())
    }

    public func update(_ body: (inout AgentWorkArchive) -> Void) {
        lock.lock(); defer { lock.unlock() }
        var value = loaded()
        archive = nil
        body(&value)
        archive = value
        changed = true
    }

    /// Writes the archive if it changed. How far each transcript was read is in
    /// the same file as what was read from it, so a crash can neither lose
    /// work nor count it twice.
    public func save(finishedPass finished: Bool = false) {
        lock.lock()
        if finished { finishedPass = true }
        let value = changed ? archive : nil
        changed = false
        lock.unlock()
        if let value, let url {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(value).write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } catch {
                lock.lock(); changed = true; lock.unlock()
            }
        }
        if value != nil || finished { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }

    /// Called with `lock` held.
    private func loaded() -> AgentWorkArchive {
        if let archive { return archive }
        var value = AgentWorkArchive()
        if let url, let data = try? Data(contentsOf: url) {
            if let decoded = try? JSONDecoder().decode(AgentWorkArchive.self, from: data) {
                value = decoded
            } else {
                // Unreadable: kept aside, because the logs behind its older
                // days are gone, and started again from those that remain.
                let aside = url.appendingPathExtension("unreadable")
                try? FileManager.default.removeItem(at: aside)
                try? FileManager.default.moveItem(at: url, to: aside)
            }
        }
        archive = value
        return value
    }
}
