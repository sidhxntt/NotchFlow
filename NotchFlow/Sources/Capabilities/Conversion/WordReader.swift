import Foundation

/// Reads the text and structure of a Word document: headings, lists, tables,
/// links, pictures, emphasis and code. Layout is left behind.
final class WordReader {
    private struct ParagraphStyle {
        var name = ""
        var parent: String?
        var outlineLevel: Int?
        var numbering: (id: String, level: Int)?
    }

    private struct ListLevel {
        var isOrdered = false
        var isNumbered = true
        var start = 1
    }

    /// One paragraph with what decides its place in the document.
    private struct Paragraph {
        var content: [DocumentInline]
        var kind: Kind
        enum Kind: Equatable {
            case plain, code, quote, rule
            case heading(Int)
            case item(level: Int, isOrdered: Bool, start: Int, list: String)
        }
    }

    private let archive: ZipReader
    private let job: ConversionJob
    private let folder: String
    private var styles: [String: ParagraphStyle] = [:]
    private var characterStyles: [String: String] = [:]
    private var relationships: [String: (target: String, isExternal: Bool)] = [:]
    private var lists: [String: [Int: ListLevel]] = [:]
    private var footnotes: [String: XMLElementNode] = [:]
    private var usedFootnotes: [String] = []
    private var pictures: [String: String] = [:]

    static func read(_ url: URL, job: ConversionJob) throws -> [DocumentBlock] {
        let reader = try WordReader(url, job: job)
        return try reader.document()
    }

    private init(_ url: URL, job: ConversionJob) throws {
        archive = try ZipReader(url, job: job)
        self.job = job
        // The main part is almost always word/document.xml, but the package
        // says where it really is.
        var main = "word/document.xml"
        if let data = try archive.data("_rels/.rels") {
            let root = try XMLElementNode.parse(data, job: job)
            let target = root.children.first { $0.attributes["Type"]?.hasSuffix("/officeDocument") == true }?.attributes["Target"]
            if let target { main = target.hasPrefix("/") ? String(target.dropFirst()) : target }
        }
        guard archive.contains(main) else {
            throw ConversionError.failed("The file is damaged or isn't a real Word document")
        }
        folder = main.contains("/") ? String(main[..<main.lastIndex(of: "/")!]) + "/" : ""
        mainPart = main
        try readRelationships()
        try readStyles()
        try readNumbering()
        if let data = try archive.data(folder + "footnotes.xml") {
            for note in try XMLElementNode.parse(data, job: job).children where note.name == "w:footnote" {
                if note.attributes["w:type"] == nil, let id = note.attributes["w:id"] { footnotes[id] = note }
            }
        }
    }

    private let mainPart: String

    // MARK: Supporting parts

    private func readRelationships() throws {
        let name = mainPart.split(separator: "/").last.map(String.init) ?? mainPart
        guard let data = try archive.data("\(folder)_rels/\(name).rels") else { return }
        for item in try XMLElementNode.parse(data, job: job).children {
            guard let id = item.attributes["Id"], let target = item.attributes["Target"] else { continue }
            relationships[id] = (target, item.attributes["TargetMode"] == "External")
        }
    }

    private func readStyles() throws {
        guard let data = try archive.data(folder + "styles.xml") else { return }
        for style in try XMLElementNode.parse(data, job: job).children where style.name == "w:style" {
            guard let id = style.attributes["w:styleId"] else { continue }
            let name = style.first("w:name")?.attributes["w:val"]?.lowercased() ?? id.lowercased()
            if style.attributes["w:type"] == "character" { characterStyles[id] = name; continue }
            guard style.attributes["w:type"] == "paragraph" else { continue }
            var result = ParagraphStyle(name: name, parent: style.first("w:basedOn")?.attributes["w:val"])
            let properties = style.first("w:pPr")
            result.outlineLevel = properties?.first("w:outlineLvl")?.attributes["w:val"].flatMap { Int($0) }
            result.numbering = numbering(properties)
            styles[id] = result
        }
    }

    private func numbering(_ properties: XMLElementNode?) -> (id: String, level: Int)? {
        guard let node = properties?.first("w:numPr"), let id = node.first("w:numId")?.attributes["w:val"] else { return nil }
        return (id, node.first("w:ilvl")?.attributes["w:val"].flatMap { Int($0) } ?? 0)
    }

    private func readNumbering() throws {
        guard let data = try archive.data(folder + "numbering.xml") else { return }
        let root = try XMLElementNode.parse(data, job: job)
        var abstract: [String: [Int: ListLevel]] = [:]
        for node in root.children where node.name == "w:abstractNum" {
            var levels: [Int: ListLevel] = [:]
            for level in node.children where level.name == "w:lvl" {
                guard let index = level.attributes["w:ilvl"].flatMap({ Int($0) }) else { continue }
                let format = level.first("w:numFmt")?.attributes["w:val"] ?? "decimal"
                levels[index] = ListLevel(isOrdered: format != "bullet", isNumbered: format != "none",
                                          start: level.first("w:start")?.attributes["w:val"].flatMap { Int($0) } ?? 1)
            }
            if let id = node.attributes["w:abstractNumId"] { abstract[id] = levels }
        }
        for node in root.children where node.name == "w:num" {
            guard let id = node.attributes["w:numId"], let base = node.first("w:abstractNumId")?.attributes["w:val"] else { continue }
            var levels = abstract[base] ?? [:]
            for change in node.children where change.name == "w:lvlOverride" {
                guard let index = change.attributes["w:ilvl"].flatMap({ Int($0) }),
                      let start = change.first("w:startOverride")?.attributes["w:val"].flatMap({ Int($0) }) else { continue }
                levels[index]?.start = start
            }
            lists[id] = levels
        }
    }

    // MARK: The document

    private func document() throws -> [DocumentBlock] {
        guard let data = try archive.data(mainPart) else { throw RandomAccessFile.damaged }
        let root = try XMLElementNode.parse(data, job: job)
        guard let body = root.first("w:body") else { throw ConversionError.failed("The file is damaged or isn't a real Word document") }
        var result = try blocks(body)
        guard !usedFootnotes.isEmpty else { return result }
        result.append(.rule)
        for (index, id) in usedFootnotes.enumerated() {
            guard let note = footnotes[id] else { continue }
            let text = HTMLReader.flatten(try blocks(note)).tidied()
            result.append(.paragraph([.text("\(index + 1). ", [])] + text))
        }
        return result
    }

    private func blocks(_ container: XMLElementNode) throws -> [DocumentBlock] {
        var result: [DocumentBlock] = []
        var waiting: [Paragraph] = []
        func flush() {
            result += Self.group(waiting)
            waiting = []
        }
        func visit(_ node: XMLElementNode) throws {
            for child in node.children {
                switch child.name {
                case "w:p":
                    try job.checkpoint()
                    waiting.append(paragraph(child))
                case "w:tbl":
                    flush()
                    if let table = try table(child) { result.append(table) }
                case "w:sdt", "w:sdtContent", "w:ins", "w:moveTo", "w:customXml", "w:smartTag": try visit(child)
                default: break
                }
            }
        }
        try visit(container)
        flush()
        return result
    }

    private func table(_ node: XMLElementNode) throws -> DocumentBlock? {
        var rows: [[[DocumentInline]]] = []
        var hasHeader = false
        for row in node.children where row.name == "w:tr" {
            var cells: [[DocumentInline]] = []
            for cell in row.children where cell.name == "w:tc" {
                cells.append(HTMLReader.flatten(try blocks(cell)))
                let span = cell.first("w:tcPr")?.first("w:gridSpan")?.attributes["w:val"].flatMap { Int($0) } ?? 1
                cells += [[DocumentInline]](repeating: [], count: min(max(span, 1), 63) - 1)
            }
            if rows.isEmpty, row.first("w:trPr")?.first("w:tblHeader") != nil { hasHeader = true }
            if !cells.isEmpty { rows.append(cells) }
        }
        return rows.isEmpty ? nil : .table(hasHeader: hasHeader, rows: rows)
    }

    // MARK: Paragraphs

    private func paragraph(_ node: XMLElementNode) -> Paragraph {
        let properties = node.first("w:pPr")
        let kind = kind(properties)
        var content = inlines(node)
        if case .heading = kind { content = content.map(Self.withoutBold) }
        if kind == .plain, content.isBlank, properties?.first("w:pBdr")?.first("w:bottom") != nil {
            return Paragraph(content: [], kind: .rule)
        }
        // How `WordWriter` puts a task list's boxes into Word.
        if case .item = kind, case let .text(text, style)? = content.first, let mark = text.first, mark == "☑" || mark == "☐" {
            content[0] = .text(String(text.dropFirst()), style)
            content.insert(.checkbox(mark == "☑"), at: 0)
        }
        return Paragraph(content: kind == .code ? content : content.tidied(), kind: kind)
    }

    /// Follows a style up its parents until something decides.
    private func kind(_ properties: XMLElementNode?) -> Paragraph.Kind {
        var numbering = numbering(properties)
        var style = properties?.first("w:pStyle")?.attributes["w:val"]
        var visited = Set<String>()
        while let id = style, visited.insert(id).inserted, let known = styles[id] {
            let name = known.name
            if name == "code" || name == "source code" || name.hasPrefix("html preformatted") { return .code }
            if name == "title" { return .heading(1) }
            if name == "subtitle" { return .heading(2) }
            if name.hasPrefix("heading "), let level = Int(name.dropFirst(8)), (1...9).contains(level) { return .heading(min(level, 6)) }
            if name == "quote" || name == "intense quote" { return .quote }
            if let level = known.outlineLevel, level < 9 { return .heading(min(level + 1, 6)) }
            if numbering == nil { numbering = known.numbering }
            style = known.parent
        }
        if let level = properties?.first("w:outlineLvl")?.attributes["w:val"].flatMap({ Int($0) }), level < 9 { return .heading(min(level + 1, 6)) }
        if let numbering, numbering.id != "0", let level = lists[numbering.id]?[numbering.level], level.isNumbered {
            return .item(level: min(max(numbering.level, 0), 8), isOrdered: level.isOrdered, start: max(0, level.start), list: numbering.id)
        }
        return .plain
    }

    private static func withoutBold(_ inline: DocumentInline) -> DocumentInline {
        switch inline {
        case let .text(text, style): return .text(text, style.subtracting(.bold))
        case let .link(target, children): return .link(target, children.map(withoutBold))
        default: return inline
        }
    }

    /// Runs of code lines, quotes and list items become one block each.
    private static func group(_ paragraphs: [Paragraph]) -> [DocumentBlock] {
        var result: [DocumentBlock] = []
        var index = 0
        while index < paragraphs.count {
            let paragraph = paragraphs[index]
            switch paragraph.kind {
            case let .heading(level):
                if !paragraph.content.isBlank { result.append(.heading(level: level, paragraph.content)) }
                index += 1
            case .plain:
                if !paragraph.content.isBlank { result.append(.paragraph(paragraph.content)) }
                index += 1
            case .rule:
                result.append(.rule)
                index += 1
            case .code:
                var lines: [String] = []
                while index < paragraphs.count, paragraphs[index].kind == .code {
                    lines.append(paragraphs[index].content.plainText)
                    index += 1
                }
                result.append(.code(lines.joined(separator: "\n"), language: ""))
            case .quote:
                var inner: [DocumentBlock] = []
                while index < paragraphs.count, paragraphs[index].kind == .quote {
                    if !paragraphs[index].content.isBlank { inner.append(.paragraph(paragraphs[index].content)) }
                    index += 1
                }
                if !inner.isEmpty { result.append(.quote(inner)) }
            case .item:
                result.append(list(paragraphs, &index))
            }
        }
        return result
    }

    private static func list(_ paragraphs: [Paragraph], _ index: inout Int) -> DocumentBlock {
        guard case let .item(level, isOrdered, start, list) = paragraphs[index].kind else { preconditionFailure("not an item") }
        var items: [[DocumentBlock]] = []
        while index < paragraphs.count, case let .item(nextLevel, nextOrdered, _, nextList) = paragraphs[index].kind {
            if nextLevel < level { break }
            if nextLevel > level {
                let nested = self.list(paragraphs, &index)
                if items.isEmpty { items.append([nested]) } else { items[items.count - 1].append(nested) }
                continue
            }
            guard nextOrdered == isOrdered, nextList == list || !isOrdered else { break }
            items.append([.paragraph(paragraphs[index].content)])
            index += 1
        }
        return .list(isOrdered: isOrdered, start: start, items: items)
    }

    // MARK: Runs

    private func inlines(_ node: XMLElementNode) -> [DocumentInline] {
        node.children.flatMap { child -> [DocumentInline] in
            switch child.name {
            case "w:r": return run(child)
            case "w:hyperlink":
                let content = inlines(child)
                guard let id = child.attributes["r:id"], let link = relationships[id], !content.isEmpty else { return content }
                return [.link(link.target, content.map(Self.withoutLinkStyle))]
            case "w:ins", "w:moveTo", "w:smartTag", "w:sdt", "w:sdtContent", "w:fldSimple", "w:customXml", "w:dir", "w:bdo":
                return inlines(child)
            default: return []
            }
        }
    }

    /// The underline that comes from being a link, not from the writer.
    private static func withoutLinkStyle(_ inline: DocumentInline) -> DocumentInline {
        if case let .text(text, style) = inline { return .text(text, style.subtracting(.underline)) }
        return inline
    }

    private func run(_ node: XMLElementNode) -> [DocumentInline] {
        let style = textStyle(node.first("w:rPr"))
        var result: [DocumentInline] = []
        for child in node.children {
            switch child.name {
            case "w:t": result.append(.text(child.text, style))
            case "w:tab": result.append(.text("\t", style))
            case "w:noBreakHyphen": result.append(.text("\u{2011}", style))
            case "w:br", "w:cr":
                // A page break is layout.
                if child.attributes["w:type"] == nil || child.attributes["w:type"] == "textWrapping" { result.append(.lineBreak) }
            case "w:drawing", "w:pict", "w:object": result += picture(child)
            case "mc:AlternateContent":
                if let choice = child.first("mc:Choice") ?? child.first("mc:Fallback") {
                    result += choice.children.flatMap { $0.name == "w:drawing" || $0.name == "w:pict" ? picture($0) : [] }
                }
            case "w:footnoteReference":
                guard let id = child.attributes["w:id"], footnotes[id] != nil else { break }
                let number = usedFootnotes.firstIndex(of: id) ?? usedFootnotes.count
                if number == usedFootnotes.count { usedFootnotes.append(id) }
                result.append(.text("\(number + 1)", style.union(.superscript)))
            default: break
            }
        }
        return result
    }

    private func textStyle(_ properties: XMLElementNode?) -> TextStyle {
        guard let properties else { return [] }
        func isOn(_ name: String) -> Bool {
            guard let node = properties.first(name) else { return false }
            let value = node.attributes["w:val"]
            return value != "0" && value != "false" && value != "none"
        }
        var style: TextStyle = []
        if isOn("w:b") { style.insert(.bold) }
        if isOn("w:i") { style.insert(.italic) }
        if isOn("w:strike") || isOn("w:dstrike") { style.insert(.strike) }
        if isOn("w:u") { style.insert(.underline) }
        switch properties.first("w:vertAlign")?.attributes["w:val"] {
        case "superscript": style.insert(.superscript)
        case "subscript": style.insert(.subscript)
        default: break
        }
        switch properties.first("w:rStyle")?.attributes["w:val"].flatMap({ characterStyles[$0] }) {
        case "codechar", "code char", "verbatim char", "html code": style.insert(.code)
        case "strong": style.insert(.bold)
        case "emphasis": style.insert(.italic)
        default: break
        }
        return style
    }

    /// Pictures travel inside the result, as they did inside the document.
    private func picture(_ node: XMLElementNode) -> [DocumentInline] {
        let id = node.descendant("a:blip")?.attributes["r:embed"] ?? node.descendant("v:imagedata")?.attributes["r:id"]
        guard let id, let link = relationships[id], !link.isExternal else { return [] }
        let name = link.target.hasPrefix("/") ? String(link.target.dropFirst()) : folder + link.target
        let description = node.descendant("wp:docPr")?.attributes["descr"] ?? ""
        if let known = pictures[name] { return [.image(source: known, description: description)] }
        guard let packed = try? archive.data(name), let picture = DocumentPictures.portable(packed) else { return [] }
        let source = "data:image/\(picture.fileExtension);base64,\(picture.bytes.base64EncodedString())"
        pictures[name] = source
        return [.image(source: source, description: description)]
    }
}
