import XCTest
@testable import NotchCapabilities

/// What a conversion may touch on disk, and what is left there when a run does
/// not finish. The work itself is stood in for, so every ending can be staged.
final class FileConversionSafetyTests: ConversionTestCase {
    private let pdf = FileConversionAction(tool: .convert, argument: "pdf", label: "PDF", outputExtension: "pdf")

    /// An engine that writes `text` and then ends the way it is told to.
    private func engine(_ text: String, then error: Error? = nil) -> FileConversionService.Engine {
        { _, _, output, _ in
            try Data(text.utf8).write(to: output)
            if let error { throw error }
            return nil
        }
    }

    private func content(_ relative: String) -> String? {
        try? String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    // MARK: - Success

    func testAResultIsNamedAfterTheSourceAndTheSourceIsUntouched() throws {
        let input = try write("source", to: "Docs/notes.md")
        let outcome = FileConversionService.execute(action: pdf, input: input, engine: engine("new"))
        XCTAssertEqual(outcome.kind, .success)
        XCTAssertEqual(outcome.message, "notes.pdf")
        XCTAssertEqual(outcome.outputs.map(\.lastPathComponent), ["notes.pdf"])
        XCTAssertEqual(names(in: "Docs"), ["converted", "notes.md"])
        XCTAssertEqual(names(in: "Docs/converted"), ["notes.pdf"], "no working file is left behind")
        XCTAssertEqual(content("Docs/notes.md"), "source")
    }

    func testAwkwardNamesAreJustNames() throws {
        for name in ["-rf.md", "--help.md", "my notes.md", "it's \"quoted\".md", "🎵 mix.md", "a:b.md", "$(x) `y`.md"] {
            let input = try write("source", to: "Docs/\(name)")
            let outcome = FileConversionService.execute(action: pdf, input: input, engine: engine("new"))
            XCTAssertEqual(outcome.outputs.first?.lastPathComponent, name.replacingOccurrences(of: ".md", with: ".pdf"))
        }
    }

    // MARK: - What may be replaced

    func testRunningTheSameConversionAgainReplacesItsOwnResult() throws {
        let input = try write("source", to: "Docs/notes.md")
        _ = FileConversionService.execute(action: pdf, input: input, engine: engine("old"))
        let outcome = FileConversionService.execute(action: pdf, input: input, engine: engine("new"))
        XCTAssertEqual(outcome.message, "notes.pdf")
        XCTAssertEqual(names(in: "Docs/converted"), ["notes.pdf"])
        XCTAssertEqual(content("Docs/converted/notes.pdf"), "new")
    }

    func testAFileSomeoneElsePutThereIsNeverOverwritten() throws {
        let input = try write("source", to: "Docs/notes.md")
        _ = try write("the user's own", to: "Docs/converted/notes.pdf")
        let outcome = FileConversionService.execute(action: pdf, input: input, engine: engine("new"))
        XCTAssertEqual(outcome.message, "notes-md.pdf")
        XCTAssertEqual(content("Docs/converted/notes.pdf"), "the user's own")
        XCTAssertEqual(content("Docs/converted/notes-md.pdf"), "new")
    }

    func testAResultTheUserEditedSinceIsNotOursToReplace() throws {
        let input = try write("source", to: "Docs/notes.md")
        _ = FileConversionService.execute(action: pdf, input: input, engine: engine("old"))
        let handle = try FileHandle(forWritingTo: root.appendingPathComponent("Docs/converted/notes.pdf"))
        try handle.write(contentsOf: Data("annotated by hand".utf8))
        try handle.close()
        XCTAssertEqual(FileConversionService.execute(action: pdf, input: input, engine: engine("new")).message, "notes-md.pdf")
        XCTAssertEqual(content("Docs/converted/notes.pdf"), "annotated by hand")
    }

    func testTwoSourcesWithOneNameKeepTheirResultsApart() throws {
        let markdown = try write("a", to: "Docs/report.md"), word = try write("b", to: "Docs/report.docx")
        for _ in 0..<2 {
            XCTAssertEqual(FileConversionService.execute(action: pdf, input: markdown, engine: engine("from md")).message, "report.pdf")
            XCTAssertEqual(FileConversionService.execute(action: pdf, input: word, engine: engine("from docx")).message, "report-docx.pdf")
        }
        XCTAssertEqual(names(in: "Docs/converted"), ["report-docx.pdf", "report.pdf"], "running again adds no copies")
        XCTAssertEqual(content("Docs/converted/report.pdf"), "from md")
    }

    func testManyAtOnceNeverClaimTheSameName() throws {
        let inputs = try (0..<24).map { try write("\($0)", to: "Docs/same.x\($0 % 3 == 0 ? "" : "\($0)")") }
        let results = ResultBox()
        DispatchQueue.concurrentPerform(iterations: inputs.count) { index in
            let outcome = FileConversionService.execute(action: self.pdf, input: inputs[index], engine: { _, input, output, _ in
                try FileManager.default.copyItem(at: input, to: output)
                return nil
            })
            results.add(outcome.outputs.map(\.lastPathComponent))
        }
        XCTAssertEqual(names(in: "Docs/converted"), Set(results.names).sorted())
        let kept = Set(names(in: "Docs/converted").compactMap { content("Docs/converted/\($0)") })
        XCTAssertEqual(kept.count, Set(inputs.compactMap { try? String(contentsOf: $0, encoding: .utf8) }).count, "every source has a result")
    }

    // MARK: - TRY-11 / TRY-15: runs that do not finish

    func testAFailedRunLeavesNoPartialFileAndRemovesTheFolderItCreated() throws {
        let input = try write("data", to: "Movies/clip.mov")
        let outcome = FileConversionService.execute(action: pdf, input: input, engine: engine("half", then: ConversionError.failed("No good")))
        XCTAssertEqual(outcome.kind, .failure)
        XCTAssertEqual(outcome.message, "No good")
        XCTAssertTrue(outcome.outputs.isEmpty)
        XCTAssertEqual(names(in: "Movies"), ["clip.mov"])
    }

    func testAFailedReRunLeavesTheEarlierOutputAlone() throws {
        let input = try write("source", to: "Docs/notes.md")
        _ = FileConversionService.execute(action: pdf, input: input, engine: engine("good pdf"))
        let outcome = FileConversionService.execute(action: pdf, input: input, engine: engine("half", then: POSIXError(.ENOSPC)))
        XCTAssertEqual(outcome.message, "Not enough disk space")
        XCTAssertEqual(content("Docs/converted/notes.pdf"), "good pdf")
        XCTAssertEqual(names(in: "Docs/converted"), ["notes.pdf"])
    }

    func testNothingToDoIsNotAFailureAndLeavesNoFile() throws {
        let input = try write("source", to: "Docs/pic.png")
        let action = FileConversionAction(tool: .compress, argument: "normal", label: "Normal", outputExtension: "png")
        let outcome = FileConversionService.execute(action: action, input: input,
                                                    engine: engine("no smaller", then: ConversionError.noChange("Already well compressed")))
        XCTAssertEqual(outcome.kind, .noChange)
        XCTAssertEqual(outcome.message, "Already well compressed")
        XCTAssertEqual(names(in: "Docs"), ["pic.png"])
    }

    func testAFolderThatWasThereBeforeIsKeptEvenIfEmpty() throws {
        let input = try write("source", to: "Docs/notes.md")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Docs/converted"), withIntermediateDirectories: true)
        _ = FileConversionService.execute(action: pdf, input: input, engine: engine("half", then: ConversionError.failed("x")))
        XCTAssertEqual(names(in: "Docs"), ["converted", "notes.md"])
    }

    func testMissingFilesFoldersAndLockedPlacesHavePlainReasons() throws {
        let missing = root.appendingPathComponent("gone.md")
        XCTAssertEqual(FileConversionService.execute(action: pdf, input: missing, engine: engine("x")).message, "The file is missing")
        let folder = root.appendingPathComponent("folder.md")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertEqual(FileConversionService.execute(action: pdf, input: folder, engine: engine("x")).message, "Folders can't be converted")

        let input = try write("source", to: "Locked/notes.md")
        let locked = input.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let outcome = FileConversionService.execute(action: pdf, input: input, engine: engine("x"))
        XCTAssertEqual(outcome.kind, .failure)
        XCTAssertTrue(outcome.message.hasPrefix("No permission"), outcome.message)

        _ = try write("in the way", to: "Docs/converted")
        let blocked = try write("source", to: "Docs/notes.md")
        XCTAssertEqual(FileConversionService.execute(action: pdf, input: blocked, engine: engine("x")).message,
                       "A file named “converted” is in the way of the output folder")
    }

    func testWorkingFilesFromACrashAreClearedButFreshOnesAreNot() throws {
        let input = try write("source", to: "Docs/notes.md")
        let old = try write("half", to: "Docs/converted/.AAAA.notchflow-partial.pdf")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -86_400)], ofItemAtPath: old.path)
        _ = try write("busy", to: "Docs/converted/.BBBB.notchflow-partial.pdf")
        _ = FileConversionService.execute(action: pdf, input: input, engine: engine("new"))
        XCTAssertEqual(names(in: "Docs/converted"), [".BBBB.notchflow-partial.pdf", "notes.pdf"])
    }

    func testAJobWaitingInTheQueueIsNotStuck() throws {
        let job = ConversionJob()
        let later = Date().addingTimeInterval(FileConversionService.stallLimit * 10)
        XCTAssertEqual(job.idleTime(now: later), 0)
        try job.checkpoint()
        XCTAssertGreaterThan(job.idleTime(now: later), FileConversionService.stallLimit)
    }

    // MARK: - Cancelling

    func testACancelledRunStopsAndCleansUp() throws {
        let input = try write("data", to: "Docs/report.md")
        let job = ConversionJob()
        let outcome = FileConversionService.execute(action: pdf, input: input, job: job) { _, _, output, job in
            try Data("half".utf8).write(to: output)
            job.cancel()
            try job.checkpoint()
            return nil
        }
        XCTAssertEqual(outcome.message, "Cancelled")
        XCTAssertEqual(names(in: "Docs"), ["report.md"])
    }

    func testACancelBeforeTheStartMeansNoWorkAtAll() throws {
        let input = try write("data", to: "Docs/report.md")
        let job = ConversionJob()
        job.cancel()
        let outcome = FileConversionService.execute(action: pdf, input: input, job: job) { _, _, _, _ in
            XCTFail("the engine must not run")
            return nil
        }
        XCTAssertEqual(outcome.message, "Cancelled")
        XCTAssertEqual(names(in: "Docs"), ["report.md"])
    }

    func testCancelHandlersRunOnceAndOnlyWhileRegistered() {
        let job = ConversionJob()
        let calls = ResultBox()
        job.onCancel({ calls.add(["early"]) }) {}
        job.onCancel({ calls.add(["during"]) }) { job.cancel(); job.cancel() }
        job.onCancel({ calls.add(["after"]) }) {}
        XCTAssertEqual(calls.names, ["during", "after"], "a late handler hears of a cancel it missed")
    }

    func testProgressOnlyMovesForwardInWholePercents() {
        let seen = ResultBox()
        let job = ConversionJob { seen.add([String(Int(($0 * 100).rounded()))]) }
        for value in [0, 0.001, 0.01, 0.0149, 0.5, 0.3, .nan, 1, 2] { job.report(value) }
        XCTAssertEqual(seen.names, ["0", "1", "50", "99"])
    }

    // MARK: - The service the tray talks to

    @MainActor
    func testARowReportsProgressThenItsResultAndRunsOneJobAtATime() async throws {
        let input = try write("source", to: "Docs/notes.md")
        let gate = DispatchSemaphore(value: 0)
        let service = FileConversionService { _, _, output, job in
            job.report(0.4)
            gate.wait()
            try Data("new".utf8).write(to: output)
            return nil
        }
        var finished: [URL] = []
        service.run(pdf, on: input, key: "row") { finished += $0 }
        service.run(pdf, on: input, key: "row") { _ in XCTFail("a second job on a busy row") }
        XCTAssertTrue(service.isRunning(key: "row"))
        try await wait { service.progress["row"] == 0.4 }
        gate.signal()
        try await wait { service.outcomes["row"] != nil }
        XCTAssertEqual(service.outcomes["row"]?.kind, .success)
        XCTAssertEqual(finished.map(\.lastPathComponent), ["notes.pdf"])
        XCTAssertFalse(service.isRunning(key: "row"))
        XCTAssertNil(service.progress["row"])
    }

    @MainActor
    func testARemovedRowsJobStopsAndItsResultNeverReachesTheTray() async throws {
        let input = try write("source", to: "Docs/notes.md")
        let service = FileConversionService { _, _, output, job in
            try Data("half".utf8).write(to: output)
            while true { try job.checkpoint(); usleep(1000) }
        }
        service.run(pdf, on: input, key: "row") { _ in XCTFail("the row is gone") }
        try await wait { self.names(in: "Docs").contains("converted") }
        service.cancel(key: "row")
        try await wait { !service.isRunning(key: "row") }
        XCTAssertNil(service.outcomes["row"])
        XCTAssertEqual(names(in: "Docs"), ["notes.md"])
    }

    @MainActor
    func testAStuckJobIsGivenUpOnAndABusyOneIsNot() async throws {
        let input = try write("source", to: "Docs/notes.md")
        let gate = DispatchSemaphore(value: 0)
        let started = ResultBox()
        let service = FileConversionService { _, _, _, _ in started.add(["yes"]); gate.wait(); return nil }
        service.run(pdf, on: input, key: "row")
        try await wait { !started.names.isEmpty }
        service.giveUpOnStalledJobs(now: Date().addingTimeInterval(FileConversionService.stallLimit - 5))
        XCTAssertTrue(service.isRunning(key: "row"))
        service.giveUpOnStalledJobs(now: Date().addingTimeInterval(FileConversionService.stallLimit + 5))
        XCTAssertFalse(service.isRunning(key: "row"))
        XCTAssertEqual(service.outcomes["row"]?.kind, .failure)
        gate.signal()
    }

    @MainActor
    private func wait(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("timed out", file: file, line: line)
    }
}

final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var names: [String] { lock.withLock { stored } }
    func add(_ names: [String]) { lock.withLock { stored += names } }
}
