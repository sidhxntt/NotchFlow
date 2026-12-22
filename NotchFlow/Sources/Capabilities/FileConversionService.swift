import AppKit
import Foundation

/// Per-file conversion and processing for the File tray, driven by the user's
/// own `my_media_automations` CLI (`auto`).
///
/// The CLI is four standalone tools behind one launcher — `auto <tool> <path>
/// <args…>` — and every one of them falls back to `@clack/prompts` when the
/// arguments it wants are absent. A GUI spawn has no TTY, so a missing argument
/// is not a prompt the user can answer, it is a process that never exits. Every
/// action modelled here therefore carries **all** of its arguments, including
/// the ones that are optional at a terminal:
///
///  - `convert … gif` also passes fps and width (`argv[4]`, `argv[5]`) — the
///    tool prompts unless it has *both*.
///  - `image … svg` also passes the SVG mode (`argv[4]`), and only ever `embed`:
///    the three tracing modes need `vtracer` on PATH, which is not a dependency
///    of the package.
///  - `bg … <background>` also passes the subject mode (`argv[4]`).
///
/// This file lives in `NotchCapabilities`, which cannot see `ShellEnvironment`
/// (that is in the app target). The two things a spawn needs from it — finding
/// `auto` on the user's *login-shell* PATH, and a child environment that can
/// resolve `node` for the shebang — arrive through `FileConversionShell`,
/// injected once by the UI. See `NotchShelfView.configureFileConversions()`.

// MARK: - Actions

/// One entry in a tray row's dropdown: a tool, the arguments that drive it
/// non-interactively, and what the produced file will be called.
public struct FileConversionAction: Identifiable, Hashable, Sendable {

    public enum Tool: String, Hashable, Sendable, CaseIterable {
        case convert, image, bg, compress

        /// The subfolder each tool creates *beside the input file*. Verified by
        /// running all four once in /tmp — they do not agree, so this cannot be
        /// assumed from `convert`'s behaviour alone.
        public var outputFolder: String {
            switch self {
            case .convert, .image: return "converted"
            case .bg: return "no-bg"
            case .compress: return "compressed"
            }
        }

        /// Menu section heading. Two tools share one heading on purpose: from the
        /// user's side `convert` and `image` are both "turn this into that", and
        /// which binary does it is an implementation detail.
        public var sectionTitle: String {
            switch self {
            case .convert, .image: return "Convert to"
            case .bg: return "Remove background"
            case .compress: return "Compress"
            }
        }

        /// Present participle for the running row, e.g. "Converting to PDF…".
        public var progressVerb: String {
            switch self {
            case .convert, .image: return "Converting to"
            case .bg: return "Removing background"
            case .compress: return "Compressing"
            }
        }
    }

    public let tool: Tool
    /// `argv[3]` — the target format, background or mode.
    public let argument: String
    /// `argv[4…]` — everything the tool would otherwise stop and ask for.
    public let extraArguments: [String]
    /// What the menu item says.
    public let label: String
    /// Extension of the file the tool writes. `nil` means "whatever the input
    /// was", which is what `compress` does — it re-encodes into the same
    /// container.
    public let outputExtension: String?

    public init(tool: Tool,
                argument: String,
                extraArguments: [String] = [],
                label: String,
                outputExtension: String?) {
        self.tool = tool
        self.argument = argument
        self.extraArguments = extraArguments
        self.label = label
        self.outputExtension = outputExtension
    }

    public var id: String {
        ([tool.rawValue, argument] + extraArguments).joined(separator: ":")
    }

    /// The full argument vector, minus the binary itself.
    public func arguments(input: URL) -> [String] {
        [tool.rawValue, input.path, argument] + extraArguments
    }
}

// MARK: - The catalog (pure)

/// Extension → available actions. No I/O, no CLI, no state: this is the part
/// worth pinning with tests, and `FileConversionServiceTests` does.
public enum FileConversionCatalog {

    // MARK: Source tables, mirrored from the CLI

    /// `src/convert/formats.ts` — `MATRIX`.
    static let convertMatrix: [String: [String]] = [
        "md": ["docx", "pdf", "html"],
        "markdown": ["docx", "pdf", "html"],
        "docx": ["md", "pdf", "html"],
        "html": ["pdf", "md", "docx"],
        "htm": ["pdf", "md", "docx"],
        "csv": ["json", "yaml", "xlsx"],
        "json": ["csv", "yaml", "xlsx"],
        "yaml": ["json", "csv", "xlsx"],
        "yml": ["json", "csv", "xlsx"],
        "xlsx": ["csv", "json", "yaml"],
        "mp4": ["gif", "mp3"],
        "mov": ["gif", "mp3"],
        "mkv": ["gif", "mp3"],
        "webm": ["gif", "mp3"],
        "avi": ["gif", "mp3"],
        "m4v": ["gif", "mp3"],
        "wav": ["mp3"],
        "m4a": ["mp3"],
        "aac": ["mp3"],
        "flac": ["mp3"],
        "ogg": ["mp3"],
        "mp3": ["wav"],
    ]

    /// `src/image/formats.ts` — `IMAGE_EXTENSIONS`.
    static let imageSources: Set<String> = [
        "heic", "heif", "jpg", "jpeg", "jpe", "png", "webp", "gif", "bmp", "tif",
        "tiff", "avif", "jp2", "j2k", "ico", "psd", "svg", "dng", "cr2", "nef",
        "arw", "raf", "orf", "rw2",
    ]

    /// `src/image/formats.ts` — `VIDEO_EXTENSIONS`. The image tool's one video
    /// trick is remuxing to MP4, and it ignores `argv[3]` entirely on that path.
    static let imageVideoSources: Set<String> = [
        "mov", "qt", "mp4", "m4v", "avi", "mkv", "webm", "wmv", "flv", "mpg",
        "mpeg", "m2v", "3gp", "3g2", "mts", "m2ts", "ts", "ogv", "vob", "asf",
        "divx",
    ]

    /// `IMAGE_TARGETS` minus `jpg`: the CLI's own `dedupeTargets` treats `jpeg`
    /// and `jpg` as one encoder, so offering both is two menu items that write
    /// the same bytes.
    static let imageTargets = ["png", "jpeg", "webp", "svg"]

    /// `src/bg/formats.ts` — `IMAGE_EXTENSIONS`. Narrower than the image tool's:
    /// Vision goes through ImageIO, so no RAW and no PSD.
    static let backgroundSources: Set<String> = [
        "heic", "heif", "jpg", "jpeg", "jpe", "png", "webp", "tif", "tiff",
        "bmp", "gif", "avif", "jp2",
    ]

    /// `src/compress/formats.ts`.
    static let compressImageSources: Set<String> = [
        "jpg", "jpeg", "jpe", "png", "webp", "tif", "tiff", "avif",
    ]

    static let compressVideoSources: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "webm", "avi", "wmv", "flv", "mpg", "mpeg",
        "3gp", "mts", "m2ts", "ts",
    ]

    /// `src/compress/formats.ts` — `MODES`.
    static let compressModes = [
        ("normal", "Normal", "visually lossless"),
        ("super", "Super", "caps images at 2560px, video at 1080p"),
        ("ultra", "Ultra", "smallest, 1600px / 720p30"),
    ]

    /// `src/bg/formats.ts` — `OUTPUT_MODES`, minus `custom` (which needs a hex
    /// colour the menu has nowhere to ask for). Output is always PNG.
    static let backgroundModes = [
        ("transparent", "Transparent"),
        ("white", "White"),
        ("black", "Black"),
    ]

    // MARK: Naming

    /// The CLI collapses these pairs before deciding whether a conversion is a
    /// no-op, and so do we — `.htm → html` and `.yml → yaml` are re-writes, not
    /// conversions, and they should not be in the menu.
    static func normalized(_ format: String) -> String {
        switch format.lowercased() {
        case "markdown": return "md"
        case "htm": return "html"
        case "yml": return "yaml"
        case "jpg": return "jpeg"
        default: return format.lowercased()
        }
    }

    /// Menu wording for a target format. The extension is the honest label for
    /// most of these; the two that are jargon get spelled out.
    static func targetLabel(_ target: String) -> String {
        switch target {
        case "md": return "Markdown"
        case "xlsx": return "Excel"
        case "svg": return "SVG"
        case "webp": return "WebP"
        default: return target.uppercased()
        }
    }

    // MARK: The mapping

    public static func actions(for url: URL) -> [FileConversionAction] {
        actions(forExtension: url.pathExtension)
    }

    /// Everything the four tools can do with a file of this extension.
    ///
    /// Case-insensitive, tolerant of a leading dot, and never offers a
    /// conversion to the format the file is already in. An extension no tool
    /// recognises returns `[]`, and the row then shows no dropdown at all.
    public static func actions(forExtension rawExtension: String) -> [FileConversionAction] {
        let ext = rawExtension
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
            .drop(while: { $0 == "." })
        let source = String(ext)
        guard !source.isEmpty else { return [] }
        let selfFormat = normalized(source)

        var actions: [FileConversionAction] = []

        // 1. convert — documents, data, video, audio.
        for target in convertMatrix[source] ?? [] where normalized(target) != selfFormat {
            // GIF is the one target with follow-up questions. 15fps/640px is the
            // CLI's own default pair, and passing both is what keeps it silent.
            let extras = target == "gif" ? ["15", "640"] : []
            actions.append(FileConversionAction(
                tool: .convert,
                argument: target,
                extraArguments: extras,
                label: targetLabel(target),
                outputExtension: target))
        }

        // 2. image — raster conversion, plus the video → MP4 remux.
        if imageSources.contains(source) {
            for target in imageTargets where normalized(target) != selfFormat {
                // `embed` is the only SVG mode that works out of the box; the
                // traces need `cargo install vtracer`.
                let extras = target == "svg" ? ["embed"] : []
                let label = target == "svg" ? "SVG (embedded)" : targetLabel(target)
                actions.append(FileConversionAction(
                    tool: .image,
                    argument: target,
                    extraArguments: extras,
                    label: label,
                    outputExtension: target))
            }
        } else if imageVideoSources.contains(source), source != "mp4" {
            actions.append(FileConversionAction(
                tool: .image,
                argument: "mp4",
                label: "MP4",
                outputExtension: "mp4"))
        }

        // 3. bg — Vision background removal. Always PNG out.
        if backgroundSources.contains(source) {
            for (mode, label) in backgroundModes {
                actions.append(FileConversionAction(
                    tool: .bg,
                    argument: mode,
                    // Without argv[4] the tool stops and asks which subjects to
                    // keep. `all` is its own default.
                    extraArguments: ["all"],
                    label: label,
                    outputExtension: "png"))
            }
        }

        // 4. compress — same container, fewer bytes.
        if compressImageSources.contains(source) || compressVideoSources.contains(source) {
            for (mode, label, _) in compressModes {
                actions.append(FileConversionAction(
                    tool: .compress,
                    argument: mode,
                    label: label,
                    outputExtension: nil))
            }
        }

        return actions
    }

    // MARK: Where the output lands

    /// The folder a tool writes into for a given input: `<input dir>/<tool
    /// folder>/`.
    public static func outputDirectory(for tool: FileConversionAction.Tool, input: URL) -> URL {
        input.deletingLastPathComponent()
            .appendingPathComponent(tool.outputFolder, isDirectory: true)
    }

    /// The path a tool will write, assuming no name collision. The tools do
    /// disambiguate collisions (`-jpg`, `-1` suffixes), which is why the
    /// service falls back to scanning the folder rather than trusting this
    /// alone — but it is right in the overwhelmingly common case.
    public static func expectedOutputURL(for action: FileConversionAction, input: URL) -> URL {
        let dir = outputDirectory(for: action.tool, input: input)
        let base = input.deletingPathExtension().lastPathComponent
        switch action.tool {
        case .convert, .image:
            return dir.appendingPathComponent(base)
                .appendingPathExtension(action.outputExtension ?? input.pathExtension)
        case .bg:
            // The background is baked into the name so the variants never
            // overwrite each other.
            return dir.appendingPathComponent("\(base)-\(action.argument)")
                .appendingPathExtension("png")
        case .compress:
            return dir.appendingPathComponent("\(base)-\(action.argument)")
                .appendingPathExtension(input.pathExtension.lowercased())
        }
    }
}

// MARK: - Outcome

public struct FileConversionOutcome: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// At least one file was produced.
        case success
        /// The tool ran and exited cleanly but wrote nothing — an already
        /// well-compressed image, a photo Vision finds no subject in. Not a
        /// failure, and saying "failed" would be a lie.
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

// MARK: - Shell injection

/// The two things a spawn needs from the app target's `ShellEnvironment`.
///
/// Passed in rather than imported because this file compiles as part of the
/// `NotchCapabilities` library, which `ShellEnvironment` is not in. The closures
/// are `@Sendable`; the `Process` one is *called* on the background queue that
/// runs the job, so no `Process` ever crosses an isolation boundary.
public struct FileConversionShell: Sendable {
    public let which: @Sendable ([String]) -> String?
    public let makeProcess: @Sendable (String, [String], URL?) -> Process

    public init(which: @escaping @Sendable ([String]) -> String?,
                makeProcess: @escaping @Sendable (String, [String], URL?) -> Process) {
        self.which = which
        self.makeProcess = makeProcess
    }
}

// MARK: - The service

@MainActor
public final class FileConversionService: ObservableObject {
    public static let shared = FileConversionService()

    public enum Availability: Equatable, Sendable {
        /// Not probed yet — the tray shows nothing rather than flashing an
        /// affordance that may be about to disappear.
        case unknown
        case available(String)
        case missing
    }

    @Published public private(set) var availability: Availability = .unknown
    /// Job currently running, keyed by the caller's row key.
    @Published public private(set) var running: [String: FileConversionAction] = [:]
    /// Last result per row key, cleared on a timer so the tray does not
    /// accumulate stale status.
    @Published public private(set) var outcomes: [String: FileConversionOutcome] = [:]

    /// Generous on purpose: a two-minute 4K clip going to GIF is a real thing
    /// someone will drop in the tray, and killing it at 60s would look broken.
    /// The point of the ceiling is that a wedged process cannot hang the row
    /// forever, not that it enforces a budget.
    public nonisolated static let timeout: TimeInterval = 300

    /// The launcher exposes two identical binaries; either will do.
    /// The specific name is tried first: `auto` is a name other tools also
    /// install (the npm release tool among them), so a binary found under
    /// either name is executed only once `isMediaAutomationsLauncher` has
    /// proved, from the files on disk alone, that it belongs to the package.
    nonisolated static let binaryNames = ["my_media_automations", "auto"]

    /// The npm package name the launcher must belong to.
    nonisolated static let packageName = "my_media_automations"

    private var shell: FileConversionShell?
    private var probing = false
    private var lastProbe: Date?
    private var clearTasks: [String: Task<Void, Never>] = [:]
    /// The live process handle per row key, so a removed row can stop its job.
    private var jobs: [String: ConversionJob] = [:]
    private var terminationObserver: NSObjectProtocol?

    public init() {
        // The tools run as children of the launcher, so quitting NotchFlow
        // would otherwise leave a long ffmpeg job running, reparented to
        // launchd, writing a file nobody will collect.
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancelAll() }
        }
    }

    // MARK: Availability

    /// Wire up the shell and resolve `auto` off the main thread. Safe to call
    /// from `.task` on every appearance: once the CLI is found it is never
    /// probed again, and while it is missing it is probed again at most every
    /// `reprobeInterval`, so a user who installs it after launch (as the tray's
    /// own note tells them to) gets conversions on the next tray appearance
    /// instead of after a relaunch.
    public func prepare(shell: FileConversionShell, now: Date = Date()) {
        if self.shell == nil { self.shell = shell }
        guard !probing, Self.shouldProbe(availability, lastProbe: lastProbe, now: now) else { return }
        probing = true
        lastProbe = now
        Task.detached(priority: .utility) { [shell] in
            let resolved = Self.locateBinary(shell: shell)
            await MainActor.run {
                self.probing = false
                self.availability = resolved.map { .available($0) } ?? .missing
            }
        }
    }

    /// How long a `.missing` result stands before the next appearance probes
    /// again. A probe is a login-shell PATH lookup plus one short spawn.
    public nonisolated static let reprobeInterval: TimeInterval = 30

    nonisolated static func shouldProbe(_ availability: Availability, lastProbe: Date?, now: Date) -> Bool {
        switch availability {
        case .unknown: return true
        case .available: return false
        case .missing:
            guard let lastProbe else { return true }
            return now.timeIntervalSince(lastProbe) >= reprobeInterval
        }
    }

    public var resolvedBinary: String? {
        if case let .available(path) = availability { return path }
        return nil
    }

    /// Find the launcher on the user's login-shell PATH, prove from disk that
    /// it is the package's own, and only then prove it actually runs.
    ///
    /// The launcher has no `--version`, and running it bare opens its
    /// interactive menu, so the smoke test asks for a tool that cannot exist
    /// (see `probe`). The identity check comes first because the probe executes
    /// the file: a foreign `auto` must be turned away before that.
    nonisolated static func locateBinary(shell: FileConversionShell) -> String? {
        for name in binaryNames {
            guard let path = shell.which([name]), isMediaAutomationsLauncher(at: path) else { continue }
            if probe(path, shell: shell) { return path }
        }
        return nil
    }

    /// Whether the file at `path` is the Media Automations launcher, decided
    /// without running it.
    ///
    /// npm, `npm link`, bun and yarn install a bin as a symlink into the
    /// package (`bin/auto -> ../lib/node_modules/my_media_automations/dist/index.js`,
    /// and `npm link` adds a second symlink to the source folder). The symlinks
    /// are resolved, then the folders above the script are searched for the
    /// nearest `package.json` that has a name; that name must be the package's.
    /// pnpm and Volta install a small shell shim instead of a symlink, so a
    /// short text file that names the package's own folder is accepted too.
    /// Anything else, such as another tool's `auto`, is never executed.
    nonisolated static func isMediaAutomationsLauncher(at path: String) -> Bool {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        var directory = resolved.deletingLastPathComponent()
        for _ in 0..<8 {
            let manifest = directory.appendingPathComponent("package.json")
            if let data = try? Data(contentsOf: manifest),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let name = json["name"] as? String {
                return name == packageName
            }
            let parent = directory.deletingLastPathComponent()
            guard parent.path != directory.path else { break }
            directory = parent
        }
        return isPackageShim(at: resolved)
    }

    /// A pnpm or Volta shim: a small text script that execs the package's own
    /// entry point, named by its `node_modules/<package>/` path.
    nonisolated private static func isPackageShim(at url: URL) -> Bool {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              size <= 64 * 1024,
              let data = try? Data(contentsOf: url),
              data.prefix(2) == Data("#!".utf8),
              let text = String(data: data, encoding: .utf8) else { return false }
        return text.contains("node_modules/\(packageName)/")
    }

    /// Runs the launcher with a tool name that cannot exist. The real launcher
    /// answers `Unknown tool "…"` and exits 1 in about 200 ms; a broken shim
    /// does neither.
    nonisolated private static func probe(_ path: String, shell: FileConversionShell) -> Bool {
        let process = shell.makeProcess(path, ["__notchflow_probe__"], nil)
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: watchdog)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        let text = String(data: data, encoding: .utf8) ?? ""
        return text.contains("Unknown tool")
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
        guard let shell, let binary = resolvedBinary else {
            publish(FileConversionOutcome(kind: .failure,
                                          message: "Media Automations CLI not found"),
                    for: key)
            return
        }

        clearTasks[key]?.cancel()
        clearTasks[key] = nil
        outcomes[key] = nil
        running[key] = action

        let job = ConversionJob()
        jobs[key] = job
        Task.detached(priority: .userInitiated) { [shell, binary] in
            let outcome = Self.execute(action: action, input: input, binary: binary, shell: shell, job: job)
            await MainActor.run {
                if self.jobs[key] === job { self.jobs[key] = nil }
                self.running[key] = nil
                // A cancelled job belongs to a row that is gone: nothing to
                // report on it, and its output must not rejoin the tray.
                guard !job.isCancelled else { return }
                self.publish(outcome, for: key)
                if outcome.kind == .success { onFinish?(outcome.outputs) }
            }
        }
    }

    /// Stops the job running for `key`, if any. The tray calls this when the
    /// row is removed or the tray is cleared mid-conversion: the process is
    /// terminated, whatever it had half-written is deleted, and the finished
    /// file never lands in a tray the user just emptied.
    public func cancel(key: String) {
        jobs[key]?.cancel()
    }

    /// Stops every running job (the app is quitting).
    public func cancelAll() {
        jobs.values.forEach { $0.cancel() }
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

    /// Spawn, wait (bounded), then work out what was written. Runs entirely off
    /// the main thread.
    nonisolated static func execute(action: FileConversionAction,
                                    input: URL,
                                    binary: String,
                                    shell: FileConversionShell,
                                    job: ConversionJob = ConversionJob()) -> FileConversionOutcome {
        guard FileManager.default.fileExists(atPath: input.path) else {
            return FileConversionOutcome(kind: .failure, message: "File is missing")
        }

        // Anchored just before the spawn: everything the tool writes lands after
        // this, which is how a fresh output is told from one left by an earlier
        // run. A second of slack absorbs filesystem timestamp granularity.
        let startedAt = Date().addingTimeInterval(-1)
        // Whether the tool's output folder was already there, so a folder this
        // run created only to leave a partial file in can be removed with it.
        let outputDirectory = FileConversionCatalog.outputDirectory(for: action.tool, input: input)
        let outputDirectoryExisted = FileManager.default.fileExists(atPath: outputDirectory.path)
        // The tools re-run a conversion over their own earlier output when the
        // source has changed since. If that re-run then fails half way, the
        // earlier good result would be gone, so it is cloned aside first and
        // put back unless the run succeeds.
        let expectedOutput = FileConversionCatalog.expectedOutputURL(for: action, input: input)
        let backup = backUpExistingOutput(expectedOutput)
        defer { settleBackup(backup, for: expectedOutput) }

        let process = shell.makeProcess(binary, action.arguments(input: input),
                                        input.deletingLastPathComponent())
        let pipe = Pipe()
        // One pipe for both streams: a separate stderr pipe nobody drains is a
        // deadlock waiting for a chatty ffmpeg run to fill its buffer.
        process.standardOutput = pipe
        process.standardError = pipe
        // The tools fall back to interactive prompts whenever an argument is
        // missing. With no TTY that is an unkillable wait, so stdin is closed
        // from the start — a prompt then dies instead of hanging.
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return FileConversionOutcome(kind: .failure,
                                         message: "Could not start the CLI: \(error.localizedDescription)")
        }
        job.attach(process)

        // The launcher runs each tool as its own child (and the tool runs
        // ffmpeg as its child), all sharing this pipe. Signalling the
        // launcher's pid alone kills only the launcher: the read below would
        // then wait for the tool to finish anyway. So every stop goes to the
        // whole process tree (see `ConversionJob.signal`).
        let timedOut = TimeoutFlag()
        let watchdog = DispatchWorkItem {
            timedOut.trip()
            job.signal(SIGTERM)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        // SIGTERM is a request. A node process wedged in a native ffmpeg call
        // can ignore it, and then the row would still never finish.
        let executioner = DispatchWorkItem { job.signal(SIGKILL) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout + 10, execute: executioner)

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        job.finish()
        watchdog.cancel()
        executioner.cancel()

        let output = String(data: data, encoding: .utf8) ?? ""

        // A run that was stopped, or that failed, may have left a half-written
        // file (ffmpeg writes its output as it goes; a full disk stops it
        // mid-file). Nothing written by this run is kept then, and the output
        // folder goes too if this run created it.
        let discardPartialOutputs = {
            discardOutputs(for: action, input: input, since: startedAt,
                           removingEmptyFolder: !outputDirectoryExisted)
        }

        if job.isCancelled {
            discardPartialOutputs()
            return FileConversionOutcome(kind: .failure, message: "Cancelled")
        }
        if timedOut.tripped {
            discardPartialOutputs()
            return FileConversionOutcome(
                kind: .failure,
                message: "Timed out after \(Int(timeout / 60)) min")
        }

        // The launcher exits 0 even when the single job inside it failed — it
        // counts failures and reports them in its own summary rather than in
        // the status code — and the ffmpeg engines never delete what they
        // half-wrote. So a clean exit is trusted only with a clean transcript:
        // a job marked ❌ (a malformed JSON, a missing ffmpeg, a full disk) is
        // a failure even when a file sits at the expected path, and that file
        // is a partial one.
        guard process.terminationStatus == 0, !output.contains("❌") else {
            discardPartialOutputs()
            return FileConversionOutcome(kind: .failure,
                                         message: summarize(output) ?? "Conversion failed")
        }

        let outputs = locateOutputs(for: action, input: input, since: startedAt)
        guard !outputs.isEmpty else {
            // Clean exit, clean transcript, nothing written: a deliberate no-op
            // (compress binning a result that saved <5%, bg skipping an image
            // Vision finds no subject in, both marked ⏭).
            return FileConversionOutcome(kind: .noChange,
                                         message: summarize(output) ?? "Nothing to do")
        }
        return FileConversionOutcome(kind: .success,
                                     message: outputs.count == 1
                                        ? outputs[0].lastPathComponent
                                        : "\(outputs.count) files",
                                     outputs: outputs)
    }

    /// What the run actually produced.
    ///
    /// The predicted path first, because that is what happens almost always
    /// (including on a re-run, where the tool skips the work and leaves the
    /// earlier file in place — still the right thing to put in the tray). The
    /// folder scan is the fallback for the tools' collision suffixes, where a
    /// second source sharing a basename becomes `name-jpg.webp` or `name-1.webp`.
    nonisolated static func locateOutputs(for action: FileConversionAction,
                                          input: URL,
                                          since: Date) -> [URL] {
        let expected = FileConversionCatalog.expectedOutputURL(for: action, input: input)
        if FileManager.default.fileExists(atPath: expected.path) { return [expected] }
        return freshOutputs(for: action, input: input, since: since)
    }

    /// Clones an existing output aside as a hidden file in the same folder
    /// (the folder scan skips hidden files). APFS makes this a clone, not a
    /// second copy of the bytes. Nil when there is nothing to protect.
    nonisolated static func backUpExistingOutput(_ output: URL) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: output.path) else { return nil }
        let backup = output.deletingLastPathComponent()
            .appendingPathComponent(".\(output.lastPathComponent).notchflow-previous")
        try? fm.removeItem(at: backup)
        return (try? fm.copyItem(at: output, to: backup)) != nil ? backup : nil
    }

    /// Puts the earlier output back if this run left none in its place (it
    /// failed, was cancelled or timed out, and its partial file was
    /// discarded), and otherwise drops the clone.
    nonisolated static func settleBackup(_ backup: URL?, for output: URL) {
        guard let backup else { return }
        let fm = FileManager.default
        if fm.fileExists(atPath: output.path) {
            try? fm.removeItem(at: backup)
        } else {
            try? fm.moveItem(at: backup, to: output)
        }
    }

    /// Deletes every file this run wrote (see `freshOutputs`), and the output
    /// folder when `removingEmptyFolder` is set and nothing else is left in it.
    /// A file from an earlier run is older than `since` and is never touched.
    nonisolated static func discardOutputs(for action: FileConversionAction,
                                           input: URL,
                                           since: Date,
                                           removingEmptyFolder: Bool) {
        let fm = FileManager.default
        for url in freshOutputs(for: action, input: input, since: since) {
            try? fm.removeItem(at: url)
        }
        let dir = FileConversionCatalog.outputDirectory(for: action.tool, input: input)
        if removingEmptyFolder, (try? fm.contentsOfDirectory(atPath: dir.path))?.isEmpty == true {
            try? fm.removeItem(at: dir)
        }
    }

    /// Files in the tool's output folder that match the expected name (or one
    /// of its collision variants) and were modified at or after `since`.
    nonisolated static func freshOutputs(for action: FileConversionAction,
                                         input: URL,
                                         since: Date) -> [URL] {
        let expected = FileConversionCatalog.expectedOutputURL(for: action, input: input)
        let fm = FileManager.default
        let dir = FileConversionCatalog.outputDirectory(for: action.tool, input: input)
        guard let entries = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles])
        else { return [] }

        let wantedExtension = expected.pathExtension.lowercased()
        let stem = expected.deletingPathExtension().lastPathComponent
        let sourceExtension = input.pathExtension.lowercased()

        return entries
            .filter { $0.pathExtension.lowercased() == wantedExtension }
            .filter { isOutputName($0.deletingPathExtension().lastPathComponent,
                                   stem: stem, sourceExtension: sourceExtension) }
            .filter { url in
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey,
                                                               .isRegularFileKey])
                guard values?.isRegularFile == true else { return false }
                guard let modified = values?.contentModificationDate else { return false }
                return modified >= since
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Whether a file stem in the output folder is this job's output: the
    /// expected stem itself, or one of the two collision forms the tools use
    /// (`<stem>-<source ext>` for a second source sharing the basename, then
    /// `<stem>-<n>`). A bare prefix match would also take `IMG_10` and `IMG_11`
    /// as outputs of `IMG_1`, and discarding a cancelled `IMG_1` job would
    /// delete its batch siblings' finished files.
    nonisolated static func isOutputName(_ name: String, stem: String, sourceExtension: String) -> Bool {
        if name == stem { return true }
        guard name.hasPrefix(stem + "-") else { return false }
        let suffix = name.dropFirst(stem.count + 1)
        if !sourceExtension.isEmpty, suffix.lowercased() == sourceExtension { return true }
        return !suffix.isEmpty && suffix.allSatisfy { ("0"..."9").contains($0) }
    }

    /// One short, honest line out of the CLI's box-drawn transcript.
    ///
    /// Clack's spinner redraws in place (cursor-left and erase, no newline),
    /// so those sequences are read as line breaks before any escape is
    /// stripped; otherwise every spinner frame glues onto the failure line.
    /// Then, in order of preference: the reason the tool logged (`■`) after
    /// its last `❌` line, a Node `Error:` line from a crash, the `❌` line
    /// itself, and finally the last thing it said that has any words in it
    /// (a crash dump ends on a lone `}`). Clack's frame characters are
    /// stripped, so the tray shows a sentence rather than a fragment of a box.
    nonisolated static func summarize(_ output: String) -> String? {
        let frame = CharacterSet(charactersIn: "│┌└├─╮╯◇◆◒◐◓◑○●▲ \t")
        let lines = output
            .replacingOccurrences(of: "\u{1B}\\[[0-9]*[DGJK]",
                                  with: "\n",
                                  options: .regularExpression)
            .replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[a-zA-Z]",
                                  with: "",
                                  options: .regularExpression)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: frame) }
            .filter { line in line.unicodeScalars.contains { CharacterSet.letters.contains($0) } }
        guard !lines.isEmpty else { return nil }

        let lastFailure = lines.lastIndex { $0.contains("❌") }
        let reason = lastFailure.flatMap { index in
            lines[(index + 1)...].first { $0.hasPrefix("■") }
        }
        let chosen = reason
            ?? lines.last { $0.contains("Error:") }
            ?? lastFailure.map { lines[$0] }
            ?? lines[lines.count - 1]
        let cleaned = chosen
            .replacingOccurrences(of: "❌", with: "")
            .replacingOccurrences(of: "■", with: "")
            // A crash prints `Error: Error: EACCES: …`; the code is the news.
            .replacingOccurrences(of: "^\\s*(Error:\\s*)+", with: "", options: .regularExpression)
            // Clack's spinner leaves its elapsed timer glued to the end of the
            // line it stops on ("… -> .csv [0s]"), which is noise once the run
            // is over.
            .replacingOccurrences(of: "\\s*\\[[0-9]+[a-z]?(\\s+[0-9]+[a-z])*\\]$",
                                  with: "",
                                  options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(120))
    }

    /// One running conversion, shared between the main actor (which may cancel
    /// it) and the background queue that waits on its process.
    ///
    /// Stopping a job signals its whole process tree: the launcher, the tool it
    /// spawned and the ffmpeg under that. Every process seen in the tree is
    /// remembered, because once the launcher dies its children are reparented
    /// to launchd and can no longer be found by walking down from it; a
    /// remembered process is signalled again only while it is provably the
    /// same one (same pid and start time).
    final class ConversionJob: @unchecked Sendable {
        /// How long a cancelled tree gets to exit on SIGTERM before SIGKILL.
        static let cancelGrace: TimeInterval = 5

        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false
        private var finished = false
        private var seen: [ProcessTree.Entry] = []

        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

        /// Records the started process. A cancel that arrived before the spawn
        /// finished is honoured here, so the job cannot slip past it.
        func attach(_ process: Process) {
            lock.lock()
            self.process = process
            let stopNow = cancelled
            lock.unlock()
            if stopNow { stopAfterCancel() }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let attached = process != nil
            lock.unlock()
            if attached { stopAfterCancel() }
        }

        /// The job's output has been read to the end: every process that held
        /// the pipe is gone, and nothing more may be signalled.
        func finish() {
            lock.lock(); finished = true; lock.unlock()
        }

        /// Sends `signal` to the job's process and everything under it.
        func signal(_ signal: Int32) {
            lock.lock()
            defer { lock.unlock() }
            guard !finished, let process else { return }
            let root = process.processIdentifier
            if process.isRunning {
                for entry in ProcessTree.entries(under: root)
                where !seen.contains(where: { $0.pid == entry.pid }) {
                    seen.append(entry)
                }
            }
            // Deepest first (the tree is collected breadth first), so ffmpeg
            // stops before the tool that would report on it.
            for entry in seen.reversed() where ProcessTree.isAlive(entry) {
                kill(entry.pid, signal)
            }
            if process.isRunning { kill(root, signal) }
        }

        private func stopAfterCancel() {
            signal(SIGTERM)
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.cancelGrace) { [self] in
                signal(SIGKILL)
            }
        }
    }

    /// The descendants of a process, read from the kernel's process table.
    enum ProcessTree {
        struct Entry: Equatable {
            let pid: pid_t
            let startSeconds: Int
            let startMicroseconds: Int32
        }

        /// Every descendant of `root` (not `root` itself), breadth first.
        static func entries(under root: pid_t) -> [Entry] {
            let table = processTable()
            var children: [pid_t: [Entry]] = [:]
            for info in table {
                let start = info.kp_proc.p_un.__p_starttime
                children[info.kp_eproc.e_ppid, default: []].append(
                    Entry(pid: info.kp_proc.p_pid,
                          startSeconds: start.tv_sec,
                          startMicroseconds: start.tv_usec))
            }
            var result: [Entry] = []
            var queue: [pid_t] = [root]
            var visited: Set<pid_t> = [root]
            while !queue.isEmpty {
                let parent = queue.removeFirst()
                for child in children[parent] ?? [] where visited.insert(child.pid).inserted {
                    result.append(child)
                    queue.append(child.pid)
                }
            }
            return result
        }

        /// Whether `entry` is still running as the same process: a pid that
        /// was reused since must never be signalled.
        static func isAlive(_ entry: Entry) -> Bool {
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.stride
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, entry.pid]
            guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0,
                  info.kp_proc.p_pid == entry.pid else { return false }
            let start = info.kp_proc.p_un.__p_starttime
            return start.tv_sec == entry.startSeconds && start.tv_usec == entry.startMicroseconds
        }

        private static func processTable() -> [kinfo_proc] {
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
            var size = 0
            guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
            // Headroom for processes started between the two calls.
            let capacity = size / MemoryLayout<kinfo_proc>.stride + 32
            var table = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
            size = capacity * MemoryLayout<kinfo_proc>.stride
            guard sysctl(&mib, u_int(mib.count), &table, &size, nil, 0) == 0 else { return [] }
            return Array(table.prefix(size / MemoryLayout<kinfo_proc>.stride))
        }
    }

    /// Set from the watchdog queue, read after the wait — needs a lock, however
    /// briefly it is contended.
    private final class TimeoutFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var tripped: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func trip() { lock.lock(); value = true; lock.unlock() }
    }
}
