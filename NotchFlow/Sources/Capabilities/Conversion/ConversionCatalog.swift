import AVFoundation
import Foundation
import UniformTypeIdentifiers

// MARK: - Actions

/// One entry in a tray row's dropdown: what to do, and what the produced file
/// will be called.
public struct FileConversionAction: Identifiable, Hashable, Sendable {

    public enum Tool: String, Hashable, Sendable, CaseIterable {
        case convert, image, bg, compress

        /// The subfolder a result goes into, beside the original.
        public var outputFolder: String {
            switch self {
            case .convert, .image: return "converted"
            case .bg: return "no-bg"
            case .compress: return "compressed"
            }
        }

        /// Menu section heading. Two tools share one heading on purpose: from
        /// the user's side `convert` and `image` are both "turn this into that".
        public var sectionTitle: String {
            switch self {
            case .convert, .image: return "Convert to"
            case .bg: return "Remove background"
            case .compress: return "Compress"
            }
        }
    }

    public let tool: Tool
    /// The target format, background colour or compression level.
    public let argument: String
    /// What the menu item says.
    public let label: String
    /// Extension of the file that gets written.
    public let outputExtension: String

    public init(tool: Tool, argument: String, label: String, outputExtension: String) {
        self.tool = tool
        self.argument = argument
        self.label = label
        self.outputExtension = outputExtension
    }

    public var id: String { "\(tool.rawValue):\(argument)" }
}

// MARK: - The catalog

/// Which actions a file gets. Everything listed here is done by the code in
/// this folder with what macOS ships, so a format is either in these tables and
/// works, or is not offered.
public enum FileConversionCatalog {

    // MARK: Source tables

    static let documentTargets: [String: [String]] = [
        "md": ["docx", "pdf", "html"],
        "markdown": ["docx", "pdf", "html"],
        "docx": ["md", "pdf", "html"],
        "html": ["pdf", "md", "docx"],
        "htm": ["pdf", "md", "docx"],
    ]

    static let dataTargets: [String: [String]] = [
        "csv": ["json", "yaml", "xlsx"],
        "tsv": ["csv", "json", "yaml", "xlsx"],
        "json": ["csv", "yaml", "xlsx"],
        "yaml": ["json", "csv", "xlsx"],
        "yml": ["json", "csv", "xlsx"],
        "xlsx": ["csv", "json", "yaml"],
    ]

    /// Containers macOS opens itself, then the ones `MovieRepacker` unpacks.
    /// WMV, ASF, OGV, VOB and DivX are absent: macOS has no decoder for what is
    /// inside them.
    static let videoSources: Set<String> = [
        "mp4", "mov", "m4v", "qt", "3gp", "3g2", "mpg", "mpeg", "m2v", "mts", "m2ts", "ts",
        "mkv", "webm", "flv", "avi",
    ]

    /// Video files that never hold sound.
    static let silentVideoSources: Set<String> = ["m2v"]

    /// Containers whose name does not say whether there is sound inside (a
    /// screen recording often has none) or a picture macOS can decode, so the
    /// file itself is asked (see `MediaProbe`).
    static let uncertainVideoSources: Set<String> = [
        "mkv", "webm", "flv", "avi", "mp4", "mov", "m4v", "qt", "3gp", "3g2",
    ]

    static let audioSources: Set<String> = [
        "mp3", "wav", "m4a", "aac", "flac", "aiff", "aif", "caf", "ogg", "oga", "opus",
    ]


    static let videoTargets = ["mp4", "gif", "mp3", "m4a", "wav"]
    static let audioTargets = ["mp3", "m4a", "wav"]

    static let imageSources: Set<String> = [
        "heic", "heif", "jpg", "jpeg", "jpe", "png", "webp", "gif", "bmp", "tif", "tiff", "avif", "jp2", "j2k",
        "jxl", "ico", "icns", "psd", "svg", "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2",
    ]

    static let imageTargets = ["png", "jpeg", "webp", "heic", "avif", "tiff", "pdf", "svg"]

    /// Narrower than the conversion list: photos and pictures, not icons,
    /// drawings or camera RAW.
    static let backgroundSources: Set<String> = [
        "heic", "heif", "jpg", "jpeg", "jpe", "png", "webp", "tif", "tiff", "bmp", "gif", "avif", "jp2",
    ]

    static let backgroundModes = [("transparent", "Transparent"), ("white", "White"), ("black", "Black")]

    /// Formats that can be written back as themselves.
    static let compressImageSources: Set<String> = [
        "jpg", "jpeg", "jpe", "png", "webp", "tif", "tiff", "heic", "heif", "avif",
    ]

    static let compressModes = [("normal", "Normal"), ("super", "Super"), ("ultra", "Ultra")]

    // MARK: What this Mac can do

    /// Encoders and decoders that depend on the version of macOS.
    struct Capabilities: Sendable {
        var writesHEIC: Bool
        var writesAVIF: Bool
        var readsJPEGXL: Bool
        /// Opus and Vorbis in an Ogg file. Reading them arrived in macOS after
        /// 14.0, one codec at a time.
        var readsOggOpus: Bool
        var readsOggVorbis: Bool

        static let current = Capabilities(
            writesHEIC: ImageConverter.writable.contains("public.heic"),
            writesAVIF: ImageConverter.writable.contains("public.avif"),
            readsJPEGXL: ImageConverter.readable.contains("public.jpeg-xl"),
            readsOggOpus: opensOgg && AudioFormat.decodable.contains(kAudioFormatOpus),
            readsOggVorbis: opensOgg && AudioFormat.decodable.contains(AudioFormat.vorbis))

        private static let opensOgg = AVURLAsset.audiovisualTypes().contains { $0.rawValue == "org.xiph.ogg-audio" }

        func reads(audio source: String) -> Bool {
            switch source {
            case "opus": return readsOggOpus
            case "ogg", "oga": return readsOggVorbis
            default: return true
            }
        }
    }

    // MARK: Naming

    /// `.htm → html` and `.yml → yaml` would only rewrite the file, so pairs
    /// like these count as one format.
    static func normalized(_ format: String) -> String {
        switch format.lowercased() {
        case "markdown": return "md"
        case "htm": return "html"
        case "yml": return "yaml"
        case "jpg", "jpe": return "jpeg"
        case "tif": return "tiff"
        case "heif": return "heic"
        default: return format.lowercased()
        }
    }

    /// Menu wording for a target format. The extension is the honest label for
    /// most of these; the ones that are jargon get spelled out.
    static func targetLabel(_ target: String) -> String {
        switch target {
        case "md": return "Markdown"
        case "docx": return "Word"
        case "xlsx": return "Excel"
        case "svg": return "SVG (embedded)"
        case "webp": return "WebP"
        default: return target.uppercased()
        }
    }

    // MARK: The mapping

    /// The actions for one file. For video this looks at the file's own list of
    /// tracks, so the menu never offers sound from a silent recording or a
    /// picture macOS has no decoder for.
    public static func actions(for url: URL) -> [FileConversionAction] {
        let all = actions(forExtension: url.pathExtension)
        guard uncertainVideoSources.contains(url.pathExtension.lowercased()), let content = MediaProbe.content(of: url) else { return all }
        return all.filter { action in
            let needsPicture = action.tool == .compress || action.argument == "mp4" || action.argument == "gif"
            return needsPicture ? content.hasUsableVideo : content.hasUsableAudio
        }
    }

    public static func actions(forExtension rawExtension: String) -> [FileConversionAction] {
        actions(forExtension: rawExtension, capabilities: .current)
    }

    /// Case-insensitive, tolerant of a leading dot, and never offers a
    /// conversion to the format the file is already in. An extension nothing
    /// here handles returns `[]`, and the row then has no conversion menu.
    static func actions(forExtension rawExtension: String, capabilities: Capabilities) -> [FileConversionAction] {
        let source = String(rawExtension.trimmingCharacters(in: .whitespaces).lowercased().drop { $0 == "." })
        guard !source.isEmpty else { return [] }
        let selfFormat = normalized(source)

        var actions: [FileConversionAction] = []
        func offer(_ targets: [String], _ tool: FileConversionAction.Tool) {
            for target in targets where normalized(target) != selfFormat {
                actions.append(FileConversionAction(tool: tool, argument: target, label: targetLabel(target), outputExtension: target))
            }
        }

        offer(documentTargets[source] ?? dataTargets[source] ?? [], .convert)
        if videoSources.contains(source) {
            let targets = silentVideoSources.contains(source) ? ["mp4", "gif"] : videoTargets
            // A phone's .3gp or a camera's .m4v is an MP4 in all but name, but
            // the name is what other programs go by.
            offer(targets, .convert)
        }
        if audioSources.contains(source), capabilities.reads(audio: source) {
            // An .aac file is a bare stream; an .m4a is the same sound in a
            // container that has a length and tags.
            offer(audioTargets, .convert)
        }
        if imageSources.contains(source), source != "jxl" || capabilities.readsJPEGXL {
            offer(imageTargets.filter { target in
                switch target {
                case "heic": return capabilities.writesHEIC
                case "avif": return capabilities.writesAVIF
                default: return true
                }
            }, .image)
        }

        if backgroundSources.contains(source) {
            actions += backgroundModes.map { FileConversionAction(tool: .bg, argument: $0.0, label: $0.1, outputExtension: "png") }
        }
        if let written = compressedExtension(for: source, capabilities: capabilities) {
            actions += compressModes.map { FileConversionAction(tool: .compress, argument: $0.0, label: $0.1, outputExtension: written) }
        }
        return actions
    }

    /// The extension a compressed copy gets, nil when the format cannot be
    /// written. Pictures and the QuickTime family keep their own; every other
    /// video comes back as MP4, since that is what its H.264 belongs in.
    static func compressedExtension(for source: String, capabilities: Capabilities = .current) -> String? {
        if compressImageSources.contains(source) {
            if source == "avif" { return capabilities.writesAVIF ? source : nil }
            if source == "heic" || source == "heif" { return capabilities.writesHEIC ? source : nil }
            return source
        }
        guard videoSources.contains(source) else { return nil }
        return ["mp4", "mov", "m4v"].contains(source) ? source : "mp4"
    }

    // MARK: Where the output lands

    /// `<folder of the file>/<tool folder>/`.
    public static func outputDirectory(for tool: FileConversionAction.Tool, input: URL) -> URL {
        input.deletingLastPathComponent().appendingPathComponent(tool.outputFolder, isDirectory: true)
    }

    /// The path a result gets unless that name is taken (see
    /// `ConversionOutput`).
    public static func expectedOutputURL(for action: FileConversionAction, input: URL) -> URL {
        let folder = outputDirectory(for: action.tool, input: input)
        let base = input.deletingPathExtension().lastPathComponent
        // The background or level is part of the name, so the variants of one
        // file never replace each other.
        let isVariant = action.tool == .bg || action.tool == .compress
        return folder.appendingPathComponent(isVariant ? "\(base)-\(action.argument)" : base)
            .appendingPathExtension(action.outputExtension)
    }
}

/// Reads the track list of a video container, a few kilobytes whatever the
/// size of the file, to see whether macOS can decode what is in it. Answers are
/// remembered until the file changes.
enum MediaProbe {
    struct Content: Sendable {
        let hasUsableVideo: Bool
        let hasUsableAudio: Bool
    }

    private struct Key: Hashable {
        let path: String
        let size: Int
        let modified: Date
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var known: [Key: Content] = [:]

    /// Nil when the file cannot be read at all; the conversion then says why.
    static func content(of url: URL) -> Content? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize, let modified = values.contentModificationDate else { return nil }
        let key = Key(path: url.path, size: size, modified: modified)
        if let content = lock.withLock({ known[key] }) { return content }
        guard let content = look(into: url) else { return nil }
        lock.withLock {
            if known.count > 200 { known.removeAll() }
            known[key] = content
        }
        return content
    }

    private static func look(into url: URL) -> Content? {
        let container = ContainerKind.sniff(url)
        guard container != .other else { return try? quickTimeContent(url) }
        guard let movie = try? MovieRepacker.demux(url, container: container, headersOnly: true, job: ConversionJob()) else { return nil }
        // The demuxer leaves an AVI's picture to macOS, which plays a few kinds.
        let isPlayableAVI = container == .avi && AVIDemuxer.isPlayable(movie.unsupportedVideo)
        return Content(hasUsableVideo: movie.video != nil || isPlayableAVI, hasUsableAudio: movie.audio != nil)
    }

    /// MP4 and QuickTime files: the kind of each track, from the handler atom
    /// that names it. macOS decodes nearly everything these hold, so being there
    /// is taken as being usable.
    private static func quickTimeContent(_ url: URL) throws -> Content? {
        let file = try RandomAccessFile(url)
        var kinds = Set<String>()
        var budget = 4096
        func walk(_ range: Range<UInt64>, inside parent: String) throws {
            var offset = range.lowerBound
            while offset + 8 <= range.upperBound, budget > 0 {
                budget -= 1
                var header = ByteCursor(try file.read(at: offset, count: 8))
                var size = UInt64(try header.bigEndian(4))
                let type = String(decoding: try header.take(4), as: UTF8.self)
                var start = offset + 8
                if size == 1 {
                    var long = ByteCursor(try file.read(at: start, count: 8))
                    size = UInt64(bitPattern: Int64(try long.bigEndian(8)))
                    start += 8
                }
                if size == 0 { size = range.upperBound - offset }
                guard size >= start - offset, size <= range.upperBound - offset else { throw RandomAccessFile.damaged }
                let end = offset + size
                if type == "moov" || (type == "trak" && parent == "moov") || (type == "mdia" && parent == "trak") {
                    try walk(start..<end, inside: type)
                } else if type == "hdlr", parent == "mdia", end - start >= 12 {
                    kinds.insert(String(decoding: try file.read(at: start + 8, count: 4), as: UTF8.self))
                }
                offset = end
            }
        }
        try walk(0..<file.length, inside: "")
        guard !kinds.isEmpty else { return nil }
        return Content(hasUsableVideo: kinds.contains("vide"), hasUsableAudio: kinds.contains("soun"))
    }
}
