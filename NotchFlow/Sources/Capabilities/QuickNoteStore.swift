import Combine
import Foundation

public enum QuickNoteSaveState: Equatable, Sendable {
    case idle
    case saving
    case saved
    case failed
}

/// What a quick note or quick reminder writer reports back: it landed, or it
/// failed, with the service's own reason when it has one (Automation denied,
/// Reminders access off, the notes folder gone), so the card can say what to fix
/// instead of only "Couldn't save".
public enum QuickSaveOutcome: Equatable, Sendable {
    case saved
    case failed(reason: String?)
}

/// Keeps a mini-note as a local draft until the user saves it. Nothing is filed
/// on its own: not on a pause, not when the card closes, not when a draft is
/// restored at launch. `save()` is the only path to the writer, and the draft is
/// persisted so it can wait for that across folds and relaunches.
///
/// One write at a time: a draft that changes while a save is in flight is never
/// written again on top of it. When the write lands, whatever was typed past the
/// saved text stays in the editor as a new draft, so the next Save can never
/// file the same opening twice.
@MainActor
public final class QuickNoteStore: ObservableObject {
    /// The app layer supplies the Notes or folder write, so the store can be
    /// driven straight from tests.
    public typealias Writer = (String, @escaping @MainActor (QuickSaveOutcome) -> Void) -> Void

    @Published public var draft: String {
        didSet {
            persistDraft()
            // Typing again after an outcome clears it, so the row never reads
            // "Saved" over a line that has not been saved. An editor writing the
            // same text back is not typing.
            guard draft != oldValue, saveState == .saved || saveState == .failed else { return }
            saveState = .idle
            failureReason = nil
        }
    }
    @Published public private(set) var saveState: QuickNoteSaveState = .idle
    /// Why the last save failed, when the writer could say. Nil otherwise.
    @Published public private(set) var failureReason: String?

    private let defaults: UserDefaults
    private let key = "notchflow.quickNote.draft.v1"
    private let writer: Writer

    public init(defaults: UserDefaults = .standard, writer: @escaping Writer) {
        self.defaults = defaults
        self.writer = writer
        draft = defaults.string(forKey: key) ?? ""
    }

    public var isBlank: Bool { trimmedDraft.isEmpty }
    public var canSave: Bool { !isBlank && saveState != .saving }

    public func save() {
        guard canSave else { return }
        let snapshot = trimmedDraft
        saveState = .saving
        failureReason = nil
        writer(snapshot) { [weak self] outcome in
            self?.finishSave(of: snapshot, outcome: outcome)
        }
    }

    private var trimmedDraft: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func finishSave(of snapshot: String, outcome: QuickSaveOutcome) {
        switch outcome {
        case .saved:
            // The draft changes before the state does, so this edit is not read
            // as the user typing over "Saved".
            let current = trimmedDraft
            if current == snapshot || current.isEmpty {
                draft = ""
            } else if let rest = Self.unsavedRemainder(of: current, after: snapshot) {
                // Typed on while the write was out: keep only what was not filed.
                draft = rest
            }
            // Otherwise the saved part itself was edited, so the whole draft is
            // new text and stays as it is.
            saveState = .saved
        case .failed(let reason):
            failureReason = reason
            saveState = .failed
        }
    }

    /// What is left of `current` once `saved` (a prefix of it) has been filed,
    /// trimmed; nil when `current` does not start with `saved` or nothing is left.
    static func unsavedRemainder(of current: String, after saved: String) -> String? {
        guard current.hasPrefix(saved) else { return nil }
        let rest = current.dropFirst(saved.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.isEmpty ? nil : rest
    }

    private func persistDraft() {
        if draft.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(draft, forKey: key)
        }
    }
}
