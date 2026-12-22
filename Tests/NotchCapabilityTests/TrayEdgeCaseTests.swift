import UniformTypeIdentifiers
import XCTest
@testable import NotchCapabilities

/// File tray edge cases (TRY rows in docs/edge-cases.md). Everything runs in a
/// fresh temporary folder: staging is redirected there, so nothing here can
/// touch the real tray folder in Application Support.
final class TrayEdgeCaseTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TrayEdgeCaseTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        TemporaryShelfStorage.directoryOverride = root.appendingPathComponent("FileTray", isDirectory: true)
    }

    override func tearDownWithError() throws {
        TemporaryShelfStorage.directoryOverride = nil
        try? FileManager.default.removeItem(at: root)
    }

    private func file(_ name: String, contents: String = "fixture", in folder: URL? = nil) throws -> URL {
        let url = (folder ?? root).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
        return url
    }

    // MARK: - TRY-02: rename and move

    func testARenamedTrayFileIsStillFound() throws {
        let original = try file("draft.txt")
        let item = NotchShelfItem.file(url: original)
        let renamed = root.appendingPathComponent("final.txt")
        try FileManager.default.moveItem(at: original, to: renamed)

        XCTAssertEqual(item.url?.resolvingSymlinksInPath().path, renamed.resolvingSymlinksInPath().path)
        XCTAssertFalse(item.isMissingFile)
    }

    func testAMovedTrayFileIsStillFoundAndItsBookmarkIsRefreshed() throws {
        let original = try file("report.pdf")
        var item = NotchShelfItem.file(url: original)
        let folder = root.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let moved = folder.appendingPathComponent("report.pdf")
        try FileManager.default.moveItem(at: original, to: moved)

        XCTAssertEqual(item.url?.resolvingSymlinksInPath().path, moved.resolvingSymlinksInPath().path)
        item.refreshBookmarkIfNeeded()
        guard case let .file(_, fallback) = item.kind else { return XCTFail("not a file row") }
        // Whether or not macOS called the bookmark stale, the row still resolves.
        XCTAssertEqual(item.url?.resolvingSymlinksInPath().path, moved.resolvingSymlinksInPath().path)
        XCTAssertTrue(fallback.path.hasSuffix("report.pdf"))
    }

    // MARK: - TRY-01 / TRY-08: a deleted original

    func testADeletedOriginalIsReportedAsMissing() throws {
        let original = try file("gone.txt")
        let item = NotchShelfItem.file(url: original)
        XCTAssertFalse(item.isMissingFile)
        try FileManager.default.removeItem(at: original)
        XCTAssertTrue(item.isMissingFile)
    }

    func testAFolderAndAZeroByteFileAreNotMissing() throws {
        let folder = root.appendingPathComponent("Project", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let empty = try file("empty.txt", contents: "")
        XCTAssertFalse(NotchShelfItem.file(url: folder).isMissingFile)
        XCTAssertFalse(NotchShelfItem.file(url: empty).isMissingFile)
    }

    func testTextAndLinkRowsAreNeverMissing() {
        XCTAssertFalse(NotchShelfItem.text("hello").isMissingFile)
        XCTAssertFalse(NotchShelfItem.link(URL(string: "https://example.com")!).isMissingFile)
    }

    // MARK: - TRY-07: large text

    func testShortTextStaysInlineAndLongTextBecomesAFile() throws {
        XCTAssertTrue(ShelfDropService.storesInline("hello"))
        let long = String(repeating: "a", count: ShelfDropService.maximumInlineTextBytes + 1)
        XCTAssertFalse(ShelfDropService.storesInline(long))

        let item = try XCTUnwrap(ShelfDropService.textItem(long))
        XCTAssertTrue(item.isTemporary)
        let url = try XCTUnwrap(item.url)
        XCTAssertEqual(url.lastPathComponent, "Dropped Text.txt")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8).count, long.count)
    }

    // MARK: - TRY-03 / TRY-04 / TRY-05: promised files and web images

    func testAPromisedFileIsCopiedIntoTheTrayOnDisk() async throws {
        let source = try file("IMG_0001.mov", contents: String(repeating: "v", count: 4096))
        let provider = NSItemProvider()
        provider.suggestedName = "IMG_0001"
        provider.registerFileRepresentation(forTypeIdentifier: UTType.quickTimeMovie.identifier,
                                            fileOptions: [], visibility: .all) { completion in
            completion(source, false, nil)
            return nil
        }

        let items = await ShelfDropService.items(from: [provider])

        let item = try XCTUnwrap(items.first)
        XCTAssertTrue(item.isTemporary)
        let staged = try XCTUnwrap(item.url)
        XCTAssertEqual(staged.lastPathComponent, "IMG_0001.mov")
        XCTAssertTrue(staged.resolvingSymlinksInPath().path
            .hasPrefix(root.appendingPathComponent("FileTray").resolvingSymlinksInPath().path))
        XCTAssertEqual(try Data(contentsOf: staged).count, 4096)
    }

    func testAnImageFromAWebPageKeepsTheImageNotTheLink() async throws {
        let png = try file("cat.png", contents: "png-bytes")
        let provider = NSItemProvider()
        provider.registerObject(URL(string: "https://example.com/cat.png")! as NSURL, visibility: .all)
        provider.registerFileRepresentation(forTypeIdentifier: UTType.png.identifier,
                                            fileOptions: [], visibility: .all) { completion in
            completion(png, false, nil)
            return nil
        }

        let items = await ShelfDropService.items(from: [provider])

        let item = try XCTUnwrap(items.first)
        guard case .file = item.kind else { return XCTFail("kept \(item.kind) instead of the image") }
        XCTAssertEqual(item.url?.pathExtension, "png")
    }

    func testAPlainLinkStaysALink() async throws {
        let provider = NSItemProvider(object: URL(string: "https://example.com/page")! as NSURL)
        let items = await ShelfDropService.items(from: [provider])
        XCTAssertEqual(items.first?.kind, .link(URL(string: "https://example.com/page")!))
    }

    func testStagedNamesGainTheirTypesExtension() {
        let source = URL(fileURLWithPath: "/tmp/abc")
        XCTAssertEqual(ShelfDropService.stagedName(suggested: "Photo", source: source, preferredExtension: "heic"), "Photo.heic")
        XCTAssertEqual(ShelfDropService.stagedName(suggested: "Photo.jpg", source: source, preferredExtension: "heic"), "Photo.jpg")
        XCTAssertEqual(ShelfDropService.stagedName(suggested: nil, source: URL(fileURLWithPath: "/tmp/x.pdf"), preferredExtension: nil), "x.pdf")
    }

    // MARK: - TRY-06: a provider that never answers

    func testAProviderThatNeverAnswersTimesOut() async {
        let started = Date()
        let value: String? = await ShelfDropService.load(timeout: 0.2) { _ in
            // Never delivers, like a source app that quit mid-drag.
        }
        XCTAssertNil(value)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testALateAnswerAfterTheTimeoutIsIgnored() async {
        let value: String? = await ShelfDropService.load(timeout: 0.1) { deliver in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { deliver("late") }
        }
        XCTAssertNil(value)
        // Give the late callback time to fire; a double resume would trap.
        try? await Task.sleep(for: .milliseconds(500))
    }

    func testProvidersKeepTheirDragOrder() async throws {
        let first = try file("first.txt")
        let second = try file("second.txt")
        let items = await ShelfDropService.items(from: [NSItemProvider(object: first as NSURL),
                                                        NSItemProvider(object: second as NSURL)])
        XCTAssertEqual(items.compactMap(\.url).map(\.lastPathComponent), ["first.txt", "second.txt"])
    }

    // MARK: - TRY-10: a removed staged file outlives its row for a while

    func testRemovingAStagedFileWaitsForTheGracePeriod() throws {
        let staged = try XCTUnwrap(TemporaryShelfStorage.create(data: Data("x".utf8), suggestedName: "upload.zip"))
        TemporaryShelfStorage.remove(staged, after: 60)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path),
                      "an app still reading the file must not lose it the moment the row goes")
        TemporaryShelfStorage.remove(staged, after: 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.deletingLastPathComponent().path))
    }

    func testTheLaunchSweepKeepsReferencedItemsAndTheirConversionOutputs() throws {
        let kept = try XCTUnwrap(TemporaryShelfStorage.create(data: Data("a".utf8), suggestedName: "kept.png"))
        let orphan = try XCTUnwrap(TemporaryShelfStorage.create(data: Data("b".utf8), suggestedName: "orphan.png"))
        let convertedParent = try XCTUnwrap(TemporaryShelfStorage.create(data: Data("c".utf8), suggestedName: "photo.heic"))
        let output = try file("photo.png", in: convertedParent.deletingLastPathComponent().appendingPathComponent("converted"))
        let stranger = try file("notes.txt", in: root.appendingPathComponent("FileTray"))

        TemporaryShelfStorage.sweepUnreferenced(keeping: [kept, output])

        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stranger.path), "only per-item folders are swept")
    }

    func testRemovingAStagedDropKeepsTheConversionOutputsBesideIt() throws {
        let staged = try XCTUnwrap(TemporaryShelfStorage.create(data: Data("png".utf8), suggestedName: "Screenshot.png"))
        let output = try file("Screenshot.jpeg", in: staged.deletingLastPathComponent().appendingPathComponent("converted"))
        XCTAssertTrue(TemporaryShelfStorage.isStaged(output), "an output beside a staged drop is the tray's own copy")

        TemporaryShelfStorage.remove(staged, after: 0)

        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path),
                      "the output is a tray row of its own and must outlive the original's removal")

        TemporaryShelfStorage.remove(output, after: 0)

        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.deletingLastPathComponent().path),
                       "once nothing is left, the item folder goes too")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("FileTray").path),
                      "the tray folder itself is never removed")
    }

    func testRemoveIgnoresFilesOutsideTheTrayFolder() throws {
        let outside = try file("keep-me.txt")
        TemporaryShelfStorage.remove(outside, after: 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
    }
}
