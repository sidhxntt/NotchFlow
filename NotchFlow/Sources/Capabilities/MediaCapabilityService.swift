import AppKit
import Foundation

public enum MediaCommand: Equatable, Sendable {
    case playPause, next, previous
    case seek(TimeInterval)
    case setVolume(Double)
}

@MainActor
public protocol MediaControlling: AnyObject {
    var source: MediaSource { get }
    var state: MediaState { get }
    func refresh() async -> MediaState
    func perform(_ command: MediaCommand) async
}

/// Poll player metadata at the rate users can perceive while a track is active,
/// but do not keep sending Apple events to an idle player every capability tick.
public struct MediaRefreshPolicy: Sendable {
    public let activeInterval: TimeInterval
    public let idleInterval: TimeInterval

    public init(activeInterval: TimeInterval = 1, idleInterval: TimeInterval = 5) {
        self.activeInterval = activeInterval
        self.idleInterval = idleInterval
    }

    public func shouldPoll(lastState: MediaState, lastPolledAt: Date?, now: Date = .now) -> Bool {
        guard let lastPolledAt else { return true }
        let interval = lastState.isActive ? activeInterval : idleInterval
        return max(0, now.timeIntervalSince(lastPolledAt)) >= interval
    }
}

@MainActor
protocol MediaArtworkProviding: AnyObject {
    func artwork(for state: MediaState) -> Data?
}

@MainActor
protocol MediaErrorReporting: AnyObject {
    var mediaError: String? { get }
}

/// The media framework reports artwork independently from the richer direct
/// Spotify/Music metadata. Keep the most recently reported image per source so
/// a harmless title-format difference cannot hide a valid cover.
public struct MediaArtworkCache: Sendable {
    /// Covers above this are not album art — refuse them rather than write
    /// megabytes to the cache directory on every track change.
    public static let maximumArtworkBytes = 4 * 1024 * 1024

    private var artworkBySource: [MediaSource: Data] = [:]

    public init() {}

    public mutating func store(_ artwork: Data, for source: MediaSource) {
        guard !artwork.isEmpty, artwork.count <= Self.maximumArtworkBytes else { return }
        artworkBySource[source] = artwork
    }

    public func artwork(for source: MediaSource) -> Data? {
        artworkBySource[source]
    }

    public var sources: [MediaSource] { Array(artworkBySource.keys) }
}

/// Coordinates direct player controls and system media sessions through NotchFlow's state store.
/// The active audible controller wins unless a caller has explicitly pinned a source.
@MainActor
public final class MediaCapabilityService {
    private var controllers: [any MediaControlling]
    private var pinnedSource: MediaSource?
    public private(set) var state: MediaState = .inactive
    /// A playback command or Automation request can fail while the media state
    /// remains valid. Keep the reason separate so the UI never has to pretend a
    /// blank player means nothing happened.
    public private(set) var mediaError: String?

    public init(controllers: [any MediaControlling]? = nil) {
        if let controllers {
            self.controllers = controllers
        } else {
            var defaults: [any MediaControlling] = [
                AppleScriptMediaController(source: .appleMusic),
                AppleScriptMediaController(source: .spotify)
            ]
            // Keep the system-wide source registered even when a unit-test host
            // has no app bundle. In the real app the resources are present; an
            // unavailable bridge simply reports no track until it is bundled.
            defaults.append(MediaRemoteAdapterController())
            self.controllers = defaults
        }
    }

    public func refresh() async -> MediaState {
        var candidates: [MediaState] = []
        for controller in controllers {
            candidates.append(await controller.refresh())
        }
        candidates += consentPendingStandIns()
        candidates = enrichingArtwork(in: candidates)
        let pin = Self.effectivePin(pinnedSource, isInstalled: Self.isInstalled)
        if let pin, let pinned = candidates.first(where: { $0.source == pin }) {
            state = pinned
        } else {
            let playing = candidates.filter(\.isActive)
            let visible = playing.isEmpty ? candidates.filter(\.hasTrack) : playing
            state = visible.max(by: Self.ranksBelow) ?? .inactive
        }
        mediaError = Self.relevantError(
            errors: controllers.map { ($0.source, ($0 as? any MediaErrorReporting)?.mediaError) },
            pinned: pin,
            shown: state.source)
        return state
    }

    /// The error worth showing. A pinned player is the only one the notch is
    /// reading, so another player's Automation failure would describe the
    /// wrong app. Automatic prefers the shown player's error, then any other.
    static func relevantError(errors: [(MediaSource, String?)],
                              pinned: MediaSource?,
                              shown: MediaSource) -> String? {
        if let pinned {
            return errors.first(where: { $0.0 == pinned })?.1
        }
        return errors.first(where: { $0.0 == shown })?.1
            ?? errors.lazy.compactMap(\.1).first
    }

    /// Which of two candidates the notch should show. A dedicated player only
    /// outranks a browser session while it is actually doing something more
    /// recent than the browser: AppleScript's `current track` stays populated
    /// in Music.app for days after playback stops, so an unconditional
    /// dedicated-wins rule would let a stale Music.app window beat a browser
    /// tab that was playing moments ago and has only just paused. Starting
    /// Spotify (or Music) still hands over the notch immediately, since a
    /// dedicated source that is actually playing always wins. Within the same
    /// rank, or when neither dedicated source is playing, the most recently
    /// audible one wins, as before.
    static func ranksBelow(_ lhs: MediaState, _ rhs: MediaState) -> Bool {
        let lhsDedicated = lhs.source != .nowPlaying
        let rhsDedicated = rhs.source != .nowPlaying
        if lhsDedicated != rhsDedicated {
            let dedicated = lhsDedicated ? lhs : rhs
            let browser = lhsDedicated ? rhs : lhs
            let dedicatedWins = dedicated.isPlaying || dedicated.lastAudibleAt > browser.lastAudibleAt
            return lhsDedicated ? !dedicatedWins : dedicatedWins
        }
        return lhs.lastAudibleAt < rhs.lastAudibleAt
    }

    /// The pin that still means something. A player pinned in Settings and
    /// later uninstalled can never report a track, so honouring the pin would
    /// leave the notch blank while a browser plays. Such a pin falls back to
    /// automatic; it is kept in storage, so reinstalling the player restores it.
    static func effectivePin(_ pinned: MediaSource?, isInstalled: (MediaSource) -> Bool) -> MediaSource? {
        guard let pinned else { return nil }
        guard pinned.applicationBundleIdentifier != nil else { return pinned }
        return isInstalled(pinned) ? pinned : nil
    }

    private static func isInstalled(_ source: MediaSource) -> Bool {
        guard let identifier = source.applicationBundleIdentifier else { return true }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) != nil
    }

    public func select(_ source: MediaSource?) async {
        pinnedSource = source
        _ = await refresh()
    }

    /// The user has reached for media (the Media tab is on screen, or they
    /// opened a player from it): from now on a Music or Spotify poll may raise
    /// macOS's Automation dialog, which is then about what they are looking at.
    public func allowAutomationPrompt() {
        AppleScriptMediaController.mayAskForAutomation = true
    }

    /// Music or Spotify sessions read from the system now-playing stream, for a
    /// player whose own controller is holding off the Automation prompt. Without
    /// these, a player already open at first launch would be invisible until
    /// the user opened the Media tab.
    private func consentPendingStandIns() -> [MediaState] {
        let waiting = Set(controllers.compactMap { controller -> String? in
            guard let player = controller as? AppleScriptMediaController,
                  player.awaitingAutomationConsent else { return nil }
            return player.source.applicationBundleIdentifier
        })
        guard !waiting.isEmpty else { return [] }
        return controllers.compactMap { ($0 as? MediaRemoteAdapterController)?.nativePlayerState }
            .filter { standIn in
                standIn.hasTrack
                    && standIn.originatingApplicationBundleIdentifier.map(waiting.contains) == true
            }
    }

    public func perform(_ command: MediaCommand) async {
        // A stand-in from `consentPendingStandIns` belongs to its player, not to
        // the browser bridge: pressing a control on it is the user action that
        // may now ask for Automation, and the player's controller then reads
        // the real state straight back.
        let standInOwner: (any MediaControlling)? = state.source == .nowPlaying
            ? controllers.first(where: {
                $0 is AppleScriptMediaController
                    && $0.source.applicationBundleIdentifier != nil
                    && $0.source.applicationBundleIdentifier == state.originatingApplicationBundleIdentifier
            })
            : nil
        let target = standInOwner
            ?? controllers.first(where: { $0.source == state.source }) ?? controllers.first
        guard let target else { return }
        await target.perform(command)
        state = enrichingArtwork(in: [await target.refresh()]).first ?? .inactive
        mediaError = (target as? any MediaErrorReporting)?.mediaError
    }

    /// Direct player controls return metadata but not album artwork. Reapply the
    /// adapter's cached artwork on every refresh path, including the immediate
    /// one after pause/play, so the UI never flashes its placeholder.
    private func enrichingArtwork(in candidates: [MediaState]) -> [MediaState] {
        let artworkProviders = controllers.compactMap { $0 as? any MediaArtworkProviding }
        return candidates.map { candidate in
            guard candidate.artworkData == nil,
                  let artwork = artworkProviders.lazy.compactMap({ $0.artwork(for: candidate) }).first else {
                return candidate
            }
            var enriched = candidate
            enriched.artworkData = artwork
            return enriched
        }
    }

    public func launch(_ source: MediaSource) {
        allowAutomationPrompt()
        launch(source.launchTarget)
    }

    /// A system now-playing session belongs to a particular browser. Restore
    /// that app to the foreground instead of opening a generic player shortcut.
    public func launch(_ state: MediaState) {
        allowAutomationPrompt()
        if let identifier = state.originatingApplicationBundleIdentifier,
           let runningApp = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == identifier }) {
            runningApp.activate()
            return
        }
        launch(state.launchTarget)
    }

    private func launch(_ target: MediaLaunchTarget) {
        if let identifier = target.applicationBundleIdentifier,
           let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { _, _ in }
        } else if let url = target.fallbackURL {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Metadata emitted by the MediaRemote adapter for the system's
/// current browser/media session. Native Music and Spotify are filtered by the
/// controller below so they continue to use their richer AppleScript controls.
public struct MediaRemotePayload: Codable, Sendable {
    public let title: String?
    public let artist: String?
    public let album: String?
    public let duration: TimeInterval?
    public let durationMicros: TimeInterval?
    public let elapsedTime: TimeInterval?
    public let elapsedTimeMicros: TimeInterval?
    public let elapsedTimeNow: TimeInterval?
    public let elapsedTimeNowMicros: TimeInterval?
    /// When `elapsedTime` was measured (epoch microseconds, `--micros`). The
    /// stream only emits on a change, so this is what lets the position run on
    /// between payloads.
    public let timestampEpochMicros: TimeInterval?
    public let artworkData: String?
    public let bundleIdentifier: String?
    public let parentApplicationBundleIdentifier: String?
    public let playing: Bool?
    /// From the now-playing info itself. Kept as a second opinion on `playing`:
    /// that flag is a separate "is the now-playing *app* playing" query, which
    /// can report false while a video plays in a helper process.
    public let playbackRate: Double?

    /// Playing by either measure.
    var isPlaying: Bool { playing == true || (playbackRate ?? 0) > 0 }

    /// The playback position at `now`. A stream payload carries the elapsed
    /// time as of its timestamp, and nothing new arrives until the next pause,
    /// seek or track change, so a playing session is advanced by the time since
    /// then at its playback rate. Without a timestamp the reported value stands.
    public func position(at now: Date) -> TimeInterval {
        // In steps: as one chain of `??` this took the compiler seconds to
        // type-check, and the CI machines gave up on it.
        let seconds: Double? = elapsedTimeNow ?? elapsedTime
        let micros: Double? = elapsedTimeNowMicros ?? elapsedTimeMicros
        let reported: TimeInterval = seconds ?? (micros ?? 0) / 1_000_000
        guard isPlaying, elapsedTimeNow == nil, elapsedTimeNowMicros == nil,
              let timestampEpochMicros, timestampEpochMicros.isFinite else { return reported }
        let since = now.timeIntervalSince1970 - timestampEpochMicros / 1_000_000
        guard since.isFinite, since > 0 else { return reported }
        let rate = (playbackRate ?? 0) > 0 ? playbackRate ?? 1 : 1
        return reported + since * rate
    }

    public func mediaState(previous: MediaState, now: Date = .now) -> MediaState {
        guard let title, !title.isEmpty else { return .inactive }
        return MediaState(
            source: .nowPlaying,
            title: title,
            artist: artist ?? "",
            album: album ?? "",
            isPlaying: isPlaying,
            position: position(at: now),
            duration: duration ?? durationMicros.map { $0 / 1_000_000 } ?? 0,
            volume: previous.volume,
            artworkData: artworkData.flatMap { Data(base64Encoded: $0) },
            lastAudibleAt: isPlaying ? .now : previous.lastAudibleAt,
            originatingApplicationBundleIdentifier: originatingBundleIdentifier
        )
    }

    var originatingBundleIdentifier: String? {
        parentApplicationBundleIdentifier ?? bundleIdentifier
    }

    public var artworkSource: MediaSource {
        switch originatingBundleIdentifier {
        case "com.spotify.client": .spotify
        case "com.apple.Music": .appleMusic
        default: .nowPlaying
        }
    }
}

/// `mediaremote-adapter.pl stream` wraps each now-playing update in a data
/// envelope. Keeping this decode separate also lets direct adapter payloads
/// remain accepted for diagnostics and future adapters.
public struct MediaRemoteStreamEnvelope: Decodable, Sendable {
    public let payload: MediaRemotePayload?

    public static func decodePayload(from data: Data) throws -> MediaRemotePayload? {
        if let envelope = try? JSONDecoder().decode(Self.self, from: data) {
            return envelope.payload
        }
        return try JSONDecoder().decode(MediaRemotePayload.self, from: data)
    }
}

/// Decides whether a now-playing helper that exited should be started again.
///
/// A helper that ran for a while and then died (a crash, a stray `pkill`) is
/// restarted. One that dies within seconds of every start cannot run on this
/// system at all, and restarting it every two seconds forever would only burn
/// CPU behind a "reconnecting" line that never resolves.
public struct MediaHelperRestartPolicy: Sendable {
    /// A run shorter than this counts as a failure to start.
    public let minimumHealthyRun: TimeInterval
    /// Consecutive failures to start before giving up.
    public let maximumQuickExits: Int
    public private(set) var quickExits = 0

    public init(minimumHealthyRun: TimeInterval = 10, maximumQuickExits: Int = 5) {
        self.minimumHealthyRun = minimumHealthyRun
        self.maximumQuickExits = maximumQuickExits
    }

    /// Records one exit and answers whether to restart.
    public mutating func recordExit(afterRunning runtime: TimeInterval) -> Bool {
        quickExits = runtime < minimumHealthyRun ? quickExits + 1 : 0
        return quickExits < maximumQuickExits
    }
}

/// Finds now-playing helpers left behind by a NotchFlow run that crashed.
public enum MediaRemoteHelperCleanup {
    /// Pids from `ps -axo pid=,ppid=,command=` output whose parent is launchd
    /// (pid 1, so their app is gone) and whose command line runs the adapter
    /// script named by `marker`.
    public static func orphanedHelperPIDs(inProcessListing listing: String, marker: String) -> [Int32] {
        listing.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count == 3,
                  let pid = Int32(fields[0]), let parent = Int32(fields[1]),
                  parent == 1, pid > 1,
                  fields[2].contains(marker) else { return nil }
            return pid
        }
    }
}

/// The MediaRemote adapter gives us macOS Now Playing sessions,
/// including supported Safari/Chromium web players, without browser-specific
/// scripting. It is intentionally a cache: `refresh()` remains instant while
/// the helper continuously streams new metadata into `state`.
@MainActor
public final class MediaRemoteAdapterController: MediaControlling, MediaArtworkProviding, MediaErrorReporting {
    public let source: MediaSource = .nowPlaying
    public private(set) var state: MediaState = .inactive
    public private(set) var mediaError: String?
    private let scriptURL: URL?
    private let frameworkURL: URL?
    private var process: Process?
    private var lineBuffer = Data()
    /// The payload behind `state`, kept so `refresh()` can advance a playing
    /// session's position between stream events.
    private var statePayload: MediaRemotePayload?
    private var artworkCache = MediaArtworkCache()
    /// False only while tearing down, so a helper exit can be told apart from a
    /// deliberate stop.
    private var wantsStreaming = true
    private var terminationObserver: NSObjectProtocol?
    private var restartPolicy = MediaHelperRestartPolicy()
    /// The latest Music or Spotify session the stream carried. Those normally
    /// belong to their own AppleScript controllers and are left out of `state`;
    /// this copy only stands in while one of them is holding off the Automation
    /// prompt (see `AppleScriptMediaController.awaitingAutomationConsent`).
    private(set) var nativePlayerState: MediaState = .inactive

    public init() {
        scriptURL = Bundle.main.url(forResource: "mediaremote-adapter", withExtension: "pl")
        frameworkURL = Bundle.main.url(forResource: "MediaRemoteAdapter", withExtension: "framework")
        // Spotify and Apple Music covers arrive ONLY on the framework's stream
        // (their own metadata path carries no image), so an in-memory-only cache
        // meant every relaunch showed the placeholder until the next track
        // change. Seed from disk so the cover the app had is the cover it opens
        // with.
        seedArtworkFromDisk()
        if scriptURL != nil, frameworkURL != nil {
            Self.terminateOrphanedHelpers(bundleName: Bundle.main.bundleURL.lastPathComponent)
            beginStreaming()
        }
        // `deinit` never runs at quit — the controller lives as long as the
        // app — so without this every quit left the helper running, reparented
        // to launchd, and each relaunch added another.
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.wantsStreaming = false
                self?.process?.terminate()
            }
        }
    }

    deinit {
        // Terminating alone leaves the handler racing a dead process; clear the
        // respawn intent first so the exit isn't read as a crash.
        wantsStreaming = false
        process?.terminate()
    }

    public func refresh() async -> MediaState {
        guard state.isPlaying, let statePayload else { return state }
        var live = state
        live.position = MediaState.sanitizedTimeline(position: statePayload.position(at: .now),
                                                     duration: state.duration).position
        return live
    }

    func artwork(for state: MediaState) -> Data? {
        artworkCache.artwork(for: state.source)
    }

    public func perform(_ command: MediaCommand) async {
        let arguments: [String]
        switch command {
        case .playPause: arguments = ["send", "2"]
        case .next: arguments = ["send", "4"]
        case .previous: arguments = ["send", "5"]
        case let .seek(position): arguments = ["seek", String(Int64(max(0, position) * 1_000_000))]
        case .setVolume: return // MediaRemote does not expose browser volume control.
        }
        guard let scriptURL, let frameworkURL else {
            mediaError = "Browser media controls are unavailable in this build."
            return
        }
        mediaError = await Task.detached(priority: .userInitiated) {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: MediaRemoteAdapterController.perlPath)
            task.arguments = [scriptURL.path, frameworkURL.path] + arguments
            do {
                try task.run()
                task.waitUntilExit()
                return task.terminationStatus == 0 ? nil : "Couldn't control the browser player."
            } catch {
                return "Couldn't control the browser player: \(error.localizedDescription)"
            }
        }.value
    }

    private func beginStreaming() {
        guard let scriptURL, let frameworkURL else { return }
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: Self.perlPath)
        // `--micros` adds `timestampEpochMicros`, which `refresh()` needs to
        // move a playing browser session's position between events.
        task.arguments = [scriptURL.path, frameworkURL.path, "stream", "--no-diff", "--debounce=250", "--micros"]
        task.standardOutput = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            // Empty data is end of file: the helper exited. A handler left in
            // place is then called again at once, forever, pinning a core.
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            Task { @MainActor [weak self] in
                self?.consume(data)
            }
        }
        // The helper is the app's only window onto the system's now-playing
        // state. If it dies — crash, a stray `pkill`, a framework hiccup —
        // nothing else brings it back, and the media surface stays frozen on its
        // last payload for the rest of the app's life. So it is restarted, with
        // a pause so a helper that cannot start does not spin.
        //
        // A helper that dies straight after every start is a different case: a
        // macOS update removed `/usr/bin/perl` or closed MediaRemote to it.
        // `restartPolicy` stops the loop after a few such exits and leaves a
        // lasting "unavailable" line instead of respawning every two seconds.
        let startedAt = Date()
        task.terminationHandler = { [weak self] _ in
            pipe.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor [weak self] in
                guard let self, wantsStreaming, process === task else { return }
                process = nil
                guard restartPolicy.recordExit(afterRunning: Date().timeIntervalSince(startedAt)) else {
                    self.mediaError = Self.unavailableMessage
                    return
                }
                self.mediaError = Self.reconnectingMessage
                try? await Task.sleep(for: .seconds(2))
                guard wantsStreaming, process == nil else { return }
                beginStreaming()
            }
        }
        guard FileManager.default.isExecutableFile(atPath: Self.perlPath) else {
            pipe.fileHandleForReading.readabilityHandler = nil
            task.terminationHandler = nil
            mediaError = Self.unavailableMessage
            return
        }
        do {
            try task.run()
            process = task
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            task.terminationHandler = nil
            mediaError = "Couldn't start browser now-playing: \(error.localizedDescription)"
        }
    }

    nonisolated static let perlPath = "/usr/bin/perl"
    nonisolated static let reconnectingMessage = "Browser now-playing helper stopped; reconnecting."

    /// Shown in the empty player when the helper cannot run at all. Music and
    /// Spotify are scripted directly, so they keep working without it.
    nonisolated static let unavailableMessage =
        "System Now Playing is unavailable on this version of macOS. Music and Spotify still work."

    /// Ends helpers left behind by an earlier run that crashed or was force
    /// quit. The quit observer above cannot run then, so the helper is
    /// reparented to launchd and keeps streaming into a closed pipe. Only
    /// orphans (parent pid 1) launched from a NotchFlow bundle are signalled; a
    /// second running copy keeps its own helper, and other apps that bundle the
    /// same adapter are never touched.
    private static func terminateOrphanedHelpers(bundleName: String) {
        let marker = "\(bundleName)/Contents/Resources/mediaremote-adapter.pl"
        Task.detached(priority: .utility) {
            let ps = Process()
            ps.executableURL = URL(fileURLWithPath: "/bin/ps")
            ps.arguments = ["-axo", "pid=,ppid=,command="]
            let pipe = Pipe()
            ps.standardOutput = pipe
            ps.standardError = FileHandle.nullDevice
            guard (try? ps.run()) != nil else { return }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            ps.waitUntilExit()
            let listing = String(decoding: data, as: UTF8.self)
            for pid in MediaRemoteHelperCleanup.orphanedHelperPIDs(inProcessListing: listing, marker: marker) {
                kill(pid, SIGTERM)
            }
        }
    }

    private func consume(_ data: Data) {
        // Split raw bytes, not decoded text: a pipe chunk can end inside a
        // multi-byte character of a title, which decoding each chunk alone
        // turned into U+FFFD.
        lineBuffer.append(data)
        while let newline = lineBuffer.firstIndex(of: 0x0A) {
            let line = Data(lineBuffer[lineBuffer.startIndex..<newline])
            lineBuffer.removeSubrange(lineBuffer.startIndex...newline)
            guard let payload = try? MediaRemoteStreamEnvelope.decodePayload(from: line) else { continue }
            // A payload proves the restarted helper is streaming again, so the
            // "reconnecting" line must not outlive the reconnect.
            if mediaError == Self.reconnectingMessage { mediaError = nil }
            let payloadState = payload.mediaState(previous: state)
            // The adapter emits an empty payload when every now-playing session
            // has stopped. It is a state transition, not malformed data: keeping
            // the last populated card here made finished playback look eternal.
            // A track is all it takes. The bundle id is NOT required: video
            // players (the TV app among them) can publish from a helper process
            // the adapter cannot name, and requiring one dropped those sessions
            // entirely — the notch never showed media for them. The id is only
            // needed to hand Music and Spotify to their own controllers below.
            guard payloadState.hasTrack else {
                state = .inactive
                statePayload = nil
                nativePlayerState = .inactive
                continue
            }
            let bundleIdentifier = payload.originatingBundleIdentifier
            if let artwork = payloadState.artworkData, payloadState.hasTrack {
                let source = payload.artworkSource
                let known = artworkCache.artwork(for: source)
                artworkCache.store(artwork, for: source)
                if known != artwork { persistArtwork(artwork, for: source) }
            }
            guard bundleIdentifier != "com.spotify.client", bundleIdentifier != "com.apple.Music" else {
                // Music or Spotify now holds the system session, so whatever the
                // browser was playing no longer owns it and MediaRemote will say
                // nothing more about it. Kept, it stayed "playing" for good and
                // won the card once the player paused.
                state = .inactive
                statePayload = nil
                nativePlayerState = payloadState
                continue
            }
            nativePlayerState = .inactive
            state = payloadState
            statePayload = payload
        }
    }

    // MARK: - Artwork on disk

    /// Caches, not Application Support: a cover is recoverable from the player,
    /// so it belongs where the system may reclaim it.
    private static func artworkDirectory() -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        else { return nil }
        let bundle = Bundle.main.bundleIdentifier ?? "notchflow"
        return caches.appendingPathComponent(bundle, isDirectory: true)
            .appendingPathComponent("media-artwork", isDirectory: true)
    }

    private static func artworkURL(for source: MediaSource) -> URL? {
        artworkDirectory()?.appendingPathComponent("\(source.rawValue).artwork")
    }

    private func persistArtwork(_ data: Data, for source: MediaSource) {
        guard data.count <= MediaArtworkCache.maximumArtworkBytes,
              let directory = Self.artworkDirectory(),
              let url = Self.artworkURL(for: source) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private func seedArtworkFromDisk() {
        for source in MediaSource.allCases {
            guard let url = Self.artworkURL(for: source),
                  let data = try? Data(contentsOf: url) else { continue }
            artworkCache.store(data, for: source)
        }
    }
}

/// AppleScript controls for Spotify and Apple Music.
/// Which apps are open, kept from launch and quit notifications. The player
/// check runs every second for as long as NotchFlow does, and asking the system
/// for its whole list of processes each time was measurable on its own.
@MainActor
private final class RunningApplications {
    static let shared = RunningApplications()
    private var bundleIDs: Set<String>

    private init() {
        bundleIDs = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard let bundleID = app?.bundleIdentifier else { return }
                let isOpen = name == NSWorkspace.didLaunchApplicationNotification
                MainActor.assumeIsolated {
                    if isOpen { RunningApplications.shared.bundleIDs.insert(bundleID) }
                    else { RunningApplications.shared.bundleIDs.remove(bundleID) }
                }
            }
        }
    }

    func contains(_ bundleID: String) -> Bool { bundleIDs.contains(bundleID) }
}

@MainActor
public final class AppleScriptMediaController: MediaControlling, MediaErrorReporting {
    private struct PlaybackSnapshot: Sendable {
        let isPlaying: Bool
        let title: String
        let artist: String
        let album: String
        let position: Double
        let duration: Double
        let volume: Double
    }
    private struct PlaybackResult: Sendable {
        let snapshot: PlaybackSnapshot?
        let error: String?
    }

    public let source: MediaSource
    public private(set) var state: MediaState
    public private(set) var mediaError: String?

    /// The cover for `artworkTrack`, fetched from the player itself. MediaRemote
    /// does not reliably carry artwork for Spotify or Music (a browser session
    /// holding the now-playing slot emits none at all), so waiting on the stream
    /// left these two showing the placeholder. Both apps expose their own art:
    /// Spotify an image URL, Music the raw bytes.
    private var artwork: Data?
    /// The track the cached cover belongs to — "title|album", so the fetch runs
    /// once per track rather than on every one-second refresh.
    private var artworkTrack: String?
    private let session: URLSession
    private let refreshPolicy: MediaRefreshPolicy
    private var lastPolledAt: Date?

    /// Set once the user reaches for media (see
    /// `MediaCapabilityService.allowAutomationPrompt`) or presses a player
    /// control. Until then a player macOS has not yet asked about is not sent
    /// a single Apple event, so a first launch with Spotify or Music open does
    /// not raise the Automation dialog over the intro.
    static var mayAskForAutomation = false
    /// True while this player is open, macOS would have to ask the user before
    /// NotchFlow may script it, and the user has not reached for media yet.
    /// The system now-playing stream stands in meanwhile.
    public private(set) var awaitingAutomationConsent = false
    /// The answer is on record (granted or refused), so TCC need not be asked
    /// again on every poll.
    private var automationDecided = false

    public init(source: MediaSource, session: URLSession = .shared,
                refreshPolicy: MediaRefreshPolicy = .init()) {
        self.source = source
        self.session = session
        self.refreshPolicy = refreshPolicy
        self.state = MediaState(source: source)
    }

    private var isPlayerRunning: Bool {
        let bundleID = source == .spotify ? "com.spotify.client" : "com.apple.Music"
        return RunningApplications.shared.contains(bundleID)
    }

    /// Wraps a `tell` block so it only runs while the player is open.
    ///
    /// A bare `tell application "Music"` LAUNCHES Music when it is closed. The
    /// Swift-side `isPlayerRunning` check runs first, but the script executes
    /// on a background task a moment later, and a player quit in between would
    /// be relaunched by the next one-second poll. `is running` is answered
    /// without launching anything, so the check travels with the work. When the
    /// player is closed the script returns nothing, which every caller already
    /// reads as "no track" or "no artwork".
    nonisolated static func guardedScript(for source: MediaSource, body: String) -> String {
        let appName = source == .spotify ? "Spotify" : "Music"
        return """
        if application "\(appName)" is running then
            tell application "\(appName)"
        \(body)
            end tell
        end if
        """
    }

    nonisolated static func playbackScript(for source: MediaSource) -> String {
        // Spotify reports duration in milliseconds, Music in seconds.
        let duration = source == .spotify ? "(duration of t) / 1000" : "duration of t"
        return guardedScript(for: source, body: """
                try
                    set t to current track
                    return {(player state is playing), name of t, artist of t, album of t, player position, \(duration), sound volume}
                on error errMsg number errNum
                    return {"__notch_error__", errNum, errMsg}
                end try
        """)
    }

    nonisolated static func artworkScript(for source: MediaSource) -> String {
        if source == .spotify {
            return guardedScript(for: source, body: """
                    return artwork url of current track
            """)
        }
        return guardedScript(for: source, body: """
                try
                    return raw data of artwork 1 of current track
                on error
                    return missing value
                end try
        """)
    }

    nonisolated static func commandScript(for source: MediaSource, command: MediaCommand) -> String {
        let action: String = switch command {
        case .playPause: "playpause"
        case .next: "next track"
        case .previous: "previous track"
        case .seek(let time): "set player position to \(max(0, time))"
        case .setVolume(let volume): "set sound volume to \(Int(max(0, min(1, volume)) * 100))"
        }
        return guardedScript(for: source, body: "        \(action)")
    }

    public func refresh() async -> MediaState {
        guard isPlayerRunning else {
            state = MediaState(source: source)
            artwork = nil
            artworkTrack = nil
            lastPolledAt = nil
            awaitingAutomationConsent = false
            // A quit player cannot still be refusing Automation; an error kept
            // from its last run would outlive the app it describes.
            mediaError = nil
            return state
        }
        if !automationDecided {
            let bundleID = source.applicationBundleIdentifier ?? ""
            // Asks TCC without ever showing a dialog; off the UI actor like
            // every other Apple event this controller sends.
            let permission = await Task.detached(priority: .utility) {
                Self.automationPermission(bundleIdentifier: bundleID)
            }.value
            automationDecided = Self.isAutomationDecided(permission)
            awaitingAutomationConsent = !Self.mayPoll(permission: permission,
                                                      mayAsk: Self.mayAskForAutomation)
            if awaitingAutomationConsent {
                state = MediaState(source: source)
                mediaError = nil
                lastPolledAt = nil
                return state
            }
        }
        guard refreshPolicy.shouldPoll(lastState: state, lastPolledAt: lastPolledAt) else {
            return state
        }
        lastPolledAt = .now
        let script = Self.playbackScript(for: source)
        let playerName = source.displayName
        // NSAppleScript performs a synchronous Apple event. It may wait for a
        // busy player or Automation consent, so never run it on the UI actor.
        let result = await Task.detached(priority: .userInitiated) {
            Self.playbackResult(script, playerName: playerName)
        }.value
        // Assign even when nil: any answer other than a -1743 refusal means
        // Automation is allowed now, so an earlier refusal must clear.
        mediaError = result.error
        guard let snapshot = result.snapshot else {
            // A player with no current track reports an AppleScript error. That
            // is an inactive state, not a reason to leave yesterday's song up.
            if result.error == nil { state = MediaState(source: source) }
            return state
        }
        let playing = snapshot.isPlaying
        let title = snapshot.title
        let album = snapshot.album
        await refreshArtwork(title: title, album: album)
        state = MediaState(source: source,
                           title: title,
                           artist: snapshot.artist,
                           album: album,
                           isPlaying: playing,
                           position: snapshot.position,
                           duration: snapshot.duration,
                           volume: snapshot.volume,
                           artworkData: artwork,
                           lastAudibleAt: playing ? .now : state.lastAudibleAt)
        mediaError = nil
        return state
    }

    /// Fetches the cover once per track. A failure caches `nil` for that track
    /// rather than retrying every second — the enrichment path can still fill it
    /// from MediaRemote if the stream happens to carry one.
    private func refreshArtwork(title: String, album: String) async {
        guard !title.isEmpty else {
            artwork = nil
            artworkTrack = nil
            return
        }
        let track = "\(title)|\(album)"
        guard artworkTrack != track else { return }
        artworkTrack = track
        artwork = source == .spotify ? await spotifyArtwork() : await musicArtwork()
    }

    /// Spotify hands out an image URL (`https://i.scdn.co/image/…`), so the cover
    /// is one small download — cached against the track above.
    private func spotifyArtwork() async -> Data? {
        guard isPlayerRunning else { return nil }
        let script = Self.artworkScript(for: .spotify)
        let raw = await Task.detached(priority: .utility) {
            Self.runScalar(script)?.stringValue
        }.value
        guard let raw, let url = URL(string: raw), url.scheme?.hasPrefix("http") == true else { return nil }
        guard let (data, _) = try? await session.data(from: url), !data.isEmpty else { return nil }
        return data.count <= MediaArtworkCache.maximumArtworkBytes ? data : nil
    }

    /// Music keeps the image locally, so its bytes come straight back over the
    /// Apple event — no network at all.
    private func musicArtwork() async -> Data? {
        guard isPlayerRunning else { return nil }
        let script = Self.artworkScript(for: .appleMusic)
        let data = await Task.detached(priority: .utility) {
            Self.runScalar(script)?.data
        }.value
        guard let data, !data.isEmpty else { return nil }
        return data.count <= MediaArtworkCache.maximumArtworkBytes ? data : nil
    }

    public func perform(_ command: MediaCommand) async {
        // Pressing a player control is the user reaching for media.
        Self.mayAskForAutomation = true
        awaitingAutomationConsent = false
        // A card can outlive its player by up to one poll. Pressing a control
        // on it must not reopen an app the user just quit; the card's open
        // action is the deliberate way to launch a player.
        guard isPlayerRunning else {
            lastPolledAt = nil
            return
        }
        let script = Self.commandScript(for: source, command: command)
        let playerName = source.displayName
        let error = await Task.detached(priority: .userInitiated) {
            Self.automationError(from: script, playerName: playerName)
        }.value
        mediaError = error
        // A user action is the one situation in which an idle poll must not
        // wait for its backoff interval before the notch reflects the result.
        lastPolledAt = nil
    }

    /// Whether a poll may run, given TCC's answer for this player. Only an
    /// undecided permission is held back, and only until the user reaches for
    /// media; a granted or refused one polls as before (a refusal is what
    /// surfaces the "Allow NotchFlow to control…" line).
    nonisolated static func mayPoll(permission: OSStatus, mayAsk: Bool) -> Bool {
        permission != OSStatus(errAEEventWouldRequireUserConsent) || mayAsk
    }

    /// Granted or refused: the answer is on record and does not change unless
    /// the user goes to System Settings.
    nonisolated static func isAutomationDecided(_ permission: OSStatus) -> Bool {
        permission == noErr || permission == OSStatus(errAEEventNotPermitted)
    }

    /// TCC's Automation answer for the running player, never asking the user.
    /// `procNotFound` when it quit in the meantime, which polls as usual (the
    /// script's own `is running` guard then sends nothing).
    nonisolated private static func automationPermission(bundleIdentifier: String) -> OSStatus {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first else {
            return OSStatus(procNotFound)
        }
        let target = NSAppleEventDescriptor(processIdentifier: app.processIdentifier)
        return AEDeterminePermissionToAutomateTarget(target.aeDesc,
                                                     AEEventClass(typeWildCard),
                                                     AEEventID(typeWildCard),
                                                     false)
    }

    nonisolated private static func playbackResult(_ source: String, playerName: String) -> PlaybackResult {
        guard let values = run(source) else { return .init(snapshot: nil, error: nil) }
        if values.count == 3, values[0].stringValue == "__notch_error__" {
            let code = Int(values[1].int32Value)
            return .init(snapshot: nil, error: messageForAutomationFailure(code: code, playerName: playerName))
        }
        guard values.count == 7 else { return .init(snapshot: nil, error: nil) }
        return .init(snapshot: PlaybackSnapshot(isPlaying: values[0].booleanValue,
                                                title: values[1].stringValue ?? "",
                                                artist: values[2].stringValue ?? "",
                                                album: values[3].stringValue ?? "",
                                                position: values[4].doubleValue,
                                                duration: values[5].doubleValue,
                                                volume: Double(values[6].int32Value) / 100),
                     error: nil)
    }

    nonisolated private static func automationError(from source: String, playerName: String) -> String? {
        var error: NSDictionary?
        _ = NSAppleScript(source: source)?.executeAndReturnError(&error)
        let code = error?[NSAppleScript.errorNumber] as? Int
        return messageForAutomationFailure(code: code, playerName: playerName)
    }

    /// Only -1743 (Automation refused) is the user's to fix; other script
    /// failures are transient and clear the message.
    nonisolated static func messageForAutomationFailure(code: Int?, playerName: String) -> String? {
        guard code == -1743 else { return nil }
        return "Allow NotchFlow to control \(playerName) in System Settings → Privacy & Security → Automation."
    }

    nonisolated private static func run(_ source: String) -> [NSAppleEventDescriptor]? {
        guard let result = runScalar(source) else { return nil }
        return Self.listItems(from: result)
    }

    /// The raw descriptor, for scripts that answer with ONE value (an artwork URL
    /// string, a blob of image bytes). `listItems` would flatten those to an
    /// empty array — a scalar reports no items.
    nonisolated private static func runScalar(_ source: String) -> NSAppleEventDescriptor? {
        var error: NSDictionary?
        guard let result = NSAppleScript(source: source)?.executeAndReturnError(&error),
              error == nil else { return nil }
        return result
    }

    /// Playback commands return a scalar descriptor (often `null`), whereas a
    /// metadata refresh returns an AppleScript list. Never index a scalar result:
    /// AppKit traps on the invalid one-based index and terminates the app.
    nonisolated static func listItems(from result: NSAppleEventDescriptor) -> [NSAppleEventDescriptor] {
        guard result.numberOfItems > 0 else { return [] }
        return (1...result.numberOfItems).compactMap { result.atIndex($0) }
    }
}
