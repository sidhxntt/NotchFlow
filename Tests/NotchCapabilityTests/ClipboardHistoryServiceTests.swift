import AppKit
import XCTest
@testable import NotchCapabilities

@MainActor
final class ClipboardHistoryServiceTests: XCTestCase {
    func testRecordingHonorsTheConfiguredLimitAndCanRestoreAnItem() {
        let service = ClipboardHistoryService(isEnabled: true, limit: 2, persistsPreferences: false)

        service.record(.text("one"), sourceBundleID: "com.example")
        service.record(.text("two"), sourceBundleID: "com.example")
        service.record(.text("three"), sourceBundleID: "com.example")

        XCTAssertEqual(service.items.map(\.content), [.text("three"), .text("two")])
        XCTAssertEqual(service.itemToRestore, .text("three"))
    }

    func testDisablingStopsCaptureButKeepsExistingHistoryAvailable() {
        let service = ClipboardHistoryService(isEnabled: true, limit: 10, persistsPreferences: false)
        service.record(.text("saved"))
        service.isEnabled = false
        service.record(.text("ignored"))

        XCTAssertEqual(service.items.map(\.content), [.text("saved")])
    }

    // MARK: Clear

    /// A history that follows a private pasteboard, so these tests never read or
    /// change the Mac's own clipboard.
    private func makeFollowingService(pinsURL: URL? = nil) -> (ClipboardHistoryService, NSPasteboard) {
        let pasteboard = NSPasteboard(name: .init("notchflow-tests-\(UUID().uuidString)"))
        addTeardownBlock { pasteboard.releaseGlobally() }
        let service = ClipboardHistoryService(isEnabled: true, limit: 10, persistsPreferences: false,
                                              pinsURL: pinsURL, privacy: PasteboardPrivacyGate(state: { .allowed }),
                                              pasteboard: pasteboard)
        addTeardownBlock { @MainActor in service.stopObserving() }
        return (service, pasteboard)
    }

    private func copy(_ text: String, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    func testClearRemovesUnpinnedEntriesAndKeepsPinsOnDisk() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClipboardClear-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("ClipboardPins.json")
        let (service, _) = makeFollowingService(pinsURL: url)
        for text in ["one", "keep", "three"] { service.record(.text(text)) }
        service.setPinned(true, for: try XCTUnwrap(service.items.first { $0.content == .text("keep") }))
        XCTAssertEqual(service.unpinnedCount, 2)

        service.clearUnpinned()

        XCTAssertEqual(service.items.map(\.content), [.text("keep")])
        XCTAssertEqual(service.items.first?.isPinned, true)
        XCTAssertEqual(service.unpinnedCount, 0)
        let saved = try JSONDecoder().decode([ClipboardPinRecord].self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.map(\.text), ["keep"])
    }

    func testClearedEntryStaysGoneUntilTheUserCopiesAgain() {
        let (service, pasteboard) = makeFollowingService()
        copy("secret", to: pasteboard)
        service.capturePendingCopy()
        XCTAssertEqual(service.items.map(\.content), [.text("secret")])

        service.clearUnpinned()
        service.capturePendingCopy()
        XCTAssertTrue(service.items.isEmpty)
        XCTAssertEqual(pasteboard.string(forType: .string), "secret", "Clear must leave the clipboard alone")

        copy("secret", to: pasteboard)
        service.capturePendingCopy()
        XCTAssertEqual(service.items.map(\.content), [.text("secret")])
    }

    func testCopyTheTimerHasNotSeenDoesNotRefillAClearedList() {
        let (service, pasteboard) = makeFollowingService()
        service.record(.text("older"))
        copy("just now", to: pasteboard)

        service.clearUnpinned()
        service.capturePendingCopy()

        XCTAssertTrue(service.items.isEmpty)
    }

    /// The selected-text shortcut borrows the clipboard and writes the user's
    /// contents back, which advances the change counter like a real copy.
    func testPuttingTheClipboardBackDoesNotReviveAClearedEntry() {
        let (service, pasteboard) = makeFollowingService()
        copy("cleared", to: pasteboard)
        service.capturePendingCopy()
        service.clearUnpinned()

        copy("cleared", to: pasteboard)
        service.ignoreCurrentPasteboardContents()
        service.capturePendingCopy()

        XCTAssertTrue(service.items.isEmpty)
    }
}
