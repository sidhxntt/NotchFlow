import XCTest
@testable import NotchCapabilities

/// The extension → actions mapping decides what the tray offers. It is pure
/// string logic, so it is pinned here; the conversions themselves are run for
/// real in the `Conversion…Tests` files.
final class FileConversionServiceTests: XCTestCase {
    /// Everything a current Mac can do, so the answers do not depend on the
    /// machine running the tests.
    private static let everything = FileConversionCatalog.Capabilities(
        writesHEIC: true, writesAVIF: true, readsJPEGXL: true, readsOggOpus: true, readsOggVorbis: true)
    /// The least a supported Mac might do.
    private static let least = FileConversionCatalog.Capabilities(
        writesHEIC: false, writesAVIF: false, readsJPEGXL: false, readsOggOpus: false, readsOggVorbis: false)

    private func actions(_ ext: String) -> [FileConversionAction] {
        FileConversionCatalog.actions(forExtension: ext, capabilities: Self.everything)
    }

    private func arguments(_ ext: String, tool: FileConversionAction.Tool) -> [String] {
        actions(ext).filter { $0.tool == tool }.map(\.argument)
    }

    // MARK: - Documents and data

    func testDocumentsOfferTheOtherDocumentFormats() {
        XCTAssertEqual(arguments("md", tool: .convert), ["docx", "pdf", "html"])
        XCTAssertEqual(actions("markdown"), actions("md"))
        XCTAssertEqual(arguments("docx", tool: .convert), ["md", "pdf", "html"])
        XCTAssertEqual(arguments("html", tool: .convert), ["pdf", "md", "docx"])
        XCTAssertEqual(actions("htm"), actions("html"))
        XCTAssertEqual(actions("md").count, 3, "no image, background or compression story for a text file")
    }

    func testDataOffersTheOtherDataFormats() {
        XCTAssertEqual(arguments("csv", tool: .convert), ["json", "yaml", "xlsx"])
        XCTAssertEqual(arguments("tsv", tool: .convert), ["csv", "json", "yaml", "xlsx"])
        XCTAssertEqual(arguments("json", tool: .convert), ["csv", "yaml", "xlsx"])
        XCTAssertEqual(arguments("yml", tool: .convert), ["json", "csv", "xlsx"])
        XCTAssertEqual(arguments("xlsx", tool: .convert), ["csv", "json", "yaml"])
    }

    // MARK: - Images

    func testPngOffersConversionBackgroundRemovalAndCompression() {
        XCTAssertEqual(arguments("png", tool: .image), ["jpeg", "webp", "heic", "avif", "tiff", "pdf", "svg"])
        XCTAssertEqual(arguments("png", tool: .bg), ["transparent", "white", "black"])
        XCTAssertEqual(arguments("png", tool: .compress), ["normal", "super", "ultra"])
        XCTAssertTrue(arguments("png", tool: .convert).isEmpty)
    }

    func testRawAndIconFilesGetImageConversionOnly() {
        for source in ["cr2", "dng", "icns", "svg"] {
            XCTAssertFalse(actions(source).isEmpty, source)
            XCTAssertTrue(actions(source).allSatisfy { $0.tool == .image }, source)
        }
    }

    // MARK: - Video and audio

    func testVideoOffersPictureAndSoundTargetsAndCompression() {
        XCTAssertEqual(arguments("mov", tool: .convert), ["mp4", "gif", "mp3", "m4a", "wav"])
        XCTAssertEqual(arguments("mov", tool: .compress), ["normal", "super", "ultra"])
        XCTAssertEqual(arguments("mp4", tool: .convert), ["gif", "mp3", "m4a", "wav"], "not to itself")
        XCTAssertEqual(arguments("m2v", tool: .convert), ["mp4", "gif"], "a bare picture stream has no sound")
    }

    func testAudioOffersOnlyOtherAudioFormats() {
        XCTAssertEqual(arguments("wav", tool: .convert), ["mp3", "m4a"])
        XCTAssertEqual(arguments("mp3", tool: .convert), ["m4a", "wav"])
        XCTAssertEqual(arguments("flac", tool: .convert), ["mp3", "m4a", "wav"])
        XCTAssertTrue(actions("mp3").allSatisfy { $0.tool == .convert }, "audio is neither compressible nor an image")
    }

    func testFormatsMacOSCannotDecodeAreNotOffered() {
        for source in ["wmv", "asf", "ogv", "vob", "divx", "wma"] { XCTAssertTrue(actions(source).isEmpty, source) }
    }

    // MARK: - What an older macOS leaves out

    func testTheMenuShrinksToWhatThisMacCanDo() {
        func least(_ ext: String) -> [FileConversionAction] {
            FileConversionCatalog.actions(forExtension: ext, capabilities: Self.least)
        }
        XCTAssertEqual(least("png").filter { $0.tool == .image }.map(\.argument), ["jpeg", "webp", "tiff", "pdf", "svg"])
        XCTAssertTrue(least("heic").filter { $0.tool == .compress }.isEmpty)
        XCTAssertFalse(least("heic").isEmpty, "reading one never needs the encoder")
        XCTAssertTrue(least("avif").filter { $0.tool == .compress }.isEmpty)
        XCTAssertTrue(least("ogg").isEmpty)
        XCTAssertTrue(least("opus").isEmpty)
        XCTAssertTrue(least("jxl").isEmpty)
        XCTAssertEqual(least("mov"), actions("mov"))
    }

    // MARK: - Case and dot tolerance

    func testUppercaseExtensionsAndLeadingDotsBehaveTheSame() {
        XCTAssertEqual(actions("PNG"), actions("png"))
        XCTAssertEqual(actions("Mp4"), actions("mp4"))
        XCTAssertEqual(actions(".csv"), actions("csv"))
        let url = URL(fileURLWithPath: "/tmp/Some Folder/Report.PDF.md")
        XCTAssertEqual(FileConversionCatalog.actions(for: url), FileConversionCatalog.actions(forExtension: "md"))
    }

    func testUnknownExtensionsProduceNoActions() {
        for source in ["xyz", "", "app", "swift"] { XCTAssertTrue(actions(source).isEmpty, source) }
        // A folder or extensionless file arrives as an empty string.
        XCTAssertTrue(FileConversionCatalog.actions(for: URL(fileURLWithPath: "/tmp/Notes")).isEmpty)
    }

    // MARK: - No self-conversion

    private static var everySource: Set<String> {
        FileConversionCatalog.imageSources
            .union(FileConversionCatalog.videoSources)
            .union(FileConversionCatalog.audioSources)
            .union(FileConversionCatalog.backgroundSources)
            .union(FileConversionCatalog.compressImageSources)
            .union(FileConversionCatalog.documentTargets.keys)
            .union(FileConversionCatalog.dataTargets.keys)
    }

    func testNoFormatIsOfferedAConversionToItself() {
        for source in Self.everySource {
            let selfFormat = FileConversionCatalog.normalized(source)
            // `compress` writes the same format back on purpose, and `bg`
            // always writes PNG.
            for action in actions(source) where action.tool == .convert || action.tool == .image {
                XCTAssertNotEqual(FileConversionCatalog.normalized(action.outputExtension), selfFormat,
                                  "\(source) is offered a pointless conversion to \(action.argument)")
            }
        }
        XCTAssertFalse(arguments("jpg", tool: .image).contains("jpeg"))
        XCTAssertFalse(arguments("tif", tool: .image).contains("tiff"))
        XCTAssertFalse(arguments("heif", tool: .image).contains("heic"))
    }

    func testEveryActionHasADistinctIdentityAndALabel() {
        for source in Self.everySource {
            let list = actions(source)
            XCTAssertEqual(Set(list.map(\.id)).count, list.count, "\(source) produced duplicate menu identities")
            XCTAssertTrue(list.allSatisfy { !$0.label.isEmpty })
        }
    }

    // MARK: - Output locations

    func testEachToolWritesIntoItsOwnFolderBesideTheInput() {
        XCTAssertEqual(FileConversionAction.Tool.convert.outputFolder, "converted")
        XCTAssertEqual(FileConversionAction.Tool.image.outputFolder, "converted")
        XCTAssertEqual(FileConversionAction.Tool.bg.outputFolder, "no-bg")
        XCTAssertEqual(FileConversionAction.Tool.compress.outputFolder, "compressed")
    }

    func testExpectedOutputPaths() throws {
        func path(_ argument: String, _ file: String) throws -> String {
            let url = URL(fileURLWithPath: file)
            let action = try XCTUnwrap(actions(url.pathExtension).first { $0.argument == argument })
            return FileConversionCatalog.expectedOutputURL(for: action, input: url).path
        }
        XCTAssertEqual(try path("html", "/tmp/t/a.md"), "/tmp/t/converted/a.html")
        XCTAssertEqual(try path("webp", "/tmp/t/pic.png"), "/tmp/t/converted/pic.webp")
        // The background or level is part of the name, so variants never collide.
        XCTAssertEqual(try path("white", "/tmp/t/pic.png"), "/tmp/t/no-bg/pic-white.png")
        XCTAssertEqual(try path("ultra", "/tmp/t/pic.png"), "/tmp/t/compressed/pic-ultra.png")
        XCTAssertEqual(try path("normal", "/tmp/t/clip.MOV"), "/tmp/t/compressed/clip-normal.mov")
        // Containers that cannot be written come back as MP4.
        XCTAssertEqual(try path("normal", "/tmp/t/clip.mkv"), "/tmp/t/compressed/clip-normal.mp4")
    }

    // MARK: - Menu grouping

    func testConvertAndImageShareOneMenuSection() {
        XCTAssertEqual(FileConversionAction.Tool.convert.sectionTitle, FileConversionAction.Tool.image.sectionTitle)
        XCTAssertEqual(FileConversionAction.Tool.bg.sectionTitle, "Remove background")
        XCTAssertEqual(FileConversionAction.Tool.compress.sectionTitle, "Compress")
    }

    func testActionsAreOrderedConvertThenBackgroundThenCompress() throws {
        let tools = actions("jpg").map(\.tool)
        XCTAssertEqual(tools.first, .image)
        XCTAssertLessThan(try XCTUnwrap(tools.lastIndex(of: .image)), try XCTUnwrap(tools.firstIndex(of: .bg)))
        XCTAssertLessThan(try XCTUnwrap(tools.lastIndex(of: .bg)), try XCTUnwrap(tools.firstIndex(of: .compress)))
    }
}
