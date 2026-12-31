import SwiftUI

/// A compact, local-only clipboard history. Its shape intentionally matches the
/// other existing utility overlays: one header, dense action rows, and no new
/// navigation surface.
struct ClipboardHistoryOverlayView: View {
    @ObservedObject var history: ClipboardHistoryService
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            headerRow
            Toggle("Save copied items on this Mac", isOn: $history.isEnabled)
                .font(.sf(11, weight: .medium))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .tint(Tokens.text2)

            // macOS 15.4 and later can deny or ask before NotchFlow reads the
            // clipboard; say so instead of looking like history stopped working.
            if history.isEnabled, let reason = history.pausedReason {
                Text(reason)
                    .font(.sf(10, weight: .regular))
                    .foregroundStyle(Tokens.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if history.items.isEmpty {
                Text(history.isEnabled ? "Copy text, files, or images to build history." : "Turn on history to save future copies.")
                    .font(.sf(11, weight: .regular))
                    .foregroundStyle(Tokens.text3)
                    .padding(.vertical, 4)
            } else if history.items.count > Self.visibleRows {
                // The whole history stays reachable: past six rows the list
                // scrolls inside a fixed height instead of cutting off.
                ScrollView(.vertical) { itemList }
                    .scrollIndicators(.automatic)
                    .frame(height: Self.scrollHeight)
            } else {
                itemList
            }
        }
        .padding(11)
        .background(Color.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
    }

    /// Rows shown before the list scrolls, and the height that fits them.
    private static let visibleRows = 6
    private static let scrollHeight: CGFloat = 186

    private var itemList: some View {
        VStack(spacing: 5) {
            ForEach(history.items.pinnedFirst) { item in
                itemRow(item)
            }
        }
    }

    private var headerRow: some View {
        HStack {
            Label("Clipboard", systemImage: "clipboard.fill")
                .font(.sf(13, weight: .bold)).foregroundStyle(Tokens.text1)
            Spacer()
            // Pins stay, as they do for Settings' clear, so the button goes away
            // once only pins are left and says "unpinned" when it will skip some.
            let unpinned = history.unpinnedCount
            if unpinned > 0 {
                CardHeaderTextButton(title: unpinned < history.items.count ? "Clear unpinned" : "Clear") {
                    history.clearUnpinned()
                }
                .accessibilityLabel(unpinned == 1 ? "Clear 1 unpinned item" : "Clear \(unpinned) unpinned items")
            }
            Button(action: close) {
                Image(systemName: "xmark").font(.sf(10, weight: .bold))
                    .frame(width: 25, height: 25)
                    .background(Color.white.opacity(0.08), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain).foregroundStyle(Tokens.text3)
            .accessibilityLabel("Close Clipboard")
        }
    }

    private func itemRow(_ item: ClipboardHistoryItem) -> some View {
        Button { history.restore(item) } label: {
            HStack(spacing: 7) {
                Image(systemName: symbol(for: item.content))
                    .font(.system(size: 10, weight: .medium))
                    .frame(width: 13)
                    .foregroundStyle(Tokens.text3)
                Text(item.content.displayText)
                    .font(.sf(11, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if item.isPinned { Image(systemName: "pin.fill").font(.system(size: 9)) }
            }
            .padding(.vertical, 6).padding(.horizontal, 8)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .foregroundStyle(Tokens.text2)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.05)))
        .contextMenu {
            // Only text pins are kept across a restart, so images and files
            // are not offered a pin that would quietly vanish at quit.
            if item.isPinned {
                Button("Unpin") { history.setPinned(false, for: item) }
            } else if case .text = item.content {
                Button("Pin") { history.setPinned(true, for: item) }
            }
            Button("Remove", role: .destructive) { history.remove(item) }
        }
        .accessibilityLabel("Restore \(item.content.displayText) to clipboard")
    }

    private func symbol(for content: ClipboardContent) -> String {
        switch content {
        case .text: "doc.on.clipboard"
        case .file: "folder"
        case .image: "photo"
        }
    }
}
