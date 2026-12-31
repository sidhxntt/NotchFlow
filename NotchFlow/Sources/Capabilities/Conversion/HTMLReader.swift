import Foundation
import NotchConversionLibraries

/// Turns HTML of any quality into a document. It follows how browsers recover
/// from missing and misplaced tags closely enough for prose, and looks at
/// structure only: styles and scripts are skipped, nothing is loaded or run.
struct HTMLReader {
    static func read(_ html: String, job: ConversionJob) throws -> [DocumentBlock] {
        var parser = HTMLTreeParser(html, job: job)
        let root = try parser.parse()
        let body = root.find("body") ?? root
        return Self.blocks(in: body, style: [])
    }

    // MARK: Tree to document

    private static let blockTags: Set<String> = [
        "address", "article", "aside", "blockquote", "body", "center", "dd", "details", "dialog", "div", "dl", "dt",
        "fieldset", "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "html",
        "li", "main", "nav", "ol", "p", "pre", "section", "summary", "table", "ul", "tr", "td", "th", "tbody", "thead",
        "tfoot", "caption",
    ]
    private static let skipped: Set<String> = [
        "script", "style", "head", "title", "template", "iframe", "object", "embed", "canvas", "audio", "video", "svg",
        "select", "textarea", "button", "noscript",
    ]

    private static func blocks(in node: HTMLNode, style: TextStyle) -> [DocumentBlock] {
        var result: [DocumentBlock] = []
        var run: [DocumentInline] = []
        func flush() {
            let tidy = run.tidied()
            if !tidy.isBlank { result.append(.paragraph(tidy)) }
            run = []
        }
        for child in node.children {
            guard case let .element(element) = child else {
                if case let .text(text) = child { run.append(.text(collapse(text), style)) }
                continue
            }
            if skipped.contains(element.name) { continue }
            guard blockTags.contains(element.name) || element.holdsBlocks(blockTags) else {
                run += inlines(for: element, style: style)
                continue
            }
            flush()
            result += block(element, style: style)
        }
        flush()
        return result
    }

    private static func block(_ element: HTMLNode, style: TextStyle) -> [DocumentBlock] {
        switch element.name {
        case "h1", "h2", "h3", "h4", "h5", "h6":
            let content = inlines(in: element, style: style).tidied()
            return content.isBlank ? [] : [.heading(level: Int(element.name.dropFirst()) ?? 1, content)]
        case "hr": return [.rule]
        case "pre":
            var text = element.allText
            if text.hasPrefix("\n") { text.removeFirst() }
            while text.hasSuffix("\n") { text.removeLast() }
            let code = element.children.lazy.compactMap { child -> HTMLNode? in
                if case let .element(node) = child, node.name == "code" { return node }
                return nil
            }.first
            let classes = (code?.attributes["class"] ?? element.attributes["class"] ?? element.attributes["lang"] ?? "").split(separator: " ")
            let language = classes.first { $0.hasPrefix("language-") }.map { String($0.dropFirst(9)) }
                ?? element.attributes["lang"] ?? ""
            return [.code(text, language: language)]
        case "blockquote": return [.quote(blocks(in: element, style: style))]
        case "ul", "ol": return [list(element, style: style)]
        case "dl":
            return element.elements.flatMap { child -> [DocumentBlock] in
                switch child.name {
                case "dt": return [.paragraph(inlines(in: child, style: style.union(.bold)).tidied())]
                case "dd": return [.quote(blocks(in: child, style: style))]
                default: return blocks(in: child, style: style)
                }
            }
        case "table": return table(element, style: style)
        case "li":
            // Outside any list: still an item to the person who wrote it.
            return [.list(isOrdered: false, start: 1, items: [blocks(in: element, style: style)])]
        default: return blocks(in: element, style: self.style(element, style))
        }
    }

    private static func list(_ element: HTMLNode, style: TextStyle) -> DocumentBlock {
        var items: [[DocumentBlock]] = []
        for child in element.elements {
            if child.name == "li" {
                items.append(blocks(in: child, style: style))
            } else if child.name == "ul" || child.name == "ol" {
                // A list directly inside a list belongs to the item above it.
                let nested = list(child, style: style)
                if items.isEmpty { items.append([nested]) } else { items[items.count - 1].append(nested) }
            }
        }
        let start = element.attributes["start"].flatMap { Int($0) } ?? 1
        return .list(isOrdered: element.name == "ol", start: max(0, min(start, 1_000_000)), items: items)
    }

    private static func table(_ element: HTMLNode, style: TextStyle) -> [DocumentBlock] {
        var rows: [[[DocumentInline]]] = []
        var hasHeader = false
        var before: [DocumentBlock] = []
        func visit(_ node: HTMLNode, inHead: Bool) {
            for child in node.elements {
                switch child.name {
                case "thead": visit(child, inHead: true)
                case "tbody", "tfoot": visit(child, inHead: false)
                case "caption": before += blocks(in: child, style: style)
                case "tr":
                    var cells: [[DocumentInline]] = []
                    var isHeaderRow = inHead
                    let columns = child.elements.filter { $0.name == "td" || $0.name == "th" }
                    if !columns.isEmpty, columns.allSatisfy({ $0.name == "th" }) { isHeaderRow = true }
                    for cell in columns {
                        cells.append(flatten(blocks(in: cell, style: style)))
                        let span = min(max(Int(cell.attributes["colspan"] ?? "1") ?? 1, 1), 100)
                        cells += [[DocumentInline]](repeating: [], count: span - 1)
                    }
                    if rows.isEmpty, isHeaderRow { hasHeader = true }
                    if !cells.isEmpty { rows.append(cells) }
                default: break
                }
            }
        }
        visit(element, inHead: false)
        return rows.isEmpty ? before : before + [.table(hasHeader: hasHeader, rows: rows)]
    }

    /// A table cell holds one flow of text in every format written here, so
    /// blocks inside one are joined with line breaks.
    static func flatten(_ blocks: [DocumentBlock]) -> [DocumentInline] {
        var result: [DocumentInline] = []
        for block in blocks {
            var part: [DocumentInline]
            switch block {
            case let .heading(_, content), let .paragraph(content): part = content
            case let .code(text, _): part = [.text(text, .code)]
            case let .quote(inner): part = flatten(inner)
            case let .list(isOrdered, start, items):
                part = []
                for (index, item) in items.enumerated() {
                    if !part.isEmpty { part.append(.lineBreak) }
                    part.append(.text(isOrdered ? "\(start + index). " : "• ", []))
                    part += flatten(item)
                }
            case let .table(_, rows):
                part = []
                for row in rows {
                    if !part.isEmpty { part.append(.lineBreak) }
                    part += row.enumerated().flatMap { ($0.offset > 0 ? [.text(" ", [])] : []) + $0.element }
                }
            case .rule: part = []
            }
            guard !part.isEmpty else { continue }
            if !result.isEmpty { result.append(.lineBreak) }
            result += part
        }
        return result
    }

    // MARK: Inline content

    private static func inlines(in node: HTMLNode, style: TextStyle) -> [DocumentInline] {
        node.children.flatMap { child -> [DocumentInline] in
            switch child {
            case let .text(text): return [.text(collapse(text), style)]
            case let .element(element): return skipped.contains(element.name) ? [] : inlines(for: element, style: style)
            }
        }
    }

    private static func inlines(for element: HTMLNode, style: TextStyle) -> [DocumentInline] {
        switch element.name {
        case "br": return [.lineBreak]
        case "img":
            guard let source = element.attributes["src"], !source.isEmpty else { return [] }
            return [.image(source: source, description: element.attributes["alt"] ?? "")]
        case "input":
            guard element.attributes["type"]?.lowercased() == "checkbox" else { return [] }
            return [.checkbox(element.attributes["checked"] != nil)]
        case "a":
            // The arrow back from a footnote works only on the page itself.
            if element.attributes["class"]?.contains("footnote-backref") == true { return [] }
            let content = inlines(in: element, style: style)
            guard let target = element.attributes["href"], !target.isEmpty, !content.isEmpty else { return content }
            return [.link(target.trimmingCharacters(in: .whitespacesAndNewlines), content)]
        case "q": return [.text("“", style)] + inlines(in: element, style: style) + [.text("”", style)]
        default:
            let inner = self.style(element, style)
            guard inner.contains(.code), !style.contains(.code) else { return inlines(in: element, style: inner) }
            return [.text(element.allText.replacingOccurrences(of: "\n", with: " "), inner)]
        }
    }

    private static func style(_ element: HTMLNode, _ style: TextStyle) -> TextStyle {
        switch element.name {
        case "b", "strong": return style.union(.bold)
        case "i", "em", "cite", "var", "dfn": return style.union(.italic)
        case "s", "del", "strike": return style.union(.strike)
        case "u", "ins": return style.union(.underline)
        case "code", "kbd", "samp", "tt": return style.union(.code)
        case "sup": return style.union(.superscript)
        case "sub": return style.union(.subscript)
        default: return style
        }
    }

    /// White space in HTML source is layout, not content. Non-breaking spaces
    /// are content.
    private static func collapse(_ text: String) -> String {
        var result = ""
        var wasSpace = false
        for character in text {
            let isSpace = character == " " || character == "\n" || character == "\t" || character == "\r" || character == "\u{0C}"
            if isSpace {
                if !wasSpace { result.append(" ") }
            } else {
                result.append(character)
            }
            wasSpace = isSpace
        }
        return result
    }
}

final class HTMLNode {
    enum Child {
        case element(HTMLNode)
        case text(String)
    }

    let name: String
    let attributes: [String: String]
    fileprivate(set) var children: [Child] = []

    init(name: String, attributes: [String: String] = [:]) {
        self.name = name
        self.attributes = attributes
    }

    var elements: [HTMLNode] {
        children.compactMap { if case let .element(node) = $0 { return node } else { return nil } }
    }

    var allText: String {
        children.map { child in
            switch child {
            case let .text(text): return text
            case let .element(node): return node.name == "br" ? "\n" : node.allText
            }
        }.joined()
    }

    func find(_ name: String) -> HTMLNode? {
        for node in elements {
            if node.name == name { return node }
            if let found = node.find(name) { return found }
        }
        return nil
    }

    /// Whether a block sits inside this inline element, as in `<a><div>`.
    fileprivate func holdsBlocks(_ blocks: Set<String>) -> Bool {
        elements.contains { blocks.contains($0.name) || $0.holdsBlocks(blocks) }
    }
}

/// A forgiving tokenizer and tree builder. Works on UTF-8 bytes; every step
/// moves forward, so any input ends.
private struct HTMLTreeParser {
    private static let void: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr",
    ]
    private static let rawText: Set<String> = ["script", "style", "textarea", "title", "iframe", "noembed", "noframes", "xmp"]
    /// Tags whose arrival closes an open element of the same kind.
    private static let closes: [String: (Set<String>, within: Set<String>)] = [
        "li": (["li"], ["ul", "ol"]), "dt": (["dt", "dd"], ["dl"]), "dd": (["dt", "dd"], ["dl"]),
        "tr": (["tr", "td", "th"], ["table"]), "td": (["td", "th"], ["tr", "table"]), "th": (["td", "th"], ["tr", "table"]),
        "tbody": (["thead", "tbody", "tr", "td", "th"], ["table"]), "tfoot": (["tbody", "thead", "tr", "td", "th"], ["table"]),
        "option": (["option"], ["select"]),
    ]
    private static let closesParagraph: Set<String> = [
        "address", "article", "aside", "blockquote", "div", "dl", "fieldset", "figure", "footer", "form", "h1", "h2", "h3",
        "h4", "h5", "h6", "header", "hr", "main", "nav", "ol", "p", "pre", "section", "table", "ul",
    ]
    /// Deeper nesting than any page has. Past this, tags stop nesting and only
    /// their text is kept, so the walk over the tree cannot overflow the stack.
    private static let maximumDepth = 200

    private let bytes: [UInt8]
    private let job: ConversionJob
    private var position = 0
    private let root = HTMLNode(name: "#root")
    private var stack: [HTMLNode] = []

    init(_ html: String, job: ConversionJob) {
        bytes = Array(html.utf8)
        self.job = job
        stack = [root]
    }

    mutating func parse() throws -> HTMLNode {
        var steps = 0
        while position < bytes.count {
            steps += 1
            if steps % 1024 == 0 { try job.checkpoint() }
            guard bytes[position] == UInt8(ascii: "<") else {
                let end = find(UInt8(ascii: "<"), from: position)
                addText(position..<end)
                position = end
                continue
            }
            readMarkup()
        }
        return root
    }

    private func find(_ byte: UInt8, from start: Int) -> Int {
        bytes[start...].firstIndex(of: byte) ?? bytes.count
    }

    private func find(_ text: String, from start: Int) -> Int? {
        let wanted = Array(text.utf8)
        guard bytes.count >= wanted.count, start <= bytes.count - wanted.count else { return nil }
        var index = start
        while index <= bytes.count - wanted.count {
            guard let next = bytes[index...].firstIndex(where: { $0 | 0x20 == wanted[0] | 0x20 }),
                  next <= bytes.count - wanted.count else { return nil }
            if (0..<wanted.count).allSatisfy({ bytes[next + $0] | 0x20 == wanted[$0] | 0x20 }) { return next }
            index = next + 1
        }
        return nil
    }

    private mutating func addText(_ range: Range<Int>) {
        guard !range.isEmpty else { return }
        let raw = String(decoding: bytes[range], as: UTF8.self)
        stack[stack.count - 1].children.append(.text(Self.unescape(raw)))
    }

    static func unescape(_ text: String) -> String {
        guard text.utf8.contains(UInt8(ascii: "&")) else { return text }
        let utf8 = Array(text.utf8)
        let result = utf8.withUnsafeBytes { notch_unescape_html($0.bindMemory(to: CChar.self).baseAddress, $0.count) }
        guard let result else { return text }
        defer { free(result) }
        return String(cString: result)
    }

    private mutating func readMarkup() {
        let next = position + 1 < bytes.count ? bytes[position + 1] : 0
        switch next {
        case UInt8(ascii: "!"):
            if bytes[position...].starts(with: Array("<!--".utf8)) {
                position = find("-->", from: position + 4).map { $0 + 3 } ?? bytes.count
            } else {
                position = min(bytes.count, find(UInt8(ascii: ">"), from: position) + 1)
            }
        case UInt8(ascii: "?"):
            position = min(bytes.count, find(UInt8(ascii: ">"), from: position) + 1)
        case UInt8(ascii: "/"):
            position += 2
            let name = readName()
            position = min(bytes.count, find(UInt8(ascii: ">"), from: position) + 1)
            close(name)
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"):
            position += 1
            let name = readName()
            let (attributes, isSelfClosed) = readAttributes()
            open(name, attributes, isSelfClosed: isSelfClosed)
        default:
            // A lone "<" is just that.
            addText(position..<position + 1)
            position += 1
        }
    }

    private mutating func readName() -> String {
        let start = position
        while position < bytes.count, !Self.isSpace(bytes[position]), bytes[position] != UInt8(ascii: ">"),
              bytes[position] != UInt8(ascii: "/") { position += 1 }
        return String(decoding: bytes[start..<min(position, start + 64)], as: UTF8.self).lowercased()
    }

    private static func isSpace(_ byte: UInt8) -> Bool { byte == 32 || (9...13).contains(byte) }

    private mutating func readAttributes() -> ([String: String], isSelfClosed: Bool) {
        var attributes: [String: String] = [:]
        var isSelfClosed = false
        while position < bytes.count {
            let byte = bytes[position]
            if byte == UInt8(ascii: ">") { position += 1; return (attributes, isSelfClosed) }
            if Self.isSpace(byte) { position += 1; continue }
            if byte == UInt8(ascii: "/") { isSelfClosed = true; position += 1; continue }
            isSelfClosed = false
            let start = position
            position += 1
            while position < bytes.count, !Self.isSpace(bytes[position]),
                  ![UInt8(ascii: "="), UInt8(ascii: ">"), UInt8(ascii: "/")].contains(bytes[position]) { position += 1 }
            let name = String(decoding: bytes[start..<position], as: UTF8.self).lowercased()
            while position < bytes.count, Self.isSpace(bytes[position]) { position += 1 }
            var value = ""
            if position < bytes.count, bytes[position] == UInt8(ascii: "=") {
                position += 1
                while position < bytes.count, Self.isSpace(bytes[position]) { position += 1 }
                value = readValue()
            }
            if attributes[name] == nil { attributes[name] = value }
        }
        return (attributes, isSelfClosed)
    }

    private mutating func readValue() -> String {
        guard position < bytes.count else { return "" }
        let quote = bytes[position]
        let start: Int, end: Int
        if quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") {
            start = position + 1
            end = find(quote, from: min(start, bytes.count))
            position = min(bytes.count, end + 1)
        } else {
            start = position
            while position < bytes.count, !Self.isSpace(bytes[position]), bytes[position] != UInt8(ascii: ">") { position += 1 }
            end = position
        }
        guard start < end else { return "" }
        return Self.unescape(String(decoding: bytes[start..<end], as: UTF8.self))
    }

    // MARK: Building

    private mutating func open(_ name: String, _ attributes: [String: String], isSelfClosed: Bool) {
        if Self.closesParagraph.contains(name) { closeImplied(["p"], within: ["table", "blockquote", "li", "td", "th", "div"]) }
        if let (others, within) = Self.closes[name] { closeImplied(others, within: within) }
        let node = HTMLNode(name: name, attributes: attributes)
        stack[stack.count - 1].children.append(.element(node))
        if Self.rawText.contains(name), !isSelfClosed {
            let end = find("</" + name, from: position) ?? bytes.count
            let text = String(decoding: bytes[position..<end], as: UTF8.self)
            node.children.append(.text(text))
            position = min(bytes.count, find(UInt8(ascii: ">"), from: end) + 1)
            return
        }
        guard !Self.void.contains(name), !(isSelfClosed && name == "p"), stack.count < Self.maximumDepth else { return }
        stack.append(node)
    }

    /// Closes the nearest of `names`, unless one of `within` is nearer: an item
    /// of an inner list must not end the outer one.
    private mutating func closeImplied(_ names: Set<String>, within: Set<String>) {
        while let index = stack.indices.reversed().first(where: { names.contains(stack[$0].name) || within.contains(stack[$0].name) }),
              names.contains(stack[index].name), index > 0 {
            stack.removeSubrange(index...)
        }
    }

    private mutating func close(_ name: String) {
        guard let index = stack.indices.dropFirst().reversed().first(where: { stack[$0].name == name }) else {
            // A stray </p> or </br> still separates text in every browser.
            if name == "br" { stack[stack.count - 1].children.append(.element(HTMLNode(name: "br"))) }
            return
        }
        // A cell or table is a wall: tags inside it cannot close outside ones.
        let wall = stack.indices.dropFirst().reversed().first { ["table", "td", "th"].contains(stack[$0].name) } ?? 0
        guard index >= wall || ["table", "tr", "tbody", "thead", "tfoot"].contains(name) else { return }
        stack.removeSubrange(index...)
    }
}
