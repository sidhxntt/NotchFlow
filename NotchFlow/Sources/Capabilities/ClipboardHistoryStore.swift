import Foundation
import UniformTypeIdentifiers

public enum ClipboardContent: Equatable, Hashable, Sendable {
    case text(String)
    case image(Data)
    case file(URL)

    fileprivate var searchableText: String {
        switch self {
        case let .text(value): value
        case let .file(url): url.lastPathComponent
        case .image: "image"
        }
    }

    public var displayText: String {
        switch self {
        case let .text(value): return value.replacingOccurrences(of: "\n", with: " ")
        case let .file(url): return url.lastPathComponent
        case .image: return "Image"
        }
    }

    fileprivate var isMeaningful: Bool {
        if case let .text(value) = self { return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if case let .image(data) = self { return !data.isEmpty }
        return true
    }

    /// Bytes this entry holds in memory. Only images are worth counting: a
    /// screenshot is megabytes, while text and file references are tiny.
    fileprivate var imageBytes: Int {
        if case let .image(data) = self { return data.count }
        return 0
    }
}

public struct ClipboardHistoryItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let content: ClipboardContent
    public let sourceBundleID: String?
    public var capturedAt: Date
    public var isPinned: Bool

    init(content: ClipboardContent, sourceBundleID: String?, capturedAt: Date, isPinned: Bool = false) {
        id = UUID()
        self.content = content
        self.sourceBundleID = sourceBundleID
        self.capturedAt = capturedAt
        self.isPinned = isPinned
    }
}

/// One pinned text entry as it is written to disk, so pins survive a quit or an
/// update. Only text is ever written: images are large and a copied file
/// reference may not exist next launch. Items a password manager marked as
/// concealed never reach the store, so they can never be written either.
public struct ClipboardPinRecord: Codable, Equatable, Sendable {
    public var text: String
    public var sourceBundleID: String?
    public var capturedAt: Date

    public init(text: String, sourceBundleID: String?, capturedAt: Date) {
        self.text = text
        self.sourceBundleID = sourceBundleID
        self.capturedAt = capturedAt
    }
}

extension ClipboardHistoryItem {
    fileprivate init(pin record: ClipboardPinRecord) {
        self.init(content: .text(record.text), sourceBundleID: record.sourceBundleID,
                  capturedAt: record.capturedAt, isPinned: true)
    }
}

extension Array where Element == ClipboardHistoryItem {
    /// The history as the Clipboard card lists it: pinned entries first, then
    /// the rest, each keeping its newest-first order. Pins are meant to stay at
    /// hand, so a run of new copies must not push them down the list.
    public var pinnedFirst: [ClipboardHistoryItem] {
        filter(\.isPinned) + filter { !$0.isPinned }
    }
}

/// Pure local-history state. An AppKit pasteboard observer is deliberately kept
/// outside this type so tests and stored content never need pasteboard access.
public struct ClipboardHistoryStore: Sendable {
    public private(set) var items: [ClipboardHistoryItem] = []
    public var limit: Int
    public var ignoredBundleIDs: Set<String>

    /// The largest single image the history keeps. A bigger one (a 5K screenshot
    /// held as uncompressed TIFF is about 60 MB) is simply not recorded; the
    /// clipboard itself still holds it.
    public var maxImageBytes: Int
    /// The most memory all unpinned images may hold together. Past it the oldest
    /// unpinned images are dropped first, whatever the item limit says, so
    /// several large screenshots in a row cannot grow memory without bound.
    public var imageByteBudget: Int

    public static let defaultMaxImageBytes = 24 * 1024 * 1024
    public static let defaultImageByteBudget = 64 * 1024 * 1024

    public init(limit: Int, ignoredBundleIDs: Set<String> = [],
                maxImageBytes: Int = ClipboardHistoryStore.defaultMaxImageBytes,
                imageByteBudget: Int = ClipboardHistoryStore.defaultImageByteBudget) {
        self.limit = max(0, limit)
        self.ignoredBundleIDs = ignoredBundleIDs
        self.maxImageBytes = max(0, maxImageBytes)
        self.imageByteBudget = max(0, imageByteBudget)
    }

    /// The pinned text entries, newest first, in the form written to disk.
    public var pinRecords: [ClipboardPinRecord] {
        items.compactMap { item in
            guard item.isPinned, case let .text(text) = item.content else { return nil }
            return ClipboardPinRecord(text: text, sourceBundleID: item.sourceBundleID,
                                      capturedAt: item.capturedAt)
        }
    }

    /// Bring back pins saved by an earlier launch. A pin whose text is already in
    /// the history is not duplicated; it is just marked pinned again.
    public mutating func restorePins(_ records: [ClipboardPinRecord]) {
        for record in records where ClipboardContent.text(record.text).isMeaningful {
            if let index = items.firstIndex(where: { $0.content == .text(record.text) }) {
                items[index].isPinned = true
            } else {
                items.append(ClipboardHistoryItem(pin: record))
            }
        }
        items.sort { $0.capturedAt > $1.capturedAt }
        enforceLimit()
    }

    public mutating func record(_ content: ClipboardContent, sourceBundleID: String? = nil, at date: Date = Date()) {
        guard content.isMeaningful, !ignoredBundleIDs.contains(sourceBundleID ?? "") else { return }
        guard content.imageBytes <= maxImageBytes else { return }
        if let index = items.firstIndex(where: { $0.content == content }) {
            var existing = items.remove(at: index)
            existing.capturedAt = date
            items.insert(existing, at: 0)
        } else {
            items.insert(ClipboardHistoryItem(content: content, sourceBundleID: sourceBundleID, capturedAt: date), at: 0)
        }
        enforceLimit()
    }

    public mutating func setPinned(_ isPinned: Bool, id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].isPinned = isPinned
        enforceLimit()
    }

    public mutating func remove(id: UUID) { items.removeAll { $0.id == id } }
    /// Empties the history but for its pins.
    public mutating func removeUnpinned() { items.removeAll { !$0.isPinned } }

    public func search(_ query: String) -> [ClipboardHistoryItem] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return items }
        return items.filter { $0.content.searchableText.localizedCaseInsensitiveContains(needle) }
    }

    private mutating func enforceLimit() {
        // At least one unpinned slot, so a history whose pins fill the limit
        // still records the newest copy instead of dropping every one on arrival.
        let nonPinnedCapacity = max(limit > 0 ? 1 : 0, limit - items.filter(\.isPinned).count)
        var seenNonPinned = 0
        var imageBytes = 0
        items.removeAll { item in
            guard !item.isPinned else { return false }
            guard seenNonPinned < nonPinnedCapacity else { return true }
            // Newest first, so it is the older images that fall past the budget.
            let bytes = item.content.imageBytes
            if bytes > 0 {
                guard imageBytes + bytes <= imageByteBudget else { return true }
                imageBytes += bytes
            }
            seenNonPinned += 1
            return false
        }
    }
}

public struct ClipboardAutoClearPolicy: Equatable, Sendable {
    public enum Trigger: Equatable, Sendable { case elapsed(seconds: TimeInterval), sleep, displaySleep, lock }
    public var after: TimeInterval?
    public var clearOnSleep: Bool
    public var clearOnDisplaySleep: Bool
    public var clearOnLock: Bool

    public init(after: TimeInterval? = nil, clearOnSleep: Bool = false,
                clearOnDisplaySleep: Bool = false, clearOnLock: Bool = false) {
        self.after = after
        self.clearOnSleep = clearOnSleep
        self.clearOnDisplaySleep = clearOnDisplaySleep
        self.clearOnLock = clearOnLock
    }

    public func shouldClear(for trigger: Trigger) -> Bool {
        switch trigger {
        case let .elapsed(seconds): after.map { seconds >= $0 } ?? false
        case .sleep: clearOnSleep
        case .displaySleep: clearOnDisplaySleep
        case .lock: clearOnLock
        }
    }
}

/// What a pasteboard holds, decided from its type list and its plain string
/// alone, before any large representation is read.
///
/// Order matters. Finder writes a file's name as plain text next to its file
/// URL, and a browser's Copy Image writes the image's address next to the
/// image, so "string first" recorded both as text: a file name, a URL. A file
/// URL therefore wins outright, and an image wins over a string that is just a
/// single web address. Text copied from Excel or Word also carries a picture of
/// the selection, so any other string keeps the item as text.
public enum ClipboardContentKind: Equatable, Sendable {
    case file
    case image
    case text

    public static let fileURLType = "public.file-url"
    public static let imageTypes = ["public.png", "public.tiff"]

    public static func classify(types: [String], string: String?) -> ClipboardContentKind? {
        if types.contains(fileURLType) { return .file }
        let hasImage = types.contains { imageTypes.contains($0) }
        let text = string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if hasImage, text.isEmpty || isSingleWebAddress(text) { return .image }
        if !text.isEmpty { return .text }
        return hasImage ? .image : nil
    }

    private static func isSingleWebAddress(_ text: String) -> Bool {
        guard !text.contains(where: \.isWhitespace),
              let url = URL(string: text),
              let scheme = url.scheme?.lowercased() else { return false }
        return ["http", "https", "data"].contains(scheme)
    }
}

/// A cheap test for text that reads like a password, token or key rather than
/// something a person wrote. Password managers mark what they copy as concealed,
/// but a secret copied out of Terminal, a `.env` file or a browser field carries
/// no marker. Background features that act on the clipboard unasked (the copy
/// hint, which files a re-copied line to Notes) skip text this flags.
///
/// Deliberately conservative in what it calls ordinary: one unbroken token with
/// a mix of letters, digits and symbols, or a known key prefix, is enough. A
/// false positive only means no hint for that copy.
public enum ClipboardSecretShape {
    private static let knownPrefixes = [
        "sk-", "sk_", "pk_", "rk_", "ghp_", "gho_", "ghs_", "ghu_", "github_pat_",
        "xox", "AKIA", "ASIA", "AIza", "glpat-", "eyJ", "-----BEGIN",
    ]

    public static func looksLikeSecret(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        if knownPrefixes.contains(where: { text.hasPrefix($0) }) { return true }
        // Anything with a space in it is prose, a sentence or a list.
        guard !text.contains(where: \.isWhitespace), text.count >= 8 else { return false }
        // A web address or a path is a single token too, but not a secret.
        if text.contains("://") || text.hasPrefix("/") || text.hasPrefix("~/") { return false }
        var classes = 0
        if text.contains(where: \.isLowercase) { classes += 1 }
        if text.contains(where: \.isUppercase) { classes += 1 }
        if text.contains(where: \.isNumber) { classes += 1 }
        if text.contains(where: { !$0.isLetter && !$0.isNumber }) { classes += 1 }
        if classes >= 3 { return true }
        // A long unbroken run of letters and digits is a token (hex digests,
        // base64 keys); no ordinary word mixes two classes over 24 characters.
        return text.count >= 24 && classes >= 2
    }
}

/// Whether the selected-text shortcut may borrow the clipboard for its
/// Command-C probe (CLP-04). The probe snapshots every representation of every
/// item and writes them back afterwards. That is cheap for text, but an image
/// copied from an editor is often only promised, so reading it makes the editor
/// render it on the spot (a long hang for a large canvas), and a file promise
/// cannot be written back at all. When the clipboard holds any of those, or a
/// great many items (a large Finder selection), the probe is skipped and the
/// capture relies on Accessibility alone, leaving the clipboard untouched.
public enum SelectionProbePolicy {
    public static let maxItems = 16

    public static func canSnapshot(itemTypes: [[String]]) -> Bool {
        guard itemTypes.count <= maxItems else { return false }
        return !itemTypes.joined().contains(where: isCostly)
    }

    /// What the source app's answer to the probe means (CLP-05). Command-C does
    /// not always copy text: Finder copies the selected file and writes its
    /// name as plain text beside it, a canvas app copies shapes. Only a real
    /// text answer is a selection; a file name is not.
    public static func selection(types: [String], string: String?) -> String? {
        guard !types.contains(ClipboardContentKind.fileURLType),
              let string, !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return string
    }

    /// How long after a timed-out probe a clipboard change is still taken for
    /// the source app's own late copy (CLP-03): a slow web app or a remote
    /// desktop can answer Command-C after the probe gave up and restored.
    public static let lateCopyWindow: TimeInterval = 1.5

    /// Whether a clipboard change seen after the probe gave up is that late copy
    /// rather than the user's. It is, when nobody pressed a key or clicked since
    /// the probe sent Command-C. `secondsSinceUserInput` comes from the event
    /// system and includes the probe's own key press, which is as old as the
    /// probe and so never counts as newer.
    public static func isLateProbeCopy(secondsSinceUserInput: TimeInterval,
                                       secondsSinceProbe: TimeInterval) -> Bool {
        secondsSinceProbe <= lateCopyWindow
            && secondsSinceUserInput >= secondsSinceProbe - 0.05
    }

    private static func isCostly(_ identifier: String) -> Bool {
        let lowered = identifier.lowercased()
        // NSFilePromiseProvider and the legacy files-promise type.
        if lowered.contains("promise") { return true }
        guard let type = UTType(identifier) else { return false }
        return type.conforms(to: .image) || type.conforms(to: .pdf)
            || type.conforms(to: .audiovisualContent)
    }
}
