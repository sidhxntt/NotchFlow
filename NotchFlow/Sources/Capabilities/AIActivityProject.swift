import Foundation

/// The canonical project key for locally recorded AI activity. A missing
/// project is not an absent category: it is an external session, and readers
/// must compare against this displayed key rather than the raw optional value.
///
/// A recorded project is the session's working directory as a full path, not
/// its folder name (OBS-04): two checkouts both called `app` are two projects.
/// Ledger entries written before that carry the bare folder name; `canonical`
/// folds such a name into the one path that ends with it, and leaves it alone
/// when there is no such path or more than one.
public enum AIActivityProject {
    public static let externalSessions = "No project"

    public static func display(_ project: String?) -> String {
        project ?? externalSessions
    }

    public static func matches(eventProject: String?, displayedProject: String?) -> Bool {
        displayedProject.map { display(eventProject) == $0 } ?? true
    }

    // MARK: Keys

    /// The key for a working directory: the folder itself, or, for a git
    /// worktree in one of the usual places (`<repo>/.worktrees/<name>`,
    /// `<repo>/.claude/worktrees/<name>`), the repository it belongs to (OBS-05).
    /// This path-only rule is what still works once the worktree is deleted;
    /// the app first asks the worktree's own `.git` file (`repositoryRoot`).
    public static func key(forWorkingDirectory path: String) -> String {
        for marker in ["/.claude/worktrees/", "/.worktrees/"] {
            if let range = path.range(of: marker), range.lowerBound > path.startIndex {
                return String(path[..<range.lowerBound])
            }
        }
        return path
    }

    /// The folder a Claude session was started in, given any folder it was in.
    ///
    /// A transcript records the session's *current* folder on every line, and
    /// that moves when the agent runs `cd`, so a session in NotchBrain showed
    /// up as a project called "2026-12-20-answer-accuracy". The transcript
    /// itself stays where it was created, under a folder named after the launch
    /// folder with every character but ASCII letters and digits written as `-`.
    /// That name cannot be decoded, but it can be compared with each folder
    /// above the recorded one. Nil when none matches: the session had moved
    /// outside its launch folder by then.
    public static func launchFolder(claudeFolder: String, from path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        var folder = (path as NSString).standardizingPath
        while folder != "/" {
            if claudeFolderName(for: folder) == claudeFolder { return folder }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return nil
    }

    private static func claudeFolderName(for path: String) -> String {
        String(path.utf16.map { unit -> Character in
            switch unit {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: Character(UnicodeScalar(UInt8(unit)))
            default: "-"
            }
        })
    }

    /// The main repository of a linked git worktree, read from the worktree's
    /// `.git` file (`gitdir: <repo>/.git/worktrees/<name>`). Nil for anything
    /// else, including an ordinary repository, whose `.git` is a folder.
    public static func repositoryRoot(fromGitFile contents: String, worktree: String) -> String? {
        guard let line = contents.split(whereSeparator: \.isNewline)
                .first(where: { $0.hasPrefix("gitdir:") }) else { return nil }
        var gitdir = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        if !gitdir.hasPrefix("/") {
            gitdir = ((worktree as NSString).appendingPathComponent(gitdir) as NSString).standardizingPath
        }
        guard let range = gitdir.range(of: "/.git/worktrees/"), range.lowerBound > gitdir.startIndex
        else { return nil }
        return String(gitdir[..<range.lowerBound])
    }

    /// The key an event counts under, given every path key known now.
    public static func canonical(_ project: String?, among pathKeys: Set<String>) -> String {
        guard let project else { return externalSessions }
        guard !project.contains("/") else { return project }
        let matches = pathKeys.filter { ($0 as NSString).lastPathComponent == project }
        return matches.count == 1 ? matches.first! : project
    }

    /// The short name a key is shown under: its folder name, with the parent
    /// folder added when another shown project has the same folder name.
    public static func label(for key: String, among keys: [String]) -> String {
        guard key.contains("/") else { return key }
        let name = (key as NSString).lastPathComponent
        let clashes = keys.contains { other in
            other != key && (other.contains("/") ? (other as NSString).lastPathComponent : other) == name
        }
        guard clashes else { return name }
        let parent = ((key as NSString).deletingLastPathComponent as NSString).lastPathComponent
        return parent.isEmpty ? key : "\(parent)/\(name)"
    }
}
