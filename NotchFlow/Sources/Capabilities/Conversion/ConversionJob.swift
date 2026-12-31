import AVFoundation
import Foundation

/// How a conversion ends when it does not simply produce its file.
enum ConversionError: Error, Equatable {
    case cancelled
    /// The work was done and there is nothing worth keeping: an already
    /// well-compressed image, a photo with no subject in it. Not a failure.
    case noChange(String)
    /// The plain-language reason the row shows.
    case failed(String)
}

/// One running conversion, shared between the main actor (which may cancel it)
/// and the queue that does the work.
///
/// The engines call `checkpoint()` inside every loop, which is both how a
/// cancel is noticed promptly and how the service knows the job is still
/// moving. Work that blocks inside a framework (an `AVAssetWriter`, WebKit)
/// registers with `onCancel` instead, so a cancel reaches in and stops it.
final class ConversionJob: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var handlers: [Int: @Sendable () -> Void] = [:]
    private var nextHandler = 0
    /// Nil until the job has started: waiting in the queue is not being stuck.
    private var lastActivity: Date?
    private var reported = -1.0
    private var temporaryItems: [URL] = []
    private let progress: (@Sendable (Double) -> Void)?

    init(progress: (@Sendable (Double) -> Void)? = nil) {
        self.progress = progress
    }

    var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() {
        let stop = lock.withLock { () -> [@Sendable () -> Void] in
            guard !cancelled else { return [] }
            cancelled = true
            return Array(handlers.values)
        }
        stop.forEach { $0() }
    }

    /// Throws once the job is cancelled, and otherwise marks it as alive.
    func checkpoint() throws {
        let stop = lock.withLock { () -> Bool in
            lastActivity = Date()
            return cancelled
        }
        if stop { throw ConversionError.cancelled }
    }

    /// Runs `body` with `handler` called if the job is cancelled meanwhile (or
    /// at once if it already was).
    func onCancel<T>(_ handler: @escaping @Sendable () -> Void, during body: () throws -> T) rethrows -> T {
        let (token, alreadyCancelled) = lock.withLock { () -> (Int, Bool) in
            nextHandler += 1
            handlers[nextHandler] = handler
            return (nextHandler, cancelled)
        }
        defer { lock.withLock { handlers[token] = nil } }
        if alreadyCancelled { handler() }
        return try body()
    }

    /// Whole-percent progress, `0...1`. Repeated and backward values are
    /// dropped, so a per-frame call costs the interface nothing.
    func report(_ fraction: Double) {
        guard fraction.isFinite else { return }
        let whole = (min(max(fraction, 0), 0.99) * 100).rounded(.down) / 100
        let isNews = lock.withLock { () -> Bool in
            lastActivity = Date()
            guard whole > reported else { return false }
            reported = whole
            return true
        }
        if isNews { progress?(whole) }
    }

    func idleTime(now: Date = Date()) -> TimeInterval {
        lock.withLock { lastActivity }.map { now.timeIntervalSince($0) } ?? 0
    }

    /// Waits for `group`, the lanes feeding an `AVAssetWriter`, and ends them
    /// early on a cancel or a failure.
    ///
    /// Two things the framework is strict about. A writer that has failed may
    /// never call a lane back, and a lane waiting for that call would wait for
    /// ever, so the lanes are ended from here. And a reader or writer must not
    /// be cancelled while another thread is reading from it or appending to it
    /// (it crashes), so the caller does that only after this returns, when
    /// every lane has stopped.
    func wait(for group: DispatchGroup, hasFailed: () -> Bool, stopLanes: @escaping @Sendable () -> Void) {
        onCancel(stopLanes) {
            while group.wait(timeout: .now() + 0.25) == .timedOut {
                if isCancelled || hasFailed() { stopLanes() }
            }
        }
    }

    /// Finishes `writer`, or gives up on it soon after a cancel.
    func finish(_ writer: AVAssetWriter, cancel: @escaping @Sendable () -> Void) {
        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting { finished.signal() }
        onCancel(cancel) {
            var waits = 0
            while finished.wait(timeout: .now() + 0.25) == .timedOut, waits < 20 {
                if isCancelled { waits += 1 }
            }
        }
    }

    // MARK: Files to throw away

    /// Marks a file as scratch: it is deleted when the job ends, and at once
    /// if the app quits before that.
    func discardLater(_ url: URL) {
        lock.withLock { temporaryItems.append(url) }
    }

    func discardTemporaryItems() {
        let items = lock.withLock { () -> [URL] in
            defer { temporaryItems = [] }
            return temporaryItems
        }
        items.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    /// A scratch file in NotchFlow's own temporary folder, already registered
    /// for deletion.
    func temporaryFile(extension pathExtension: String) throws -> URL {
        let folder = Self.temporaryFolder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(pathExtension)
        discardLater(url)
        return url
    }

    private static let temporaryPrefix = "NotchFlowConversions-"

    static var temporaryFolder: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("\(temporaryPrefix)\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    }

    /// Clears what a crash or a forced quit left behind. A folder is named for
    /// the process that made it, so one whose process is gone is nobody's.
    static func removeAbandonedFolders() {
        let parent = FileManager.default.temporaryDirectory
        for name in (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? [] where name.hasPrefix(temporaryPrefix) {
            guard let process = pid_t(name.dropFirst(temporaryPrefix.count)), kill(process, 0) != 0, errno == ESRCH else { continue }
            try? FileManager.default.removeItem(at: parent.appendingPathComponent(name))
        }
    }
}

/// Waits for async framework calls from the conversion queue.
///
/// Conversions run on an operation queue's own threads, never on Swift's
/// cooperative pool, so blocking one here cannot starve other tasks.
func waitForAsync<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
    let done = DispatchSemaphore(value: 0)
    let box = AsyncResultBox<T>()
    Task.detached(priority: .userInitiated) {
        do { box.set(.success(try await work())) } catch { box.set(.failure(error)) }
        done.signal()
    }
    done.wait()
    return try box.take()
}

private final class AsyncResultBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?
    func set(_ value: Result<T, Error>) { lock.withLock { result = value } }
    func take() throws -> T {
        guard let result = lock.withLock({ result }) else { throw ConversionError.failed("Conversion failed") }
        return try result.get()
    }
}

// MARK: - Plain-language reasons

extension ConversionError {
    /// One short sentence for the row, whatever went wrong underneath.
    static func describe(_ error: Error, input: URL) -> String {
        if case let .failed(message) = error as? ConversionError { return message }
        for cause in chain(error) {
            if cause.domain == NSPOSIXErrorDomain {
                switch Int32(cause.code) {
                case ENOSPC, EDQUOT: return "Not enough disk space"
                case EROFS: return "The disk is read-only, so there is nowhere to save the result"
                case EACCES, EPERM: return "No permission to read the file or save beside it"
                case ENOENT: return "The file is missing"
                default: break
                }
            }
            if cause.domain == NSCocoaErrorDomain {
                switch CocoaError.Code(rawValue: cause.code) {
                case .fileWriteOutOfSpace: return "Not enough disk space"
                case .fileWriteVolumeReadOnly: return "The disk is read-only, so there is nowhere to save the result"
                case .fileWriteNoPermission: return "No permission to save beside the original"
                case .fileReadNoPermission: return "No permission to read the file"
                case .fileReadNoSuchFile, .fileNoSuchFile: return "The file is missing"
                default: break
                }
            }
            if let reason = mediaReason(cause) { return reason }
        }
        return "Couldn't convert \(input.lastPathComponent)"
    }

    /// The error and everything it wraps, outermost first.
    private static func chain(_ error: Error) -> [NSError] {
        var result: [NSError] = []
        var next: NSError? = error as NSError
        while let current = next, result.count < 6 {
            result.append(current)
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return result
    }

    private static func mediaReason(_ error: NSError) -> String? {
        guard error.domain == "AVFoundationErrorDomain" else { return nil }
        switch error.code {
        case -11823, -11807: return "Not enough disk space"
        case -11831: return "The file is copy-protected"
        case -11833, -11834: return "macOS can't decode this video's format"
        case -11800, -11821, -11828, -11829, -11849: return "The file is damaged or in a format macOS can't read"
        default: return nil
        }
    }
}
