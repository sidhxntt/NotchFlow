import AppKit
import Combine
import Foundation

/// AppKit adapter for the pure `ClipboardHistoryStore`. Capture is explicitly
/// opt-in, stays in-process, and never sends clipboard contents off-device.
@MainActor
public final class ClipboardHistoryService: ObservableObject {
    public static let shared = ClipboardHistoryService()

    public static let enabledDefaultsKey = "utilityClipboardHistoryEnabled"
    public static let limitDefaultsKey = "utilityClipboardHistoryLimit"

    @Published public var isEnabled: Bool {
        didSet {
            if persistsPreferences {
                UserDefaults.standard.set(isEnabled, forKey: Self.enabledDefaultsKey)
            }
            if !isEnabled { timer?.invalidate(); timer = nil; pausedReason = nil }
            else { beginObservingIfNeeded() }
        }
    }
    @Published public private(set) var items: [ClipboardHistoryItem] = []
    /// Why capture is not recording new copies even though it is switched on,
    /// or nil while it records normally. Set from the system's pasteboard
    /// privacy setting (macOS 15.4 and later), so the overlay can say why.
    @Published public private(set) var pausedReason: String?

    public var limit: Int {
        didSet {
            limit = max(1, limit)
            if persistsPreferences { UserDefaults.standard.set(limit, forKey: Self.limitDefaultsKey) }
            store.limit = limit
            refreshItems()
        }
    }

    public var itemToRestore: ClipboardContent? { items.first?.content }

    private var store: ClipboardHistoryStore
    private var timer: Timer?
    private var lastChangeCount: Int
    private let persistsPreferences: Bool
    /// Where pinned text is kept between launches, or nil to keep pins in
    /// memory only (tests).
    private let pinsURL: URL?
    private let privacy: PasteboardPrivacyGate
    /// The clipboard this history follows: the system one, or a private one in tests.
    private let pasteboard: NSPasteboard

    /// `~/Library/Application Support/NotchFlow/ClipboardPins.json`.
    public static var defaultPinsURL: URL? {
        AppSupportPaths.appDirectory?.appendingPathComponent("ClipboardPins.json")
    }

    public init(isEnabled: Bool? = nil, limit: Int? = nil, persistsPreferences: Bool = true,
                pinsURL: URL? = nil, privacy: PasteboardPrivacyGate? = nil,
                pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
        self.persistsPreferences = persistsPreferences
        self.pinsURL = pinsURL ?? (persistsPreferences ? Self.defaultPinsURL : nil)
        self.privacy = privacy ?? .shared
        let storedLimit = UserDefaults.standard.object(forKey: Self.limitDefaultsKey) as? Int ?? 20
        self.limit = max(1, limit ?? storedLimit)
        self.isEnabled = isEnabled ?? (UserDefaults.standard.object(forKey: Self.enabledDefaultsKey) as? Bool ?? false)
        store = ClipboardHistoryStore(limit: self.limit)
        lastChangeCount = pasteboard.changeCount
        loadPins()
        if self.isEnabled { beginObservingIfNeeded() }
    }

    public func record(_ content: ClipboardContent, sourceBundleID: String? = nil) {
        guard isEnabled else { return }
        store.record(content, sourceBundleID: sourceBundleID)
        refreshItems()
    }

    public func remove(_ item: ClipboardHistoryItem) {
        store.remove(id: item.id)
        refreshItems()
        if item.isPinned { savePins() }
    }

    /// How many entries `clearUnpinned()` would remove right now.
    public var unpinnedCount: Int { items.filter { !$0.isPinned }.count }

    /// The one "Clear" the Clipboard card and Settings share. Pins are kept on
    /// purpose, so a one-click clear with no confirmation never takes them; the
    /// system clipboard itself is left alone. Whatever it holds at this moment
    /// was copied before the clear, so a copy the half-second timer has not
    /// picked up yet must not refill the emptied list a beat later.
    public func clearUnpinned() {
        store.removeUnpinned()
        refreshItems()
        ignoreCurrentPasteboardContents()
    }

    /// Treat what is on the clipboard now as already seen. Called after NotchFlow
    /// itself puts the user's clipboard back (the selected-text shortcut, Replace
    /// in the original app): that write advances the change counter exactly like
    /// a copy, and recording it brought a cleared entry straight back.
    public func ignoreCurrentPasteboardContents() {
        lastChangeCount = pasteboard.changeCount
    }

    /// Record a copy the timer has not reached yet. Called before NotchFlow
    /// borrows the clipboard, so `ignoreCurrentPasteboardContents()` afterwards
    /// cannot drop something the user copied a moment earlier.
    public func capturePendingCopy() {
        guard timer != nil else { return }
        captureIfChanged()
    }

    public func stopObserving() {
        timer?.invalidate()
        timer = nil
    }

    public func setPinned(_ isPinned: Bool, for item: ClipboardHistoryItem) {
        store.setPinned(isPinned, id: item.id)
        refreshItems()
        savePins()
    }

    /// Writes a selected history item back to the general pasteboard. The change
    /// counter is immediately re-baselined so Notch never records its own restore.
    public func restore(_ item: ClipboardHistoryItem) {
        let board = pasteboard
        board.clearContents()
        switch item.content {
        case let .text(text): board.setString(text, forType: .string)
        case let .image(data):
            // Stored as PNG when the source offered one, so let `NSImage` write
            // the representations instead of labelling PNG bytes as TIFF.
            if let image = NSImage(data: data) {
                board.writeObjects([image])
            } else {
                board.setData(data, forType: .tiff)
            }
        case let .file(url): board.writeObjects([url as NSURL])
        }
        lastChangeCount = board.changeCount
    }

    // MARK: - Pins on disk

    private func loadPins() {
        guard let pinsURL, let data = try? Data(contentsOf: pinsURL),
              let records = try? JSONDecoder().decode([ClipboardPinRecord].self, from: data)
        else { return }
        store.restorePins(records)
        refreshItems()
    }

    /// Rewrites the pins file: text only, readable by the owner only, and
    /// removed outright once nothing is pinned, so unpinning leaves nothing
    /// behind on disk.
    private func savePins() {
        guard let pinsURL else { return }
        let records = store.pinRecords
        let fileManager = FileManager.default
        guard !records.isEmpty else {
            try? fileManager.removeItem(at: pinsURL)
            return
        }
        do {
            try fileManager.createDirectory(at: pinsURL.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(records)
            try data.write(to: pinsURL, options: [.atomic])
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pinsURL.path)
        } catch {
            // A failed write keeps the pins for this session; the next pin or
            // unpin writes the whole set again.
        }
    }

    // MARK: - Capture

    private func beginObservingIfNeeded() {
        guard timer == nil else { return }
        lastChangeCount = pasteboard.changeCount
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.captureIfChanged() }
        }
        timer.tolerance = 0.25
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func captureIfChanged() {
        let board = pasteboard
        guard board.changeCount != lastChangeCount else { return }
        lastChangeCount = board.changeCount
        // The change counter and the type list never raise the system's paste
        // alert, so a copy that would be skipped anyway (a concealed password)
        // does not spend the one background attempt. Contents wait for the
        // shared privacy gate.
        let types = board.types ?? []
        guard !Self.offLimitsTypes.contains(where: { types.contains($0) }) else { return }
        switch privacy.decision(for: .background) {
        case .read:
            pausedReason = nil
        case .skip:
            pausedReason = PasteboardPrivacyGate.historyPausedExplanation
            return
        case .denied:
            pausedReason = PasteboardPrivacyGate.deniedExplanation
            return
        }
        guard let content = read(board) else { return }
        store.record(content)
        refreshItems()
    }

    /// Markers password managers and clipboard tools set to keep history out.
    private static let offLimitsTypes = [
        "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType",
    ].map { NSPasteboard.PasteboardType($0) }

    private func read(_ board: NSPasteboard) -> ClipboardContent? {
        let types = board.types ?? []
        guard !Self.offLimitsTypes.contains(where: { types.contains($0) }) else { return nil }
        let string = board.string(forType: .string)
        switch ClipboardContentKind.classify(types: types.map(\.rawValue), string: string) {
        case .file:
            guard let urls = board.readObjects(forClasses: [NSURL.self],
                                               options: [.urlReadingFileURLsOnly: true]) as? [URL],
                  let url = urls.first
            else { return string.map(ClipboardContent.text) }
            return .file(url)
        case .image:
            // PNG first: a screenshot offers it beside TIFF at a fraction of the
            // size of the uncompressed TIFF.
            if let png = board.data(forType: .png) { return .image(png) }
            if let tiff = board.data(forType: .tiff) { return .image(tiff) }
            return string.map(ClipboardContent.text)
        case .text:
            return string.map(ClipboardContent.text)
        case nil:
            return nil
        }
    }

    private func refreshItems() { items = store.items }
}

// MARK: - Pasteboard privacy (macOS 15.4 and later)

/// What the system's per-app pasteboard setting (System Settings > Privacy &
/// Security > Paste from Other Apps) means for a read NotchFlow is about to make.
public enum PasteboardAccessState: Equatable, Sendable {
    /// Reads are silent: macOS before the setting existed, or the user chose Allow.
    case allowed
    /// The user chose Deny: every programmatic read comes back empty.
    case denied
    /// A programmatic read may put up the system's paste alert.
    case asks
}

/// Who is reading, which decides how a read that may raise an alert is handled.
public enum PasteboardReader: Sendable {
    /// Reads nobody asked for at that moment: clipboard history and the copy
    /// hint, both of which run on every copy.
    case background
    /// A read the user just asked for, such as the `read_clipboard` tool
    /// answering a question about what they copied.
    case userRequested
}

public enum PasteboardReadDecision: Equatable, Sendable {
    case read
    /// Leave the contents alone: a background read already gave the system its
    /// one chance to ask this launch.
    case skip
    /// Leave the contents alone; the user turned access off, so say where.
    case denied
}

/// The one place every clipboard reader asks before touching contents, so the
/// clipboard hint, clipboard history and `read_clipboard` follow one rule:
///
/// - Allowed: read.
/// - Denied: never read, and explain where the setting lives.
/// - Asks: a read the user asked for goes ahead and lets macOS ask. Background
///   readers share a single attempt per launch, so the system can ask once and
///   no one sees an alert per copy. After that they stay quiet until the
///   setting changes to Allow.
///
/// Callers read only the change counter and the type list before asking;
/// neither raises the alert.
@MainActor
public final class PasteboardPrivacyGate {
    public static let shared = PasteboardPrivacyGate()

    public static let deniedExplanation =
        "macOS is set to deny NotchFlow access to the clipboard. To allow it, open System Settings > Privacy & Security > Paste from Other Apps."
    public static let historyPausedExplanation =
        "macOS asks before NotchFlow reads the clipboard, so history is paused. To keep it, set NotchFlow to Allow in System Settings > Privacy & Security > Paste from Other Apps."

    private let stateProvider: () -> PasteboardAccessState
    public private(set) var backgroundAttemptUsed = false

    public init(state: (() -> PasteboardAccessState)? = nil) {
        stateProvider = state ?? { PasteboardPrivacyGate.systemState() }
    }

    public var state: PasteboardAccessState { stateProvider() }

    /// Decide, and spend the shared background attempt when it is used.
    public func decision(for reader: PasteboardReader) -> PasteboardReadDecision {
        let current = state
        let decision = Self.decision(state: current, reader: reader,
                                     backgroundAttemptUsed: backgroundAttemptUsed)
        if decision == .read, reader == .background, current == .asks {
            backgroundAttemptUsed = true
        }
        return decision
    }

    public nonisolated static func decision(state: PasteboardAccessState,
                                            reader: PasteboardReader,
                                            backgroundAttemptUsed: Bool) -> PasteboardReadDecision {
        switch state {
        case .allowed:
            return .read
        case .denied:
            return .denied
        case .asks:
            if reader == .userRequested { return .read }
            return backgroundAttemptUsed ? .skip : .read
        }
    }

    /// The system's setting for this app. `default` raises the alert from
    /// macOS 26; on 15.4 through 15.x it still behaved as Allow, so it is
    /// treated as asking only where the alert exists.
    public nonisolated static func systemState() -> PasteboardAccessState {
        if #available(macOS 15.4, *) {
            switch NSPasteboard.general.accessBehavior {
            case .alwaysAllow:
                return .allowed
            case .alwaysDeny:
                return .denied
            case .ask:
                return .asks
            case .default:
                if #available(macOS 26, *) { return .asks }
                return .allowed
            @unknown default:
                return .asks
            }
        }
        return .allowed
    }
}
