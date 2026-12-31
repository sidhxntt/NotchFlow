import Foundation
import Testing
@testable import NotchCapabilities

// MARK: - Codex transcript identifiers

private func codexRecord(_ time: String, total: (Int, Int), last: (Int, Int)? = nil) -> String {
    let lastJSON = last.map { #","last_token_usage":{"input_tokens":\#($0.0),"output_tokens":\#($0.1)}"# } ?? ""
    return #"{"timestamp":"\#(time)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\#(total.0),"output_tokens":\#(total.1)}\#(lastJSON)}}}"#
}

@Test("a Codex event keeps its identifier however much of the rollout was read")
func codexIdentifiersAreStableAcrossTailWindows() {
    let lines = [
        codexRecord("2026-08-30T08:00:00.000Z", total: (100, 10)),
        codexRecord("2026-08-30T08:05:00.000Z", total: (140, 16)),
        codexRecord("2026-08-30T08:09:00.000Z", total: (200, 30)),
    ]
    let whole = CodexTranscriptUsage.incrementalEvents(in: Data(lines.joined(separator: "\n").utf8),
                                                       identifierPrefix: "codex:s")
    // A later, shorter tail read: the first record is now only a baseline.
    let tail = CodexTranscriptUsage.incrementalEvents(in: Data(lines.dropFirst().joined(separator: "\n").utf8),
                                                      identifierPrefix: "codex:s")
    #expect(whole.map(\.id).suffix(1) == tail.map(\.id))
    #expect(tail.map(\.input) == [60])
    #expect(tail.map(\.output) == [14])
}

@Test("a session's first Codex request is counted, not spent as a baseline")
func codexFirstRequestIsCounted() {
    let data = Data([
        codexRecord("2026-08-30T08:00:00.000Z", total: (100, 10), last: (100, 10)),
        codexRecord("2026-08-30T08:05:00.000Z", total: (140, 16), last: (40, 6)),
    ].joined(separator: "\n").utf8)
    let events = CodexTranscriptUsage.incrementalEvents(in: data, identifierPrefix: "codex:s")
    #expect(events.map(\.input) == [100, 40])
    #expect(events.map(\.output) == [10, 6])
}

@Test("a first record mid-session stays a baseline")
func codexMidSessionFirstRecordIsBaseline() {
    let data = Data([
        codexRecord("2026-08-30T08:00:00.000Z", total: (1_000, 100), last: (40, 6)),
        codexRecord("2026-08-30T08:05:00.000Z", total: (1_050, 110), last: (50, 10)),
    ].joined(separator: "\n").utf8)
    let events = CodexTranscriptUsage.incrementalEvents(in: data, identifierPrefix: "codex:s")
    #expect(events.map(\.input) == [50])
}

@Test("Codex counters that restart are counted from zero, not dropped")
func codexCounterResetCountsFresh() {
    let data = Data([
        codexRecord("2026-08-30T08:00:00.000Z", total: (1_000, 100)),
        codexRecord("2026-08-30T09:00:00.000Z", total: (30, 4)),
    ].joined(separator: "\n").utf8)
    let events = CodexTranscriptUsage.incrementalEvents(in: data, identifierPrefix: "codex:s")
    #expect(events.map(\.input) == [30])
    #expect(events.map(\.output) == [4])
}

@Test("a Claude transcript message is counted once, at its largest snapshot")
func claudeTranscriptTakesLargestSnapshot() {
    let data = Data("""
    {"type":"assistant","timestamp":"2026-08-30T08:00:00.000Z","message":{"id":"msg-a","usage":{"input_tokens":10,"output_tokens":2}}}
    {"type":"assistant","timestamp":"2026-08-30T08:00:02.000Z","message":{"id":"msg-a","usage":{"input_tokens":10,"output_tokens":90}}}
    """.utf8)
    let events = ClaudeTranscriptUsage.events(in: data, identifierPrefix: "claude:s")
    #expect(events.map(\.id) == ["claude:s:msg-a"])
    #expect(events.map(\.output) == [90])
    #expect(events.map(\.input) == [10])
}

// MARK: - Claude stream tally

@Test("one Claude message streamed as several content blocks is one reading")
func claudeStreamTallyCollapsesContentBlocks() {
    var tally = ClaudeStreamUsageTally()
    let usage: [String: Any] = ["input_tokens": 5, "cache_read_input_tokens": 100,
                                "cache_creation_input_tokens": 20, "output_tokens": 3]
    #expect(tally.observe(messageID: "msg-1", usage: usage) == nil)
    #expect(tally.observe(messageID: "msg-1", usage: usage) == nil)
    #expect(tally.observe(messageID: "msg-1", usage: usage) == nil)
    tally.observeDelta(messageID: "msg-1", usage: ["output_tokens": 42])
    let first = tally.observe(messageID: "msg-2", usage: ["input_tokens": 7, "output_tokens": 1])
    #expect(first == .init(messageID: "msg-1", input: 125, output: 42))
    #expect(tally.flush() == .init(messageID: "msg-2", input: 7, output: 1))
    #expect(tally.flush() == nil)
}

@Test("a delta for another message, or a settled message seen again, adds nothing")
func claudeStreamTallyIgnoresStrayEvents() {
    var tally = ClaudeStreamUsageTally()
    _ = tally.observe(messageID: "msg-1", usage: ["input_tokens": 10, "output_tokens": 5])
    tally.observeDelta(messageID: "msg-other", usage: ["output_tokens": 9_999])
    #expect(tally.flush() == .init(messageID: "msg-1", input: 10, output: 5))
    #expect(tally.observe(messageID: "msg-1", usage: ["input_tokens": 10, "output_tokens": 5]) == nil)
    #expect(tally.flush() == nil)
}

// MARK: - Counted identifiers

@Test("an event re-offered every five minutes for its whole life is counted once")
func countedIdentifiersOutliveTheCountableWindow() {
    var counted = CountedUsageIdentifiers()
    let eventDate = Date(timeIntervalSince1970: 1_800_000_000)
    var times = 0
    var now = eventDate
    // Twelve days, every five minutes, pruned on the meter's hourly beat.
    var lastPrune = now
    while now < eventDate.addingTimeInterval(12 * 24 * 60 * 60) {
        if now.timeIntervalSince(lastPrune) > 60 * 60 {
            counted.prune(now: now)
            lastPrune = now
        }
        if TokenUsageHorizon.acceptsIdentified(eventDate: eventDate, now: now),
           counted.insert("codex:s:1", eventDate: eventDate) {
            times += 1
        }
        now = now.addingTimeInterval(5 * 60)
    }
    #expect(times == 1)
    #expect(TokenUsageHorizon.identifierRetention > TokenUsageHorizon.countableWindow)
}

@Test("counted identifiers survive a relaunch through their journal")
func countedIdentifiersRoundTripThroughJournal() throws {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("nf-token-identifiers-\(UUID().uuidString).jsonl")
    defer { try? FileManager.default.removeItem(at: url) }
    let journal = TokenLedger(url: url)
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    var counted = CountedUsageIdentifiers()
    counted.insert("claude:a:msg-1", eventDate: date)
    counted.insert("codex:b:1-2-3", eventDate: date.addingTimeInterval(60))
    for record in counted.records() { try journal.append(record) }

    let reloaded = CountedUsageIdentifiers(records: try journal.records())
    #expect(reloaded == counted)
    #expect(reloaded.contains("claude:a:msg-1"))
    #expect(reloaded.newestDate(withPrefix: "codex:b:") == date.addingTimeInterval(60))
    #expect(reloaded.newestDate(withPrefix: "codex:c:") == nil)
}

@Test("pruning drops identifiers past retention and the oldest past capacity")
func countedIdentifiersPrune() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var counted = CountedUsageIdentifiers()
    counted.insert("old", eventDate: now.addingTimeInterval(-11 * 24 * 60 * 60))
    counted.insert("a", eventDate: now.addingTimeInterval(-3))
    counted.insert("b", eventDate: now.addingTimeInterval(-2))
    counted.insert("c", eventDate: now.addingTimeInterval(-1))
    let dropped = counted.prune(now: now, capacity: 2)
    #expect(dropped)
    #expect(!counted.contains("old"))
    #expect(!counted.contains("a"))
    #expect(counted.contains("b") && counted.contains("c"))
    let droppedAgain = counted.prune(now: now, capacity: 2)
    #expect(!droppedAgain)
}

@Test("an identified event older than the window is refused")
func horizonRefusesStaleIdentifiedEvents() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(TokenUsageHorizon.acceptsIdentified(eventDate: now.addingTimeInterval(-7 * 24 * 60 * 60), now: now))
    #expect(!TokenUsageHorizon.acceptsIdentified(eventDate: now.addingTimeInterval(-9 * 24 * 60 * 60), now: now))
}

// MARK: - NotchFlow-launched Codex sessions

@Test("NotchFlow's own codex exec agents count toward usage; other exec runs don't")
func notchFlowLaunchedCodexSessionsCountUsage() {
    let home = "/Users/someone"
    #expect(!AgentSessionOrigin.countsCodexUsage(background: true, launchedByNotchFlow: false,
                                                 cwd: "/Users/someone/Code/app", home: home))
    #expect(AgentSessionOrigin.countsCodexUsage(background: true, launchedByNotchFlow: true,
                                                cwd: "/Users/someone/Code/app", home: home))
    #expect(AgentSessionOrigin.countsCodexUsage(background: false, launchedByNotchFlow: false,
                                                cwd: "/Users/someone/Code/app", home: home))
    #expect(!AgentSessionOrigin.countsCodexUsage(background: true, launchedByNotchFlow: true,
                                                 cwd: "/Users/someone/.codex/tmp", home: home))
}

@Test("the launched-session registry persists and forgets stale threads")
func launchedSessionRegistry() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var registry = LaunchedSessionRegistry()
    registry.register("thread-new", at: now)
    registry.register("thread-old", at: now.addingTimeInterval(-31 * 24 * 60 * 60))
    registry.register("  ", at: now)
    registry.prune(now: now)
    let decoded = try JSONDecoder().decode(LaunchedSessionRegistry.self,
                                           from: JSONEncoder().encode(registry))
    #expect(decoded.contains("thread-new"))
    #expect(!decoded.contains("thread-old"))
    #expect(!decoded.contains(nil))
    #expect(decoded.lastSeen.count == 1)
}

// MARK: - Compact count

@Test("the compact token figure rounds before it picks a suffix")
func compactCountRounding() {
    #expect(CompactCount.string(9_999) == nil)
    #expect(CompactCount.string(10_000) == "10.0K")
    #expect(CompactCount.string(129_373) == "129K")
    #expect(CompactCount.string(999_499) == "999K")
    #expect(CompactCount.string(999_950) == "1.00M")
    #expect(CompactCount.string(9_999_000) == "10.0M")
    #expect(CompactCount.string(12_847_336) == "12.8M")
    #expect(CompactCount.string(999_999_999) == "1.00B")
    #expect(CompactCount.string(12_847_336, decimalSeparator: ",") == "12,8M")
}

// MARK: - Per-turn timeline

@Test("a thread's messages are dated per turn, without its error lines")
func threadMessageTimeline() {
    let row = Date(timeIntervalSince1970: 1_800_000_000)
    let week = Date(timeIntervalSince1970: 1_800_000_000 - 7 * 24 * 60 * 60)
    let dates = ThreadMessageTimeline.messageDates(turns: [
        .init(createdAt: week, isError: false),
        .init(createdAt: week, isError: false),
        .init(createdAt: nil, isError: false),
        .init(createdAt: row, isError: true),
    ], rowDate: row, failed: true)
    #expect(dates == [week, week, row])
    #expect(ThreadMessageTimeline.messageDates(turns: nil, rowDate: row, failed: false) == [row, row])
    #expect(ThreadMessageTimeline.messageDates(turns: nil, rowDate: row, failed: true) == [row])
}

// MARK: - Reading Claude transcripts of any size

private func claudeRecord(_ id: String, output: Int, padding: Int = 0) -> String {
    let text = String(repeating: "x", count: padding)
    return #"{"type":"assistant","timestamp":"2026-08-30T08:00:00.000Z","message":{"id":"\#(id)","content":"\#(text)","usage":{"input_tokens":10,"output_tokens":\#(output)}}}"# + "\n"
}

private func withTranscript(_ text: String, _ body: (URL) throws -> Void) throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("usage-\(UUID().uuidString).jsonl")
    try Data(text.utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    try body(url)
}

private func append(_ text: String, to url: URL) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(text.utf8))
}

private func readUsage(_ url: URL, from offset: UInt64 = 0, settled: Bool,
                       chunkSize: Int = 64) -> (events: [CodexTranscriptUsageEvent], offset: UInt64?) {
    var events: [CodexTranscriptUsageEvent] = []
    let next = ClaudeUsageReader.read(url, from: offset, settled: settled, identifierPrefix: "claude:s",
                                      chunkSize: chunkSize) { events += $0 }
    return (events, next)
}

@Test("usage before the last 4 MB of a Claude transcript is counted")
func claudeUsageReaderReadsWholeLargeFile() throws {
    let records = (0..<6).map { claudeRecord("msg-\($0)", output: $0 + 1, padding: 1024 * 1024) }
    try withTranscript(records.joined()) { url in
        let read = readUsage(url, settled: true, chunkSize: 4 * 1024 * 1024)
        #expect(read.events.map(\.id) == (0..<6).map { "claude:s:msg-\($0)" })
        #expect(read.events.map(\.output) == [1, 2, 3, 4, 5, 6])
    }
}

@Test("a message still being written is held back, then counted at its final size")
func claudeUsageReaderHoldsOpenMessage() throws {
    try withTranscript(claudeRecord("msg-a", output: 5) + claudeRecord("msg-b", output: 2)) { url in
        let first = readUsage(url, settled: false)
        #expect(first.events.map(\.id) == ["claude:s:msg-a"])

        try append(claudeRecord("msg-b", output: 90) + claudeRecord("msg-c", output: 7), to: url)
        let second = readUsage(url, from: try #require(first.offset), settled: false)
        #expect(second.events.map(\.id) == ["claude:s:msg-b"])
        #expect(second.events.map(\.output) == [90])

        let third = readUsage(url, from: try #require(second.offset), settled: true)
        #expect(third.events.map(\.id) == ["claude:s:msg-c"])
        #expect(readUsage(url, from: try #require(third.offset), settled: true).events.isEmpty)
    }
}

@Test("a half-written last line is read again once it is whole")
func claudeUsageReaderWaitsForWholeLine() throws {
    let line = claudeRecord("msg-b", output: 3)
    try withTranscript(claudeRecord("msg-a", output: 1) + line.prefix(40)) { url in
        let first = readUsage(url, settled: false)
        try append(String(line.dropFirst(40)), to: url)
        let second = readUsage(url, from: try #require(first.offset), settled: true)
        #expect((first.events + second.events).map(\.id) == ["claude:s:msg-a", "claude:s:msg-b"])
    }
}

@Test("a transcript shorter than the stored offset is read from its start")
func claudeUsageReaderRestartsAfterTruncation() throws {
    try withTranscript(claudeRecord("msg-a", output: 1)) { url in
        #expect(readUsage(url, from: 1_000_000, settled: true).events.map(\.id) == ["claude:s:msg-a"])
    }
    #expect(readUsage(URL(fileURLWithPath: "/nonexistent.jsonl"), settled: true).offset == nil)
}
