import Foundation

/// Writes a Word document: A4 with 2 cm margins, Word's own heading styles (so
/// the navigation pane and a table of contents work), and named styles for
/// code, which is what lets `WordReader` turn it back into Markdown intact.
final class WordWriter {
    /// Twentieths of a point.
    private static let pageWidth = 11_906, pageHeight = 16_838, margin = 1134
    private static let contentWidth = pageWidth - margin * 2
    /// English Metric Units per pixel at 96 dots per inch.
    private static let unitsPerPixel = 9525
    private static let contentWidthUnits = contentWidth * 635
    private static let contentHeightUnits = (pageHeight - margin * 2) * 635

    private let pictures: DocumentPictures
    private let job: ConversionJob
    private var relationships: [(id: String, type: String, target: String, isExternal: Bool)] = []
    private var links: [String: String] = [:]
    private var media: [(name: String, data: Data)] = []
    private var mediaBySource: [String: (id: String, width: Int, height: Int)?] = [:]
    /// Where each ordered list starts counting; every one is its own list.
    private var orderedStarts: [Int] = []
    private var drawings = 0

    private init(pictures: DocumentPictures, job: ConversionJob) {
        self.pictures = pictures
        self.job = job
    }

    static func write(_ blocks: [DocumentBlock], to output: URL, title: String, pictures: DocumentPictures, job: ConversionJob) throws {
        let writer = WordWriter(pictures: pictures, job: job)
        let body = try writer.blocks(blocks, Placement())
        let archive = try ZipWriter(output)
        try archive.add("[Content_Types].xml", Data(contentTypes.utf8))
        try archive.add("_rels/.rels", Data(packageRelationships.utf8))
        try archive.add("docProps/core.xml", Data(properties(title).utf8))
        try archive.add("word/document.xml", Data(document(body).utf8))
        try archive.add("word/styles.xml", Data(styles.utf8))
        try archive.add("word/numbering.xml", Data(writer.numbering.utf8))
        try archive.add("word/_rels/document.xml.rels", Data(writer.documentRelationships.utf8))
        for item in writer.media {
            try job.checkpoint()
            try archive.add("word/media/\(item.name)", item.data)
        }
        try archive.finish()
    }

    // MARK: Blocks

    /// Where a paragraph sits: how deep in quotes and lists.
    private struct Placement {
        var quoteDepth = 0
        /// Numbering id and level when the paragraph starts a list item.
        var item: (id: Int, level: Int)?
        /// Extra indentation for what follows inside an item.
        var indentation = 0
        var isTight = false
    }

    private func blocks(_ blocks: [DocumentBlock], _ placement: Placement) throws -> String {
        var result = ""
        for block in blocks {
            try job.checkpoint()
            result += try self.block(block, placement)
        }
        return result
    }

    private func block(_ block: DocumentBlock, _ placement: Placement) throws -> String {
        switch block {
        case let .heading(level, content):
            return paragraph(runs(content, []), style: "Heading\(min(max(level, 1), 6))", placement)
        case let .paragraph(content):
            return paragraph(runs(content, []), style: placement.quoteDepth > 0 ? "Quote" : nil, placement)
        case let .code(text, _):
            // A paragraph per line: Word has no preformatted block, and one run
            // with line feeds in it collapses to a single line.
            let lines = text.components(separatedBy: "\n")
            return lines.enumerated().map { index, line in
                var place = placement
                place.isTight = index < lines.count - 1
                if index > 0 { place.item = nil }
                return paragraph(run(line, []), style: "Code", place)
            }.joined()
        case let .quote(inner):
            var place = placement
            place.quoteDepth += 1
            return try blocks(inner, place)
        case let .list(isOrdered, start, items):
            return try list(isOrdered: isOrdered, start: start, items: items, placement)
        case let .table(hasHeader, rows): return table(hasHeader: hasHeader, rows)
        case .rule:
            return "<w:p><w:pPr><w:pBdr><w:bottom w:val=\"single\" w:sz=\"6\" w:space=\"1\" w:color=\"CBD5E1\"/></w:pBdr></w:pPr></w:p>"
        }
    }

    private func list(isOrdered: Bool, start: Int, items: [[DocumentBlock]], _ placement: Placement) throws -> String {
        let level = min(placement.item.map { $0.level + 1 } ?? placement.indentation / 720, 8)
        let id: Int
        if isOrdered {
            orderedStarts.append(start)
            id = orderedStarts.count + 1
        } else {
            id = 1
        }
        var result = ""
        for (index, item) in items.enumerated() {
            var place = Placement(quoteDepth: placement.quoteDepth, item: (id, level), indentation: 0,
                                  isTight: index < items.count - 1)
            if item.isEmpty { result += paragraph("", style: nil, place); continue }
            for block in item {
                result += try self.block(block, place)
                place.item = nil
                place.indentation = 720 * (level + 1)
            }
        }
        return result
    }

    private func paragraph(_ content: String, style: String?, _ placement: Placement) -> String {
        var properties = ""
        if let style { properties += "<w:pStyle w:val=\"\(style)\"/>" }
        if let item = placement.item {
            properties += "<w:numPr><w:ilvl w:val=\"\(item.level)\"/><w:numId w:val=\"\(item.id)\"/></w:numPr>"
        }
        if placement.quoteDepth > 0 {
            properties += "<w:pBdr><w:left w:val=\"single\" w:sz=\"12\" w:space=\"12\" w:color=\"CBD5E1\"/></w:pBdr>"
        }
        if placement.isTight { properties += "<w:spacing w:after=\"0\"/>" }
        let indentation = placement.indentation + 480 * placement.quoteDepth
        if indentation > 0, placement.item == nil { properties += "<w:ind w:left=\"\(indentation)\"/>" }
        return "<w:p>" + (properties.isEmpty ? "" : "<w:pPr>\(properties)</w:pPr>") + content + "</w:p>"
    }

    private func table(hasHeader: Bool, _ rows: [[[DocumentInline]]]) -> String {
        // Word stops at 63 columns.
        let width = min(rows.map(\.count).max() ?? 0, 63)
        guard width > 0 else { return "" }
        let column = Self.contentWidth / width
        var result = "<w:tbl><w:tblPr><w:tblStyle w:val=\"TableGrid\"/><w:tblW w:w=\"\(Self.contentWidth)\" w:type=\"dxa\"/>"
        result += "<w:tblLayout w:type=\"fixed\"/></w:tblPr><w:tblGrid>"
        result += String(repeating: "<w:gridCol w:w=\"\(column)\"/>", count: width) + "</w:tblGrid>"
        for (index, row) in rows.enumerated() {
            let isHeader = hasHeader && index == 0
            result += "<w:tr><w:trPr><w:cantSplit/>" + (isHeader ? "<w:tblHeader/>" : "") + "</w:trPr>"
            for position in 0..<width {
                let shade = isHeader ? "<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"F1F5F9\"/>" : ""
                let content = position < row.count ? runs(row[position], isHeader ? .bold : []) : ""
                result += "<w:tc><w:tcPr><w:tcW w:w=\"\(column)\" w:type=\"dxa\"/>\(shade)</w:tcPr>"
                result += "<w:p><w:pPr><w:spacing w:after=\"0\"/></w:pPr>\(content)</w:p></w:tc>"
            }
            result += "</w:tr>"
        }
        // Without something between them Word joins two tables into one.
        return result + "</w:tbl><w:p/>"
    }

    // MARK: Runs

    private func runs(_ content: [DocumentInline], _ outer: TextStyle, isLink: Bool = false) -> String {
        content.map { inline -> String in
            switch inline {
            case let .text(text, style): return run(text, style.union(outer), isLink: isLink)
            case .lineBreak: return "<w:r><w:br/></w:r>"
            case let .checkbox(isOn): return run(isOn ? "☑ " : "☐ ", outer)
            case let .link(target, children):
                // A link into the page itself means nothing once this is a
                // file of its own, so only its text stays.
                guard let address = Self.safeLink(target) else { return runs(children, outer) }
                return "<w:hyperlink r:id=\"\(linkID(address))\">\(runs(children, outer, isLink: true))</w:hyperlink>"
            case let .image(source, description): return picture(source, description, outer)
            }
        }.joined()
    }

    private func run(_ text: String, _ style: TextStyle, isLink: Bool = false) -> String {
        guard !text.isEmpty else { return "" }
        var properties = ""
        if style.contains(.code) { properties += "<w:rStyle w:val=\"CodeChar\"/>" } else if isLink { properties += "<w:rStyle w:val=\"Hyperlink\"/>" }
        if style.contains(.bold) { properties += "<w:b/>" }
        if style.contains(.italic) { properties += "<w:i/>" }
        if style.contains(.strike) { properties += "<w:strike/>" }
        if style.contains(.underline) { properties += "<w:u w:val=\"single\"/>" }
        if style.contains(.superscript) { properties += "<w:vertAlign w:val=\"superscript\"/>" }
        if style.contains(.subscript) { properties += "<w:vertAlign w:val=\"subscript\"/>" }
        let body = text.components(separatedBy: "\t")
            .map { $0.isEmpty ? "" : "<w:t xml:space=\"preserve\">\($0.xmlEscaped)</w:t>" }
            .joined(separator: "<w:tab/>")
        return "<w:r>" + (properties.isEmpty ? "" : "<w:rPr>\(properties)</w:rPr>") + body + "</w:r>"
    }

    private static func safeLink(_ target: String) -> String? {
        guard !target.hasPrefix("#") else { return nil }
        let scheme = target.prefix { $0 != ":" && $0 != "/" && $0 != "?" && $0 != "#" }
        let hasScheme = target.dropFirst(scheme.count).first == ":"
        guard hasScheme else { return target }
        return ["http", "https", "mailto", "tel", "ftp"].contains(scheme.lowercased()) ? target : nil
    }

    private func linkID(_ address: String) -> String {
        if let known = links[address] { return known }
        let id = relate("hyperlink", address, isExternal: true)
        links[address] = id
        return id
    }

    private func relate(_ type: String, _ target: String, isExternal: Bool = false) -> String {
        let id = "rId\(relationships.count + 10)"
        relationships.append((id, type, target, isExternal))
        return id
    }

    private func picture(_ source: String, _ description: String, _ style: TextStyle) -> String {
        guard let image = image(source) else {
            // Nothing is downloaded, so a picture on the web keeps its address.
            let label = description.isEmpty ? "image" : description
            let address = source.lowercased().hasPrefix("data:") ? "" : ": \(source)"
            return run("[\(label)\(address)]", style.union(.italic))
        }
        var width = image.width * Self.unitsPerPixel, height = image.height * Self.unitsPerPixel
        if width > Self.contentWidthUnits {
            height = Int(Double(height) * Double(Self.contentWidthUnits) / Double(width))
            width = Self.contentWidthUnits
        }
        if height > Self.contentHeightUnits {
            width = Int(Double(width) * Double(Self.contentHeightUnits) / Double(height))
            height = Self.contentHeightUnits
        }
        drawings += 1
        let size = "cx=\"\(max(width, 1))\" cy=\"\(max(height, 1))\""
        let name = "id=\"\(drawings)\" name=\"Picture \(drawings)\" descr=\"\(description.xmlEscaped)\""
        return """
        <w:r><w:drawing><wp:inline distT="0" distB="0" distL="0" distR="0"><wp:extent \(size)/><wp:docPr \(name)/>\
        <a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture"><pic:pic>\
        <pic:nvPicPr><pic:cNvPr \(name)/><pic:cNvPicPr/></pic:nvPicPr>\
        <pic:blipFill><a:blip r:embed="\(image.id)"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill>\
        <pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext \(size)/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr>\
        </pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r>
        """
    }

    private func image(_ source: String) -> (id: String, width: Int, height: Int)? {
        if let known = mediaBySource[source] { return known }
        var found: (id: String, width: Int, height: Int)?
        if let data = pictures.data(for: source), let picture = DocumentPictures.portable(data) {
            let name = "image\(media.count + 1).\(picture.fileExtension)"
            media.append((name, picture.bytes))
            found = (relate("image", "media/\(name)"), picture.width, picture.height)
        }
        mediaBySource[source] = .some(found)
        return found
    }

    // MARK: Fixed parts

    private static let schemas = "http://schemas.openxmlformats.org"
    private static let header = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"

    private static func document(_ body: String) -> String {
        header + """
        <w:document xmlns:w="\(schemas)/wordprocessingml/2006/main" xmlns:r="\(schemas)/officeDocument/2006/relationships" \
        xmlns:wp="\(schemas)/drawingml/2006/wordprocessingDrawing" xmlns:a="\(schemas)/drawingml/2006/main" \
        xmlns:pic="\(schemas)/drawingml/2006/picture"><w:body>\(body)\
        <w:sectPr><w:pgSz w:w="\(pageWidth)" w:h="\(pageHeight)"/>\
        <w:pgMar w:top="\(margin)" w:right="\(margin)" w:bottom="\(margin)" w:left="\(margin)" w:header="708" w:footer="708" w:gutter="0"/>\
        </w:sectPr></w:body></w:document>
        """
    }

    private static let contentTypes = header + """
    <Types xmlns="\(schemas)/package/2006/content-types"><Default Extension="rels" \
    ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/>\
    <Default Extension="png" ContentType="image/png"/><Default Extension="jpeg" ContentType="image/jpeg"/>\
    <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>\
    <Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>\
    <Override PartName="/word/numbering.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml"/>\
    <Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/></Types>
    """

    private static let packageRelationships = header + """
    <Relationships xmlns="\(schemas)/package/2006/relationships"><Relationship Id="rId1" \
    Type="\(schemas)/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/><Relationship Id="rId2" \
    Type="\(schemas)/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/></Relationships>
    """

    private static func properties(_ title: String) -> String {
        header + """
        <cp:coreProperties xmlns:cp="\(schemas)/package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/">\
        <dc:title>\(title.xmlEscaped)</dc:title></cp:coreProperties>
        """
    }

    private var documentRelationships: String {
        let base = "\(Self.schemas)/officeDocument/2006/relationships"
        var result = Self.header + "<Relationships xmlns=\"\(Self.schemas)/package/2006/relationships\">"
        result += "<Relationship Id=\"rId1\" Type=\"\(base)/styles\" Target=\"styles.xml\"/>"
        result += "<Relationship Id=\"rId2\" Type=\"\(base)/numbering\" Target=\"numbering.xml\"/>"
        for item in relationships {
            let mode = item.isExternal ? " TargetMode=\"External\"" : ""
            result += "<Relationship Id=\"\(item.id)\" Type=\"\(base)/\(item.type)\" Target=\"\(item.target.xmlEscaped)\"\(mode)/>"
        }
        return result + "</Relationships>"
    }

    private var numbering: String {
        func levels(_ body: (Int) -> String) -> String {
            (0..<9).map { level in
                "<w:lvl w:ilvl=\"\(level)\"><w:start w:val=\"1\"/>\(body(level))<w:lvlJc w:val=\"left\"/>"
                    + "<w:pPr><w:ind w:left=\"\(720 * (level + 1))\" w:hanging=\"360\"/></w:pPr></w:lvl>"
            }.joined()
        }
        var result = Self.header + "<w:numbering xmlns:w=\"\(Self.schemas)/wordprocessingml/2006/main\">"
        let bullets = ["•", "◦", "▪"]
        result += "<w:abstractNum w:abstractNumId=\"0\"><w:multiLevelType w:val=\"hybridMultilevel\"/>"
        result += levels { "<w:numFmt w:val=\"bullet\"/><w:lvlText w:val=\"\(bullets[$0 % 3])\"/>" } + "</w:abstractNum>"
        result += "<w:abstractNum w:abstractNumId=\"1\"><w:multiLevelType w:val=\"hybridMultilevel\"/>"
        result += levels { "<w:numFmt w:val=\"decimal\"/><w:lvlText w:val=\"%\($0 + 1).\"/>" } + "</w:abstractNum>"
        result += "<w:num w:numId=\"1\"><w:abstractNumId w:val=\"0\"/></w:num>"
        for (index, start) in orderedStarts.enumerated() {
            result += "<w:num w:numId=\"\(index + 2)\"><w:abstractNumId w:val=\"1\"/>"
            for level in 0..<9 {
                result += "<w:lvlOverride w:ilvl=\"\(level)\"><w:startOverride w:val=\"\(start)\"/></w:lvlOverride>"
            }
            result += "</w:num>"
        }
        return result + "</w:numbering>"
    }

    private static let styles: String = {
        var result = header + "<w:styles xmlns:w=\"\(schemas)/wordprocessingml/2006/main\"><w:docDefaults><w:rPrDefault><w:rPr>"
        result += "<w:rFonts w:ascii=\"Calibri\" w:hAnsi=\"Calibri\" w:eastAsia=\"Calibri\" w:cs=\"Calibri\"/><w:sz w:val=\"22\"/>"
        result += "</w:rPr></w:rPrDefault><w:pPrDefault><w:pPr><w:spacing w:after=\"160\" w:line=\"276\" w:lineRule=\"auto\"/>"
        result += "</w:pPr></w:pPrDefault></w:docDefaults>"
        result += "<w:style w:type=\"paragraph\" w:default=\"1\" w:styleId=\"Normal\"><w:name w:val=\"Normal\"/><w:qFormat/>"
        // Also on Normal: Quick Look and Pages ignore the document defaults.
        result += "<w:pPr><w:spacing w:after=\"160\" w:line=\"276\" w:lineRule=\"auto\"/></w:pPr></w:style>"
        result += "<w:style w:type=\"character\" w:default=\"1\" w:styleId=\"DefaultParagraphFont\"><w:name w:val=\"Default Paragraph Font\"/></w:style>"
        for (index, size) in [40, 32, 28, 25, 23, 22].enumerated() {
            let level = index + 1
            result += "<w:style w:type=\"paragraph\" w:styleId=\"Heading\(level)\"><w:name w:val=\"heading \(level)\"/>"
            result += "<w:basedOn w:val=\"Normal\"/><w:next w:val=\"Normal\"/><w:qFormat/><w:pPr><w:keepNext/><w:keepLines/>"
            result += "<w:spacing w:before=\"320\" w:after=\"120\"/><w:outlineLvl w:val=\"\(index)\"/></w:pPr>"
            result += "<w:rPr><w:b/><w:sz w:val=\"\(size)\"/></w:rPr></w:style>"
        }
        let mono = "<w:rFonts w:ascii=\"Menlo\" w:hAnsi=\"Menlo\" w:cs=\"Menlo\"/>"
        let shade = "<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"F1F5F9\"/>"
        result += "<w:style w:type=\"paragraph\" w:customStyle=\"1\" w:styleId=\"Code\"><w:name w:val=\"Code\"/><w:basedOn w:val=\"Normal\"/>"
        result += "<w:pPr>\(shade)</w:pPr><w:rPr>\(mono)<w:sz w:val=\"20\"/></w:rPr></w:style>"
        result += "<w:style w:type=\"character\" w:customStyle=\"1\" w:styleId=\"CodeChar\"><w:name w:val=\"CodeChar\"/>"
        result += "<w:rPr>\(mono)\(shade)</w:rPr></w:style>"
        result += "<w:style w:type=\"paragraph\" w:styleId=\"Quote\"><w:name w:val=\"Quote\"/><w:basedOn w:val=\"Normal\"/>"
        result += "<w:rPr><w:color w:val=\"475569\"/></w:rPr></w:style>"
        result += "<w:style w:type=\"character\" w:styleId=\"Hyperlink\"><w:name w:val=\"Hyperlink\"/>"
        result += "<w:rPr><w:color w:val=\"0563C1\"/><w:u w:val=\"single\"/></w:rPr></w:style>"
        result += "<w:style w:type=\"table\" w:default=\"1\" w:styleId=\"TableNormal\"><w:name w:val=\"Normal Table\"/><w:tblPr>"
        result += "<w:tblCellMar><w:left w:w=\"108\" w:type=\"dxa\"/><w:right w:w=\"108\" w:type=\"dxa\"/></w:tblCellMar></w:tblPr></w:style>"
        result += "<w:style w:type=\"table\" w:styleId=\"TableGrid\"><w:name w:val=\"Table Grid\"/><w:basedOn w:val=\"TableNormal\"/><w:tblPr><w:tblBorders>"
        for side in ["top", "left", "bottom", "right", "insideH", "insideV"] {
            result += "<w:\(side) w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"CBD5E1\"/>"
        }
        return result + "</w:tblBorders></w:tblPr></w:style></w:styles>"
    }()
}
