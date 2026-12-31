import Foundation
import zlib

/// Reads the zip container behind .docx and .xlsx.
///
/// Entries are only ever unpacked into memory and looked up by name, so a name
/// like `../../x` leads nowhere. Each one is cut off at a fixed size whatever
/// the archive claims, which is what stops a zip bomb.
final class ZipReader {
    struct Entry {
        let method: Int
        let compressedSize: Int
        let headerOffset: UInt64
        let isEncrypted: Bool
    }

    /// One part of an office file. The largest real ones are pictures and very
    /// long sheets.
    static let largestEntry = 256 * 1024 * 1024
    /// Everything unpacked from one archive.
    static let largestTotal = 768 * 1024 * 1024

    private(set) var entries: [String: Entry] = [:]
    private let file: RandomAccessFile
    private let job: ConversionJob
    private var unpacked = 0

    init(_ url: URL, job: ConversionJob) throws {
        file = try RandomAccessFile(url)
        self.job = job
        guard file.length >= 22 else { throw Self.notAnArchive }
        let start = try file.read(at: 0, count: 4)
        // An encrypted office file is an old-style compound file instead.
        if [UInt8](start) == [0xD0, 0xCF, 0x11, 0xE0] {
            throw ConversionError.failed("The file is password-protected or in an older Office format")
        }

        let tail = min(file.length, 65_557)
        let end = [UInt8](try file.read(at: file.length - tail, count: Int(tail)))
        guard let record = stride(from: end.count - 22, through: 0, by: -1).first(where: {
            end[$0] == 0x50 && end[$0 + 1] == 0x4B && end[$0 + 2] == 5 && end[$0 + 3] == 6
        }) else { throw Self.notAnArchive }
        var cursor = ByteCursor(Data(end[record...]))
        _ = try cursor.take(10)
        let count = try cursor.littleEndian(2), size = try cursor.littleEndian(4), offset = try cursor.littleEndian(4)
        guard count < 0xFFFF, size <= 64 * 1024 * 1024 else { throw ConversionError.failed("The file is too large to convert") }

        var directory = ByteCursor(try file.read(at: UInt64(offset), count: size))
        for _ in 0..<count {
            guard try directory.littleEndian(4) == 0x0201_4B50 else { throw RandomAccessFile.damaged }
            _ = try directory.take(4)
            let flags = try directory.littleEndian(2), method = try directory.littleEndian(2)
            _ = try directory.take(8)
            let compressed = try directory.littleEndian(4)
            _ = try directory.take(4)
            let nameLength = try directory.littleEndian(2), extraLength = try directory.littleEndian(2)
            let commentLength = try directory.littleEndian(2)
            _ = try directory.take(8)
            let header = UInt64(try directory.littleEndian(4))
            let name = String(decoding: try directory.take(nameLength), as: UTF8.self)
            _ = try directory.take(extraLength + commentLength)
            entries[name] = Entry(method: method, compressedSize: compressed, headerOffset: header, isEncrypted: flags & 1 != 0)
        }
    }

    private static let notAnArchive = ConversionError.failed("The file is damaged or isn't a real Office file")

    func contains(_ name: String) -> Bool { entries[name] != nil }

    /// The unpacked bytes of an entry, or nil if there is none by that name.
    func data(_ name: String) throws -> Data? {
        guard let entry = entries[name] else { return nil }
        guard !entry.isEncrypted else { throw ConversionError.failed("The file is password-protected") }
        var header = ByteCursor(try file.read(at: entry.headerOffset, count: 30))
        guard try header.littleEndian(4) == 0x0403_4B50 else { throw RandomAccessFile.damaged }
        _ = try header.take(22)
        let nameLength = try header.littleEndian(2), extraLength = try header.littleEndian(2)
        let start = entry.headerOffset + UInt64(30 + nameLength + extraLength)
        guard entry.compressedSize <= Self.largestEntry else { throw ConversionError.failed("The file is too large to convert") }
        let packed = try file.read(at: start, count: entry.compressedSize)

        let limit = min(Self.largestEntry, Self.largestTotal - unpacked)
        let result: Data
        switch entry.method {
        case 0: result = packed
        case 8: result = try Deflate.rawDecompress(packed, limit: limit, job: job)
        default: throw RandomAccessFile.damaged
        }
        guard result.count <= limit else { throw ConversionError.failed("The file is too large to convert") }
        unpacked += result.count
        return result
    }
}

/// Writes a small zip, entry by entry.
final class ZipWriter {
    private let file: FileHandle
    private var directory = Data()
    private var count = 0
    private var offset = 0

    init(_ url: URL) throws { file = try FileHandle(creating: url) }

    func add(_ name: String, _ data: Data) throws {
        let checksum = UInt32(truncatingIfNeeded: data.withUnsafeBytes {
            crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count))
        })
        let squeezed = try Deflate.rawCompress(data)
        let isSmaller = squeezed.count < data.count
        let body = isSmaller ? squeezed : data
        guard offset + body.count < Int(UInt32.max) - 1024 * 1024, count < 0xFFFE else {
            throw ConversionError.failed("The result would be too large for this format")
        }
        // Version 2.0, UTF-8 names, and a fixed date (1 January 2000) so the
        // same input always gives the same file.
        var common = UInt16(20).littleEndianData + UInt16(0x0800).littleEndianData
        common += UInt16(isSmaller ? 8 : 0).littleEndianData + UInt16(0).littleEndianData + UInt16(0x2821).littleEndianData
        common += checksum.littleEndianData + UInt32(body.count).littleEndianData + UInt32(data.count).littleEndianData
        common += UInt16(name.utf8.count).littleEndianData + UInt16(0).littleEndianData

        directory += UInt32(0x0201_4B50).littleEndianData + UInt16(20).littleEndianData + common
        directory += Data(count: 10) + UInt32(offset).littleEndianData + Data(name.utf8)
        let local = UInt32(0x0403_4B50).littleEndianData + common + Data(name.utf8)
        try file.write(contentsOf: local)
        try file.write(contentsOf: body)
        offset += local.count + body.count
        count += 1
    }

    func finish() throws {
        var end = directory + UInt32(0x0605_4B50).littleEndianData + UInt32(0).littleEndianData
        end += UInt16(count).littleEndianData + UInt16(count).littleEndianData
        end += UInt32(directory.count).littleEndianData + UInt32(offset).littleEndianData + UInt16(0).littleEndianData
        try file.write(contentsOf: end)
        try file.close()
    }
}

// MARK: - XML

/// An element of a small XML document, names kept as written (`w:p`).
final class XMLElementNode {
    let name: String
    let attributes: [String: String]
    fileprivate(set) var children: [XMLElementNode] = []
    fileprivate(set) var text = ""

    init(name: String, attributes: [String: String]) {
        self.name = name
        self.attributes = attributes
    }

    func first(_ name: String) -> XMLElementNode? { children.first { $0.name == name } }

    func descendant(_ name: String) -> XMLElementNode? {
        for child in children {
            if child.name == name { return child }
            if let found = child.descendant(name) { return found }
        }
        return nil
    }

    /// Reads XML into a tree. Office files never declare entities, so one that
    /// does is refused: that is the only way a small file becomes a huge one
    /// here, and the only way XML can name another file.
    static func parse(_ data: Data, job: ConversionJob) throws -> XMLElementNode {
        let builder = Builder(job: job)
        try XMLEvents.run(data, delegate: builder)
        guard let root = builder.root else { throw RandomAccessFile.damaged }
        return root
    }

    private final class Builder: XMLEvents {
        private(set) var root: XMLElementNode?
        private var stack: [XMLElementNode] = []

        override func start(_ name: String, _ attributes: [String: String]) {
            let node = XMLElementNode(name: name, attributes: attributes)
            if let parent = stack.last { parent.children.append(node) } else { root = root ?? node }
            stack.append(node)
        }

        override func end(_ name: String) { _ = stack.popLast() }
        override func characters(_ text: String) { stack.last?.text += text }
    }
}

/// `XMLParser` with the unsafe parts switched off. Subclasses get plain events.
class XMLEvents: NSObject, XMLParserDelegate {
    private let job: ConversionJob
    private var depth = 0
    private var events = 0
    private(set) var failure: Error?

    init(job: ConversionJob) { self.job = job }

    func start(_ name: String, _ attributes: [String: String]) {}
    func end(_ name: String) {}
    func characters(_ text: String) {}

    /// Stops the parse with a reason of the subclass's own.
    func stop(_ parser: XMLParser, _ error: Error) {
        failure = failure ?? error
        parser.abortParsing()
    }

    static func run(_ data: Data, delegate: XMLEvents) throws {
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = delegate
        let isComplete = parser.parse()
        if let failure = delegate.failure { throw failure }
        guard isComplete else { throw RandomAccessFile.damaged }
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String] = [:]) {
        depth += 1
        events += 1
        guard depth < 400 else { return stop(parser, RandomAccessFile.damaged) }
        if events % 1024 == 0 { do { try job.checkpoint() } catch { return stop(parser, error) } }
        start(name, attributes)
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        depth -= 1
        end(name)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { characters(string) }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        stop(parser, RandomAccessFile.damaged)
    }

    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
        stop(parser, RandomAccessFile.damaged)
    }
}

extension String {
    /// Safe inside XML and HTML text and attributes. Control characters XML
    /// cannot carry at all are dropped.
    var xmlEscaped: String {
        var result = ""
        result.reserveCapacity(utf8.count)
        for scalar in unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "\t", "\n", "\r": result.unicodeScalars.append(scalar)
            case "\u{0}"..<"\u{20}", "\u{FFFE}", "\u{FFFF}": break
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}
