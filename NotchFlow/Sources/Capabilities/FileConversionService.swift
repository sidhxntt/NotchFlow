import AppKit
import Foundation

/// Per-file conversion and processing for the File tray.
///
/// Everything runs inside the app on what macOS ships plus the code in
/// `Conversion/`: no command line tools, no downloads and nothing sent
/// anywhere. This file is the part the tray talks to: which jobs are running,
/// how far along they are, how each one ended, and stopping them.
/// `ConversionEngine` does the work and `ConversionOutput` decides where a
/// result may be written.

// MARK: - Outcome

public struct FileConversionOutcome: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// A file was produced.
        case success
        /// Nothing worth keeping came out: an already well-compressed image, a
        /// photo Vision finds no subject in. Not a failure, and saying "failed"
        /// would be a lie.
        case noChange
        case failure
    }

    public let kind: Kind
    public let message: String
    public let outputs: [URL]

    public init(kind: Kind, message: String, outputs: [URL] = []) {
        self.kind = kind
        self.message = message
        self.outputs = outputs
    }
}

// MARK: - The service

@MainActor
public final class FileConversionService: ObservableObject {
    public static let shared = FileConversionService()

    /// Does one action: reads the first file, writes the second, and may return
    /// a note to show beside the result. Tests put their own in.
    typealias Engine = @Sendable (FileConversionAction, URL, URL, ConversionJob) throws -> String?

    /// Job currently running, keyed by the caller's row key.
    @Published public private(set) var running: [String: FileConversionAction] = [:]
    /// How far along each running job is, `0...1`. Absent until there is
    /// something to say.
    @Published public private(set) var progress: [String: Double] = [:]
    /// Last result per row key, cleared on a timer so the tray does not
    /// accumulate stale status.
    @Published public private(set) var outcomes: [String: FileConversionOutcome] = [:]

    /// How long a job may go without any sign of life before the row gives up
    /// on it. Not a budget: an hour of video may take as long as it needs while
    /// frames keep moving.
    public nonisolated static let stallLimit: TimeInterval = 300

    private var clearTasks: [String: Task<Void, Never>] = [:]
    /// The live job per row key, so a removed row can stop its own.
    private var jobs: [String: ConversionJob] = [:]
    private var watchdog: Task<Void, Never>?
    private var terminationObserver: NSObjectProtocol?
    private let engine: Engine

    /// A few at a time. A batch of fifty photos would otherwise decode fifty at
    /// once, and the video encoder has only so many sessions to give.
    private nonisolated static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "app.notchflow.conversion"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 3
        return queue
    }()

    public convenience init() { self.init(engine: Self.standardEngine) }

    init(engine: @escaping Engine) {
        self.engine = engine
        DispatchQueue.global(qos: .utility).async { ConversionJob.removeAbandonedFolders() }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancelAllBeforeQuitting() }
        }
    }

    private nonisolated static let standardEngine: Engine = { action, input, output, job in
        try ConversionEngine.run(action, input: input, output: output, job: job)
    }

    // MARK: Running a job

    public func isRunning(key: String) -> Bool { running[key] != nil }

    /// Run one action against one file. `key` identifies the tray row, so two
    /// rows can convert at once but one row cannot start a second job on top of
    /// its own.
    public func run(_ action: FileConversionAction,
                    on input: URL,
                    key: String,
                    onFinish: (@MainActor ([URL]) -> Void)? = nil) {
        guard running[key] == nil else { return }

        clearTasks[key]?.cancel()
        clearTasks[key] = nil
        outcomes[key] = nil
        running[key] = action

        let job = ConversionJob { [weak self] fraction in
            Task { @MainActor in self?.report(fraction, for: key) }
        }
        jobs[key] = job
        startWatchdog()
        Self.queue.addOperation { [engine] in
            let outcome = Self.execute(action: action, input: input, job: job, engine: engine)
            Task { @MainActor in self.finish(outcome, job: job, key: key, onFinish: onFinish) }
        }
    }

    private func report(_ fraction: Double, for key: String) {
        // Reports hop threads one by one, so a late one must not walk the
        // number back or bring a finished job's number back to life.
        guard running[key] != nil, fraction > progress[key] ?? 0 else { return }
        progress[key] = fraction
    }

    private func finish(_ outcome: FileConversionOutcome, job: ConversionJob, key: String,
                        onFinish: (@MainActor ([URL]) -> Void)?) {
        // A job the watchdog gave up on has already been answered for.
        guard jobs[key] === job else { return }
        jobs[key] = nil
        running[key] = nil
        progress[key] = nil
        // A cancelled job belongs to a row that is gone: nothing to report on
        // it, and its output must not rejoin the tray.
        guard !job.isCancelled else { return }
        publish(outcome, for: key)
        if outcome.kind == .success { onFinish?(outcome.outputs) }
    }

    /// Stops the job running for `key`, if any. The tray calls this when the
    /// row is removed or the tray is cleared mid-conversion: the work stops,
    /// whatever was half-written is deleted, and the finished file never lands
    /// in a tray the user just emptied.
    public func cancel(key: String) {
        jobs[key]?.cancel()
    }

    /// Stops every running job.
    public func cancelAll() {
        jobs.values.forEach { $0.cancel() }
    }

    /// The process is about to end, so the jobs' own cleanup may never run:
    /// their half-written files go now.
    private func cancelAllBeforeQuitting() {
        cancelAll()
        jobs.values.forEach { $0.discardTemporaryItems() }
        ConversionFolders.shared.removeEmptyFolders()
        try? FileManager.default.removeItem(at: ConversionJob.temporaryFolder)
    }

    /// A framework call that never returns cannot be interrupted, but it can be
    /// given up on, so that no row says "Converting…" for ever.
    private func startWatchdog() {
        guard watchdog == nil else { return }
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15 * 1_000_000_000)
                guard let self else { return }
                self.giveUpOnStalledJobs()
                if self.jobs.isEmpty { self.watchdog = nil; return }
            }
        }
    }

    func giveUpOnStalledJobs(now: Date = Date()) {
        for (key, job) in jobs where job.idleTime(now: now) > Self.stallLimit {
            job.cancel()
            jobs[key] = nil
            running[key] = nil
            progress[key] = nil
            publish(FileConversionOutcome(kind: .failure, message: "The conversion got stuck and was stopped"), for: key)
        }
    }

    private func publish(_ outcome: FileConversionOutcome, for key: String) {
        outcomes[key] = outcome
        // A success is confirmation the new file is now in the tray, so it can
        // go quiet quickly. A failure is the only place the reason is written
        // down, so it lingers.
        let linger: UInt64 = outcome.kind == .failure ? 30 : 6
        clearTasks[key] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: linger * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.outcomes[key] = nil
        }
    }

    public func dismissOutcome(key: String) {
        clearTasks[key]?.cancel()
        clearTasks[key] = nil
        outcomes[key] = nil
    }

    // MARK: Execution

    /// Runs one job to its end on the calling thread: a hidden working file in
    /// the output folder, the engine, then a rename into place.
    nonisolated static func execute(action: FileConversionAction,
                                    input: URL,
                                    job: ConversionJob = ConversionJob(),
                                    engine: Engine? = nil) -> FileConversionOutcome {
        defer { job.discardTemporaryItems() }
        do {
            try job.checkpoint()
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: input.path, isDirectory: &isFolder) else {
                throw ConversionError.failed("The file is missing")
            }
            guard !isFolder.boolValue else { throw ConversionError.failed("Folders can't be converted") }

            let folder = FileConversionCatalog.outputDirectory(for: action.tool, input: input)
            try ConversionFolders.shared.enter(folder)
            defer { ConversionFolders.shared.leave(folder) }
            let expected = FileConversionCatalog.expectedOutputURL(for: action, input: input)
            let working = ConversionOutput.workingFile(for: expected)
            job.discardLater(working)
            // Runs before `leave`, so an empty folder really is empty by then.
            defer { try? FileManager.default.removeItem(at: working) }

            let note = try autoreleasepool { try (engine ?? standardEngine)(action, input, working, job) }
            try job.checkpoint()
            let output = try ConversionOutput.place(working, expected: expected, input: input, actionID: action.id)
            let name = output.lastPathComponent
            return FileConversionOutcome(kind: .success, message: note.map { "\(name) (\($0))" } ?? name, outputs: [output])
        } catch {
            if job.isCancelled { return FileConversionOutcome(kind: .failure, message: "Cancelled") }
            if case let .noChange(reason) = error as? ConversionError {
                return FileConversionOutcome(kind: .noChange, message: reason)
            }
            return FileConversionOutcome(kind: .failure, message: ConversionError.describe(error, input: input))
        }
    }
}
