import Foundation

/// When the answer's ⌘C and ⌘R belong to the answer rather than to the
/// follow-up field.
///
/// The follow-up field takes the cursor after every answer, and both keys used
/// to wait for it to let go, so ⌘R (advertised on the Regenerate button) did
/// nothing at the moment it is wanted.
public enum AnswerShortcutPolicy {
    public enum Action: Sendable { case copyAnswer, regenerate }

    /// - Parameters:
    ///   - fieldFocused: the follow-up field has the cursor.
    ///   - fieldEmpty: the field holds no text.
    ///   - fieldHasSelection: some of the field's text is selected.
    public static func answerHandles(_ action: Action, fieldFocused: Bool,
                                     fieldEmpty: Bool, fieldHasSelection: Bool) -> Bool {
        guard fieldFocused else { return true }
        switch action {
        // ⌘R means nothing to a text field, so it always regenerates.
        case .regenerate: return true
        // ⌘C copies the answer only when there is nothing in the field it
        // could mean instead; otherwise the field's own copy wins.
        case .copyAnswer: return fieldEmpty && !fieldHasSelection
        }
    }
}
