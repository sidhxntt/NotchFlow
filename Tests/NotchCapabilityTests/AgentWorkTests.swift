import Foundation
import Testing
@testable import NotchCapabilities

private var utc: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}

private func at(_ text: String) -> Date { ISO8601DateFormatter().date(from: "2026-08-30T\(text)Z")! }

private func withTranscript(_ text: String, _ body: (URL) throws -> Void) throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("work-\(UUID().uuidString).jsonl")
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

// MARK: - Claude transcripts

private func claude(_ id: String, output: Int, time: String = "08:00:00.000", padding: Int = 0,
                    content: String = "[]") -> String {
    #"{"type":"assistant","timestamp":"2026-08-30T\#(time)Z","pad":"\#(String(repeating: "x", count: padding))","message":{"id":"\#(id)","model":"claude-opus-5-5","content":\#(content),"usage":{"input_tokens":10,"cache_creation_input_tokens":5,"cache_read_input_tokens":100,"output_tokens":\#(output)}}}"# + "\n"
}

private func readClaude(_ url: URL, from offset: UInt64 = 0, settled: Bool,
                        chunkSize: Int = 64) -> (events: [AgentWorkEvent], offset: UInt64?) {
    var events: [AgentWorkEvent] = []
    let next = ClaudeTranscriptReader.read(url, from: offset, settled: settled, chunkSize: chunkSize) { events += $0 }
    return (events, next)
}

private func usage(_ events: [AgentWorkEvent]) -> [(id: String, counts: AgentTokenCounts)] {
    events.compactMap { if case .usage(let id, let counts) = $0.kind { (id, counts) } else { nil } }
}

private func edits(_ events: [AgentWorkEvent]) -> [AgentWorkEvent.Kind] {
    events.map(\.kind).filter { if case .edit = $0 { true } else { false } }
}

@Test("usage before the last 4 MB of a Claude transcript is counted")
func claudeReaderReadsWholeLargeFile() throws {
    let records = (0..<6).map { claude("msg-\($0)", output: $0 + 1, padding: 1024 * 1024) }
    try withTranscript(records.joined()) { url in
        let read = usage(readClaude(url, settled: true, chunkSize: 4 * 1024 * 1024).events)
        #expect(read.map(\.id) == (0..<6).map { "msg-\($0)" })
        #expect(read.map(\.counts.output) == [1, 2, 3, 4, 5, 6])
        #expect(read.first?.counts == .init(fresh: 15, cached: 100, output: 1))
    }
}

@Test("a message written in several snapshots is counted once, at its largest")
func claudeReaderCollapsesSnapshots() throws {
    try withTranscript(claude("msg-a", output: 2) + claude("msg-a", output: 90) + claude("msg-a", output: 40)) { url in
        let read = usage(readClaude(url, settled: true).events)
        #expect(read.map(\.id) == ["msg-a"])
        #expect(read.map(\.counts.output) == [90])
    }
}

@Test("a message still being written is held back, with the edits after it, and nothing is read twice")
func claudeReaderHoldsOpenMessage() throws {
    let edit = #"{"type":"user","timestamp":"2026-08-30T08:00:05.000Z","message":{"content":[]},"toolUseResult":{"filePath":"/Users/me/app/a.swift","structuredPatch":[{"lines":[" keep","-old","+new","+more"]}]}}"# + "\n"
    try withTranscript(claude("msg-a", output: 5) + claude("msg-b", output: 2) + edit) { url in
        let first = readClaude(url, settled: false)
        #expect(usage(first.events).map(\.id) == ["msg-a"])
        #expect(edits(first.events).isEmpty)

        try append(claude("msg-c", output: 7), to: url)
        let second = readClaude(url, from: try #require(first.offset), settled: false)
        #expect(usage(second.events).map(\.id) == ["msg-b"])
        #expect(edits(second.events) == [.edit(path: "/Users/me/app/a.swift", added: 2, removed: 1)])

        let third = readClaude(url, from: try #require(second.offset), settled: true)
        #expect(usage(third.events).map(\.id) == ["msg-c"])
        #expect(edits(third.events).isEmpty)
        #expect(readClaude(url, from: try #require(third.offset), settled: true).events.isEmpty)
    }
}

@Test("a half-written last line is read once it is whole, and a shorter file from its start")
func claudeReaderPartialAndTruncated() throws {
    let line = claude("msg-b", output: 3)
    try withTranscript(claude("msg-a", output: 1) + line.prefix(40)) { url in
        let first = readClaude(url, settled: true)
        try append(String(line.dropFirst(40)), to: url)
        let second = readClaude(url, from: try #require(first.offset), settled: true)
        #expect(usage(first.events + second.events).map(\.id) == ["msg-a", "msg-b"])
        #expect(usage(readClaude(url, from: 1_000_000, settled: true).events).count == 2)
    }
    #expect(readClaude(URL(fileURLWithPath: "/nonexistent.jsonl"), settled: true).offset == nil)
}

@Test("a new file counts its lines, a question waits on the person, a command may run long")
func claudeReaderEditsAndWaits() throws {
    let create = #"{"type":"user","timestamp":"2026-08-30T08:00:05Z","toolUseResult":{"type":"create","filePath":"/Users/me/b","content":"one\ntwo\n","structuredPatch":[]}}"# + "\n"
    let text = claude("m1", output: 1, content: #"[{"type":"tool_use","name":"AskUserQuestion"}]"#)
        + claude("m2", output: 1, content: #"[{"type":"tool_use","name":"Bash"}]"#) + create
    try withTranscript(text) { url in
        let events = readClaude(url, settled: true).events
        #expect(edits(events) == [.edit(path: "/Users/me/b", added: 2, removed: 0)])
        let waits = events.compactMap { if case .activity(let wait) = $0.kind { wait } else { nil } }
        #expect(waits == [.user, .tool, .agent])
        #expect(events.first?.model == "claude-opus-5-5")
    }
}

@Test("transcript timestamps read by hand match the system's parser")
func transcriptDates() {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    for text in ["2026-08-30T08:00:00.000Z", "2024-02-29T23:59:59.999Z", "2027-01-01T00:00:00.250Z", "2000-03-01T12:34:56.789Z"] {
        #expect(abs(TranscriptLines.date(text)!.timeIntervalSince(formatter.date(from: text)!)) < 0.0005)
    }
    #expect(TranscriptLines.date("2026-08-30T08:00:00Z") == at("08:00:00"))
    #expect(TranscriptLines.date("yesterday") == nil)
    #expect(TranscriptLines.date("") == nil)
}

// MARK: - Codex rollouts

private func codex(_ time: String, _ type: String, _ payload: String) -> String {
    #"{"timestamp":"2026-08-30T\#(time).000Z","type":"\#(type)","payload":\#(payload)}"# + "\n"
}

private func codexUsage(_ time: String, _ input: Int, _ cached: Int, _ output: Int, last: (Int, Int)? = nil) -> String {
    let last = last.map { #","last_token_usage":{"input_tokens":\#($0.0),"output_tokens":\#($0.1)}"# } ?? ""
    return codex(time, "event_msg", #"{"type":"token_count","info":{"total_token_usage":{"input_tokens":\#(input),"cached_input_tokens":\#(cached),"output_tokens":\#(output)}\#(last)}}"#)
}

@Test("Codex running totals become differences, across separate reads")
func codexReaderUsage() throws {
    try withTranscript(codex("08:00:00", "session_meta", "{}")
        + codex("08:00:00", "turn_context", #"{"model":"gpt-5.5"}"#)
        + codexUsage("08:01:00", 100, 40, 10, last: (100, 10))) { url in
        var context = CodexTranscriptReader.Context()
        var events: [AgentWorkEvent] = []
        let offset = try #require(CodexTranscriptReader.read(url, from: 0, context: &context) { events += $0 })
        try append(codexUsage("08:02:00", 300, 200, 15) + codexUsage("08:03:00", 20, 0, 2), to: url)
        _ = CodexTranscriptReader.read(url, from: offset, context: &context) { events += $0 }
        #expect(usage(events).map(\.counts) == [
            .init(fresh: 60, cached: 40, output: 10),
            .init(fresh: 40, cached: 160, output: 5),
            .init(fresh: 20, cached: 0, output: 2),
        ])
        #expect(events.allSatisfy { $0.model == "gpt-5.5" })
        // The identifier earlier versions gave the same records, so a rollout
        // they counted is not counted again.
        #expect(usage(events).map(\.id) == ["1788076860000-100-10", "1788076920000-300-15", "1788076980000-20-2"])
    }
}

@Test("a Codex session that opens with inherited totals does not count them")
func codexReaderInheritedTotals() throws {
    try withTranscript(codexUsage("08:01:00", 9_000, 0, 900, last: (10, 1)) + codexUsage("08:02:00", 9_010, 0, 905)) { url in
        var context = CodexTranscriptReader.Context()
        var events: [AgentWorkEvent] = []
        _ = CodexTranscriptReader.read(url, from: 0, context: &context) { events += $0 }
        #expect(usage(events).map(\.counts) == [.init(fresh: 10, cached: 0, output: 5)])
    }
}

@Test("a Codex patch is counted per file, with real or escaped newlines")
func codexPatches() {
    let escaped = #"const patch = "*** Begin Patch\n*** Update File: /Users/me/a.ts\n@@\n-old\n+new\n+more\n*** Add File: b.ts\n+one\n*** End Patch"; await tools.apply_patch(patch)"#
    let expected: [AgentWorkEvent.Kind] = [.edit(path: "/Users/me/a.ts", added: 2, removed: 1), .edit(path: "b.ts", added: 1, removed: 0)]
    #expect(CodexTranscriptReader.edits(inToolInput: escaped) == expected)
    #expect(CodexTranscriptReader.edits(inToolInput: escaped.replacingOccurrences(of: "\\n", with: "\n")) == expected)
    #expect(CodexTranscriptReader.edits(inToolInput: "ls").isEmpty)
}

// MARK: - Stretches

@Test("a pause ends a stretch, a running command gets longer, a question none")
func laneJoins() {
    var lane = AgentWorkLane()
    #expect(lane.note(at("08:00:00"), model: "m", wait: .agent) == nil)
    #expect(lane.note(at("08:05:00"), model: nil, wait: .tool) == nil)
    #expect(lane.note(at("08:14:00"), model: nil, wait: .agent) == nil)
    let first = lane.note(at("08:20:00"), model: "m", wait: .user)
    #expect(first.map { $0.end - $0.start } == 840.0)
    let second = lane.note(at("08:20:30"), model: "m", wait: .agent)
    #expect(second.map { $0.end - $0.start } == 0)
    #expect(lane.note(at("08:20:10"), model: nil, wait: .agent) == nil)
    #expect(lane.current?.start == at("08:20:30").timeIntervalSince1970)
}

@Test("a change of model splits a stretch without losing time")
func laneModelChange() {
    var lane = AgentWorkLane()
    _ = lane.note(at("08:00:00"), model: "a", wait: .agent)
    let ended = lane.note(at("08:03:00"), model: "b", wait: .agent)
    #expect(ended?.model == "a")
    #expect(ended.map { $0.end - $0.start } == 180)
    #expect(lane.current?.model == "b")
}

// MARK: - The archive

private func source(_ project: String = "/Users/me/app", agent: String = "Claude") -> AgentWorkArchive.Source {
    .init(modifiedAt: at("08:00:00"), sessionID: "s", project: project, agent: agent)
}

private func work(_ from: Date, minutes: Int, model: String = "m") -> [AgentWorkEvent] {
    (0...minutes).map { .init(date: from.addingTimeInterval(Double($0) * 60), model: model, kind: .activity(.agent)) }
}

@Test("agents side by side count once on the clock and each in agent time")
func archiveClock() {
    var archive = AgentWorkArchive()
    archive.add(work(at("08:00:00"), minutes: 60), from: "/1", source: source(), calendar: utc)
    archive.add(work(at("08:30:00"), minutes: 60), from: "/2", source: source("/Users/me/other", agent: "Codex"), calendar: utc)
    let summary = archive.summary(.today, now: at("12:00:00"), calendar: utc)
    #expect(summary.clock == 90 * 60)
    #expect(summary.agentTime == 120 * 60)
    #expect(summary.projects.map(\.clock) == [3600, 3600])
    #expect(summary.agents.map(\.name).sorted() == ["Claude", "Codex"])
    #expect(summary.bars.count == 24)
    #expect(summary.bars.map(\.clock).reduce(0, +) == 90 * 60)
    #expect(archive.days(calendar: utc)[utc.startOfDay(for: at("08:00:00"))]?.hours[8] == 3600)
}

@Test("a range holds whole days, today included, and reading resumes a stretch")
func archiveRanges() {
    var archive = AgentWorkArchive()
    let old = at("08:00:00").addingTimeInterval(-7 * 86_400)
    archive.add(work(old, minutes: 30), from: "/1", source: source(), calendar: utc)
    archive.add(work(at("08:00:00"), minutes: 10), from: "/1", source: archive.sources["/1"]!, calendar: utc)
    archive.add(work(at("08:12:00"), minutes: 10), from: "/1", source: archive.sources["/1"]!, calendar: utc)
    let now = at("12:00:00")
    #expect(archive.summary(.today, now: now, calendar: utc).clock == 22 * 60)
    #expect(archive.summary(.week, now: now, calendar: utc).clock == 22 * 60)
    #expect(archive.summary(.month, now: now, calendar: utc).clock == 52 * 60)
    #expect(archive.summary(.week, now: now, calendar: utc).bars.count == 7)
    #expect(archive.summary(.month, now: now, calendar: utc).bars.count == 30)
}

@Test("tokens, lines and distinct files add up; scratch files do not count as lines")
func archiveCounts() {
    var archive = AgentWorkArchive()
    let date = at("08:00:00")
    archive.add([
        .init(date: date, model: "m", kind: .usage(id: "1", .init(fresh: 1, cached: 2, output: 3))),
        .init(date: date, model: "m", kind: .usage(id: "2", .init(fresh: 10, cached: 20, output: 30))),
        .init(date: date, kind: .edit(path: "/Users/me/app/a", added: 5, removed: 1)),
        .init(date: date, kind: .edit(path: "/Users/me/app/a", added: 2, removed: 2)),
        .init(date: date, kind: .edit(path: "relative.ts", added: 1, removed: 0)),
        .init(date: date, kind: .edit(path: "/private/tmp/x/notes.py", added: 100, removed: 0)),
    ], from: "/1", source: source(), calendar: utc)
    let summary = archive.summary(.today, now: at("12:00:00"), calendar: utc)
    #expect(summary.tokens == .init(fresh: 11, cached: 22, output: 33))
    #expect(summary.linesAdded == 8)
    #expect(summary.linesRemoved == 3)
    #expect(summary.files == 2)
    #expect(summary.models.map(\.tokens) == [66])
    #expect(archive.totalTokens == 66)
    archive.tidy(existing: { _ in true }, now: at("12:00:00").addingTimeInterval(90 * 86_400), calendar: utc)
    #expect(archive.totalTokens == 66)
}

@Test("old days fold into the grid without losing time, and outlive their transcripts and the disk")
func archiveFoldsAndPersists() throws {
    var archive = AgentWorkArchive()
    let old = at("23:30:00").addingTimeInterval(-60 * 86_400)
    archive.add(work(old, minutes: 60), from: "/old", source: source(), calendar: utc)
    archive.add(work(at("08:00:00"), minutes: 10), from: "/new", source: source(), calendar: utc)
    archive.noteBackground("/plugin")
    let before = archive.days(calendar: utc)
    #expect(before.count == 3)
    archive.tidy(existing: { $0 == "/new" }, now: at("12:00:00"), calendar: utc)
    #expect(archive.days(calendar: utc) == before)
    #expect(archive.sources.keys.sorted() == ["/new"])
    archive.tidy(existing: { _ in true }, now: at("12:00:00"), calendar: utc)
    #expect(archive.days(calendar: utc) == before)

    let url = FileManager.default.temporaryDirectory.appendingPathComponent("AgentWork-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let store = AgentWorkStore(url: url)
    store.update { $0 = archive }
    store.save(finishedPass: true)
    #expect(store.hasFinishedPass)
    let restored = AgentWorkStore(url: url).snapshot()
    #expect(restored.days(calendar: utc) == before)
    #expect(restored.isBackground("/plugin"))
    #expect(restored.sources["/new"] == archive.sources["/new"])
    let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
}

@Test("an unreadable archive is set aside, not overwritten")
func archiveUnreadable() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("AgentWork-\(UUID().uuidString).json")
    let aside = url.appendingPathExtension("unreadable")
    defer { try? FileManager.default.removeItem(at: aside) }
    try Data("not json".utf8).write(to: url)
    #expect(AgentWorkStore(url: url).snapshot().isEmpty)
    #expect(try Data(contentsOf: aside) == Data("not json".utf8))
}
