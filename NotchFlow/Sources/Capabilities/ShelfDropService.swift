import AppKit
import Foundation
import UniformTypeIdentifiers

public enum ShelfDropService {
    public static let acceptedTypes: [UTType] = [.fileURL, .url, .item, .utf8PlainText, .plainText, .data]

    /// Longest text kept inline as a text row. The tray is saved in
    /// UserDefaults, which is read whole at every launch and rewritten on
    /// every change, so a dropped novel would ride along forever. Longer text
    /// is staged as a `.txt` file instead (TRY-07).
    public static let maximumInlineTextBytes = 64 * 1024

    /// How long one provider may take to hand over a URL or text. A source
    /// app that quits mid-drag, or a provider that never answers, would
    /// otherwise hold the drop forever (TRY-06).
    static let quickLoadTimeout: TimeInterval = 15
    /// How long a promised file may take to arrive. Photos exports a long video
    /// before handing it over, so this is generous; it only exists so a source
    /// that never delivers cannot hold the drop open for good.
    static let fileLoadTimeout: TimeInterval = 300

    /// Every provider is read at once, so one slow source no longer delays the
    /// rest, and the items come back in the order they were dragged.
    public static func items(from providers: [NSItemProvider]) async -> [NotchShelfItem] {
        let boxes = providers.map(ProviderBox.init)
        let results = await withTaskGroup(of: (Int, NotchShelfItem?).self) { group in
            for (index, box) in boxes.enumerated() {
                group.addTask { (index, await item(from: box.provider)) }
            }
            var collected: [(Int, NotchShelfItem?)] = []
            for await result in group { collected.append(result) }
            return collected
        }
        return results.sorted { $0.0 < $1.0 }.compactMap(\.1)
    }

    /// The order matters:
    /// 1. A real file URL (Finder) is the file itself.
    /// 2. An image dragged from a web page also carries the page's link to it,
    ///    and the link used to win, so the tray kept a URL instead of the
    ///    picture (TRY-05). A provider that has image bytes and no file URL is
    ///    stored as the image.
    /// 3. A link, then text.
    /// 4. Anything else with bytes, including file promises from Photos, Mail,
    ///    Messages and the screenshot thumbnail, is copied into the tray's own
    ///    folder on disk (TRY-03, TRY-04). Text comes first so a Safari text
    ///    selection, which also carries a web archive, stays text.
    /// 5. A file URL encoded under the generic item type, then raw bytes.
    private static func item(from provider: NSItemProvider) async -> NotchShelfItem? {
        if let url = await loadURL(from: provider, type: .fileURL), url.isFileURL {
            return .file(url: url)
        }
        if let imageType = imageTypeIdentifier(in: provider),
           let staged = await stageFile(from: provider, typeIdentifier: imageType) {
            return staged
        }
        if let url = await loadURL(from: provider, type: .url) {
            return url.isFileURL ? .file(url: url) : .link(url)
        }
        if let text = await loadString(from: provider) {
            return textItem(text)
        }
        if let dataType = dataTypeIdentifier(in: provider),
           let staged = await stageFile(from: provider, typeIdentifier: dataType) {
            return staged
        }
        if let url = await loadURL(from: provider, type: .item), url.isFileURL {
            // NSItemProvider can answer with a copy in its own temporary folder,
            // which it deletes soon after; keep a copy of that rather than a
            // row pointing at a file about to vanish.
            if isProviderTemporaryFile(url) {
                guard let staged = TemporaryShelfStorage.create(copying: url, suggestedName: provider.suggestedName) else {
                    return nil
                }
                return .file(url: staged, displayName: staged.lastPathComponent, isTemporary: true)
            }
            return .file(url: url)
        }
        if let payload = await loadData(from: provider), let url = TemporaryShelfStorage.create(data: payload.data, suggestedName: payload.name) {
            return .file(url: url, displayName: payload.name, isTemporary: true)
        }
        return nil
    }

    static func isProviderTemporaryFile(_ url: URL) -> Bool {
        url.path.contains("/.com.apple.Foundation.NSItemProvider.")
    }

    /// Short text stays a text row; longer text becomes a staged file.
    static func textItem(_ text: String) -> NotchShelfItem? {
        guard !storesInline(text) else { return .text(text) }
        guard let url = TemporaryShelfStorage.create(data: Data(text.utf8), suggestedName: "Dropped Text.txt") else {
            return nil
        }
        return .file(url: url, displayName: "Dropped Text.txt", isTemporary: true)
    }

    static func storesInline(_ text: String) -> Bool {
        text.utf8.count <= maximumInlineTextBytes
    }

    /// The provider's image type, when it carries image bytes but no file URL.
    static func imageTypeIdentifier(in provider: NSItemProvider) -> String? {
        guard !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else { return nil }
        return provider.registeredTypeIdentifiers.first { identifier in
            UTType(identifier)?.conforms(to: .image) == true
        }
    }

    /// The most specific data type the provider offers, for a file copy.
    static func dataTypeIdentifier(in provider: NSItemProvider) -> String? {
        provider.registeredTypeIdentifiers.first { identifier in
            guard let type = UTType(identifier) else { return false }
            return type.conforms(to: .data) && !type.conforms(to: .text) && !type.conforms(to: .url)
        }
    }

    /// Copies the provider's file into the tray's own folder, on disk.
    ///
    /// `loadFileRepresentation` is what fulfils a file promise, and it hands
    /// over a file rather than bytes: the copy streams from disk to disk, so a
    /// multi-gigabyte video never has to fit in memory the way
    /// `Data(contentsOf:)` made it (TRY-04). The file it hands over is deleted
    /// once the handler returns, so the copy happens inside it.
    private static func stageFile(from provider: NSItemProvider, typeIdentifier: String) async -> NotchShelfItem? {
        let suggestedName = provider.suggestedName
        let preferredExtension = UTType(typeIdentifier)?.preferredFilenameExtension
        let staged: URL? = await load(timeout: fileLoadTimeout) { deliver in
            _ = provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _ in
                guard let url else { deliver(nil); return }
                let name = stagedName(suggested: suggestedName, source: url, preferredExtension: preferredExtension)
                deliver(TemporaryShelfStorage.create(copying: url, suggestedName: name))
            }
        }
        guard let staged else { return nil }
        return .file(url: staged, displayName: staged.lastPathComponent, isTemporary: true)
    }

    /// The name a staged copy gets: the source's own suggestion when it has
    /// one, with the type's extension added when the suggestion lacks it.
    static func stagedName(suggested: String?, source: URL, preferredExtension: String?) -> String {
        let base = suggested?.isEmpty == false ? URL(fileURLWithPath: suggested!).lastPathComponent : source.lastPathComponent
        guard URL(fileURLWithPath: base).pathExtension.isEmpty else { return base }
        let sourceExtension = source.pathExtension
        let ext = sourceExtension.isEmpty ? preferredExtension : sourceExtension
        guard let ext, !ext.isEmpty else { return base }
        return base + "." + ext
    }

    private static func loadURL(from provider: NSItemProvider, type: UTType) async -> URL? {
        guard provider.hasItemConformingToTypeIdentifier(type.identifier) else { return nil }
        return await load(timeout: quickLoadTimeout) { deliver in
            provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, _ in
                let url: URL? = switch item {
                case let url as URL: url
                case let url as NSURL: url as URL
                case let data as Data: decodedURL(from: data)
                case let text as String:
                    if let url = URL(string: text) { url }
                    else if text.hasPrefix("/") { URL(fileURLWithPath: text) }
                    else { nil }
                default: nil
                }
                deliver(url)
            }
        }
    }

    private static func decodedURL(from data: Data) -> URL? {
        if let text = String(data: data, encoding: .utf8), let url = URL(string: text) { return url }
        if let path = String(data: data, encoding: .utf8), path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        var stale = false
        return try? URL(resolvingBookmarkData: data, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
    }

    private static func loadString(from provider: NSItemProvider) async -> String? {
        let type = provider.hasItemConformingToTypeIdentifier(UTType.utf8PlainText.identifier) ? UTType.utf8PlainText : UTType.plainText
        guard provider.hasItemConformingToTypeIdentifier(type.identifier) else { return nil }
        return await load(timeout: quickLoadTimeout) { deliver in
            provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, _ in
                let string: String? = switch item {
                case let string as String: string
                case let string as NSString: string as String
                case let data as Data: String(data: data, encoding: .utf8)
                default: nil
                }
                deliver(string)
            }
        }
    }

    /// The last resort for a provider that offers bytes but no file: the bytes
    /// themselves. A file URL is copied on disk rather than read into memory.
    private static func loadData(from provider: NSItemProvider) async -> (data: Data, name: String?)? {
        guard provider.hasItemConformingToTypeIdentifier(UTType.data.identifier) else { return nil }
        let suggestedName = provider.suggestedName
        return await load(timeout: fileLoadTimeout) { deliver in
            provider.loadItem(forTypeIdentifier: UTType.data.identifier, options: nil) { item, _ in
                if let url = item as? URL, let data = try? Data(contentsOf: url, options: .mappedIfSafe) {
                    deliver((data, suggestedName ?? url.lastPathComponent))
                } else if let data = item as? Data {
                    deliver((data, suggestedName))
                } else {
                    deliver(nil)
                }
            }
        }
    }

    /// Waits for one provider callback, or `timeout`, whichever comes first.
    /// The callback may still fire after the timeout; `OnceDelivery` makes the
    /// late answer a no-op instead of a second resume.
    static func load<T: Sendable>(timeout: TimeInterval,
                                  _ start: (@escaping @Sendable (T?) -> Void) -> Void) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let once = OnceDelivery(continuation)
            start { once.deliver($0) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { once.deliver(nil) }
        }
    }

    /// Resumes a continuation at most once, from whichever thread gets there
    /// first.
    private final class OnceDelivery<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T?, Never>?

        init(_ continuation: CheckedContinuation<T?, Never>) {
            self.continuation = continuation
        }

        func deliver(_ value: T?) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(returning: value)
        }
    }

    /// `NSItemProvider` is not `Sendable`, but each one is read by exactly one
    /// child task here, and its loaders are documented as thread-safe.
    private struct ProviderBox: @unchecked Sendable {
        let provider: NSItemProvider
    }
}


public enum TemporaryShelfStorage {
    /// Tests point staging at a temporary folder so they never touch the real
    /// tray folder. Nil in the app.
    nonisolated(unsafe) static var directoryOverride: URL?

    private static var directory: URL {
        directoryOverride
            ?? AppSupportPaths.fileTrayDirectory
            ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("\(AppSupportPaths.directoryName)/FileTray", isDirectory: true)
    }

    public static func create(data: Data, suggestedName: String?) -> URL? {
        stage(suggestedName: suggestedName) { url in
            try data.write(to: url, options: .atomic)
        }
    }

    /// Stages a copy of a file. `FileManager.copyItem` copies on disk (as a
    /// clone on APFS), so the size of the file never matters to memory.
    public static func create(copying source: URL, suggestedName: String?) -> URL? {
        stage(suggestedName: suggestedName ?? source.lastPathComponent) { url in
            try FileManager.default.copyItem(at: source, to: url)
        }
    }

    /// Each staged item gets its own folder, so two drops with one name never
    /// collide and the file keeps its original name on disk. A failed write
    /// leaves nothing behind.
    private static func stage(suggestedName: String?, write: (URL) throws -> Void) -> URL? {
        let itemDirectory = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: itemDirectory, withIntermediateDirectories: true)
            let name = suggestedName?.isEmpty == false ? URL(fileURLWithPath: suggestedName!).lastPathComponent : "Dropped Item"
            let url = itemDirectory.appendingPathComponent(name)
            try write(url)
            return url
        } catch {
            try? FileManager.default.removeItem(at: itemDirectory)
            return nil
        }
    }

    /// How long a removed staged file stays on disk. Dragging a tray row out
    /// can hand the receiving app a path it reads later rather than at once: a
    /// web upload field, a Mail draft, a path pasted into Terminal. Deleting
    /// the file the moment its row goes would break that upload, so removal
    /// only takes the row away now and the file a while after.
    public static let removalGracePeriod: TimeInterval = 10 * 60

    /// Deletes the staged file, then each folder above it inside the tray
    /// folder that is left empty. Only empty folders go: a conversion of a
    /// staged drop writes `<item>/converted/…`, and that output is a tray row
    /// of its own that must outlive the original's removal. (An item folder
    /// that ends up holding only outputs nobody references is caught by the
    /// launch sweep.)
    public static func remove(_ url: URL, after delay: TimeInterval = removalGracePeriod) {
        guard isStaged(url) else { return }
        let root = directory.resolvingSymlinksInPath().path
        let delete = {
            let fm = FileManager.default
            try? fm.removeItem(at: url)
            var folder = url.deletingLastPathComponent()
            while folder.resolvingSymlinksInPath().path.hasPrefix(root + "/"),
                  (try? fm.contentsOfDirectory(atPath: folder.path))?.isEmpty == true {
                try? fm.removeItem(at: folder)
                folder = folder.deletingLastPathComponent()
            }
        }
        if delay <= 0 {
            delete()
        } else {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: delete)
        }
    }

    /// Deletes staged item folders that no tray row refers to: files whose
    /// delayed removal was cut short by a quit, and leftovers from a crash.
    /// Run once at launch, after the tray has been restored.
    public static func sweepUnreferenced(keeping referenced: [URL], in root: URL? = nil) {
        let root = root ?? directory
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        // A row can point deeper than the staged file itself: a conversion of
        // a staged drop writes `<item>/converted/…`, and that output is its own
        // row. Keep the whole item folder any row lives under.
        let rootPath = root.resolvingSymlinksInPath().path + "/"
        let keep = Set(referenced.compactMap { url -> String? in
            let path = url.resolvingSymlinksInPath().path
            guard path.hasPrefix(rootPath) else { return nil }
            return path.dropFirst(rootPath.count).split(separator: "/").first.map(String.init)
        })
        for child in children where !keep.contains(child.lastPathComponent) {
            // Only the per-item folders this type creates are touched.
            guard UUID(uuidString: child.lastPathComponent) != nil else { continue }
            try? fm.removeItem(at: child)
        }
    }

    /// Whether `url` lives inside NotchFlow's own tray folder: a staged drop,
    /// or a conversion output written beside one.
    public static func isStaged(_ url: URL) -> Bool {
        url.resolvingSymlinksInPath().path.hasPrefix(directory.resolvingSymlinksInPath().path + "/")
    }
}
