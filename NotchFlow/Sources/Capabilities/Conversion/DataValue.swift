import Foundation
import NotchConversionLibraries

/// A value from a data file. Objects keep the order their keys were written in
/// and numbers keep the digits they were written with, so converting a file
/// does not reshuffle it or round its long numbers.
indirect enum DataValue: Equatable {
    case null
    case bool(Bool)
    case number(String)
    case string(String)
    case array([DataValue])
    case object(DataObject)
}

struct DataObject: Equatable {
    private(set) var keys: [String] = []
    private var values: [String: DataValue] = [:]

    subscript(key: String) -> DataValue? {
        get { values[key] }
        set {
            guard let newValue else { return }
            if values.updateValue(newValue, forKey: key) == nil { keys.append(key) }
        }
    }

    var isEmpty: Bool { keys.isEmpty }
}

// MARK: - JSON

/// A strict JSON reader that keeps key order and exact numbers, which
/// `JSONSerialization` does not.
struct JSONReader {
    private static let maximumDepth = 200

    private let bytes: [UInt8]
    private let job: ConversionJob
    private var position = 0
    private var steps = 0

    static func read(_ text: String, job: ConversionJob) throws -> DataValue {
        var reader = JSONReader(bytes: Array(text.utf8), job: job)
        reader.skipSpace()
        guard reader.position < reader.bytes.count else { throw ConversionError.failed("The file is empty") }
        let value = try reader.value(depth: 0)
        reader.skipSpace()
        guard reader.position == reader.bytes.count else { throw reader.invalid() }
        return value
    }

    private init(bytes: [UInt8], job: ConversionJob) {
        self.bytes = bytes
        self.job = job
    }

    private func invalid() -> ConversionError {
        let line = bytes[..<min(position, bytes.count)].reduce(1) { $1 == 10 ? $0 + 1 : $0 }
        return .failed("This isn't valid JSON (line \(line))")
    }

    private mutating func skipSpace() {
        while position < bytes.count, [32, 9, 10, 13].contains(bytes[position]) { position += 1 }
    }

    private mutating func value(depth: Int) throws -> DataValue {
        steps += 1
        if steps % 4096 == 0 { try job.checkpoint() }
        guard depth < Self.maximumDepth else { throw ConversionError.failed("The data is nested too deeply to convert") }
        guard position < bytes.count else { throw invalid() }
        switch bytes[position] {
        case UInt8(ascii: "{"):
            position += 1
            var object = DataObject()
            skipSpace()
            if take(UInt8(ascii: "}")) { return .object(object) }
            while true {
                skipSpace()
                let key = try string()
                skipSpace()
                guard take(UInt8(ascii: ":")) else { throw invalid() }
                skipSpace()
                object[key] = try value(depth: depth + 1)
                skipSpace()
                if take(UInt8(ascii: ",")) { continue }
                guard take(UInt8(ascii: "}")) else { throw invalid() }
                return .object(object)
            }
        case UInt8(ascii: "["):
            position += 1
            var items: [DataValue] = []
            skipSpace()
            if take(UInt8(ascii: "]")) { return .array(items) }
            while true {
                skipSpace()
                items.append(try value(depth: depth + 1))
                skipSpace()
                if take(UInt8(ascii: ",")) { continue }
                guard take(UInt8(ascii: "]")) else { throw invalid() }
                return .array(items)
            }
        case UInt8(ascii: "\""): return .string(try string())
        case UInt8(ascii: "t"): return try word("true", .bool(true))
        case UInt8(ascii: "f"): return try word("false", .bool(false))
        case UInt8(ascii: "n"): return try word("null", .null)
        default: return .number(try number())
        }
    }

    private mutating func take(_ byte: UInt8) -> Bool {
        guard position < bytes.count, bytes[position] == byte else { return false }
        position += 1
        return true
    }

    private mutating func word(_ word: String, _ value: DataValue) throws -> DataValue {
        guard bytes[position...].starts(with: word.utf8) else { throw invalid() }
        position += word.utf8.count
        return value
    }

    private mutating func number() throws -> String {
        let start = position
        while position < bytes.count, "+-.0123456789eE".utf8.contains(bytes[position]) { position += 1 }
        let text = String(decoding: bytes[start..<position], as: UTF8.self)
        guard DataNumber.isJSON(text) else { position = start; throw invalid() }
        return text
    }

    private mutating func string() throws -> String {
        guard take(UInt8(ascii: "\"")) else { throw invalid() }
        var result: [UInt8] = []
        while position < bytes.count {
            let byte = bytes[position]
            position += 1
            switch byte {
            case UInt8(ascii: "\""): return String(decoding: result, as: UTF8.self)
            case UInt8(ascii: "\\"):
                guard position < bytes.count else { throw invalid() }
                let escape = bytes[position]
                position += 1
                switch escape {
                case UInt8(ascii: "n"): result.append(10)
                case UInt8(ascii: "t"): result.append(9)
                case UInt8(ascii: "r"): result.append(13)
                case UInt8(ascii: "b"): result.append(8)
                case UInt8(ascii: "f"): result.append(12)
                case UInt8(ascii: "u"): result += Array(String(try unicodeEscape()).utf8)
                case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): result.append(escape)
                default: throw invalid()
                }
            case 0..<32: throw invalid()
            default: result.append(byte)
            }
        }
        throw invalid()
    }

    private mutating func hex() throws -> UInt32 {
        guard position + 4 <= bytes.count, let value = UInt32(String(decoding: bytes[position..<position + 4], as: UTF8.self), radix: 16) else { throw invalid() }
        position += 4
        return value
    }

    /// The character a UTF-16 surrogate pair stands for.
    private static func joined(_ high: UInt32, _ low: UInt32) -> UInt32 {
        let upper = (high - 0xD800) << 10
        return 0x10000 + upper + (low - 0xDC00)
    }

    private mutating func unicodeEscape() throws -> Character {
        let first = try hex()
        if (0xD800..<0xDC00).contains(first), position + 6 <= bytes.count, bytes[position] == UInt8(ascii: "\\"), bytes[position + 1] == UInt8(ascii: "u") {
            position += 2
            let second = try hex()
            if (0xDC00..<0xE000).contains(second),
               let scalar = Unicode.Scalar(Self.joined(first, second)) { return Character(scalar) }
            return "\u{FFFD}"
        }
        return Unicode.Scalar(first).map(Character.init) ?? "\u{FFFD}"
    }
}

enum DataNumber {
    /// Whether the text is a number exactly as JSON writes them, which leaves
    /// things like `007`, `+1` and `1,000` as the text they are.
    static func isJSON(_ text: String) -> Bool {
        var rest = Substring(text)
        if rest.first == "-" { rest.removeFirst() }
        let whole = rest.prefix(while: isDigit)
        guard !whole.isEmpty, whole.count == 1 || whole.first != "0" else { return false }
        rest = rest.dropFirst(whole.count)
        if rest.first == "." {
            let fraction = rest.dropFirst().prefix(while: isDigit)
            guard !fraction.isEmpty else { return false }
            rest = rest.dropFirst(1 + fraction.count)
        }
        if let first = rest.first, first == "e" || first == "E" {
            rest.removeFirst()
            if let sign = rest.first, sign == "+" || sign == "-" { rest.removeFirst() }
            let exponent = rest.prefix(while: isDigit)
            guard !exponent.isEmpty else { return false }
            rest = rest.dropFirst(exponent.count)
        }
        return rest.isEmpty
    }

    private static func isDigit(_ character: Character) -> Bool { ("0"..."9").contains(character) }

    /// Numbers past 15 digits (card and order numbers, long IDs) lose their
    /// tail in a spreadsheet or a script, so they are better kept as text.
    static func isExact(_ text: String) -> Bool {
        guard isJSON(text), let value = Double(text), value.isFinite else { return false }
        return text.prefix { $0 != "e" && $0 != "E" }.filter(\.isNumber).drop { $0 == "0" }.count <= 15
    }
}

enum JSONWriter {
    static func text(_ value: DataValue, job: ConversionJob) throws -> String {
        var output = ""
        try write(value, indentation: 0, isPretty: true, to: &output, job: job)
        return output + "\n"
    }

    static func compact(_ value: DataValue, job: ConversionJob) throws -> String {
        var output = ""
        try write(value, indentation: 0, isPretty: false, to: &output, job: job)
        return output
    }

    private static func write(_ value: DataValue, indentation: Int, isPretty: Bool, to output: inout String, job: ConversionJob) throws {
        let newline = isPretty ? "\n" + String(repeating: "  ", count: indentation + 1) : ""
        let last = isPretty ? "\n" + String(repeating: "  ", count: indentation) : ""
        switch value {
        case .null: output += "null"
        case let .bool(value): output += value ? "true" : "false"
        case let .number(text): output += text
        case let .string(text): output += quoted(text)
        case let .array(items):
            guard !items.isEmpty else { output += "[]"; return }
            output += "["
            for (index, item) in items.enumerated() {
                if index % 256 == 0 { try job.checkpoint() }
                if index > 0 { output += "," }
                output += newline
                try write(item, indentation: indentation + 1, isPretty: isPretty, to: &output, job: job)
            }
            output += last + "]"
        case let .object(object):
            guard !object.isEmpty else { output += "{}"; return }
            output += "{"
            for (index, key) in object.keys.enumerated() {
                if index > 0 { output += "," }
                output += newline + quoted(key)
                output += isPretty ? ": " : ":"
                try write(object[key] ?? .null, indentation: indentation + 1, isPretty: isPretty, to: &output, job: job)
            }
            output += last + "}"
        }
    }

    static func quoted(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case "\u{0}"..<"\u{20}", "\u{7F}", "\u{2028}", "\u{2029}": result += String(format: "\\u%04x", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }
}

// MARK: - YAML

/// YAML through the vendored libyaml, resolved the way YAML 1.2 says: `no` and
/// `on` are words, not booleans.
final class YAMLReader {
    private static let maximumDepth = 200
    /// What anchors and aliases may add up to. A few lines of YAML can
    /// otherwise describe billions of values.
    private static let maximumNodes = 5_000_000

    private var parser = UnsafeMutablePointer<yaml_parser_t>.allocate(capacity: 1)
    private var anchors: [String: (value: DataValue, nodes: Int)] = [:]
    private var nodes = 0
    private let job: ConversionJob

    static func read(_ text: String, job: ConversionJob) throws -> DataValue {
        let bytes = Array(text.utf8)
        return try bytes.withUnsafeBufferPointer { try YAMLReader(job: job).read($0) }
    }

    private init(job: ConversionJob) throws {
        self.job = job
        guard yaml_parser_initialize(parser) == 1 else { throw ConversionError.failed("Not enough memory to open this file") }
    }

    deinit {
        yaml_parser_delete(parser)
        parser.deallocate()
    }

    private func read(_ bytes: UnsafeBufferPointer<UInt8>) throws -> DataValue {
        yaml_parser_set_encoding(parser, YAML_UTF8_ENCODING)
        yaml_parser_set_input_string(parser, bytes.baseAddress, bytes.count)
        var documents: [DataValue] = []
        while true {
            var event = try next()
            defer { yaml_event_delete(&event) }
            switch event.type {
            case YAML_STREAM_END_EVENT:
                guard let first = documents.first else { throw ConversionError.failed("The file is empty") }
                return documents.count == 1 ? first : .array(documents)
            case YAML_DOCUMENT_START_EVENT:
                anchors = [:]
                var content = try next()
                defer { yaml_event_delete(&content) }
                documents.append(try value(&content, depth: 0))
            default: continue
            }
        }
    }

    private func next() throws -> yaml_event_t {
        var event = yaml_event_t()
        guard yaml_parser_parse(parser, &event) == 1 else {
            throw ConversionError.failed("This isn't valid YAML (line \(parser.pointee.problem_mark.line + 1))")
        }
        return event
    }

    private func value(_ event: inout yaml_event_t, depth: Int) throws -> DataValue {
        nodes += 1
        if nodes % 1024 == 0 { try job.checkpoint() }
        guard depth < Self.maximumDepth else { throw ConversionError.failed("The data is nested too deeply to convert") }
        guard nodes <= Self.maximumNodes else { throw ConversionError.failed("The file is too large to convert") }
        let before = nodes
        let result: DataValue
        let anchor: String?
        switch event.type {
        case YAML_SCALAR_EVENT:
            let scalar = event.data.scalar
            let text = String(decoding: UnsafeBufferPointer(start: scalar.value, count: scalar.length), as: UTF8.self)
            anchor = Self.name(scalar.anchor)
            let tag = Self.name(scalar.tag)
            let isPlain = scalar.style == YAML_PLAIN_SCALAR_STYLE && tag == nil
            result = isPlain ? Self.resolve(text) : .string(text)
        case YAML_SEQUENCE_START_EVENT:
            anchor = Self.name(event.data.sequence_start.anchor)
            var items: [DataValue] = []
            while true {
                var item = try next()
                defer { yaml_event_delete(&item) }
                if item.type == YAML_SEQUENCE_END_EVENT { break }
                items.append(try value(&item, depth: depth + 1))
            }
            result = .array(items)
        case YAML_MAPPING_START_EVENT:
            anchor = Self.name(event.data.mapping_start.anchor)
            result = .object(try mapping(depth: depth))
        case YAML_ALIAS_EVENT:
            guard let name = Self.name(event.data.alias.anchor), let known = anchors[name] else {
                throw ConversionError.failed("This YAML refers to an anchor it never defines")
            }
            nodes += known.nodes
            guard nodes <= Self.maximumNodes else { throw ConversionError.failed("The file is too large to convert") }
            return known.value
        default: throw ConversionError.failed("This isn't valid YAML")
        }
        if let anchor { anchors[anchor] = (result, nodes - before + 1) }
        return result
    }

    private func mapping(depth: Int) throws -> DataObject {
        var object = DataObject()
        var merged: [DataObject] = []
        while true {
            var keyEvent = try next()
            defer { yaml_event_delete(&keyEvent) }
            if keyEvent.type == YAML_MAPPING_END_EVENT { break }
            let key = try value(&keyEvent, depth: depth + 1)
            var valueEvent = try next()
            defer { yaml_event_delete(&valueEvent) }
            let content = try value(&valueEvent, depth: depth + 1)
            let name: String
            switch key {
            case let .string(text), let .number(text): name = text
            case .null: name = "null"
            case let .bool(flag): name = flag ? "true" : "false"
            case .array, .object: name = try JSONWriter.compact(key, job: job)
            }
            // `<<: *defaults` brings another mapping's keys in.
            if name == "<<" {
                switch content {
                case let .object(other): merged.append(other); continue
                case let .array(others) where others.allSatisfy({ if case .object = $0 { return true } else { return false } }):
                    merged += others.compactMap { if case let .object(other) = $0 { return other } else { return nil } }
                    continue
                default: break
                }
            }
            object[name] = content
        }
        for other in merged {
            for key in other.keys where object[key] == nil { object[key] = other[key] }
        }
        return object
    }

    private static func name(_ pointer: UnsafeMutablePointer<yaml_char_t>?) -> String? {
        pointer.map { String(cString: $0) }
    }

    static func resolve(_ text: String) -> DataValue {
        switch text {
        case "", "~", "null", "Null", "NULL": return .null
        case "true", "True", "TRUE": return .bool(true)
        case "false", "False", "FALSE": return .bool(false)
        default: break
        }
        if DataNumber.isJSON(text) { return .number(text) }
        if text.hasPrefix("0x"), let value = UInt64(text.dropFirst(2), radix: 16) { return .number(String(value)) }
        if text.hasPrefix("0o"), let value = UInt64(text.dropFirst(2), radix: 8) { return .number(String(value)) }
        // `.5`, `+3` and `1.` are numbers in YAML but not in JSON.
        let looksNumeric = text.allSatisfy { "+-.0123456789eE".contains($0) } && text.contains(where: \.isNumber)
        if looksNumeric, !text.dropFirst(text.hasPrefix("-") || text.hasPrefix("+") ? 1 : 0).hasPrefix("0"),
           let value = Double(text), value.isFinite {
            let plain = value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : "\(value)"
            return .number(plain)
        }
        return .string(text)
    }
}

enum YAMLWriter {
    static func text(_ value: DataValue, job: ConversionJob) throws -> String {
        var output = ""
        switch value {
        case let .array(items) where !items.isEmpty: try sequence(items, indentation: 0, to: &output, job: job)
        case let .object(object) where !object.isEmpty: try mapping(object, indentation: 0, startsInline: false, to: &output, job: job)
        default: output = scalar(value, indentation: 0) + "\n"
        }
        return output
    }

    private static func pad(_ indentation: Int) -> String { String(repeating: "  ", count: indentation) }

    private static func sequence(_ items: [DataValue], indentation: Int, to output: inout String, job: ConversionJob) throws {
        for (index, item) in items.enumerated() {
            if index % 256 == 0 { try job.checkpoint() }
            output += pad(indentation) + "-"
            switch item {
            case let .array(inner) where !inner.isEmpty:
                output += "\n"
                try sequence(inner, indentation: indentation + 1, to: &output, job: job)
            case let .object(object) where !object.isEmpty:
                output += " "
                try mapping(object, indentation: indentation + 1, startsInline: true, to: &output, job: job)
            default: output += " " + scalar(item, indentation: indentation + 1) + "\n"
            }
        }
    }

    private static func mapping(_ object: DataObject, indentation: Int, startsInline: Bool, to output: inout String, job: ConversionJob) throws {
        for (index, key) in object.keys.enumerated() {
            if index % 256 == 0 { try job.checkpoint() }
            if index > 0 || !startsInline { output += pad(indentation) }
            output += self.key(key) + ":"
            switch object[key] ?? .null {
            case let .array(items) where !items.isEmpty:
                output += "\n"
                try sequence(items, indentation: indentation + 1, to: &output, job: job)
            case let .object(inner) where !inner.isEmpty:
                output += "\n"
                try mapping(inner, indentation: indentation + 1, startsInline: false, to: &output, job: job)
            case let value: output += " " + scalar(value, indentation: indentation + 1) + "\n"
            }
        }
    }

    private static func key(_ text: String) -> String {
        isPlain(text) && text.count < 100 ? text : JSONWriter.quoted(text)
    }

    private static func scalar(_ value: DataValue, indentation: Int) -> String {
        switch value {
        case .null: return "null"
        case let .bool(flag): return flag ? "true" : "false"
        case let .number(text): return text
        case .array: return "[]"
        case .object: return "{}"
        case let .string(text):
            if isPlain(text) { return text }
            guard text.contains("\n"), let block = block(text, indentation: max(indentation, 1)) else { return JSONWriter.quoted(text) }
            return block
        }
    }

    /// Several lines of text as a `|` block, when it can be read back exactly.
    private static func block(_ text: String, indentation: Int) -> String? {
        let lines = text.components(separatedBy: "\n")
        guard let first = lines.first(where: { !$0.isEmpty }), !first.hasPrefix(" "), !first.hasPrefix("\t"), lines[0] == first,
              !text.hasSuffix("\n\n"),
              text.unicodeScalars.allSatisfy({ $0 == "\n" || ($0.value >= 32 && !(0x7F...0x9F).contains($0.value) && $0 != "\u{2028}" && $0 != "\u{2029}" && $0 != "\u{FEFF}") }) else { return nil }
        let endsWithNewline = text.hasSuffix("\n")
        let body = (endsWithNewline ? lines.dropLast() : lines[...]).map { $0.isEmpty ? "" : pad(indentation) + $0 }
        return (endsWithNewline ? "|\n" : "|-\n") + body.joined(separator: "\n")
    }

    /// Whether text can stand without quotes and still mean itself.
    private static func isPlain(_ text: String) -> Bool {
        guard let first = text.first, let last = text.last, first != " ", last != " ", last != ":", YAMLReader.resolve(text) == .string(text) else { return false }
        guard !"-?:,[]{}#&*!|>'\"%@`=<.~".contains(first), !text.contains(": "), !text.contains(" #"), !text.hasPrefix("---") else { return false }
        // Many programs still read YAML 1.1, where `no` is false, `007` is
        // seven and `12:30` is 750. Quotes mean the same thing to all of them.
        if ["y", "n", "yes", "no", "on", "off"].contains(text.lowercased()) { return false }
        if text.contains(where: \.isNumber), text.allSatisfy({ "0123456789+-.:_ eExXoOTZ".contains($0) }) { return false }
        return text.unicodeScalars.allSatisfy { $0.value >= 32 && !(0x7F...0x9F).contains($0.value) && $0 != "\u{2028}" && $0 != "\u{2029}" && $0 != "\u{FEFF}" }
    }
}
