import Combine
import Foundation

public struct MediaLaunchTarget: Equatable, Sendable {
    public let applicationBundleIdentifier: String?
    public let fallbackURL: URL?

    public init(applicationBundleIdentifier: String?, fallbackURL: URL?) {
        self.applicationBundleIdentifier = applicationBundleIdentifier
        self.fallbackURL = fallbackURL
    }
}

public enum MediaSource: String, CaseIterable, Codable, Sendable {
    case appleMusic
    case spotify
    case nowPlaying
    /// Retained only to decode a preference written by older releases. YouTube
    /// Music runs inside a browser, so it cannot be a distinct system media
    /// source; its playback is covered by `.nowPlaying`.
    case youtubeMusic

    /// Sources the Follow player setting can genuinely pin. Browser sites are
    /// deliberately absent: macOS exposes their active media as one shared
    /// system-wide Now Playing session.
    public static let allCases: [MediaSource] = [.appleMusic, .spotify, .nowPlaying]

    public var displayName: String {
        switch self {
        case .appleMusic: "Apple Music"
        case .spotify: "Spotify"
        case .nowPlaying: "Now Playing"
        case .youtubeMusic: "YouTube Music"
        }
    }

    /// The name in Settings → Media → Follow player. `.nowPlaying` is every
    /// system session except Music and Spotify, which "Now Playing" did not say.
    public var followPlayerLabel: String {
        self == .nowPlaying ? "Browser & other apps" : displayName
    }

    public var applicationBundleIdentifier: String? {
        launchTarget.applicationBundleIdentifier
    }

    public var webLaunchURL: URL? {
        launchTarget.fallbackURL
    }

    public var launchTarget: MediaLaunchTarget {
        switch self {
        case .appleMusic: MediaLaunchTarget(applicationBundleIdentifier: "com.apple.Music", fallbackURL: URL(string: "https://music.apple.com"))
        case .spotify: MediaLaunchTarget(applicationBundleIdentifier: "com.spotify.client", fallbackURL: URL(string: "https://open.spotify.com"))
        case .youtubeMusic: MediaLaunchTarget(applicationBundleIdentifier: nil, fallbackURL: URL(string: "https://music.youtube.com"))
        case .nowPlaying: MediaLaunchTarget(applicationBundleIdentifier: nil, fallbackURL: nil)
        }
    }
}

public struct MediaState: Equatable, Sendable {
    public var source: MediaSource
    public var title: String
    public var artist: String
    public var album: String
    public var isPlaying: Bool
    public var position: TimeInterval
    public var duration: TimeInterval
    public var volume: Double
    public var artworkData: Data?
    public var lastAudibleAt: Date
    /// The app that owns a system now-playing session. Native player states
    /// leave this nil and use their source's ordinary launch target instead.
    public var originatingApplicationBundleIdentifier: String?

    public init(source: MediaSource, title: String = "", artist: String = "", album: String = "", isPlaying: Bool = false, position: TimeInterval = 0, duration: TimeInterval = 0, volume: Double = 0.5, artworkData: Data? = nil, lastAudibleAt: Date = .distantPast, originatingApplicationBundleIdentifier: String? = nil) {
        self.source = source
        self.title = title
        self.artist = artist
        self.album = album
        self.isPlaying = isPlaying
        let timeline = Self.sanitizedTimeline(position: position, duration: duration)
        self.position = timeline.position
        self.duration = timeline.duration
        self.volume = volume.isFinite ? min(max(volume, 0), 1) : 0.5
        self.artworkData = artworkData
        self.lastAudibleAt = lastAudibleAt
        self.originatingApplicationBundleIdentifier = originatingApplicationBundleIdentifier
    }

    /// Longest position kept for a stream with no duration: about 115 days. A
    /// live stream can report hours of elapsed time, but nothing real reaches
    /// this, and a bogus huge value would otherwise trap the `Int` conversion
    /// that formats the time label.
    public static let maximumUnboundedPosition: TimeInterval = 10_000_000

    /// Player times as the UI can safely use them. A live stream reports a
    /// zero or unknown duration, a browser can send a negative or non-finite
    /// value, and a scrub past the end or a fast playback rate can put the
    /// position beyond the duration. Duration becomes 0 (unknown) unless it is
    /// a positive finite number; position becomes finite, non-negative, and no
    /// later than a known duration, so progress always stays within 0…1.
    public static func sanitizedTimeline(position: TimeInterval,
                                         duration: TimeInterval) -> (position: TimeInterval, duration: TimeInterval) {
        let safeDuration = duration.isFinite && duration > 0 ? min(duration, maximumUnboundedPosition) : 0
        var safePosition = position.isFinite && position > 0 ? position : 0
        safePosition = min(safePosition, safeDuration > 0 ? safeDuration : maximumUnboundedPosition)
        return (safePosition, safeDuration)
    }

    /// Fraction played, or nil when the duration is unknown (a live stream).
    public var progress: Double? {
        guard duration > 0 else { return nil }
        return min(max(position / duration, 0), 1)
    }

    public static let inactive = MediaState(source: .nowPlaying)
    public var isActive: Bool { isPlaying && !title.isEmpty }
    public var hasTrack: Bool { !title.isEmpty }
    public var launchTarget: MediaLaunchTarget {
        guard let originatingApplicationBundleIdentifier else { return source.launchTarget }
        return MediaLaunchTarget(applicationBundleIdentifier: originatingApplicationBundleIdentifier,
                                 fallbackURL: source.webLaunchURL)
    }
}

public enum ActivityKind: Equatable, Sendable { case media, download, battery, volume, brightness, webcam }

public enum CapabilityPermission: Equatable, Sendable {
    case unknown, authorized, denied, unavailable
    public var statusText: String {
        switch self {
        case .authorized: "Ready"
        case .denied: "Permission required"
        case .unavailable: "Unavailable"
        case .unknown: "Not configured"
        }
    }
}

public struct SystemActivity: Equatable, Sendable {
    public var kind: ActivityKind
    public var title: String
    public var detail: String
    public var progress: Double?

    public init(kind: ActivityKind, title: String, detail: String = "", progress: Double? = nil) {
        self.kind = kind
        self.title = title
        self.detail = detail
        self.progress = progress
    }
}

public struct NotchActivity: Equatable, Sendable {
    public var kind: ActivityKind
    public var title: String
    public var detail: String
    public var progress: Double?
}

/// What the media capability is allowed to draw, and which player it follows.
public enum MediaPresentationPolicy {
    private static let closedNotchKey = "mediaShowsInClosedNotch"
    private static let preferredSourceKey = "mediaPreferredSource"

    /// Whether a playing track claims one of the resting notch's ears. On by
    /// default. Off leaves media entirely inside the opened panel — the notch
    /// stays blank while music plays, which is the point for anyone who finds a
    /// permanently occupied ear distracting.
    public static var showsInClosedNotch: Bool {
        get { UserDefaults.standard.object(forKey: closedNotchKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: closedNotchKey) }
    }

    /// The player the notch follows, or `nil` for "whichever is playing".
    ///
    /// Pinning matters when two players hold a track at once: Music.app keeps a
    /// `current track` populated for days after playback stops, so a browser tab
    /// and a stale Music window can trade the notch back and forth. Pinning ends
    /// that argument. This is the persistent form of `MediaCapabilityService`'s
    /// `select(_:)`, which until now could only be set for the current launch.
    public static var preferredSource: MediaSource? {
        get {
            UserDefaults.standard.string(forKey: preferredSourceKey)
                .flatMap(MediaSource.init)
                .flatMap { MediaSource.allCases.contains($0) ? $0 : nil }
        }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue.rawValue, forKey: preferredSourceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: preferredSourceKey)
            }
        }
    }
}

/// Keeps one durable way back into the app (SET-02).
///
/// The notch, the hover and the summon shortcut are all ways in, but each can
/// be lost: the shortcut can be cleared, the notch can sit on a closed laptop
/// lid with only an external display in use, a full-screen app can cover it.
/// The Dock icon and the menu-bar icon are the two that cannot, so at least one
/// of them stays shown. Opening the app again from Finder or Spotlight also
/// opens Settings, which covers anyone who hid both in an older build.
public enum AppEntryRoutePolicy {
    /// Whether a combination keeps at least one durable icon.
    public static func keepsDurableRoute(dockIconShown: Bool, menuBarIconShown: Bool) -> Bool {
        dockIconShown || menuBarIconShown
    }

    /// Whether the user may hide the Dock icon now.
    public static func canHideDockIcon(menuBarIconShown: Bool) -> Bool {
        keepsDurableRoute(dockIconShown: false, menuBarIconShown: menuBarIconShown)
    }

    /// Whether the user may hide the menu-bar icon now.
    public static func canHideMenuBarIcon(dockIconShown: Bool) -> Bool {
        keepsDurableRoute(dockIconShown: dockIconShown, menuBarIconShown: false)
    }

    public static let explanation = "Keep the Dock icon or the menu bar icon, so there is always a way back into NotchFlow."
}

/// Keeps short system sessions from flickering the resting notch's media ear
/// (MED-05).
///
/// Anything a browser or app publishes as Now Playing becomes a `.nowPlaying`
/// session: a muted autoplay clip, a video ad, a call tab's ringtone, a short
/// interface sound. Each of those used to claim the ear for a second and drop
/// it again. A system session now has to play for `onsetDelay` before it
/// shows, and a brief gap (`releaseDelay`) does not hide it. Music and Spotify
/// are only ever music, so they show and hide at once.
public struct MediaEarGate: Sendable {
    public let onsetDelay: TimeInterval
    public let releaseDelay: TimeInterval
    private var activeSince: Date?
    private var inactiveSince: Date?
    private var shown = false

    public init(onsetDelay: TimeInterval = 3, releaseDelay: TimeInterval = 2) {
        self.onsetDelay = onsetDelay
        self.releaseDelay = releaseDelay
    }

    /// Feeds one sample and answers whether the ear should show.
    public mutating func observe(_ media: MediaState, at now: Date = Date()) -> Bool {
        let isSystemSession = media.source == .nowPlaying
        if media.isActive {
            inactiveSince = nil
            let since = activeSince ?? now
            activeSince = since
            if !shown, now.timeIntervalSince(since) >= (isSystemSession ? onsetDelay : 0) {
                shown = true
            }
        } else {
            activeSince = nil
            guard shown else { return false }
            let since = inactiveSince ?? now
            inactiveSince = since
            if !isSystemSession || now.timeIntervalSince(since) >= releaseDelay {
                shown = false
                inactiveSince = nil
            }
        }
        return shown
    }
}

public enum NotchCapabilityPresentation {
    public static func supportsCollapsedPreview(_ media: MediaState) -> Bool {
        MediaPresentationPolicy.showsInClosedNotch && media.isActive
    }

    /// The ear decision after `MediaEarGate` has smoothed it.
    public static func supportsCollapsedPreview(_ media: MediaState, gateOpen: Bool) -> Bool {
        MediaPresentationPolicy.showsInClosedNotch && gateOpen && media.hasTrack
    }

    public static func compactTitle(for activity: NotchActivity) -> String {
        activity.detail.isEmpty ? activity.title : "\(activity.title) · \(activity.detail)"
    }

    public static func symbol(for activity: NotchActivity) -> String {
        switch activity.kind {
        case .media: "music.note"
        case .download: "arrow.down.circle"
        case .battery: "battery.75percent"
        case .volume: "speaker.wave.2"
        case .brightness: "sun.max"
        case .webcam: "video"
        }
    }
}

public enum NotchUtilitiesLayout {
    public static let maximumVisibleRows = 3
}

/// Which day the Calendar card lists, and which events belong to it.
///
/// Events are fetched from the start of today and sorted by start, so an
/// ongoing trip or overnight event that began on an earlier day sorts first.
/// Keying the list on that event's start day showed only the events that began
/// then, under that day's label, and hid everything happening today.
public enum CalendarAgendaDay {
    /// The start of the day to list: the earliest unfinished event's day, but
    /// never a day before today.
    public static func day(firstEventStart: Date, now: Date, calendar: Calendar = .current) -> Date {
        max(calendar.startOfDay(for: firstEventStart), calendar.startOfDay(for: now))
    }

    /// Whether an event runs at any point during the day starting at `day`.
    public static func event(start: Date, end: Date, overlapsDayStartingAt day: Date,
                             calendar: Calendar = .current) -> Bool {
        let dayEnd = calendar.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86_400)
        return start < dayEnd && end > day
    }
}

/// The immediate actions shown above the Utilities workspace, in a horizontally
/// scrolling strip. Started as three fixed, equal-width chips; grew a second
/// group (Power, Devices, Shortcuts) that would not fit at equal width, which is
/// what made the strip scroll instead of squeezing. Calculator and Converter sit
/// beside the other everyday tools so they're reachable without scrolling far.
public enum QuickUtilityAction: CaseIterable, Identifiable, Equatable, Sendable {
    case pomodoro
    case quickNote
    case reminder
    case calculator
    case converter
    case power
    case devices
    case clipboard
    case shortcuts

    public var id: String { title }

    public var title: String {
        switch self {
        case .pomodoro: "Pomodoro"
        case .quickNote: "Quick note"
        case .reminder: "Reminder"
        case .calculator: "Calculator"
        case .converter: "Converter"
        case .power: "Power"
        case .devices: "Devices"
        case .clipboard: "Clipboard"
        case .shortcuts: "Shortcuts"
        }
    }

    public var symbolName: String {
        switch self {
        case .pomodoro: "timer"
        case .quickNote: "note.text"
        case .reminder: "checklist"
        case .calculator: "plus.forwardslash.minus"
        case .converter: "arrow.left.arrow.right"
        case .power: "moon.zzz.fill"
        case .devices: "batteryblock.fill"
        case .clipboard: "clipboard.fill"
        case .shortcuts: "bolt.fill"
        }
    }
}

/// Which of the quick-action chips the Utilities strip actually offers.
///
/// Nine chips no longer fit a notch-wide panel without scrolling, and not
/// everyone uses all nine — someone who never runs a Pomodoro is scrolling past
/// it to reach Clipboard every time. Hiding a chip only removes it from the
/// strip; the surface behind it is untouched and still reachable from anywhere
/// else that opens it (a file drop still reveals the File tray).
public enum QuickUtilityStrip {
    private static let defaultsKey = "utilityQuickActionsHidden"

    /// Hidden by raw title, not by index: a future case inserted in the middle of
    /// `QuickUtilityAction` would otherwise silently re-map everyone's choices.
    public static var hidden: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: defaultsKey) }
    }

    public static var visibleActions: [QuickUtilityAction] {
        let hidden = hidden
        let visible = QuickUtilityAction.allCases.filter { !hidden.contains($0.id) }
        // An empty strip is not a state worth allowing: it leaves the Utilities
        // pane with a bare, unexplained gap where the chips were.
        return visible.isEmpty ? QuickUtilityAction.allCases : visible
    }

    public static func isVisible(_ action: QuickUtilityAction) -> Bool {
        visibleActions.contains(action)
    }

    /// Show or hide one chip. Hiding the last visible one is refused rather than
    /// silently corrected, so the settings row's switch can't lie about the result.
    @discardableResult
    public static func setVisible(_ visible: Bool, for action: QuickUtilityAction) -> Bool {
        var next = hidden
        if visible {
            next.remove(action.id)
        } else {
            guard visibleActions.count > 1 else { return false }
            next.insert(action.id)
        }
        hidden = next
        return true
    }
}

public enum UtilityOverlayKind: Equatable, Sendable {
    case pomodoro
    case quickNote
    case reminder
    case calculator
    case converter
    case power
    case devices
    case clipboard
    case shortcuts

    public init?(for action: QuickUtilityAction) {
        switch action {
        case .pomodoro: self = .pomodoro
        case .quickNote: self = .quickNote
        case .reminder: self = .reminder
        case .calculator: self = .calculator
        case .converter: self = .converter
        case .power: self = .power
        case .devices: self = .devices
        case .clipboard: self = .clipboard
        case .shortcuts: self = .shortcuts
        }
    }

    /// The chip that opens this overlay — the inverse of `init(for:)`, so the
    /// strip can show which of its chips is the one currently selected.
    public var action: QuickUtilityAction {
        switch self {
        case .pomodoro: .pomodoro
        case .quickNote: .quickNote
        case .reminder: .reminder
        case .calculator: .calculator
        case .converter: .converter
        case .power: .power
        case .devices: .devices
        case .clipboard: .clipboard
        case .shortcuts: .shortcuts
        }
    }
}

/// Owns the lifetime of an in-notch utility overlay. Keeping this state out of
/// the view means a button press that re-lays the panel out cannot lose the
/// overlay's identity mid-interaction. It does not pin the panel open: the
/// overlay folds when the pointer leaves, like the workspace tabs around it.
@MainActor
public final class UtilityOverlaySession: ObservableObject {
    @Published public private(set) var selection: UtilityOverlayKind?

    public init(selection: UtilityOverlayKind? = nil) {
        self.selection = selection
    }

    public var protectsPanelInteraction: Bool {
        selection != nil
    }

    public func present(_ selection: UtilityOverlayKind) {
        self.selection = selection
    }

    public func dismiss() {
        selection = nil
    }
}

/// A lightweight, immutable focus session. The view owns its lifecycle; this
/// type only makes the duration and countdown deterministic and testable.
public struct PomodoroSession: Equatable, Sendable {
    public static let duration: TimeInterval = 25 * 60
    public let endsAt: Date

    public init(startingAt start: Date, duration: TimeInterval = PomodoroSession.duration) {
        endsAt = start.addingTimeInterval(duration)
    }

    public func remaining(at date: Date) -> TimeInterval {
        max(0, endsAt.timeIntervalSince(date))
    }
}

/// Shared geometry constants for the compact in-notch focus surface.
public enum PomodoroOverlayLayout {
    public static let columnCount = 2
    /// Two weeks per row, so the squares fill the tracker's width instead of
    /// leaving its right half empty.
    public static let activityWeekColumns = 14
    /// Eight weeks in four rows: wide enough to use the panel, short enough to
    /// keep the tracker no taller than the timer controls.
    public static let activityDayCount = 56

    /// A commit-graph shade ramp: the more focus blocks a day holds, the more
    /// solid its square. Returned as the accent's opacity, so an untouched day
    /// (0) is the empty well and four-plus blocks is full accent.
    public static func shade(forSessions sessions: Int) -> Double {
        switch max(0, sessions) {
        case 0: 0
        case 1: 0.32
        case 2: 0.55
        case 3: 0.78
        default: 1
        }
    }
}

public enum PomodoroDurationPresets {
    public static let focus = [10, 15, 20, 25, 30, 45, 60]
    public static let breakTime = [5, 10, 15, 20]

    public static func label(for minutes: Int) -> String {
        "\(minutes) min"
    }

    public static func contains(_ minutes: Int, in presets: [Int]) -> Bool {
        presets.contains(minutes)
    }
}

public enum ShelfSharingLayout {
    public static func pickerRect(for buttonBounds: CGRect) -> CGRect {
        buttonBounds
    }
}

public enum NotchWorkspaceTab: String, CaseIterable, Identifiable, Sendable {
    case chat = "Chat"
    case agent = "Agent"
    case media = "Media"
    case utilities = "Utilities"
    case activityMonitor = "Activity Monitor"
    case aiActivityMonitor = "AI Activity Monitor"

    public var id: String { rawValue }

    /// The glyph the workspace switcher draws for this tab. Lives on the tab
    /// rather than in the switcher's own conditional chain: Activity Monitor is a
    /// first-class tab in companion mode, and a four-deep ternary that ended in
    /// "…otherwise the Utilities grid" silently gave it the wrong icon.
    public var symbolName: String {
        switch self {
        case .chat: "message"
        case .agent: "terminal"
        case .media: "music.note"
        case .utilities: "square.grid.2x2"
        case .activityMonitor: "gauge.with.dots.needle.67percent"
        case .aiActivityMonitor: "sparkles"
        }
    }

    /// The tabs the switcher offers when the agentic layer is turned off. Chat and
    /// Agent are gone, and Activity Monitor stops being an edge toggle beside
    /// Utilities and becomes the third peer.
    public static let companionTabs: [NotchWorkspaceTab] = [.media, .utilities, .activityMonitor]
}

/// The single bridge between NotchFlow services and the UI/agent.
/// Services only publish immutable state here; NotchFlow decides how and where to render it.
@MainActor
public final class NotchCapabilityStore: ObservableObject {
    public static let shared = NotchCapabilityStore()
    private static let agenticModeKey = "agenticModeEnabled"
    @Published public private(set) var media: MediaState = .inactive
    @Published public private(set) var mediaError: String?
    /// Whether playing media has earned the resting notch's ear; see
    /// `MediaEarGate`. Updated on the one-second refresh.
    @Published public private(set) var mediaEarOpen = false
    private var mediaEarGate = MediaEarGate()
    @Published public private(set) var connectedAudioDevice: ConnectedAudioDevice?
    @Published public private(set) var accessoryConnectionEvent: AccessoryConnectionEvent?
    @Published public private(set) var systemActivity: SystemActivity?
    @Published public private(set) var shelfItems: [NotchShelfItem]
    @Published public var workspaceTab: NotchWorkspaceTab = .chat
    /// Agentic mode exposes the inherited Chat and Agent workspaces. Turning it
    /// off leaves NotchFlow as a focused media-and-utilities companion.
    @Published public var agenticModeEnabled: Bool {
        didSet {
            UserDefaults.standard.set(agenticModeEnabled, forKey: Self.agenticModeKey)
            if !agenticModeEnabled,
               workspaceTab == .chat || workspaceTab == .agent || workspaceTab == .aiActivityMonitor {
                workspaceTab = .media
            }
        }
    }
    /// The player the notch follows, or `nil` for whichever is playing. Writes go
    /// straight through to the media service's pin AND to storage, so the choice
    /// survives a relaunch — `MediaCapabilityService.select(_:)` on its own only
    /// held for the current launch.
    @Published public var preferredMediaSource: MediaSource? {
        didSet {
            guard preferredMediaSource != oldValue else { return }
            MediaPresentationPolicy.preferredSource = preferredMediaSource
            applyPreferredMediaSource()
        }
    }
    /// Increments for every file drop, including when Utilities is already
    /// selected. Views use it to reveal the File tray from a utility overlay.
    @Published public private(set) var fileTrayRevealRequest = 0
    private let mediaService: MediaCapabilityService
    private let audioDeviceService: AudioDeviceCapabilityService
    private let persistence: ShelfPersistenceService
    private var accessoryEventExpiresAt: Date?
    private let accessoryEventDuration: TimeInterval = 3
    /// Filters the flap macOS puts the output device through on a removal.
    private var accessorySettler = AccessoryConnectionSettler()

    public init(mediaService: MediaCapabilityService? = nil, persistence: ShelfPersistenceService = .shared) {
        self.mediaService = mediaService ?? MediaCapabilityService()
        self.audioDeviceService = AudioDeviceCapabilityService()
        // Seeded with what is already the output, so AirPods routed before
        // launch (after a login, say) are not announced as a fresh connection:
        // that ear reports something the user just did.
        self.accessorySettler = AccessoryConnectionSettler(settled: audioDeviceService.connectedAirPods())
        self.persistence = persistence
        let storedAgenticMode = UserDefaults.standard.object(forKey: Self.agenticModeKey) as? Bool ?? true
        self.agenticModeEnabled = storedAgenticMode
        // Property initialisation does not run `didSet`, so the stored pin has to
        // be handed to the service explicitly — otherwise a pinned player would
        // only take effect after the user re-picked it.
        self.preferredMediaSource = MediaPresentationPolicy.preferredSource
        var restoredItems = persistence.load()
        let migratedLegacyItems = restoredItems.indices.reduce(into: false) { didMigrate, index in
            if restoredItems[index].restorePreferredTemporaryFilename() {
                didMigrate = true
            }
            // A file renamed or moved since the last launch: keep following it.
            if restoredItems[index].refreshBookmarkIfNeeded() {
                didMigrate = true
            }
        }
        self.shelfItems = restoredItems
        if !storedAgenticMode {
            workspaceTab = .media
        }
        if migratedLegacyItems {
            persistence.save(restoredItems)
        }
        applyPreferredMediaSource()
    }

    private func applyPreferredMediaSource() {
        let source = preferredMediaSource
        Task { [mediaService] in
            await mediaService.select(source)
            self.media = mediaService.state
            self.mediaError = mediaService.mediaError
        }
    }

    public var primaryActivity: NotchActivity? {
        if media.isActive {
            return NotchActivity(kind: .media, title: media.title, detail: media.artist, progress: media.progress)
        }
        guard let systemActivity else { return nil }
        return NotchActivity(kind: systemActivity.kind, title: systemActivity.title, detail: systemActivity.detail, progress: systemActivity.progress)
    }

    public func revealFileTray() {
        workspaceTab = .utilities
        fileTrayRevealRequest &+= 1
    }

    /// True from the moment a file drag nears the notch until it is released, so
    /// the open island can show one large drop target below the screen's top
    /// edge. A drag held at that edge is macOS's own gesture for Mission
    /// Control, and the notch sits right on it.
    @Published public private(set) var incomingFileDrag = false

    public func beginIncomingFileDrag(composingAgentTask: Bool = false) {
        incomingFileDrag = true
        prepareForIncomingFileDrop(composingAgentTask: composingAgentTask)
    }

    public func endIncomingFileDrag() {
        incomingFileDrag = false
    }

    /// A file is hovering the notch. Select its destination before the user
    /// releases, so the open animation reveals the File Tray rather than the
    /// last workspace they happened to use.
    ///
    /// While an agent task is being written, a dropped folder becomes its
    /// project instead, so the Chat tab stays forward with the compose and its
    /// folder chip, where the new folder shows. Switching to the tray there
    /// hid the one sign that the drop had set the project (UAT-12). A file
    /// that is not a folder still lands in the tray, which comes forward once
    /// it has been dropped.
    public func prepareForIncomingFileDrop(composingAgentTask: Bool = false) {
        if composingAgentTask {
            workspaceTab = .chat
        } else {
            revealFileTray()
        }
    }

    public func apply(_ state: MediaState) { media = state }
    public func apply(_ activity: SystemActivity?) { systemActivity = activity }

    public func refresh() async {
        media = await mediaService.refresh()
        mediaError = mediaService.mediaError
        let earOpen = mediaEarGate.observe(media)
        if earOpen != mediaEarOpen { mediaEarOpen = earOpen }
        if let event = accessorySettler.observe(audioDeviceService.connectedAirPods()) {
            accessoryConnectionEvent = event
            accessoryEventExpiresAt = Date().addingTimeInterval(accessoryEventDuration)
        } else if let accessoryEventExpiresAt, Date() >= accessoryEventExpiresAt {
            accessoryConnectionEvent = nil
            self.accessoryEventExpiresAt = nil
        }
        connectedAudioDevice = accessorySettler.device
    }

    /// See `MediaCapabilityService.allowAutomationPrompt`.
    public func allowMediaAutomationPrompt() {
        mediaService.allowAutomationPrompt()
    }

    public func performMedia(_ command: MediaCommand) async {
        await mediaService.perform(command)
        media = mediaService.state
        mediaError = mediaService.mediaError
    }

    public func launchMedia(_ source: MediaSource) {
        mediaService.launch(source)
    }

    public func launchMedia(_ media: MediaState) {
        mediaService.launch(media)
    }

    public func addShelfItem(url: URL) throws {
        guard url.isFileURL else { throw CocoaError(.fileNoSuchFile) }
        try addShelfItems([.file(url: url)])
    }

    public func addShelfItems(_ items: [NotchShelfItem]) throws {
        var seenKeys = Set(shelfItems.map(\.identityKey))
        let newItems = items.filter { seenKeys.insert($0.identityKey).inserted }
        shelfItems.insert(contentsOf: newItems, at: 0)
        persistence.save(shelfItems)
    }

    public func ingest(_ items: [NotchShelfItem]) {
        try? addShelfItems(items)
    }

    public func shouldAddToShelf(url: URL, target: ShelfDropTarget) -> Bool {
        guard target == .chatNotch else { return true }
        var isDirectory: ObjCBool = false
        return !(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue)
    }

    /// Empty the File tray. Temporary files (a drag-out that Notch staged itself)
    /// are deleted from disk as well, exactly as removing them one at a time does
    /// — anything else would leave orphans in the staging directory.
    public func clearShelf() {
        for item in shelfItems {
            // A conversion still running on a row the user threw away stops
            // and cleans up after itself (TRY-11); its output must not
            // reappear in the emptied tray.
            FileConversionService.shared.cancel(key: item.id.uuidString)
            if item.isTemporary, let url = item.url { TemporaryShelfStorage.remove(url) }
        }
        shelfItems.removeAll()
        persistence.save(shelfItems)
    }

    /// Deletes staged copies no tray row refers to any more. A removed
    /// temporary row keeps its file for `TemporaryShelfStorage.removalGracePeriod`
    /// so an app still reading it is not cut off, and a quit inside that window
    /// leaves the file behind; this catches it at the next launch. Called by
    /// the app only, never by tests, because it acts on the real tray folder.
    public func sweepStagedFiles() {
        guard persistence.storedItemsAreReadable else { return }
        let referenced = shelfItems.compactMap { item -> URL? in
            guard case .file = item.kind else { return nil }
            return item.url
        }
        DispatchQueue.global(qos: .utility).async {
            TemporaryShelfStorage.sweepUnreferenced(keeping: referenced)
        }
    }

    public func removeShelfItem(id: UUID) {
        guard let item = shelfItems.first(where: { $0.id == id }) else { return }
        FileConversionService.shared.cancel(key: id.uuidString)
        if item.isTemporary, let url = item.url { TemporaryShelfStorage.remove(url) }
        shelfItems.removeAll { $0.id == id }
        persistence.save(shelfItems)
    }
}

/// Whether a folder is too broad to hand to a coding agent without a second
/// look. An agent run can read and change everything under its folder, and some
/// engines execute commands there without asking, so "my whole home folder" or
/// "an entire volume" gets one explicit confirmation before launch. Pure, so
/// the list is enforced by tests rather than by reading the launch path.
public enum AgentFolderRisk: Equatable, Sendable {
    case none
    /// The folder is unusually broad; the associated text names it for the alert.
    case broad(String)
    /// The folder lives in a sync client's tree; the associated text names the
    /// service. Every file an agent writes there (build output, dependency
    /// folders, a mistaken deletion) is uploaded and mirrored to the user's other
    /// devices as it happens, which is a different risk from "too broad".
    case cloudSynced(String)

    public static func assess(
        _ folder: URL,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> AgentFolderRisk {
        let path = folder.standardizedFileURL.path
        let homePath = home.standardizedFileURL.path
        if path == "/" { return .broad("the whole disk") }
        if path == homePath { return .broad("your entire home folder") }
        let systemRoots: Set<String> = [
            "/Users", "/System", "/Library", "/Applications", "/Volumes",
            "/private", "/usr", "/etc", "/var", "/bin", "/sbin", "/opt", "/tmp"
        ]
        if systemRoots.contains(path) { return .broad("a system folder") }
        for child in ["Desktop", "Documents", "Downloads", "Library"]
        where path == homePath + "/" + child {
            return .broad("your whole \(child) folder")
        }
        // Checked before the Library rule below, so a project inside
        // `~/Library/CloudStorage` is named for the service it syncs with.
        if let service = cloudService(for: path, homePath: homePath) {
            return .cloudSynced(service)
        }
        if path.hasPrefix(homePath + "/Library/") { return .broad("a folder inside your Library") }
        // `/Volumes/<name>` is the root of an external or network volume.
        let parts = path.split(separator: "/")
        if parts.count == 2, parts[0] == "Volumes" { return .broad("an entire volume") }
        return .none
    }

    /// The sync service whose tree holds `path`, or nil. Covers the File
    /// Provider locations macOS uses today (`~/Library/CloudStorage`, iCloud's
    /// `~/Library/Mobile Documents`) and the classic folders sync clients still
    /// create directly in the home folder (`~/Dropbox`, `~/Google Drive`,
    /// `~/OneDrive - Company`, `~/Box`), plus Google Drive's old volume mount.
    static func cloudService(for path: String, homePath: String) -> String? {
        func firstComponent(after prefix: String) -> String? {
            guard path.hasPrefix(prefix) else { return nil }
            let rest = path.dropFirst(prefix.count)
            guard let name = rest.split(separator: "/").first, !name.isEmpty else { return nil }
            return String(name)
        }
        if let provider = firstComponent(after: homePath + "/Library/CloudStorage/") {
            // Folders there are named `<Provider>-<account>`, e.g.
            // `GoogleDrive-me@example.com` or `OneDrive-Personal`.
            let known: [(prefix: String, name: String)] = [
                ("Dropbox", "Dropbox"), ("GoogleDrive", "Google Drive"),
                ("OneDrive", "OneDrive"), ("Box", "Box"), ("iCloud", "iCloud Drive")
            ]
            return known.first { provider.hasPrefix($0.prefix) }?.name ?? "cloud storage"
        }
        if path == homePath + "/Library/Mobile Documents"
            || path.hasPrefix(homePath + "/Library/Mobile Documents/") {
            return "iCloud Drive"
        }
        if let top = firstComponent(after: homePath + "/") {
            if top == "Dropbox" || top.hasPrefix("Dropbox (") { return "Dropbox" }
            if top == "Google Drive" || top.hasPrefix("Google Drive ") { return "Google Drive" }
            if top == "OneDrive" || top.hasPrefix("OneDrive ") || top.hasPrefix("OneDrive-") {
                return "OneDrive"
            }
            if top == "Box" || top == "Box Sync" || top == "Box Drive" { return "Box" }
            if top == "iCloud Drive" || top.hasPrefix("iCloud Drive ") { return "iCloud Drive" }
        }
        if path == "/Volumes/GoogleDrive" || path.hasPrefix("/Volumes/GoogleDrive/") {
            return "Google Drive"
        }
        return nil
    }

    /// Whether two agent folders share files: the same folder, or one inside
    /// the other. Two runs there can overwrite each other's edits and collide
    /// on the repository's git lock, so starting the second one asks first.
    public static func overlaps(_ a: URL, _ b: URL) -> Bool {
        let p = a.standardizedFileURL.path
        let q = b.standardizedFileURL.path
        if p == q { return true }
        func contains(_ outer: String, _ inner: String) -> Bool {
            inner.hasPrefix(outer.hasSuffix("/") ? outer : outer + "/")
        }
        return contains(p, q) || contains(q, p)
    }
}

/// Explanations added to an agent run's failure reason when the raw text alone
/// leaves the user stuck. Pure, so the matching is pinned by tests.
public enum AgentFailureHint {
    /// The System Settings pane that grants folder access.
    public static let filesAndFoldersSettingsURL =
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!

    /// macOS attributes an agent CLI's file access to NotchFlow, so a folder
    /// under Desktop, Documents, Downloads, iCloud Drive, a cloud provider or
    /// another volume fails with "Operation not permitted" once that prompt was
    /// declined. The bare error says nothing about where to fix it. Elsewhere
    /// the same words usually come from the engine's own sandbox, so no hint is
    /// added there.
    public static func privacyHint(
        reason: String, folder: URL,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        let lowered = reason.lowercased()
        guard lowered.contains("operation not permitted")
            || lowered.contains("eperm") else { return nil }
        guard isPrivacyProtected(folder, home: home) else { return nil }
        return "macOS blocked access to this folder. Allow NotchFlow in System Settings > Privacy & Security > Files and Folders (or Full Disk Access), then send a follow-up."
    }

    /// The one stderr line worth showing as a failed run's reason. Usually the
    /// last line, but argument parsers end a usage error with boilerplate
    /// ("For more information, try '--help'.", a "Usage:" synopsis), so after
    /// a CLI update renames a flag the card used to show only that. Then the
    /// last line that names the error wins.
    public static func stderrReason(_ stderr: String) -> String {
        let lines = stderr.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let last = lines.last else { return "" }
        let lowered = last.lowercased()
        let boilerplate = lowered.hasPrefix("for more information")
            || lowered.hasPrefix("usage:")
            || lowered.hasPrefix("run with --help")
            || lowered.hasPrefix("try '") || lowered.hasPrefix("try \"")
            || (lowered.contains("--help") && !lowered.contains("error"))
        guard boilerplate else { return last }
        return lines.last(where: {
            let l = $0.lowercased()
            return l.hasPrefix("error") || l.contains("error:")
                || l.contains("unknown option") || l.contains("unexpected argument")
        }) ?? last
    }

    /// Whether macOS asks before an app reads `folder`: the user folders it
    /// protects, iCloud Drive and File Provider storage, and other volumes.
    public static func isPrivacyProtected(
        _ folder: URL,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let path = folder.standardizedFileURL.path
        let homePath = home.standardizedFileURL.path
        let protected = ["Desktop", "Documents", "Downloads",
                         "Library/Mobile Documents", "Library/CloudStorage"]
        for child in protected {
            let root = homePath + "/" + child
            if path == root || path.hasPrefix(root + "/") { return true }
        }
        return path.hasPrefix("/Volumes/")
    }
}
