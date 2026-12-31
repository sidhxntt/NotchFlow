import Foundation
import ImageIO

/// A document as the converters see it: every reader (HTML, Word) produces
/// this, and every writer (HTML, Markdown, Word) starts from it.
indirect enum DocumentBlock: Equatable {
    case heading(level: Int, [DocumentInline])
    case paragraph([DocumentInline])
    case list(isOrdered: Bool, start: Int, items: [[DocumentBlock]])
    case code(String, language: String)
    case quote([DocumentBlock])
    case table(hasHeader: Bool, rows: [[[DocumentInline]]])
    case rule
}

indirect enum DocumentInline: Equatable {
    case text(String, TextStyle)
    case lineBreak
    case link(String, [DocumentInline])
    case image(source: String, description: String)
    case checkbox(Bool)
}

struct TextStyle: OptionSet, Hashable {
    let rawValue: Int
    static let bold = TextStyle(rawValue: 1)
    static let italic = TextStyle(rawValue: 2)
    static let strike = TextStyle(rawValue: 4)
    static let code = TextStyle(rawValue: 8)
    static let underline = TextStyle(rawValue: 16)
    static let superscript = TextStyle(rawValue: 32)
    static let `subscript` = TextStyle(rawValue: 64)
}

extension Array where Element == DocumentInline {
    var plainText: String {
        map { inline -> String in
            switch inline {
            case let .text(text, _): return text
            case .lineBreak: return "\n"
            case let .link(_, children): return children.plainText
            case let .image(_, description): return description
            case .checkbox: return ""
            }
        }.joined()
    }

    var isBlank: Bool {
        allSatisfy { inline in
            switch inline {
            case let .text(text, _): return text.allSatisfy(\.isWhitespace)
            case .lineBreak: return true
            case let .link(_, children): return children.isBlank
            case .image, .checkbox: return false
            }
        }
    }

    /// Joins runs of one style and drops blank space at either end.
    func tidied() -> [DocumentInline] {
        var result: [DocumentInline] = []
        for inline in self {
            if case let .text(text, style) = inline, case let .text(before, previous)? = result.last, style == previous {
                result[result.count - 1] = .text(before + text, style)
            } else {
                result.append(inline)
            }
        }
        // A line starts and ends with its words, not with the space the source
        // had around the break.
        for index in result.indices.dropLast() {
            if case .lineBreak = result[index], case let .text(text, style) = result[index + 1], !style.contains(.code) {
                result[index + 1] = .text(String(text.drop(while: \.isWhitespace)), style)
            }
            if case .checkbox = result[index], case let .text(text, style) = result[index + 1] {
                result[index + 1] = .text(String(text.drop(while: \.isWhitespace)), style)
            }
            if case .lineBreak = result[index + 1], case let .text(text, style) = result[index], !style.contains(.code) {
                result[index] = .text(String(text.reversed().drop(while: \.isWhitespace).reversed()), style)
            }
        }
        while let first = result.first {
            if case .lineBreak = first { result.removeFirst(); continue }
            guard case let .text(text, style) = first, !style.contains(.code) else { break }
            let trimmed = String(text.drop(while: \.isWhitespace))
            if trimmed.isEmpty { result.removeFirst(); continue }
            result[0] = .text(trimmed, style)
            break
        }
        while let last = result.last {
            if case .lineBreak = last { result.removeLast(); continue }
            guard case let .text(text, style) = last, !style.contains(.code) else { break }
            let trimmed = String(text.reversed().drop(while: \.isWhitespace).reversed())
            if trimmed.isEmpty { result.removeLast(); continue }
            result[result.count - 1] = .text(trimmed, style)
            break
        }
        return result
    }
}

// MARK: - Text files

/// Reads text without trusting it to be UTF-8, or to be text.
enum TextFile {
    static let largest = 64 * 1024 * 1024

    static func read(_ url: URL, isHTML: Bool = false) throws -> String {
        let file = try RandomAccessFile(url)
        guard file.length <= UInt64(largest) else { throw ConversionError.failed("The file is too large to convert") }
        let data = try file.read(at: 0, count: Int(file.length))
        let text = try decode(data, isHTML: isHTML)
        return text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    static func decode(_ data: Data, isHTML: Bool = false) throws -> String {
        let head = [UInt8](data.prefix(4))
        if head.starts(with: [0xEF, 0xBB, 0xBF]) { return String(decoding: data.dropFirst(3), as: UTF8.self) }
        if head.starts(with: [0xFF, 0xFE]) || head.starts(with: [0xFE, 0xFF]) {
            guard let text = String(data: data, encoding: .utf16) else { throw notText }
            return text
        }
        guard !data.contains(0) else { throw notText }
        if let text = String(data: data, encoding: .utf8) { return text }
        if isHTML, let name = declaredEncoding(data) {
            let encoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if encoding != kCFStringEncodingInvalidId,
               let text = String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))) {
                return text
            }
        }
        // What Excel and older Windows programs write when it is not UTF-8.
        if let text = String(data: data, encoding: .windowsCP1252) { return text }
        return String(decoding: data, as: UTF8.self)
    }

    private static let notText = ConversionError.failed("The file doesn't contain readable text")

    private static func declaredEncoding(_ data: Data) -> String? {
        let head = String(decoding: data.prefix(2048), as: Unicode.ASCII.self).lowercased()
        guard let range = head.range(of: "charset=") else { return nil }
        let name = head[range.upperBound...].drop { $0 == "\"" || $0 == "'" }.prefix { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return name.isEmpty ? nil : String(name)
    }
}

// MARK: - Pictures a document refers to

/// Finds the pictures a document names: ones packed inside it, and files next
/// to it. Never the network, and never a file outside the document's own
/// folder, which a document from someone else has no business reading.
struct DocumentPictures {
    let folder: URL?
    static let largest = 48 * 1024 * 1024

    func data(for source: String) -> Data? {
        if source.lowercased().hasPrefix("data:") { return Self.embedded(source) }
        guard let url = localFile(source),
              let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= Self.largest else { return nil }
        return try? Data(contentsOf: url)
    }

    func localFile(_ source: String) -> URL? {
        let path = source.split(separator: "?", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        guard let folder, !path.isEmpty, !path.contains("://"), !path.hasPrefix("/"),
              let name = path.split(separator: "#").first.map(String.init)?.removingPercentEncoding else { return nil }
        let root = folder.resolvingSymlinksInPath().standardizedFileURL
        let url = root.appendingPathComponent(name).resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix(root.path.hasSuffix("/") ? root.path : root.path + "/"),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
        return url
    }

    private static func embedded(_ source: String) -> Data? {
        guard let comma = source.firstIndex(of: ","), source.utf8.count < largest * 2 else { return nil }
        let payload = String(source[source.index(after: comma)...])
        if source[..<comma].lowercased().hasSuffix(";base64") {
            return Data(base64Encoded: payload.removingPercentEncoding ?? payload, options: .ignoreUnknownCharacters)
        }
        return payload.removingPercentEncoding.map { Data($0.utf8) }
    }

    /// A picture as something Word shows: PNG or JPEG bytes and its size.
    static func portable(_ data: Data) -> (bytes: Data, fileExtension: String, width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let values = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = values[kCGImagePropertyPixelWidth] as? Int, let height = values[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width.multipliedReportingOverflow(by: height).partialValue <= ImageDecoder.maximumPixels,
              !width.multipliedReportingOverflow(by: height).overflow else { return nil }
        let type = CGImageSourceGetType(source) as String? ?? ""
        let isUpright = (values[kCGImagePropertyOrientation] as? UInt32 ?? 1) == 1
        if type == "public.png" { return (data, "png", width, height) }
        if type == "public.jpeg", isUpright { return (data, "jpeg", width, height) }
        // Anything else is redrawn as a PNG, turned the right way up.
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: 4096] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        let result = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(result, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (result as Data, "png", image.width, image.height)
    }
}
