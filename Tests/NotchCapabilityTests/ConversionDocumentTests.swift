import PDFKit
import XCTest
@testable import NotchCapabilities

/// Documents, converted and then read back by PDFKit, `textutil` and `unzip`.
final class ConversionDocumentTests: ConversionTestCase {
    private static let sample = """
    # Report & plan

    Intro with **bold**, *italic*, ~~gone~~, `inline code` and a [link](https://example.com/a?b=1&c=2). A snake_case_word stays whole.

    ## Lists

    - one
    - two
      - nested
        - deeper
    - three

    3. third
    4. fourth

    - [x] done
    - [ ] to do

    ### Code

    ```
    let x = 1 < 2
    \ttabbed()

    print("hi")
    ```

    > A quote with `code`

    | Name | Qty |
    | --- | --- |
    | Café | a \\| b |
    | **Bold** | 4 |

    ---

    Last line.
    """

    // MARK: - Markdown and Word

    func testMarkdownSurvivesATripThroughWord() throws {
        let source = try write(Self.sample, to: "report.md")
        let word = try convert(source, to: "docx")
        // Two readers that share nothing with this code.
        try run("/usr/bin/unzip", ["-tq", word.path])
        let text = try run("/usr/bin/textutil", ["-convert", "txt", "-stdout", word.path])
        for expected in ["Report & plan", "bold", "nested", "tabbed()", "Café", "a | b", "Last line."] {
            XCTAssertTrue(text.contains(expected), "Word file is missing “\(expected)”")
        }

        let back = try String(contentsOf: try convert(word, to: "md"), encoding: .utf8)
        XCTAssertEqual(back.trimmingCharacters(in: .newlines), Self.sample.trimmingCharacters(in: .newlines))
    }

    func testWordHeadingsAreRealHeadingsAndThePageIsA4() throws {
        let word = try convert(try write(Self.sample, to: "report.md"), to: "docx")
        let archive = try ZipReader(word, job: ConversionJob())
        let document = String(decoding: try XCTUnwrap(try archive.data("word/document.xml")), as: UTF8.self)
        XCTAssertTrue(document.contains("<w:pStyle w:val=\"Heading1\"/>"))
        XCTAssertTrue(document.contains("<w:pgSz w:w=\"11906\" w:h=\"16838\"/>"))
        XCTAssertTrue(document.contains("<w:hyperlink r:id="))
        for name in archive.entries.keys where name.hasSuffix(".xml") || name.hasSuffix(".rels") {
            XCTAssertNoThrow(try XMLDocument(data: try XCTUnwrap(try archive.data(name))), name)
        }
    }

    func testAPictureBesideTheDocumentGoesIntoWordAndOneOnTheWebDoesNot() throws {
        let picture = root.appendingPathComponent("pics/a b.png")
        try PictureFixture.save([PictureFixture.quarters(width: 40, height: 20)], as: "public.png", to: picture)
        try PictureFixture.save([PictureFixture.quarters(width: 40, height: 20)], as: "public.png",
                                to: root.deletingLastPathComponent().appendingPathComponent("outside-\(root.lastPathComponent).png"))
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent().appendingPathComponent("outside-\(root.lastPathComponent).png")) }
        let source = try write("""
        ![near](pics/a%20b.png)

        ![far](https://example.com/x.png)

        ![above](../outside-\(root.lastPathComponent).png)
        """, to: "doc.md")
        let word = try convert(source, to: "docx")
        let archive = try ZipReader(word, job: ConversionJob())
        XCTAssertEqual(archive.entries.keys.filter { $0.hasPrefix("word/media/") }, ["word/media/image1.png"], "only the picture in the folder")
        XCTAssertEqual(try archive.data("word/media/image1.png"), try Data(contentsOf: picture))
        let text = try run("/usr/bin/textutil", ["-convert", "txt", "-stdout", word.path])
        XCTAssertTrue(text.contains("[far: https://example.com/x.png]"))

        let html = try String(contentsOf: try convert(word, to: "html"), encoding: .utf8)
        XCTAssertTrue(html.contains("src=\"data:image/png;base64,"))
    }

    // MARK: - HTML

    func testUntidyHTMLBecomesTidyMarkdown() throws {
        let source = try write("""
        <!DOCTYPE html><html><head><title>x</title><style>p{}</style><script>var a = "<p>no</p>"</script></head>
        <body><p>Unclosed para<p>Second <b>bold <i>both</b></i> &copy; &eacute;<ul><li>a<li>b<ul><li>c</ul><li>d</ul>
        loose<br>next<table><tr><td>1<td>2<tr><td>3<td>4</table><pre><code class="language-js">if (a &lt; b) {
          x();
        }</code></pre></body></html>
        """, to: "page.html")
        let text = try String(contentsOf: try convert(source, to: "md"), encoding: .utf8)
        XCTAssertEqual(text, """
        Unclosed para

        Second **bold** ***both*** © é

        - a
        - b
          - c
        - d

        loose\u{20}\u{20}
        next

        | 1 | 2 |
        | --- | --- |
        | 3 | 4 |

        ```js
        if (a < b) {
          x();
        }
        ```

        """)
    }

    func testMarkdownToHTMLIsAWholePageWithAnEscapedTitle() throws {
        let html = try String(contentsOf: try convert(try write("# Hi\n\nThere", to: "a<b & c.md"), to: "html"), encoding: .utf8)
        XCTAssertTrue(html.hasPrefix("<!doctype html>"))
        XCTAssertTrue(html.contains("<title>a&lt;b &amp; c</title>"))
        XCTAssertTrue(html.contains("<h1>Hi</h1>"))
    }

    func testNoteAppFrontMatterIsNotContent() {
        XCTAssertEqual(DocumentConverter.withoutFrontMatter("---\ntitle: x\ntags: [a]\n---\n# Hi"), "# Hi")
        XCTAssertEqual(DocumentConverter.withoutFrontMatter("---\n\nA rule, then text\n\n---\n"), "---\n\nA rule, then text\n\n---\n")
    }

    // MARK: - PDF

    /// PDFs are laid out on the main thread, so the conversion runs on another.
    private func convertAsync(_ url: URL, to argument: String, job: ConversionJob = ConversionJob()) async throws -> FileConversionOutcome {
        let action = try action(argument, for: url)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: FileConversionService.execute(action: action, input: url, job: job))
            }
        }
    }

    func testDocumentsBecomeA4PagesOfSelectableText() async throws {
        let long = Self.sample + "\n\n" + (0..<40).map { "## Section \($0)\n\nParagraph number \($0). " + String(repeating: "Some text to fill the line. ", count: 20) }.joined(separator: "\n\n")
        let markdown = try write(long, to: "long.md")
        let word = try convert(markdown, to: "docx")
        for source in [markdown, word] {
            let outcome = try await convertAsync(source, to: "pdf")
            XCTAssertEqual(outcome.kind, .success, outcome.message)
            let pdf = try XCTUnwrap(outcome.outputs.first.flatMap(PDFDocument.init(url:)))
            XCTAssertGreaterThan(pdf.pageCount, 5)
            let box = try XCTUnwrap(pdf.page(at: 0)).bounds(for: .mediaBox)
            XCTAssertEqual(box.width, 595.28, accuracy: 0.1)
            XCTAssertEqual(box.height, 841.89, accuracy: 0.1)
            let text = try XCTUnwrap(pdf.string)
            XCTAssertTrue(text.contains("Report & plan"))
            for section in 0..<40 {
                XCTAssertTrue(text.contains("Paragraph number \(section)."), "section \(section) was cut or lost")
            }
            // A heading never sits alone at the foot of a page.
            for index in 0..<pdf.pageCount {
                let last = pdf.page(at: index)?.string?.split(separator: "\n").last ?? ""
                XCTAssertFalse(last.hasPrefix("Section "), "page \(index + 1) ends in a heading")
            }
        }
    }

    func testAHostilePageLoadsNothingAndRunsNothing() async throws {
        let server = try TinyServer()
        defer { server.stop() }
        try PictureFixture.save([PictureFixture.quarters(width: 40, height: 20)], as: "public.png", to: root.appendingPathComponent("near.png"))
        _ = try write("TOPSECRET", to: "secret.txt")
        let address = "http://127.0.0.1:\(server.port)"
        let page = try write("""
        <html><head><meta http-equiv="refresh" content="0;url=\(address)/refresh"><link rel="stylesheet" href="\(address)/a.css">
        <style>@import url("\(address)/b.css"); body { background: url(\(address)/c.png) }</style>
        <script src="\(address)/d.js"></script><script>document.write('SCRIPTRAN'); fetch('\(address)/e'); new Image().src='\(address)/f'</script></head>
        <body onload="document.body.innerHTML='LOADRAN'"><h1>Visible</h1><img src="\(address)/g.png" onerror="document.body.innerHTML='ERRORRAN'">
        <img src="near.png"><iframe src="\(address)/h"></iframe><iframe src="secret.txt"></iframe><iframe src="file://\(root.path)/secret.txt"></iframe>
        <object data="\(address)/i"></object><video src="\(address)/j.mp4" autoplay></video><p>End</p></body></html>
        """, to: "hostile.html")
        let outcome = try await convertAsync(page, to: "pdf")
        XCTAssertEqual(outcome.kind, .success, outcome.message)
        let text = try XCTUnwrap(outcome.outputs.first.flatMap(PDFDocument.init(url:))?.string)
        XCTAssertTrue(text.contains("Visible") && text.contains("End"), text)
        for sign in ["SCRIPTRAN", "LOADRAN", "ERRORRAN", "TOPSECRET"] { XCTAssertFalse(text.contains(sign), sign) }
        XCTAssertEqual(server.connections, 0, "not one connection was opened")
    }

    func testCancellingAPDFLeavesNothing() async throws {
        let source = try write((0..<3000).map { "Paragraph \($0) " + String(repeating: "words ", count: 60) }.joined(separator: "\n\n"), to: "huge.md")
        let job = ConversionJob()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) { job.cancel() }
        let started = Date()
        let outcome = try await convertAsync(source, to: "pdf", job: job)
        XCTAssertEqual(outcome.message, "Cancelled")
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertEqual(names(in: ""), ["huge.md"])
    }

    // MARK: - Bad input

    func testAZipBombIsStoppedLongBeforeItUnpacks() throws {
        let zeros = Data(count: 1024 * 1024)
        var packed = Data()
        let stream = try DeflateStream(raw: true) { packed += $0 }
        for _ in 0..<64 { try stream.write(zeros) }
        try stream.finish()
        XCTAssertThrowsError(try Deflate.rawDecompress(packed, limit: 10 * 1024 * 1024, job: ConversionJob())) { error in
            XCTAssertEqual(error as? ConversionError, .failed("The file unpacks to more than it should, so it was not opened"))
        }
        XCTAssertEqual(try Deflate.rawDecompress(packed, limit: 64 * 1024 * 1024, job: ConversionJob()).count, 64 * 1024 * 1024)
    }

    func testAWordFileThatDeclaresEntitiesIsRefused() throws {
        let url = root.appendingPathComponent("laughs.docx")
        let writer = try ZipWriter(url)
        var body = "<!DOCTYPE d [<!ENTITY a \"ha\">"
        for (name, previous) in zip("bcdefghij", "abcdefghi") {
            body += "<!ENTITY \(name) \"" + String(repeating: "&\(previous);", count: 10) + "\">"
        }
        body += "<!ENTITY f0 SYSTEM \"file:///etc/passwd\">]>"
        body += "<w:document xmlns:w=\"x\"><w:body><w:p><w:r><w:t>&j;&f0;</w:t></w:r></w:p></w:body></w:document>"
        try writer.add("word/document.xml", Data(body.utf8))
        try writer.finish()
        let outcome = FileConversionService.execute(action: try action("md", for: url), input: url)
        XCTAssertEqual(outcome.kind, .failure)
        XCTAssertEqual(outcome.message, "The file is damaged or incomplete")
    }

    func testDamagedDocumentsFailInPlainWords() throws {
        let word = try convert(try write(Self.sample, to: "good.md"), to: "docx")
        let bytes = [UInt8](try Data(contentsOf: word))
        var random = SeededGenerator(seed: 5)
        for round in 0..<80 {
            var damaged = bytes
            if round % 4 == 0 {
                damaged.removeLast(Int.random(in: 1..<damaged.count, using: &random))
            } else {
                for _ in 0..<(round % 7 + 1) { damaged[Int.random(in: 0..<damaged.count, using: &random)] = UInt8.random(in: 0...255, using: &random) }
            }
            let url = try write(Data(damaged), to: "damaged\(round).docx")
            let outcome = FileConversionService.execute(action: try action("md", for: url), input: url)
            if outcome.kind != .success { XCTAssertFalse(outcome.message.isEmpty) }
        }
        let locked = try write(Data([0xD0, 0xCF, 0x11, 0xE0] + [UInt8](repeating: 0, count: 600)), to: "locked.docx")
        XCTAssertEqual(FileConversionService.execute(action: try action("md", for: locked), input: locked).message,
                       "The file is password-protected or in an older Office format")
        let binary = try write(Data([0x61, 0, 0x62]), to: "binary.md")
        XCTAssertEqual(FileConversionService.execute(action: try action("html", for: binary), input: binary).message,
                       "The file doesn't contain readable text")
    }

    func testAbsurdlyNestedDocumentsDoNotOverflowTheStack() throws {
        let html = try write(String(repeating: "<div>", count: 50_000) + "deep" + String(repeating: "</div>", count: 50_000), to: "deep.html")
        XCTAssertEqual(try String(contentsOf: try convert(html, to: "md"), encoding: .utf8), "deep\n")
        let markdown = try write(String(repeating: "> ", count: 20_000) + "deep", to: "deep.md")
        XCTAssertTrue(try run("/usr/bin/textutil", ["-convert", "txt", "-stdout", try convert(markdown, to: "docx").path]).contains("deep"))
    }
}

/// Counts connections to a port on this Mac and answers none of them.
private final class TinyServer: @unchecked Sendable {
    let port: UInt16
    private let descriptor: Int32
    private let source: DispatchSourceRead
    private let lock = NSLock()
    private var count = 0
    var connections: Int { lock.withLock { count } }

    init() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        self.descriptor = descriptor
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                bind(descriptor, address, length) == 0 && listen(descriptor, 16) == 0 && getsockname(descriptor, address, &length) == 0
            }
        }
        guard bound else { throw POSIXError(.EADDRNOTAVAIL) }
        port = UInt16(bigEndian: address.sin_port)
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .global())
        source.setEventHandler { [weak self] in
            let client = accept(descriptor, nil, nil)
            if client >= 0 { close(client) }
            self?.lock.withLock { self?.count += 1 }
        }
        source.resume()
    }

    func stop() {
        source.cancel()
        close(descriptor)
    }
}
