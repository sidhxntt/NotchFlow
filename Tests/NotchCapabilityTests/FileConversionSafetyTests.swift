import XCTest
@testable import NotchCapabilities

/// TRY-11, TRY-13, TRY-14 and TRY-15: which binary the tray may run, how file
/// names reach it, and what is left on disk when a run does not finish.
final class FileConversionSafetyTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileConversionSafetyTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ text: String, to relative: String, executable: Bool = false) throws -> URL {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        if executable {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        return url
    }

    private func link(_ relative: String, to destination: String) throws -> URL {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: destination)
        return url
    }

    /// An npm global prefix: `bin/<name>` symlinked into `lib/node_modules/<package>`.
    private func npmInstall(package: String, bins: [String]) throws -> [URL] {
        _ = try write(#"{"name": "\#(package)", "version": "1.0.0"}"#, to: "lib/node_modules/\(package)/package.json")
        _ = try write("#!/usr/bin/env node\n", to: "lib/node_modules/\(package)/dist/index.js", executable: true)
        return try bins.map { try link("bin/\($0)", to: "../lib/node_modules/\(package)/dist/index.js") }
    }

    // MARK: - TRY-13: identity before execution

    func testTheGenuineLauncherIsRecognisedFromDisk() throws {
        let bins = try npmInstall(package: "my_media_automations", bins: ["auto", "my_media_automations"])
        for bin in bins {
            XCTAssertTrue(FileConversionService.isMediaAutomationsLauncher(at: bin.path), bin.lastPathComponent)
        }
    }

    func testAnotherPackagesAutoIsRejected() throws {
        let bins = try npmInstall(package: "auto", bins: ["auto"])
        XCTAssertFalse(FileConversionService.isMediaAutomationsLauncher(at: bins[0].path))
    }

    func testAPlainBinaryWithNoPackageIsRejected() throws {
        let binary = try write("#!/bin/sh\necho hi\n", to: "usr/local/bin/auto", executable: true)
        XCTAssertFalse(FileConversionService.isMediaAutomationsLauncher(at: binary.path))
    }

    func testAnNpmLinkedCheckoutIsRecognised() throws {
        // `npm link`: the package folder in node_modules is itself a symlink to
        // a source checkout, and the bin points through it.
        _ = try write(#"{"name": "my_media_automations"}"#, to: "src/Media Automations/package.json")
        _ = try write("#!/usr/bin/env node\n", to: "src/Media Automations/dist/index.js", executable: true)
        _ = try link("prefix/lib/node_modules/my_media_automations", to: root.appendingPathComponent("src/Media Automations").path)
        let bin = try link("prefix/bin/auto", to: "../lib/node_modules/my_media_automations/dist/index.js")
        XCTAssertTrue(FileConversionService.isMediaAutomationsLauncher(at: bin.path))
    }

    func testANamelessNestedPackageJsonIsSkipped() throws {
        let bins = try npmInstall(package: "my_media_automations", bins: ["auto"])
        _ = try write(#"{"type": "module"}"#, to: "lib/node_modules/my_media_automations/dist/package.json")
        XCTAssertTrue(FileConversionService.isMediaAutomationsLauncher(at: bins[0].path))
    }

    func testAPnpmShimThatNamesThePackageIsRecognised() throws {
        let shim = try write("""
        #!/bin/sh
        basedir=$(dirname "$(echo "$0" | sed -e 's,\\\\,/,g')")
        exec node "$basedir/global/5/node_modules/my_media_automations/dist/index.js" "$@"
        """, to: "pnpm/auto", executable: true)
        XCTAssertTrue(FileConversionService.isMediaAutomationsLauncher(at: shim.path))
    }

    func testAForeignAutoIsNeverExecutedEvenForTheProbe() throws {
        let foreign = try npmInstall(package: "auto", bins: ["auto"])[0]
        let spawned = SpawnLog()
        let shell = FileConversionShell(
            which: { names in names == ["auto"] ? foreign.path : nil },
            makeProcess: { path, arguments, _ in
                spawned.record(path)
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/echo")
                process.arguments = ["Unknown tool"]
                return process
            })

        XCTAssertNil(FileConversionService.locateBinary(shell: shell))
        XCTAssertEqual(spawned.paths, [], "the foreign binary must not run at all")
    }

    func testTheGenuineLauncherIsProbedAndAccepted() throws {
        let genuine = try npmInstall(package: "my_media_automations", bins: ["my_media_automations"])[0]
        let spawned = SpawnLog()
        let shell = FileConversionShell(
            which: { names in names == ["my_media_automations"] ? genuine.path : nil },
            makeProcess: { path, _, _ in
                spawned.record(path)
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/echo")
                process.arguments = [#"Unknown tool "__notchflow_probe__""#]
                return process
            })

        XCTAssertEqual(FileConversionService.locateBinary(shell: shell), genuine.path)
        XCTAssertEqual(spawned.paths, [genuine.path])
    }

    // MARK: - TRY-14: awkward file names

    func testAwkwardNamesReachTheToolAsOneAbsolutePath() {
        let action = FileConversionAction(tool: .convert, argument: "pdf", label: "PDF", outputExtension: "pdf")
        for name in ["-rf.md", "--help.md", "my notes.md", "it's \"quoted\".md", "🎵 mix.md"] {
            let input = URL(fileURLWithPath: "/Users/me/Desktop").appendingPathComponent(name)
            let arguments = action.arguments(input: input)
            XCTAssertEqual(arguments[1], input.path, name)
            XCTAssertTrue(arguments[1].hasPrefix("/"), "a leading dash can never be read as an option: \(name)")
            XCTAssertEqual(arguments.count, 3, "no shell splitting: \(name)")
        }
    }

    // MARK: - TRY-11 / TRY-15: what a run that does not finish leaves behind

    func testAFailedRunLeavesNoPartialFileAndRemovesTheFolderItCreated() throws {
        let input = try write("data", to: "Movies/clip.mov")
        let action = FileConversionAction(tool: .convert, argument: "gif", extraArguments: ["15", "640"],
                                          label: "GIF", outputExtension: "gif")
        let startedAt = Date().addingTimeInterval(-1)
        let partial = try write("half", to: "Movies/converted/clip.gif")

        FileConversionService.discardOutputs(for: action, input: input, since: startedAt, removingEmptyFolder: true)

        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.deletingLastPathComponent().path))
    }

    func testAnOutputFromAnEarlierRunIsNeverDeleted() throws {
        let input = try write("data", to: "Docs/notes.md")
        let action = FileConversionAction(tool: .convert, argument: "pdf", label: "PDF", outputExtension: "pdf")
        let earlier = try write("old pdf", to: "Docs/converted/notes.pdf")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3_600)],
                                              ofItemAtPath: earlier.path)

        FileConversionService.discardOutputs(for: action, input: input, since: Date().addingTimeInterval(-1),
                                             removingEmptyFolder: false)

        XCTAssertTrue(FileManager.default.fileExists(atPath: earlier.path), "no silent loss of an earlier result")
    }

    func testAFailedReRunPutsTheEarlierOutputBack() throws {
        let input = try write("source", to: "Docs/notes.md")
        let action = FileConversionAction(tool: .convert, argument: "pdf", label: "PDF", outputExtension: "pdf")
        let earlier = try write("good pdf", to: "Docs/converted/notes.pdf")
        let shell = FileConversionShell(
            which: { _ in nil },
            makeProcess: { _, _, _ in
                // Overwrites the earlier output with half a file, then fails.
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", "printf half > \"$0\"; exit 1", earlier.path]
                return process
            })

        let outcome = FileConversionService.execute(action: action, input: input, binary: "/bin/sh", shell: shell)

        XCTAssertEqual(outcome.kind, .failure)
        XCTAssertEqual(try String(contentsOf: earlier, encoding: .utf8), "good pdf")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: earlier.deletingLastPathComponent().path)
        XCTAssertEqual(leftovers, ["notes.pdf"], "no backup or partial file is left behind")
    }

    func testASuccessfulReRunKeepsTheNewOutputAndDropsTheBackup() throws {
        let input = try write("source", to: "Docs/notes.md")
        let action = FileConversionAction(tool: .convert, argument: "pdf", label: "PDF", outputExtension: "pdf")
        let earlier = try write("old pdf", to: "Docs/converted/notes.pdf")
        let shell = FileConversionShell(
            which: { _ in nil },
            makeProcess: { _, _, _ in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", "printf new > \"$0\"", earlier.path]
                return process
            })

        let outcome = FileConversionService.execute(action: action, input: input, binary: "/bin/sh", shell: shell)

        XCTAssertEqual(outcome.kind, .success)
        XCTAssertEqual(try String(contentsOf: earlier, encoding: .utf8), "new")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: earlier.deletingLastPathComponent().path)
        XCTAssertEqual(leftovers, ["notes.pdf"])
    }

    func testACancelledJobStopsItsProcessAndReportsCancelled() throws {
        let input = try write("data", to: "Docs/report.md")
        let action = FileConversionAction(tool: .convert, argument: "pdf", label: "PDF", outputExtension: "pdf")
        let job = FileConversionService.ConversionJob()
        let shell = FileConversionShell(
            which: { _ in nil },
            makeProcess: { _, _, _ in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sleep")
                process.arguments = ["30"]
                return process
            })
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { job.cancel() }

        let started = Date()
        let outcome = FileConversionService.execute(action: action, input: input, binary: "/bin/sleep",
                                                    shell: shell, job: job)

        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        XCTAssertEqual(outcome.kind, .failure)
        XCTAssertEqual(outcome.message, "Cancelled")
        XCTAssertTrue(outcome.outputs.isEmpty)
    }

    func testACleanExitWithAFailedJobIsAFailureAndItsPartialFileIsDiscarded() throws {
        // The launcher exits 0 even when its one job failed, and ffmpeg leaves
        // what it half-wrote at the expected path.
        let input = try write("source", to: "Movies/clip.mov")
        let action = FileConversionAction(tool: .convert, argument: "mp3", label: "MP3", outputExtension: "mp3")
        let earlier = try write("good mp3", to: "Movies/converted/clip.mp3")
        let shell = FileConversionShell(
            which: { _ in nil },
            makeProcess: { _, _, _ in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c",
                                     "printf partial > \"$0\"; printf '◇  ❌ Failed: clip.mov -> .mp3\\n■  No space left on device\\n'; exit 0",
                                     earlier.path]
                return process
            })

        let outcome = FileConversionService.execute(action: action, input: input, binary: "/bin/sh", shell: shell)

        XCTAssertEqual(outcome.kind, .failure)
        XCTAssertEqual(outcome.message, "No space left on device")
        XCTAssertTrue(outcome.outputs.isEmpty)
        XCTAssertEqual(try String(contentsOf: earlier, encoding: .utf8), "good mp3",
                       "the earlier good result is put back, not replaced by the partial file")
    }

    func testACancelStopsTheToolTheLauncherSpawnedNotOnlyTheLauncher() throws {
        // The launcher runs each tool as a child sharing its stdout. Killing
        // the launcher alone leaves the child holding the pipe open.
        let input = try write("data", to: "Docs/report.md")
        let action = FileConversionAction(tool: .convert, argument: "pdf", label: "PDF", outputExtension: "pdf")
        let job = FileConversionService.ConversionJob()
        let shell = FileConversionShell(
            which: { _ in nil },
            makeProcess: { _, _, _ in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                // `; true` keeps sh from exec-ing sleep, so sleep is a child.
                process.arguments = ["-c", "/bin/sleep 30; true"]
                return process
            })
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { job.cancel() }

        let started = Date()
        let outcome = FileConversionService.execute(action: action, input: input, binary: "/bin/sh",
                                                    shell: shell, job: job)

        XCTAssertLessThan(Date().timeIntervalSince(started), 10, "the child must be stopped too")
        XCTAssertEqual(outcome.message, "Cancelled")
    }

    func testDiscardingOneJobsOutputLeavesBatchSiblingsWithALongerName() throws {
        let input = try write("a", to: "Pictures/IMG_1.png")
        let action = FileConversionAction(tool: .image, argument: "jpeg", label: "JPEG", outputExtension: "jpeg")
        let own = try write("partial", to: "Pictures/converted/IMG_1.jpeg")
        let collision = try write("partial", to: "Pictures/converted/IMG_1-png.jpeg")
        let counter = try write("partial", to: "Pictures/converted/IMG_1-2.jpeg")
        let sibling10 = try write("done", to: "Pictures/converted/IMG_10.jpeg")
        let sibling11 = try write("done", to: "Pictures/converted/IMG_11.jpeg")
        let siblingSuffixed = try write("done", to: "Pictures/converted/IMG_1-edit.jpeg")

        FileConversionService.discardOutputs(for: action, input: input, since: Date().addingTimeInterval(-60),
                                             removingEmptyFolder: true)

        for gone in [own, collision, counter] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: gone.path), gone.lastPathComponent)
        }
        for kept in [sibling10, sibling11, siblingSuffixed] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path), kept.lastPathComponent)
        }
    }

    func testOutputNamesMatchOnlyTheStemAndTheCLIsCollisionForms() {
        XCTAssertTrue(FileConversionService.isOutputName("IMG_1", stem: "IMG_1", sourceExtension: "png"))
        XCTAssertTrue(FileConversionService.isOutputName("IMG_1-png", stem: "IMG_1", sourceExtension: "png"))
        XCTAssertTrue(FileConversionService.isOutputName("IMG_1-3", stem: "IMG_1", sourceExtension: "png"))
        XCTAssertFalse(FileConversionService.isOutputName("IMG_10", stem: "IMG_1", sourceExtension: "png"))
        XCTAssertFalse(FileConversionService.isOutputName("IMG_1-", stem: "IMG_1", sourceExtension: "png"))
        XCTAssertFalse(FileConversionService.isOutputName("IMG_1-final", stem: "IMG_1", sourceExtension: "png"))
    }

    func testACancelBeforeTheSpawnIsHonoured() throws {
        let job = FileConversionService.ConversionJob()
        job.cancel()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        job.attach(process)
        process.waitUntilExit()
        XCTAssertTrue(job.isCancelled)
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
    }
}

private final class SpawnLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var paths: [String] { lock.lock(); defer { lock.unlock() }; return recorded }
    func record(_ path: String) { lock.lock(); recorded.append(path); lock.unlock() }
}
