import Foundation

/// A document as HTML.
enum HTMLWriter {
    static func body(_ blocks: [DocumentBlock]) -> String {
        blocks.map(block).joined(separator: "\n")
    }

    private static func block(_ block: DocumentBlock) -> String {
        switch block {
        case let .heading(level, content):
            let level = min(max(level, 1), 6)
            return "<h\(level)>\(inline(content))</h\(level)>"
        case let .paragraph(content): return "<p>\(inline(content))</p>"
        case let .code(text, language):
            let name = language.isEmpty ? "" : " class=\"language-\(language.xmlEscaped)\""
            return "<pre><code\(name)>\(text.xmlEscaped)\n</code></pre>"
        case let .quote(inner): return "<blockquote>\n\(body(inner))\n</blockquote>"
        case let .list(isOrdered, start, items):
            let tag = isOrdered ? "ol" : "ul"
            let first = isOrdered && start != 1 ? " start=\"\(start)\"" : ""
            let rows = items.map { "<li>\(item($0))</li>" }.joined(separator: "\n")
            return "<\(tag)\(first)>\n\(rows)\n</\(tag)>"
        case let .table(hasHeader, rows):
            let width = rows.map(\.count).max() ?? 0
            let lines = rows.enumerated().map { index, row -> String in
                let tag = hasHeader && index == 0 ? "th" : "td"
                let cells = (0..<width).map { "<\(tag)>\($0 < row.count ? inline(row[$0]) : "")</\(tag)>" }.joined()
                return "<tr>\(cells)</tr>"
            }
            guard hasHeader, let head = lines.first else { return "<table>\n<tbody>\n\(lines.joined(separator: "\n"))\n</tbody>\n</table>" }
            return "<table>\n<thead>\n\(head)\n</thead>\n<tbody>\n\(lines.dropFirst().joined(separator: "\n"))\n</tbody>\n</table>"
        case .rule: return "<hr>"
        }
    }

    /// A one-paragraph item is written tight, without its own `<p>`.
    private static func item(_ blocks: [DocumentBlock]) -> String {
        guard case let .paragraph(content)? = blocks.first else { return body(blocks) }
        let rest = blocks.dropFirst()
        return inline(content) + (rest.isEmpty ? "" : "\n" + body(Array(rest)))
    }

    static func inline(_ content: [DocumentInline]) -> String {
        content.map { inline -> String in
            switch inline {
            case let .text(text, style): return wrap(text.xmlEscaped, style)
            case .lineBreak: return "<br>"
            case let .link(target, children): return "<a href=\"\(target.xmlEscaped)\">\(self.inline(children))</a>"
            case let .image(source, description): return "<img src=\"\(source.xmlEscaped)\" alt=\"\(description.xmlEscaped)\">"
            case let .checkbox(isOn): return "<input type=\"checkbox\" disabled\(isOn ? " checked" : "")> "
            }
        }.joined()
    }

    private static func wrap(_ text: String, _ style: TextStyle) -> String {
        let tags: [(TextStyle, String)] = [
            (.code, "code"), (.superscript, "sup"), (.subscript, "sub"), (.underline, "u"),
            (.strike, "del"), (.italic, "em"), (.bold, "strong"),
        ]
        return tags.reduce(text) { style.contains($1.0) ? "<\($1.1)>\($0)</\($1.1)>" : $0 }
    }

    /// A whole page: A4 with 2 cm margins, matching the Word output, and the
    /// rules that keep headings with their text and tables in one piece.
    static func page(_ body: String, title: String) -> String {
        """
        <!doctype html>
        <html><head><meta charset="utf-8"><title>\(title.xmlEscaped)</title>
        <style>
          @page { size: A4; margin: 2cm; }
          body { font-family: -apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif;
                 line-height: 1.6; color: #0f172a; margin: 0; padding: 0;
                 -webkit-text-size-adjust: none; font-size: 11pt; overflow-wrap: break-word; }
          h1, h2, h3, h4, h5, h6 { line-height: 1.25; margin: 1.4em 0 0.5em; font-weight: 600; }
          h1 { font-size: 2em; margin-top: 0; }
          h2 { font-size: 1.5em; }
          h3 { font-size: 1.22em; }
          h4 { font-size: 1.06em; }
          h5 { font-size: 1em; }
          h6 { font-size: 0.92em; color: #475569; }
          code, pre { font-family: Menlo, monospace; font-size: 0.88em; }
          code { background: #f1f5f9; padding: 0.15em 0.35em; border-radius: 3px; }
          pre { background: #f1f5f9; padding: 1em; border-radius: 6px; white-space: pre-wrap;
                word-wrap: break-word; }
          pre code { background: none; padding: 0; font-size: 1em; }
          blockquote { margin: 1em 0; padding-left: 1em; border-left: 3px solid #cbd5e1; color: #475569; }
          table { border-collapse: collapse; width: 100%; margin: 1em 0; }
          th, td { border: 1px solid #cbd5e1; padding: 0.45em 0.7em; text-align: left;
                   vertical-align: top; }
          th { background: #f1f5f9; }
          img { max-width: 100%; }
          hr { border: none; border-top: 1px solid #cbd5e1; margin: 1.5em 0; }
          h1, h2, h3, h4, h5, h6 { break-after: avoid-page; page-break-after: avoid; }
          pre, blockquote, table, figure, tr, li { break-inside: avoid; page-break-inside: avoid; }
          thead { display: table-header-group; }
          p { orphans: 3; widows: 3; }
        </style></head><body>
        \(body)
        </body></html>

        """
    }
}

/// A document as GitHub-flavoured Markdown.
enum MarkdownWriter {
    static func text(_ blocks: [DocumentBlock]) -> String {
        let body = lines(blocks).joined(separator: "\n")
        return body.isEmpty ? "" : body + "\n"
    }

    private static func lines(_ blocks: [DocumentBlock]) -> [String] {
        var result: [String] = []
        var previous: DocumentBlock?
        for block in blocks {
            if let previous {
                result.append("")
                // Two lists in a row would otherwise run together as one.
                if case let .list(before, _, _) = previous, case let .list(now, _, _) = block, before == now { result += ["<!-- -->", ""] }
            }
            result += lines(block)
            previous = block
        }
        return result
    }

    private static func lines(_ block: DocumentBlock) -> [String] {
        switch block {
        case let .heading(level, content):
            return [String(repeating: "#", count: min(max(level, 1), 6)) + " " + inline(content).replacingOccurrences(of: "\n", with: " ")]
        case let .paragraph(content):
            return inline(content).components(separatedBy: "\n").map(protectStart)
        case let .code(text, language):
            let fence = String(repeating: "`", count: max(3, longestRun(of: "`", in: text) + 1))
            return [fence + language] + text.components(separatedBy: "\n") + [fence]
        case let .quote(inner):
            return lines(inner).map { $0.isEmpty ? ">" : "> " + $0 }
        case let .list(isOrdered, start, items):
            let isLoose = items.contains { $0.filter(isParagraph).count > 1 }
            var result: [String] = []
            for (index, item) in items.enumerated() {
                if isLoose, index > 0 { result.append("") }
                let marker = isOrdered ? "\(start + index). " : "- "
                let indent = String(repeating: " ", count: marker.count)
                let body = isLoose ? lines(item) : item.flatMap { lines($0) }
                result.append(marker + (body.first ?? ""))
                result += body.dropFirst().map { $0.isEmpty ? "" : indent + $0 }
            }
            return result
        case let .table(_, rows): return table(rows)
        case .rule: return ["---"]
        }
    }

    private static func isParagraph(_ block: DocumentBlock) -> Bool {
        if case .paragraph = block { return true }
        return false
    }

    /// Markdown tables always have a header, so the first row becomes it.
    private static func table(_ rows: [[[DocumentInline]]]) -> [String] {
        let width = rows.map(\.count).max() ?? 0
        guard width > 0 else { return [] }
        func line(_ row: [[DocumentInline]], isHeader: Bool) -> String {
            let cells = (0..<width).map { column -> String in
                guard column < row.count else { return "" }
                let content = isHeader ? row[column].map(withoutBold) : row[column]
                return inline(content).replacingOccurrences(of: "  \n", with: "<br>").replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "|", with: "\\|")
            }
            return "| " + cells.joined(separator: " | ") + " |"
        }
        let divider = "| " + [String](repeating: "---", count: width).joined(separator: " | ") + " |"
        return [line(rows[0], isHeader: true), divider] + rows.dropFirst().map { line($0, isHeader: false) }
    }

    /// A header row is bold already.
    private static func withoutBold(_ inline: DocumentInline) -> DocumentInline {
        if case let .text(text, style) = inline { return .text(text, style.subtracting(.bold)) }
        return inline
    }

    // MARK: Inline

    static func inline(_ content: [DocumentInline]) -> String {
        content.map { inline -> String in
            switch inline {
            case let .text(text, style): return styled(text, style)
            case .lineBreak: return "  \n"
            case let .link(target, children):
                let label = self.inline(children)
                return label == target ? "<\(target)>" : "[\(label)](\(address(target)))"
            case let .image(source, description):
                return "![\(escape(description))](\(address(source)))"
            case let .checkbox(isOn): return isOn ? "[x] " : "[ ] "
            }
        }.joined()
    }

    private static func address(_ target: String) -> String {
        let clean = target.replacingOccurrences(of: "\n", with: "")
        let needsBrackets = clean.contains { " ()<>".contains($0) }
        return needsBrackets ? "<" + clean.replacingOccurrences(of: "<", with: "%3C").replacingOccurrences(of: ">", with: "%3E") + ">" : clean
    }

    private static func styled(_ text: String, _ style: TextStyle) -> String {
        if style.contains(.code) {
            guard !text.isEmpty else { return "" }
            let fence = String(repeating: "`", count: longestRun(of: "`", in: text) + 1)
            let pad = text.hasPrefix("`") || text.hasSuffix("`") ? " " : ""
            return fence + pad + text + pad + fence
        }
        var marks = ""
        if style.contains(.strike) { marks += "~~" }
        if style.contains(.bold) { marks += "**" }
        if style.contains(.italic) { marks += "*" }
        // Markdown has no mark of its own for these two and takes the HTML.
        for (kind, tag) in [(TextStyle.superscript, "sup"), (.subscript, "sub")] where style.contains(kind) {
            return "<\(tag)>" + styled(text, style.subtracting(kind)) + "</\(tag)>"
        }
        guard !marks.isEmpty else { return escape(text) }
        // Markers must touch the words they mark, so outer spaces move out.
        let leading = text.prefix(while: \.isWhitespace)
        let body = text.dropFirst(leading.count)
        let trailing = String(body.reversed().prefix(while: \.isWhitespace).reversed())
        let core = body.dropLast(trailing.count)
        guard !core.isEmpty else { return escape(text) }
        return leading + marks + escape(String(core)) + String(marks.reversed()) + trailing
    }

    private static func longestRun(of character: Character, in text: String) -> Int {
        var longest = 0, run = 0
        for next in text {
            run = next == character ? run + 1 : 0
            longest = max(longest, run)
        }
        return longest
    }

    private static func escape(_ text: String) -> String {
        var result = ""
        let characters = Array(text)
        for (index, character) in characters.enumerated() {
            switch character {
            case "\\", "`", "*", "[", "]", "<":
                result.append("\\")
            case "_":
                // Inside a word an underscore is plain text already.
                let before = index > 0 && (characters[index - 1].isLetter || characters[index - 1].isNumber)
                let after = index + 1 < characters.count && (characters[index + 1].isLetter || characters[index + 1].isNumber)
                if !(before && after) { result.append("\\") }
            case "~":
                if index + 1 < characters.count && characters[index + 1] == "~" { result.append("\\") }
            case "&":
                // Only where it would read as an entity.
                let rest = characters[(index + 1)...].prefix(12)
                if let end = rest.firstIndex(of: ";"), end > index + 1,
                   rest[..<end].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "#" }) { result.append("\\") }
            default: break
            }
            result.append(character)
        }
        return result
    }

    /// A paragraph that happens to start like a heading, list or quote.
    private static func protectStart(_ line: String) -> String {
        guard let first = line.first else { return line }
        if first == "#" || first == ">" { return "\\" + line }
        if "-+=".contains(first), line.dropFirst().first.map({ $0 == " " || $0 == first }) ?? true { return "\\" + line }
        let digits = line.prefix(while: \.isNumber)
        if !digits.isEmpty, digits.count < 10, let mark = line.dropFirst(digits.count).first, mark == "." || mark == ")",
           line.dropFirst(digits.count + 1).first.map(\.isWhitespace) ?? true {
            return digits + "\\" + line.dropFirst(digits.count)
        }
        return line
    }
}
