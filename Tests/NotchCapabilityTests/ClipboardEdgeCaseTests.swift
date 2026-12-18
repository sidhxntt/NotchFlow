import XCTest
@testable import NotchCapabilities

/// CLP-02, CLP-08, CLP-09, CLP-10 and CLP-15 from the edge-case pass.
final class ClipboardEdgeCaseTests: XCTestCase {
    // MARK: CLP-02 pasteboard privacy

    func testAllowedReadsForEveryReader() {
        for reader in [PasteboardReader.background, .userRequested] {
            XCTAssertEqual(PasteboardPrivacyGate.decision(state: .allowed, reader: reader,
                                                          backgroundAttemptUsed: true), .read)
        }
    }

    func testDeniedNeverReadsAndIsReportedAsDenied() {
        for reader in [PasteboardReader.background, .userRequested] {
            XCTAssertEqual(PasteboardPrivacyGate.decision(state: .denied, reader: reader,
                                                          backgroundAttemptUsed: false), .denied)
        }
    }

    func testAskingStateGivesBackgroundReadersOneSharedAttempt() {
        XCTAssertEqual(PasteboardPrivacyGate.decision(state: .asks, reader: .background,
                                                      backgroundAttemptUsed: false), .read)
        XCTAssertEqual(PasteboardPrivacyGate.decision(state: .asks, reader: .background,
                                                      backgroundAttemptUsed: true), .skip)
        XCTAssertEqual(PasteboardPrivacyGate.decision(state: .asks, reader: .userRequested,
                                                      backgroundAttemptUsed: true), .read)
    }

    @MainActor
    func testGateSpendsTheBackgroundAttemptOnlyWhileAsking() {
        var state = PasteboardAccessState.allowed
        let gate = PasteboardPrivacyGate(state: { state })
        XCTAssertEqual(gate.decision(for: .background), .read)
        XCTAssertFalse(gate.backgroundAttemptUsed)

        state = .asks
        XCTAssertEqual(gate.decision(for: .userRequested), .read)
        XCTAssertFalse(gate.backgroundAttemptUsed)
        XCTAssertEqual(gate.decision(for: .background), .read)
        XCTAssertTrue(gate.backgroundAttemptUsed)
        XCTAssertEqual(gate.decision(for: .background), .skip)

        state = .allowed
        XCTAssertEqual(gate.decision(for: .background), .read)
    }

    // MARK: CLP-08 pins survive a relaunch

    func testPinRecordsHoldPinnedTextOnly() {
        var store = ClipboardHistoryStore(limit: 10)
        store.record(.text("keep me"), sourceBundleID: "com.example", at: Date(timeIntervalSince1970: 1))
        store.record(.image(Data([1, 2, 3])), at: Date(timeIntervalSince1970: 2))
        store.record(.text("not pinned"), at: Date(timeIntervalSince1970: 3))
        for item in store.items where item.content != .text("not pinned") {
            store.setPinned(true, id: item.id)
        }

        XCTAssertEqual(store.pinRecords, [
            ClipboardPinRecord(text: "keep me", sourceBundleID: "com.example",
                               capturedAt: Date(timeIntervalSince1970: 1)),
        ])
    }

    func testRestoredPinsComeBackPinnedWithoutDuplicates() {
        var store = ClipboardHistoryStore(limit: 2)
        store.record(.text("already here"), at: Date(timeIntervalSince1970: 5))
        store.restorePins([
            ClipboardPinRecord(text: "already here", sourceBundleID: nil, capturedAt: Date(timeIntervalSince1970: 1)),
            ClipboardPinRecord(text: "from disk", sourceBundleID: nil, capturedAt: Date(timeIntervalSince1970: 2)),
            ClipboardPinRecord(text: "   ", sourceBundleID: nil, capturedAt: Date(timeIntervalSince1970: 3)),
        ])

        XCTAssertEqual(store.items.map(\.content), [.text("already here"), .text("from disk")])
        XCTAssertTrue(store.items.allSatisfy(\.isPinned))
    }

    @MainActor
    func testServiceWritesPinsAndALaterServiceReadsThemBack() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClipboardPins-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("ClipboardPins.json")

        let first = ClipboardHistoryService(isEnabled: true, limit: 5, persistsPreferences: false, pinsURL: url)
        // Never watch the real pasteboard from a test.
        first.stopObserving()
        first.record(.text("pinned note"))
        first.record(.text("loose note"))
        let pinned = try XCTUnwrap(first.items.first { $0.content == .text("pinned note") })
        first.setPinned(true, for: pinned)

        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let second = ClipboardHistoryService(isEnabled: false, limit: 5, persistsPreferences: false, pinsURL: url)
        XCTAssertEqual(second.items.map(\.content), [.text("pinned note")])
        XCTAssertEqual(second.items.first?.isPinned, true)

        let restored = try XCTUnwrap(second.items.first)
        second.setPinned(false, for: restored)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: CLP-09 bounded image memory

    func testOversizedImageIsNotRecorded() {
        var store = ClipboardHistoryStore(limit: 10, maxImageBytes: 4, imageByteBudget: 100)
        store.record(.image(Data(repeating: 0, count: 5)))
        XCTAssertTrue(store.items.isEmpty)
    }

    func testOldestUnpinnedImagesFallOutPastTheBudget() {
        var store = ClipboardHistoryStore(limit: 10, maxImageBytes: 10, imageByteBudget: 20)
        store.record(.image(Data(repeating: 1, count: 10)), at: Date(timeIntervalSince1970: 1))
        store.record(.text("text costs nothing"), at: Date(timeIntervalSince1970: 2))
        store.record(.image(Data(repeating: 2, count: 10)), at: Date(timeIntervalSince1970: 3))
        store.record(.image(Data(repeating: 3, count: 10)), at: Date(timeIntervalSince1970: 4))

        XCTAssertEqual(store.items.map(\.content), [
            .image(Data(repeating: 3, count: 10)),
            .image(Data(repeating: 2, count: 10)),
            .text("text costs nothing"),
        ])
    }

    // MARK: CLP-15 content kind

    func testFinderFileCopyIsAFileNotItsName() {
        XCTAssertEqual(ClipboardContentKind.classify(
            types: ["public.file-url", "public.utf8-plain-text"], string: "Report.pdf"), .file)
    }

    func testBrowserImageCopyIsAnImageNotItsAddress() {
        XCTAssertEqual(ClipboardContentKind.classify(
            types: ["public.tiff", "public.utf8-plain-text"], string: "https://example.com/cat.png"), .image)
        XCTAssertEqual(ClipboardContentKind.classify(types: ["public.png"], string: nil), .image)
    }

    func testSpreadsheetTextWithAPictureStaysText() {
        XCTAssertEqual(ClipboardContentKind.classify(
            types: ["public.utf8-plain-text", "public.png", "com.adobe.pdf"], string: "Q1\t120\nQ2\t140"), .text)
    }

    func testNothingReadableIsNil() {
        XCTAssertNil(ClipboardContentKind.classify(types: ["com.example.private"], string: nil))
    }

    // MARK: CLP-10 secret-shaped text

    func testSecretShapedTextIsFlagged() {
        for secret in ["sk-proj-abc123", "ghp_16C7e42F292c6912E7710c838347Ae178B4a", "AKIAIOSFODNN7EXAMPLE",
                       "Tr0ub4dor&3", "hunter2!Xy", "-----BEGIN OPENSSH PRIVATE KEY-----",
                       "d41d8cd98f00b204e9800998ecf8427e"] {
            XCTAssertTrue(ClipboardSecretShape.looksLikeSecret(secret), secret)
        }
    }

    func testOrdinaryNotesAreNotFlagged() {
        for note in ["buy milk tomorrow", "kal subah 9 baje call karna", "Remind me to call Priya at 5pm",
                     "https://example.com/a/b?c=1", "/Users/me/Documents/plan.md", "password",
                     "notebook", "Thanks!"] {
            XCTAssertFalse(ClipboardSecretShape.looksLikeSecret(note), note)
        }
    }

    // MARK: CLP-03, CLP-04, CLP-05 the selected-text probe

    func testTextOnlyClipboardsAreSafeToSnapshot() {
        XCTAssertTrue(SelectionProbePolicy.canSnapshot(itemTypes: []))
        XCTAssertTrue(SelectionProbePolicy.canSnapshot(itemTypes: [
            ["public.utf8-plain-text", "public.rtf", "public.html"],
        ]))
    }

    func testImagesPromisesAndHugeSelectionsSkipTheProbe() {
        XCTAssertFalse(SelectionProbePolicy.canSnapshot(itemTypes: [["public.utf8-plain-text", "public.tiff"]]))
        XCTAssertFalse(SelectionProbePolicy.canSnapshot(itemTypes: [["com.adobe.pdf"]]))
        XCTAssertFalse(SelectionProbePolicy.canSnapshot(itemTypes: [["com.apple.NSFilePromiseItemMetaData"]]))
        XCTAssertFalse(SelectionProbePolicy.canSnapshot(
            itemTypes: Array(repeating: ["public.file-url"], count: SelectionProbePolicy.maxItems + 1)))
    }

    func testFinderCopyIsNoSelection() {
        XCTAssertNil(SelectionProbePolicy.selection(
            types: ["public.file-url", "public.utf8-plain-text"], string: "Invoice.pdf"))
        XCTAssertNil(SelectionProbePolicy.selection(types: ["com.example.shapes"], string: nil))
        XCTAssertNil(SelectionProbePolicy.selection(types: ["public.utf8-plain-text"], string: "  \n"))
        XCTAssertEqual(SelectionProbePolicy.selection(types: ["public.utf8-plain-text"], string: "hello"), "hello")
    }

    func testALateChangeWithNoInputSinceTheProbeIsTheProbesCopy() {
        // Only the probe's own key press, 0.6 s ago.
        XCTAssertTrue(SelectionProbePolicy.isLateProbeCopy(secondsSinceUserInput: 0.6, secondsSinceProbe: 0.6))
        // The user pressed a key 0.1 s ago: their own copy.
        XCTAssertFalse(SelectionProbePolicy.isLateProbeCopy(secondsSinceUserInput: 0.1, secondsSinceProbe: 0.6))
        // Too long after the probe to be its answer.
        XCTAssertFalse(SelectionProbePolicy.isLateProbeCopy(secondsSinceUserInput: 5, secondsSinceProbe: 3))
    }
}
