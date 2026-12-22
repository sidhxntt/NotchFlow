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

/// Keeps a mini-note safe locally until the existing Notes writer confirms its
/// save. The injected writer makes the persistence policy independently testable.
///
/// One write at a time: a draft that changes while a save is in flight is never
/// written again on top of it. When the write lands, whatever was typed past the
/// saved text stays in the editor and is saved on its own, so a pause mid-thought
/// can never file the same opening twice.
@MainActor
public final class QuickNoteStore: ObservableObject {
    public typealias Writer = (String, @escaping @MainActor (QuickSaveOutcome) -> Void) -> Void

    /// How long the draft has to sit untouched before it is filed. Long enough
    /// that a pause to think does not split one thought into several notes; the
    /// card also files the draft as soon as it closes (`flushPendingSave`).
    public nonisolated static let defaultAutosaveDelay: Duration = .seconds(3)

    @Published public var draft: String {
        didSet {
            persistDraft()
            scheduleSave()
        }
    }
    @Published public private(set) var saveState: QuickNoteSaveState = .idle
    /// Why the last save failed, when the writer could say. Nil otherwise.
    @Published public private(set) var failureReason: String?
    /// True while a debounced save is waiting to fire.
    public private(set) var hasPendingSave = false

    private let defaults: UserDefaults
    private let key = "notchflow.quickNote.draft.v1"
    private let writer: Writer
    private let autosaveDelay: Duration
    private var pendingSave: Task<Void, Never>?

    public init(defaults: UserDefaults = .standard,
                autosaveDelay: Duration = QuickNoteStore.defaultAutosaveDelay,
                writer: @escaping Writer) {
        self.defaults = defaults
        self.writer = writer
        self.autosaveDelay = autosaveDelay
        draft = defaults.string(forKey: key) ?? ""
        // `didSet` does not run in init: a draft restored from a previous launch
        // would otherwise sit under "Saves automatically" and never be saved.
        scheduleSave()
    }

    deinit { pendingSave?.cancel() }

    public func scheduleSave() {
        pendingSave?.cancel()
        hasPendingSave = false
        let snapshot = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !snapshot.isEmpty else {
            if saveState != .saved && saveState != .saving { saveState = .idle }
            return
        }
        // A write is already in flight: its completion picks up whatever is
        // left once it lands, so nothing is queued on top of it here.
        guard saveState != .saving else { return }
        hasPendingSave = true
        let delay = autosaveDelay
        pendingSave = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.hasPendingSave = false
            guard self.draft.trimmingCharacters(in: .whitespacesAndNewlines) == snapshot else { return }
            self.saveNow()
        }
    }

    /// File the draft now if a debounced save is still waiting. The card
    /// closing (or the panel folding) means the user is done with the thought.
    public func flushPendingSave() {
        guard hasPendingSave else { return }
        saveNow()
    }

    public func saveNow() {
        pendingSave?.cancel()
        hasPendingSave = false
        let snapshot = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !snapshot.isEmpty, saveState != .saving else { return }
        saveState = .saving
        failureReason = nil
        writer(snapshot) { [weak self] outcome in
            self?.finishSave(of: snapshot, outcome: outcome)
        }
    }

    public func retry() { saveNow() }

    private func finishSave(of snapshot: String, outcome: QuickSaveOutcome) {
        switch outcome {
        case .saved:
            let current = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            // Leave `.saving` before touching the draft, so the reassignment
            // below can schedule the leftover text.
            saveState = .saved
            if current == snapshot || current.isEmpty {
                pendingSave?.cancel()
                hasPendingSave = false
                draft = ""
                defaults.removeObject(forKey: key)
            } else if let rest = Self.unsavedRemainder(of: current, after: snapshot) {
                // Typed on while the write was out: keep only what was not filed.
                draft = rest
            } else {
                // The saved part itself was edited, so the whole draft is new text.
                scheduleSave()
            }
        case .failed(let reason):
            failureReason = reason
            saveState = .failed
            // A draft that changed during the failed write gets its own attempt;
            // an unchanged one waits for Retry.
            if draft.trimmingCharacters(in: .whitespacesAndNewlines) != snapshot {
                scheduleSave()
            }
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
