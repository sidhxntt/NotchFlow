import AppKit
import SwiftUI

/// Release-notes source for the "What's New" panel. The notes ship *inside* the
/// app bundle — there's no network fetch — so the panel always has exactly the
/// notes that were built into this copy of Notch, online or off.
///
/// To publish notes for a new release, add an entry to `bundled` below (newest
/// versions can go anywhere in the list — they're sorted newest-first for you)
/// and ship the build. That's the single place to edit. Every pull request
/// that cuts a release must add the entry for the version it will ship:
/// `scripts/verify-whatsnew-entry.sh` checks it in CI (see RELEASING.md).
///
/// The "first launch after an update shows what changed once" behaviour is owned
/// here: `unseenVersion` compares the running build against the last version the
/// user actually saw the panel for, and `markSeen()` records the current one.
@MainActor
final class WhatsNewService: ObservableObject {
    static let shared = WhatsNewService()

    /// One published release. `version` is the only required field; `date` is an
    /// optional adornment. The notes are split into four sections the panel renders
    /// under their own headings — `features` (brand-new capabilities),
    /// `improvements` (refinements to things that already existed), `fixes` (what
    /// got fixed), and `others` (project/personal housekeeping such as support and
    /// license links). Any can be empty; an empty section is omitted entirely.
    struct Entry: Identifiable, Equatable {
        var version: String
        var date: String?
        var heroAssetName: String?
        var features: [String]
        var improvements: [String]
        var fixes: [String]
        var others: [String]
        var action: Action?
        /// Which `features` line the action's button hangs under (0-based). `nil`
        /// puts it at the end of the release's notes.
        var actionAfter: Int?

        var id: String { version }

        /// The one thing a release wants the reader to be able to DO, offered as a
        /// button under its notes — a switch announced in a bullet is otherwise a
        /// scavenger hunt through Settings.
        ///
        /// A closed enum, not a closure: `Entry` is `Equatable` (the panel animates
        /// on it) and closures aren't. The view owns where each case goes.
        enum Action: String, Equatable {
            /// Settings → Appearance, where Force click pressure lives.
            case forceClickPressure

            var title: String {
                switch self {
                case .forceClickPressure: L("whatsnew.action.forceClick")
                }
            }
        }

        init(
            version: String,
            date: String? = nil,
            heroAssetName: String? = nil,
            features: [String] = [],
            improvements: [String] = [],
            fixes: [String] = [],
            others: [String] = [],
            action: Action? = nil,
            actionAfter: Int? = nil
        ) {
            self.version = version; self.date = date
            self.heroAssetName = heroAssetName
            self.features = features; self.improvements = improvements
            self.fixes = fixes; self.others = others
            self.action = action; self.actionAfter = actionAfter
        }
    }

    /// The release notes to render — newest first. Bundled, so always populated.
    @Published private(set) var entries: [Entry]

    /// Whether this build has its own entry in the bundled notes. CI requires
    /// one for every release, but a local or hand-tagged build may still carry
    /// none; the panel then points to this version's notes on GitHub instead of
    /// presenting an older release's notes as this one's.
    var hasNotesForCurrentVersion: Bool {
        entries.contains { $0.version == currentVersion }
    }

    /// The version (e.g. "1.0.5") to announce in the idle input cue, or `nil` once
    /// the user has seen the notes for this build. Resolved once at launch (a pure
    /// `@Published` the view can read on every render) and cleared by `markSeen()`.
    @Published private(set) var unseenVersion: String?

    // MARK: - Source

    /// The release notes, written straight into the app. **Edit here each release.**
    ///
    /// Each release has three sections — `features` (brand-new capabilities),
    /// `improvements` (refinements to existing behaviour), and `fixes` (what got
    /// fixed). Write for the user, not the code: say what changed for *them* and
    /// why it's nice, in plain language. Skip internal/refactor churn they'd never
    /// notice. Leave a section empty (omit it) if there's nothing for it.
    /// English-only by design. Order doesn't matter — `sorted` puts the newest
    /// version first. Each string is one bullet; no leading `•`.
    private static let bundled: [Entry] = [
        Entry(
            version: "1.6.0",
            date: "2026-12-31",
            features: [
                "Stats shows what your agents did today, over 7 days or over 30: how long Claude Code and Codex worked, on which projects, with which models, and the tokens, lines and files that went into it. It is read from the session logs on this Mac and stays here.",
                "File conversions are built in. Drop a file on the notch to convert images, video, audio, documents and spreadsheets, remove a photo's background, or make a file smaller. It all happens on your Mac, with nothing else to install.",
                "NotchFlow licenses are now sold and checked through Dodo Payments: $9.99 once, for one Mac.",
                "An activation cut off by a dropped connection can be retried safely, deactivating a Mac asks you first, and when a trial ends, work that is already running gets up to 10 minutes to finish.",
                "Respect auto mode, on by default: when Claude Code's auto mode or Codex's auto-review is on, they decide their own approvals instead of sending every one to the notch. Session cards show an Auto badge.",
                "A calculator and a unit and currency converter, right in the notch.",
                "Approval cards show the exact command, file path or URL being asked for, and flag hidden characters or look-alike letters that could disguise it.",
            ],
            improvements: [
                "AI activity counts each session once, shows the right provider's context, and leaves out background and plugin sessions you never worked in.",
                "Stats count tokens accurately: subagents and long sessions are counted in full, Claude replies once, Codex tasks you start from the notch are included, and totals no longer creep up over time. Expect your total to rise after this update.",
                "The day grid, streaks and peak hour in Stats include your agents' work, not only what you did in the notch.",
                "Quick note has a Save button and saves only when you press it, or ⌘↩. Until then your draft stays in the card.",
                "Typing in Hindi or Hinglish is handled safely, and reminders understand kal, aaj and parso.",
                "The calculator reads numbers the way people write them: grouping commas, percents and powers.",
                "Pinned clipboard text now survives a restart.",
            ],
            fixes: [
                "Clicks around the island reach the app underneath instead of being caught by NotchFlow.",
                "⌘Q, ⌘H and ⌘W fold the island instead of quitting or hiding NotchFlow.",
                "Updates ask before restarting over running work, and the new version replaces the old one in a single step, so a crash mid-update does not leave you without the app.",
                "The first-run intro waits instead of covering an app you are using full screen.",
                "Codex runs pick up again after a crash, and a round that passes the 30-minute limit stops and says why, so you can send a follow-up to continue.",
                "Answers that stall or end strangely now finish as a readable error instead of an empty bubble.",
                "Music and Spotify are never relaunched after you quit them.",
                "OpenAI answers use the model you picked, and local models without tool support answer instead of failing.",
                "Answers from Codex, Claude Code, Grok and PI no longer lose their last lines, and Try again keeps the same question, screenshot and model without a duplicate in Recent.",
                "Lines that name a time are filed as reminders.",
                "A file conversion shows how far along it is, says why when it fails, and stops when you remove the file. Your originals and other files are never replaced.",
                "Clipboard history records from launch and shows every item and pin.",
                "Clear in the Clipboard card responds across the whole button, not only on the word. Pinned items stay.",
                "Small buttons in the cards, such as Retry, Eject and Open Reminders, are easier to click.",
                "A finished focus or break block stays on the notch until you open it, so you see it when you come back.",
                "A folder dropped on the File tray target joins the tray; it sets the project only while you are writing an agent task.",
                "NotchFlow no longer asks for access to Music or Spotify before you use media.",
                "Codex tasks no longer hang when Codex asks to use an MCP tool.",
                "Settings say what each switch really does, saved API keys can be removed, and the keyboard shortcut and terminal hooks stay reachable in Generic mode.",
                "In agent mode the prompt says Agent and names the engine, and shows the project folder, model and effort before you press Return. Click the folder to change it, or the pill to go back to Ask.",
                "The focus timer counts down once a second and no longer jumps, freezes or reads past the block after Start or Resume.",
                "Short agent sessions are read properly: a finished run shows Done with its real context instead of Working and then Closed, and their token usage reaches Stats. A run you started from the notch no longer shows up a second time after you open it.",
                "⌘R regenerates an answer straight away, even while the follow-up field has the cursor, and keeps anything you had typed there. ⌘C copies the answer when the field is empty, and your own selection otherwise.",
                "⌘⇧I opens a model picker wherever you are: the agent's model and effort in agent mode, recent models in Ask, and the full model list in Capture or on an answer.",
                "Settings switches no longer cover their own labels after you move between pages.",
                "Quick reminder says Saved after a save, until you start typing the next one.",
                "Calculator, Converter, Quick reminder and Quick note open with the cursor in their field, including when you switch from another card.",
                "Notes and reminders saved from the Quick note and Quick reminder cards appear in Recent and count in Stats.",
                "Dropping a folder while you write an agent task keeps you in agent mode and shows the new folder, instead of switching to the File tray.",
                "Each row in the Agent tab keeps its session number while other runs start and finish.",
                "VoiceOver names every switch in Settings.",
                "A Claude Code session stays Working while its background agents or a workflow run, instead of showing Done as soon as it hands the work off.",
                "A session running a Claude Code workflow shows the workflow's name, the step it is on, and how many of that step's agents are running and finished.",
                "The Agent tab lists every Claude Code session you have open, including one started in a temporary folder. One started in another session's scratchpad appears under that session's project.",
                "A Claude Code session stays under the project it was started in when it moves into a subfolder, in both the Agent tab and AI activity, instead of showing up as a separate project named after that subfolder.",
                "NotchFlow uses far less processor, graphics and memory while your agents work.",
                "A session carrying out a plan you accepted shows Working, not Done, until it finishes.",
                "Codex sessions: a question waiting for your answer shows as a Question, a turn that hit its usage limit shows Closed instead of Done, a goal stopped at a limit no longer shows as just set, and sessions that never ask for approval show the Auto badge.",
            ],
            others: [
                "Settings → About links the Terms of Service, Acceptable Use and Pricing pages beside the Privacy Policy, shows the support address with a Copy button, and lists every third-party licence under Acknowledgements.",
            ]
        ),
        Entry(
            version: "1.5.1",
            date: "2026-11-21",
            features: [
                "Answer Claude Code's permission prompts from Terminal right in the notch.",
                "Drive the File Tray from the keyboard: ↑ and ↓ to move, Shift to extend, ⌘A to select all, ⌘⌫ to remove, Space for Quick Look, and convert a selection of same-type files in one go.",
                "A large drop target appears while you drag a file toward the notch, so it lands before the pointer reaches the top edge.",
            ],
            fixes: [
                "The notch no longer covers the Touch ID area of App Store purchase sheets.",
                "Now playing shows media from any app that reports it, such as Apple TV or YouTube Music, and the media helper stops when you quit NotchFlow.",
                "Calendar refreshes when your events change and at midnight, and labels untitled and all-day events.",
                "AI usage opens each project on its own provider, shows Claude's live context and its 1M window, and reports 5-hour and 7-day usage as rolling windows.",
            ]
        ),
        Entry(
            version: "1.5.0",
            date: "2026-09-07",
            features: [
                "Select several files in the File Tray (Shift-click to pick a range) and drag them all out at once.",
            ]
        ),
        Entry(
            version: "1.4.0",
            date: "2026-09-07",
            features: [
                "Codex goals show in the folded notch when they start and when they finish, and Claude Code tasks announce themselves the same way.",
                "While an approval waits, its task keeps its context instead of losing the goal it belongs to.",
            ]
        ),
        Entry(
            version: "1.0.2",
            date: "2026-09-02",
            features: [
                "Start with a full seven-day trial. When it ends, NotchFlow pauses every product feature until you activate a paid license.",
                "Buy a NotchFlow license through Lemon Squeezy, then enter the license key emailed to you to unlock this Mac.",
                "A valid NotchFlow license is perpetual and includes future NotchFlow updates.",
            ],
            improvements: [
                "Direct downloads now use a Developer ID-signed, notarized DMG. A matching ZIP remains available when you cannot mount a disk image.",
                "Release checks now verify the exact version, app identity, signer and Apple-silicon build before a download is published.",
            ],
            others: [
                "The new Privacy Policy explains what stays on your Mac, what is sent to providers you choose, and how licensing works.",
            ]
        ),
        Entry(
            version: "1.0",
            date: "2026-08-27",
            features: [
                "NotchFlow turns the notch into a place to think and act: hover it, type, and what you wrote is recognised as a chat, a note, a reminder, or a coding task — no mode to pick first.",
                "Ask any model you already pay for. Bring your own key for Anthropic, OpenAI, OpenRouter, Grok and others; prompts go straight to the provider you configured.",
                "Hand long work to a coding agent — Codex, Claude Code or Grok — and watch it run from the closed notch, with follow-up instructions and resume after an interruption.",
                "Drop files on the notch to park them in the File Tray, then drag them back out wherever you need them.",
                "Type a thought and file it in Apple Notes, or a time-bound line and file it in Apple Reminders.",
                "Copy something worth keeping and the notch offers to file it — press ⌘C again to accept.",
                "A Pomodoro timer that traces its lap around the notch's edge, announces each phase hand-off, and keeps a streak grid of the days you showed up.",
                "Now playing, volume and transport controls for whatever is making sound, plus an announcement when your AirPods connect.",
                "Notifications land on the notch's shoulders with an app's icon and unread count.",
                "Your calendar's next events, a webcam preview, and handwritten answers if you prefer them typeset by hand.",
            ],
            others: [
                "Everything stays on your Mac or goes directly to the provider you chose. NotchFlow relays nothing and has no account.",
                "Built on Notchi by Cyrus Cai, MIT licensed.",
            ]
        ),
    ]

    private let lastSeenVersionKey = "whatsnew_last_seen_version"

    /// Debug switch: when on, the cue and panel always appear and never record
    /// "seen", so What's New can be re-opened any number of times. Off by default.
    /// Flip it without a rebuild via either:
    ///   · `defaults write com.notchflow.app whatsnew_always_show -bool YES`
    ///   · launching with the `NOTCH_WHATSNEW_ALWAYS=1` environment variable
    /// (Set the default back to NO / unset the env var to restore normal once-per
    /// -version behaviour.)
    static let alwaysShowKey = "whatsnew_always_show"
    static var alwaysShow: Bool {
        if let env = ProcessInfo.processInfo.environment["NOTCH_WHATSNEW_ALWAYS"],
           env == "1" || env.lowercased() == "true" {
            return true
        }
        return UserDefaults.standard.bool(forKey: alwaysShowKey)
    }

    private init() {
        entries = Self.sorted(Self.bundled)
        unseenVersion = Self.resolveUnseenVersion(key: lastSeenVersionKey)
    }

    // MARK: - "Seen once per version"

    /// The running build, normalized to the same string `UpdaterService` compares.
    private var currentVersion: String { UpdaterService.currentVersion }

    /// Resolve, once at launch, whether the cue should announce this build — and
    /// record a baseline on a brand-new install so the very first launch stays
    /// quiet. A first-ever launch (no stored version) is treated as "seen": we
    /// don't pop What's New before the user has done anything. Only a genuine
    /// version *change* from a known baseline announces.
    private static func resolveUnseenVersion(key: String) -> String? {
        let current = UpdaterService.currentVersion
        // Debug switch wins: always announce, and never record a baseline.
        if alwaysShow { return current }
        guard let seen = UserDefaults.standard.string(forKey: key) else {
            UserDefaults.standard.set(current, forKey: key)
            return nil
        }
        guard seen != current else { return nil }
        // Announce only when the bundled notes hold something the user has not
        // read: an entry newer than the last version they saw, up to this build.
        // Otherwise the cue would open on an older release's notes. The baseline
        // still moves on, so a later build with notes announces normally.
        let hasUnreadNotes = bundled.contains {
            UpdaterService.isNewer($0.version, than: seen)
                && !UpdaterService.isNewer($0.version, than: current)
        }
        guard hasUnreadNotes else {
            UserDefaults.standard.set(current, forKey: key)
            return nil
        }
        return current
    }

    /// Record that the user has now seen the notes for the running build, so the
    /// cue doesn't fire again until the next update. Clears `unseenVersion`, which
    /// dismisses the input-row cue.
    func markSeen() {
        // With the debug switch on, the cue is meant to persist — don't record a
        // baseline and don't clear the announce, so What's New keeps coming back.
        guard !Self.alwaysShow else { return }
        UserDefaults.standard.set(currentVersion, forKey: lastSeenVersionKey)
        unseenVersion = nil
    }

    // MARK: - Ordering

    /// Newest version first, so the panel leads with the latest release.
    private static func sorted(_ entries: [Entry]) -> [Entry] {
        entries.sorted { UpdaterService.isNewer($0.version, than: $1.version) }
    }
}
