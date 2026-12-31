import Foundation
import NotchConversionLibraries

/// Markdown, HTML and Word documents into each other and into PDF.
enum DocumentConverter {
    enum Format {
        case markdown, html, word

        init?(fileExtension: String) {
            switch fileExtension.lowercased() {
            case "md", "markdown": self = .markdown
            case "html", "htm": self = .html
            case "docx": self = .word
            default: return nil
            }
        }
    }

    static func convert(_ input: URL, from format: Format, to target: String, output: URL, job: ConversionJob) throws {
        let folder = input.deletingLastPathComponent()
        let title = input.deletingPathExtension().lastPathComponent
        switch target {
        case "html":
            try write(HTMLWriter.page(try htmlBody(input, format, job: job), title: title), to: output)
        case "pdf":
            // A web page keeps its own styling; the others get the house style.
            let html = format == .html
                ? try TextFile.read(input, isHTML: true)
                : HTMLWriter.page(try htmlBody(input, format, job: job), title: title)
            try PDFRenderer.render(html: html, folder: folder, to: output, job: job)
        case "md":
            try write(MarkdownWriter.text(try blocks(input, format, job: job)), to: output)
        case "docx":
            let content = try blocks(input, format, job: job)
            try WordWriter.write(content, to: output, title: title, pictures: DocumentPictures(folder: folder), job: job)
        default: throw ConversionError.failed("Can't convert a document to \(target)")
        }
    }

    private static func blocks(_ input: URL, _ format: Format, job: ConversionJob) throws -> [DocumentBlock] {
        switch format {
        case .word: return try WordReader.read(input, job: job)
        case .html: return try HTMLReader.read(try TextFile.read(input, isHTML: true), job: job)
        case .markdown: return try HTMLReader.read(try renderMarkdown(try TextFile.read(input)), job: job)
        }
    }

    private static func htmlBody(_ input: URL, _ format: Format, job: ConversionJob) throws -> String {
        switch format {
        case .word: return HTMLWriter.body(try WordReader.read(input, job: job))
        case .html: return HTMLWriter.body(try HTMLReader.read(try TextFile.read(input, isHTML: true), job: job))
        case .markdown: return try renderMarkdown(try TextFile.read(input))
        }
    }

    static func renderMarkdown(_ text: String) throws -> String {
        let bytes = Array(withoutFrontMatter(text).utf8)
        let html = bytes.withUnsafeBytes { notch_markdown_to_html($0.bindMemory(to: CChar.self).baseAddress, $0.count) }
        guard let html else { throw ConversionError.failed("Couldn't read this Markdown file") }
        defer { free(html) }
        return String(cString: html)
    }

    /// The `---` block of settings many note apps put first is not content.
    static func withoutFrontMatter(_ text: String) -> String {
        guard text.hasPrefix("---\n") else { return text }
        let lines = text.split(separator: "\n", maxSplits: 200, omittingEmptySubsequences: false)
        guard let end = lines.dropFirst().firstIndex(where: { $0 == "---" || $0 == "..." }),
              lines[1..<end].contains(where: { $0.contains(":") }),
              lines[1..<end].allSatisfy({ $0.contains(":") || $0.hasPrefix(" ") || $0.hasPrefix("-") || $0.hasPrefix("#") || $0.isEmpty })
        else { return text }
        return lines[(end + 1)...].joined(separator: "\n")
    }

    private static func write(_ text: String, to output: URL) throws {
        let file = try FileHandle(creating: output)
        try file.write(contentsOf: Data(text.utf8))
        try file.close()
    }
}
