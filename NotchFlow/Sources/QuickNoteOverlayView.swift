import AppKit
import SwiftUI

extension QuickNoteStore {
    /// App-lifetime, like `FocusTimerStore.shared`: the panel unmounts on every
    /// fold, and a save still waiting on the Automation prompt has to land in
    /// the store that holds the draft, or the saved text comes back on the next
    /// open and a second save duplicates it.
    ///
    /// Quick note files where every other note does: "Save notes to" is read
    /// per write (`NoteDestination.current`), the same switch the prompt's note
    /// capture and copy sensing use.
    static let shared = QuickNoteStore { text, completion in
        switch NoteDestination.current {
        case .markdownFolder:
            FileNotesService.writeNote(text) { result in
                switch result {
                case .success(let path):
                    QuickCaptureHistory.record(text, source: .note, link: path)
                    completion(.saved)
                case .failure(let error): completion(.failed(reason: error.errorDescription))
                }
            }
        case .appleNotes:
            NotesService.writeNote(text) { result in
                switch result {
                case .success(let noteID):
                    QuickCaptureHistory.record(text, source: .note, link: noteID)
                    completion(.saved)
                case .failure(let error): completion(.failed(reason: error.errorDescription))
                }
            }
        }
    }
}

/// Files a note or reminder saved from a Utilities card in Recent, the same
/// row the prompt's own captures get, so Stats counts it and Recent can open
/// it. Stats counts history rows, and only the prompt's captures and copy
/// sensing used to write one (UAT-11). Called once per successful write, never
/// on a failure.
enum QuickCaptureHistory {
    static func record(_ text: String, source: NotchModel.HistoryItem.Source, link: String?) {
        Task { @MainActor in
            (NSApp.delegate as? AppDelegate)?.model.persistCapture(text, source: source, link: link)
        }
    }
}

struct QuickNoteOverlayView: View {
    @ObservedObject var store: QuickNoteStore
    let close: () -> Void
    @FocusState private var editorFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label("Quick note", systemImage: "note.text")
                    .font(.sf(13, weight: .bold)).foregroundStyle(Tokens.text1)
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark").font(.sf(10, weight: .bold))
                        .frame(width: 25, height: 25)
                        .background(Color.white.opacity(0.08), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain).foregroundStyle(Tokens.text3)
                .accessibilityLabel("Close Quick Note")
            }
            TextEditor(text: $store.draft)
                .focused($editorFocused)
                .font(.sf(12, weight: .regular))
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(height: 92)
                .background(Color.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(alignment: .topLeading) {
                    if store.draft.isEmpty {
                        Text("Write a thought…")
                            .font(.sf(12, weight: .regular)).foregroundStyle(Tokens.placeholder)
                            // Match TextEditor's inner text container (6pt outer
                            // padding plus its native 5pt text inset), so the hint
                            // begins beneath the caret rather than drifting.
                            .padding(.leading, 11).padding(.top, 7)
                            .allowsHitTesting(false)
                    }
                }
            HStack {
                Text(statusText).font(.sf(10, weight: .medium)).foregroundStyle(statusColor)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if store.saveState == .failed {
                    Button("Retry", action: store.retry)
                        .buttonStyle(.plain).font(.sf(10, weight: .semibold)).foregroundStyle(Tokens.accent)
                }
            }
        }
        .padding(11)
        .background(Color.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        // The cursor starts in the editor like the other cards' fields, on the
        // next run-loop turn so a card it replaces has let go of the keyboard.
        .onAppear { DispatchQueue.main.async { editorFocused = true } }
        // Closing the card or folding the panel is the end of the thought: file
        // it now instead of waiting out the autosave pause.
        .onDisappear { store.flushPendingSave() }
    }

    private var statusText: String {
        switch store.saveState {
        case .idle: "Saves automatically to \(destinationName)"
        case .saving: "Saving…"
        case .saved: "Saved to \(destinationName)"
        case .failed:
            // The service's own reason (Automation denied, folder gone) says
            // what to fix; Retry alone would fail the same way forever.
            if let reason = store.failureReason { "Couldn’t save — \(reason)" }
            else { "Couldn’t save — your draft is safe" }
        }
    }

    /// Follows "Save notes to" in Settings → Utilities, which is where the
    /// note is actually written (see `QuickNoteStore.shared`).
    private var destinationName: String {
        switch NoteDestination.current {
        case .appleNotes: "Apple Notes"
        case .markdownFolder: "your notes folder"
        }
    }

    private var statusColor: Color {
        store.saveState == .failed ? Tokens.danger : Tokens.text3
    }
}
