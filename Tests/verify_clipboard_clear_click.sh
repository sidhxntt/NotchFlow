#!/usr/bin/env bash
set -euo pipefail

# The Clipboard card's Clear button once took clicks only on its 10pt word, so a
# press just beside it did nothing. No source check can see that, and `swift test`
# does not build the app's views, so this mounts the real card in the real panel
# class, off screen, and presses it. The history follows a private pasteboard:
# the Mac's own clipboard, history and pins are never touched. Needs a logged-in
# macOS session (a window server).
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

cat >"$work/main.swift" <<'SWIFT'
import AppKit
import SwiftUI

let size = NSSize(width: 480, height: 400)

@MainActor func pump(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

/// `point` counts from the card's top-left corner, like SwiftUI.
@MainActor func press(_ window: NSWindow, _ point: CGPoint) {
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        window.sendEvent(NSEvent.mouseEvent(
            with: type, location: NSPoint(x: point.x, y: size.height - point.y), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!)
        pump(0.03)
    }
}

@MainActor func expect(_ condition: Bool, _ message: String) {
    guard !condition else { return }
    FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
    exit(1)
}

@MainActor func run() {
    NSApplication.shared.setActivationPolicy(.accessory)
    let pasteboard = NSPasteboard(name: .init("notchflow-clear-click-\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    let history = ClipboardHistoryService(isEnabled: true, limit: 20, persistsPreferences: false,
                                          pasteboard: pasteboard)
    history.stopObserving()
    @MainActor func fill() { for row in 0..<8 { history.record(.text("row \(row)")) } }
    fill()

    var closes = 0
    let panel = NotchPanel(contentRect: NSRect(origin: .zero, size: size))
    let host = NSHostingView(rootView: ClipboardHistoryOverlayView(history: history, close: { closes += 1 })
        .frame(width: size.width, height: size.height, alignment: .top))
    host.frame = NSRect(origin: .zero, size: size)
    host.sizingOptions = []
    panel.installCanvas(host)
    panel.setCanvasFrame(NSRect(x: -9000, y: -9000, width: size.width, height: size.height))
    panel.orderFrontRegardless()
    pump(0.4)

    // The header is 25pt tall inside 11pt of padding; the 25pt close button ends
    // it, and Clear sits 8pt to its left.
    let clearTrailing = size.width - 11 - 25 - 8
    let top: CGFloat = 11, bottom: CGFloat = 36
    for x in [clearTrailing - 2, clearTrailing - 22, clearTrailing - 42] {
        for y in [top + 2, (top + bottom) / 2, bottom - 2] {
            press(panel, CGPoint(x: x, y: y))
            expect(history.items.isEmpty, "a press at \(x), \(y) in the Clear button left \(history.items.count) items")
            fill()
            pump(0.05)
        }
    }
    expect(closes == 0, "a press on Clear closed the card")

    // Pins stay, and with only pins left there is no Clear button to press.
    history.setPinned(true, for: history.items[3])
    pump(0.05)
    let pin = history.items[3].content
    press(panel, CGPoint(x: clearTrailing - 22, y: 23))
    expect(history.items.map(\.content) == [pin], "Clear did not leave exactly the pinned item")
    press(panel, CGPoint(x: clearTrailing - 22, y: 23))
    expect(history.items.map(\.content) == [pin], "a second press took the pin")

    press(panel, CGPoint(x: size.width - 11 - 12, y: 23))
    expect(closes == 1, "the close button did not take its press")
}

MainActor.assumeIsolated { run() }
SWIFT

sources=NotchFlow/Sources
swiftc -swift-version 5 -suppress-warnings -target "$(uname -m)-apple-macos14.0" -o "$work/clear-click" \
  "$work/main.swift" \
  "$sources/ClipboardHistoryOverlayView.swift" "$sources/NotchPanel.swift" \
  "$sources/DesignSystem.swift" "$sources/GlassBackground.swift" \
  "$sources/Capabilities/ClipboardHistoryService.swift" "$sources/Capabilities/ClipboardHistoryStore.swift" \
  "$sources/Capabilities/AppSupportPaths.swift"
"$work/clear-click"
echo "The Clipboard card's Clear button takes a press anywhere in its header slot."
